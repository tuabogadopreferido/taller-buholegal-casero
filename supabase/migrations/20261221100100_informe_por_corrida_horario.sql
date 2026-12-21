-- =====================================================================
-- Horario del informe por corrida (pg_cron trabaja en UTC).
-- Cada diez minutos dentro de las horas de corrida; la función decide qué corrida
-- toca: la primera vez a los 25 minutos de iniciada y después para confirmar.
--   Mañana: 10:25, 10:55 y 11:25   ·   Tarde: 19:25, 19:55 y 20:25   (UTC-6)
-- Sustituye al informe por turno de las 11:30 y las 20:30.
-- =====================================================================
SELECT cron.unschedule(jobname) FROM cron.job WHERE jobname LIKE 'informe-turno-%' OR jobname LIKE 'informe-corridas%';
SELECT cron.schedule('informe-corridas', '5,15,25,35,45,55 1,2,16,17 * * *', $$SELECT public.informe_corridas_vencidas()$$);
