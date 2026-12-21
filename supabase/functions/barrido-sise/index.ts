// Edge Function `barrido-sise`: el robot de monitoreo de Lawgic Amparo.
//
// Dos formas de llamarla:
//   * Programada (pg_cron; tres tandas por turno: 10:00, 10:30 y 11:00, y 19:00, 19:30 y 20:00
//     UTC-6): encabezado `x-barrido-token` y {corrida, tanda}. Revisa en el SISE los asuntos
//     con monitoreo activo de esa tanda. Responde de inmediato y trabaja en segundo
//     plano; si se le acaba el tiempo, se vuelve a llamar con la misma corrida.
//   * Desde la API de agentes (función `api`): el mismo token y {modo: "manual", asuntos, folios}.
//     Consulta esos asuntos o folios en el momento y responde con el resultado.
//   * Desde la app: `Authorization: Bearer <sesión del usuario>` y {asunto_id}. Revisa ese
//     asunto en ese momento, solo si el usuario tiene acceso a él. Con {folio_id} consulta
//     ese folio de presentación.
// Además de los expedientes, el robot sigue los FOLIOS de demandas presentadas que aún no
// tienen expediente («Consulta tu Folio» del Portal de Servicios en Línea). Cuando el portal
// informa el órgano y el número, robot_guardar_folio() da de alta el expediente y, en la misma
// corrida, el SISE hace su primera lectura.
// Todo lo que encuentra se guarda con robot_guardar_revision() en una sola transacción.

import { createClient } from "npm:@supabase/supabase-js@2";
import { leerAsunto, type Pendiente } from "./revision.ts";
import { consultarFolio } from "./folio.ts";
import { enviarAlertas, enviarAvisosExternos, enviarResumenesPendientes } from "./alertas.ts";

const SB_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ??
  JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}").default;
const admin = createClient(SB_URL, SERVICE_KEY, { auth: { persistSession: false, autoRefreshToken: false } });

const CONCURRENCIA = 4;          // expedientes consultados a la vez
const PRESUPUESTO_MS = 55_000;    // amplio margen: una tanda lenta no debe rebasar el límite de 150 s
// Tope de asuntos por llamada. El plan gratuito corta la función por tiempo de procesador
// («CPU Time exceeded») tras unos 35 a 46 expedientes, mucho antes del presupuesto de reloj.
// Con el tope, cada llamada termina a tiempo y encadena la siguiente.
const MAX_POR_LLAMADA = 20;

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...CORS, "Content-Type": "application/json" } });


async function guardar(asunto: string, resultado: string, iniciada: string, datos: unknown = null, actuaciones: unknown[] = [], error: string | null = null) {
  const { data, error: e } = await admin.rpc("robot_guardar_revision", {
    p_asunto: asunto, p_resultado: resultado, p_datos: datos, p_actuaciones: actuaciones, p_error: error, p_iniciada: iniciada,
  });
  if (e) throw new Error(`No se pudo guardar la revisión: ${e.message}`);
  return data as { nuevas: number; carga_inicial: boolean; resultado: string };
}

export async function revisarAsunto(a: Pendiente) {
  const iniciada = new Date().toISOString();
  const l = await leerAsunto(a);
  const g = await guardar(a.asunto_id, l.resultado, iniciada, l.datos, l.actuaciones, l.error);
  return { ...g, bloqueado: l.bloqueado ?? false, error: l.error };
}

interface FolioPendiente { folio_id: string; folio: string }
// Pausa entre tandas de dos folios: el portal corta la conexión cuando recibe consultas seguidas.
const PAUSA_FOLIOS_MS = 1500;

export async function revisarFolio(f: FolioPendiente) {
  let datos: unknown = null, error: string | null = null, bloqueado = false;
  try { datos = await consultarFolio(f.folio); } catch (e) {
    error = String((e as Error).message ?? e).slice(0, 500);
    bloqueado = (e as Error).name === "SiseBloqueado";
  }
  const { data, error: e } = await admin.rpc("robot_guardar_folio", { p_folio: f.folio_id, p_datos: datos, p_error: error });
  if (e) throw new Error(`No se pudo guardar el folio: ${e.message}`);
  return { ...(data as { estado: string; expediente_id?: string | null; asunto_id?: string; pendiente_de?: string }), bloqueado, error };
}

async function enParalelo<T, R>(items: T[], n: number, fn: (x: T) => Promise<R>): Promise<R[]> {
  let i = 0;
  const salida: R[] = [];
  await Promise.all(Array.from({ length: Math.min(n, items.length) }, async () => {
    while (i < items.length) {
      const x = items[i++];
      try { salida.push(await fn(x)); } catch (e) { console.error("revisión fallida", e); }
    }
  }));
  return salida;
}

/** Manda lo pendiente de avisar. Con `complementos`, también los resúmenes que quedaron debiendo. */
async function avisar(etiqueta: string, complementos: boolean) {
  try {
    const n = await enviarAlertas(admin);
    if (n) console.log(`${etiqueta}: aviso enviado a ${n} usuario(s)`);
    const x = await enviarAvisosExternos(admin);
    if (x) console.log(`${etiqueta}: aviso enviado a ${x} correo(s) de expediente`);
    if (complementos) {
      const r = await enviarResumenesPendientes(admin);
      if (r) console.log(`${etiqueta}: ${r} resumen(es) pendiente(s) entregado(s)`);
    }
  } catch (e) { console.error("no se pudieron enviar las alertas", e); }
}

async function barridoCompleto(corrida: string, token: string, tanda: number | null) {
  const inicio = Date.now();
  let revisados = 0;

  // 1. Folios sin expediente. Van primero: son pocos, y el que resulte turnado crea un
  //    asunto que el paso 2 lee en el SISE en esta misma corrida.
  while (Date.now() - inicio < PRESUPUESTO_MS) {
    const { data, error } = await admin.rpc("robot_folios_pendientes", { p_corrida: corrida, p_limite: 2 });
    if (error) { console.error(error); break; }
    if (!data?.length) break;
    const r = await enParalelo(data as FolioPendiente[], 2, revisarFolio);
    const turnados = r.filter((x) => x.estado === "turnado" && x.expediente_id).length;
    if (turnados) console.log(`barrido ${corrida}: ${turnados} folio(s) turnado(s), expediente dado de alta`);
    // Si el portal bloquea o deja de responder no se insiste: lo pendiente lo retoma el rescate.
    if (r.some((x) => x.bloqueado || x.error)) {
      console.warn(`barrido ${corrida}: el portal del PJF no respondió la consulta de folios; se pausa`);
      break;
    }
    await new Promise((ok) => setTimeout(ok, PAUSA_FOLIOS_MS));
  }

  // 2. Expedientes en el SISE.
  while (Date.now() - inicio < PRESUPUESTO_MS && revisados < MAX_POR_LLAMADA) {
    const { data, error } = await admin.rpc("robot_asuntos_pendientes", { p_corrida: corrida, p_limite: CONCURRENCIA, p_tanda: tanda });
    if (error) { console.error(error); return; }
    if (!data?.length) {
      console.log(`barrido ${corrida} tanda ${tanda ?? "todas"} terminado: ${revisados} asuntos en esta llamada`);
      // Corrida completa: se avisa lo nuevo. Un fallo al avisar no afecta lo ya guardado.
      await avisar(`barrido ${corrida}`, true);
      return;
    }
    const r = await enParalelo(data as Pendiente[], CONCURRENCIA, revisarAsunto);
    revisados += data.length;
    if (r.some((x) => x.bloqueado)) {
      // El WAF del SISE rechaza las consultas: se corta la tanda sin encadenar otra.
      // Lo que quedó pendiente lo retoma el rescate de pg_cron 15 minutos después.
      console.warn(`barrido ${corrida}: el SISE bloqueó las consultas tras ${revisados} asuntos; se pausa`);
      return;
    }
  }
  console.log(`barrido ${corrida}: ${revisados} asuntos; continúa en otra llamada`);
  // Si esta llamada falla, el rescate programado en pg_cron retoma la corrida.
  try {
    await fetch(`${SB_URL}/functions/v1/barrido-sise`, {
      method: "POST",
      headers: { "Content-Type": "application/json", "x-barrido-token": token },
      body: JSON.stringify({ corrida, tanda }),
      signal: AbortSignal.timeout(10_000),
    });
  } catch (e) { console.error("no se pudo encadenar el barrido", e); }
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "Usa POST" }, 405);
  const body = await req.json().catch(() => ({}));

  // 1. Barrido programado
  const token = req.headers.get("x-barrido-token");
  if (token) {
    const { data: esperado } = await admin.rpc("robot_token");
    if (!esperado || token !== esperado) return json({ error: "Token inválido" }, 401);
    // 1·. Reintento de avisos (pg_cron, cada 10 minutos si hay algo sin entregar). No toca el SISE.
    if (body.modo === "avisos") {
      // @ts-ignore EdgeRuntime existe en Supabase
      EdgeRuntime.waitUntil(avisar("avisos", false));
      return json({ ok: true, modo: "avisos" }, 202);
    }
    // 1a. Consulta manual pedida por la API de agentes: asuntos o folios concretos, en el
    //     momento, y con respuesta. No más de una llamada del robot (por el tiempo de procesador).
    if (body.modo === "manual") {
      const ahora = new Date().toISOString();
      const ids = (v: unknown, max: number) => (Array.isArray(v) ? [...new Set(v.filter((x) => typeof x === "string"))].slice(0, max) : []) as string[];
      const folios = [];
      for (const id of ids(body.folios, 6)) {
        const { data: f } = await admin.rpc("robot_folios_pendientes", { p_corrida: ahora, p_limite: 1, p_folio: id });
        if (!f?.length) { folios.push({ folio_id: id, error: "Folio no encontrado" }); continue; }
        try { folios.push({ folio_id: id, ...(await revisarFolio(f[0] as FolioPendiente)) }); }
        catch (e) { folios.push({ folio_id: id, error: String((e as Error).message ?? e).slice(0, 300) }); }
        await new Promise((ok) => setTimeout(ok, PAUSA_FOLIOS_MS));
      }
      const asuntos = await enParalelo(ids(body.asuntos, MAX_POR_LLAMADA), CONCURRENCIA, async (id) => {
        const { data: p } = await admin.rpc("robot_asuntos_pendientes", { p_corrida: ahora, p_limite: 1, p_asunto: id });
        if (!p?.length) return { asunto_id: id, resultado: "error", error: "Asunto no encontrado" };
        try {
          const r = await revisarAsunto(p[0] as Pendiente);
          return { asunto_id: id, resultado: r.bloqueado ? "bloqueado" : r.resultado === "ok" ? (r.nuevas > 0 && !r.carga_inicial ? "con_novedades" : "sin_cambios") : r.resultado,
                   nuevas: r.nuevas, carga_inicial: r.carga_inicial, ...(r.error ? { error: r.error } : {}) };
        } catch (e) { return { asunto_id: id, resultado: "error", error: String((e as Error).message ?? e).slice(0, 300) }; }
      });
      return json({ asuntos, folios });
    }
    const corrida = typeof body.corrida === "string" ? body.corrida : new Date().toISOString();
    // Tanda 0, 1 o 2: un tercio de la cartera. Sin tanda, toda.
    const tanda = [0, 1, 2].includes(body.tanda) ? body.tanda as number : null;
    // @ts-ignore EdgeRuntime existe en Supabase
    EdgeRuntime.waitUntil(barridoCompleto(corrida, token, tanda));
    return json({ ok: true, corrida, tanda }, 202);
  }

  // 2. Revisión inmediata pedida por un usuario
  const jwt = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
  const { data: u } = await admin.auth.getUser(jwt);
  if (!u?.user) return json({ error: "Inicia sesión" }, 401);
  const usuario = createClient(SB_URL, req.headers.get("apikey") ?? SERVICE_KEY, {
    global: { headers: { Authorization: `Bearer ${jwt}` } },
    auth: { persistSession: false, autoRefreshToken: false },
  });

  // 2a. Consulta inmediata de un folio de presentación
  if (typeof body.folio_id === "string") {
    const { data: f } = await usuario.from("folios").select("id, folio, ultima_revision_en").eq("id", body.folio_id).maybeSingle();
    if (!f) return json({ error: "No tienes acceso a ese folio" }, 403);
    if (f.ultima_revision_en && Date.now() - Date.parse(f.ultima_revision_en) < 60_000) {
      return json({ error: "Este folio se consultó hace menos de un minuto" }, 429);
    }
    const r = await revisarFolio({ folio_id: f.id, folio: f.folio });
    // Si quedó turnado y con expediente, se hace de una vez la primera lectura del SISE.
    if (r.asunto_id) {
      const { data: p } = await admin.rpc("robot_asuntos_pendientes", { p_corrida: new Date().toISOString(), p_limite: 1, p_asunto: r.asunto_id });
      if (p?.length) { try { await revisarAsunto(p[0] as Pendiente); } catch (e) { console.error("primera lectura fallida", e); } }
    }
    return json(r);
  }

  // 2b. Revisión inmediata de un expediente
  const asuntoId = body.asunto_id;
  if (typeof asuntoId !== "string") return json({ error: "Falta asunto_id o folio_id" }, 400);

  const { data: visible } = await usuario.from("asuntos").select("id, ultima_revision_en").eq("id", asuntoId).maybeSingle();
  if (!visible) return json({ error: "No tienes acceso a ese expediente" }, 403);
  if (visible.ultima_revision_en && Date.now() - Date.parse(visible.ultima_revision_en) < 60_000) {
    return json({ error: "Este expediente se revisó hace menos de un minuto" }, 429);
  }

  const { data: p, error } = await admin.rpc("robot_asuntos_pendientes", {
    p_corrida: new Date().toISOString(), p_limite: 1, p_asunto: asuntoId,
  });
  if (error || !p?.length) return json({ error: error?.message ?? "Asunto no encontrado" }, 404);
  return json(await revisarAsunto(p[0] as Pendiente));
});
