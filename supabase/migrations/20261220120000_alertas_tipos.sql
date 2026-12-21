-- =====================================================================
-- Alertas, paso 1: valores nuevos de los tipos.
-- Van en su propia migración porque un valor recién agregado a un ENUM no
-- puede usarse dentro de la misma transacción que lo crea.
-- =====================================================================
ALTER TYPE canal_alerta  ADD VALUE IF NOT EXISTS 'telegram';
ALTER TYPE evento_alerta ADD VALUE IF NOT EXISTS 'folio_turnado';
