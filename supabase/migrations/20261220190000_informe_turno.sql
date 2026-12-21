-- =====================================================================
-- Informe del turno por correo (20-dic-2026).
--
-- Al terminar cada turno (las tres tandas de la mañana o las tres de la tarde)
-- cada administrador del despacho recibe un correo con el resultado:
--   * Éxito: el robot revisó todo. El correo lista los expedientes y los folios.
--   * Fallo: quedó algo sin revisar. El correo lista solo lo que faltó, con el motivo.
--
-- El correo sale de la base de datos (pg_cron + pg_net, directo al proveedor de
-- correo) y no de la función del robot. Así también avisa cuando la función está
-- caída, que es justo el fallo que hay que conocer.
--
-- Qué cuenta como revisado en el turno:
--   * Expediente: tiene una revisión iniciada dentro del turno con respuesta del SISE
--     (sin cambios, con novedades o «no localizado»). Una revisión con error no cuenta.
--   * Folio: se consultó dentro del turno y el portal respondió.
-- Lo dado de alta después de iniciado el turno no se espera en ese turno.
-- =====================================================================

CREATE FUNCTION html_esc(t text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT replace(replace(replace(replace(coalesce(t, ''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;'), '"', '&quot;')
$$;

CREATE FUNCTION sigla_asunto(t tipo_asunto) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE t WHEN 'amparo_indirecto' THEN 'AI' WHEN 'amparo_directo' THEN 'AD' WHEN 'amparo_revision' THEN 'AR'
                WHEN 'queja' THEN 'Queja' WHEN 'reclamacion' THEN 'Reclamación' WHEN 'inconformidad' THEN 'Inconformidad'
                WHEN 'incidente' THEN 'Incidente' ELSE '' END
$$;

-- «20 dic 2026, 19:00» en UTC-6.
CREATE FUNCTION fecha_hora_mx(t timestamptz) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT extract(day FROM l)::int || ' ' ||
         (ARRAY['ene','feb','mar','abr','may','jun','jul','ago','sep','oct','nov','dic'])[extract(month FROM l)::int] || ' ' ||
         extract(year FROM l)::int || ', ' || to_char(l, 'HH24:MI')
    FROM (SELECT t AT TIME ZONE 'America/Mexico_City' AS l) x
$$;

-- El resultado del turno de un despacho, en datos.
CREATE FUNCTION informe_turno(p_despacho uuid, p_inicio timestamptz, p_fin timestamptz DEFAULT now()) RETURNS jsonb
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
    'turno', CASE WHEN extract(hour FROM p_inicio AT TIME ZONE 'America/Mexico_City') < 12 THEN 'mañana' ELSE 'tarde' END,
    'exito', n.exp_ok = n.exp_total AND n.fol_ok = n.fol_total,
    'corrio', n.exp_ok + n.fol_ok > 0,
    'expedientes_total', n.exp_total, 'expedientes_revisados', n.exp_ok,
    'folios_total', n.fol_total, 'folios_revisados', n.fol_ok,
    'expedientes', coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY lower(x.nombre), x.numero) FROM exp x), '[]'),
    'folios', coalesce((SELECT jsonb_agg(to_jsonb(y) ORDER BY lower(y.nombre), y.folio) FROM fol y), '[]'))
    FROM n
$$;

-- El correo: asunto, HTML y texto plano. Listas con viñetas.
CREATE FUNCTION informe_turno_correo(p jsonb) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  v_exito  boolean := (p->>'exito')::boolean;
  v_turno  text := p->>'turno';
  v_cuando text := fecha_hora_mx((p->>'inicio')::timestamptz);
  v_dia    text := split_part(fecha_hora_mx((p->>'inicio')::timestamptz), ',', 1);
  v_et int := (p->>'expedientes_total')::int;  v_er int := (p->>'expedientes_revisados')::int;
  v_ft int := (p->>'folios_total')::int;       v_fr int := (p->>'folios_revisados')::int;
  v_falta int;
  v_asunto text; v_intro text; v_html text := ''; v_texto text := '';
  v_li text := '<li style="margin:0 0 6px">';
  r jsonb; v_linea text; v_nota text; v_n int;
  v_plural_e text; v_plural_f text;
BEGIN
  v_falta := (v_et - v_er) + (v_ft - v_fr);
  v_plural_e := v_et || CASE WHEN v_et = 1 THEN ' expediente' ELSE ' expedientes' END;
  v_plural_f := v_ft || CASE WHEN v_ft = 1 THEN ' folio' ELSE ' folios' END;

  IF v_exito THEN
    v_asunto := 'Lawgic Amparo: revisión de la ' || v_turno || ' completa · ' || v_plural_e || ' y ' || v_plural_f || ' (' || v_dia || ')';
    v_intro  := 'El robot revisó todo lo que tenía en el turno de la ' || v_turno || ' del ' || v_dia || ': ' || v_plural_e || ' y ' || v_plural_f || '.';
  ELSIF (p->>'corrio')::boolean THEN
    v_asunto := 'Lawgic Amparo: revisión de la ' || v_turno || ' incompleta · ' || v_falta || ' sin revisar (' || v_dia || ')';
    v_intro  := 'El robot no terminó el turno de la ' || v_turno || ' del ' || v_dia || '. Revisó ' || v_er || ' de ' || v_plural_e
                || CASE WHEN v_ft > 0 THEN ' y ' || v_fr || ' de ' || v_plural_f ELSE '' END || '. Esto es lo que no revisó:';
  ELSE
    v_asunto := 'Lawgic Amparo: el robot no corrió en la ' || v_turno || ' · ' || v_falta || ' sin revisar (' || v_dia || ')';
    v_intro  := 'El robot no revisó nada en el turno de la ' || v_turno || ' del ' || v_dia || '. Esto es lo que quedó sin revisar:';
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
            || '<div style="border-top:3px solid ' || CASE WHEN v_exito THEN '#0f2a4a' ELSE '#a23b1e' END || ';border-bottom:1px solid #0f2a4a;padding:10px 0;font:700 18px Arial,sans-serif;color:#0f2a4a">Lawgic Amparo <span style="font-weight:400;font-size:13px;color:#5b6676">· turno del ' || html_esc(v_cuando) || '</span></div>'
            || '<p style="font:15px/1.5 Arial,sans-serif;color:#1b2430;margin:16px 0 0">' || html_esc(v_intro) || '</p>'
            || v_html || '</div></body></html>',
    'texto', 'Lawgic Amparo · turno del ' || v_cuando || E'\n\n' || v_intro || v_texto);
END $$;

-- Un renglón por despacho, turno y destinatario: evita mandar dos veces y deja constancia.
CREATE TABLE informes_turno (
  despacho_id   uuid NOT NULL REFERENCES despachos(id) ON DELETE CASCADE,
  turno         timestamptz NOT NULL,               -- inicio del turno
  email         extensions.citext NOT NULL,
  exito         boolean NOT NULL,
  sin_revisar   integer NOT NULL,
  asunto        text NOT NULL,
  intentos      smallint NOT NULL DEFAULT 0,
  solicitud_id  bigint,                             -- id de pg_net del último intento
  enviado_en    timestamptz,
  confirmado_en timestamptz,                        -- el proveedor de correo lo aceptó
  ultimo_error  text,
  PRIMARY KEY (despacho_id, turno, email)
);
ALTER TABLE informes_turno ENABLE ROW LEVEL SECURITY;   -- sin políticas: solo el rol de servicio

CREATE FUNCTION informe_secreto(p_nombre text) RETURNS text
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
BEGIN
  RETURN (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = p_nombre);
END $$;

-- Manda el informe del turno que empezó en p_inicio. Se llama tres veces (a los 30, 40 y
-- 50 minutos de la última tanda): la primera envía; las otras confirman que el proveedor
-- lo aceptó y, si no, reintentan. Tres intentos como máximo. Devuelve cuántos envíos hizo.
CREATE FUNCTION informe_turno_enviar(p_inicio timestamptz) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  d record; u record; i informes_turno%ROWTYPE; resp record;
  v_informe jsonb; v_correo jsonb; v_id bigint; v_envios integer := 0; v_hay boolean;
  v_token text := informe_secreto('sender_api_token');
  v_de    text := informe_secreto('correo_remitente');
BEGIN
  IF v_token IS NULL OR v_de IS NULL THEN RAISE EXCEPTION 'Falta sender_api_token o correo_remitente en Vault'; END IF;
  FOR d IN SELECT id FROM despachos LOOP
    v_informe := informe_turno(d.id, p_inicio);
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

REVOKE ALL ON FUNCTION informe_turno, informe_turno_correo, informe_secreto, informe_turno_enviar FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION informe_turno, informe_turno_correo, informe_turno_enviar TO service_role;
REVOKE ALL ON informes_turno FROM anon, authenticated;
