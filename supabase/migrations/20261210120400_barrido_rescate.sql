-- =====================================================================
-- Rescate del barrido. La Edge Function se corta a los 150 s; si una tanda
-- se alarga, la llamada que encadena la siguiente puede no salir y la corrida
-- queda a medias (pasó el 10-dic-2026 con 10 de 55 expedientes).
-- lanzar_barrido() recibe ahora la hora de la corrida: los rescates de cada
-- 15 minutos usan la hora en punto, así que solo revisan lo que esa corrida
-- dejó pendiente y no repiten lo ya revisado.
-- =====================================================================
DROP FUNCTION IF EXISTS lanzar_barrido();
CREATE FUNCTION lanzar_barrido(p_corrida timestamptz DEFAULT now()) RETURNS bigint
LANGUAGE sql SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT net.http_post(
    url     := 'https://purcqpuwycrqccrfongr.supabase.co/functions/v1/barrido-sise',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-barrido-token', robot_token()),
    body    := jsonb_build_object('modo', 'programado', 'corrida', to_json(p_corrida) #>> '{}'),
    timeout_milliseconds := 15000)
$$;
REVOKE ALL ON FUNCTION lanzar_barrido(timestamptz) FROM PUBLIC, anon, authenticated;

-- ¿Quedan expedientes activos sin revisar desde p_corrida? Solo entonces se relanza.
CREATE FUNCTION rescatar_barrido(p_corrida timestamptz) RETURNS bigint
LANGUAGE sql SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT lanzar_barrido(p_corrida)
  WHERE EXISTS (SELECT 1 FROM robot_asuntos_pendientes(p_corrida, 1))
$$;
REVOKE ALL ON FUNCTION rescatar_barrido(timestamptz) FROM PUBLIC, anon, authenticated;

SELECT cron.unschedule(jobname) FROM cron.job
WHERE jobname IN ('barrido-sise-8am', 'barrido-sise-7pm', 'barrido-sise-rescate-8am', 'barrido-sise-rescate-7pm');
SELECT cron.schedule('barrido-sise-8am', '0 14 * * *', $$SELECT public.lanzar_barrido(date_trunc('hour', now()))$$);
SELECT cron.schedule('barrido-sise-7pm', '0 1 * * *',  $$SELECT public.lanzar_barrido(date_trunc('hour', now()))$$);
SELECT cron.schedule('barrido-sise-rescate-8am', '15,30,45 14 * * *', $$SELECT public.rescatar_barrido(date_trunc('hour', now()))$$);
SELECT cron.schedule('barrido-sise-rescate-7pm', '15,30,45 1 * * *',  $$SELECT public.rescatar_barrido(date_trunc('hour', now()))$$);
