-- Prueba de la migración de folios en un PostgreSQL local (ver README, «Pruebas»).
-- Todo corre en una transacción que se deshace al final.
BEGIN;
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('00000000-0000-0000-0000-00000000000a', 'a@prueba.test', '{"nombre":"Ana","despacho":"Despacho A"}'),
  ('00000000-0000-0000-0000-00000000000b', 'b@prueba.test', '{"nombre":"Beto","despacho":"Despacho B"}');

SET LOCAL request.jwt.claims = '{"sub": "00000000-0000-0000-0000-00000000000a"}';
SET LOCAL ROLE authenticated;
SELECT alta_folio((SELECT despacho_id FROM membresias WHERE usuario_id = usuario_actual()), ' 10000001/2026 ', 'Cliente · amparo laboral', NULL, NULL, 'Juan Pérez') AS folio_a \gset
SELECT alta_folio((SELECT despacho_id FROM membresias WHERE usuario_id = usuario_actual()), '10000002/2026', 'Cliente · juicio civil') AS folio_b \gset
DO $$ BEGIN
  PERFORM alta_folio((SELECT despacho_id FROM membresias WHERE usuario_id = usuario_actual()), '10000001/2026', 'repetido');
  RAISE EXCEPTION 'debió rechazar el folio repetido';
EXCEPTION WHEN unique_violation THEN NULL; END $$;
DO $$ BEGIN
  PERFORM alta_folio((SELECT despacho_id FROM membresias WHERE usuario_id = usuario_actual()), '1575-2026', 'mal formato');
  RAISE EXCEPTION 'debió rechazar el formato';
EXCEPTION WHEN invalid_parameter_value THEN NULL; END $$;
RESET ROLE;

-- El robot ve dos folios pendientes
SELECT count(*) = 2 AS dos_pendientes FROM robot_folios_pendientes(now() + interval '1 minute');

-- 1ª consulta: presentado, sin turno
SELECT robot_guardar_folio(:'folio_a', '{"estado":"en_espera","fecha_registro":"2026-08-31T18:51:17-06:00","occ":"OCC Trabajo Zapopan","campos":{}}');
SELECT estado = 'en_espera' AND expediente_id IS NULL AND occ IS NOT NULL AS sigue_en_espera FROM folios WHERE id = :'folio_a';

-- 2ª consulta: ya turnado → se crea el expediente solo
SELECT robot_guardar_folio(:'folio_a', '{"estado":"turnado","organo":"Juzgado Séptimo de Distrito en Materia de Trabajo en el Estado de Jalisco, con residencia en Zapopan","tipo_asunto":"Amparo Indirecto","expediente":"123/2026","campos":{}}') AS r \gset
SELECT f.estado = 'turnado' AND f.organo_id = 5763 AND a.numero = '123/2026' AND a.tipo = 'amparo_indirecto'
       AND a.fecha_presentacion = '2026-08-31' AND e.nombre_interno = 'Cliente · amparo laboral' AS expediente_creado
  FROM folios f JOIN expedientes e ON e.id = f.expediente_id JOIN asuntos a ON a.id = e.asunto_id WHERE f.id = :'folio_a';
SELECT count(*) = 1 AS responsable_asignado FROM expediente_usuarios eu JOIN folios f ON f.expediente_id = eu.expediente_id WHERE f.id = :'folio_a' AND eu.rol = 'responsable';
SELECT count(*) = 1 AS quejoso_registrado FROM menciones m JOIN expedientes e ON e.asunto_id = m.asunto_id JOIN folios f ON f.expediente_id = e.id WHERE f.id = :'folio_a';
-- El asunto nuevo entra al barrido del SISE y el folio sale de la cola
SELECT count(*) = 1 AS asunto_en_barrido FROM robot_asuntos_pendientes(now() + interval '1 minute');
SELECT count(*) = 1 AS queda_un_folio FROM robot_folios_pendientes(now() + interval '1 minute');
-- Repetir la consulta no duplica nada
SELECT robot_guardar_folio(:'folio_a', '{"estado":"turnado","organo":"Juzgado Séptimo de Distrito en Materia de Trabajo en el Estado de Jalisco, con residencia en Zapopan","tipo_asunto":"Amparo Indirecto","expediente":"123/2026","campos":{}}');
SELECT count(*) = 1 AS sin_duplicados FROM expedientes;

-- Turnado a un asunto que la app no vigila: queda pendiente de alta manual
SELECT robot_guardar_folio(:'folio_b', '{"estado":"turnado","organo":"Juzgado Sexto de Distrito en Materia Civil en el Estado de Jalisco, con residencia en Zapopan","tipo_asunto":"Juicio Oral Mercantil","expediente":"45/2026","campos":{}}');
SELECT estado = 'turnado' AND expediente_id IS NULL AND pendiente_de LIKE 'El tipo de asunto%' AS pendiente_manual FROM folios WHERE id = :'folio_b';
SELECT count(*) = 0 AS no_vigilado_sale_de_la_cola FROM robot_folios_pendientes(now() + interval '1 minute');

-- Error del portal: se anota y no cambia el estado
SELECT robot_guardar_folio(:'folio_b', NULL, 'El portal del PJF no respondió');
SELECT estado = 'turnado' AND ultimo_error IS NOT NULL AS error_anotado FROM folios WHERE id = :'folio_b';

-- Turnado a un juzgado de un circuito que el catálogo anterior no traía (Hidalgo): pasa solo
RESET ROLE;
SET LOCAL request.jwt.claims = '{"sub": "00000000-0000-0000-0000-00000000000a"}';
SET LOCAL ROLE authenticated;
SELECT alta_folio((SELECT despacho_id FROM membresias WHERE usuario_id = usuario_actual()), '10000003/2026', 'Cliente · amparo en Pachuca') AS folio_c \gset
SELECT alta_folio((SELECT despacho_id FROM membresias WHERE usuario_id = usuario_actual()), '10000004/2026', 'Cliente · juzgado nuevo') AS folio_d \gset
RESET ROLE;
SELECT robot_guardar_folio(:'folio_c', '{"estado":"turnado","organo":"Juzgado Primero de Distrito en el Estado de Hidalgo","tipo_asunto":"Amparo Indirecto","expediente":"0077/2026","campos":{}}');
SELECT f.organo_id = 386 AND a.numero = '77/2026' AND f.pendiente_de IS NULL AS hidalgo_pasa_solo
  FROM folios f JOIN expedientes e ON e.id = f.expediente_id JOIN asuntos a ON a.id = e.asunto_id WHERE f.id = :'folio_c';

-- Portal caído: el folio se queda en la cola de la misma corrida para que el rescate lo reintente
SELECT robot_guardar_folio(:'folio_d', NULL, 'El portal del PJF no respondió');
SELECT count(*) = 1 AS fallo_se_reintenta FROM robot_folios_pendientes(now() - interval '1 hour');

-- Turnado a un órgano que el catálogo todavía no trae: queda pendiente y se sigue reintentando
SELECT robot_guardar_folio(:'folio_d', '{"estado":"turnado","organo":"Juzgado Vigésimo de Distrito de Prueba en el Estado de Jalisco","tipo_asunto":"Amparo Indirecto","expediente":"9/2026","campos":{}}');
SELECT estado = 'turnado' AND expediente_id IS NULL AND NOT fallo_consulta AND pendiente_de LIKE 'No se identificó el órgano%' AS organo_desconocido_pendiente FROM folios WHERE id = :'folio_d';
SELECT count(*) = 0 AS ya_consultado_en_esta_corrida FROM robot_folios_pendientes(now() - interval '1 hour');
SELECT count(*) = 1 AS se_reintenta_en_la_siguiente FROM robot_folios_pendientes(now() + interval '1 minute');
-- En cuanto el órgano entra al catálogo, la siguiente consulta da de alta el expediente
INSERT INTO organos (id, circuito_id, tipo, nombre, activo) VALUES (999901, 3, 'juzgado_distrito', 'Juzgado Vigésimo de Distrito de Prueba en el Estado de Jalisco', true);
SELECT robot_guardar_folio(:'folio_d', '{"estado":"turnado","organo":"Juzgado Vigésimo de Distrito de Prueba en el Estado de Jalisco","tipo_asunto":"Amparo Indirecto","expediente":"9/2026","campos":{}}');
SELECT f.organo_id = 999901 AND f.expediente_id IS NOT NULL AND f.pendiente_de IS NULL AND f.visto_en IS NULL AS pasa_solo_al_reintentar FROM folios f WHERE id = :'folio_d';
SELECT count(*) = 0 AS cola_vacia FROM robot_folios_pendientes(now() + interval '1 minute');
SELECT count(*) = 3 AS tres_asuntos_en_barrido FROM robot_asuntos_pendientes(now() + interval '1 minute');

-- Reglas por fila: el otro despacho no ve nada ni puede archivar
SET LOCAL request.jwt.claims = '{"sub": "00000000-0000-0000-0000-00000000000b"}';
SET LOCAL ROLE authenticated;
SELECT count(*) = 0 AS ajeno_no_ve FROM folios;
DO $$ BEGIN
  PERFORM folio_actualizar((SELECT id FROM folios LIMIT 1), true);
EXCEPTION WHEN insufficient_privilege THEN NULL; END $$;
DO $$ DECLARE v uuid; BEGIN
  RESET ROLE; SELECT id INTO v FROM folios LIMIT 1; SET LOCAL ROLE authenticated;
  PERFORM folio_actualizar(v, true);
  RAISE EXCEPTION 'un ajeno pudo archivar';
EXCEPTION WHEN insufficient_privilege THEN NULL; END $$;
RESET ROLE;
SET LOCAL request.jwt.claims = '{"sub": "00000000-0000-0000-0000-00000000000a"}';
SET LOCAL ROLE authenticated;
SELECT count(*) = 4 AS propio_ve_cuatro FROM folios;
SELECT folio_actualizar(:'folio_b', true);
SELECT archivado_en IS NOT NULL AS archivado FROM folios WHERE id = :'folio_b';
RESET ROLE;
ROLLBACK;
