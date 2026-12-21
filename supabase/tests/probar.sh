#!/bin/bash
# Monta un PostgreSQL temporal, aplica las migraciones en orden y corre los escenarios SQL.
# Falla si alguna comprobación devuelve «f». Requiere initdb, pg_ctl y psql (PostgreSQL 15+).
#   bash supabase/tests/probar.sh
set -euo pipefail
export LC_ALL=en_US.UTF-8          # sin esto el postmaster de Homebrew no arranca en macOS
R="$(cd "$(dirname "$0")/../.." && pwd)"
D="$(mktemp -d)"; P=54329
initdb -D "$D/pg" -U postgres >/dev/null
pg_ctl -D "$D/pg" -o "-p $P -k $D -c listen_addresses=''" -l "$D/log" -w start >/dev/null
trap 'pg_ctl -D "$D/pg" -m fast stop >/dev/null; rm -rf "$D"' EXIT
q() { psql -h "$D" -p "$P" -U postgres -d postgres -v ON_ERROR_STOP=1 -q "$@"; }

q -f "$R/db/auth_local.sql" >/dev/null
for m in "$R"/supabase/migrations/*.sql; do
  case "$m" in
    # pg_cron, pg_net y Vault solo existen en Supabase: se sustituye por un lanzador de mentira.
    *barrido_programado.sql) ;;
    *barrido_rescate.sql) q -c "CREATE FUNCTION lanzar_barrido(p_corrida timestamptz DEFAULT now()) RETURNS bigint LANGUAGE sql AS 'SELECT 1::bigint'" ;;
    *tandas_horario.sql|*avisos_horario.sql|*informe_turno_horario.sql|*informe_por_corrida_horario.sql) ;;
    *) q -f "$m" >/dev/null ;;
  esac
done
q -c "CREATE OR REPLACE FUNCTION lanzar_barrido(p_corrida timestamptz DEFAULT now(), p_tanda smallint DEFAULT NULL) RETURNS bigint LANGUAGE sql AS 'SELECT 1::bigint'"
echo "migraciones aplicadas: $(q -Atc 'SELECT count(*) FROM organos') órganos, $(q -Atc 'SELECT count(*) FROM organos WHERE activo') vigentes, $(q -Atc 'SELECT count(*) FROM circuitos') grupos"

falla=0
for t in "$R"/supabase/tests/*.sql; do
  out="$(q -A -f "$t" 2>&1)" || { echo "$out"; echo "ERROR en $(basename "$t")"; exit 1; }
  ok=$(grep -cx 't' <<<"$out" || true); mal=$(grep -cx 'f' <<<"$out" || true)
  echo "$(basename "$t"): $ok bien, $mal mal"
  if [ "$mal" -gt 0 ]; then echo "$out" | grep -B1 -x 'f'; falla=1; fi
done
exit $falla
