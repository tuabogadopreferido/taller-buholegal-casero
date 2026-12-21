-- Prueba del informe del turno en un PostgreSQL local (ver README, «Pruebas»).
BEGIN;
-- pg_net y Vault solo existen en Supabase: aquí se imitan lo justo para ver qué se manda.
CREATE SCHEMA net;
CREATE TABLE net.pedidos (id bigserial PRIMARY KEY, url text, headers jsonb, body jsonb);
CREATE TABLE net._http_response (id bigint, status_code integer, content text, error_msg text);
CREATE FUNCTION net.http_post(url text, body jsonb DEFAULT '{}', params jsonb DEFAULT '{}', headers jsonb DEFAULT '{}', timeout_milliseconds integer DEFAULT 5000)
RETURNS bigint LANGUAGE sql AS $$ INSERT INTO net.pedidos (url, headers, body) VALUES (url, headers, body) RETURNING id $$;
CREATE SCHEMA vault;
CREATE TABLE vault.decrypted_secrets (name text, decrypted_secret text);

INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('00000000-0000-0000-0000-00000000000a', 'a@prueba.test', '{"nombre":"Ana","despacho":"Despacho A"}'),
  ('00000000-0000-0000-0000-00000000000b', 'b@prueba.test', '{"nombre":"Beto","despacho":"Despacho B"}');
\set ana  '00000000-0000-0000-0000-00000000000a'
\set beto '00000000-0000-0000-0000-00000000000b'
SELECT despacho_id AS da FROM membresias WHERE usuario_id = :'ana' \gset
SELECT despacho_id AS db FROM membresias WHERE usuario_id = :'beto' \gset
SELECT now() - interval '1 hour' AS inicio \gset

SELECT (api_alta_expediente(:'ana', :'da', 386, 'amparo_indirecto', '11/2026', 'Alfa <b>& Cía</b>')->>'id')::uuid AS e1 \gset
SELECT (api_alta_expediente(:'ana', :'da', 386, 'amparo_indirecto', '22/2026', 'Beta')->>'id')::uuid AS e2 \gset
SELECT (api_alta_expediente(:'ana', :'da', 5763, 'amparo_directo', '33/2026', 'Gama')->>'id')::uuid AS e3 \gset
SELECT (api_alta_expediente(:'ana', :'da', 386, 'amparo_indirecto', '44/2026', 'Pausado')->>'id')::uuid AS e4 \gset
SELECT (api_alta_expediente(:'beto', :'db', 386, 'amparo_indirecto', '55/2026', 'Ajeno de Beto')->>'id')::uuid AS e5 \gset
UPDATE expedientes SET creado_en = now() - interval '2 days';
UPDATE expedientes SET monitoreo_activo = false WHERE id = :'e4';
-- Dado de alta ya iniciado el turno: no se espera en este turno.
SELECT (api_alta_expediente(:'ana', :'da', 386, 'amparo_indirecto', '66/2026', 'Recién llegado')->>'id')::uuid AS e6 \gset
INSERT INTO folios (despacho_id, folio, nombre_interno, creado_en) VALUES (:'da', '123456/2026', 'Demanda nueva', now() - interval '2 days') RETURNING id AS f1 \gset

-- 1. Nadie revisó nada: el robot no corrió. El correo lista los tres expedientes y el folio.
SELECT informe_turno(:'da', :'inicio') AS i \gset
SELECT NOT (:'i'::jsonb->>'exito')::boolean AND NOT (:'i'::jsonb->>'corrio')::boolean
   AND (:'i'::jsonb->>'expedientes_total')::int = 3 AND (:'i'::jsonb->>'folios_total')::int = 1 AS sin_revisiones_no_corrio;
SELECT informe_turno_correo(:'i'::jsonb) AS c \gset
SELECT :'c'::jsonb->>'asunto' LIKE 'Lawgic Amparo: el robot no corrió en la %· 4 sin revisar%' AS asunto_no_corrio;
SELECT (length(:'c'::jsonb->>'html') - length(replace(:'c'::jsonb->>'html', '<li', ''))) / 3 = 4 AS lista_los_cuatro;
SELECT :'c'::jsonb->>'html' LIKE '%Alfa &lt;b&gt;&amp; Cía&lt;/b&gt;%' AND :'c'::jsonb->>'html' NOT LIKE '%<b>&%' AS escapa_el_html;
SELECT :'c'::jsonb->>'html' NOT LIKE '%Pausado%' AND :'c'::jsonb->>'html' NOT LIKE '%Recién llegado%'
   AND :'c'::jsonb->>'html' NOT LIKE '%Ajeno de Beto%' AS solo_lo_esperado_del_despacho;

-- 2. Dos expedientes revisados, uno con error y el folio sin respuesta: turno incompleto.
SELECT robot_guardar_revision((SELECT asunto_id FROM expedientes WHERE id = :'e1'), 'sin_cambios') IS NOT NULL AS revisa_1;
SELECT robot_guardar_revision((SELECT asunto_id FROM expedientes WHERE id = :'e2'), 'no_localizado') IS NOT NULL AS revisa_2;
SELECT robot_guardar_revision((SELECT asunto_id FROM expedientes WHERE id = :'e3'), 'error', NULL, '[]', 'El SISE no respondió') IS NOT NULL AS falla_3;
SELECT robot_guardar_folio(:'f1', NULL, 'El portal cortó la conexión') IS NOT NULL AS falla_folio;
SELECT informe_turno(:'da', :'inicio') AS i \gset
SELECT NOT (:'i'::jsonb->>'exito')::boolean AND (:'i'::jsonb->>'corrio')::boolean
   AND (:'i'::jsonb->>'expedientes_revisados')::int = 2 AND (:'i'::jsonb->>'folios_revisados')::int = 0 AS incompleto;
SELECT informe_turno_correo(:'i'::jsonb) AS c \gset
SELECT :'c'::jsonb->>'asunto' LIKE '%incompleta · 2 sin revisar%' AS asunto_incompleto;
SELECT :'c'::jsonb->>'html' LIKE '%Gama · AD 33/2026%' AND :'c'::jsonb->>'html' LIKE '%error: El SISE no respondió%'
   AND :'c'::jsonb->>'html' LIKE '%Demanda nueva · folio 123456/2026%' AND :'c'::jsonb->>'html' LIKE '%El portal cortó la conexión%' AS lista_lo_que_falto_con_motivo;
SELECT :'c'::jsonb->>'html' NOT LIKE '%Alfa%' AND :'c'::jsonb->>'html' NOT LIKE '%Beta%'
   AND (length(:'c'::jsonb->>'html') - length(replace(:'c'::jsonb->>'html', '<li', ''))) / 3 = 2 AS en_fallo_solo_lo_no_revisado;
SELECT :'c'::jsonb->>'texto' LIKE '%Revisó 2 de 3 expedientes y 0 de 1 folio.%' AND :'c'::jsonb->>'texto' LIKE E'%\n• Gama · AD 33/2026%' AS texto_plano_con_vinetas;

-- 3. El rescate revisa lo que faltaba: turno completo. El correo lista todo.
SELECT robot_guardar_revision((SELECT asunto_id FROM expedientes WHERE id = :'e3'), 'sin_cambios', NULL,
         '[{"huella":"h1","tipo":"acuerdo","fecha":"2026-12-01","titulo":"Carga inicial"}]') IS NOT NULL AS carga_3;
SELECT robot_guardar_revision((SELECT asunto_id FROM expedientes WHERE id = :'e3'), 'sin_cambios', NULL,
         '[{"huella":"h2","tipo":"acuerdo","fecha":"2026-12-18","titulo":"Acuerdo nuevo"}]')->>'nuevas' = '1' AS novedad_3;
SELECT robot_guardar_folio(:'f1', '{"estado":"en_espera"}') IS NOT NULL AS consulta_folio;
SELECT informe_turno(:'da', :'inicio') AS i \gset
SELECT (:'i'::jsonb->>'exito')::boolean AS completo;
SELECT informe_turno_correo(:'i'::jsonb) AS c \gset
SELECT :'c'::jsonb->>'asunto' LIKE 'Lawgic Amparo: revisión de la % completa · 3 expedientes y 1 folio (%' AS asunto_completo;
SELECT (length(:'c'::jsonb->>'html') - length(replace(:'c'::jsonb->>'html', '<li', ''))) / 3 = 4
   AND :'c'::jsonb->>'html' LIKE '%Expedientes revisados%' AND :'c'::jsonb->>'html' LIKE '%Folios consultados%' AS en_exito_lista_todo;
SELECT :'c'::jsonb->>'texto' LIKE '%Gama · AD 33/2026 · % (1 actuación nueva)%' AND :'c'::jsonb->>'texto' LIKE '%Beta · AI 22/2026 · % (el SISE no lo localiza)%'
   AND :'c'::jsonb->>'texto' LIKE '%Demanda nueva · folio 123456/2026 (presentada, sin turno todavía)%' AS notas_por_renglon;
-- Una revisión anterior al turno no cuenta para el siguiente.
SELECT NOT (informe_turno(:'da', now() + interval '1 minute')->>'corrio')::boolean AS lo_de_antes_no_cuenta;

-- 4. Envío. Sin llaves en Vault no manda nada.
DO $$ BEGIN
  PERFORM informe_turno_enviar(now() - interval '1 hour');
  RAISE EXCEPTION 'debió exigir las llaves';
EXCEPTION WHEN raise_exception THEN
  IF SQLERRM NOT LIKE 'Falta sender_api_token%' THEN RAISE; END IF;
END $$;
INSERT INTO vault.decrypted_secrets VALUES ('sender_api_token', 'llave-de-prueba'), ('correo_remitente', 'avisos@prueba.test');
-- Un correo por administrador de cada despacho con cartera: Ana (completo) y Beto (su expediente sin revisar).
SELECT informe_turno_enviar(:'inicio') = 2 AS manda_uno_por_administrador;
SELECT count(*) = 2 AND bool_and(url = 'https://api.sender.net/v2/message/send') AND bool_and(headers->>'Authorization' = 'Bearer llave-de-prueba')
   AND bool_and(body->'from'->>'email' = 'avisos@prueba.test') AS pedido_bien_formado FROM net.pedidos;
SELECT body->>'subject' LIKE '%completa%' AND body->>'html' NOT LIKE '%Ajeno de Beto%' AS ana_recibe_lo_suyo FROM net.pedidos WHERE body->'to'->>'email' = 'a@prueba.test';
SELECT body->>'subject' LIKE '%no corrió%' AND body->>'html' LIKE '%Ajeno de Beto%' AND body->>'html' NOT LIKE '%Gama%' AS beto_recibe_lo_suyo FROM net.pedidos WHERE body->'to'->>'email' = 'b@prueba.test';
SELECT exito AND sin_revisar = 0 AND intentos = 1 AND confirmado_en IS NULL AS queda_constancia FROM informes_turno WHERE email = 'a@prueba.test';
-- Segundo llamado enseguida, todavía sin respuesta del proveedor: no reenvía.
SELECT informe_turno_enviar(:'inicio') = 0 AS no_duplica;
-- El proveedor aceptó el de Ana y rechazó el de Beto: uno se confirma, el otro se reintenta.
INSERT INTO net._http_response SELECT solicitud_id, 200, '{"success":true}', NULL FROM informes_turno WHERE email = 'a@prueba.test';
INSERT INTO net._http_response SELECT solicitud_id, 401, '{"message":"Unauthenticated."}', NULL FROM informes_turno WHERE email = 'b@prueba.test';
SELECT informe_turno_enviar(:'inicio') = 1 AS reintenta_solo_el_rechazado;
SELECT (SELECT confirmado_en IS NOT NULL AND intentos = 1 FROM informes_turno WHERE email = 'a@prueba.test')
   AND (SELECT confirmado_en IS NULL AND intentos = 2 AND ultimo_error LIKE 'HTTP 401%' FROM informes_turno WHERE email = 'b@prueba.test') AS confirma_y_anota_el_error;
-- Sin respuesta pasados diez minutos: reenvía. Al tercer intento se detiene.
UPDATE informes_turno SET enviado_en = now() - interval '10 minutes' WHERE email = 'b@prueba.test';
SELECT informe_turno_enviar(:'inicio') = 1 AS reenvia_si_no_hubo_respuesta;
UPDATE informes_turno SET enviado_en = now() - interval '10 minutes' WHERE email = 'b@prueba.test';
SELECT informe_turno_enviar(:'inicio') = 0 AND (SELECT intentos = 3 FROM informes_turno WHERE email = 'b@prueba.test') AS tres_intentos_como_maximo;
-- Un 200 con «success: false» no es entrega.
UPDATE informes_turno SET intentos = 1, enviado_en = now() - interval '10 minutes' WHERE email = 'b@prueba.test';
INSERT INTO net._http_response SELECT solicitud_id, 200, '{"success": false, "message":"Daily limit"}', NULL FROM informes_turno WHERE email = 'b@prueba.test';
SELECT informe_turno_enviar(:'inicio') = 1 AND (SELECT confirmado_en IS NULL FROM informes_turno WHERE email = 'b@prueba.test') AS exito_falso_no_confirma;

-- 5. Informe por corrida: solo los expedientes de la tanda de esa corrida, más los folios.
DELETE FROM informes_turno; DELETE FROM net.pedidos; DELETE FROM net._http_response;
UPDATE asuntos SET tanda = 0 WHERE id = (SELECT asunto_id FROM expedientes WHERE id = :'e1');
UPDATE asuntos SET tanda = 1 WHERE id IN (SELECT asunto_id FROM expedientes WHERE id IN (:'e2', :'e5'));
UPDATE asuntos SET tanda = 2 WHERE id = (SELECT asunto_id FROM expedientes WHERE id = :'e3');
SELECT informe_turno(:'da', :'inicio', now(), 0::smallint) AS i \gset
SELECT (:'i'::jsonb->>'expedientes_total')::int = 1 AND (:'i'::jsonb->>'folios_total')::int = 1 AND (:'i'::jsonb->>'exito')::boolean
   AND :'i'::jsonb->'expedientes'->0->>'nombre' LIKE 'Alfa%' AS corrida_solo_su_tanda;
SELECT informe_turno_correo(jsonb_set(:'i'::jsonb, '{hora}', '"10:00"')) AS c \gset
SELECT :'c'::jsonb->>'asunto' LIKE 'Lawgic Amparo: corrida de las 10:00 completa · 1 expediente y 1 folio (%' AS asunto_de_corrida;
SELECT :'c'::jsonb->>'texto' LIKE 'Lawgic Amparo · corrida del %' AND :'c'::jsonb->>'texto' LIKE '%en la corrida de las 10:00 del %'
   AND :'c'::jsonb->>'html' NOT LIKE '%Beta%' AND :'c'::jsonb->>'html' NOT LIKE '%Gama%' AS correo_de_corrida;
-- Una corrida que no corrió: lista lo suyo y nada de las otras tandas.
SELECT informe_turno_correo(jsonb_set(informe_turno(:'da', now() + interval '1 minute', now() + interval '2 minutes', 2::smallint), '{hora}', '"11:00"')) AS c \gset
SELECT :'c'::jsonb->>'asunto' LIKE 'Lawgic Amparo: el robot no corrió a las 11:00 · 2 sin revisar (%' AND :'c'::jsonb->>'html' LIKE '%Gama%'
   AND :'c'::jsonb->>'html' NOT LIKE '%Alfa%' AS corrida_que_no_corrio;
-- Para que la prueba no dependa de la hora en que se corre, el recién llegado queda fuera de toda corrida de hoy.
UPDATE expedientes SET creado_en = now() + interval '2 days' WHERE id = :'e6';
-- El reloj: a los 20 minutos de la corrida todavía no manda; a los 25, sí, y solo esa corrida.
SELECT ((now() AT TIME ZONE 'America/Mexico_City')::date + time '10:00') AT TIME ZONE 'America/Mexico_City' AS diez \gset
SELECT informe_corridas_vencidas(:'diez'::timestamptz + interval '20 minutes') = 0 AS antes_de_25_no_manda;
SELECT informe_corridas_vencidas(:'diez'::timestamptz + interval '25 minutes') = 1 AS a_los_25_manda;
SELECT count(*) = 1 AND bool_and(turno = :'diez'::timestamptz) AS solo_la_de_las_diez FROM informes_turno;
SELECT body->>'subject' LIKE '%las 10:00%' AND body->'to'->>'email' = 'a@prueba.test' AS corrida_de_las_diez_a_ana FROM net.pedidos;
-- A los 55 minutos toca la de las 10:30 (Ana y Beto tienen expediente en esa tanda); la de las 10:00 sigue esperando respuesta.
UPDATE informes_turno SET enviado_en = now() - interval '1 minute';
SELECT informe_corridas_vencidas(:'diez'::timestamptz + interval '55 minutes') = 2 AS a_los_55_manda_dos;
SELECT count(*) = 2 AS son_de_la_de_diez_y_media FROM informes_turno WHERE turno = :'diez'::timestamptz + interval '30 minutes';
SELECT count(*) = 2 AND bool_and(body->>'subject' LIKE '%las 10:30%') AS asunto_de_diez_y_media FROM net.pedidos WHERE id > (SELECT min(id) FROM net.pedidos);
-- Pasada una hora la corrida ya no se atiende; en la tarde se atienden las de la tarde.
SELECT informe_corridas_vencidas(:'diez'::timestamptz + interval '3 hours') = 0 AS fuera_de_horario_no_manda;
SELECT informe_corridas_vencidas(:'diez'::timestamptz + interval '9 hours 25 minutes') = 1 AS en_la_tarde_manda;
SELECT count(*) = 1 AS es_la_de_las_siete FROM informes_turno WHERE turno = :'diez'::timestamptz + interval '9 hours';

SELECT NOT has_function_privilege('authenticated', 'informe_turno_enviar(timestamptz, smallint)', 'EXECUTE')
   AND NOT has_function_privilege('authenticated', 'informe_corridas_vencidas(timestamptz)', 'EXECUTE')
   AND NOT has_function_privilege('authenticated', 'informe_turno(uuid, timestamptz, timestamptz, smallint)', 'EXECUTE')
   AND NOT has_function_privilege('authenticated', 'informe_secreto(text)', 'EXECUTE')
   AND NOT has_table_privilege('authenticated', 'informes_turno', 'SELECT') AS reservado;
ROLLBACK;
