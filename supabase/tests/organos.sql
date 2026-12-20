-- Catálogo de órganos después de completar los 32 circuitos.
SELECT count(*) = 32 AS treinta_y_dos_circuitos FROM circuitos WHERE numero IS NOT NULL;
SELECT count(DISTINCT numero) = 32 AND min(numero) = 1 AND max(numero) = 32 AS numerados_del_1_al_32 FROM circuitos;
SELECT numero = 29 AS hidalgo_es_el_29 FROM circuitos WHERE id = (SELECT circuito_id FROM organos WHERE id = 386);
SELECT numero IS NULL AND nombre LIKE 'Centro Auxiliar%' AS grupo_31_es_centro_auxiliar FROM circuitos WHERE id = 31;
SELECT NOT EXISTS (SELECT 1 FROM organos o LEFT JOIN circuitos c ON c.id = o.circuito_id WHERE c.id IS NULL) AS sin_organos_huerfanos;
-- Ningún nombre vigente se repite: el cruce por nombre del folio no puede caer en dos órganos
SELECT NOT EXISTS (SELECT 1 FROM organos WHERE activo GROUP BY normalizar_nombre(nombre) HAVING count(*) > 1) AS nombres_vigentes_unicos;
-- Nombres tal como los escribe «Consulta tu Folio» (muestra del 19-dic-2026), con su doble espacio
SELECT organo_por_nombre('Primer Tribunal Colegiado en Materias Civil y Administrativa del Décimo Tercer Circuito, con residencia  en Oaxaca, Oaxaca') = 1057 AS oaxaca;
SELECT organo_por_nombre('Juzgado Primero de Distrito en el Estado de Hidalgo') = 386 AS hidalgo;
SELECT organo_por_nombre('Tercer Tribunal Colegiado en Materia Civil del Cuarto Circuito') = 506 AS nuevo_leon;
SELECT organo_por_nombre('Segundo Tribunal Colegiado en Materia Penal del Sexto Circuito') = 191 AS puebla;
SELECT organo_por_nombre('Cuarto Tribunal Colegiado en Materia Penal del Segundo Circuito') = 794 AS mexico;
SELECT organo_por_nombre('Noveno Tribunal Colegiado en Materia Civil del Primer Circuito') = 74 AS cdmx;
-- Un órgano extinto o un nombre que no existe no se adivinan
SELECT organo_por_nombre('Juzgado Cuarto de Distrito en el Estado de Tamaulipas') IS NULL AS extinto_no_cruza;
SELECT organo_por_nombre('Juzgado Primero de Distrito en el Estado') IS NULL AS parcial_no_cruza;
