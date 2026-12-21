-- =====================================================================
-- Correo de avisos distinto del correo de la cuenta.
--
-- El correo con el que alguien se registró (usuarios.email) es su identidad para
-- entrar a la app, y no siempre es el buzón que lee. El 20-dic-2026 los avisos
-- salieron bien y llegaron a un buzón que el usuario no revisa.
-- usuarios.correo_avisos dice a dónde mandar los avisos; vacío, se usa el de la cuenta.
-- =====================================================================
ALTER TABLE usuarios ADD COLUMN IF NOT EXISTS correo_avisos extensions.citext
  CHECK (correo_avisos IS NULL OR correo_avisos::text ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$');

CREATE OR REPLACE FUNCTION robot_alertas_pendientes() RETURNS TABLE (
  usuario_id uuid, nombre text, email text, whatsapp text, telegram_chat_id text, canales text[],
  actuaciones jsonb, folios jsonb)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  WITH pref AS (
    SELECT p.usuario_id, p.despacho_id, p.expediente_id, p.evento, p.canal, p.creada_en, m.rol, m.alcance
      FROM preferencias_alerta p
      JOIN membresias m ON m.usuario_id = p.usuario_id AND m.despacho_id = p.despacho_id AND m.estado = 'activo'
     WHERE p.activo
  ), primera AS (          -- la carga inicial de cada asunto no es novedad
    SELECT r.asunto_id, min(r.terminada_en) AS en
      FROM revisiones r WHERE r.resultado IN ('sin_cambios', 'con_novedades') GROUP BY r.asunto_id
  ), act0 AS (             -- una fila por usuario, actuación y canal pedido
    SELECT p.usuario_id, a.id AS actuacion_id, e.id AS expediente_id, e.nombre_interno, p.canal
      FROM pref p
      JOIN expedientes e ON e.despacho_id = p.despacho_id AND e.monitoreo_activo AND e.archivado_en IS NULL
                        AND (p.expediente_id IS NULL OR p.expediente_id = e.id)
      JOIN actuaciones a ON a.asunto_id = e.asunto_id AND a.detectado_en > p.creada_en
      JOIN primera pr    ON pr.asunto_id = a.asunto_id AND a.detectado_en > pr.en
     WHERE (p.evento = 'actuacion_nueva'
            OR (p.evento = 'sentencia_o_suspension' AND actuacion_destacada(a.tipo, a.clase)))
       AND (p.rol = 'administrador' OR p.alcance = 'toda'
            OR EXISTS (SELECT 1 FROM expediente_usuarios eu WHERE eu.expediente_id = e.id AND eu.usuario_id = p.usuario_id))
  ), act1 AS (
    SELECT x.usuario_id, x.actuacion_id, min(x.expediente_id::text)::uuid AS expediente_id, min(x.nombre_interno) AS nombre_interno,
           bool_or(x.canal IN ('whatsapp', 'telegram')) AND NOT EXISTS (
             SELECT 1 FROM notificaciones n WHERE n.usuario_id = x.usuario_id AND n.actuacion_id = x.actuacion_id
                AND n.estado = 'enviado' AND n.canal IN ('whatsapp', 'telegram')) AS por_mensaje,
           bool_or(x.canal = 'correo') AND NOT EXISTS (
             SELECT 1 FROM notificaciones n WHERE n.usuario_id = x.usuario_id AND n.actuacion_id = x.actuacion_id
                AND n.estado = 'enviado' AND n.canal = 'correo') AS por_correo
      FROM act0 x GROUP BY x.usuario_id, x.actuacion_id
  ), act AS (
    SELECT y.usuario_id, y.actuacion_id, y.expediente_id, y.nombre_interno, y.por_mensaje, y.por_correo,
           s.numero, s.tipo::text AS tipo_asunto, o.nombre_corto AS organo,
           a.fecha, a.titulo, a.sintesis, a.resumen, a.detectado_en, actuacion_destacada(a.tipo, a.clase) AS destacada
      FROM act1 y
      JOIN actuaciones a ON a.id = y.actuacion_id
      JOIN asuntos s     ON s.id = a.asunto_id
      JOIN organos o     ON o.id = s.organo_id
     WHERE y.por_mensaje OR y.por_correo
  ), fol0 AS (
    SELECT p.usuario_id, f.id AS folio_id, p.canal
      FROM pref p
      JOIN folios f ON f.despacho_id = p.despacho_id AND f.estado = 'turnado' AND f.archivado_en IS NULL
                   AND f.turnado_en > p.creada_en
     WHERE p.evento = 'folio_turnado' AND p.expediente_id IS NULL
       AND (p.rol = 'administrador' OR p.alcance = 'toda' OR p.usuario_id IN (f.responsable_id, f.creado_por))
  ), fol1 AS (
    SELECT x.usuario_id, x.folio_id,
           bool_or(x.canal IN ('whatsapp', 'telegram')) AND NOT EXISTS (
             SELECT 1 FROM notificaciones n WHERE n.usuario_id = x.usuario_id AND n.folio_id = x.folio_id
                AND n.estado = 'enviado' AND n.canal IN ('whatsapp', 'telegram')) AS por_mensaje,
           bool_or(x.canal = 'correo') AND NOT EXISTS (
             SELECT 1 FROM notificaciones n WHERE n.usuario_id = x.usuario_id AND n.folio_id = x.folio_id
                AND n.estado = 'enviado' AND n.canal = 'correo') AS por_correo
      FROM fol0 x GROUP BY x.usuario_id, x.folio_id
  ), fol AS (
    SELECT y.usuario_id, y.folio_id, y.por_mensaje, y.por_correo, f.folio, f.nombre_interno, f.organo_nombre, f.tipo_asunto_pjf,
           f.numero_expediente, f.expediente_id IS NOT NULL AS en_monitoreo, f.pendiente_de, f.turnado_en
      FROM fol1 y JOIN folios f ON f.id = y.folio_id
     WHERE y.por_mensaje OR y.por_correo
  )
  SELECT u.id, u.nombre, coalesce(u.correo_avisos, u.email)::text, u.whatsapp, u.telegram_chat_id,
         (SELECT array_agg(DISTINCT p.canal::text) FROM pref p WHERE p.usuario_id = u.id),
         coalesce((SELECT jsonb_agg(to_jsonb(x) - 'usuario_id' ORDER BY x.destacada DESC, x.fecha, x.numero)
                     FROM act x WHERE x.usuario_id = u.id), '[]'),
         coalesce((SELECT jsonb_agg(to_jsonb(y) - 'usuario_id' ORDER BY y.turnado_en)
                     FROM fol y WHERE y.usuario_id = u.id), '[]')
    FROM usuarios u
   WHERE EXISTS (SELECT 1 FROM act x WHERE x.usuario_id = u.id)
      OR EXISTS (SELECT 1 FROM fol y WHERE y.usuario_id = u.id)
$$;

CREATE OR REPLACE FUNCTION robot_resumenes_pendientes() RETURNS TABLE (usuario_id uuid, nombre text, email text, actuaciones jsonb)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT u.id, u.nombre, coalesce(u.correo_avisos, u.email)::text,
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
   GROUP BY u.id, u.nombre, u.email, u.correo_avisos
$$;
