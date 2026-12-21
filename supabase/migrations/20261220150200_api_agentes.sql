-- =====================================================================
-- API para agentes, segunda parte:
--   * una llave por agente, con llaves de administración que las crean y revocan;
--   * bitácora de lo que cada llave hace;
--   * pausar, reanudar y renombrar un expediente; renombrar un folio.
-- El alta masiva no necesita nada aquí: la función `api` da de alta uno por uno.
-- =====================================================================

ALTER TABLE api_llaves ADD COLUMN IF NOT EXISTS admin boolean NOT NULL DEFAULT false;   -- puede crear y revocar llaves

-- api_entrar devuelve además la llave y si es de administración.
CREATE OR REPLACE FUNCTION api_entrar(p_huella text, p_ip text DEFAULT NULL) RETURNS jsonb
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
  RETURN jsonb_build_object('ok', true, 'usuario_id', k.usuario_id, 'despacho_id', k.despacho_id,
                            'llave', k.nombre, 'llave_id', k.id, 'admin', k.admin);
END $$;

-- ---------- Llaves ----------
CREATE FUNCTION api_llaves_lista(p_despacho uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions, pg_catalog AS $$
  SELECT coalesce(jsonb_agg(jsonb_build_object('id', k.id, 'nombre', k.nombre, 'activa', k.activa, 'admin', k.admin,
                                               'creada_en', k.creada_en, 'ultimo_uso_en', k.ultimo_uso_en) ORDER BY k.creada_en), '[]')
    FROM api_llaves k WHERE k.despacho_id = p_despacho
$$;

CREATE FUNCTION api_llave_crear(p_usuario uuid, p_despacho uuid, p_nombre text, p_huella text, p_admin boolean DEFAULT false) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v uuid;
BEGIN
  IF nullif(btrim(coalesce(p_nombre, '')), '') IS NULL THEN
    RAISE EXCEPTION 'Falta nombre: para qué agente es la llave' USING ERRCODE = '22023';
  END IF;
  IF p_huella !~ '^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'Huella inválida' USING ERRCODE = '22023'; END IF;
  IF EXISTS (SELECT 1 FROM api_llaves WHERE despacho_id = p_despacho AND activa AND lower(nombre) = lower(btrim(p_nombre))) THEN
    RAISE EXCEPTION 'Ya hay una llave activa con el nombre «%»; revócala primero o usa otro nombre', btrim(p_nombre) USING ERRCODE = '23505';
  END IF;
  INSERT INTO api_llaves (nombre, huella, despacho_id, usuario_id, admin)
  VALUES (btrim(p_nombre), p_huella, p_despacho, p_usuario, coalesce(p_admin, false)) RETURNING id INTO v;
  RETURN jsonb_build_object('id', v, 'nombre', btrim(p_nombre), 'admin', coalesce(p_admin, false));
END $$;

CREATE FUNCTION api_llave_revocar(p_despacho uuid, p_ref text, p_propia uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE k api_llaves;
BEGIN
  SELECT * INTO k FROM api_llaves
   WHERE despacho_id = p_despacho AND activa AND (id::text = lower(btrim(p_ref)) OR lower(nombre) = lower(btrim(p_ref)));
  IF k.id IS NULL THEN RAISE EXCEPTION 'No hay una llave activa «%»', p_ref USING ERRCODE = 'P0002'; END IF;
  IF k.id = p_propia THEN RAISE EXCEPTION 'Una llave no puede revocarse a sí misma' USING ERRCODE = '42501'; END IF;
  UPDATE api_llaves SET activa = false WHERE id = k.id;
  RETURN jsonb_build_object('id', k.id, 'nombre', k.nombre, 'activa', false);
END $$;

-- ---------- Bitácora ----------
CREATE FUNCTION api_anotar(p_despacho uuid, p_usuario uuid, p_llave text, p_accion text, p_entidad text, p_entidad_id text, p_datos jsonb DEFAULT '{}') RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path = public, extensions AS $$
  INSERT INTO bitacora (despacho_id, usuario_id, accion, entidad, entidad_id, datos)
  VALUES (p_despacho, p_usuario, 'api.' || p_accion, p_entidad, p_entidad_id, coalesce(p_datos, '{}') || jsonb_build_object('llave', p_llave))
$$;

CREATE FUNCTION api_bitacora(p_despacho uuid, p_limite integer DEFAULT 50) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT coalesce(jsonb_agg(x ORDER BY (x->>'id')::bigint DESC), '[]') FROM (
    SELECT jsonb_build_object('id', b.id, 'cuando', b.creado_en, 'llave', b.datos->>'llave', 'accion', b.accion,
                              'entidad', b.entidad, 'entidad_id', b.entidad_id, 'datos', b.datos - 'llave') AS x
      FROM bitacora b WHERE b.despacho_id = p_despacho AND b.accion LIKE 'api.%'
     ORDER BY b.id DESC LIMIT least(greatest(p_limite, 1), 500)) s
$$;
ALTER FUNCTION api_bitacora(uuid, integer) SET timezone = 'America/Mexico_City';
ALTER FUNCTION api_llaves_lista(uuid)      SET timezone = 'America/Mexico_City';

-- ---------- Editar ----------
-- Renombra, pausa o reanuda un expediente. Lo que llega en NULL no cambia.
CREATE FUNCTION api_editar_expediente(p_usuario uuid, p_despacho uuid, p_ref text, p_organo integer DEFAULT NULL, p_tipo text DEFAULT NULL,
                                      p_nombre text DEFAULT NULL, p_monitoreo boolean DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_exp uuid := api_un_expediente(p_despacho, p_ref, p_organo, p_tipo);
BEGIN
  IF p_nombre IS NULL AND p_monitoreo IS NULL THEN
    RAISE EXCEPTION 'Nada que cambiar: envía nombre o monitoreo (true o false)' USING ERRCODE = '22023';
  END IF;
  IF p_nombre IS NOT NULL AND btrim(p_nombre) = '' THEN RAISE EXCEPTION 'El nombre no puede quedar vacío' USING ERRCODE = '22023'; END IF;
  PERFORM api_actuar_como(p_usuario);
  IF NOT puede_editar_expediente(v_exp) THEN
    RAISE EXCEPTION 'El usuario de esta llave no puede editar ese expediente' USING ERRCODE = '42501';
  END IF;
  IF p_monitoreo IS NOT NULL AND EXISTS (SELECT 1 FROM expedientes WHERE id = v_exp AND archivado_en IS NOT NULL) THEN
    RAISE EXCEPTION 'El expediente está archivado; dalo de alta de nuevo para reactivarlo' USING ERRCODE = '22023';
  END IF;
  UPDATE expedientes SET nombre_interno = coalesce(btrim(p_nombre), nombre_interno),
                         monitoreo_activo = coalesce(p_monitoreo, monitoreo_activo)
   WHERE id = v_exp;
  RETURN api_ficha_expediente(v_exp);
END $$;

CREATE FUNCTION api_editar_folio(p_usuario uuid, p_despacho uuid, p_ref text, p_nombre text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v uuid := api_un_folio(p_despacho, p_ref);
BEGIN
  IF nullif(btrim(coalesce(p_nombre, '')), '') IS NULL THEN RAISE EXCEPTION 'Falta nombre' USING ERRCODE = '22023'; END IF;
  PERFORM api_actuar_como(p_usuario);
  IF NOT es_miembro(p_despacho, '{administrador,abogado}') THEN
    RAISE EXCEPTION 'El usuario de esta llave no puede editar folios' USING ERRCODE = '42501';
  END IF;
  UPDATE folios SET nombre_interno = btrim(p_nombre) WHERE id = v;
  RETURN api_ficha_folio(v);
END $$;

REVOKE ALL ON FUNCTION api_llaves_lista, api_llave_crear, api_llave_revocar, api_anotar, api_bitacora, api_editar_expediente, api_editar_folio
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION api_llaves_lista, api_llave_crear, api_llave_revocar, api_anotar, api_bitacora, api_editar_expediente, api_editar_folio
  TO service_role;
