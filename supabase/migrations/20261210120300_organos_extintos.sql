-- =====================================================================
-- Expedientes en órganos extintos.
-- Los juzgados que el CJF transformó o cerró conservan sus expedientes en el
-- SISE con su id anterior (comprobado el 10-dic-2026 con el 851/2024 del
-- organismo 139 y el 1570/2023 del 315). El alta ya no exige que el órgano
-- siga en funciones; el formulario de la app solo ofrece los vigentes.
-- Se agregan dos juzgados extintos de Guanajuato que faltaban en el catálogo.
-- =====================================================================
INSERT INTO circuitos (id, nombre, entidades) VALUES (16, 'Decimosexto Circuito', 'Guanajuato')
ON CONFLICT (id) DO NOTHING;
INSERT INTO organos (id, circuito_id, tipo, nombre, nombre_corto, activo) VALUES
  (315, 16, 'juzgado_distrito', 'Juzgado Segundo de Distrito en el Estado de Guanajuato, con residencia en Guanajuato', 'Guanajuato · 2º de Distrito', false),
  (321, 16, 'juzgado_distrito', 'Juzgado Quinto de Distrito en el Estado de Guanajuato, con residencia en Celaya', 'Celaya · 5º de Distrito', false)
ON CONFLICT (id) DO NOTHING;

CREATE OR REPLACE FUNCTION alta_expediente(
  p_despacho    uuid,
  p_organo      integer,
  p_tipo        tipo_asunto,
  p_numero      text,
  p_nombre      text,
  p_cliente     uuid DEFAULT NULL,
  p_responsable uuid DEFAULT NULL,
  p_quejoso     text DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  v_usuario uuid := usuario_actual();
  v_resp    uuid := coalesce(p_responsable, usuario_actual());
  v_limite  integer;
  v_asunto  uuid;
  v_exp     uuid;
BEGIN
  IF NOT es_miembro(p_despacho, '{administrador,abogado}') THEN
    RAISE EXCEPTION 'Tu rol no permite dar de alta expedientes en este despacho' USING ERRCODE = '42501';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM membresias WHERE despacho_id = p_despacho AND usuario_id = v_resp AND estado = 'activo') THEN
    RAISE EXCEPTION 'El responsable no pertenece al despacho' USING ERRCODE = '23503';
  END IF;
  IF p_cliente IS NOT NULL AND NOT EXISTS (SELECT 1 FROM clientes WHERE id = p_cliente AND despacho_id = p_despacho) THEN
    RAISE EXCEPTION 'El cliente no pertenece al despacho' USING ERRCODE = '23503';
  END IF;
  SELECT limite_expedientes INTO v_limite FROM despachos WHERE id = p_despacho;
  IF v_limite IS NOT NULL AND (SELECT count(*) FROM expedientes WHERE despacho_id = p_despacho AND archivado_en IS NULL) >= v_limite THEN
    RAISE EXCEPTION 'El despacho llegó al límite de % expedientes de su plan', v_limite USING ERRCODE = '53400';
  END IF;

  IF btrim(p_numero) !~ '^[0-9]{1,6}/[0-9]{4}$' THEN
    RAISE EXCEPTION 'El número de expediente debe tener la forma 1418/2026' USING ERRCODE = '22023';
  END IF;
  -- Se aceptan órganos extintos: el SISE conserva sus expedientes con el id anterior.
  IF NOT EXISTS (SELECT 1 FROM organos WHERE id = p_organo) THEN
    RAISE EXCEPTION 'El órgano no existe en el catálogo del PJF' USING ERRCODE = '23503';
  END IF;

  INSERT INTO asuntos (organo_id, tipo, numero) VALUES (p_organo, p_tipo, regexp_replace(btrim(p_numero), '^0+', ''))
  ON CONFLICT (organo_id, tipo, numero) DO UPDATE SET numero = EXCLUDED.numero
  RETURNING id INTO v_asunto;

  IF EXISTS (SELECT 1 FROM expedientes WHERE despacho_id = p_despacho AND asunto_id = v_asunto) THEN
    RAISE EXCEPTION 'El despacho ya monitorea el expediente % en ese órgano', btrim(p_numero) USING ERRCODE = '23505';
  END IF;

  INSERT INTO expedientes (despacho_id, asunto_id, cliente_id, nombre_interno, creado_por)
  VALUES (p_despacho, v_asunto, p_cliente, p_nombre, v_usuario)
  RETURNING id INTO v_exp;

  INSERT INTO expediente_usuarios (expediente_id, usuario_id, rol) VALUES (v_exp, v_resp, 'responsable');
  IF v_resp <> v_usuario THEN
    INSERT INTO expediente_usuarios (expediente_id, usuario_id, rol) VALUES (v_exp, v_usuario, 'colaborador');
  END IF;

  IF p_quejoso IS NOT NULL AND btrim(p_quejoso) <> '' THEN
    PERFORM registrar_mencion(v_asunto, p_quejoso, 'quejoso', NULL, NULL, 'captura_manual');
  END IF;

  INSERT INTO bitacora (despacho_id, usuario_id, accion, entidad, entidad_id, datos)
  VALUES (p_despacho, v_usuario, 'expediente.alta', 'expedientes', v_exp::text,
          jsonb_build_object('organo_id', p_organo, 'tipo', p_tipo, 'numero', p_numero));
  RETURN v_exp;
END $$;
