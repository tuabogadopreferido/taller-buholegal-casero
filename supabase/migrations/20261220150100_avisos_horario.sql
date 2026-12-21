-- Reintento de avisos cada 10 minutos (pg_cron; solo corre en Supabase).
SELECT cron.unschedule(jobname) FROM cron.job WHERE jobname = 'barrido-sise-avisos';
SELECT cron.schedule('barrido-sise-avisos', '5-59/10 * * * *', $$SELECT public.lanzar_avisos()$$);
