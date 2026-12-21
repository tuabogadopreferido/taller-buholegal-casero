-- =====================================================================
-- Tres tandas por turno y aviso por correo con resumen.
--
-- TANDAS. La cartera se reparte en tres tandas (0, 1 y 2). Cada turno, mañana y
-- tarde, corre una tanda cada media hora: así ninguna corrida carga con todos los
-- expedientes y la carga sobre el SISE queda repartida. Cada expediente se sigue
-- revisando dos veces al día. Un asunto nuevo entra a la tanda menos llena, y
-- reequilibrar_tandas() corrige el desbalance que dejan las bajas.
--
-- CORREO. Además del mensaje por WhatsApp o Telegram, el usuario puede pedir un
-- correo por corrida. El correo lleva, por cada actuación, el resumen que redacta
-- el robot y el texto publicado. Mensaje y correo son independientes: cada uno se
-- da por entregado por separado.
-- =====================================================================

-- ---------- Tandas ----------
ALTER TABLE asuntos ADD COLUMN IF NOT EXISTS tanda smallint NOT NULL DEFAULT 0 CHECK (tanda BETWEEN 0 AND 2);
CREATE INDEX IF NOT EXISTS asuntos_tanda_idx ON asuntos (tanda);

CREATE FUNCTION asunto_en_monitoreo(p_asunto uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT EXISTS (SELECT 1 FROM expedientes e WHERE e.asunto_id = p_asunto AND e.monitoreo_activo AND e.archivado_en IS NULL)
$$;

-- Reparto inicial: ordenados por órgano y número, uno a cada tanda por turno. Los
-- expedientes de un mismo juzgado quedan repartidos entre las tres.
WITH m AS (
  SELECT a.id, (row_number() OVER (ORDER BY a.organo_id, a.numero) - 1) % 3 AS t
    FROM asuntos a WHERE asunto_en_monitoreo(a.id))
UPDATE asuntos SET tanda = m.t FROM m WHERE asuntos.id = m.id;

CREATE FUNCTION tanda_menos_llena() RETURNS smallint
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT t::smallint
    FROM generate_series(0, 2) t
    LEFT JOIN (SELECT a.tanda, count(*) AS n FROM asuntos a WHERE asunto_en_monitoreo(a.id) GROUP BY a.tanda) c ON c.tanda = t
   ORDER BY coalesce(c.n, 0), t LIMIT 1
$$;

CREATE FUNCTION asignar_tanda() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
BEGIN
  NEW.tanda := tanda_menos_llena();
  RETURN NEW;
END $$;
CREATE TRIGGER asuntos_asignar_tanda BEFORE INSERT ON asuntos FOR EACH ROW EXECUTE FUNCTION asignar_tanda();

-- Pasa asuntos de la tanda más llena a la más vacía hasta que difieran en uno como máximo.
CREATE FUNCTION reequilibrar_tandas() RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_max smallint; v_min smallint; v_nmax integer; v_nmin integer; v_movidos integer := 0;
BEGIN
  LOOP
    SELECT t, n INTO v_max, v_nmax FROM (
      SELECT t::smallint, (SELECT count(*) FROM asuntos a WHERE a.tanda = t AND asunto_en_monitoreo(a.id)) AS n
        FROM generate_series(0, 2) t) x ORDER BY n DESC, t LIMIT 1;
    SELECT t, n INTO v_min, v_nmin FROM (
      SELECT t::smallint, (SELECT count(*) FROM asuntos a WHERE a.tanda = t AND asunto_en_monitoreo(a.id)) AS n
        FROM generate_series(0, 2) t) x ORDER BY n, t LIMIT 1;
    EXIT WHEN v_nmax - v_nmin <= 1;
    UPDATE asuntos SET tanda = v_min
     WHERE id = (SELECT a.id FROM asuntos a WHERE a.tanda = v_max AND asunto_en_monitoreo(a.id)
                  ORDER BY a.ultima_revision_en DESC NULLS LAST LIMIT 1);
    v_movidos := v_movidos + 1;
  END LOOP;
  RETURN v_movidos;
END $$;

-- La cola del robot acepta la tanda. Sin tanda, toda la cartera (revisión manual y pruebas).
DROP FUNCTION robot_asuntos_pendientes(timestamptz, integer, uuid);
CREATE FUNCTION robot_asuntos_pendientes(p_corrida timestamptz, p_limite integer DEFAULT 500, p_asunto uuid DEFAULT NULL, p_tanda smallint DEFAULT NULL)
RETURNS TABLE (asunto_id uuid, organo_id integer, tipo tipo_asunto, numero text, huellas text[], sin_sintesis text[])
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT a.id, a.organo_id, a.tipo, a.numero,
         coalesce((SELECT array_agg(ac.huella) FROM actuaciones ac WHERE ac.asunto_id = a.id), '{}'),
         coalesce((SELECT array_agg(ac.huella ORDER BY ac.fecha DESC) FROM actuaciones ac
                    WHERE ac.asunto_id = a.id AND ac.sintesis IS NULL AND ac.tipo <> 'sentencia'), '{}')
    FROM asuntos a
   WHERE (p_asunto IS NOT NULL AND a.id = p_asunto)
      OR (p_asunto IS NULL
          AND asunto_en_monitoreo(a.id)
          AND (p_tanda IS NULL OR a.tanda = p_tanda)
          AND (a.ultima_revision_en IS NULL OR a.ultima_revision_en < p_corrida))
   ORDER BY a.ultima_revision_en NULLS FIRST
   LIMIT p_limite
$$;

-- El lanzamiento lleva la tanda. Va en plpgsql para que su cuerpo (pg_net y Vault)
-- solo se resuelva al ejecutarse.
DROP FUNCTION IF EXISTS rescatar_barrido(timestamptz);
DROP FUNCTION IF EXISTS lanzar_barrido(timestamptz);
CREATE FUNCTION lanzar_barrido(p_corrida timestamptz DEFAULT now(), p_tanda smallint DEFAULT NULL) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
BEGIN
  RETURN net.http_post(
    url     := 'https://purcqpuwycrqccrfongr.supabase.co/functions/v1/barrido-sise',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-barrido-token', robot_token()),
    body    := jsonb_build_object('modo', 'programado', 'corrida', to_json(p_corrida) #>> '{}', 'tanda', p_tanda),
    timeout_milliseconds := 15000);
END $$;

-- ---------- Correo y resumen ----------
ALTER TABLE actuaciones ADD COLUMN IF NOT EXISTS resumen text;            -- redactado por el robot
ALTER TABLE actuaciones ADD COLUMN IF NOT EXISTS resumen_modelo text;     -- con qué modelo

CREATE FUNCTION robot_guardar_resumenes(p_resumenes jsonb, p_modelo text) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_n integer;
BEGIN
  UPDATE actuaciones a SET resumen = left(r.resumen, 1200), resumen_modelo = p_modelo
    FROM jsonb_to_recordset(coalesce(p_resumenes, '[]')) AS r(actuacion_id uuid, resumen text)
   WHERE a.id = r.actuacion_id AND nullif(btrim(r.resumen), '') IS NOT NULL;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n;
END $$;

-- Lo que falta avisar, por usuario. Cada renglón dice por qué vía falta:
--   por_mensaje → WhatsApp o Telegram (uno de los dos basta)
--   por_correo  → correo electrónico
DROP FUNCTION robot_alertas_pendientes();
CREATE FUNCTION robot_alertas_pendientes() RETURNS TABLE (
  usuario_id uuid, nombre text, email text, whatsapp text, telegram_chat_id text, canales text[],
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
  ), act0 AS (             -- una fila por usuario, actuación y canal pedido
    SELECT p.usuario_id, a.id AS actuacion_id, e.id AS expediente_id, e.nombre_interno, p.canal
      FROM pref p
      JOIN expedientes e ON e.despacho_id = p.despacho_id AND e.monitoreo_activo AND e.archivado_en IS NULL
                        AND (p.expediente_id IS NULL OR p.expediente_id = e.id)
      JOIN actuaciones a ON a.asunto_id = e.asunto_id AND a.detectado_en > p.creada_en
      JOIN primera pr    ON pr.asunto_id = a.asunto_id AND a.detectado_en > pr.en
     WHERE (p.evento = 'actuacion_nueva'
            OR (p.evento = 'sentencia_o_suspension' AND actuacion_destacada(a.tipo, a.clase)))
       AND (p.rol = 'administrador' OR p.alcance = 'toda'
            OR EXISTS (SELECT 1 FROM expediente_usuarios eu WHERE eu.expediente_id = e.id AND eu.usuario_id = p.usuario_id))
  ), act1 AS (
    SELECT x.usuario_id, x.actuacion_id, min(x.expediente_id::text)::uuid AS expediente_id, min(x.nombre_interno) AS nombre_interno,
           bool_or(x.canal IN ('whatsapp', 'telegram')) AND NOT EXISTS (
             SELECT 1 FROM notificaciones n WHERE n.usuario_id = x.usuario_id AND n.actuacion_id = x.actuacion_id
                AND n.estado = 'enviado' AND n.canal IN ('whatsapp', 'telegram')) AS por_mensaje,
           bool_or(x.canal = 'correo') AND NOT EXISTS (
             SELECT 1 FROM notificaciones n WHERE n.usuario_id = x.usuario_id AND n.actuacion_id = x.actuacion_id
                AND n.estado = 'enviado' AND n.canal = 'correo') AS por_correo
      FROM act0 x GROUP BY x.usuario_id, x.actuacion_id
  ), act AS (
    SELECT y.usuario_id, y.actuacion_id, y.expediente_id, y.nombre_interno, y.por_mensaje, y.por_correo,
           s.numero, s.tipo::text AS tipo_asunto, o.nombre_corto AS organo,
           a.fecha, a.titulo, a.sintesis, a.resumen, a.detectado_en, actuacion_destacada(a.tipo, a.clase) AS destacada
      FROM act1 y
      JOIN actuaciones a ON a.id = y.actuacion_id
      JOIN asuntos s     ON s.id = a.asunto_id
      JOIN organos o     ON o.id = s.organo_id
     WHERE y.por_mensaje OR y.por_correo
  ), fol0 AS (
    SELECT p.usuario_id, f.id AS folio_id, p.canal
      FROM pref p
      JOIN folios f ON f.despacho_id = p.despacho_id AND f.estado = 'turnado' AND f.archivado_en IS NULL
                   AND f.turnado_en > p.creada_en
     WHERE p.evento = 'folio_turnado' AND p.expediente_id IS NULL
       AND (p.rol = 'administrador' OR p.alcance = 'toda' OR p.usuario_id IN (f.responsable_id, f.creado_por))
  ), fol1 AS (
    SELECT x.usuario_id, x.folio_id,
           bool_or(x.canal IN ('whatsapp', 'telegram')) AND NOT EXISTS (
             SELECT 1 FROM notificaciones n WHERE n.usuario_id = x.usuario_id AND n.folio_id = x.folio_id
                AND n.estado = 'enviado' AND n.canal IN ('whatsapp', 'telegram')) AS por_mensaje,
           bool_or(x.canal = 'correo') AND NOT EXISTS (
             SELECT 1 FROM notificaciones n WHERE n.usuario_id = x.usuario_id AND n.folio_id = x.folio_id
                AND n.estado = 'enviado' AND n.canal = 'correo') AS por_correo
      FROM fol0 x GROUP BY x.usuario_id, x.folio_id
  ), fol AS (
    SELECT y.usuario_id, y.folio_id, y.por_mensaje, y.por_correo, f.folio, f.nombre_interno, f.organo_nombre, f.tipo_asunto_pjf,
           f.numero_expediente, f.expediente_id IS NOT NULL AS en_monitoreo, f.pendiente_de, f.turnado_en
      FROM fol1 y JOIN folios f ON f.id = y.folio_id
     WHERE y.por_mensaje OR y.por_correo
  )
  SELECT u.id, u.nombre, u.email::text, u.whatsapp, u.telegram_chat_id,
         (SELECT array_agg(DISTINCT p.canal::text) FROM pref p WHERE p.usuario_id = u.id),
         coalesce((SELECT jsonb_agg(to_jsonb(x) - 'usuario_id' ORDER BY x.destacada DESC, x.fecha, x.numero)
                     FROM act x WHERE x.usuario_id = u.id), '[]'),
         coalesce((SELECT jsonb_agg(to_jsonb(y) - 'usuario_id' ORDER BY y.turnado_en)
                     FROM fol y WHERE y.usuario_id = u.id), '[]')
    FROM usuarios u
   WHERE EXISTS (SELECT 1 FROM act x WHERE x.usuario_id = u.id)
      OR EXISTS (SELECT 1 FROM fol y WHERE y.usuario_id = u.id)
$$;

-- El rescate relanza la tanda si le quedaron asuntos, folios o avisos sin entregar.
CREATE FUNCTION rescatar_barrido(p_corrida timestamptz, p_tanda smallint DEFAULT NULL) RETURNS bigint
LANGUAGE sql SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT lanzar_barrido(p_corrida, p_tanda)
  WHERE EXISTS (SELECT 1 FROM robot_asuntos_pendientes(p_corrida, 1, NULL, p_tanda))
     OR EXISTS (SELECT 1 FROM robot_folios_pendientes(p_corrida, 1))
     OR EXISTS (SELECT 1 FROM robot_alertas_pendientes())
$$;

REVOKE ALL ON FUNCTION robot_asuntos_pendientes, robot_alertas_pendientes, robot_guardar_resumenes, lanzar_barrido, rescatar_barrido,
                       reequilibrar_tandas, tanda_menos_llena, asignar_tanda, asunto_en_monitoreo FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION robot_asuntos_pendientes, robot_alertas_pendientes, robot_guardar_resumenes TO service_role;
