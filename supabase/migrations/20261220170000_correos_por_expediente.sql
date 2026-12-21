-- =====================================================================
-- Correos por expediente.
--
-- Además del usuario, cada expediente puede tener hasta cinco correos que reciben
-- los avisos de ESE expediente (un cliente, un corresponsal, un colega). Quien está
-- en varios expedientes recibe un solo correo por corrida con todos los suyos.
-- Esos destinatarios no tienen cuenta: su correo no lleva el nombre interno del
-- expediente ni la liga a la app. Solo reciben lo detectado después de su alta.
-- =====================================================================

CREATE TABLE expediente_correos (
  expediente_id uuid NOT NULL REFERENCES expedientes(id) ON DELETE CASCADE,
  email         extensions.citext NOT NULL CHECK (email::text ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  creado_por    uuid REFERENCES usuarios(id) ON DELETE SET NULL,
  creado_en     timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (expediente_id, email)
);
ALTER TABLE expediente_correos ENABLE ROW LEVEL SECURITY;
CREATE POLICY expediente_correos_ver ON expediente_correos FOR SELECT TO authenticated USING (puede_ver_expediente(expediente_id));
REVOKE ALL ON expediente_correos FROM PUBLIC, anon, authenticated;
GRANT SELECT ON expediente_correos TO authenticated;          -- los cambios van por función

-- Constancia de lo enviado a esos correos.
CREATE TABLE avisos_externos (
  id            bigserial PRIMARY KEY,
  expediente_id uuid NOT NULL REFERENCES expedientes(id) ON DELETE CASCADE,
  email         extensions.citext NOT NULL,
  actuacion_id  uuid NOT NULL REFERENCES actuaciones(id) ON DELETE CASCADE,
  estado        estado_envio NOT NULL DEFAULT 'pendiente',
  id_proveedor  text,
  error         text,
  sin_resumen   boolean NOT NULL DEFAULT false,
  creada_en     timestamptz NOT NULL DEFAULT now(),
  enviada_en    timestamptz,
  UNIQUE (email, actuacion_id)
);
ALTER TABLE avisos_externos ENABLE ROW LEVEL SECURITY;
CREATE POLICY avisos_externos_ver ON avisos_externos FOR SELECT TO authenticated USING (puede_ver_expediente(expediente_id));
REVOKE ALL ON avisos_externos FROM PUBLIC, anon, authenticated;
GRANT SELECT ON avisos_externos TO authenticated;

-- Fija la lista de correos de un expediente (la reemplaza). Hasta cinco.
-- Los que ya estaban conservan su fecha de alta; los nuevos reciben solo lo que se detecte desde ahora.
CREATE FUNCTION expediente_correos_guardar(p_expediente uuid, p_correos text[]) RETURNS text[]
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v text[]; v_malo text;
BEGIN
  IF NOT puede_editar_expediente(p_expediente) THEN
    RAISE EXCEPTION 'No puedes cambiar los correos de este expediente' USING ERRCODE = '42501';
  END IF;
  SELECT coalesce(array_agg(DISTINCT lower(btrim(c))), '{}') INTO v FROM unnest(coalesce(p_correos, '{}')) c WHERE btrim(coalesce(c, '')) <> '';
  IF array_length(v, 1) > 5 THEN
    RAISE EXCEPTION 'Un expediente admite hasta cinco correos; llegaron %', array_length(v, 1) USING ERRCODE = '22023';
  END IF;
  SELECT c INTO v_malo FROM unnest(v) c WHERE c !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' LIMIT 1;
  IF v_malo IS NOT NULL THEN RAISE EXCEPTION '«%» no es un correo válido', v_malo USING ERRCODE = '22023'; END IF;
  DELETE FROM expediente_correos WHERE expediente_id = p_expediente AND NOT (email::text = ANY (v));
  INSERT INTO expediente_correos (expediente_id, email, creado_por)
  SELECT p_expediente, c, usuario_actual() FROM unnest(v) c ON CONFLICT DO NOTHING;
  INSERT INTO bitacora (despacho_id, usuario_id, accion, entidad, entidad_id, datos)
  SELECT e.despacho_id, usuario_actual(), 'expediente.correos', 'expedientes', e.id::text, jsonb_build_object('correos', to_jsonb(v))
    FROM expedientes e WHERE e.id = p_expediente;
  RETURN ARRAY(SELECT c.email::text FROM expediente_correos c WHERE c.expediente_id = p_expediente ORDER BY c.creado_en, c.email);
END $$;
REVOKE ALL ON FUNCTION expediente_correos_guardar(uuid, text[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION expediente_correos_guardar(uuid, text[]) TO authenticated;

-- La ficha de la API trae los correos del expediente.
CREATE OR REPLACE FUNCTION api_ficha_expediente(p_expediente uuid, p_actuaciones integer DEFAULT 0) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions SET timezone = 'America/Mexico_City' AS $$
  SELECT jsonb_build_object(
    'id', e.id, 'nombre', e.nombre_interno, 'numero', s.numero, 'tipo', s.tipo,
    'organo_id', o.id, 'organo', o.nombre, 'neun', s.neun, 'acto_reclamado', s.acto_reclamado,
    'estado', CASE WHEN e.archivado_en IS NOT NULL THEN 'archivado' WHEN e.monitoreo_activo THEN 'activo' ELSE 'en_pausa' END,
    'tanda', s.tanda, 'localizado_en_sise', s.localizado, 'url_sise', s.url_sise,
    'ultima_revision_en', s.ultima_revision_en, 'ultima_actuacion', s.ultima_actuacion_en,
    'total_actuaciones', (SELECT count(*) FROM actuaciones a WHERE a.asunto_id = s.id),
    'alta_en', e.creado_en, 'archivado_en', e.archivado_en,
    'correos', coalesce((SELECT jsonb_agg(c.email::text ORDER BY c.creado_en, c.email) FROM expediente_correos c WHERE c.expediente_id = e.id), '[]'))
    || CASE WHEN p_actuaciones > 0 THEN jsonb_build_object('actuaciones', coalesce((
         SELECT jsonb_agg(z ORDER BY z->>'fecha' DESC, z->>'detectado_en' DESC) FROM (
           SELECT jsonb_build_object('id', a.id, 'fecha', a.fecha, 'tipo', a.tipo, 'clase', a.clase, 'titulo', a.titulo,
                                     'sintesis', a.sintesis, 'resumen', a.resumen, 'cuaderno', a.cuaderno,
                                     'url_documento', a.url_documento, 'detectado_en', a.detectado_en) AS z
             FROM actuaciones a WHERE a.asunto_id = s.id
            ORDER BY a.fecha DESC, a.detectado_en DESC LIMIT least(p_actuaciones, 500)) q), '[]'))
       ELSE '{}'::jsonb END
    FROM expedientes e JOIN asuntos s ON s.id = e.asunto_id JOIN organos o ON o.id = s.organo_id
   WHERE e.id = p_expediente
$$;

-- Lee o fija los correos por la API. Con p_correos en NULL solo lee.
CREATE FUNCTION api_correos_expediente(p_usuario uuid, p_despacho uuid, p_ref text, p_organo integer DEFAULT NULL, p_tipo text DEFAULT NULL,
                                       p_correos text[] DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_exp uuid := api_un_expediente(p_despacho, p_ref, p_organo, p_tipo);
BEGIN
  IF p_correos IS NOT NULL THEN
    PERFORM api_actuar_como(p_usuario);
    PERFORM expediente_correos_guardar(v_exp, p_correos);
  END IF;
  RETURN api_ficha_expediente(v_exp);
END $$;

-- Lo que falta mandar a los correos de cada expediente, agrupado por correo.
CREATE FUNCTION robot_avisos_externos_pendientes() RETURNS TABLE (email text, despacho text, actuaciones jsonb)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  WITH primera AS (
    SELECT r.asunto_id, min(r.terminada_en) AS en FROM revisiones r
     WHERE r.resultado IN ('sin_cambios', 'con_novedades') GROUP BY r.asunto_id)
  SELECT c.email::text, min(d.nombre),
         jsonb_agg(jsonb_build_object(
           'actuacion_id', a.id, 'expediente_id', e.id, 'nombre_interno', '', 'numero', s.numero, 'tipo_asunto', s.tipo::text,
           'organo', o.nombre_corto, 'fecha', a.fecha, 'titulo', a.titulo, 'sintesis', a.sintesis, 'resumen', a.resumen,
           'detectado_en', a.detectado_en, 'destacada', actuacion_destacada(a.tipo, a.clase)) ORDER BY s.numero, a.fecha)
    FROM expediente_correos c
    JOIN expedientes e ON e.id = c.expediente_id AND e.monitoreo_activo AND e.archivado_en IS NULL
    JOIN despachos d   ON d.id = e.despacho_id
    JOIN asuntos s     ON s.id = e.asunto_id
    JOIN organos o     ON o.id = s.organo_id
    JOIN actuaciones a ON a.asunto_id = s.id AND a.detectado_en > c.creado_en
    JOIN primera pr    ON pr.asunto_id = s.id AND a.detectado_en > pr.en
   WHERE NOT EXISTS (SELECT 1 FROM avisos_externos x WHERE x.email = c.email AND x.actuacion_id = a.id AND x.estado = 'enviado')
   GROUP BY c.email
$$;

CREATE FUNCTION robot_registrar_avisos_externos(p_email text, p_estado estado_envio, p_items jsonb, p_id_proveedor text DEFAULT NULL,
                                                p_error text DEFAULT NULL, p_sin_resumen uuid[] DEFAULT '{}') RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_n integer;
BEGIN
  INSERT INTO avisos_externos (expediente_id, email, actuacion_id, estado, id_proveedor, error, enviada_en, sin_resumen)
  SELECT i.expediente_id, p_email, i.actuacion_id, p_estado, p_id_proveedor, left(p_error, 500),
         CASE WHEN p_estado = 'enviado' THEN now() END,
         p_estado = 'enviado' AND i.actuacion_id = ANY (coalesce(p_sin_resumen, '{}'))
    FROM jsonb_to_recordset(coalesce(p_items, '[]')) AS i(expediente_id uuid, actuacion_id uuid)
  ON CONFLICT (email, actuacion_id) DO UPDATE
     SET estado = EXCLUDED.estado, id_proveedor = EXCLUDED.id_proveedor, error = EXCLUDED.error,
         enviada_en = EXCLUDED.enviada_en, sin_resumen = EXCLUDED.sin_resumen
   WHERE avisos_externos.estado <> 'enviado';
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n;
END $$;

-- El reintento de cada 10 minutos también mira estos avisos.
CREATE OR REPLACE FUNCTION lanzar_avisos() RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
BEGIN
  IF NOT EXISTS (
       SELECT 1 FROM robot_alertas_pendientes() p
        WHERE EXISTS (SELECT 1 FROM jsonb_array_elements(p.actuaciones) x WHERE (x->>'detectado_en')::timestamptz > now() - interval '24 hours')
           OR EXISTS (SELECT 1 FROM jsonb_array_elements(p.folios) y WHERE (y->>'turnado_en')::timestamptz > now() - interval '24 hours'))
     AND NOT EXISTS (
       SELECT 1 FROM robot_avisos_externos_pendientes() p, jsonb_array_elements(p.actuaciones) x
        WHERE (x->>'detectado_en')::timestamptz > now() - interval '24 hours') THEN
    RETURN NULL;
  END IF;
  RETURN net.http_post(
    url     := 'https://purcqpuwycrqccrfongr.supabase.co/functions/v1/barrido-sise',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-barrido-token', robot_token()),
    body    := jsonb_build_object('modo', 'avisos'),
    timeout_milliseconds := 15000);
END $$;

REVOKE ALL ON FUNCTION api_correos_expediente, robot_avisos_externos_pendientes, robot_registrar_avisos_externos FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION api_correos_expediente, robot_avisos_externos_pendientes, robot_registrar_avisos_externos TO service_role;
