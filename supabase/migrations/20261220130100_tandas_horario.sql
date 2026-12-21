-- =====================================================================
-- Horario de las tandas (pg_cron trabaja en UTC; UTC-6 no tiene horario de verano).
--   Mañana: 10:00, 10:30 y 11:00   →  16:00, 16:30 y 17:00 UTC
--   Tarde:  19:00, 19:30 y 20:00   →  01:00, 01:30 y 02:00 UTC
-- Cada tanda tiene dos rescates, a los 10 y a los 20 minutos, con su misma hora de
-- corrida: solo retoman lo que esa tanda dejó pendiente.
-- =====================================================================
SELECT cron.unschedule(jobname) FROM cron.job WHERE jobname LIKE 'barrido-sise-%';

SELECT cron.schedule('barrido-sise-manana-1', '0 16 * * *',  $$SELECT public.reequilibrar_tandas(); SELECT public.lanzar_barrido(date_trunc('minute', now()), 0::smallint)$$);
SELECT cron.schedule('barrido-sise-manana-2', '30 16 * * *', $$SELECT public.lanzar_barrido(date_trunc('minute', now()), 1::smallint)$$);
SELECT cron.schedule('barrido-sise-manana-3', '0 17 * * *',  $$SELECT public.lanzar_barrido(date_trunc('minute', now()), 2::smallint)$$);
SELECT cron.schedule('barrido-sise-tarde-1',  '0 1 * * *',   $$SELECT public.reequilibrar_tandas(); SELECT public.lanzar_barrido(date_trunc('minute', now()), 0::smallint)$$);
SELECT cron.schedule('barrido-sise-tarde-2',  '30 1 * * *',  $$SELECT public.lanzar_barrido(date_trunc('minute', now()), 1::smallint)$$);
SELECT cron.schedule('barrido-sise-tarde-3',  '0 2 * * *',   $$SELECT public.lanzar_barrido(date_trunc('minute', now()), 2::smallint)$$);

SELECT cron.schedule('barrido-sise-rescate-manana-1', '10,20 16 * * *', $$SELECT public.rescatar_barrido(date_trunc('hour', now()), 0::smallint)$$);
SELECT cron.schedule('barrido-sise-rescate-manana-2', '40,50 16 * * *', $$SELECT public.rescatar_barrido(date_trunc('hour', now()) + interval '30 minutes', 1::smallint)$$);
SELECT cron.schedule('barrido-sise-rescate-manana-3', '10,20 17 * * *', $$SELECT public.rescatar_barrido(date_trunc('hour', now()), 2::smallint)$$);
SELECT cron.schedule('barrido-sise-rescate-tarde-1',  '10,20 1 * * *',  $$SELECT public.rescatar_barrido(date_trunc('hour', now()), 0::smallint)$$);
SELECT cron.schedule('barrido-sise-rescate-tarde-2',  '40,50 1 * * *',  $$SELECT public.rescatar_barrido(date_trunc('hour', now()) + interval '30 minutes', 1::smallint)$$);
SELECT cron.schedule('barrido-sise-rescate-tarde-3',  '10,20 2 * * *',  $$SELECT public.rescatar_barrido(date_trunc('hour', now()), 2::smallint)$$);
