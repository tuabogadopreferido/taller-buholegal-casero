-- =====================================================================
-- Alertas, paso 2: el robot avisa lo que encuentra.
--
-- Hasta hoy el robot guardaba las actuaciones nuevas y nadie se enteraba si no
-- abría la app: las tablas preferencias_alerta y notificaciones existían vacías.
-- Ahora, al terminar cada corrida, la Edge Function pide robot_alertas_pendientes(),
-- arma UN mensaje por usuario con todo lo nuevo y lo manda por WhatsApp; si la
-- ventana de 24 horas de WhatsApp está cerrada, por Telegram. Cada envío queda en
-- notificaciones con el id del proveedor. Lo que no se pudo enviar sigue pendiente
-- y sale en la corrida siguiente.
--
-- Quién recibe: el usuario con una preferencia activa en el despacho, sobre los
-- expedientes que puede ver. Qué recibe:
--   * evento 'actuacion_nueva'        → toda actuación nueva
--   * evento 'sentencia_o_suspension' → solo sentencias, resoluciones y suspensiones
--   * evento 'folio_turnado'          → el turno de un folio de presentación
-- Nunca se avisa la carga inicial de un expediente ni lo anterior a la preferencia.
-- =====================================================================

ALTER TABLE usuarios            ADD COLUMN IF NOT EXISTS telegram_chat_id text;
ALTER TABLE preferencias_alerta ADD COLUMN IF NOT EXISTS creada_en timestamptz NOT NULL DEFAULT now();
ALTER TABLE notificaciones      ADD COLUMN IF NOT EXISTS folio_id uuid REFERENCES folios(id) ON DELETE CASCADE;

-- La unicidad de una notificación incluye ahora el folio.
DO $$ DECLARE c text; BEGIN
  FOR c IN SELECT conname FROM pg_constraint
            WHERE conrelid = 'notificaciones'::regclass AND contype = 'u' AND conname <> 'notificaciones_unica' LOOP
    EXECUTE format('ALTER TABLE notificaciones DROP CONSTRAINT %I', c);
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'notificaciones_unica') THEN
    ALTER TABLE notificaciones ADD CONSTRAINT notificaciones_unica
      UNIQUE NULLS NOT DISTINCT (usuario_id, evento, canal, actuacion_id, plazo_id, audiencia_id, relacion_id, folio_id);
  END IF;
END $$;
CREATE INDEX IF NOT EXISTS notificaciones_actuacion_idx ON notificaciones (actuacion_id) WHERE estado = 'enviado';

-- Sentencias, resoluciones y suspensiones: van destacadas al inicio del mensaje.
CREATE FUNCTION actuacion_destacada(p_tipo tipo_actuacion, p_clase clase_actuacion) RETURNS boolean
LANGUAGE sql IMMUTABLE AS $$
  SELECT p_tipo IN ('sentencia', 'resolucion')
      OR p_clase IN ('sentencia', 'suspension_provisional', 'suspension_definitiva', 'ejecutoria')
$$;

-- Lo que falta avisar, agrupado por usuario.
CREATE FUNCTION robot_alertas_pendientes() RETURNS TABLE (
  usuario_id uuid, nombre text, whatsapp text, telegram_chat_id text, canales text[],
  actuaciones jsonb, folios jsonb)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  WITH pref AS (
    SELECT p.usuario_id, p.despacho_id, p.expediente_id, p.evento, p.canal, p.creada_en, m.rol, m.alcance
      FROM preferencias_alerta p
      JOIN membresias m ON m.usuario_id = p.usuario_id AND m.despacho_id = p.despacho_id AND m.estado = 'activo'
     WHERE p.activo
  ), primera AS (          -- la carga inicial de cada asunto no es novedad
    SELECT r.asunto_id, min(r.terminada_en) AS en
      FROM revisiones r WHERE r.resultado IN ('sin_cambios', 'con_novedades') GROUP BY r.asunto_id
  ), act AS (
    SELECT DISTINCT ON (p.usuario_id, a.id)
           p.usuario_id, a.id AS actuacion_id, e.id AS expediente_id, e.nombre_interno,
           s.numero, s.tipo::text AS tipo_asunto, o.nombre_corto AS organo,
           a.fecha, a.titulo, a.detectado_en, actuacion_destacada(a.tipo, a.clase) AS destacada
      FROM pref p
      JOIN expedientes e ON e.despacho_id = p.despacho_id AND e.monitoreo_activo AND e.archivado_en IS NULL
                        AND (p.expediente_id IS NULL OR p.expediente_id = e.id)
      JOIN actuaciones a ON a.asunto_id = e.asunto_id AND a.detectado_en > p.creada_en
      JOIN primera pr    ON pr.asunto_id = a.asunto_id AND a.detectado_en > pr.en
      JOIN asuntos s     ON s.id = a.asunto_id
      JOIN organos o     ON o.id = s.organo_id
     WHERE (p.evento = 'actuacion_nueva'
            OR (p.evento = 'sentencia_o_suspension' AND actuacion_destacada(a.tipo, a.clase)))
       AND (p.rol = 'administrador' OR p.alcance = 'toda'
            OR EXISTS (SELECT 1 FROM expediente_usuarios eu WHERE eu.expediente_id = e.id AND eu.usuario_id = p.usuario_id))
       AND NOT EXISTS (SELECT 1 FROM notificaciones n
                        WHERE n.usuario_id = p.usuario_id AND n.actuacion_id = a.id AND n.estado = 'enviado')
     ORDER BY p.usuario_id, a.id
  ), fol AS (
    SELECT DISTINCT ON (p.usuario_id, f.id)
           p.usuario_id, f.id AS folio_id, f.folio, f.nombre_interno, f.organo_nombre, f.tipo_asunto_pjf,
           f.numero_expediente, f.expediente_id IS NOT NULL AS en_monitoreo, f.pendiente_de, f.turnado_en
      FROM pref p
      JOIN folios f ON f.despacho_id = p.despacho_id AND f.estado = 'turnado' AND f.archivado_en IS NULL
                   AND f.turnado_en > p.creada_en
     WHERE p.evento = 'folio_turnado' AND p.expediente_id IS NULL
       AND (p.rol = 'administrador' OR p.alcance = 'toda' OR p.usuario_id IN (f.responsable_id, f.creado_por))
       AND NOT EXISTS (SELECT 1 FROM notificaciones n
                        WHERE n.usuario_id = p.usuario_id AND n.folio_id = f.id AND n.estado = 'enviado')
     ORDER BY p.usuario_id, f.id
  )
  SELECT u.id, u.nombre, u.whatsapp, u.telegram_chat_id,
         (SELECT array_agg(DISTINCT p.canal::text) FROM pref p WHERE p.usuario_id = u.id),
         coalesce((SELECT jsonb_agg(to_jsonb(x) - 'usuario_id' ORDER BY x.destacada DESC, x.fecha, x.numero)
                     FROM act x WHERE x.usuario_id = u.id), '[]'),
         coalesce((SELECT jsonb_agg(to_jsonb(y) - 'usuario_id' ORDER BY y.turnado_en)
                     FROM fol y WHERE y.usuario_id = u.id), '[]')
    FROM usuarios u
   WHERE EXISTS (SELECT 1 FROM act x WHERE x.usuario_id = u.id)
      OR EXISTS (SELECT 1 FROM fol y WHERE y.usuario_id = u.id)
$$;

-- Deja constancia de un envío (o de su falla) para un lote de actuaciones y folios.
-- Un 'enviado' nunca se degrada a 'fallido'.
CREATE FUNCTION robot_registrar_alertas(
  p_usuario      uuid,
  p_canal        canal_alerta,
  p_estado       estado_envio,
  p_actuaciones  uuid[] DEFAULT '{}',
  p_folios       uuid[] DEFAULT '{}',
  p_id_proveedor text DEFAULT NULL,
  p_error        text DEFAULT NULL
) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_n integer := 0; v_m integer;
BEGIN
  INSERT INTO notificaciones (usuario_id, expediente_id, actuacion_id, evento, canal, estado, id_proveedor, error, enviada_en)
  SELECT p_usuario,
         (SELECT e.id FROM expedientes e
            JOIN membresias m ON m.despacho_id = e.despacho_id AND m.usuario_id = p_usuario
           WHERE e.asunto_id = a.asunto_id LIMIT 1),
         a.id, 'actuacion_nueva', p_canal, p_estado, p_id_proveedor, left(p_error, 500),
         CASE WHEN p_estado = 'enviado' THEN now() END
    FROM actuaciones a WHERE a.id = ANY (coalesce(p_actuaciones, '{}'))
  ON CONFLICT ON CONSTRAINT notificaciones_unica DO UPDATE
     SET estado = EXCLUDED.estado, id_proveedor = EXCLUDED.id_proveedor, error = EXCLUDED.error, enviada_en = EXCLUDED.enviada_en
   WHERE notificaciones.estado <> 'enviado';
  GET DIAGNOSTICS v_n = ROW_COUNT;

  INSERT INTO notificaciones (usuario_id, expediente_id, folio_id, evento, canal, estado, id_proveedor, error, enviada_en)
  SELECT p_usuario, f.expediente_id, f.id, 'folio_turnado', p_canal, p_estado, p_id_proveedor, left(p_error, 500),
         CASE WHEN p_estado = 'enviado' THEN now() END
    FROM folios f WHERE f.id = ANY (coalesce(p_folios, '{}'))
  ON CONFLICT ON CONSTRAINT notificaciones_unica DO UPDATE
     SET estado = EXCLUDED.estado, id_proveedor = EXCLUDED.id_proveedor, error = EXCLUDED.error, enviada_en = EXCLUDED.enviada_en
   WHERE notificaciones.estado <> 'enviado';
  GET DIAGNOSTICS v_m = ROW_COUNT;
  RETURN v_n + v_m;
END $$;

REVOKE ALL ON FUNCTION robot_alertas_pendientes, robot_registrar_alertas FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION robot_alertas_pendientes, robot_registrar_alertas TO service_role;

-- El rescate también relanza si la corrida terminó y quedaron avisos sin entregar.
CREATE OR REPLACE FUNCTION rescatar_barrido(p_corrida timestamptz) RETURNS bigint
LANGUAGE sql SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT lanzar_barrido(p_corrida)
  WHERE EXISTS (SELECT 1 FROM robot_asuntos_pendientes(p_corrida, 1))
     OR EXISTS (SELECT 1 FROM robot_folios_pendientes(p_corrida, 1))
     OR EXISTS (SELECT 1 FROM robot_alertas_pendientes())
$$;
