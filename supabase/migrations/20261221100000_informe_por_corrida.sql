-- =====================================================================
-- Informe por corrida (21-dic-2026).
--
-- El informe salía una vez por turno, media hora después de la tercera tanda. Ahora
-- sale uno por corrida: 25 minutos después de cada una (10:25, 10:55, 11:25, 19:25,
-- 19:55 y 20:25, UTC-6), con los expedientes de la tanda de esa corrida y los folios.
-- La regla no cambia: en éxito lista lo revisado; en fallo, solo lo que faltó.
-- informe_turno() sin tanda sigue dando el turno completo.
-- =====================================================================

DROP FUNCTION informe_turno(uuid, timestamptz, timestamptz);
DROP FUNCTION informe_turno_enviar(timestamptz);

-- Con p_tanda, solo los expedientes de esa tanda (los folios se consultan en todas las corridas).
CREATE FUNCTION informe_turno(p_despacho uuid, p_inicio timestamptz, p_fin timestamptz DEFAULT now(), p_tanda smallint DEFAULT NULL) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  WITH exp AS (
    SELECT e.nombre_interno AS nombre,
           btrim(sigla_asunto(a.tipo) || ' ' || a.numero) AS numero,
           -- El nombre corto del catálogo viene cortado a 90 caracteres: se quita el «, con re…» que queda colgando.
           regexp_replace(regexp_replace(o.nombre_corto, ',?\s+con residencia en\s+', ', ', 'i'),
                          ',\s*(con(\s+r\w*(\s+e\w*)?)?|co?)?\s*$', '', 'i') AS organo,
           r.buenas > 0 AS revisado, coalesce(r.nuevas, 0) AS nuevas,
           coalesce(r.solo_no_localizado, false) AS no_localizado, r.error
      FROM expedientes e
      JOIN asuntos a ON a.id = e.asunto_id
      JOIN organos o ON o.id = a.organo_id
      LEFT JOIN LATERAL (
        SELECT count(*) FILTER (WHERE v.resultado IN ('sin_cambios', 'con_novedades', 'no_localizado')) AS buenas,
               sum(v.actuaciones_nuevas) FILTER (WHERE v.resultado = 'con_novedades') AS nuevas,
               bool_or(v.resultado = 'no_localizado') AND NOT coalesce(bool_or(v.resultado IN ('sin_cambios', 'con_novedades')), false) AS solo_no_localizado,
               (array_agg(v.detalle_error ORDER BY v.iniciada_en DESC) FILTER (WHERE v.resultado = 'error'))[1] AS error
          FROM revisiones v
         WHERE v.asunto_id = a.id AND v.iniciada_en >= p_inicio AND v.iniciada_en <= p_fin) r ON true
     WHERE e.despacho_id = p_despacho AND e.monitoreo_activo AND e.archivado_en IS NULL AND e.creado_en < p_inicio
       AND (p_tanda IS NULL OR a.tanda = p_tanda)
  ), fol AS (
    SELECT f.nombre_interno AS nombre, f.folio,
           coalesce(f.ultima_revision_en >= p_inicio AND NOT f.fallo_consulta, false) AS revisado,
           f.estado::text AS estado,
           nullif(concat_ws(', ', f.organo_nombre, 'expediente ' || f.numero_expediente), '') AS destino,
           f.expediente_id IS NOT NULL AS en_monitoreo,
           CASE WHEN f.fallo_consulta THEN f.ultimo_error END AS error
      FROM folios f
     WHERE f.despacho_id = p_despacho AND f.archivado_en IS NULL AND f.creado_en < p_inicio
       AND ((f.expediente_id IS NULL AND (f.estado <> 'turnado' OR tipo_desde_portal(f.tipo_asunto_pjf) IS NOT NULL))
            OR f.turnado_en >= p_inicio)
  ), n AS (
    SELECT (SELECT count(*) FROM exp) AS exp_total, (SELECT count(*) FROM exp WHERE revisado) AS exp_ok,
           (SELECT count(*) FROM fol) AS fol_total, (SELECT count(*) FROM fol WHERE revisado) AS fol_ok
  )
  SELECT jsonb_build_object(
    'inicio', p_inicio,
    'tanda', p_tanda,
    'hora', to_char(p_inicio AT TIME ZONE 'America/Mexico_City', 'HH24:MI'),
    'turno', CASE WHEN extract(hour FROM p_inicio AT TIME ZONE 'America/Mexico_City') < 12 THEN 'mañana' ELSE 'tarde' END,
    'exito', n.exp_ok = n.exp_total AND n.fol_ok = n.fol_total,
    'corrio', n.exp_ok + n.fol_ok > 0,
    'expedientes_total', n.exp_total, 'expedientes_revisados', n.exp_ok,
    'folios_total', n.fol_total, 'folios_revisados', n.fol_ok,
    'expedientes', coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY lower(x.nombre), x.numero) FROM exp x), '[]'),
    'folios', coalesce((SELECT jsonb_agg(to_jsonb(y) ORDER BY lower(y.nombre), y.folio) FROM fol y), '[]'))
    FROM n
$$;

-- El correo: asunto, HTML y texto plano. Listas con viñetas. Con tanda habla de la
-- «corrida de las HH:MM»; sin tanda, del turno.
CREATE OR REPLACE FUNCTION informe_turno_correo(p jsonb) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  v_exito  boolean := (p->>'exito')::boolean;
  v_corrida boolean := jsonb_typeof(p->'tanda') = 'number';
  v_turno  text := p->>'turno';
  v_hora   text := p->>'hora';
  v_cuando text := fecha_hora_mx((p->>'inicio')::timestamptz);
  v_dia    text := split_part(fecha_hora_mx((p->>'inicio')::timestamptz), ',', 1);
  v_et int := (p->>'expedientes_total')::int;  v_er int := (p->>'expedientes_revisados')::int;
  v_ft int := (p->>'folios_total')::int;       v_fr int := (p->>'folios_revisados')::int;
  v_falta int;
  v_asunto text; v_intro text; v_html text := ''; v_texto text := '';
  v_li text := '<li style="margin:0 0 6px">';
  r jsonb; v_linea text; v_nota text; v_n int;
  v_plural_e text; v_plural_f text;
  v_que text; v_donde text; v_cabeza text;
BEGIN
  v_falta := (v_et - v_er) + (v_ft - v_fr);
  v_plural_e := v_et || CASE WHEN v_et = 1 THEN ' expediente' ELSE ' expedientes' END;
  v_plural_f := v_ft || CASE WHEN v_ft = 1 THEN ' folio' ELSE ' folios' END;
  v_que    := CASE WHEN v_corrida THEN 'corrida de las ' || v_hora ELSE 'revisión de la ' || v_turno END;
  v_donde  := CASE WHEN v_corrida THEN 'la corrida de las ' || v_hora ELSE 'el turno de la ' || v_turno END || ' del ' || v_dia;
  v_cabeza := CASE WHEN v_corrida THEN 'corrida del ' ELSE 'turno del ' END || v_cuando;

  IF v_exito THEN
    v_asunto := 'Lawgic Amparo: ' || v_que || ' completa · ' || v_plural_e || ' y ' || v_plural_f || ' (' || v_dia || ')';
    v_intro  := 'El robot revisó todo lo que tenía en ' || v_donde || ': ' || v_plural_e || ' y ' || v_plural_f || '.';
  ELSIF (p->>'corrio')::boolean THEN
    v_asunto := 'Lawgic Amparo: ' || v_que || ' incompleta · ' || v_falta || ' sin revisar (' || v_dia || ')';
    v_intro  := 'El robot no terminó ' || v_donde || '. Revisó ' || v_er || ' de ' || v_plural_e
                || CASE WHEN v_ft > 0 THEN ' y ' || v_fr || ' de ' || v_plural_f ELSE '' END || '. Esto es lo que no revisó:';
  ELSE
    v_asunto := 'Lawgic Amparo: el robot no corrió ' || CASE WHEN v_corrida THEN 'a las ' || v_hora ELSE 'en la ' || v_turno END
                || ' · ' || v_falta || ' sin revisar (' || v_dia || ')';
    v_intro  := 'El robot no revisó nada en ' || v_donde || '. Esto es lo que quedó sin revisar:';
  END IF;

  -- Expedientes: en éxito van todos; en fallo, solo los que faltaron.
  v_n := 0;
  FOR r IN SELECT * FROM jsonb_array_elements(p->'expedientes') LOOP
    CONTINUE WHEN NOT v_exito AND (r->>'revisado')::boolean;
    v_nota := CASE
      WHEN NOT (r->>'revisado')::boolean THEN coalesce('error: ' || left(r->>'error', 160), 'no se consultó')
      WHEN (r->>'no_localizado')::boolean THEN 'el SISE no lo localiza'
      WHEN (r->>'nuevas')::int = 1 THEN '1 actuación nueva'
      WHEN (r->>'nuevas')::int > 1 THEN (r->>'nuevas') || ' actuaciones nuevas' END;
    v_linea := concat_ws(' · ', r->>'nombre', r->>'numero', r->>'organo');
    IF v_n = 0 THEN
      v_html := v_html || '<h2 style="font:700 13px Arial,sans-serif;color:#0f2a4a;letter-spacing:.06em;text-transform:uppercase;margin:22px 0 10px">'
                || CASE WHEN v_exito THEN 'Expedientes revisados' ELSE 'Expedientes sin revisar' END || '</h2><ul style="font:14px/1.45 Arial,sans-serif;color:#1b2430;margin:0;padding-left:20px">';
      v_texto := v_texto || E'\n\n' || CASE WHEN v_exito THEN 'Expedientes revisados' ELSE 'Expedientes sin revisar' END;
    END IF;
    v_n := v_n + 1;
    v_html  := v_html || v_li || html_esc(v_linea) || coalesce(' <span style="color:' || CASE WHEN (r->>'revisado')::boolean AND NOT (r->>'no_localizado')::boolean THEN '#1d6b3a' ELSE '#a23b1e' END || '">(' || html_esc(v_nota) || ')</span>', '') || '</li>';
    v_texto := v_texto || E'\n• ' || v_linea || coalesce(' (' || v_nota || ')', '');
  END LOOP;
  IF v_n > 0 THEN v_html := v_html || '</ul>'; END IF;

  -- Folios, con la misma regla.
  v_n := 0;
  FOR r IN SELECT * FROM jsonb_array_elements(p->'folios') LOOP
    CONTINUE WHEN NOT v_exito AND (r->>'revisado')::boolean;
    v_nota := CASE
      WHEN NOT (r->>'revisado')::boolean THEN coalesce('error: ' || left(r->>'error', 160), 'no se consultó')
      WHEN r->>'estado' = 'turnado' THEN 'turnado' || coalesce(': ' || (r->>'destino'), '')
                                         || CASE WHEN (r->>'en_monitoreo')::boolean THEN '; ya está en monitoreo' ELSE '' END
      WHEN r->>'estado' = 'no_encontrado' THEN 'el portal no lo encuentra'
      ELSE 'presentada, sin turno todavía' END;
    v_linea := concat_ws(' · ', r->>'nombre', 'folio ' || (r->>'folio'));
    IF v_n = 0 THEN
      v_html := v_html || '<h2 style="font:700 13px Arial,sans-serif;color:#0f2a4a;letter-spacing:.06em;text-transform:uppercase;margin:22px 0 10px">'
                || CASE WHEN v_exito THEN 'Folios consultados' ELSE 'Folios sin consultar' END || '</h2><ul style="font:14px/1.45 Arial,sans-serif;color:#1b2430;margin:0;padding-left:20px">';
      v_texto := v_texto || E'\n\n' || CASE WHEN v_exito THEN 'Folios consultados' ELSE 'Folios sin consultar' END;
    END IF;
    v_n := v_n + 1;
    v_html  := v_html || v_li || html_esc(v_linea) || ' <span style="color:#5b6676">(' || html_esc(v_nota) || ')</span></li>';
    v_texto := v_texto || E'\n• ' || v_linea || ' (' || v_nota || ')';
  END LOOP;
  IF v_n > 0 THEN v_html := v_html || '</ul>'; END IF;

  RETURN jsonb_build_object(
    'asunto', v_asunto,
    'html', '<!doctype html><html lang="es"><body style="margin:0;background:#f4f5f7"><div style="max-width:680px;margin:0 auto;padding:24px 16px;background:#ffffff">'
            || '<div style="border-top:3px solid ' || CASE WHEN v_exito THEN '#0f2a4a' ELSE '#a23b1e' END || ';border-bottom:1px solid #0f2a4a;padding:10px 0;font:700 18px Arial,sans-serif;color:#0f2a4a">Lawgic Amparo <span style="font-weight:400;font-size:13px;color:#5b6676">· ' || html_esc(v_cabeza) || '</span></div>'
            || '<p style="font:15px/1.5 Arial,sans-serif;color:#1b2430;margin:16px 0 0">' || html_esc(v_intro) || '</p>'
            || v_html || '</div></body></html>',
    'texto', 'Lawgic Amparo · ' || v_cabeza || E'\n\n' || v_intro || v_texto);
END $$;

-- Manda el informe de lo que empezó en p_inicio: de la corrida de esa tanda o, sin tanda,
-- del turno completo. Cada llamado posterior confirma que el proveedor lo aceptó y, si no,
-- reintenta. Tres intentos como máximo. Devuelve cuántos envíos hizo.
CREATE FUNCTION informe_turno_enviar(p_inicio timestamptz, p_tanda smallint DEFAULT NULL) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  d record; u record; i informes_turno%ROWTYPE; resp record;
  v_informe jsonb; v_correo jsonb; v_id bigint; v_envios integer := 0; v_hay boolean;
  v_token text := informe_secreto('sender_api_token');
  v_de    text := informe_secreto('correo_remitente');
BEGIN
  IF v_token IS NULL OR v_de IS NULL THEN RAISE EXCEPTION 'Falta sender_api_token o correo_remitente en Vault'; END IF;
  FOR d IN SELECT id FROM despachos LOOP
    v_informe := informe_turno(d.id, p_inicio, now(), p_tanda);
    CONTINUE WHEN (v_informe->>'expedientes_total')::int + (v_informe->>'folios_total')::int = 0;
    v_correo := informe_turno_correo(v_informe);
    FOR u IN SELECT us.nombre, coalesce(us.correo_avisos, us.email)::text AS email
               FROM membresias m JOIN usuarios us ON us.id = m.usuario_id
              WHERE m.despacho_id = d.id AND m.estado = 'activo' AND m.rol = 'administrador' LOOP
      SELECT * INTO i FROM informes_turno WHERE despacho_id = d.id AND turno = p_inicio AND email = u.email;
      IF FOUND THEN
        CONTINUE WHEN i.confirmado_en IS NOT NULL;
        SELECT status_code, content, error_msg INTO resp FROM net._http_response WHERE id = i.solicitud_id;
        v_hay := FOUND;
        IF v_hay AND resp.status_code BETWEEN 200 AND 299 AND coalesce(resp.content, '') !~ '"success"\s*:\s*false' THEN
          UPDATE informes_turno SET confirmado_en = now(), ultimo_error = NULL
           WHERE despacho_id = d.id AND turno = p_inicio AND email = u.email;
          CONTINUE;
        END IF;
        -- Sin respuesta todavía: se espera al siguiente llamado antes de reenviar.
        CONTINUE WHEN NOT v_hay AND i.enviado_en > now() - interval '5 minutes';
        UPDATE informes_turno
           SET ultimo_error = CASE WHEN v_hay THEN left(coalesce(resp.error_msg, 'HTTP ' || resp.status_code || ': ' || coalesce(resp.content, '')), 300)
                                   ELSE 'Sin respuesta del proveedor de correo' END
         WHERE despacho_id = d.id AND turno = p_inicio AND email = u.email;
        CONTINUE WHEN i.intentos >= 3;
      END IF;
      v_id := net.http_post(
        url     := 'https://api.sender.net/v2/message/send',
        headers := jsonb_build_object('Authorization', 'Bearer ' || v_token, 'Content-Type', 'application/json', 'Accept', 'application/json'),
        body    := jsonb_build_object('from', jsonb_build_object('email', v_de, 'name', 'Lawgic Amparo'),
                                      'to', jsonb_build_object('email', u.email, 'name', u.nombre),
                                      'subject', v_correo->>'asunto', 'html', v_correo->>'html', 'text', v_correo->>'texto'),
        timeout_milliseconds := 30000);
      INSERT INTO informes_turno (despacho_id, turno, email, exito, sin_revisar, asunto, intentos, solicitud_id, enviado_en)
      VALUES (d.id, p_inicio, u.email, (v_informe->>'exito')::boolean,
              (v_informe->>'expedientes_total')::int - (v_informe->>'expedientes_revisados')::int
                + (v_informe->>'folios_total')::int - (v_informe->>'folios_revisados')::int,
              v_correo->>'asunto', 1, v_id, now())
      ON CONFLICT (despacho_id, turno, email) DO UPDATE
        SET intentos = informes_turno.intentos + 1, solicitud_id = EXCLUDED.solicitud_id, enviado_en = now(),
            exito = EXCLUDED.exito, sin_revisar = EXCLUDED.sin_revisar, asunto = EXCLUDED.asunto;
      v_envios := v_envios + 1;
    END LOOP;
  END LOOP;
  RETURN v_envios;
END $$;

-- Las corridas del día y su tanda. Es el mismo horario de *_tandas_horario.sql: si aquel
-- cambia, este también. Atiende las corridas que empezaron hace entre 25 y 60 minutos:
-- el primer llamado manda el informe y los siguientes confirman o reintentan.
CREATE FUNCTION informe_corridas_vencidas(p_ahora timestamptz DEFAULT now()) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  c record; v_envios integer := 0;
  v_dia date := (p_ahora AT TIME ZONE 'America/Mexico_City')::date;
BEGIN
  FOR c IN SELECT (v_dia + h.hora) AT TIME ZONE 'America/Mexico_City' AS inicio, h.tanda
             FROM (VALUES (time '10:00', 0), (time '10:30', 1), (time '11:00', 2),
                          (time '19:00', 0), (time '19:30', 1), (time '20:00', 2)) AS h(hora, tanda) LOOP
    CONTINUE WHEN p_ahora < c.inicio + interval '25 minutes' OR p_ahora >= c.inicio + interval '60 minutes';
    v_envios := v_envios + informe_turno_enviar(c.inicio, c.tanda::smallint);
  END LOOP;
  RETURN v_envios;
END $$;

REVOKE ALL ON FUNCTION informe_turno, informe_turno_enviar, informe_corridas_vencidas FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION informe_turno, informe_turno_enviar, informe_corridas_vencidas TO service_role;
