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
//   POST   /expedientes/lote       {expedientes: [{…alta…}, …]}   alta masiva, hasta 100
//   PATCH  /expedientes/{ref}      {nombre?, monitoreo?: true|false}   renombra, pausa o reanuda
//   GET    /expedientes/{ref}/correos · PUT /expedientes/{ref}/correos {correos: […]}   hasta cinco correos que reciben los avisos de ese expediente
//   POST   /folios/lote            {folios: [{folio, nombre, quejoso?}, …]}   hasta 100
//   PATCH  /folios/{ref}           {nombre}
//   GET    /bitacora               ?limite=N   qué hizo cada llave
//   GET    /llaves · POST /llaves {nombre, admin?} · DELETE /llaves/{id o nombre}   solo llaves de administración
// {ref} de expediente: su id o su número («1418/2026»). {ref} de folio: su id o el folio.

import { createClient } from "npm:@supabase/supabase-js@2";

const SB_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ??
  JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}").default;
const admin = createClient(SB_URL, SERVICE_KEY, { auth: { persistSession: false, autoRefreshToken: false } });

const MAX_REVISAR = 20;   // expedientes por llamada: el mismo tope que una llamada del robot
const MAX_FOLIOS = 6;     // el portal del PJF corta la conexión ante consultas seguidas
const MAX_LOTE = 100;     // altas por llamada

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
    "POST /expedientes/lote": `Alta masiva. Cuerpo: {expedientes: [{organo_id u organo, tipo, numero, nombre, quejoso?}, …]}, hasta ${MAX_LOTE}. Cada uno se da de alta por separado: el que falla no detiene a los demás.`,
    "PATCH /expedientes/{ref}": "Cuerpo: {nombre?, monitoreo?: true|false}. Renombra, pausa (false) o reanuda (true) sin dar de baja.",
    "GET /expedientes/{ref}/correos": "Correos que reciben los avisos de ese expediente, además del usuario.",
    "PUT /expedientes/{ref}/correos": "Cuerpo: {correos: [hasta cinco]}. Reemplaza la lista; una lista vacía los quita. Los nuevos reciben solo lo que se detecte desde su alta. El alta de expediente también acepta `correos`.",
    "POST /folios/lote": `Alta masiva de folios. Cuerpo: {folios: [{folio, nombre, quejoso?}, …]}, hasta ${MAX_LOTE}.`,
    "PATCH /folios/{ref}": "Cuerpo: {nombre}. Renombra.",
    "GET /bitacora?limite=N": "Lo que cada llave ha hecho por la API, de lo más reciente a lo más antiguo.",
    "GET /llaves": "Solo llaves de administración. Lista las llaves (sin su valor).",
    "POST /llaves": "Solo llaves de administración. Cuerpo: {nombre, admin?}. Crea una llave para un agente y la muestra una única vez.",
    "DELETE /llaves/{id o nombre}": "Solo llaves de administración. Revoca una llave.",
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
    const cuerpo = metodo === "POST" || metodo === "PATCH" || metodo === "PUT" ? await req.json().catch(() => ({})) : {};
    const llaveNombre = quien.llave as string;
    const anotar = (accion: string, entidad: string, id: unknown, datos: Record<string, unknown> = {}) =>
      rpc("api_anotar", { p_despacho: d, p_usuario: u, p_llave: llaveNombre, p_accion: accion, p_entidad: entidad, p_entidad_id: id ? String(id) : null, p_datos: datos });
    // Órgano de un alta: por organo_id o por nombre (que debe coincidir con uno solo).
    const organoDe = async (c: Record<string, unknown>): Promise<number> => {
      let organo = typeof c.organo_id === "number" ? c.organo_id : entero(String(c.organo_id ?? ""));
      if (organo === null && typeof c.organo === "string") {
        const hallados = await rpc("api_organos", { p_q: c.organo, p_limite: 6 }) as { id: number }[];
        if (hallados.length !== 1) throw new Falla(hallados.length ? 409 : 404, hallados.length ? "Ese nombre corresponde a varios órganos; envía organo_id" : "Ningún órgano vigente coincide con ese nombre", hallados);
        organo = hallados[0].id;
      }
      if (organo === null) throw new Falla(400, "Falta organo_id (búscalo con GET /organos?q=…) u organo (su nombre)");
      return organo;
    };
    const correosDe = (v: unknown): string[] => {
      if (!Array.isArray(v) || v.some((x) => typeof x !== "string")) throw new Falla(400, "correos debe ser una lista de direcciones (hasta cinco)");
      return v as string[];
    };
    const altaExpediente = async (c: Record<string, unknown>) => {
      const r = await rpc("api_alta_expediente", {
        p_usuario: u, p_despacho: d, p_organo: await organoDe(c), p_tipo: c.tipo ?? null, p_numero: String(c.numero ?? ""),
        p_nombre: c.nombre ?? null, p_quejoso: c.quejoso ?? null,
      });
      await anotar(r.reactivado ? "expediente.reactiva" : "expediente.alta", "expedientes", r.id, { numero: r.numero, organo_id: r.organo_id });
      if (c.correos !== undefined) {
        const conCorreos = await rpc("api_correos_expediente", { p_usuario: u, p_despacho: d, p_ref: r.id, p_correos: correosDe(c.correos) });
        return { ...conCorreos, reactivado: r.reactivado };
      }
      return r;
    };
    const altaFolio = async (c: Record<string, unknown>) => {
      const r = await rpc("api_alta_folio", { p_usuario: u, p_despacho: d, p_folio: String(c.folio ?? ""), p_nombre: c.nombre ?? null, p_quejoso: c.quejoso ?? null });
      await anotar(r.reactivado ? "folio.reactiva" : "folio.alta", "folios", r.id, { folio: r.folio });
      return r;
    };
    // Alta masiva: uno por uno, y el que falla no detiene a los demás.
    const lote = async (items: unknown, campo: string, alta: (c: Record<string, unknown>) => Promise<unknown>, etiqueta: (c: Record<string, unknown>) => string) => {
      if (!Array.isArray(items) || !items.length) throw new Falla(400, `Falta ${campo}: una lista de altas`);
      if (items.length > MAX_LOTE) throw new Falla(400, `Hasta ${MAX_LOTE} por llamada; llegaron ${items.length}`);
      const resultados = [];
      for (const c of items) {
        try { resultados.push({ ref: etiqueta(c ?? {}), ok: true, resultado: await alta(c ?? {}) }); }
        catch (e) { resultados.push({ ref: etiqueta(c ?? {}), ok: false, error: e instanceof Falla ? e.message : "Error interno", ...(e instanceof Falla && e.detalle ? { detalle: e.detalle } : {}) }); }
      }
      const bien = resultados.filter((r) => r.ok).length;
      return { total: items.length, dados_de_alta: bien, con_error: items.length - bien, resultados };
    };
    const soloAdmin = () => { if (!quien.admin) throw new Falla(403, "Esta operación pide una llave de administración"); };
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

    if (recurso === "bitacora" && metodo === "GET") return json(await rpc("api_bitacora", { p_despacho: d, p_limite: entero(q.get("limite")) ?? 50 }));
    if (recurso === "llaves") {
      soloAdmin();
      if (metodo === "GET" && !resto.length) return json(await rpc("api_llaves_lista", { p_despacho: d }));
      if (metodo === "POST" && !resto.length) {
        const nueva = "la_" + btoa(String.fromCharCode(...crypto.getRandomValues(new Uint8Array(30)))).replace(/\+/g, "-").replace(/\//g, "_");
        const r = await rpc("api_llave_crear", { p_usuario: u, p_despacho: d, p_nombre: cuerpo.nombre ?? null, p_huella: await huella(nueva), p_admin: cuerpo.admin === true });
        await anotar("llave.crea", "api_llaves", r.id, { nombre: r.nombre, admin: r.admin });
        return json({ ...r, llave: nueva, aviso: "Guarda la llave ahora: no se vuelve a mostrar." }, 201);
      }
      if (metodo === "DELETE" && resto.length) {
        const r = await rpc("api_llave_revocar", { p_despacho: d, p_ref: refDe(resto), p_propia: quien.llave_id });
        await anotar("llave.revoca", "api_llaves", r.id, { nombre: r.nombre });
        return json(r);
      }
    }

    if (recurso === "expedientes") {
      const acotar = { p_organo: entero(q.get("organo_id")), p_tipo: q.get("tipo") };
      if (metodo === "GET" && !resto.length) {
        return json(await rpc("api_expedientes", { p_despacho: d, p_estado: q.get("estado") ?? "activos", p_q: q.get("q") }));
      }
      if (metodo === "POST" && resto[0] === "lote") {
        return json(await lote(cuerpo.expedientes, "expedientes", altaExpediente, (c) => `${c.numero ?? "?"} · ${c.nombre ?? ""}`.trim()));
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
        await anotar("expedientes.revisa", "expedientes", null, { refs });
        return json({ revisados: unicos.length, resultados: salida });
      }
      if (metodo === "POST" && !resto.length) return json(await altaExpediente(cuerpo), 201);
      if (resto.length > 1 && resto[resto.length - 1] === "correos") {
        const ref = refDe(resto.slice(0, -1));
        if (metodo === "GET") return json({ correos: (await rpc("api_correos_expediente", { p_usuario: u, p_despacho: d, p_ref: ref, ...acotar, p_correos: null })).correos });
        if (metodo === "PUT") {
          const r = await rpc("api_correos_expediente", { p_usuario: u, p_despacho: d, p_ref: ref, ...acotar, p_correos: correosDe(cuerpo.correos) });
          await anotar("expediente.correos", "expedientes", r.id, { numero: r.numero, cuantos: r.correos.length });
          return json(r);
        }
      }
      if (resto.length && resto[0] !== "revisar" && resto[0] !== "lote") {
        const ref = refDe(resto);
        if (metodo === "GET") {
          const id = await rpc("api_un_expediente", { p_despacho: d, p_ref: ref, ...acotar });
          return json(await rpc("api_ficha_expediente", { p_expediente: id, p_actuaciones: entero(q.get("actuaciones")) ?? 20 }));
        }
        if (metodo === "DELETE") {
          const r = await rpc("api_baja_expediente", { p_usuario: u, p_despacho: d, p_ref: ref, ...acotar });
          await anotar("expediente.baja", "expedientes", r.id, { numero: r.numero });
          return json(r);
        }
        if (metodo === "PATCH") {
          if (cuerpo.monitoreo !== undefined && typeof cuerpo.monitoreo !== "boolean") throw new Falla(400, "monitoreo debe ser true o false");
          const r = await rpc("api_editar_expediente", { p_usuario: u, p_despacho: d, p_ref: ref, ...acotar,
            p_nombre: typeof cuerpo.nombre === "string" ? cuerpo.nombre : null, p_monitoreo: cuerpo.monitoreo ?? null });
          await anotar("expediente.edita", "expedientes", r.id, { numero: r.numero, ...(typeof cuerpo.nombre === "string" ? { nombre: r.nombre } : {}), ...(cuerpo.monitoreo !== undefined ? { monitoreo: cuerpo.monitoreo } : {}) });
          return json(r);
        }
      }
    }

    if (recurso === "folios") {
      if (metodo === "GET" && !resto.length) return json(await rpc("api_folios", { p_despacho: d, p_estado: q.get("estado") ?? "activos" }));
      if (metodo === "POST" && resto[0] === "lote") return json(await lote(cuerpo.folios, "folios", altaFolio, (c) => String(c.folio ?? "?")));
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
        await anotar("folios.revisa", "folios", null, { refs });
        return json({ revisados: ids.length, resultados: salida });
      }
      if (metodo === "POST" && !resto.length) return json(await altaFolio(cuerpo), 201);
      if (resto.length && resto[0] !== "revisar" && resto[0] !== "lote") {
        const ref = refDe(resto);
        if (metodo === "GET") return json(await rpc("api_ficha_folio", { p_folio: await rpc("api_un_folio", { p_despacho: d, p_ref: ref }) }));
        if (metodo === "DELETE") {
          const r = await rpc("api_baja_folio", { p_usuario: u, p_despacho: d, p_ref: ref });
          await anotar("folio.baja", "folios", r.id, { folio: r.folio });
          return json(r);
        }
        if (metodo === "PATCH") {
          const r = await rpc("api_editar_folio", { p_usuario: u, p_despacho: d, p_ref: ref, p_nombre: typeof cuerpo.nombre === "string" ? cuerpo.nombre : null });
          await anotar("folio.edita", "folios", r.id, { folio: r.folio, nombre: r.nombre });
          return json(r);
        }
      }
    }
    throw new Falla(404, `No existe ${metodo} /${[recurso, ...resto].join("/")}. GET / lista las rutas.`);
  } catch (e) {
    if (e instanceof Falla) return json({ error: e.message, ...(e.detalle ? { detalle: e.detalle } : {}) }, e.status);
    console.error(e);
    return json({ error: "Error interno" }, 500);
  }
});
