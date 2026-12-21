-- =====================================================================
-- El resumen llega aunque los modelos gratuitos fallen en un momento dado.
--
--  1. El correo espera su resumen. Si a una actuación le falta, el correo de esa
--     vuelta no sale; cada 10 minutos se reintenta, hasta una hora después de
--     detectada. El mensaje de WhatsApp o Telegram no espera: sale de inmediato.
--  2. Pasada la hora, el correo sale con el texto publicado y queda anotado qué
--     actuaciones fueron sin resumen (notificaciones.sin_resumen).
--  3. En cada corrida de las 48 horas siguientes se vuelve a pedir ese resumen.
--     Cuando llega, se manda un correo de complemento y se quita la marca.
-- =====================================================================

ALTER TABLE notificaciones ADD COLUMN IF NOT EXISTS sin_resumen boolean NOT NULL DEFAULT false;
CREATE INDEX IF NOT EXISTS notificaciones_sin_resumen_idx ON notificaciones (enviada_en) WHERE sin_resumen;

-- El registro del envío admite la lista de actuaciones que fueron sin resumen.
DROP FUNCTION robot_registrar_alertas(uuid, canal_alerta, estado_envio, uuid[], uuid[], text, text);
CREATE FUNCTION robot_registrar_alertas(
  p_usuario      uuid,
  p_canal        canal_alerta,
  p_estado       estado_envio,
  p_actuaciones  uuid[] DEFAULT '{}',
  p_folios       uuid[] DEFAULT '{}',
  p_id_proveedor text DEFAULT NULL,
  p_error        text DEFAULT NULL,
  p_sin_resumen  uuid[] DEFAULT '{}'
) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_n integer := 0; v_m integer;
BEGIN
  INSERT INTO notificaciones (usuario_id, expediente_id, actuacion_id, evento, canal, estado, id_proveedor, error, enviada_en, sin_resumen)
  SELECT p_usuario,
         (SELECT e.id FROM expedientes e
            JOIN membresias m ON m.despacho_id = e.despacho_id AND m.usuario_id = p_usuario
           WHERE e.asunto_id = a.asunto_id LIMIT 1),
         a.id, 'actuacion_nueva', p_canal, p_estado, p_id_proveedor, left(p_error, 500),
         CASE WHEN p_estado = 'enviado' THEN now() END,
         p_estado = 'enviado' AND a.id = ANY (coalesce(p_sin_resumen, '{}'))
    FROM actuaciones a WHERE a.id = ANY (coalesce(p_actuaciones, '{}'))
  ON CONFLICT ON CONSTRAINT notificaciones_unica DO UPDATE
     SET estado = EXCLUDED.estado, id_proveedor = EXCLUDED.id_proveedor, error = EXCLUDED.error,
         enviada_en = EXCLUDED.enviada_en, sin_resumen = EXCLUDED.sin_resumen
   WHERE notificaciones.estado <> 'enviado';
  GET DIAGNOSTICS v_n = ROW_COUNT;

  INSERT INTO notificaciones (usuario_id, expediente_id, folio_id, evento, canal, estado, id_proveedor, error, enviada_en)
  SELECT p_usuario, f.expediente_id, f.id, 'folio_turnado', p_canal, p_estado, p_id_proveedor, left(p_error, 500),
         CASE WHEN p_estado = 'enviado' THEN now() END
    FROM folios f WHERE f.id = ANY (coalesce(p_folios, '{}'))
  ON CONFLICT ON CONSTRAINT notificaciones_unica DO UPDATE
     SET estado = EXCLUDED.estado, id_proveedor = EXCLUDED.id_proveedor, error = EXCLUDED.error, enviada_en = EXCLUDED.enviada_en
   WHERE notificaciones.estado <> 'enviado';
  GET DIAGNOSTICS v_m = ROW_COUNT;
  RETURN v_n + v_m;
END $$;

-- Actuaciones cuyo correo salió sin resumen en las últimas 48 horas, por usuario.
CREATE FUNCTION robot_resumenes_pendientes() RETURNS TABLE (usuario_id uuid, nombre text, email text, actuaciones jsonb)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT u.id, u.nombre, u.email::text,
         jsonb_agg(jsonb_build_object(
           'actuacion_id', a.id, 'expediente_id', e.id, 'nombre_interno', e.nombre_interno, 'numero', s.numero,
           'tipo_asunto', s.tipo::text, 'organo', o.nombre_corto, 'fecha', a.fecha, 'titulo', a.titulo,
           'sintesis', a.sintesis, 'resumen', a.resumen, 'detectado_en', a.detectado_en,
           'destacada', actuacion_destacada(a.tipo, a.clase)) ORDER BY a.fecha, s.numero)
    FROM notificaciones n
    JOIN usuarios u    ON u.id = n.usuario_id
    JOIN actuaciones a ON a.id = n.actuacion_id
    JOIN asuntos s     ON s.id = a.asunto_id
    JOIN organos o     ON o.id = s.organo_id
    JOIN expedientes e ON e.id = n.expediente_id
   WHERE n.sin_resumen AND n.canal = 'correo' AND n.estado = 'enviado' AND n.enviada_en > now() - interval '48 hours'
   GROUP BY u.id, u.nombre, u.email
$$;

-- El complemento ya se entregó: se quita la marca.
CREATE FUNCTION robot_resumen_entregado(p_usuario uuid, p_actuaciones uuid[]) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_n integer;
BEGIN
  UPDATE notificaciones SET sin_resumen = false
   WHERE usuario_id = p_usuario AND canal = 'correo' AND sin_resumen AND actuacion_id = ANY (coalesce(p_actuaciones, '{}'));
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n;
END $$;

-- Reintento de avisos cada 10 minutos: solo llama a la función si hay algo de las
-- últimas 24 horas sin entregar. No consulta el SISE.
CREATE FUNCTION lanzar_avisos() RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
BEGIN
  IF NOT EXISTS (
       SELECT 1 FROM robot_alertas_pendientes() p
        WHERE EXISTS (SELECT 1 FROM jsonb_array_elements(p.actuaciones) x WHERE (x->>'detectado_en')::timestamptz > now() - interval '24 hours')
           OR EXISTS (SELECT 1 FROM jsonb_array_elements(p.folios) y WHERE (y->>'turnado_en')::timestamptz > now() - interval '24 hours')) THEN
    RETURN NULL;
  END IF;
  RETURN net.http_post(
    url     := 'https://purcqpuwycrqccrfongr.supabase.co/functions/v1/barrido-sise',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-barrido-token', robot_token()),
    body    := jsonb_build_object('modo', 'avisos'),
    timeout_milliseconds := 15000);
END $$;

REVOKE ALL ON FUNCTION robot_registrar_alertas, robot_resumenes_pendientes, robot_resumen_entregado, lanzar_avisos FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION robot_registrar_alertas, robot_resumenes_pendientes, robot_resumen_entregado TO service_role;
