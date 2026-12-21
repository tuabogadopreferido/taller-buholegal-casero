-- Prueba de los correos por expediente en un PostgreSQL local (ver README, «Pruebas»).
BEGIN;
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('00000000-0000-0000-0000-00000000000a', 'a@prueba.test', '{"nombre":"Ana","despacho":"Despacho A"}'),
  ('00000000-0000-0000-0000-00000000000b', 'b@prueba.test', '{"nombre":"Beto","despacho":"Despacho B"}');
\set ana  '00000000-0000-0000-0000-00000000000a'
\set beto '00000000-0000-0000-0000-00000000000b'
SELECT despacho_id AS da FROM membresias WHERE usuario_id = :'ana' \gset
SELECT (api_alta_expediente(:'ana', :'da', 386, 'amparo_indirecto', '77/2026', 'Estrategia interna X')->>'id')::uuid AS e1 \gset
SELECT (api_alta_expediente(:'ana', :'da', 5763, 'amparo_directo', '88/2026', 'Otro asunto')->>'id')::uuid AS e2 \gset

-- Ana fija los correos de su expediente: se limpian, se quitan repetidos y quedan en minúsculas.
SET LOCAL request.jwt.claims = '{"sub": "00000000-0000-0000-0000-00000000000a"}';
SELECT expediente_correos_guardar(:'e1', ARRAY[' Cliente@Prueba.test ', 'colega@prueba.test', 'cliente@prueba.test', '']) = ARRAY['cliente@prueba.test', 'colega@prueba.test'] AS guarda_y_normaliza;
DO $$ BEGIN
  PERFORM expediente_correos_guardar((SELECT id FROM expedientes WHERE nombre_interno = 'Estrategia interna X'), ARRAY['1@p.test','2@p.test','3@p.test','4@p.test','5@p.test','6@p.test']);
  RAISE EXCEPTION 'debió rechazar el sexto';
EXCEPTION WHEN invalid_parameter_value THEN NULL; END $$;
DO $$ BEGIN
  PERFORM expediente_correos_guardar((SELECT id FROM expedientes WHERE nombre_interno = 'Estrategia interna X'), ARRAY['no-es-correo']);
  RAISE EXCEPTION 'debió rechazar el correo inválido';
EXCEPTION WHEN invalid_parameter_value THEN NULL; END $$;
SELECT count(*) = 2 AS un_rechazo_no_cambia_la_lista FROM expediente_correos WHERE expediente_id = :'e1';
SELECT array_length(expediente_correos_guardar(:'e2', ARRAY['1@p.test','2@p.test','3@p.test','4@p.test','cliente@prueba.test']), 1) = 5 AS admite_cinco;
-- Beto, de otro despacho, no puede tocarlos.
SET LOCAL request.jwt.claims = '{"sub": "00000000-0000-0000-0000-00000000000b"}';
DO $$ BEGIN
  PERFORM expediente_correos_guardar((SELECT id FROM expedientes WHERE nombre_interno = 'Estrategia interna X'), ARRAY['intruso@prueba.test']);
  RAISE EXCEPTION 'un despacho ajeno no debe cambiar los correos';
EXCEPTION WHEN insufficient_privilege THEN NULL; END $$;
SET LOCAL request.jwt.claims = '{"sub": "00000000-0000-0000-0000-00000000000a"}';

-- La ficha de la API los trae, y la API los puede fijar.
SELECT api_ficha_expediente(:'e1')->'correos' = '["cliente@prueba.test", "colega@prueba.test"]'::jsonb AS ficha_trae_correos;
SELECT api_correos_expediente(:'ana', :'da', '88/2026', NULL, NULL, ARRAY['cliente@prueba.test'])->'correos' = '["cliente@prueba.test"]'::jsonb AS api_reemplaza_la_lista;
SELECT api_correos_expediente(:'ana', :'da', '88/2026')->'correos' = '["cliente@prueba.test"]'::jsonb AS api_lee_sin_cambiar;

-- Carga inicial y lo anterior al alta del correo: no se avisa.
SELECT robot_guardar_revision(asunto_id, 'sin_cambios', '{}', '[{"huella":"h0","tipo":"acuerdo","fecha":"2026-12-01","titulo":"Se admite la demanda"}]') IS NOT NULL AS carga FROM expedientes;
SELECT count(*) = 0 AS carga_inicial_no_se_avisa FROM robot_avisos_externos_pendientes();
UPDATE revisiones SET terminada_en = now() - interval '3 hours'; UPDATE actuaciones SET detectado_en = now() - interval '3 hours';
UPDATE expediente_correos SET creado_en = now() - interval '2 hours';

-- Actuación nueva en cada expediente.
SELECT robot_guardar_revision((SELECT asunto_id FROM expedientes WHERE id = :'e1'), 'sin_cambios', '{}', '[{"huella":"h1","tipo":"sentencia","fecha":"2026-12-18","titulo":"Se concede el amparo","sintesis":"Texto"}]') IS NOT NULL AS n1;
SELECT robot_guardar_revision((SELECT asunto_id FROM expedientes WHERE id = :'e2'), 'sin_cambios', '{}', '[{"huella":"h2","tipo":"acuerdo","fecha":"2026-12-19","titulo":"Se tiene por rendido el informe"}]') IS NOT NULL AS n2;
UPDATE actuaciones SET detectado_en = now() - interval '1 hour' WHERE huella IN ('h1', 'h2');
-- El cliente está en los dos expedientes: un solo correo con las dos. El colega, solo el suyo.
SELECT count(*) = 2 AS un_renglon_por_correo FROM robot_avisos_externos_pendientes();
SELECT jsonb_array_length(actuaciones) = 2 AND despacho = 'Despacho A' AND actuaciones->0->>'numero' = '77/2026' AND actuaciones->1->>'numero' = '88/2026'
   AND actuaciones->0->>'nombre_interno' = 'Estrategia interna X' AND actuaciones->1->>'nombre_interno' = 'Otro asunto' AS cliente_recibe_sus_dos_con_el_nombre_del_expediente
  FROM robot_avisos_externos_pendientes() WHERE email = 'cliente@prueba.test';
SELECT jsonb_array_length(actuaciones) = 1 AND actuaciones->0->>'numero' = '77/2026' AND (actuaciones->0->>'destacada')::boolean AS colega_recibe_solo_el_suyo
  FROM robot_avisos_externos_pendientes() WHERE email = 'colega@prueba.test';

-- Registro del envío: lo enviado sale de la lista; lo fallido sigue pendiente.
SELECT robot_registrar_avisos_externos('cliente@prueba.test', 'enviado',
         (SELECT jsonb_agg(jsonb_build_object('expediente_id', x->>'expediente_id', 'actuacion_id', x->>'actuacion_id')) FROM robot_avisos_externos_pendientes() p, jsonb_array_elements(p.actuaciones) x WHERE p.email = 'cliente@prueba.test'),
         'sender:9') = 2 AS registra_enviado;
SELECT robot_registrar_avisos_externos('colega@prueba.test', 'fallido',
         (SELECT jsonb_agg(jsonb_build_object('expediente_id', x->>'expediente_id', 'actuacion_id', x->>'actuacion_id')) FROM robot_avisos_externos_pendientes() p, jsonb_array_elements(p.actuaciones) x WHERE p.email = 'colega@prueba.test'),
         NULL, 'rebote') = 1 AS registra_fallido;
SELECT count(*) = 1 AND bool_and(email = 'colega@prueba.test') AS solo_queda_lo_fallido FROM robot_avisos_externos_pendientes();

-- Quitar un correo lo saca de los avisos; pausar o archivar el expediente también.
SELECT expediente_correos_guardar(:'e1', ARRAY['cliente@prueba.test']) = ARRAY['cliente@prueba.test'] AS quita_al_colega;
SELECT count(*) = 0 AS quitado_ya_no_recibe FROM robot_avisos_externos_pendientes();
SELECT count(*) = 4 AS queda_en_bitacora FROM bitacora WHERE accion = 'expediente.correos';

SELECT NOT has_function_privilege('anon', 'expediente_correos_guardar(uuid, text[])', 'EXECUTE')
   AND has_function_privilege('authenticated', 'expediente_correos_guardar(uuid, text[])', 'EXECUTE')
   AND NOT has_function_privilege('authenticated', 'robot_avisos_externos_pendientes()', 'EXECUTE')
   AND NOT has_table_privilege('authenticated', 'expediente_correos', 'INSERT') AS permisos;
ROLLBACK;
