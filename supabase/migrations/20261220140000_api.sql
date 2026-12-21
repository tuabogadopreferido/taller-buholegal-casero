-- =====================================================================
-- API para agentes.
--
-- La Edge Function `api` recibe una llave (encabezado x-api-key), la reduce a su
-- huella SHA-256 y pregunta aquí a quién pertenece. La llave nunca se guarda: solo
-- su huella. Cada llave actúa a nombre de un usuario en un despacho, con las mismas
-- reglas que ese usuario tendría en la app: las altas y bajas pasan por las funciones
-- de siempre (alta_expediente, alta_folio…), con la identidad de ese usuario.
--
-- Todo lo de aquí es solo para el rol de servicio: ni la app ni un usuario lo ven.
-- =====================================================================

CREATE TABLE api_llaves (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nombre        text NOT NULL,                    -- para quién es: "Agentes del despacho"
  huella        text NOT NULL UNIQUE,             -- SHA-256 de la llave, en hexadecimal
  despacho_id   uuid NOT NULL REFERENCES despachos(id) ON DELETE CASCADE,
  usuario_id    uuid NOT NULL REFERENCES usuarios(id)  ON DELETE CASCADE,
  activa        boolean NOT NULL DEFAULT true,
  creada_en     timestamptz NOT NULL DEFAULT now(),
  ultimo_uso_en timestamptz
);
CREATE TABLE api_intentos (                       -- llaves rechazadas, para frenar la fuerza bruta
  ip text NOT NULL,
  en timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX api_intentos_en_idx ON api_intentos (en);
ALTER TABLE api_llaves   ENABLE ROW LEVEL SECURITY;
ALTER TABLE api_intentos ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON api_llaves, api_intentos FROM PUBLIC, anon, authenticated;

-- Valida la llave. Tras 10 rechazos de una misma dirección en 15 minutos, o 200 de
-- cualquier origen, deja de comprobar llaves durante ese lapso.
CREATE FUNCTION api_entrar(p_huella text, p_ip text DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE k api_llaves; v_ip text := coalesce(nullif(btrim(p_ip), ''), 'desconocida');
BEGIN
  DELETE FROM api_intentos WHERE en < now() - interval '1 day';
  IF (SELECT count(*) FROM api_intentos WHERE ip = v_ip AND en > now() - interval '15 minutes') >= 10
     OR (SELECT count(*) FROM api_intentos WHERE en > now() - interval '15 minutes') >= 200 THEN
    RETURN jsonb_build_object('ok', false, 'bloqueado', true);
  END IF;
  SELECT * INTO k FROM api_llaves WHERE huella = lower(p_huella) AND activa;
  IF k.id IS NULL THEN
    INSERT INTO api_intentos (ip) VALUES (v_ip);
    RETURN jsonb_build_object('ok', false, 'bloqueado', false);
  END IF;
  UPDATE api_llaves SET ultimo_uso_en = now() WHERE id = k.id;
  RETURN jsonb_build_object('ok', true, 'usuario_id', k.usuario_id, 'despacho_id', k.despacho_id, 'llave', k.nombre);
END $$;

-- Pone la identidad del usuario de la llave para el resto de la transacción.
CREATE FUNCTION api_actuar_como(p_usuario uuid) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT set_config('request.jwt.claims', json_build_object('sub', p_usuario, 'role', 'authenticated')::text, true)
$$;

-- ---------- Órganos ----------
-- Busca órganos vigentes cuyo nombre contenga todas las palabras dadas, sin acentos.
CREATE FUNCTION api_organos(p_q text, p_limite integer DEFAULT 20) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT coalesce(jsonb_agg(x ORDER BY x->>'nombre'), '[]') FROM (
    SELECT jsonb_build_object('id', o.id, 'nombre', o.nombre, 'tipo', o.tipo, 'circuito', c.nombre) AS x
      FROM organos o LEFT JOIN circuitos c ON c.id = o.circuito_id
     WHERE o.activo
       AND NOT EXISTS (SELECT 1 FROM unnest(string_to_array(normalizar_nombre(p_q), ' ')) w
                        WHERE w <> '' AND normalizar_nombre(o.nombre) NOT LIKE '%' || w || '%')
     ORDER BY o.nombre LIMIT least(greatest(p_limite, 1), 100)) s
$$;

-- ---------- Expedientes ----------
CREATE FUNCTION api_ficha_expediente(p_expediente uuid, p_actuaciones integer DEFAULT 0) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT jsonb_build_object(
    'id', e.id, 'nombre', e.nombre_interno, 'numero', s.numero, 'tipo', s.tipo,
    'organo_id', o.id, 'organo', o.nombre, 'neun', s.neun, 'acto_reclamado', s.acto_reclamado,
    'estado', CASE WHEN e.archivado_en IS NOT NULL THEN 'archivado' WHEN e.monitoreo_activo THEN 'activo' ELSE 'en_pausa' END,
    'tanda', s.tanda, 'localizado_en_sise', s.localizado, 'url_sise', s.url_sise,
    'ultima_revision_en', s.ultima_revision_en, 'ultima_actuacion', s.ultima_actuacion_en,
    'total_actuaciones', (SELECT count(*) FROM actuaciones a WHERE a.asunto_id = s.id),
    'alta_en', e.creado_en, 'archivado_en', e.archivado_en)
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

-- Resuelve una referencia a expedientes del despacho: su id, o su número ("1418/2026"),
-- que se puede acotar con el órgano y el tipo. Devuelve todos los que coinciden.
CREATE FUNCTION api_buscar_expedientes(p_despacho uuid, p_ref text, p_organo integer DEFAULT NULL, p_tipo text DEFAULT NULL)
RETURNS SETOF uuid
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT e.id FROM expedientes e JOIN asuntos s ON s.id = e.asunto_id
   WHERE e.despacho_id = p_despacho
     AND (e.id::text = lower(btrim(p_ref))
          OR (s.numero_normalizado = regexp_replace(regexp_replace(btrim(p_ref), '\s', '', 'g'), '^0+', '')
              AND (p_organo IS NULL OR s.organo_id = p_organo)
              AND (p_tipo IS NULL OR s.tipo::text = p_tipo)))
$$;

-- Exactamente uno, o un error que el agente puede leer.
CREATE FUNCTION api_un_expediente(p_despacho uuid, p_ref text, p_organo integer DEFAULT NULL, p_tipo text DEFAULT NULL) RETURNS uuid
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v uuid[];
BEGIN
  SELECT array_agg(x) INTO v FROM api_buscar_expedientes(p_despacho, p_ref, p_organo, p_tipo) x;
  IF v IS NULL THEN
    RAISE EXCEPTION 'No hay un expediente «%» en este despacho', p_ref USING ERRCODE = 'P0002';
  ELSIF array_length(v, 1) > 1 THEN
    RAISE EXCEPTION 'Hay % expedientes con el número «%»; indica organo_id o tipo, o usa el id', array_length(v, 1), p_ref
      USING ERRCODE = '21000', DETAIL = (SELECT jsonb_agg(api_ficha_expediente(i))::text FROM unnest(v) i);
  END IF;
  RETURN v[1];
END $$;

CREATE FUNCTION api_expedientes(p_despacho uuid, p_estado text DEFAULT 'activos', p_q text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT coalesce(jsonb_agg(api_ficha_expediente(e.id) ORDER BY e.creado_en DESC), '[]')
    FROM expedientes e JOIN asuntos s ON s.id = e.asunto_id JOIN organos o ON o.id = s.organo_id
   WHERE e.despacho_id = p_despacho
     AND CASE coalesce(p_estado, 'activos')
           WHEN 'activos'    THEN e.archivado_en IS NULL
           WHEN 'archivados' THEN e.archivado_en IS NOT NULL
           ELSE true END
     AND (nullif(btrim(p_q), '') IS NULL
          OR normalizar_nombre(e.nombre_interno || ' ' || s.numero || ' ' || o.nombre) LIKE '%' || normalizar_nombre(p_q) || '%')
$$;

-- Alta. Si el despacho ya tenía ese expediente archivado, lo reactiva.
CREATE FUNCTION api_alta_expediente(
  p_usuario uuid, p_despacho uuid, p_organo integer, p_tipo text, p_numero text, p_nombre text, p_quejoso text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_exp uuid; v_num text := regexp_replace(regexp_replace(btrim(coalesce(p_numero, '')), '\s', '', 'g'), '^0+', '');
BEGIN
  IF p_tipo IS NULL OR p_tipo NOT IN (SELECT unnest(enum_range(NULL::tipo_asunto))::text) THEN
    RAISE EXCEPTION 'tipo debe ser uno de: %', array_to_string(enum_range(NULL::tipo_asunto), ', ') USING ERRCODE = '22023';
  END IF;
  IF nullif(btrim(coalesce(p_nombre, '')), '') IS NULL THEN
    RAISE EXCEPTION 'Falta nombre: cómo llama el despacho a este expediente' USING ERRCODE = '22023';
  END IF;
  PERFORM api_actuar_como(p_usuario);
  SELECT e.id INTO v_exp FROM expedientes e JOIN asuntos s ON s.id = e.asunto_id
   WHERE e.despacho_id = p_despacho AND s.organo_id = p_organo AND s.tipo::text = p_tipo AND s.numero_normalizado = v_num
     AND e.archivado_en IS NOT NULL;
  IF v_exp IS NOT NULL THEN
    UPDATE expedientes SET archivado_en = NULL, monitoreo_activo = true, nombre_interno = btrim(p_nombre) WHERE id = v_exp;
    INSERT INTO bitacora (despacho_id, usuario_id, accion, entidad, entidad_id, datos)
    VALUES (p_despacho, p_usuario, 'expediente.reactiva', 'expedientes', v_exp::text, jsonb_build_object('via', 'api'));
    RETURN api_ficha_expediente(v_exp) || jsonb_build_object('reactivado', true);
  END IF;
  v_exp := alta_expediente(p_despacho, p_organo, p_tipo::tipo_asunto, p_numero, btrim(p_nombre), NULL, NULL, p_quejoso);
  RETURN api_ficha_expediente(v_exp) || jsonb_build_object('reactivado', false);
END $$;

-- Baja: se archiva y deja de monitorearse. No se borra nada; un alta posterior lo reactiva.
CREATE FUNCTION api_baja_expediente(p_usuario uuid, p_despacho uuid, p_ref text, p_organo integer DEFAULT NULL, p_tipo text DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_exp uuid := api_un_expediente(p_despacho, p_ref, p_organo, p_tipo);
BEGIN
  PERFORM api_actuar_como(p_usuario);
  IF NOT puede_editar_expediente(v_exp) THEN
    RAISE EXCEPTION 'El usuario de esta llave no puede dar de baja ese expediente' USING ERRCODE = '42501';
  END IF;
  UPDATE expedientes SET archivado_en = coalesce(archivado_en, now()), monitoreo_activo = false WHERE id = v_exp;
  INSERT INTO bitacora (despacho_id, usuario_id, accion, entidad, entidad_id, datos)
  VALUES (p_despacho, p_usuario, 'expediente.baja', 'expedientes', v_exp::text, jsonb_build_object('via', 'api'));
  RETURN api_ficha_expediente(v_exp);
END $$;

-- Asuntos que corresponden a una lista de referencias, para la búsqueda manual.
CREATE FUNCTION api_asuntos_de(p_despacho uuid, p_refs text[]) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT coalesce(jsonb_agg(jsonb_build_object('ref', r,
           'expedientes', (SELECT coalesce(jsonb_agg(jsonb_build_object('expediente_id', e.id, 'asunto_id', e.asunto_id, 'archivado', e.archivado_en IS NOT NULL)), '[]')
                             FROM api_buscar_expedientes(p_despacho, r) x JOIN expedientes e ON e.id = x))), '[]')
    FROM unnest(p_refs) r
$$;

-- ---------- Folios ----------
CREATE FUNCTION api_ficha_folio(p_folio uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT jsonb_build_object('id', f.id, 'folio', f.folio, 'nombre', f.nombre_interno, 'quejoso', f.quejoso,
    'estado', CASE WHEN f.archivado_en IS NOT NULL THEN 'archivado' ELSE f.estado::text END,
    'fecha_registro', f.fecha_registro, 'occ', f.occ, 'organo', f.organo_nombre, 'tipo_asunto', f.tipo_asunto_pjf,
    'numero_expediente', f.numero_expediente, 'expediente_id', f.expediente_id, 'pendiente_de', f.pendiente_de,
    'turnado_en', f.turnado_en, 'ultima_consulta_en', f.ultima_revision_en, 'ultimo_error', f.ultimo_error,
    'alta_en', f.creado_en, 'archivado_en', f.archivado_en)
    FROM folios f WHERE f.id = p_folio
$$;

CREATE FUNCTION api_un_folio(p_despacho uuid, p_ref text) RETURNS uuid
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v uuid;
BEGIN
  SELECT f.id INTO v FROM folios f
   WHERE f.despacho_id = p_despacho
     AND (f.id::text = lower(btrim(p_ref)) OR f.folio = regexp_replace(btrim(p_ref), '\s', '', 'g'));
  IF v IS NULL THEN RAISE EXCEPTION 'No hay un folio «%» en este despacho', p_ref USING ERRCODE = 'P0002'; END IF;
  RETURN v;
END $$;

CREATE FUNCTION api_folios(p_despacho uuid, p_estado text DEFAULT 'activos') RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT coalesce(jsonb_agg(api_ficha_folio(f.id) ORDER BY f.creado_en DESC), '[]')
    FROM folios f
   WHERE f.despacho_id = p_despacho
     AND CASE coalesce(p_estado, 'activos')
           WHEN 'activos'    THEN f.archivado_en IS NULL
           WHEN 'archivados' THEN f.archivado_en IS NOT NULL
           ELSE true END
$$;

CREATE FUNCTION api_alta_folio(p_usuario uuid, p_despacho uuid, p_folio text, p_nombre text, p_quejoso text DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v uuid; v_folio text := regexp_replace(btrim(coalesce(p_folio, '')), '\s', '', 'g');
BEGIN
  IF nullif(btrim(coalesce(p_nombre, '')), '') IS NULL THEN
    RAISE EXCEPTION 'Falta nombre: cómo llama el despacho a esta demanda' USING ERRCODE = '22023';
  END IF;
  PERFORM api_actuar_como(p_usuario);
  SELECT id INTO v FROM folios WHERE despacho_id = p_despacho AND folio = v_folio AND archivado_en IS NOT NULL;
  IF v IS NOT NULL THEN
    UPDATE folios SET archivado_en = NULL, nombre_interno = btrim(p_nombre) WHERE id = v;
    RETURN api_ficha_folio(v) || jsonb_build_object('reactivado', true);
  END IF;
  v := alta_folio(p_despacho, p_folio, btrim(p_nombre), NULL, NULL, p_quejoso);
  RETURN api_ficha_folio(v) || jsonb_build_object('reactivado', false);
END $$;

CREATE FUNCTION api_baja_folio(p_usuario uuid, p_despacho uuid, p_ref text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v uuid := api_un_folio(p_despacho, p_ref);
BEGIN
  PERFORM api_actuar_como(p_usuario);
  PERFORM folio_actualizar(v, true, NULL);
  RETURN api_ficha_folio(v);
END $$;

-- ---------- Novedades y estado ----------
-- Actuaciones detectadas desde una fecha en los expedientes activos (sin cargas iniciales).
CREATE FUNCTION api_novedades(p_despacho uuid, p_desde timestamptz DEFAULT NULL) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  WITH primera AS (
    SELECT r.asunto_id, min(r.terminada_en) AS en FROM revisiones r
     WHERE r.resultado IN ('sin_cambios', 'con_novedades') GROUP BY r.asunto_id)
  SELECT coalesce(jsonb_agg(jsonb_build_object(
           'expediente_id', e.id, 'nombre', e.nombre_interno, 'numero', s.numero, 'tipo', s.tipo, 'organo', o.nombre,
           'actuacion_id', a.id, 'fecha', a.fecha, 'titulo', a.titulo, 'sintesis', a.sintesis, 'resumen', a.resumen,
           'destacada', actuacion_destacada(a.tipo, a.clase), 'detectado_en', a.detectado_en)
           ORDER BY a.detectado_en DESC, a.fecha DESC), '[]')
    FROM expedientes e
    JOIN asuntos s     ON s.id = e.asunto_id
    JOIN organos o     ON o.id = s.organo_id
    JOIN actuaciones a ON a.asunto_id = s.id
    JOIN primera pr    ON pr.asunto_id = s.id AND a.detectado_en > pr.en
   WHERE e.despacho_id = p_despacho AND e.archivado_en IS NULL
     AND a.detectado_en > coalesce(p_desde, now() - interval '24 hours')
$$;

CREATE FUNCTION api_estado(p_despacho uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT jsonb_build_object(
    'expedientes_activos',  (SELECT count(*) FROM expedientes WHERE despacho_id = p_despacho AND archivado_en IS NULL AND monitoreo_activo),
    'expedientes_en_pausa', (SELECT count(*) FROM expedientes WHERE despacho_id = p_despacho AND archivado_en IS NULL AND NOT monitoreo_activo),
    'expedientes_archivados', (SELECT count(*) FROM expedientes WHERE despacho_id = p_despacho AND archivado_en IS NOT NULL),
    'por_tanda', (SELECT jsonb_object_agg(t, n) FROM (
                    SELECT t::text, (SELECT count(*) FROM expedientes e JOIN asuntos s ON s.id = e.asunto_id
                                      WHERE e.despacho_id = p_despacho AND e.archivado_en IS NULL AND e.monitoreo_activo AND s.tanda = t) AS n
                      FROM generate_series(0, 2) t) x),
    'folios_en_espera', (SELECT count(*) FROM folios WHERE despacho_id = p_despacho AND archivado_en IS NULL AND expediente_id IS NULL),
    'ultima_revision_en', (SELECT max(s.ultima_revision_en) FROM expedientes e JOIN asuntos s ON s.id = e.asunto_id WHERE e.despacho_id = p_despacho),
    'revisiones_24h', (SELECT jsonb_object_agg(resultado, n) FROM (
                         SELECT r.resultado::text, count(*) AS n FROM revisiones r JOIN expedientes e ON e.asunto_id = r.asunto_id
                          WHERE e.despacho_id = p_despacho AND r.iniciada_en > now() - interval '24 hours' GROUP BY 1) y),
    'horario', jsonb_build_object('zona', 'UTC-6', 'manana', jsonb_build_array('10:00', '10:30', '11:00'), 'tarde', jsonb_build_array('19:00', '19:30', '20:00')))
$$;

REVOKE ALL ON FUNCTION api_entrar, api_actuar_como, api_organos, api_ficha_expediente, api_buscar_expedientes, api_un_expediente,
  api_expedientes, api_alta_expediente, api_baja_expediente, api_asuntos_de, api_ficha_folio, api_un_folio, api_folios,
  api_alta_folio, api_baja_folio, api_novedades, api_estado FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION api_entrar, api_organos, api_ficha_expediente, api_un_expediente, api_expedientes, api_alta_expediente,
  api_baja_expediente, api_asuntos_de, api_ficha_folio, api_un_folio, api_folios, api_alta_folio, api_baja_folio,
  api_novedades, api_estado TO service_role;

-- Las fechas salen en la hora del centro de México (UTC-6, sin horario de verano).
ALTER FUNCTION api_ficha_expediente(uuid, integer) SET timezone = 'America/Mexico_City';
ALTER FUNCTION api_ficha_folio(uuid)               SET timezone = 'America/Mexico_City';
ALTER FUNCTION api_novedades(uuid, timestamptz)    SET timezone = 'America/Mexico_City';
ALTER FUNCTION api_estado(uuid)                    SET timezone = 'America/Mexico_City';
