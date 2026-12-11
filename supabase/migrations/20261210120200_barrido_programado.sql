-- =====================================================================
-- Barrido programado del SISE: todos los días a las 8:00 y a las 19:00
-- en Guadalajara/CDMX. México dejó el horario de verano en 2022, así que
-- UTC-6 es fijo: 8:00 = 14:00 UTC y 19:00 = 01:00 UTC del día siguiente.
-- Solo corre en Supabase (usa pg_cron, pg_net y Vault).
-- =====================================================================
CREATE EXTENSION IF NOT EXISTS pg_cron;
CREATE EXTENSION IF NOT EXISTS pg_net WITH SCHEMA extensions;

-- Token compartido entre pg_cron y la Edge Function. Se genera aquí y vive en Vault:
-- nadie lo escribe a mano ni sale del proyecto.
SELECT vault.create_secret(
  replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''),
  'barrido_token',
  'Autoriza a pg_cron a lanzar el barrido del SISE'
) WHERE NOT EXISTS (SELECT 1 FROM vault.secrets WHERE name = 'barrido_token');

CREATE OR REPLACE FUNCTION robot_token() RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'barrido_token'
$$;
REVOKE ALL ON FUNCTION robot_token FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION robot_token TO service_role;

CREATE OR REPLACE FUNCTION lanzar_barrido() RETURNS bigint
LANGUAGE sql SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT net.http_post(
    url     := 'https://purcqpuwycrqccrfongr.supabase.co/functions/v1/barrido-sise',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-barrido-token', robot_token()),
    body    := '{"modo": "programado"}'::jsonb,
    timeout_milliseconds := 15000)
$$;
REVOKE ALL ON FUNCTION lanzar_barrido FROM PUBLIC, anon, authenticated;

SELECT cron.unschedule(jobname) FROM cron.job WHERE jobname IN ('barrido-sise-8am', 'barrido-sise-7pm');
SELECT cron.schedule('barrido-sise-8am', '0 14 * * *', 'SELECT public.lanzar_barrido()');
SELECT cron.schedule('barrido-sise-7pm', '0 1 * * *',  'SELECT public.lanzar_barrido()');
