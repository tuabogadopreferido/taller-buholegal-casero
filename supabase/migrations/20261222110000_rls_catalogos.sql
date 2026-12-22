-- Seguridad por fila en los tres catálogos públicos.
-- Supabase los marcaba como rls_disabled_in_public. No estaban expuestos: el rol anon no tiene
-- permiso sobre ellos y authenticated solo tiene SELECT. Con RLS, un GRANT futuro por descuido
-- tampoco los abriría a escritura ni a visitantes sin sesión.
-- El contenido es información pública (órganos del PJF, circuitos y días inhábiles).
ALTER TABLE organos        ENABLE ROW LEVEL SECURITY;
ALTER TABLE circuitos      ENABLE ROW LEVEL SECURITY;
ALTER TABLE dias_inhabiles ENABLE ROW LEVEL SECURITY;

CREATE POLICY organos_leer        ON organos        FOR SELECT TO authenticated USING (true);
CREATE POLICY circuitos_leer      ON circuitos      FOR SELECT TO authenticated USING (true);
CREATE POLICY dias_inhabiles_leer ON dias_inhabiles FOR SELECT TO authenticated USING (true);
