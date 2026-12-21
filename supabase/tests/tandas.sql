-- Prueba de las tandas en un PostgreSQL local (ver README, «Pruebas»).
BEGIN;
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('00000000-0000-0000-0000-00000000000a', 'a@prueba.test', '{"nombre":"Ana","despacho":"Despacho A"}');
SET LOCAL request.jwt.claims = '{"sub": "00000000-0000-0000-0000-00000000000a"}';
SELECT despacho_id AS despacho FROM membresias LIMIT 1 \gset

-- Diez asuntos dados de alta uno por uno: cada uno entra a la tanda menos llena.
DO $$ DECLARE d uuid; a uuid; i int; BEGIN
  SELECT despacho_id INTO d FROM membresias LIMIT 1;
  FOR i IN 1..10 LOOP
    INSERT INTO asuntos (organo_id, tipo, numero) VALUES (386, 'amparo_indirecto', i || '/2026') RETURNING id INTO a;
    INSERT INTO expedientes (despacho_id, asunto_id, nombre_interno) VALUES (d, a, 'Asunto ' || i);
  END LOOP;
END $$;
SELECT array_agg(n ORDER BY tanda) = '{4,3,3}' AS reparto_equitativo
  FROM (SELECT tanda, count(*) AS n FROM asuntos GROUP BY tanda) x;

-- Cada tanda trae solo lo suyo y entre las tres cubren toda la cartera, sin repetir.
SELECT (SELECT count(*) FROM robot_asuntos_pendientes(now() + interval '1 minute', 500, NULL, 0::smallint)) = 4
   AND (SELECT count(*) FROM robot_asuntos_pendientes(now() + interval '1 minute', 500, NULL, 1::smallint)) = 3
   AND (SELECT count(*) FROM robot_asuntos_pendientes(now() + interval '1 minute', 500, NULL, 2::smallint)) = 3
   AND (SELECT count(*) FROM robot_asuntos_pendientes(now() + interval '1 minute')) = 10 AS cada_tanda_lo_suyo;
SELECT count(DISTINCT asunto_id) = 10 AS las_tres_cubren_todo FROM (
  SELECT asunto_id FROM robot_asuntos_pendientes(now() + interval '1 minute', 500, NULL, 0::smallint) UNION ALL
  SELECT asunto_id FROM robot_asuntos_pendientes(now() + interval '1 minute', 500, NULL, 1::smallint) UNION ALL
  SELECT asunto_id FROM robot_asuntos_pendientes(now() + interval '1 minute', 500, NULL, 2::smallint)) x;

-- Lo revisado en una tanda no vuelve a salir en esa corrida; las otras tandas siguen intactas.
SELECT robot_guardar_revision(asunto_id, 'sin_cambios') IS NOT NULL AS revisa_tanda_0
  FROM robot_asuntos_pendientes(now() - interval '1 minute', 500, NULL, 0::smallint);
SELECT (SELECT count(*) FROM robot_asuntos_pendientes(now(), 500, NULL, 0::smallint)) = 0
   AND (SELECT count(*) FROM robot_asuntos_pendientes(now() + interval '1 minute', 500, NULL, 1::smallint)) = 3 AS la_tanda_revisada_sale_de_la_cola;
SELECT rescatar_barrido(now(), 0::smallint) IS NULL AND rescatar_barrido(now() + interval '1 minute', 1::smallint) IS NOT NULL AS rescate_por_tanda;

-- Bajas: se archivan los cuatro de la tanda 0. El reequilibrio deja las tandas con diferencia de uno.
UPDATE expedientes SET archivado_en = now() WHERE asunto_id IN (SELECT id FROM asuntos WHERE tanda = 0);
SELECT reequilibrar_tandas() = 2 AS mueve_dos;
SELECT max(n) - min(n) <= 1 AND sum(n) = 6 AND count(*) = 3 AS queda_equilibrado
  FROM (SELECT t, (SELECT count(*) FROM asuntos a WHERE a.tanda = t AND asunto_en_monitoreo(a.id)) AS n FROM generate_series(0, 2) t) x;
SELECT reequilibrar_tandas() = 0 AS ya_no_mueve;

-- Un alta nueva cae en la tanda con menos asuntos activos.
SELECT tanda_menos_llena() AS esperada \gset
INSERT INTO asuntos (organo_id, tipo, numero) VALUES (386, 'amparo_indirecto', '99/2026') RETURNING tanda = :esperada AS alta_va_a_la_menos_llena;

-- Trescientos asuntos: cien por tanda.
DO $$ DECLARE d uuid; a uuid; i int; BEGIN
  SELECT despacho_id INTO d FROM membresias LIMIT 1;
  DELETE FROM expedientes; DELETE FROM asuntos;
  FOR i IN 1..300 LOOP
    INSERT INTO asuntos (organo_id, tipo, numero) VALUES (386, 'amparo_indirecto', (1000 + i) || '/2026') RETURNING id INTO a;
    INSERT INTO expedientes (despacho_id, asunto_id, nombre_interno) VALUES (d, a, 'Asunto ' || i);
  END LOOP;
END $$;
SELECT min(n) = 100 AND max(n) = 100 AS trescientos_son_cien_por_tanda FROM (SELECT tanda, count(*) AS n FROM asuntos GROUP BY tanda) x;

SELECT NOT has_function_privilege('authenticated', 'lanzar_barrido(timestamptz, smallint)', 'EXECUTE')
   AND NOT has_function_privilege('authenticated', 'reequilibrar_tandas()', 'EXECUTE') AS reservado;
ROLLBACK;
