-- Prueba de las alertas en un PostgreSQL local (ver README, «Pruebas»).
-- Todo corre en una transacción que se deshace al final. Dentro de una transacción
-- now() no avanza, así que «el pasado» se simula restando horas a las marcas de tiempo.
BEGIN;
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('00000000-0000-0000-0000-00000000000a', 'a@prueba.test', '{"nombre":"Ana","despacho":"Despacho A"}'),
  ('00000000-0000-0000-0000-00000000000b', 'b@prueba.test', '{"nombre":"Beto","despacho":"Despacho B"}');
\set ana  '00000000-0000-0000-0000-00000000000a'
\set beto '00000000-0000-0000-0000-00000000000b'

SET LOCAL request.jwt.claims = '{"sub": "00000000-0000-0000-0000-00000000000a"}';
SET LOCAL ROLE authenticated;
SELECT alta_folio((SELECT despacho_id FROM membresias WHERE usuario_id = usuario_actual()), '10000003/2026', 'Cliente · amparo laboral') AS folio_a \gset
RESET ROLE;

-- Ana y Beto piden avisos por WhatsApp y Telegram desde hace tres horas.
INSERT INTO preferencias_alerta (despacho_id, usuario_id, evento, canal, creada_en)
SELECT m.despacho_id, m.usuario_id, ev::evento_alerta, c::canal_alerta, now() - interval '3 hours'
  FROM membresias m, (VALUES ('actuacion_nueva'), ('folio_turnado')) e(ev), (VALUES ('whatsapp'), ('telegram')) k(c);
UPDATE usuarios SET whatsapp = '+520000000001', telegram_chat_id = '111' WHERE id = :'ana';

SELECT count(*) = 0 AS nada_pendiente_al_inicio FROM robot_alertas_pendientes();

-- El folio se turna: Ana recibe el aviso del turno; Beto, de otro despacho, nada.
SELECT robot_guardar_folio(:'folio_a', '{"estado":"turnado","organo":"Juzgado Séptimo de Distrito en Materia de Trabajo en el Estado de Jalisco, con residencia en Zapopan","tipo_asunto":"Amparo Indirecto","expediente":"124/2026","campos":{}}');
SELECT e.asunto_id AS asunto FROM folios f JOIN expedientes e ON e.id = f.expediente_id WHERE f.id = :'folio_a' \gset
SELECT count(*) = 1 AND bool_and(usuario_id = :'ana') AS solo_ana_recibe FROM robot_alertas_pendientes();
SELECT jsonb_array_length(folios) = 1 AND jsonb_array_length(actuaciones) = 0
       AND (folios->0->>'en_monitoreo')::boolean AND folios->0->>'numero_expediente' = '124/2026'
       AND canales @> '{whatsapp,telegram}' AND whatsapp = '+520000000001' AS aviso_de_folio_turnado
  FROM robot_alertas_pendientes();

-- Carga inicial del expediente: no es novedad.
SELECT robot_guardar_revision(:'asunto', 'sin_cambios', '{}', '[{"huella":"h1","tipo":"acuerdo","fecha":"2026-12-01","titulo":"Se admite la demanda"}]');
SELECT jsonb_array_length(actuaciones) = 0 AS carga_inicial_no_se_avisa FROM robot_alertas_pendientes();
UPDATE revisiones  SET terminada_en = now() - interval '2 hours', iniciada_en = now() - interval '2 hours' WHERE asunto_id = :'asunto';
UPDATE actuaciones SET detectado_en = now() - interval '2 hours' WHERE asunto_id = :'asunto';

-- Segunda lectura: un acuerdo y una sentencia nuevos. La sentencia va primero.
SELECT robot_guardar_revision(:'asunto', 'sin_cambios', '{}', '[
  {"huella":"h1","tipo":"acuerdo","fecha":"2026-12-01","titulo":"Se admite la demanda"},
  {"huella":"h2","tipo":"acuerdo","fecha":"2026-12-15","titulo":"Se tiene por rendido el informe justificado"},
  {"huella":"h3","tipo":"sentencia","fecha":"2026-12-16","titulo":"La Justicia de la Unión ampara y protege"}]');
SELECT jsonb_array_length(actuaciones) = 2 AND (actuaciones->0->>'destacada')::boolean
       AND actuaciones->0->>'titulo' LIKE 'La Justicia%' AND NOT (actuaciones->1->>'destacada')::boolean
       AND actuaciones->0->>'numero' = '124/2026' AND actuaciones->0->>'tipo_asunto' = 'amparo_indirecto'
       AND actuaciones->0->>'nombre_interno' = 'Cliente · amparo laboral' AS dos_novedades_sentencia_primero
  FROM robot_alertas_pendientes();
SELECT rescatar_barrido(now() - interval '1 day') IS NOT NULL AS rescate_relanza_por_avisos;

-- WhatsApp falla (ventana cerrada): todo sigue pendiente.
SELECT array_agg((x->>'actuacion_id')::uuid) AS acts FROM robot_alertas_pendientes(), jsonb_array_elements(actuaciones) x \gset
SELECT robot_registrar_alertas(:'ana', 'whatsapp', 'fallido', :'acts', ARRAY[:'folio_a']::uuid[], NULL, 'Ventana de 24 horas de WhatsApp cerrada') = 3 AS registra_tres_fallidas;
SELECT jsonb_array_length(actuaciones) = 2 AND jsonb_array_length(folios) = 1 AS lo_fallido_sigue_pendiente FROM robot_alertas_pendientes();

-- Telegram entrega: ya no queda nada, y hay constancia de ambos intentos.
SELECT robot_registrar_alertas(:'ana', 'telegram', 'enviado', :'acts', ARRAY[:'folio_a']::uuid[], 'tg:77') = 3 AS registra_tres_enviadas;
SELECT count(*) = 0 AS nada_pendiente_tras_enviar FROM robot_alertas_pendientes();
SELECT count(*) FILTER (WHERE estado = 'enviado' AND canal = 'telegram' AND id_proveedor = 'tg:77' AND enviada_en IS NOT NULL) = 3
       AND count(*) FILTER (WHERE estado = 'fallido' AND canal = 'whatsapp' AND error LIKE 'Ventana%') = 3
       AND count(*) FILTER (WHERE evento = 'folio_turnado') = 2 AND count(*) FILTER (WHERE expediente_id IS NULL) = 0 AS constancia_de_envios
  FROM notificaciones WHERE usuario_id = :'ana';
SELECT rescatar_barrido(now() - interval '1 day') IS NULL AS rescate_no_relanza_sin_pendientes;

-- Un enviado no se degrada a fallido; repetir el registro no duplica.
SELECT robot_registrar_alertas(:'ana', 'telegram', 'fallido', :'acts', ARRAY[:'folio_a']::uuid[], NULL, 'tarde') = 0 AS enviado_no_se_degrada;
SELECT count(*) = 6 AS sin_duplicados FROM notificaciones WHERE usuario_id = :'ana';

-- El correo es una vía aparte: aunque el mensaje ya salió, el correo sigue pendiente hasta enviarse.
INSERT INTO preferencias_alerta (despacho_id, usuario_id, evento, canal, creada_en)
SELECT despacho_id, usuario_id, ev::evento_alerta, 'correo', now() - interval '3 hours'
  FROM membresias, (VALUES ('actuacion_nueva'), ('folio_turnado')) e(ev) WHERE usuario_id = :'ana';
SELECT jsonb_array_length(actuaciones) = 2 AND jsonb_array_length(folios) = 1 AND email = 'a@prueba.test' AND canales @> '{correo}'
       AND (actuaciones->0->>'por_correo')::boolean AND NOT (actuaciones->0->>'por_mensaje')::boolean
       AND (folios->0->>'por_correo')::boolean AND NOT (folios->0->>'por_mensaje')::boolean
       AND actuaciones->0 ? 'sintesis' AND actuaciones->0 ? 'resumen' AS correo_pendiente_aparte
  FROM robot_alertas_pendientes();
SELECT robot_guardar_resumenes(jsonb_build_array(jsonb_build_object('actuacion_id', (:'acts'::uuid[])[1], 'resumen', 'El juzgado concedió el amparo.')), 'modelo-de-prueba') = 1 AS guarda_resumen;
SELECT count(*) = 1 AS resumen_viaja_en_el_aviso FROM robot_alertas_pendientes(), jsonb_array_elements(actuaciones) x WHERE x->>'resumen' = 'El juzgado concedió el amparo.';
-- Con un correo de avisos distinto del de la cuenta, los avisos van a ése.
UPDATE usuarios SET correo_avisos = 'avisos@prueba.test' WHERE id = :'ana';
SELECT bool_and(email = 'avisos@prueba.test') AS usa_el_correo_de_avisos FROM robot_alertas_pendientes();
UPDATE usuarios SET correo_avisos = NULL WHERE id = :'ana';
SELECT bool_and(email = 'a@prueba.test') AS sin_el_vuelve_al_de_la_cuenta FROM robot_alertas_pendientes();

-- El correo sale con una actuación sin resumen: queda marcada y entra a la lista de complementos.
SELECT robot_registrar_alertas(:'ana', 'correo', 'enviado', :'acts', ARRAY[:'folio_a']::uuid[], 'sender:1', NULL, ARRAY[(:'acts'::uuid[])[2]]) = 3 AS registra_correo;
SELECT count(*) = 0 AS nada_pendiente_tras_el_correo FROM robot_alertas_pendientes();
SELECT count(*) = 1 AND bool_and(actuacion_id = (:'acts'::uuid[])[2]) AS marca_la_que_fue_sin_resumen FROM notificaciones WHERE sin_resumen;
SELECT count(*) = 1 AND bool_and(usuario_id = :'ana' AND email = 'a@prueba.test' AND jsonb_array_length(actuaciones) = 1
       AND (actuaciones->0->>'actuacion_id')::uuid = (:'acts'::uuid[])[2] AND actuaciones->0 ? 'sintesis' AND actuaciones->0->>'numero' = '124/2026') AS complemento_pendiente
  FROM robot_resumenes_pendientes();
-- Llega el resumen y se entrega el complemento: sale de la lista.
SELECT robot_resumen_entregado(:'ana', ARRAY[(:'acts'::uuid[])[2]]) = 1 AS complemento_entregado;
SELECT count(*) = 0 AS sin_complementos_pendientes FROM robot_resumenes_pendientes();
-- Un complemento viejo (más de 48 horas) ya no se persigue.
UPDATE notificaciones SET sin_resumen = true, enviada_en = now() - interval '49 hours' WHERE actuacion_id = (:'acts'::uuid[])[2] AND canal = 'correo';
SELECT count(*) = 0 AS complemento_caduca_a_las_48_horas FROM robot_resumenes_pendientes();

-- Quien solo pide sentencias y suspensiones no recibe los acuerdos de trámite.
DELETE FROM notificaciones;
UPDATE preferencias_alerta SET activo = false WHERE usuario_id = :'ana' AND evento = 'actuacion_nueva';
INSERT INTO preferencias_alerta (despacho_id, usuario_id, evento, canal, creada_en)
SELECT despacho_id, usuario_id, 'sentencia_o_suspension', 'whatsapp', now() - interval '3 hours' FROM membresias WHERE usuario_id = :'ana';
SELECT jsonb_array_length(actuaciones) = 1 AND actuaciones->0->>'titulo' LIKE 'La Justicia%' AS solo_la_sentencia FROM robot_alertas_pendientes();

-- Lo anterior a la preferencia no se avisa.
UPDATE preferencias_alerta SET creada_en = now() + interval '1 minute';
SELECT count(*) = 0 AS nada_anterior_a_la_preferencia FROM robot_alertas_pendientes();

-- Las funciones del robot no son para los usuarios.
SELECT NOT has_function_privilege('authenticated', 'robot_alertas_pendientes()', 'EXECUTE')
   AND NOT has_function_privilege('anon', 'robot_registrar_alertas(uuid, canal_alerta, estado_envio, uuid[], uuid[], text, text, uuid[])', 'EXECUTE') AS robot_reservado;
ROLLBACK;
