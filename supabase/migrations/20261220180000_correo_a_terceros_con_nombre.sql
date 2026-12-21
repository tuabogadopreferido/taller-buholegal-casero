-- =====================================================================
-- El correo a los destinatarios de un expediente SÍ lleva el nombre del expediente.
-- Decisión del Lic. del 20-dic-2026 (corrige la de la migración anterior, que lo ocultaba).
-- Sigue sin llevar la liga a la app: esos destinatarios no tienen cuenta.
-- =====================================================================
CREATE OR REPLACE FUNCTION robot_avisos_externos_pendientes() RETURNS TABLE (email text, despacho text, actuaciones jsonb)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  WITH primera AS (
    SELECT r.asunto_id, min(r.terminada_en) AS en FROM revisiones r
     WHERE r.resultado IN ('sin_cambios', 'con_novedades') GROUP BY r.asunto_id)
  SELECT c.email::text, min(d.nombre),
         jsonb_agg(jsonb_build_object(
           'actuacion_id', a.id, 'expediente_id', e.id, 'nombre_interno', e.nombre_interno, 'numero', s.numero, 'tipo_asunto', s.tipo::text,
           'organo', o.nombre_corto, 'fecha', a.fecha, 'titulo', a.titulo, 'sintesis', a.sintesis, 'resumen', a.resumen,
           'detectado_en', a.detectado_en, 'destacada', actuacion_destacada(a.tipo, a.clase)) ORDER BY s.numero, a.fecha)
    FROM expediente_correos c
    JOIN expedientes e ON e.id = c.expediente_id AND e.monitoreo_activo AND e.archivado_en IS NULL
    JOIN despachos d   ON d.id = e.despacho_id
    JOIN asuntos s     ON s.id = e.asunto_id
    JOIN organos o     ON o.id = s.organo_id
    JOIN actuaciones a ON a.asunto_id = s.id AND a.detectado_en > c.creado_en
    JOIN primera pr    ON pr.asunto_id = s.id AND a.detectado_en > pr.en
   WHERE NOT EXISTS (SELECT 1 FROM avisos_externos x WHERE x.email = c.email AND x.actuacion_id = a.id AND x.estado = 'enviado')
   GROUP BY c.email
$$;
