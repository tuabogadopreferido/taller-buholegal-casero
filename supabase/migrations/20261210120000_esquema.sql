-- =====================================================================
-- Lawgic Amparo · esquema de base de datos (Supabase, PostgreSQL 15+)
-- =====================================================================
-- Idea central
--   * El expediente del PJF existe una sola vez (`asuntos`) con todo lo que
--     publica el órgano: actuaciones, fechas, personas nombradas, audiencias.
--   * Cada despacho lo SIGUE por su cuenta (`expedientes`): nombre interno,
--     cliente, responsables, plazos y notas son privados de ese despacho.
--   * Cada usuario entra con su correo y su contraseña (Supabase Auth) y solo ve
--     los expedientes que su rol y su asignación le permiten. La regla vive en la
--     base de datos (Row Level Security), no solo en las pantallas.
--   * El robot de monitoreo (Edge Function `barrido-sise`) lee el SISE a las 8:00
--     y a las 19:00 (UTC-6) y guarda lo nuevo con robot_guardar_revision().
--   * Toda persona nombrada en cualquier actuación queda registrada (`personas`
--     + `menciones`), sea parte o no. Eso, más los números de expediente que una
--     actuación cita (`referencias`), permite detectar amparos y recursos
--     relacionados (`relaciones_asuntos`).
--
-- Bloques
--   1. Catálogos del PJF         circuitos, organos, dias_inhabiles
--   2. Cuentas y accesos         despachos, usuarios, membresias, invitaciones
--   3. Expediente del PJF        asuntos, actuaciones, actuacion_fechas, audiencias, revisiones
--   4. Personas nombradas        personas, persona_alias, menciones
--   5. Vínculos entre asuntos    referencias, relaciones_asuntos
--   6. Cartera del despacho      clientes, expedientes, expediente_usuarios, plazos, notas
--   7. Alertas                   preferencias_alerta, notificaciones
--   8. Auditoría                 bitacora
--   9. Funciones                 normalización de nombres, alta, menciones, detección de relaciones
--  10. Reglas de acceso (RLS)
--  11. Vistas                    línea de tiempo, personas por asunto, lista de expedientes
-- =====================================================================

CREATE SCHEMA IF NOT EXISTS extensions;
CREATE EXTENSION IF NOT EXISTS citext   WITH SCHEMA extensions;   -- correo sin distinguir mayúsculas
CREATE EXTENSION IF NOT EXISTS unaccent WITH SCHEMA extensions;   -- comparar nombres sin acentos
CREATE EXTENSION IF NOT EXISTS pg_trgm  WITH SCHEMA extensions;   -- parecido entre nombres y actos reclamados
SET search_path = public, extensions;

-- ---------------------------------------------------------------------
-- Tipos
-- ---------------------------------------------------------------------
CREATE TYPE tipo_organo       AS ENUM ('juzgado_distrito', 'tribunal_colegiado', 'tribunal_colegiado_apelacion', 'pleno_regional', 'scjn', 'otro');
CREATE TYPE tipo_asunto       AS ENUM ('amparo_indirecto', 'amparo_directo', 'amparo_revision', 'queja', 'reclamacion', 'inconformidad', 'incidente', 'otro');
CREATE TYPE rol_despacho      AS ENUM ('administrador', 'abogado', 'consulta');
CREATE TYPE alcance_cartera   AS ENUM ('toda', 'asignados');
CREATE TYPE estado_membresia  AS ENUM ('invitado', 'activo', 'suspendido');
CREATE TYPE rol_en_asunto     AS ENUM ('responsable', 'colaborador', 'lectura');
CREATE TYPE estado_expediente AS ENUM ('en_tramite', 'sentencia', 'en_revision', 'ejecutoria', 'archivado');
CREATE TYPE tipo_actuacion    AS ENUM ('acuerdo', 'promocion', 'resolucion', 'sentencia', 'notificacion', 'oficio', 'audiencia', 'constancia', 'otro');
CREATE TYPE clase_actuacion   AS ENUM ('demanda', 'admision', 'prevencion', 'desechamiento', 'suspension_provisional', 'suspension_definitiva',
                                       'informe_previo', 'informe_justificado', 'ofrecimiento_pruebas', 'alegatos', 'audiencia', 'diferimiento',
                                       'requerimiento', 'desahogo', 'ampliacion', 'sentencia', 'recurso', 'ejecutoria', 'cumplimiento',
                                       'tramite', 'otro');
CREATE TYPE tipo_fecha        AS ENUM ('emision', 'presentacion', 'recepcion', 'publicacion_lista', 'notificacion', 'surte_efectos',
                                       'celebracion', 'fijada_para', 'vencimiento', 'otra');
CREATE TYPE tipo_persona      AS ENUM ('fisica', 'moral', 'autoridad', 'sin_definir');
CREATE TYPE calidad_procesal  AS ENUM ('quejoso', 'autoridad_responsable', 'tercero_interesado', 'ministerio_publico', 'recurrente',
                                       'autorizado', 'representante', 'perito', 'testigo', 'mencionado', 'otro');
CREATE TYPE origen_dato       AS ENUM ('extraccion_automatica', 'captura_manual', 'datos_generales_pjf');
CREATE TYPE tipo_relacion     AS ENUM ('deriva_de', 'acumulado', 'cita_expediente', 'persona_comun', 'mismo_acto_reclamado', 'conexo_manual');
CREATE TYPE tipo_audiencia    AS ENUM ('incidental', 'constitucional', 'sesion_colegiado', 'otra');
CREATE TYPE estado_audiencia  AS ENUM ('programada', 'diferida', 'celebrada', 'cancelada');
CREATE TYPE estado_plazo      AS ENUM ('corriendo', 'atendido', 'vencido', 'descartado');
CREATE TYPE canal_alerta      AS ENUM ('correo', 'whatsapp');
CREATE TYPE evento_alerta     AS ENUM ('actuacion_nueva', 'sentencia_o_suspension', 'plazo_48h', 'audiencia_manana', 'sin_movimiento_60d',
                                       'relacion_detectada', 'resumen_diario', 'resumen_semanal');
CREATE TYPE estado_envio      AS ENUM ('pendiente', 'enviado', 'fallido');
CREATE TYPE resultado_revision AS ENUM ('sin_cambios', 'con_novedades', 'error', 'no_localizado');

-- =====================================================================
-- 1. CATÁLOGOS DEL PJF
-- =====================================================================
CREATE TABLE circuitos (
  id        smallint PRIMARY KEY,                  -- número de circuito (1 = CDMX, 3 = Jalisco…)
  nombre    text NOT NULL,                         -- "Primer Circuito"
  entidades text NOT NULL
);

CREATE TABLE organos (
  id           serial PRIMARY KEY,
  circuito_id  smallint REFERENCES circuitos(id),   -- NULL para la SCJN
  tipo         tipo_organo NOT NULL,
  nombre       text NOT NULL,                       -- nombre oficial completo
  nombre_corto text,
  materia      text,
  sede         text,
  clave_pjf    text UNIQUE,                         -- identificador del órgano en el SISE / listas del PJF
  activo       boolean NOT NULL DEFAULT true
);
CREATE INDEX organos_circuito_idx ON organos (circuito_id);

-- Días en que no corren plazos (vacaciones del PJF, festivos, suspensiones de labores).
CREATE TABLE dias_inhabiles (
  fecha     date NOT NULL,
  organo_id integer REFERENCES organos(id),          -- NULL = todo el PJF
  motivo    text NOT NULL,
  fuente    text,
  UNIQUE NULLS NOT DISTINCT (fecha, organo_id)
);

-- =====================================================================
-- 2. CUENTAS Y ACCESOS
-- =====================================================================
-- Un usuario que trabaja solo recibe un despacho propio de una persona al registrarse.
CREATE TABLE despachos (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nombre     text NOT NULL,
  slug       text NOT NULL UNIQUE,
  plan       text NOT NULL DEFAULT 'prueba',
  limite_expedientes integer,                       -- NULL = sin límite
  creado_en  timestamptz NOT NULL DEFAULT now()
);

-- El id es el mismo de auth.users: Supabase Auth guarda la contraseña cifrada,
-- verifica el correo y bloquea intentos repetidos.
CREATE TABLE usuarios (
  id               uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  email            citext NOT NULL UNIQUE,
  nombre           text NOT NULL,
  whatsapp         text,                            -- E.164: +523300000000
  ultimo_acceso_en timestamptz,
  creado_en        timestamptz NOT NULL DEFAULT now()
);

-- Un usuario puede pertenecer a varios despachos con un rol distinto en cada uno.
--   administrador → toda la cartera del despacho
--   abogado / consulta con alcance 'asignados' (valor por omisión) → solo sus expedientes
CREATE TABLE membresias (
  despacho_id uuid NOT NULL REFERENCES despachos(id) ON DELETE CASCADE,
  usuario_id  uuid NOT NULL REFERENCES usuarios(id)  ON DELETE CASCADE,
  rol         rol_despacho NOT NULL,
  alcance     alcance_cartera NOT NULL DEFAULT 'asignados',
  estado      estado_membresia NOT NULL DEFAULT 'activo',
  creado_en   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (despacho_id, usuario_id)
);
CREATE INDEX membresias_usuario_idx ON membresias (usuario_id);

CREATE TABLE invitaciones (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  despacho_id  uuid NOT NULL REFERENCES despachos(id) ON DELETE CASCADE,
  email        citext NOT NULL,
  rol          rol_despacho NOT NULL,
  alcance      alcance_cartera NOT NULL DEFAULT 'asignados',
  token_hash   text NOT NULL UNIQUE,                -- se guarda el hash, nunca el token
  invitado_por uuid REFERENCES usuarios(id) ON DELETE SET NULL,
  expira_en    timestamptz NOT NULL,
  aceptada_en  timestamptz,
  creado_en    timestamptz NOT NULL DEFAULT now()
);

-- Las sesiones las lleva Supabase Auth (auth.sessions).

-- =====================================================================
-- 3. EXPEDIENTE DEL PJF (datos públicos, compartidos entre despachos)
-- =====================================================================
CREATE TABLE asuntos (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organo_id         integer NOT NULL REFERENCES organos(id),
  tipo              tipo_asunto NOT NULL,
  numero            text NOT NULL,                  -- como lo publica el órgano: "1418/2026"
  numero_normalizado text GENERATED ALWAYS AS (regexp_replace(numero, '^0+', '')) STORED,
  neun              text,                           -- número único nacional del PJF
  acto_reclamado    text,
  asunto_origen_id  uuid REFERENCES asuntos(id),    -- una revisión o queja apunta al amparo de donde viene
  fecha_presentacion date,
  localizado        boolean NOT NULL DEFAULT false,
  ultima_revision_en timestamptz,
  ultima_actuacion_en date,
  url_sise          text,                           -- consulta pública del expediente en el SISE
  datos_sise        jsonb,                          -- datos generales tal como los publica el SISE
  creado_en         timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organo_id, tipo, numero)
);
CREATE INDEX asuntos_numero_idx   ON asuntos (numero_normalizado);
CREATE INDEX asuntos_revision_idx ON asuntos (ultima_revision_en);
CREATE INDEX asuntos_acto_trgm    ON asuntos USING gin (acto_reclamado extensions.gin_trgm_ops);

-- Toda actuación: acuerdos del órgano y promociones de cualquier parte.
CREATE TABLE actuaciones (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  asunto_id     uuid NOT NULL REFERENCES asuntos(id) ON DELETE CASCADE,
  tipo          tipo_actuacion NOT NULL,
  clase         clase_actuacion NOT NULL DEFAULT 'otro',
  fecha         date NOT NULL,                      -- fecha principal: la del auto o la de presentación
  titulo        text NOT NULL,
  sintesis      text,
  folio         text,                               -- número de promoción, oficio o registro
  cuaderno      text,                               -- principal, incidental… como lo publica el SISE
  promovente_id uuid,                               -- quién presentó la promoción (FK a personas, abajo)
  responde_a_id uuid REFERENCES actuaciones(id) ON DELETE SET NULL,  -- el acuerdo que provee una promoción apunta a ella
  url_documento text,
  fuente        text NOT NULL,                      -- 'sise', 'lista_acuerdos', 'portal_servicios_linea', 'captura'
  huella        text NOT NULL,                      -- hash del contenido: la misma actuación no entra dos veces
  detectado_en  timestamptz NOT NULL DEFAULT now(),
  UNIQUE (asunto_id, huella)
);
CREATE INDEX actuaciones_asunto_fecha_idx ON actuaciones (asunto_id, fecha DESC);
CREATE INDEX actuaciones_detectado_idx    ON actuaciones (detectado_en DESC);

-- Todas las fechas de cada actuación. Una promoción tiene fecha de presentación;
-- el acuerdo que la provee, de emisión y de publicación; la notificación puede tener
-- una fecha distinta para cada parte, y por eso cada fecha puede llevar a quién aplica.
CREATE TABLE actuacion_fechas (
  id           bigserial PRIMARY KEY,
  actuacion_id uuid NOT NULL REFERENCES actuaciones(id) ON DELETE CASCADE,
  tipo         tipo_fecha NOT NULL,
  fecha        date NOT NULL,
  hora         time,
  persona_id   uuid,                               -- a quién se notificó o para quién surte efectos (FK abajo)
  medio        text,                               -- lista, personal, oficio, electrónica
  nota         text,
  UNIQUE NULLS NOT DISTINCT (actuacion_id, tipo, persona_id)
);
CREATE INDEX actuacion_fechas_fecha_idx ON actuacion_fechas (fecha);

CREATE TABLE audiencias (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  asunto_id    uuid NOT NULL REFERENCES asuntos(id) ON DELETE CASCADE,
  actuacion_id uuid REFERENCES actuaciones(id) ON DELETE SET NULL,   -- la actuación que la fijó
  tipo         tipo_audiencia NOT NULL,
  fecha_hora   timestamptz NOT NULL,              -- se guarda en UTC y se muestra en UTC-6
  estado       estado_audiencia NOT NULL DEFAULT 'programada',
  reprogramada_desde uuid REFERENCES audiencias(id),
  creado_en    timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX audiencias_fecha_idx ON audiencias (fecha_hora);

-- Bitácora del robot de monitoreo.
CREATE TABLE revisiones (
  id                 bigserial PRIMARY KEY,
  asunto_id          uuid NOT NULL REFERENCES asuntos(id) ON DELETE CASCADE,
  iniciada_en        timestamptz NOT NULL DEFAULT now(),
  terminada_en       timestamptz,
  resultado          resultado_revision,
  actuaciones_nuevas smallint NOT NULL DEFAULT 0,
  detalle_error      text
);
CREATE INDEX revisiones_asunto_idx ON revisiones (asunto_id, iniciada_en DESC);

-- =====================================================================
-- 4. PERSONAS NOMBRADAS
-- =====================================================================
-- Una persona física, moral o autoridad, identificada una sola vez en toda la base.
CREATE TABLE personas (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tipo               tipo_persona NOT NULL DEFAULT 'sin_definir',
  nombre             text NOT NULL,                -- forma preferida: "Grupo Altamira, S.A. de C.V."
  nombre_normalizado text NOT NULL,                -- "grupo altamira": sin acentos, signos ni sufijo societario
  rfc                text,
  fusionada_en       uuid REFERENCES personas(id), -- si se descubre que era la misma que otra
  creado_en          timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX personas_nombre_trgm ON personas USING gin (nombre_normalizado extensions.gin_trgm_ops);

-- Cada forma distinta en que aparece escrita una persona.
CREATE TABLE persona_alias (
  alias_normalizado text PRIMARY KEY,
  persona_id        uuid NOT NULL REFERENCES personas(id) ON DELETE CASCADE,
  alias             text NOT NULL
);
CREATE INDEX persona_alias_persona_idx ON persona_alias (persona_id);

-- Cada vez que una persona es nombrada en un asunto, con su calidad en ese momento.
-- actuacion_id NULL = captura manual o datos generales del expediente.
CREATE TABLE menciones (
  id            bigserial PRIMARY KEY,
  persona_id    uuid NOT NULL REFERENCES personas(id) ON DELETE CASCADE,
  asunto_id     uuid NOT NULL REFERENCES asuntos(id)  ON DELETE CASCADE,
  actuacion_id  uuid REFERENCES actuaciones(id) ON DELETE CASCADE,
  calidad       calidad_procesal NOT NULL DEFAULT 'mencionado',
  nombre_textual text NOT NULL,                    -- tal como aparece en el documento
  fragmento     text,                              -- el pasaje donde se le nombra
  origen        origen_dato NOT NULL,
  confianza     numeric(3,2) NOT NULL DEFAULT 1.00 CHECK (confianza BETWEEN 0 AND 1),
  creado_en     timestamptz NOT NULL DEFAULT now(),
  UNIQUE NULLS NOT DISTINCT (persona_id, asunto_id, actuacion_id, calidad)
);
CREATE INDEX menciones_asunto_idx  ON menciones (asunto_id);
CREATE INDEX menciones_persona_idx ON menciones (persona_id);

ALTER TABLE actuaciones      ADD FOREIGN KEY (promovente_id) REFERENCES personas(id) ON DELETE SET NULL;
ALTER TABLE actuacion_fechas ADD FOREIGN KEY (persona_id)    REFERENCES personas(id) ON DELETE SET NULL;

-- =====================================================================
-- 5. VÍNCULOS ENTRE ASUNTOS
-- =====================================================================
-- Números de expediente que una actuación cita ("…relacionado con el amparo 734/2026…").
CREATE TABLE referencias (
  id               bigserial PRIMARY KEY,
  actuacion_id     uuid NOT NULL REFERENCES actuaciones(id) ON DELETE CASCADE,
  asunto_id        uuid NOT NULL REFERENCES asuntos(id)     ON DELETE CASCADE,
  numero_citado    text NOT NULL,
  organo_texto     text,                            -- el órgano como lo menciona el texto, si lo menciona
  tipo_citado      tipo_asunto,
  asunto_citado_id uuid REFERENCES asuntos(id) ON DELETE SET NULL,  -- se llena cuando se identifica
  fragmento        text,
  UNIQUE (actuacion_id, numero_citado)
);
CREATE INDEX referencias_citado_idx ON referencias (asunto_citado_id);

-- Relación detectada o capturada entre dos asuntos.
--   deriva_de: asunto_id deriva de relacionado_id (revisión o queja contra un amparo).
--   las demás son simétricas.
CREATE TABLE relaciones_asuntos (
  id             bigserial PRIMARY KEY,
  asunto_id      uuid NOT NULL REFERENCES asuntos(id) ON DELETE CASCADE,
  relacionado_id uuid NOT NULL REFERENCES asuntos(id) ON DELETE CASCADE,
  tipo           tipo_relacion NOT NULL,
  puntaje        smallint NOT NULL DEFAULT 50 CHECK (puntaje BETWEEN 0 AND 100),
  evidencia      jsonb NOT NULL DEFAULT '{}',      -- personas en común, actuación que cita, parecido del acto…
  origen         origen_dato NOT NULL DEFAULT 'extraccion_automatica',
  detectado_en   timestamptz NOT NULL DEFAULT now(),
  confirmado_por uuid REFERENCES usuarios(id) ON DELETE SET NULL,
  confirmado_en  timestamptz,
  descartada     boolean NOT NULL DEFAULT false,
  CHECK (asunto_id <> relacionado_id)
);
CREATE UNIQUE INDEX relaciones_par_idx ON relaciones_asuntos (least(asunto_id, relacionado_id), greatest(asunto_id, relacionado_id), tipo);

-- =====================================================================
-- 6. CARTERA DEL DESPACHO (privado de cada despacho)
-- =====================================================================
CREATE TABLE clientes (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  despacho_id    uuid NOT NULL REFERENCES despachos(id) ON DELETE CASCADE,
  persona_id     uuid REFERENCES personas(id) ON DELETE SET NULL,   -- enlaza al cliente con sus menciones
  nombre         text NOT NULL,
  rfc            text,
  contacto_email citext,
  creado_en      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX clientes_despacho_idx ON clientes (despacho_id);

CREATE TABLE expedientes (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  despacho_id      uuid NOT NULL REFERENCES despachos(id) ON DELETE CASCADE,
  asunto_id        uuid NOT NULL REFERENCES asuntos(id),
  cliente_id       uuid REFERENCES clientes(id) ON DELETE SET NULL,
  nombre_interno   text NOT NULL,
  estado           estado_expediente NOT NULL DEFAULT 'en_tramite',
  monitoreo_activo boolean NOT NULL DEFAULT true,
  ultimo_visto_en  timestamptz,
  creado_por       uuid REFERENCES usuarios(id) ON DELETE SET NULL,
  creado_en        timestamptz NOT NULL DEFAULT now(),
  archivado_en     timestamptz,
  UNIQUE (despacho_id, asunto_id)
);
CREATE INDEX expedientes_asunto_idx ON expedientes (asunto_id) WHERE monitoreo_activo;

CREATE TABLE expediente_usuarios (
  expediente_id uuid NOT NULL REFERENCES expedientes(id) ON DELETE CASCADE,
  usuario_id    uuid NOT NULL REFERENCES usuarios(id)    ON DELETE CASCADE,
  rol           rol_en_asunto NOT NULL DEFAULT 'colaborador',
  PRIMARY KEY (expediente_id, usuario_id)
);
CREATE INDEX expediente_usuarios_usuario_idx ON expediente_usuarios (usuario_id);

CREATE TABLE plazos (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  expediente_id uuid NOT NULL REFERENCES expedientes(id) ON DELETE CASCADE,
  actuacion_id  uuid REFERENCES actuaciones(id) ON DELETE SET NULL,
  descripcion   text NOT NULL,
  fundamento    text,
  dias_habiles  smallint NOT NULL,
  surte_efectos date,
  vence_el      date NOT NULL,
  es_estimado   boolean NOT NULL DEFAULT true,
  estado        estado_plazo NOT NULL DEFAULT 'corriendo',
  atendido_por  uuid REFERENCES usuarios(id) ON DELETE SET NULL,
  atendido_en   timestamptz,
  creado_en     timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX plazos_vence_idx ON plazos (vence_el) WHERE estado = 'corriendo';

CREATE TABLE notas (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  expediente_id uuid NOT NULL REFERENCES expedientes(id) ON DELETE CASCADE,
  actuacion_id  uuid REFERENCES actuaciones(id) ON DELETE SET NULL,
  autor_id      uuid REFERENCES usuarios(id) ON DELETE SET NULL,
  texto         text NOT NULL,
  creado_en     timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX notas_expediente_idx ON notas (expediente_id, creado_en DESC);

-- =====================================================================
-- 7. ALERTAS
-- =====================================================================
CREATE TABLE preferencias_alerta (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  despacho_id   uuid NOT NULL REFERENCES despachos(id) ON DELETE CASCADE,
  usuario_id    uuid NOT NULL REFERENCES usuarios(id)  ON DELETE CASCADE,
  expediente_id uuid REFERENCES expedientes(id) ON DELETE CASCADE,  -- NULL = preferencia general
  evento        evento_alerta NOT NULL,
  canal         canal_alerta NOT NULL,
  activo        boolean NOT NULL DEFAULT true,
  UNIQUE NULLS NOT DISTINCT (usuario_id, despacho_id, expediente_id, evento, canal)
);

CREATE TABLE notificaciones (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  usuario_id    uuid NOT NULL REFERENCES usuarios(id) ON DELETE CASCADE,
  expediente_id uuid REFERENCES expedientes(id) ON DELETE CASCADE,
  actuacion_id  uuid REFERENCES actuaciones(id) ON DELETE SET NULL,
  plazo_id      uuid REFERENCES plazos(id)      ON DELETE SET NULL,
  audiencia_id  uuid REFERENCES audiencias(id)  ON DELETE SET NULL,
  relacion_id   bigint REFERENCES relaciones_asuntos(id) ON DELETE SET NULL,
  evento        evento_alerta NOT NULL,
  canal         canal_alerta NOT NULL,
  estado        estado_envio NOT NULL DEFAULT 'pendiente',
  id_proveedor  text,                               -- id del correo o wamid de WhatsApp
  error         text,
  creada_en     timestamptz NOT NULL DEFAULT now(),
  enviada_en    timestamptz,
  leida_en      timestamptz,
  UNIQUE NULLS NOT DISTINCT (usuario_id, evento, canal, actuacion_id, plazo_id, audiencia_id, relacion_id)
);
CREATE INDEX notificaciones_pendientes_idx ON notificaciones (creada_en) WHERE estado = 'pendiente';

-- =====================================================================
-- 8. AUDITORÍA
-- =====================================================================
CREATE TABLE bitacora (
  id          bigserial PRIMARY KEY,
  despacho_id uuid REFERENCES despachos(id) ON DELETE CASCADE,
  usuario_id  uuid REFERENCES usuarios(id)  ON DELETE SET NULL,
  accion      text NOT NULL,                        -- 'expediente.alta', 'usuario.invita', 'sesion.inicio'…
  entidad     text,
  entidad_id  text,
  datos       jsonb,
  ip          inet,
  creado_en   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX bitacora_despacho_idx ON bitacora (despacho_id, creado_en DESC);

-- =====================================================================
-- 9. FUNCIONES
-- =====================================================================
-- Normaliza un nombre para compararlo: minúsculas, sin acentos ni signos, sin sufijo societario.
--   "GRUPO ALTAMIRA, S.A. DE C.V."  →  "grupo altamira"
--   "José Pérez-López"              →  "jose perez lopez"
CREATE FUNCTION normalizar_nombre(p text) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
  SELECT btrim(regexp_replace(
           regexp_replace(
             regexp_replace(lower(extensions.unaccent('extensions.unaccent'::regdictionary, coalesce(p, ''))), '[^a-z0-9]+', ' ', 'g'),
           '\s+', ' ', 'g'),
         '\s(s ?a ?p ?i|s ?a ?b|s ?a|s ?de ?r ?l|s ?c|a ?c|s ?c ?p)( de c ?v)?\s*$', ''))
$$;

-- Busca a la persona por cualquiera de sus formas escritas; si no existe, la crea.
CREATE FUNCTION persona_por_nombre(p_nombre text, p_tipo tipo_persona DEFAULT 'sin_definir') RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  v_norm text := normalizar_nombre(p_nombre);
  v_id   uuid;
BEGIN
  IF v_norm = '' THEN RAISE EXCEPTION 'Nombre vacío'; END IF;
  SELECT coalesce(p.fusionada_en, p.id) INTO v_id
    FROM persona_alias a JOIN personas p ON p.id = a.persona_id
   WHERE a.alias_normalizado = v_norm;
  IF v_id IS NULL THEN
    INSERT INTO personas (tipo, nombre, nombre_normalizado) VALUES (p_tipo, btrim(p_nombre), v_norm) RETURNING id INTO v_id;
    INSERT INTO persona_alias (alias_normalizado, persona_id, alias) VALUES (v_norm, v_id, btrim(p_nombre));
  ELSIF p_tipo <> 'sin_definir' THEN
    UPDATE personas SET tipo = p_tipo WHERE id = v_id AND tipo = 'sin_definir';
  END IF;
  RETURN v_id;
END $$;

-- Registra que alguien fue nombrado en un asunto (y, si se sabe, en qué actuación).
-- La usa el robot al leer cada actuación y la app al capturar partes a mano.
CREATE FUNCTION registrar_mencion(
  p_asunto     uuid,
  p_nombre     text,
  p_calidad    calidad_procesal DEFAULT 'mencionado',
  p_actuacion  uuid DEFAULT NULL,
  p_fragmento  text DEFAULT NULL,
  p_origen     origen_dato DEFAULT 'extraccion_automatica',
  p_tipo       tipo_persona DEFAULT 'sin_definir',
  p_confianza  numeric DEFAULT 1
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_persona uuid;
BEGIN
  v_persona := persona_por_nombre(p_nombre,
                 CASE WHEN p_calidad = 'autoridad_responsable' THEN 'autoridad'::tipo_persona ELSE p_tipo END);
  INSERT INTO menciones (persona_id, asunto_id, actuacion_id, calidad, nombre_textual, fragmento, origen, confianza)
  VALUES (v_persona, p_asunto, p_actuacion, p_calidad, btrim(p_nombre), p_fragmento, p_origen, p_confianza)
  ON CONFLICT (persona_id, asunto_id, actuacion_id, calidad) DO NOTHING;
  RETURN v_persona;
END $$;

-- Enlaza los números citados con los asuntos que ya existen en la base.
-- Si el número aparece en un solo asunto, o en uno solo del mismo órgano del texto, se enlaza.
CREATE FUNCTION resolver_referencias() RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_n integer;
BEGIN
  UPDATE referencias r SET asunto_citado_id = x.asunto_id
    FROM (SELECT r2.id AS referencia_id, min(a.id::text)::uuid AS asunto_id, count(*) AS candidatos
            FROM referencias r2
            JOIN asuntos a ON a.numero_normalizado = regexp_replace(r2.numero_citado, '^0+', '') AND a.id <> r2.asunto_id
            JOIN organos o ON o.id = a.organo_id
           WHERE r2.asunto_citado_id IS NULL
             AND (r2.tipo_citado IS NULL OR a.tipo = r2.tipo_citado)
             AND (r2.organo_texto IS NULL OR similarity(normalizar_nombre(o.nombre), normalizar_nombre(r2.organo_texto)) > 0.4)
           GROUP BY r2.id) x
   WHERE x.referencia_id = r.id AND x.candidatos = 1;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n;
END $$;

-- Detecta relaciones de un asunto con todos los demás. Devuelve cuántas creó o actualizó.
-- Señales:
--   deriva_de             el asunto declara su origen (revisión, queja)            puntaje 100
--   cita_expediente       una actuación cita el número del otro asunto             puntaje 90
--   persona_comun         la misma persona (no autoridad, no autorizado) aparece   puntaje 40 a 85
--   mismo_acto_reclamado  misma autoridad responsable y acto reclamado parecido    puntaje según parecido
CREATE FUNCTION detectar_relaciones(p_asunto uuid) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_total integer := 0; v_n integer;
BEGIN
  PERFORM resolver_referencias();

  INSERT INTO relaciones_asuntos (asunto_id, relacionado_id, tipo, puntaje, evidencia)
  SELECT a.id, a.asunto_origen_id, 'deriva_de', 100, jsonb_build_object('fuente', 'asunto_origen')
    FROM asuntos a WHERE a.id = p_asunto AND a.asunto_origen_id IS NOT NULL
  ON CONFLICT (least(asunto_id, relacionado_id), greatest(asunto_id, relacionado_id), tipo) DO NOTHING;
  GET DIAGNOSTICS v_n = ROW_COUNT; v_total := v_total + v_n;

  INSERT INTO relaciones_asuntos (asunto_id, relacionado_id, tipo, puntaje, evidencia)
  SELECT r.asunto_id, r.asunto_citado_id, 'cita_expediente', 90,
         jsonb_build_object('actuaciones', jsonb_agg(DISTINCT r.actuacion_id), 'fragmento', min(r.fragmento))
    FROM referencias r
   WHERE r.asunto_citado_id IS NOT NULL AND (r.asunto_id = p_asunto OR r.asunto_citado_id = p_asunto)
   GROUP BY r.asunto_id, r.asunto_citado_id
  ON CONFLICT (least(asunto_id, relacionado_id), greatest(asunto_id, relacionado_id), tipo)
  DO UPDATE SET evidencia = EXCLUDED.evidencia, detectado_en = now();
  GET DIAGNOSTICS v_n = ROW_COUNT; v_total := v_total + v_n;

  INSERT INTO relaciones_asuntos (asunto_id, relacionado_id, tipo, puntaje, evidencia)
  SELECT p_asunto, m2.asunto_id, 'persona_comun',
         least(85, max(CASE WHEN m1.calidad IN ('quejoso', 'tercero_interesado', 'recurrente')
                             AND m2.calidad IN ('quejoso', 'tercero_interesado', 'recurrente') THEN 75 ELSE 40 END)
                   + 10 * (count(DISTINCT m1.persona_id) - 1))::smallint,
         jsonb_build_object('personas', jsonb_agg(DISTINCT jsonb_build_object(
             'persona_id', p.id, 'nombre', p.nombre, 'calidad_aqui', m1.calidad, 'calidad_alla', m2.calidad)))
    FROM menciones m1
    JOIN menciones m2 ON m2.persona_id = m1.persona_id AND m2.asunto_id <> m1.asunto_id
    JOIN personas p   ON p.id = m1.persona_id
   WHERE m1.asunto_id = p_asunto
     AND p.tipo <> 'autoridad'
     AND m1.calidad NOT IN ('autoridad_responsable', 'ministerio_publico', 'autorizado', 'representante')
     AND m2.calidad NOT IN ('autoridad_responsable', 'ministerio_publico', 'autorizado', 'representante')
   GROUP BY m2.asunto_id
  ON CONFLICT (least(asunto_id, relacionado_id), greatest(asunto_id, relacionado_id), tipo)
  DO UPDATE SET puntaje = EXCLUDED.puntaje, evidencia = EXCLUDED.evidencia, detectado_en = now();
  GET DIAGNOSTICS v_n = ROW_COUNT; v_total := v_total + v_n;

  INSERT INTO relaciones_asuntos (asunto_id, relacionado_id, tipo, puntaje, evidencia)
  SELECT a1.id, a2.id, 'mismo_acto_reclamado',
         round(similarity(a1.acto_reclamado, a2.acto_reclamado) * 100)::smallint,
         jsonb_build_object('autoridad', min(p.nombre), 'parecido', round(similarity(a1.acto_reclamado, a2.acto_reclamado)::numeric, 2))
    FROM asuntos a1
    JOIN menciones m1 ON m1.asunto_id = a1.id AND m1.calidad = 'autoridad_responsable'
    JOIN menciones m2 ON m2.persona_id = m1.persona_id AND m2.calidad = 'autoridad_responsable' AND m2.asunto_id <> a1.id
    JOIN asuntos a2   ON a2.id = m2.asunto_id
    JOIN personas p   ON p.id = m1.persona_id
   WHERE a1.id = p_asunto
     AND similarity(a1.acto_reclamado, a2.acto_reclamado) >= 0.5
   GROUP BY a1.id, a2.id
  ON CONFLICT (least(asunto_id, relacionado_id), greatest(asunto_id, relacionado_id), tipo)
  DO UPDATE SET puntaje = EXCLUDED.puntaje, evidencia = EXCLUDED.evidencia, detectado_en = now();
  GET DIAGNOSTICS v_n = ROW_COUNT; v_total := v_total + v_n;

  RETURN v_total;
END $$;

-- =====================================================================
-- 10. REGLAS DE ACCESO (Row Level Security)
-- =====================================================================
-- La aplicación entra con el rol `authenticated` de Supabase y auth.uid() dice
-- quién es el usuario. El robot usa `service_role`, que no pasa por estas reglas
-- porque necesita ver todos los asuntos.

CREATE FUNCTION usuario_actual() RETURNS uuid
LANGUAGE sql STABLE AS $$
  SELECT auth.uid()
$$;

CREATE FUNCTION es_miembro(p_despacho uuid, p_roles rol_despacho[] DEFAULT NULL) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT EXISTS (
    SELECT 1 FROM membresias m
     WHERE m.despacho_id = p_despacho AND m.usuario_id = usuario_actual() AND m.estado = 'activo'
       AND (p_roles IS NULL OR m.rol = ANY (p_roles)))
$$;

-- administrador o alcance 'toda' → toda la cartera del despacho; 'asignados' → solo lo suyo.
CREATE FUNCTION puede_ver_expediente(p_expediente uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT EXISTS (
    SELECT 1 FROM expedientes e
      JOIN membresias m ON m.despacho_id = e.despacho_id AND m.usuario_id = usuario_actual() AND m.estado = 'activo'
     WHERE e.id = p_expediente
       AND (m.rol = 'administrador' OR m.alcance = 'toda'
            OR EXISTS (SELECT 1 FROM expediente_usuarios eu WHERE eu.expediente_id = e.id AND eu.usuario_id = usuario_actual())))
$$;

CREATE FUNCTION puede_editar_expediente(p_expediente uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT puede_ver_expediente(p_expediente) AND EXISTS (
    SELECT 1 FROM expedientes e JOIN membresias m ON m.despacho_id = e.despacho_id AND m.usuario_id = usuario_actual()
     WHERE e.id = p_expediente AND m.rol IN ('administrador', 'abogado'))
$$;

-- Un asunto del PJF se ve solo a través de un expediente visible para el usuario.
CREATE FUNCTION puede_ver_asunto(p_asunto uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT EXISTS (SELECT 1 FROM expedientes e WHERE e.asunto_id = p_asunto AND puede_ver_expediente(e.id))
$$;

-- Una persona se ve si está nombrada en algún asunto visible para el usuario.
CREATE FUNCTION puede_ver_persona(p_persona uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT EXISTS (SELECT 1 FROM menciones m WHERE m.persona_id = p_persona AND puede_ver_asunto(m.asunto_id))
$$;

-- Alta de expediente: busca o crea el asunto del PJF, crea el seguimiento del despacho,
-- asigna al responsable, registra al quejoso como persona y lo asienta en la bitácora.
CREATE FUNCTION alta_expediente(
  p_despacho    uuid,
  p_organo      integer,
  p_tipo        tipo_asunto,
  p_numero      text,
  p_nombre      text,
  p_cliente     uuid DEFAULT NULL,
  p_responsable uuid DEFAULT NULL,
  p_quejoso     text DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  v_usuario uuid := usuario_actual();
  v_resp    uuid := coalesce(p_responsable, usuario_actual());
  v_limite  integer;
  v_asunto  uuid;
  v_exp     uuid;
BEGIN
  IF NOT es_miembro(p_despacho, '{administrador,abogado}') THEN
    RAISE EXCEPTION 'Tu rol no permite dar de alta expedientes en este despacho' USING ERRCODE = '42501';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM membresias WHERE despacho_id = p_despacho AND usuario_id = v_resp AND estado = 'activo') THEN
    RAISE EXCEPTION 'El responsable no pertenece al despacho' USING ERRCODE = '23503';
  END IF;
  IF p_cliente IS NOT NULL AND NOT EXISTS (SELECT 1 FROM clientes WHERE id = p_cliente AND despacho_id = p_despacho) THEN
    RAISE EXCEPTION 'El cliente no pertenece al despacho' USING ERRCODE = '23503';
  END IF;
  SELECT limite_expedientes INTO v_limite FROM despachos WHERE id = p_despacho;
  IF v_limite IS NOT NULL AND (SELECT count(*) FROM expedientes WHERE despacho_id = p_despacho AND archivado_en IS NULL) >= v_limite THEN
    RAISE EXCEPTION 'El despacho llegó al límite de % expedientes de su plan', v_limite USING ERRCODE = '53400';
  END IF;

  IF btrim(p_numero) !~ '^[0-9]{1,6}/[0-9]{4}$' THEN
    RAISE EXCEPTION 'El número de expediente debe tener la forma 1418/2026' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM organos WHERE id = p_organo AND activo) THEN
    RAISE EXCEPTION 'El órgano no existe o ya no está en funciones' USING ERRCODE = '23503';
  END IF;

  INSERT INTO asuntos (organo_id, tipo, numero) VALUES (p_organo, p_tipo, regexp_replace(btrim(p_numero), '^0+', ''))
  ON CONFLICT (organo_id, tipo, numero) DO UPDATE SET numero = EXCLUDED.numero
  RETURNING id INTO v_asunto;

  IF EXISTS (SELECT 1 FROM expedientes WHERE despacho_id = p_despacho AND asunto_id = v_asunto) THEN
    RAISE EXCEPTION 'El despacho ya monitorea el expediente % en ese órgano', btrim(p_numero) USING ERRCODE = '23505';
  END IF;

  INSERT INTO expedientes (despacho_id, asunto_id, cliente_id, nombre_interno, creado_por)
  VALUES (p_despacho, v_asunto, p_cliente, p_nombre, v_usuario)
  RETURNING id INTO v_exp;

  INSERT INTO expediente_usuarios (expediente_id, usuario_id, rol) VALUES (v_exp, v_resp, 'responsable');
  IF v_resp <> v_usuario THEN
    INSERT INTO expediente_usuarios (expediente_id, usuario_id, rol) VALUES (v_exp, v_usuario, 'colaborador');
  END IF;

  IF p_quejoso IS NOT NULL AND btrim(p_quejoso) <> '' THEN
    PERFORM registrar_mencion(v_asunto, p_quejoso, 'quejoso', NULL, NULL, 'captura_manual');
  END IF;

  INSERT INTO bitacora (despacho_id, usuario_id, accion, entidad, entidad_id, datos)
  VALUES (p_despacho, v_usuario, 'expediente.alta', 'expedientes', v_exp::text,
          jsonb_build_object('organo_id', p_organo, 'tipo', p_tipo, 'numero', p_numero));
  RETURN v_exp;
END $$;

-- Supabase da por omisión todos los permisos a anon y authenticated: se quitan
-- y se otorgan solo los necesarios.
REVOKE ALL ON ALL TABLES    IN SCHEMA public FROM anon, authenticated;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA public FROM PUBLIC, anon, authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON TABLES    FROM anon, authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON FUNCTIONS FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION usuario_actual, es_miembro, puede_ver_expediente, puede_editar_expediente,
      puede_ver_asunto, puede_ver_persona, normalizar_nombre TO authenticated;
GRANT EXECUTE ON FUNCTION alta_expediente TO authenticated;   -- las de personas y relaciones son solo del robot

GRANT USAGE ON SCHEMA public TO authenticated;
GRANT SELECT ON circuitos, organos, dias_inhabiles TO authenticated;
GRANT SELECT, INSERT, UPDATE ON despachos, usuarios, membresias, invitaciones, clientes,
      expediente_usuarios, plazos, notas, preferencias_alerta, notificaciones TO authenticated;
GRANT SELECT, UPDATE ON expedientes TO authenticated;            -- el alta va por alta_expediente()
GRANT DELETE ON expediente_usuarios, notas, preferencias_alerta, invitaciones, membresias TO authenticated;
GRANT SELECT ON asuntos, actuaciones, actuacion_fechas, audiencias, revisiones,
      personas, persona_alias, menciones, referencias TO authenticated;   -- solo el robot los escribe
GRANT SELECT ON relaciones_asuntos TO authenticated;
GRANT UPDATE (confirmado_por, confirmado_en, descartada) ON relaciones_asuntos TO authenticated;
GRANT SELECT, INSERT ON bitacora TO authenticated;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO authenticated;

ALTER TABLE despachos           ENABLE ROW LEVEL SECURITY;
ALTER TABLE usuarios            ENABLE ROW LEVEL SECURITY;
ALTER TABLE membresias          ENABLE ROW LEVEL SECURITY;
ALTER TABLE invitaciones        ENABLE ROW LEVEL SECURITY;
ALTER TABLE clientes            ENABLE ROW LEVEL SECURITY;
ALTER TABLE expedientes         ENABLE ROW LEVEL SECURITY;
ALTER TABLE expediente_usuarios ENABLE ROW LEVEL SECURITY;
ALTER TABLE plazos              ENABLE ROW LEVEL SECURITY;
ALTER TABLE notas               ENABLE ROW LEVEL SECURITY;
ALTER TABLE asuntos             ENABLE ROW LEVEL SECURITY;
ALTER TABLE actuaciones         ENABLE ROW LEVEL SECURITY;
ALTER TABLE actuacion_fechas    ENABLE ROW LEVEL SECURITY;
ALTER TABLE audiencias          ENABLE ROW LEVEL SECURITY;
ALTER TABLE revisiones          ENABLE ROW LEVEL SECURITY;
ALTER TABLE personas            ENABLE ROW LEVEL SECURITY;
ALTER TABLE persona_alias       ENABLE ROW LEVEL SECURITY;
ALTER TABLE menciones           ENABLE ROW LEVEL SECURITY;
ALTER TABLE referencias         ENABLE ROW LEVEL SECURITY;
ALTER TABLE relaciones_asuntos  ENABLE ROW LEVEL SECURITY;
ALTER TABLE preferencias_alerta ENABLE ROW LEVEL SECURITY;
ALTER TABLE notificaciones      ENABLE ROW LEVEL SECURITY;
ALTER TABLE bitacora            ENABLE ROW LEVEL SECURITY;

-- Despachos y equipo
CREATE POLICY despachos_ver    ON despachos FOR SELECT TO authenticated USING (es_miembro(id));
CREATE POLICY despachos_editar ON despachos FOR UPDATE TO authenticated USING (es_miembro(id, '{administrador}'));
CREATE POLICY usuarios_ver ON usuarios FOR SELECT TO authenticated USING (
  id = usuario_actual() OR EXISTS (SELECT 1 FROM membresias m WHERE m.usuario_id = usuarios.id AND es_miembro(m.despacho_id)));
CREATE POLICY usuarios_editar ON usuarios FOR UPDATE TO authenticated USING (id = usuario_actual());
CREATE POLICY membresias_ver   ON membresias FOR SELECT TO authenticated USING (es_miembro(despacho_id));
CREATE POLICY membresias_admin ON membresias FOR ALL TO authenticated
  USING (es_miembro(despacho_id, '{administrador}')) WITH CHECK (es_miembro(despacho_id, '{administrador}'));
CREATE POLICY invitaciones_admin ON invitaciones FOR ALL TO authenticated
  USING (es_miembro(despacho_id, '{administrador}')) WITH CHECK (es_miembro(despacho_id, '{administrador}'));

-- Cartera
CREATE POLICY clientes_ver    ON clientes FOR SELECT TO authenticated USING (es_miembro(despacho_id));
CREATE POLICY clientes_crear  ON clientes FOR INSERT TO authenticated WITH CHECK (es_miembro(despacho_id, '{administrador,abogado}'));
CREATE POLICY clientes_editar ON clientes FOR UPDATE TO authenticated USING (es_miembro(despacho_id, '{administrador,abogado}'));
CREATE POLICY expedientes_ver    ON expedientes FOR SELECT TO authenticated USING (puede_ver_expediente(id));
CREATE POLICY expedientes_editar ON expedientes FOR UPDATE TO authenticated USING (puede_editar_expediente(id));
CREATE POLICY asignaciones_ver ON expediente_usuarios FOR SELECT TO authenticated USING (puede_ver_expediente(expediente_id));
CREATE POLICY asignaciones_cambiar ON expediente_usuarios FOR ALL TO authenticated
  USING (EXISTS (SELECT 1 FROM expedientes e WHERE e.id = expediente_id
                  AND (es_miembro(e.despacho_id, '{administrador}') OR e.creado_por = usuario_actual())))
  WITH CHECK (EXISTS (SELECT 1 FROM expedientes e WHERE e.id = expediente_id
                  AND (es_miembro(e.despacho_id, '{administrador}') OR e.creado_por = usuario_actual())));
CREATE POLICY plazos_ver    ON plazos FOR SELECT TO authenticated USING (puede_ver_expediente(expediente_id));
CREATE POLICY plazos_crear  ON plazos FOR INSERT TO authenticated WITH CHECK (puede_editar_expediente(expediente_id));
CREATE POLICY plazos_editar ON plazos FOR UPDATE TO authenticated USING (puede_editar_expediente(expediente_id));
CREATE POLICY notas_ver     ON notas  FOR SELECT TO authenticated USING (puede_ver_expediente(expediente_id));
CREATE POLICY notas_crear   ON notas  FOR INSERT TO authenticated
  WITH CHECK (puede_editar_expediente(expediente_id) AND autor_id = usuario_actual());
CREATE POLICY notas_borrar  ON notas  FOR DELETE TO authenticated USING (autor_id = usuario_actual());

-- Expediente del PJF: se ve a través de un expediente visible
CREATE POLICY asuntos_ver     ON asuntos     FOR SELECT TO authenticated USING (puede_ver_asunto(id));
CREATE POLICY actuaciones_ver ON actuaciones FOR SELECT TO authenticated USING (puede_ver_asunto(asunto_id));
CREATE POLICY fechas_ver      ON actuacion_fechas FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM actuaciones a WHERE a.id = actuacion_id AND puede_ver_asunto(a.asunto_id)));
CREATE POLICY audiencias_ver  ON audiencias  FOR SELECT TO authenticated USING (puede_ver_asunto(asunto_id));
CREATE POLICY revisiones_ver  ON revisiones  FOR SELECT TO authenticated USING (puede_ver_asunto(asunto_id));

-- Personas: se ve a quien está nombrado en un asunto visible, y solo esas menciones.
CREATE POLICY personas_ver  ON personas      FOR SELECT TO authenticated USING (puede_ver_persona(id));
CREATE POLICY alias_ver     ON persona_alias FOR SELECT TO authenticated USING (puede_ver_persona(persona_id));
CREATE POLICY menciones_ver ON menciones     FOR SELECT TO authenticated USING (puede_ver_asunto(asunto_id));

-- Vínculos: una referencia se ve con su asunto; una relación, solo si ambos asuntos son visibles.
-- Así nadie se entera de que otro despacho sigue un asunto relacionado.
CREATE POLICY referencias_ver ON referencias FOR SELECT TO authenticated USING (puede_ver_asunto(asunto_id));
CREATE POLICY relaciones_ver  ON relaciones_asuntos FOR SELECT TO authenticated
  USING (puede_ver_asunto(asunto_id) AND puede_ver_asunto(relacionado_id));
CREATE POLICY relaciones_confirmar ON relaciones_asuntos FOR UPDATE TO authenticated
  USING (puede_ver_asunto(asunto_id) AND puede_ver_asunto(relacionado_id));

-- Alertas y bitácora
CREATE POLICY preferencias_propias ON preferencias_alerta FOR ALL TO authenticated
  USING (usuario_id = usuario_actual()) WITH CHECK (usuario_id = usuario_actual() AND es_miembro(despacho_id));
CREATE POLICY notificaciones_propias ON notificaciones FOR SELECT TO authenticated USING (usuario_id = usuario_actual());
CREATE POLICY notificaciones_leer    ON notificaciones FOR UPDATE TO authenticated USING (usuario_id = usuario_actual());
CREATE POLICY bitacora_ver   ON bitacora FOR SELECT TO authenticated USING (es_miembro(despacho_id, '{administrador}'));
CREATE POLICY bitacora_crear ON bitacora FOR INSERT TO authenticated WITH CHECK (usuario_id = usuario_actual());

-- =====================================================================
-- 11. VISTAS
-- =====================================================================
-- Todas las fechas de un asunto en orden: actuaciones, notificaciones por parte, audiencias.
CREATE VIEW v_linea_tiempo WITH (security_invoker = true) AS
SELECT ac.asunto_id, f.fecha, f.hora, f.tipo::text AS tipo_fecha, ac.tipo::text AS tipo_actuacion,
       ac.clase::text AS clase, ac.titulo, p.nombre AS persona, f.medio, ac.id AS actuacion_id
  FROM actuacion_fechas f
  JOIN actuaciones ac ON ac.id = f.actuacion_id
  LEFT JOIN personas p ON p.id = f.persona_id
UNION ALL
SELECT au.asunto_id, (au.fecha_hora AT TIME ZONE 'America/Mexico_City')::date,
       (au.fecha_hora AT TIME ZONE 'America/Mexico_City')::time, 'audiencia', 'audiencia',
       au.tipo::text, 'Audiencia ' || au.tipo::text || ' (' || au.estado::text || ')', NULL, NULL, au.actuacion_id
  FROM audiencias au;

-- Cada persona nombrada en un asunto, con todas sus calidades y la primera y última vez que aparece.
CREATE VIEW v_personas_asunto WITH (security_invoker = true) AS
SELECT m.asunto_id, p.id AS persona_id, p.nombre, p.tipo,
       array_agg(DISTINCT m.calidad ORDER BY m.calidad) AS calidades,
       min(coalesce(ac.fecha, m.creado_en::date)) AS primera_mencion,
       max(coalesce(ac.fecha, m.creado_en::date)) AS ultima_mencion,
       count(*) AS veces_nombrada,
       (SELECT count(DISTINCT m2.asunto_id) FROM menciones m2 WHERE m2.persona_id = p.id) AS asuntos_visibles_donde_aparece
  FROM menciones m
  JOIN personas p ON p.id = m.persona_id
  LEFT JOIN actuaciones ac ON ac.id = m.actuacion_id
 GROUP BY m.asunto_id, p.id, p.nombre, p.tipo;

-- Lista de expedientes para la pantalla principal.
CREATE VIEW v_expedientes WITH (security_invoker = true) AS
SELECT e.id, e.despacho_id, e.nombre_interno, e.estado, e.monitoreo_activo, e.ultimo_visto_en, e.creado_en,
       a.id AS asunto_id, a.numero, a.tipo, a.acto_reclamado, a.neun, a.localizado, a.url_sise, a.datos_sise,
       (SELECT string_agg(p.nombre, '; ') FROM menciones m JOIN personas p ON p.id = m.persona_id
         WHERE m.asunto_id = a.id AND m.calidad = 'quejoso') AS quejosos,
       o.id AS organo_id, o.nombre AS organo, o.nombre_corto AS organo_corto, c.nombre AS circuito,
       ua.fecha AS ultima_actuacion_fecha, ua.titulo AS ultima_actuacion,
       (SELECT count(*) FROM actuaciones n
         WHERE n.asunto_id = a.id AND n.detectado_en > coalesce(e.ultimo_visto_en, '-infinity')) AS novedades,
       (SELECT count(*) FROM actuaciones n WHERE n.asunto_id = a.id) AS total_actuaciones,
       (SELECT count(*) FROM relaciones_asuntos r
         WHERE (r.asunto_id = a.id OR r.relacionado_id = a.id) AND NOT r.descartada) AS relaciones,
       a.ultima_revision_en,
       (SELECT rv.resultado FROM revisiones rv WHERE rv.asunto_id = a.id ORDER BY rv.iniciada_en DESC LIMIT 1) AS ultimo_resultado
  FROM expedientes e
  JOIN asuntos a ON a.id = e.asunto_id
  JOIN organos o ON o.id = a.organo_id
  LEFT JOIN circuitos c ON c.id = o.circuito_id
  LEFT JOIN LATERAL (
       SELECT ac.fecha, ac.titulo, ac.detectado_en FROM actuaciones ac
        WHERE ac.asunto_id = a.id ORDER BY ac.fecha DESC, ac.detectado_en DESC LIMIT 1) ua ON true;

GRANT SELECT ON v_linea_tiempo, v_personas_asunto, v_expedientes TO authenticated;

-- =====================================================================
-- 12. ALTA DE USUARIOS (Supabase Auth)
-- =====================================================================
-- Al registrarse, cada usuario recibe su propio despacho como administrador.
-- Así nadie ve expedientes ajenos; para compartir, el administrador invita.
CREATE FUNCTION nuevo_usuario() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  v_nombre text := coalesce(nullif(btrim(NEW.raw_user_meta_data->>'nombre'), ''), split_part(NEW.email, '@', 1));
  v_desp   uuid;
BEGIN
  INSERT INTO usuarios (id, email, nombre) VALUES (NEW.id, NEW.email, v_nombre);
  INSERT INTO despachos (nombre, slug)
  VALUES (coalesce(nullif(btrim(NEW.raw_user_meta_data->>'despacho'), ''), 'Despacho de ' || v_nombre),
          'd-' || replace(NEW.id::text, '-', ''))
  RETURNING id INTO v_desp;
  INSERT INTO membresias (despacho_id, usuario_id, rol, alcance) VALUES (v_desp, NEW.id, 'administrador', 'toda');
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION nuevo_usuario FROM PUBLIC, anon, authenticated;
CREATE TRIGGER al_crear_usuario AFTER INSERT ON auth.users FOR EACH ROW EXECUTE FUNCTION nuevo_usuario();

-- El usuario abrió el expediente: lo nuevo deja de marcarse como novedad.
CREATE FUNCTION marcar_visto(p_expediente uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
BEGIN
  IF NOT puede_ver_expediente(p_expediente) THEN
    RAISE EXCEPTION 'Sin acceso a ese expediente' USING ERRCODE = '42501';
  END IF;
  UPDATE expedientes SET ultimo_visto_en = now() WHERE id = p_expediente;
END $$;
REVOKE ALL ON FUNCTION marcar_visto FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION marcar_visto TO authenticated;

-- =====================================================================
-- 13. ROBOT DE MONITOREO (solo service_role)
-- =====================================================================
-- Clase aproximada de una actuación a partir de su texto, para ordenar y colorear.
CREATE FUNCTION clasificar_actuacion(p text) RETURNS clase_actuacion
LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE
    WHEN t ~ 'sentencia|se sobresee|se concede el amparo|se niega el amparo|la justicia de la union' THEN 'sentencia'
    WHEN t ~ 'difier'                                   THEN 'diferimiento'
    WHEN t ~ 'suspension definitiva'                    THEN 'suspension_definitiva'
    WHEN t ~ 'suspension provisional'                   THEN 'suspension_provisional'
    WHEN t ~ 'ejecutori'                                THEN 'ejecutoria'
    WHEN t ~ 'cumplimiento'                             THEN 'cumplimiento'
    WHEN t ~ 'desecha'                                  THEN 'desechamiento'
    WHEN t ~ 'previen|prevenc'                          THEN 'prevencion'
    WHEN t ~ 'se admite|admite la demanda|se admitio'   THEN 'admision'
    WHEN t ~ 'recurso|revision|queja'                   THEN 'recurso'
    WHEN t ~ 'informe justificado'                      THEN 'informe_justificado'
    WHEN t ~ 'informe previo'                           THEN 'informe_previo'
    WHEN t ~ 'audiencia'                                THEN 'audiencia'
    WHEN t ~ 'requier|requerimiento'                    THEN 'requerimiento'
    WHEN t ~ 'alegatos'                                 THEN 'alegatos'
    ELSE 'tramite' END::clase_actuacion
  FROM (SELECT normalizar_nombre(p) AS t) x
$$;

-- Asuntos que toca revisar: los que sigue al menos un despacho con el monitoreo activo
-- y que aún no se revisaron en esta corrida. Con p_asunto, solo ese.
CREATE FUNCTION robot_asuntos_pendientes(p_corrida timestamptz, p_limite integer DEFAULT 500, p_asunto uuid DEFAULT NULL)
RETURNS TABLE (asunto_id uuid, organo_id integer, tipo tipo_asunto, numero text, huellas text[], sin_sintesis text[])
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
  SELECT a.id, a.organo_id, a.tipo, a.numero,
         coalesce((SELECT array_agg(ac.huella) FROM actuaciones ac WHERE ac.asunto_id = a.id), '{}'),
         coalesce((SELECT array_agg(ac.huella ORDER BY ac.fecha DESC) FROM actuaciones ac
                    WHERE ac.asunto_id = a.id AND ac.sintesis IS NULL AND ac.tipo <> 'sentencia'), '{}')
    FROM asuntos a
   WHERE (p_asunto IS NOT NULL AND a.id = p_asunto)
      OR (p_asunto IS NULL
          AND EXISTS (SELECT 1 FROM expedientes e WHERE e.asunto_id = a.id AND e.monitoreo_activo AND e.archivado_en IS NULL)
          AND (a.ultima_revision_en IS NULL OR a.ultima_revision_en < p_corrida))
   ORDER BY a.ultima_revision_en NULLS FIRST
   LIMIT p_limite
$$;

-- Guarda el resultado de leer un asunto en el SISE, todo en una transacción.
--   p_datos:        {neun, acto_reclamado, fecha_presentacion, url, datos}
--   p_actuaciones:  [{huella, tipo, fecha, fecha_publicacion, titulo, sintesis, folio, cuaderno, url}]
-- La primera lectura de un asunto es carga inicial: no cuenta como novedad.
CREATE FUNCTION robot_guardar_revision(
  p_asunto      uuid,
  p_resultado   resultado_revision,
  p_datos       jsonb DEFAULT NULL,
  p_actuaciones jsonb DEFAULT '[]',
  p_error       text DEFAULT NULL,
  p_iniciada    timestamptz DEFAULT now()
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  v_primera boolean;
  v_nuevas  integer := 0;
BEGIN
  IF p_resultado IN ('error', 'no_localizado') THEN
    UPDATE asuntos SET ultima_revision_en = now(),
                       localizado = CASE WHEN p_resultado = 'no_localizado' THEN false ELSE localizado END
     WHERE id = p_asunto;
    INSERT INTO revisiones (asunto_id, iniciada_en, terminada_en, resultado, detalle_error)
    VALUES (p_asunto, p_iniciada, now(), p_resultado, p_error);
    RETURN jsonb_build_object('nuevas', 0, 'carga_inicial', false, 'resultado', p_resultado);
  END IF;

  v_primera := NOT EXISTS (SELECT 1 FROM actuaciones WHERE asunto_id = p_asunto);

  WITH x AS (
    SELECT * FROM jsonb_to_recordset(coalesce(p_actuaciones, '[]')) AS r(
      huella text, tipo text, fecha date, fecha_publicacion date, titulo text, sintesis text, folio text, cuaderno text, url text)
  ), nuevas AS (
    INSERT INTO actuaciones (asunto_id, tipo, clase, fecha, titulo, sintesis, folio, cuaderno, url_documento, fuente, huella)
    SELECT p_asunto, x.tipo::tipo_actuacion,
           CASE WHEN x.tipo = 'sentencia' THEN 'sentencia'::clase_actuacion
                ELSE clasificar_actuacion(coalesce(x.sintesis, x.titulo)) END,
           x.fecha, x.titulo, x.sintesis, x.folio, x.cuaderno, x.url, 'sise', x.huella
      FROM x
    ON CONFLICT (asunto_id, huella) DO NOTHING
    RETURNING id, huella, fecha
  ), f1 AS (
    INSERT INTO actuacion_fechas (actuacion_id, tipo, fecha) SELECT id, 'emision', fecha FROM nuevas RETURNING 1
  ), f2 AS (
    INSERT INTO actuacion_fechas (actuacion_id, tipo, fecha)
    SELECT n.id, 'publicacion_lista', x.fecha_publicacion FROM nuevas n JOIN x ON x.huella = n.huella
     WHERE x.fecha_publicacion IS NOT NULL RETURNING 1
  )
  SELECT count(*) INTO v_nuevas FROM nuevas;

  -- Completa la síntesis de actuaciones que se guardaron solo con el resumen.
  UPDATE actuaciones ac SET sintesis = r.sintesis
    FROM jsonb_to_recordset(coalesce(p_actuaciones, '[]')) AS r(huella text, sintesis text)
   WHERE ac.asunto_id = p_asunto AND ac.huella = r.huella AND ac.sintesis IS NULL AND r.sintesis IS NOT NULL;

  UPDATE asuntos SET
    neun               = coalesce(nullif(p_datos->>'neun', ''), neun),
    acto_reclamado     = coalesce(nullif(p_datos->>'acto_reclamado', ''), acto_reclamado),
    fecha_presentacion = coalesce((nullif(p_datos->>'fecha_presentacion', ''))::date, fecha_presentacion),
    url_sise           = coalesce(p_datos->>'url', url_sise),
    datos_sise         = coalesce(p_datos->'datos', datos_sise),
    localizado         = true,
    ultima_revision_en = now(),
    ultima_actuacion_en = (SELECT max(fecha) FROM actuaciones WHERE asunto_id = p_asunto)
   WHERE id = p_asunto;

  IF v_primera THEN
    UPDATE expedientes SET ultimo_visto_en = now() WHERE asunto_id = p_asunto;
  END IF;

  INSERT INTO revisiones (asunto_id, iniciada_en, terminada_en, resultado, actuaciones_nuevas)
  VALUES (p_asunto, p_iniciada, now(),
          CASE WHEN v_nuevas > 0 AND NOT v_primera THEN 'con_novedades' ELSE 'sin_cambios' END::resultado_revision,
          v_nuevas);
  RETURN jsonb_build_object('nuevas', v_nuevas, 'carga_inicial', v_primera, 'resultado', 'ok');
END $$;

REVOKE ALL ON FUNCTION clasificar_actuacion, robot_asuntos_pendientes, robot_guardar_revision FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION robot_asuntos_pendientes, robot_guardar_revision TO service_role;
GRANT EXECUTE ON FUNCTION clasificar_actuacion TO service_role;
