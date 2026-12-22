-- Seguridad por fila: ninguna tabla de public sin RLS, y los catálogos se leen con sesión y no se escriben.
\t on
\echo toda tabla de public tiene RLS
SELECT count(*) = 0 FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind IN ('r','p') AND NOT relrowsecurity;
\echo toda vista de public corre con los permisos de quien consulta
SELECT count(*) = 0 FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind = 'v'
   AND NOT coalesce('security_invoker=true' = ANY (reloptions), false);
\echo anon no tiene permisos sobre ninguna tabla de public
SELECT count(*) = 0 FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind IN ('r','p','v')
   AND has_table_privilege('anon', oid, 'SELECT, INSERT, UPDATE, DELETE');
SELECT count(*) AS n_organos FROM organos \gset
SELECT count(*) AS n_circuitos FROM circuitos \gset
BEGIN;
SET LOCAL ROLE authenticated;
\echo con sesión se leen todos los órganos y circuitos
SELECT count(*) = :n_organos AND count(*) > 0 FROM organos;
SELECT count(*) = :n_circuitos AND count(*) > 0 FROM circuitos;
\echo con sesión no se escriben los catálogos
SELECT NOT has_table_privilege('organos', 'INSERT, UPDATE, DELETE');
SELECT NOT has_table_privilege('circuitos', 'INSERT, UPDATE, DELETE');
SELECT NOT has_table_privilege('dias_inhabiles', 'INSERT, UPDATE, DELETE');
ROLLBACK;
