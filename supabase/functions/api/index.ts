// Edge Function `api`: la puerta de Lawgic Amparo para agentes.
//
// Autenticación: encabezado `x-api-key: <llave>` (o `Authorization: Bearer <llave>`).
// La llave se reduce a su huella SHA-256 y la base dice a qué usuario y despacho
// pertenece; ahí mismo se frenan los intentos fallidos. Todo lo que hace la API lo hace
// a nombre de ese usuario, con las reglas de siempre.
//
// Rutas (todas bajo …/functions/v1/api):
//   GET    /                       esta ayuda
//   GET    /estado                 conteos, tandas y horario
//   GET    /organos?q=…            busca órganos del PJF por nombre (para obtener organo_id)
//   GET    /expedientes            ?estado=activos|archivados|todos  ?q=texto
//   GET    /expedientes/{ref}      ?actuaciones=N (20 por omisión)   ?organo_id= ?tipo=
//   POST   /expedientes            {organo_id | organo, tipo, numero, nombre, quejoso?}   alta
//   DELETE /expedientes/{ref}      baja (se archiva; un alta posterior lo reactiva)
//   POST   /expedientes/revisar    {expedientes: [ref, …]}   consulta el SISE en ese momento
//   GET    /folios                 ?estado=activos|archivados|todos
//   GET    /folios/{ref}
//   POST   /folios                 {folio, nombre, quejoso?}   alta
//   DELETE /folios/{ref}           baja (se archiva)
//   POST   /folios/revisar         {folios: [ref, …]}   consulta el portal del PJF en ese momento
//   GET    /novedades              ?desde=ISO-8601 (últimas 24 horas por omisión)
// {ref} de expediente: su id o su número («1418/2026»). {ref} de folio: su id o el folio.

import { createClient } from "npm:@supabase/supabase-js@2";

const SB_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ??
  JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}").default;
const admin = createClient(SB_URL, SERVICE_KEY, { auth: { persistSession: false, autoRefreshToken: false } });

const MAX_REVISAR = 20;   // expedientes por llamada: el mismo tope que una llamada del robot
const MAX_FOLIOS = 6;     // el portal del PJF corta la conexión ante consultas seguidas

const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b, null, 1), { status, headers: { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" } });

class Falla extends Error {
  constructor(public status: number, mensaje: string, public detalle?: unknown) { super(mensaje); }
}
// Códigos de PostgreSQL que las funciones de la base usan a propósito.
const HTTP_DE: Record<string, number> = { "22023": 400, "23503": 400, "23505": 409, "21000": 409, "42501": 403, P0002: 404, "53400": 409 };

// deno-lint-ignore no-explicit-any
async function rpc(fn: string, args: Record<string, unknown>): Promise<any> {
  const { data, error } = await admin.rpc(fn, args);
  if (error) {
    let detalle: unknown = error.details || undefined;
    try { if (typeof detalle === "string") detalle = JSON.parse(detalle); } catch { /* texto libre */ }
    throw new Falla(HTTP_DE[error.code ?? ""] ?? 500, error.message, detalle);
  }
  return data;
}

async function huella(llave: string) {
  const b = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(llave));
  return [...new Uint8Array(b)].map((x) => x.toString(16).padStart(2, "0")).join("");
}

export function ruta(url: URL): string[] {
  const partes = url.pathname.split("/").filter(Boolean).map(decodeURIComponent);
  const i = partes.lastIndexOf("api");
  return i >= 0 ? partes.slice(i + 1) : partes;
}
/** Un número de expediente («1418/2026») llega partido en dos segmentos; se vuelve a unir. */
export const refDe = (resto: string[]) => resto.join("/");

const AYUDA = {
  servicio: "Lawgic Amparo · API para agentes",
  autenticacion: "Encabezado x-api-key con la llave (o Authorization: Bearer <llave>).",
  referencias: "Un expediente se nombra por su id o por su número (1418/2026); si el número se repite en varios órganos, agrega organo_id o tipo. Un folio, por su id o por el folio (12345678/2026).",
  tipos_de_asunto: ["amparo_indirecto", "amparo_directo", "amparo_revision", "queja", "reclamacion", "inconformidad", "incidente", "otro"],
  rutas: {
    "GET /estado": "Conteos, reparto por tanda y horario de las corridas.",
    "GET /organos?q=texto": "Busca órganos vigentes del PJF; devuelve el organo_id que pide el alta.",
    "GET /expedientes?estado=activos|archivados|todos&q=texto": "Lista los expedientes del despacho.",
    "GET /expedientes/{ref}?actuaciones=N": "Ficha con sus últimas N actuaciones (20 por omisión, 500 como máximo).",
    "POST /expedientes": "Alta. Cuerpo: {organo_id o organo (nombre), tipo, numero, nombre, quejoso?}. Si estaba archivado, lo reactiva.",
    "DELETE /expedientes/{ref}": "Baja: se archiva y deja de monitorearse. No se borra nada.",
    "POST /expedientes/revisar": `Consulta el SISE en ese momento. Cuerpo: {expedientes: [ref, …]}, hasta ${MAX_REVISAR} por llamada.`,
    "GET /folios?estado=activos|archivados|todos": "Lista los folios de presentación en seguimiento.",
    "GET /folios/{ref}": "Ficha de un folio.",
    "POST /folios": "Alta. Cuerpo: {folio, nombre, quejoso?}. Cuando el portal lo turna, el expediente entra solo al monitoreo.",
    "DELETE /folios/{ref}": "Baja: se archiva.",
    "POST /folios/revisar": `Consulta el portal del PJF en ese momento. Cuerpo: {folios: [ref, …]}, hasta ${MAX_FOLIOS} por llamada.`,
    "GET /novedades?desde=ISO-8601": "Actuaciones detectadas desde esa fecha (últimas 24 horas por omisión).",
  },
};

// deno-lint-ignore no-explicit-any
async function robot(cuerpo: Record<string, unknown>): Promise<any> {
  const token = await rpc("robot_token", {});
  const r = await fetch(`${SB_URL}/functions/v1/barrido-sise`, {
    method: "POST", headers: { "Content-Type": "application/json", "x-barrido-token": token },
    body: JSON.stringify({ modo: "manual", ...cuerpo }), signal: AbortSignal.timeout(120_000),
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new Falla(502, "El robot no pudo hacer la consulta", j);
  return j;
}

const lista = (v: unknown, campo: string, max: number): string[] => {
  if (!Array.isArray(v) || !v.length || v.some((x) => typeof x !== "string" && typeof x !== "number")) {
    throw new Falla(400, `Falta ${campo}: una lista de referencias`);
  }
  if (v.length > max) throw new Falla(400, `Hasta ${max} por llamada; llegaron ${v.length}`);
  return v.map(String);
};
const entero = (v: string | null) => (v && /^\d+$/.test(v) ? Number(v) : null);

Deno.serve(async (req) => {
  try {
    const url = new URL(req.url);
    const [recurso, ...resto] = ruta(url);
    const metodo = req.method;

    // --- Llave ---
    const llave = (req.headers.get("x-api-key") ?? (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "")).trim();
    if (!llave) throw new Falla(401, "Falta la llave: encabezado x-api-key");
    const ip = (req.headers.get("x-forwarded-for") ?? "").split(",")[0].trim();
    const quien = await rpc("api_entrar", { p_huella: await huella(llave), p_ip: ip });
    if (quien.bloqueado) throw new Falla(429, "Demasiados intentos con llaves inválidas. Espera 15 minutos.");
    if (!quien.ok) throw new Falla(401, "Llave inválida");
    const u = quien.usuario_id as string, d = quien.despacho_id as string;
    const cuerpo = metodo === "POST" ? await req.json().catch(() => ({})) : {};
    const q = url.searchParams;

    if (!recurso) return json(AYUDA);
    if (recurso === "estado" && metodo === "GET") return json(await rpc("api_estado", { p_despacho: d }));
    if (recurso === "organos" && metodo === "GET") {
      if (!q.get("q")?.trim()) throw new Falla(400, "Falta q: parte del nombre del órgano");
      return json(await rpc("api_organos", { p_q: q.get("q"), p_limite: entero(q.get("limite")) ?? 20 }));
    }
    if (recurso === "novedades" && metodo === "GET") {
      const desde = q.get("desde");
      if (desde && Number.isNaN(Date.parse(desde))) throw new Falla(400, "desde debe ser una fecha ISO-8601, por ejemplo 2026-12-20T08:00:00-06:00");
      return json(await rpc("api_novedades", { p_despacho: d, p_desde: desde ? new Date(desde).toISOString() : null }));
    }

    if (recurso === "expedientes") {
      const acotar = { p_organo: entero(q.get("organo_id")), p_tipo: q.get("tipo") };
      if (metodo === "GET" && !resto.length) {
        return json(await rpc("api_expedientes", { p_despacho: d, p_estado: q.get("estado") ?? "activos", p_q: q.get("q") }));
      }
      if (metodo === "POST" && resto[0] === "revisar") {
        const refs = lista(cuerpo.expedientes, "expedientes", MAX_REVISAR);
        const resueltos = await rpc("api_asuntos_de", { p_despacho: d, p_refs: refs }) as { ref: string; expedientes: { expediente_id: string; asunto_id: string }[] }[];
        const unicos = resueltos.filter((r) => r.expedientes.length === 1);
        const consulta = unicos.length ? await robot({ asuntos: unicos.map((r) => r.expedientes[0].asunto_id) }) : { asuntos: [] };
        const porAsunto = new Map((consulta.asuntos as { asunto_id: string }[]).map((x) => [x.asunto_id, x]));
        const salida = [];
        for (const r of resueltos) {
          if (r.expedientes.length !== 1) {
            salida.push({ ref: r.ref, error: r.expedientes.length ? "El número se repite en varios órganos; usa el id" : "No hay un expediente con esa referencia", candidatos: r.expedientes.map((e) => e.expediente_id) });
            continue;
          }
          const e = r.expedientes[0], res = porAsunto.get(e.asunto_id) as Record<string, unknown> | undefined;
          const nuevas = Number(res?.nuevas ?? 0);
          salida.push({
            ref: r.ref, consulta: res ? { ...res, asunto_id: undefined } : { resultado: "sin_respuesta" },
            expediente: await rpc("api_ficha_expediente", { p_expediente: e.expediente_id, p_actuaciones: Math.max(nuevas, 3) }),
          });
        }
        return json({ revisados: unicos.length, resultados: salida });
      }
      if (metodo === "POST" && !resto.length) {
        let organo = typeof cuerpo.organo_id === "number" ? cuerpo.organo_id : entero(String(cuerpo.organo_id ?? ""));
        if (organo === null && typeof cuerpo.organo === "string") {
          const hallados = await rpc("api_organos", { p_q: cuerpo.organo, p_limite: 6 }) as { id: number }[];
          if (hallados.length !== 1) throw new Falla(hallados.length ? 409 : 404, hallados.length ? "Ese nombre corresponde a varios órganos; envía organo_id" : "Ningún órgano vigente coincide con ese nombre", hallados);
          organo = hallados[0].id;
        }
        if (organo === null) throw new Falla(400, "Falta organo_id (búscalo con GET /organos?q=…) u organo (su nombre)");
        return json(await rpc("api_alta_expediente", {
          p_usuario: u, p_despacho: d, p_organo: organo, p_tipo: cuerpo.tipo ?? null, p_numero: String(cuerpo.numero ?? ""),
          p_nombre: cuerpo.nombre ?? null, p_quejoso: cuerpo.quejoso ?? null,
        }), 201);
      }
      if (resto.length && resto[0] !== "revisar") {
        const ref = refDe(resto);
        if (metodo === "GET") {
          const id = await rpc("api_un_expediente", { p_despacho: d, p_ref: ref, ...acotar });
          return json(await rpc("api_ficha_expediente", { p_expediente: id, p_actuaciones: entero(q.get("actuaciones")) ?? 20 }));
        }
        if (metodo === "DELETE") return json(await rpc("api_baja_expediente", { p_usuario: u, p_despacho: d, p_ref: ref, ...acotar }));
      }
    }

    if (recurso === "folios") {
      if (metodo === "GET" && !resto.length) return json(await rpc("api_folios", { p_despacho: d, p_estado: q.get("estado") ?? "activos" }));
      if (metodo === "POST" && resto[0] === "revisar") {
        const refs = lista(cuerpo.folios, "folios", MAX_FOLIOS);
        const ids: string[] = [];
        for (const r of refs) ids.push(await rpc("api_un_folio", { p_despacho: d, p_ref: r }));
        const consulta = await robot({ folios: ids });
        const salida = [];
        for (let i = 0; i < ids.length; i++) {
          salida.push({ ref: refs[i], consulta: (consulta.folios as { folio_id: string }[]).find((x) => x.folio_id === ids[i]) ?? { estado: "sin_respuesta" },
                        folio: await rpc("api_ficha_folio", { p_folio: ids[i] }) });
        }
        return json({ revisados: ids.length, resultados: salida });
      }
      if (metodo === "POST" && !resto.length) {
        return json(await rpc("api_alta_folio", { p_usuario: u, p_despacho: d, p_folio: String(cuerpo.folio ?? ""), p_nombre: cuerpo.nombre ?? null, p_quejoso: cuerpo.quejoso ?? null }), 201);
      }
      if (resto.length && resto[0] !== "revisar") {
        const ref = refDe(resto);
        if (metodo === "GET") return json(await rpc("api_ficha_folio", { p_folio: await rpc("api_un_folio", { p_despacho: d, p_ref: ref }) }));
        if (metodo === "DELETE") return json(await rpc("api_baja_folio", { p_usuario: u, p_despacho: d, p_ref: ref }));
      }
    }
    throw new Falla(404, `No existe ${metodo} /${[recurso, ...resto].join("/")}. GET / lista las rutas.`);
  } catch (e) {
    if (e instanceof Falla) return json({ error: e.message, ...(e.detalle ? { detalle: e.detalle } : {}) }, e.status);
    console.error(e);
    return json({ error: "Error interno" }, 500);
  }
});
