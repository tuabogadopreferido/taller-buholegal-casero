-- Prueba de la API para agentes en un PostgreSQL local (ver README, «Pruebas»).
BEGIN;
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('00000000-0000-0000-0000-00000000000a', 'a@prueba.test', '{"nombre":"Ana","despacho":"Despacho A"}'),
  ('00000000-0000-0000-0000-00000000000b', 'b@prueba.test', '{"nombre":"Beto","despacho":"Despacho B"}');
\set ana  '00000000-0000-0000-0000-00000000000a'
\set beto '00000000-0000-0000-0000-00000000000b'
SELECT despacho_id AS da FROM membresias WHERE usuario_id = :'ana' \gset
SELECT despacho_id AS db FROM membresias WHERE usuario_id = :'beto' \gset

-- Llaves: solo se guarda la huella.
INSERT INTO api_llaves (nombre, huella, despacho_id, usuario_id) VALUES ('Agentes de Ana', encode(sha256('llave-de-prueba'::bytea), 'hex'), :'da', :'ana');
SELECT (api_entrar(encode(sha256('llave-de-prueba'::bytea), 'hex'), '10.0.0.1')->>'ok')::boolean
   AND api_entrar(encode(sha256('llave-de-prueba'::bytea), 'hex'), '10.0.0.1')->>'usuario_id' = :'ana' AS llave_valida_entra;
SELECT NOT (api_entrar(encode(sha256('otra'::bytea), 'hex'), '10.0.0.2')->>'ok')::boolean AS llave_invalida_no_entra;
-- Diez rechazos desde una dirección la bloquean, incluso con la llave buena; otra dirección sigue entrando.
SELECT count(*) = 9 AS nueve_rechazos_mas FROM generate_series(1, 9) g, LATERAL api_entrar(encode(sha256(('x' || g)::bytea), 'hex'), '10.0.0.2') r WHERE NOT (r->>'ok')::boolean;
SELECT (api_entrar(encode(sha256('llave-de-prueba'::bytea), 'hex'), '10.0.0.2')->>'bloqueado')::boolean AS direccion_bloqueada;
SELECT (api_entrar(encode(sha256('llave-de-prueba'::bytea), 'hex'), '10.0.0.1')->>'ok')::boolean AS otra_direccion_sigue;
UPDATE api_llaves SET activa = false;
SELECT NOT (api_entrar(encode(sha256('llave-de-prueba'::bytea), 'hex'), '10.0.0.1')->>'ok')::boolean AS llave_revocada_no_entra;

-- Órganos: por palabras, sin acentos.
SELECT jsonb_array_length(api_organos('primero distrito hidalgo')) = 1 AND (api_organos('primero distrito hidalgo')->0->>'id')::int = 386 AS busca_organo;
SELECT jsonb_array_length(api_organos('juzgado', 5)) = 5 AS respeta_limite;

-- Alta de expediente a nombre de Ana.
SELECT api_alta_expediente(:'ana', :'da', 386, 'amparo_indirecto', '0077/2026', '  Cliente X · amparo  ', 'Juan Pérez') AS e1 \gset
SELECT (:'e1'::jsonb)->>'numero' = '77/2026' AND (:'e1'::jsonb)->>'nombre' = 'Cliente X · amparo' AND (:'e1'::jsonb)->>'estado' = 'activo'
   AND (:'e1'::jsonb)->>'organo' LIKE 'Juzgado Primero%' AND NOT ((:'e1'::jsonb)->>'reactivado')::boolean AS alta_expediente;
SELECT count(*) = 1 AS alta_con_identidad_de_ana FROM expedientes e JOIN expediente_usuarios eu ON eu.expediente_id = e.id
 WHERE e.creado_por = :'ana' AND eu.usuario_id = :'ana' AND eu.rol = 'responsable';
DO $$ BEGIN
  PERFORM api_alta_expediente('00000000-0000-0000-0000-00000000000a', (SELECT despacho_id FROM membresias WHERE usuario_id = '00000000-0000-0000-0000-00000000000a'), 386, 'amparo_indirecto', '77/2026', 'repetido');
  RAISE EXCEPTION 'debió rechazar el repetido';
EXCEPTION WHEN unique_violation THEN NULL; END $$;
DO $$ BEGIN
  PERFORM api_alta_expediente('00000000-0000-0000-0000-00000000000a', (SELECT despacho_id FROM membresias WHERE usuario_id = '00000000-0000-0000-0000-00000000000a'), 386, 'juicio_oral', '78/2026', 'tipo malo');
  RAISE EXCEPTION 'debió rechazar el tipo';
EXCEPTION WHEN invalid_parameter_value THEN NULL; END $$;
-- Una llave de Ana no puede dar de alta en el despacho de Beto.
DO $$ BEGIN
  PERFORM api_alta_expediente('00000000-0000-0000-0000-00000000000a', (SELECT despacho_id FROM membresias WHERE usuario_id = '00000000-0000-0000-0000-00000000000b'), 386, 'amparo_indirecto', '79/2026', 'ajeno');
  RAISE EXCEPTION 'debió rechazar el despacho ajeno';
EXCEPTION WHEN insufficient_privilege THEN NULL; END $$;

-- Lectura: por número, por id, con actuaciones; cada despacho ve lo suyo.
SELECT robot_guardar_revision((SELECT asunto_id FROM expedientes LIMIT 1), 'sin_cambios', '{}',
  '[{"huella":"h1","tipo":"acuerdo","fecha":"2026-12-01","titulo":"Se admite la demanda","sintesis":"Texto del acuerdo"}]') IS NOT NULL AS carga;
SELECT api_ficha_expediente(api_un_expediente(:'da', ' 077/2026 '), 5) AS f1 \gset
SELECT jsonb_array_length((:'f1'::jsonb)->'actuaciones') = 1 AND (:'f1'::jsonb)->'actuaciones'->0->>'sintesis' = 'Texto del acuerdo'
   AND ((:'f1'::jsonb)->>'total_actuaciones')::int = 1 AS ficha_con_actuaciones;
SELECT api_un_expediente(:'da', (:'f1'::jsonb)->>'id') = ((:'f1'::jsonb)->>'id')::uuid AS resuelve_por_id;
SELECT jsonb_array_length(api_expedientes(:'da')) = 1 AND jsonb_array_length(api_expedientes(:'db')) = 0
   AND jsonb_array_length(api_expedientes(:'da', 'activos', 'cliente x')) = 1 AND jsonb_array_length(api_expedientes(:'da', 'activos', 'zzz')) = 0 AS lista_por_despacho;
DO $$ BEGIN
  PERFORM api_un_expediente((SELECT despacho_id FROM membresias WHERE usuario_id = '00000000-0000-0000-0000-00000000000b'), '77/2026');
  RAISE EXCEPTION 'el despacho de Beto no debe ver el expediente de Ana';
EXCEPTION WHEN no_data_found THEN NULL; END $$;

-- El mismo número en otro órgano: la referencia por número queda ambigua hasta acotarla.
SELECT api_alta_expediente(:'ana', :'da', 5763, 'amparo_indirecto', '77/2026', 'Otro con el mismo número') IS NOT NULL AS segundo;
DO $$ BEGIN
  PERFORM api_un_expediente((SELECT despacho_id FROM membresias WHERE usuario_id = '00000000-0000-0000-0000-00000000000a'), '77/2026');
  RAISE EXCEPTION 'debió avisar que es ambiguo';
EXCEPTION WHEN cardinality_violation THEN NULL; END $$;
SELECT api_ficha_expediente(api_un_expediente(:'da', '77/2026', 5763))->>'nombre' = 'Otro con el mismo número' AS acotado_por_organo;
SELECT jsonb_array_length(api_asuntos_de(:'da', ARRAY['77/2026', 'no-existe'])->0->'expedientes') = 2
   AND jsonb_array_length(api_asuntos_de(:'da', ARRAY['77/2026', 'no-existe'])->1->'expedientes') = 0 AS resuelve_lista_para_revisar;

-- Baja: se archiva, sale de la cola del robot y de la lista de activos; el alta lo reactiva.
SELECT api_baja_expediente(:'ana', :'da', '77/2026', 386)->>'estado' = 'archivado' AS baja_archiva;
SELECT jsonb_array_length(api_expedientes(:'da')) = 1 AND jsonb_array_length(api_expedientes(:'da', 'archivados')) = 1
   AND jsonb_array_length(api_expedientes(:'da', 'todos')) = 2 AS baja_sale_de_activos;
SELECT count(*) = 1 AS baja_sale_de_la_cola FROM robot_asuntos_pendientes(now() + interval '1 minute');
SELECT count(*) = 1 AS no_se_borra_nada FROM actuaciones;
SELECT (r->>'reactivado')::boolean AND r->>'estado' = 'activo' AND r->>'nombre' = 'Reactivado' AND (r->>'total_actuaciones')::int = 1 AS alta_reactiva
  FROM api_alta_expediente(:'ana', :'da', 386, 'amparo_indirecto', '77/2026', 'Reactivado') r;
SELECT count(*) FILTER (WHERE accion = 'expediente.baja') = 1 AND count(*) FILTER (WHERE accion = 'expediente.reactiva') = 1
   AND count(*) FILTER (WHERE accion = 'expediente.alta') = 2 AS queda_en_bitacora FROM bitacora WHERE usuario_id = :'ana';

-- Folios.
SELECT api_alta_folio(:'ana', :'da', ' 10000004/2026 ', 'Demanda nueva', 'María López') AS fo \gset
SELECT (:'fo'::jsonb)->>'folio' = '10000004/2026' AND (:'fo'::jsonb)->>'estado' = 'en_espera' AS alta_folio;
SELECT api_un_folio(:'da', '10000004/2026') = ((:'fo'::jsonb)->>'id')::uuid AND jsonb_array_length(api_folios(:'da')) = 1 AND jsonb_array_length(api_folios(:'db')) = 0 AS lee_folio;
-- (Cada comprobación va en su propia consulta: una función STABLE no ve lo que otra cambió en la misma.)
SELECT api_baja_folio(:'ana', :'da', '10000004/2026')->>'estado' = 'archivado' AS baja_folio;
SELECT jsonb_array_length(api_folios(:'da')) = 0 AND jsonb_array_length(api_folios(:'da', 'archivados')) = 1 AS folio_sale_de_activos;
SELECT count(*) = 0 AS folio_archivado_sale_de_la_cola FROM robot_folios_pendientes(now() + interval '1 minute');
SELECT (api_alta_folio(:'ana', :'da', '10000004/2026', 'Demanda nueva')->>'reactivado')::boolean AS alta_reactiva_folio;
SELECT jsonb_array_length(api_folios(:'da')) = 1 AS folio_vuelve_a_activos;

-- Novedades: la carga inicial no cuenta; lo detectado después sí.
SELECT jsonb_array_length(api_novedades(:'da')) = 0 AS carga_inicial_no_es_novedad;
UPDATE revisiones SET terminada_en = now() - interval '2 hours'; UPDATE actuaciones SET detectado_en = now() - interval '2 hours';
SELECT robot_guardar_revision((SELECT asunto_id FROM expedientes WHERE nombre_interno = 'Reactivado'), 'sin_cambios', '{}',
  '[{"huella":"h2","tipo":"sentencia","fecha":"2026-12-18","titulo":"Se concede el amparo"}]') IS NOT NULL AS segunda;
SELECT jsonb_array_length(n) = 1 AND (n->0->>'destacada')::boolean AND n->0->>'numero' = '77/2026' AND jsonb_array_length(api_novedades(:'db')) = 0
   AND jsonb_array_length(api_novedades(:'da', now() + interval '1 minute')) = 0 AS novedades
  FROM api_novedades(:'da', now() - interval '1 hour') n;

-- Estado.
SELECT (s->>'expedientes_activos')::int = 2 AND (s->>'folios_en_espera')::int = 1 AND s->'horario'->'manana'->>0 = '10:00'
   AND (SELECT sum(value::int) FROM jsonb_each_text(s->'por_tanda')) = 2 AS estado FROM api_estado(:'da') s;

-- Pausar, reanudar y renombrar sin dar de baja.
SELECT r->>'estado' = 'en_pausa' AND r->>'nombre' = 'Reactivado' AS pausa FROM api_editar_expediente(:'ana', :'da', '77/2026', 386, NULL, NULL, false) r;
SELECT count(*) = 1 AS en_pausa_sale_de_la_cola FROM robot_asuntos_pendientes(now() + interval '1 minute');
SELECT r->>'estado' = 'activo' AND r->>'nombre' = 'Nombre nuevo' AS reanuda_y_renombra FROM api_editar_expediente(:'ana', :'da', '77/2026', 386, NULL, '  Nombre nuevo ', true) r;
DO $$ BEGIN
  PERFORM api_editar_expediente('00000000-0000-0000-0000-00000000000a', (SELECT despacho_id FROM membresias WHERE usuario_id = '00000000-0000-0000-0000-00000000000a'), '77/2026', 386);
  RAISE EXCEPTION 'debió pedir algo que cambiar';
EXCEPTION WHEN invalid_parameter_value THEN NULL; END $$;
SELECT api_editar_folio(:'ana', :'da', '10000004/2026', 'Folio renombrado')->>'nombre' = 'Folio renombrado' AS renombra_folio;

-- Una llave por agente: se crean con nombre, se listan sin su valor y se revocan.
SELECT api_llave_crear(:'ana', :'da', ' Bruno ', encode(sha256('llave-de-bruno'::bytea), 'hex')) AS kb \gset
SELECT api_llave_crear(:'ana', :'da', 'Administración', encode(sha256('llave-admin'::bytea), 'hex'), true) AS ka \gset
SELECT (r->>'ok')::boolean AND r->>'llave' = 'Bruno' AND NOT (r->>'admin')::boolean AND r->>'llave_id' = (:'kb'::jsonb)->>'id' AS llave_de_agente_entra
  FROM api_entrar(encode(sha256('llave-de-bruno'::bytea), 'hex'), '10.0.0.9') r;
SELECT (api_entrar(encode(sha256('llave-admin'::bytea), 'hex'), '10.0.0.9')->>'admin')::boolean AS llave_admin_lo_dice;
DO $$ BEGIN
  PERFORM api_llave_crear('00000000-0000-0000-0000-00000000000a', (SELECT despacho_id FROM membresias WHERE usuario_id = '00000000-0000-0000-0000-00000000000a'), 'bruno', repeat('a', 64));
  RAISE EXCEPTION 'debió rechazar el nombre repetido';
EXCEPTION WHEN unique_violation THEN NULL; END $$;
SELECT jsonb_array_length(l) = 3 AND NOT (l::text LIKE '%huella%') AND jsonb_array_length(api_llaves_lista(:'db')) = 0 AS lista_llaves_sin_valor FROM api_llaves_lista(:'da') l;
DO $$ BEGIN
  PERFORM api_llave_revocar((SELECT despacho_id FROM membresias WHERE usuario_id = '00000000-0000-0000-0000-00000000000a'), 'Administración', (SELECT id FROM api_llaves WHERE nombre = 'Administración'));
  RAISE EXCEPTION 'una llave no debe revocarse a sí misma';
EXCEPTION WHEN insufficient_privilege THEN NULL; END $$;
SELECT api_llave_revocar(:'da', 'bruno', ((:'ka'::jsonb)->>'id')::uuid)->>'nombre' = 'Bruno' AS revoca_por_nombre;
SELECT NOT (api_entrar(encode(sha256('llave-de-bruno'::bytea), 'hex'), '10.0.0.9')->>'ok')::boolean AS llave_revocada_ya_no_entra;

-- Bitácora por llave.
SELECT api_anotar(:'da', :'ana', 'Bruno', 'expediente.alta', 'expedientes', 'x', '{"numero":"77/2026"}') IS NULL AS anota;
SELECT jsonb_array_length(b) = 1 AND b->0->>'llave' = 'Bruno' AND b->0->>'accion' = 'api.expediente.alta' AND b->0->'datos'->>'numero' = '77/2026'
   AND jsonb_array_length(api_bitacora(:'db')) = 0 AS bitacora_por_llave FROM api_bitacora(:'da') b;

-- Nada de esto es para los usuarios de la app.
SELECT NOT has_table_privilege('authenticated', 'api_llaves', 'SELECT') AND NOT has_table_privilege('anon', 'api_llaves', 'SELECT')
   AND NOT has_function_privilege('authenticated', 'api_entrar(text, text)', 'EXECUTE')
   AND NOT has_function_privilege('authenticated', 'api_alta_expediente(uuid, uuid, integer, text, text, text, text)', 'EXECUTE')
   AND NOT has_function_privilege('anon', 'api_actuar_como(uuid)', 'EXECUTE') AS reservado_al_servicio;
ROLLBACK;
