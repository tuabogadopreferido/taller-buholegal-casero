-- =====================================================================
-- Lawgic Amparo · pruebas del esquema
-- Uso:  createdb amparo_prueba
--       psql -d amparo_prueba -v ON_ERROR_STOP=1 -f db/schema.sql -f db/pruebas.sql
-- Cada bloque ASSERT detiene el script si una regla no se cumple. Datos ficticios.
-- =====================================================================
\set ON_ERROR_STOP 1
\set QUIET 1

-- ---------------------------------------------------------------------
-- Escenario (como dueño de la base)
-- ---------------------------------------------------------------------
INSERT INTO circuitos VALUES (1, 'Primer Circuito', 'Ciudad de México'), (3, 'Tercer Circuito', 'Jalisco');
INSERT INTO organos (id, circuito_id, tipo, nombre) VALUES
 (10, 1, 'juzgado_distrito',   'Juzgado Tercero de Distrito en Materia Administrativa en la Ciudad de México'),
 (20, 3, 'juzgado_distrito',   'Juzgado Primero de Distrito en Materia Administrativa y de Trabajo en el Estado de Jalisco'),
 (30, 1, 'tribunal_colegiado', 'Primer Tribunal Colegiado en Materia Administrativa del Primer Circuito');

INSERT INTO despachos (id, nombre, slug, limite_expedientes) VALUES
 ('d1000000-0000-0000-0000-000000000001', 'Robles y Estrada', 'robles-estrada', NULL),
 ('d2000000-0000-0000-0000-000000000002', 'Otro Despacho',    'otro',           2);
INSERT INTO usuarios (id, nombre_usuario, email, nombre) VALUES
 ('a1000000-0000-0000-0000-000000000001', 'ana.robles',  'ana@ejemplo.mx',     'Ana, administradora D1'),
 ('b1000000-0000-0000-0000-000000000001', 'mariana.ruiz','mariana@ejemplo.mx', 'Mariana, abogada D1'),
 ('c1000000-0000-0000-0000-000000000001', 'luis.pena',   'luis@ejemplo.mx',    'Luis, consulta D1'),
 ('a2000000-0000-0000-0000-000000000002', 'pedro.otro',  'pedro@otro.mx',      'Pedro, administrador D2');
INSERT INTO membresias (despacho_id, usuario_id, rol, alcance) VALUES
 ('d1000000-0000-0000-0000-000000000001', 'a1000000-0000-0000-0000-000000000001', 'administrador', 'toda'),
 ('d1000000-0000-0000-0000-000000000001', 'b1000000-0000-0000-0000-000000000001', 'abogado',       'asignados'),
 ('d1000000-0000-0000-0000-000000000001', 'c1000000-0000-0000-0000-000000000001', 'consulta',      'asignados'),
 ('d2000000-0000-0000-0000-000000000002', 'a2000000-0000-0000-0000-000000000002', 'administrador', 'toda');

-- Altas hechas por los usuarios, a través de la app
\o /dev/null
BEGIN; SET LOCAL ROLE app_usuario; SET LOCAL app.usuario_id = 'a1000000-0000-0000-0000-000000000001';
SELECT alta_expediente('d1000000-0000-0000-0000-000000000001', 10, 'amparo_indirecto', '1418/2026', 'Altamira · clausura', NULL, NULL, 'Grupo Altamira, S.A. de C.V.');
SELECT alta_expediente('d1000000-0000-0000-0000-000000000001', 20, 'amparo_indirecto', '734/2026',  'Chapalita · uso de suelo', NULL, 'b1000000-0000-0000-0000-000000000001', 'Colonos de Chapalita, A.C.');
SELECT alta_expediente('d1000000-0000-0000-0000-000000000001', 30, 'amparo_revision',  '339/2026',  'Altamira · revisión');
COMMIT;
BEGIN; SET LOCAL ROLE app_usuario; SET LOCAL app.usuario_id = 'a2000000-0000-0000-0000-000000000002';
SELECT alta_expediente('d2000000-0000-0000-0000-000000000002', 10, 'amparo_indirecto', '1418/2026', 'Tercero interesado');
SELECT alta_expediente('d2000000-0000-0000-0000-000000000002', 20, 'amparo_indirecto', '999/2026',  'Otro amparo', NULL, NULL, 'GRUPO ALTAMIRA SA DE CV');
COMMIT;
\o

-- El robot de monitoreo (dueño) carga lo que publica el PJF
DO $$
DECLARE
  a1418 uuid := (SELECT id FROM asuntos WHERE numero = '1418/2026');
  a734  uuid := (SELECT id FROM asuntos WHERE numero = '734/2026');
  a339  uuid := (SELECT id FROM asuntos WHERE numero = '339/2026');
  a999  uuid := (SELECT id FROM asuntos WHERE numero = '999/2026');
  demanda uuid; admision uuid; sentencia uuid; req734 uuid;
  quejoso uuid; alcaldia uuid;
BEGIN
  UPDATE asuntos SET acto_reclamado = 'Orden de clausura del establecimiento mercantil emitida por la alcaldía' WHERE id = a1418;
  UPDATE asuntos SET acto_reclamado = 'Cambio de uso de suelo autorizado por el ayuntamiento' WHERE id = a734;
  UPDATE asuntos SET asunto_origen_id = a1418 WHERE id = a339;

  quejoso  := (SELECT persona_id FROM menciones WHERE asunto_id = a1418 AND calidad = 'quejoso');
  alcaldia := registrar_mencion(a1418, 'Alcaldía Benito Juárez', 'autoridad_responsable', NULL, NULL, 'datos_generales_pjf');

  -- Promoción de demanda, el acuerdo que la admite y la sentencia, con todas sus fechas
  INSERT INTO actuaciones (asunto_id, tipo, clase, fecha, titulo, promovente_id, fuente, huella)
  VALUES (a1418, 'promocion', 'demanda', '2026-09-23', 'Demanda de amparo', quejoso, 'captura', 'p-demanda') RETURNING id INTO demanda;
  INSERT INTO actuacion_fechas (actuacion_id, tipo, fecha) VALUES (demanda, 'presentacion', '2026-09-23');

  INSERT INTO actuaciones (asunto_id, tipo, clase, fecha, titulo, sintesis, responde_a_id, fuente, huella)
  VALUES (a1418, 'acuerdo', 'admision', '2026-09-24', 'Admite la demanda',
          'Se admite la demanda; se designa como perito a Juan Pérez López.', demanda, 'sise', 'h-admision') RETURNING id INTO admision;
  INSERT INTO actuacion_fechas (actuacion_id, tipo, fecha) VALUES (admision, 'emision', '2026-09-24'), (admision, 'publicacion_lista', '2026-09-25');
  INSERT INTO actuacion_fechas (actuacion_id, tipo, fecha, persona_id, medio) VALUES
    (admision, 'notificacion', '2026-09-25', quejoso,  'lista'),
    (admision, 'notificacion', '2026-09-29', alcaldia, 'oficio');
  PERFORM registrar_mencion(a1418, 'Juan Pérez López', 'perito', admision, 'se designa como perito a Juan Pérez López');

  INSERT INTO actuaciones (asunto_id, tipo, clase, fecha, titulo, fuente, huella)
  VALUES (a1418, 'sentencia', 'sentencia', '2026-12-10', 'Sentencia: concede el amparo', 'sise', 'h-sentencia') RETURNING id INTO sentencia;
  INSERT INTO actuacion_fechas (actuacion_id, tipo, fecha) VALUES (sentencia, 'emision', '2026-12-10');
  INSERT INTO audiencias (asunto_id, actuacion_id, tipo, fecha_hora, estado)
  VALUES (a1418, admision, 'constitucional', '2026-11-26 16:00+00', 'celebrada');

  -- En el 734, un acuerdo nombra a la misma persona escrita distinto y cita el 1418
  INSERT INTO actuaciones (asunto_id, tipo, clase, fecha, titulo, sintesis, fuente, huella)
  VALUES (a734, 'acuerdo', 'requerimiento', '2026-12-03', 'Requiere a la autoridad',
          'Se llama como tercero a JUAN PEREZ LOPEZ, relacionado con el amparo 1418/2026 del Juzgado Tercero de Distrito en Materia Administrativa en la Ciudad de México.',
          'sise', 'h-req734') RETURNING id INTO req734;
  INSERT INTO actuacion_fechas (actuacion_id, tipo, fecha) VALUES (req734, 'emision', '2026-12-03');
  PERFORM registrar_mencion(a734, 'JUAN PEREZ LOPEZ', 'tercero_interesado', req734);
  INSERT INTO referencias (actuacion_id, asunto_id, numero_citado, organo_texto, fragmento)
  VALUES (req734, a734, '1418/2026', 'Juzgado Tercero de Distrito en Materia Administrativa en la Ciudad de México',
          'relacionado con el amparo 1418/2026');

  PERFORM detectar_relaciones(a) FROM unnest(ARRAY[a1418, a734, a339, a999]) a;
END $$;

-- ---------------------------------------------------------------------
-- Pruebas de datos (dueño)
-- ---------------------------------------------------------------------
DO $$ BEGIN
  ASSERT normalizar_nombre('GRUPO ALTAMIRA SA DE CV') = 'grupo altamira', 'normaliza persona moral';
  ASSERT normalizar_nombre('Grupo Altamira, S.A. de C.V.') = 'grupo altamira', 'normaliza con puntos';
  ASSERT normalizar_nombre('Colonos de Chapalita, A.C.') = 'colonos de chapalita', 'normaliza asociación civil';
  ASSERT normalizar_nombre('José Pérez-López') = 'jose perez lopez', 'quita acentos y guiones';
  ASSERT (SELECT count(*) FROM asuntos) = 4, 'el 1418 se guarda una sola vez aunque lo sigan dos despachos';
  ASSERT (SELECT count(*) FROM personas WHERE nombre_normalizado = 'juan perez lopez') = 1, 'Juan Pérez con y sin acentos es una sola persona';
  ASSERT (SELECT count(*) FROM personas WHERE nombre_normalizado = 'grupo altamira') = 1, 'Grupo Altamira escrito de dos formas es una sola persona';
  ASSERT (SELECT count(*) FROM referencias WHERE asunto_citado_id IS NOT NULL) = 1, 'la cita al 1418 quedó enlazada';
  ASSERT (SELECT count(*) FROM relaciones_asuntos) = 4, format('relaciones detectadas: %s', (SELECT count(*) FROM relaciones_asuntos));
  ASSERT EXISTS (SELECT 1 FROM relaciones_asuntos WHERE tipo = 'deriva_de'),       'la revisión deriva del amparo';
  ASSERT EXISTS (SELECT 1 FROM relaciones_asuntos WHERE tipo = 'cita_expediente'), 'el 734 cita al 1418';
  ASSERT (SELECT count(*) FROM relaciones_asuntos WHERE tipo = 'persona_comun') = 2, 'Juan Pérez (1418-734) y Grupo Altamira (1418-999)';
END $$;

-- ---------------------------------------------------------------------
-- Pruebas de acceso: cada usuario con su sesión
-- ---------------------------------------------------------------------
-- Ana (administradora D1): ve sus 3 expedientes, las 3 relaciones entre ellos y nada del 999.
BEGIN; SET LOCAL ROLE app_usuario; SET LOCAL app.usuario_id = 'a1000000-0000-0000-0000-000000000001';
DO $$ BEGIN
  ASSERT (SELECT count(*) FROM v_expedientes) = 3, 'Ana ve 3 expedientes';
  ASSERT (SELECT count(*) FROM relaciones_asuntos) = 3, 'Ana ve 3 relaciones';
  ASSERT NOT EXISTS (SELECT 1 FROM asuntos WHERE numero = '999/2026'), 'Ana no ve el 999 del otro despacho';
  ASSERT (SELECT count(*) FROM v_linea_tiempo v JOIN asuntos a ON a.id = v.asunto_id WHERE a.numero = '1418/2026') = 7,
         format('línea de tiempo del 1418: %s fechas', (SELECT count(*) FROM v_linea_tiempo v JOIN asuntos a ON a.id = v.asunto_id WHERE a.numero = '1418/2026'));
  ASSERT (SELECT asuntos_visibles_donde_aparece FROM v_personas_asunto v JOIN asuntos a ON a.id = v.asunto_id
           WHERE a.numero = '1418/2026' AND v.nombre = 'Grupo Altamira, S.A. de C.V.') = 1,
         'Ana no se entera de que Grupo Altamira aparece en el 999 del otro despacho';
END $$;
COMMIT;

-- Mariana (abogada, solo asignados): ve el 734 y nada más.
BEGIN; SET LOCAL ROLE app_usuario; SET LOCAL app.usuario_id = 'b1000000-0000-0000-0000-000000000001';
DO $$ DECLARE n integer; BEGIN
  ASSERT (SELECT string_agg(numero, ',') FROM v_expedientes) = '734/2026', 'Mariana ve solo el 734';
  ASSERT (SELECT count(*) FROM relaciones_asuntos) = 0, 'Mariana no ve relaciones con asuntos que no tiene';
  ASSERT (SELECT count(*) FROM actuaciones) = 1, 'Mariana ve solo las actuaciones del 734';
  ASSERT NOT EXISTS (SELECT 1 FROM personas WHERE nombre LIKE 'Grupo Altamira%'), 'Mariana no ve a las personas del 1418';
  UPDATE expedientes SET nombre_interno = nombre_interno;
  GET DIAGNOSTICS n = ROW_COUNT;
  ASSERT n = 1, 'Mariana edita solo el suyo';
END $$;
COMMIT;

-- Luis (consulta, sin asignaciones): no ve nada y no puede dar de alta.
BEGIN; SET LOCAL ROLE app_usuario; SET LOCAL app.usuario_id = 'c1000000-0000-0000-0000-000000000001';
DO $$ BEGIN
  ASSERT (SELECT count(*) FROM v_expedientes) = 0, 'Luis no ve expedientes';
  ASSERT (SELECT count(*) FROM personas) = 0, 'Luis no ve personas';
  BEGIN
    PERFORM alta_expediente('d1000000-0000-0000-0000-000000000001', 20, 'queja', '88/2026', 'x');
    ASSERT false, 'Luis no debió poder dar de alta';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $$;
COMMIT;

-- Pedro (otro despacho): ve el 1418 y su 999, la relación entre ellos, y nada del despacho de Ana.
BEGIN; SET LOCAL ROLE app_usuario; SET LOCAL app.usuario_id = 'a2000000-0000-0000-0000-000000000002';
DO $$ DECLARE n integer; BEGIN
  ASSERT (SELECT count(*) FROM v_expedientes) = 2, 'Pedro ve 2 expedientes';
  ASSERT (SELECT count(*) FROM relaciones_asuntos) = 1, 'Pedro ve solo la relación 1418-999';
  ASSERT (SELECT string_agg(nombre_interno, ',') FROM expedientes WHERE asunto_id = (SELECT id FROM asuntos WHERE numero = '1418/2026')) = 'Tercero interesado',
         'Pedro ve su propio seguimiento del 1418, no el nombre interno de Ana';
  ASSERT NOT EXISTS (SELECT 1 FROM asuntos WHERE numero IN ('734/2026', '339/2026')), 'Pedro no ve asuntos del despacho de Ana';
  UPDATE expedientes SET nombre_interno = 'x' WHERE despacho_id = 'd1000000-0000-0000-0000-000000000001';
  GET DIAGNOSTICS n = ROW_COUNT;
  ASSERT n = 0, 'Pedro no edita expedientes de Ana';
  BEGIN
    PERFORM alta_expediente('d2000000-0000-0000-0000-000000000002', 20, 'queja', '88/2026', 'x');
    ASSERT false, 'Pedro excedió el límite de su plan';
  EXCEPTION WHEN SQLSTATE '53400' THEN NULL;
  END;
  BEGIN
    INSERT INTO actuaciones (asunto_id, tipo, fecha, titulo, fuente, huella)
    SELECT id, 'acuerdo', current_date, 'falso', 'x', 'x' FROM asuntos LIMIT 1;
    ASSERT false, 'nadie de la app escribe actuaciones';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $$;
COMMIT;

\echo 'Todas las pruebas pasaron.'
