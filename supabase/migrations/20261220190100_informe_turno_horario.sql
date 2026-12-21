-- Horario del informe del turno (pg_cron trabaja en UTC; solo corre en Supabase).
-- La última tanda de cada turno sale a las 11:00 y a las 20:00 (UTC-6) y sus rescates
-- terminan 20 minutos después. El informe sale a los 30 minutos; a los 40 y a los 50
-- se confirma la entrega y se reintenta si hizo falta.
--   Mañana: 11:30, 11:40 y 11:50  →  17:30, 17:40 y 17:50 UTC, turno iniciado a las 16:00 UTC
--   Tarde:  20:30, 20:40 y 20:50  →  02:30, 02:40 y 02:50 UTC, turno iniciado a la  01:00 UTC
SELECT cron.unschedule(jobname) FROM cron.job WHERE jobname LIKE 'informe-turno-%';
SELECT cron.schedule('informe-turno-manana', '30,40,50 17 * * *', $$SELECT public.informe_turno_enviar(date_trunc('hour', now()) - interval '1 hour')$$);
SELECT cron.schedule('informe-turno-tarde',  '30,40,50 2 * * *',  $$SELECT public.informe_turno_enviar(date_trunc('hour', now()) - interval '1 hour')$$);
