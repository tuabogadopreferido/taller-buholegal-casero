-- =====================================================================
-- Seguimiento por FOLIO de presentación (19-dic-2026).
-- Segunda función de Lawgic Amparo: cuando la demanda ya se presentó por el
-- Portal de Servicios en Línea y todavía no hay número de expediente, lo único
-- que se tiene es el folio del acuse. El robot consulta «Consulta tu Folio»
-- (pública, sin sesión) en cada barrido. Cuando el portal informa el órgano y
-- el expediente, el robot da de alta el expediente solo y el monitoreo del
-- SISE toma el relevo.
-- =====================================================================
CREATE TYPE estado_folio AS ENUM ('en_espera', 'turnado', 'no_encontrado');

CREATE TABLE folios (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  despacho_id       uuid NOT NULL REFERENCES despachos(id) ON DELETE CASCADE,
  folio             text NOT NULL CHECK (folio ~ '^[0-9]{1,9}/[0-9]{4}$'),   -- como viene en el acuse: 10000001/2026
  nombre_interno    text NOT NULL,
  cliente_id        uuid REFERENCES clientes(id) ON DELETE SET NULL,
  quejoso           text,
  responsable_id    uuid REFERENCES usuarios(id) ON DELETE SET NULL,
  estado            estado_folio NOT NULL DEFAULT 'en_espera',
  fecha_registro    timestamptz,                    -- fecha y hora de presentación según el portal
  occ               text,                           -- oficina de correspondencia común
  boleta_occ        text,
  organo_nombre     text,                           -- órgano tal como lo escribe el portal
  tipo_asunto_pjf   text,                           -- "Amparo Indirecto"…
  numero_expediente text,
  datos_portal      jsonb,
  organo_id         integer REFERENCES organos(id), -- órgano del catálogo, cuando el nombre coincide
  expediente_id     uuid REFERENCES expedientes(id) ON DELETE SET NULL,   -- seguimiento creado al turnarse
  pendiente_de      text,                           -- por qué no se pudo crear el expediente solo
  fallo_consulta    boolean NOT NULL DEFAULT false, -- la última consulta al portal no obtuvo respuesta
  ultima_revision_en timestamptz,
  ultimo_error      text,
  turnado_en        timestamptz,                    -- cuándo lo detectó el robot
  visto_en          timestamptz,                    -- cuándo vio el usuario el turno
  creado_por        uuid REFERENCES usuarios(id) ON DELETE SET NULL,
  creado_en         timestamptz NOT NULL DEFAULT now(),
  archivado_en      timestamptz,
  UNIQUE (despacho_id, folio)
);
CREATE INDEX folios_pendientes_idx ON folios (ultima_revision_en) WHERE expediente_id IS NULL AND archivado_en IS NULL;

ALTER TABLE folios ENABLE ROW LEVEL SECURITY;
CREATE POLICY folios_ver ON folios FOR SELECT TO authenticated USING (es_miembro(despacho_id));
GRANT SELECT ON folios TO authenticated;            -- alta, archivo y visto van por función

-- "Amparo Indirecto" del portal → tipo del catálogo. Lo que no es amparo queda sin tipo.
CREATE FUNCTION tipo_desde_portal(p text) RETURNS tipo_asunto
LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE
    WHEN normalizar_nombre(p) LIKE 'amparo indirecto%' THEN 'amparo_indirecto'
    WHEN normalizar_nombre(p) LIKE 'amparo directo%'   THEN 'amparo_directo'
    WHEN normalizar_nombre(p) LIKE 'amparo en revision%' OR normalizar_nombre(p) LIKE 'revision%' THEN 'amparo_revision'
    WHEN normalizar_nombre(p) LIKE 'queja%'            THEN 'queja'
  END::tipo_asunto
$$;

-- Órgano del catálogo cuyo nombre oficial coincide con el del portal (sin acentos ni signos).
-- Si hay más de uno o ninguno devuelve NULL: mejor pedir que el usuario lo elija que adivinar.
CREATE FUNCTION organo_por_nombre(p text) RETURNS integer
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT CASE WHEN count(*) = 1 THEN min(id) END
    FROM organos WHERE activo AND normalizar_nombre(nombre) = normalizar_nombre(p)
$$;

CREATE FUNCTION alta_folio(
  p_despacho    uuid,
  p_folio       text,
  p_nombre      text,
  p_cliente     uuid DEFAULT NULL,
  p_responsable uuid DEFAULT NULL,
  p_quejoso     text DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  v_usuario uuid := usuario_actual();
  v_resp    uuid := coalesce(p_responsable, usuario_actual());
  v_folio   text := regexp_replace(btrim(p_folio), '\s', '', 'g');
  v_id      uuid;
BEGIN
  IF NOT es_miembro(p_despacho, '{administrador,abogado}') THEN
    RAISE EXCEPTION 'Tu rol no permite dar de alta folios en este despacho' USING ERRCODE = '42501';
  END IF;
  IF v_folio !~ '^[0-9]{1,9}/[0-9]{4}$' THEN
    RAISE EXCEPTION 'El folio debe tener la forma 10000001/2026, como viene en el acuse' USING ERRCODE = '22023';
  END IF;
  IF btrim(coalesce(p_nombre, '')) = '' THEN
    RAISE EXCEPTION 'Falta el nombre interno' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM membresias WHERE despacho_id = p_despacho AND usuario_id = v_resp AND estado = 'activo') THEN
    RAISE EXCEPTION 'El responsable no pertenece al despacho' USING ERRCODE = '23503';
  END IF;
  IF p_cliente IS NOT NULL AND NOT EXISTS (SELECT 1 FROM clientes WHERE id = p_cliente AND despacho_id = p_despacho) THEN
    RAISE EXCEPTION 'El cliente no pertenece al despacho' USING ERRCODE = '23503';
  END IF;
  IF EXISTS (SELECT 1 FROM folios WHERE despacho_id = p_despacho AND folio = v_folio) THEN
    RAISE EXCEPTION 'El despacho ya sigue el folio %', v_folio USING ERRCODE = '23505';
  END IF;

  INSERT INTO folios (despacho_id, folio, nombre_interno, cliente_id, quejoso, responsable_id, creado_por)
  VALUES (p_despacho, v_folio, btrim(p_nombre), p_cliente, nullif(btrim(coalesce(p_quejoso, '')), ''), v_resp, v_usuario)
  RETURNING id INTO v_id;

  INSERT INTO bitacora (despacho_id, usuario_id, accion, entidad, entidad_id, datos)
  VALUES (p_despacho, v_usuario, 'folio.alta', 'folios', v_id::text, jsonb_build_object('folio', v_folio));
  RETURN v_id;
END $$;

-- Archiva (o reactiva) un folio, o marca como visto su turno.
CREATE FUNCTION folio_actualizar(p_folio uuid, p_archivar boolean DEFAULT NULL, p_visto boolean DEFAULT NULL) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_despacho uuid;
BEGIN
  SELECT despacho_id INTO v_despacho FROM folios WHERE id = p_folio;
  IF v_despacho IS NULL OR NOT es_miembro(v_despacho) THEN
    RAISE EXCEPTION 'Folio no disponible' USING ERRCODE = '42501';
  END IF;
  IF p_archivar IS NOT NULL AND NOT es_miembro(v_despacho, '{administrador,abogado}') THEN
    RAISE EXCEPTION 'Tu rol no permite archivar folios' USING ERRCODE = '42501';
  END IF;
  UPDATE folios SET
    archivado_en = CASE WHEN p_archivar IS NULL THEN archivado_en WHEN p_archivar THEN now() ELSE NULL END,
    visto_en     = CASE WHEN p_visto THEN now() ELSE visto_en END
   WHERE id = p_folio;
END $$;

-- Liga a mano un folio turnado con el expediente que el usuario dio de alta
-- (cuando el robot no pudo identificar el órgano o el tipo de asunto).
CREATE FUNCTION folio_ligar_expediente(p_folio uuid, p_expediente uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_despacho uuid;
BEGIN
  SELECT despacho_id INTO v_despacho FROM folios WHERE id = p_folio;
  IF v_despacho IS NULL OR NOT es_miembro(v_despacho, '{administrador,abogado}') THEN
    RAISE EXCEPTION 'Folio no disponible' USING ERRCODE = '42501';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM expedientes WHERE id = p_expediente AND despacho_id = v_despacho) THEN
    RAISE EXCEPTION 'El expediente no pertenece al despacho' USING ERRCODE = '23503';
  END IF;
  UPDATE folios SET expediente_id = p_expediente, pendiente_de = NULL, visto_en = now() WHERE id = p_folio;
END $$;

-- Cola del robot. Entra todo folio sin expediente que no esté archivado:
--   · el que sigue sin turno o que el portal no reconoce;
--   · el turnado cuyo expediente no se pudo dar de alta (órgano que no está en el catálogo o
--     límite del plan): se reintenta en cada barrido y pasa solo en cuanto se pueda. El turnado
--     a un asunto que la aplicación no vigila sale de la cola: ese lo termina el usuario.
-- Un folio cuya consulta falló (portal caído) sigue en la cola de la misma corrida, para que
-- el rescate de los 15 minutos lo reintente.
CREATE FUNCTION robot_folios_pendientes(p_corrida timestamptz, p_limite integer DEFAULT 200, p_folio uuid DEFAULT NULL)
RETURNS TABLE (folio_id uuid, folio text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT f.id, f.folio FROM folios f
   WHERE (p_folio IS NOT NULL AND f.id = p_folio)
      OR (p_folio IS NULL AND f.archivado_en IS NULL AND f.expediente_id IS NULL
          AND (f.estado <> 'turnado' OR tipo_desde_portal(f.tipo_asunto_pjf) IS NOT NULL)
          AND (f.ultima_revision_en IS NULL OR f.ultima_revision_en < p_corrida OR f.fallo_consulta))
   ORDER BY f.ultima_revision_en NULLS FIRST
   LIMIT p_limite
$$;

-- Guarda lo que respondió el portal. Si el folio ya fue turnado y se reconocen el órgano y
-- el tipo de asunto, crea el asunto y el expediente del despacho en la misma transacción.
--   p_datos: {estado, fecha_registro, occ, boleta_occ, organo, tipo_asunto, expediente, campos}
CREATE FUNCTION robot_guardar_folio(p_folio uuid, p_datos jsonb DEFAULT NULL, p_error text DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  f         folios%ROWTYPE;
  v_estado  estado_folio;
  v_organo  integer;
  v_tipo    tipo_asunto;
  v_numero  text;
  v_asunto  uuid;
  v_exp     uuid;
  v_falta   text;
  v_limite  integer;
BEGIN
  SELECT * INTO f FROM folios WHERE id = p_folio FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Folio inexistente'; END IF;

  IF p_error IS NOT NULL OR p_datos IS NULL THEN
    UPDATE folios SET ultima_revision_en = now(), fallo_consulta = true,
           ultimo_error = coalesce(p_error, 'Sin respuesta del portal') WHERE id = p_folio;
    RETURN jsonb_build_object('estado', f.estado, 'error', true);
  END IF;

  v_estado := (p_datos->>'estado')::estado_folio;
  -- Un folio ya turnado no retrocede por una respuesta vacía del portal.
  IF f.estado = 'turnado' AND v_estado <> 'turnado' THEN
    UPDATE folios SET ultima_revision_en = now(), ultimo_error = NULL, fallo_consulta = false WHERE id = p_folio;
    RETURN jsonb_build_object('estado', 'turnado', 'expediente_id', f.expediente_id);
  END IF;

  UPDATE folios SET
    estado            = v_estado,
    fecha_registro    = coalesce((nullif(p_datos->>'fecha_registro', ''))::timestamptz, fecha_registro),
    occ               = coalesce(nullif(p_datos->>'occ', ''), occ),
    boleta_occ        = coalesce(nullif(p_datos->>'boleta_occ', ''), boleta_occ),
    organo_nombre     = coalesce(nullif(p_datos->>'organo', ''), organo_nombre),
    tipo_asunto_pjf   = coalesce(nullif(p_datos->>'tipo_asunto', ''), tipo_asunto_pjf),
    numero_expediente = coalesce(nullif(p_datos->>'expediente', ''), numero_expediente),
    datos_portal      = coalesce(p_datos->'campos', datos_portal),
    ultima_revision_en = now(),
    fallo_consulta    = false,
    ultimo_error      = CASE WHEN v_estado = 'no_encontrado' THEN nullif(p_datos->>'aviso', '') END,
    turnado_en        = CASE WHEN v_estado = 'turnado' THEN coalesce(turnado_en, now()) ELSE turnado_en END
   WHERE id = p_folio
  RETURNING * INTO f;

  IF v_estado <> 'turnado' OR f.expediente_id IS NOT NULL THEN
    RETURN jsonb_build_object('estado', v_estado, 'expediente_id', f.expediente_id);
  END IF;

  -- Turnado: intentar el alta automática del expediente.
  v_organo := organo_por_nombre(f.organo_nombre);
  v_tipo   := tipo_desde_portal(f.tipo_asunto_pjf);
  v_numero := regexp_replace(f.numero_expediente, '^0+', '');
  SELECT limite_expedientes INTO v_limite FROM despachos WHERE id = f.despacho_id;
  v_falta := CASE
    WHEN v_tipo IS NULL   THEN 'El tipo de asunto «' || coalesce(f.tipo_asunto_pjf, '') || '» no es de los que vigila la aplicación'
    WHEN v_organo IS NULL THEN 'No se identificó el órgano en el catálogo: ' || coalesce(f.organo_nombre, '')
    WHEN v_limite IS NOT NULL AND (SELECT count(*) FROM expedientes WHERE despacho_id = f.despacho_id AND archivado_en IS NULL) >= v_limite
                          THEN 'El despacho llegó al límite de expedientes de su plan'
  END;
  IF v_falta IS NOT NULL THEN
    UPDATE folios SET organo_id = v_organo, pendiente_de = v_falta WHERE id = p_folio;
    RETURN jsonb_build_object('estado', 'turnado', 'expediente_id', NULL, 'pendiente_de', v_falta);
  END IF;

  INSERT INTO asuntos (organo_id, tipo, numero, fecha_presentacion)
  VALUES (v_organo, v_tipo, v_numero, (f.fecha_registro AT TIME ZONE 'America/Mexico_City')::date)
  ON CONFLICT (organo_id, tipo, numero) DO UPDATE SET numero = EXCLUDED.numero
  RETURNING id INTO v_asunto;

  SELECT id INTO v_exp FROM expedientes WHERE despacho_id = f.despacho_id AND asunto_id = v_asunto;
  IF v_exp IS NULL THEN
    INSERT INTO expedientes (despacho_id, asunto_id, cliente_id, nombre_interno, creado_por)
    VALUES (f.despacho_id, v_asunto, f.cliente_id, f.nombre_interno, f.creado_por)
    RETURNING id INTO v_exp;
    IF f.responsable_id IS NOT NULL THEN
      INSERT INTO expediente_usuarios (expediente_id, usuario_id, rol) VALUES (v_exp, f.responsable_id, 'responsable')
      ON CONFLICT DO NOTHING;
    END IF;
    IF f.creado_por IS NOT NULL AND f.creado_por IS DISTINCT FROM f.responsable_id THEN
      INSERT INTO expediente_usuarios (expediente_id, usuario_id, rol) VALUES (v_exp, f.creado_por, 'colaborador')
      ON CONFLICT DO NOTHING;
    END IF;
    IF f.quejoso IS NOT NULL THEN
      PERFORM registrar_mencion(v_asunto, f.quejoso, 'quejoso', NULL, NULL, 'captura_manual');
    END IF;
  END IF;

  UPDATE folios SET organo_id = v_organo, expediente_id = v_exp, pendiente_de = NULL WHERE id = p_folio;
  INSERT INTO bitacora (despacho_id, usuario_id, accion, entidad, entidad_id, datos)
  VALUES (f.despacho_id, NULL, 'folio.turnado', 'folios', p_folio::text,
          jsonb_build_object('folio', f.folio, 'organo_id', v_organo, 'tipo', v_tipo, 'numero', v_numero, 'expediente_id', v_exp));
  RETURN jsonb_build_object('estado', 'turnado', 'expediente_id', v_exp, 'asunto_id', v_asunto);
END $$;

REVOKE ALL ON FUNCTION tipo_desde_portal, organo_por_nombre, alta_folio, folio_actualizar, folio_ligar_expediente,
       robot_folios_pendientes, robot_guardar_folio FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION alta_folio, folio_actualizar, folio_ligar_expediente TO authenticated;
GRANT EXECUTE ON FUNCTION robot_folios_pendientes, robot_guardar_folio, tipo_desde_portal, organo_por_nombre TO service_role;

-- El rescate del barrido también debe relanzarse si quedaron folios sin consultar.
CREATE OR REPLACE FUNCTION rescatar_barrido(p_corrida timestamptz) RETURNS bigint
LANGUAGE sql SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT lanzar_barrido(p_corrida)
  WHERE EXISTS (SELECT 1 FROM robot_asuntos_pendientes(p_corrida, 1))
     OR EXISTS (SELECT 1 FROM robot_folios_pendientes(p_corrida, 1))
$$;
