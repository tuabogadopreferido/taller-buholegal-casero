// Edge Function `barrido-sise`: el robot de monitoreo de Lawgic Amparo.
//
// Dos formas de llamarla:
//   * Programada (pg_cron, 8:00 y 19:00 UTC-6): encabezado `x-barrido-token`. Revisa en el
//     SISE todos los asuntos con monitoreo activo. Responde de inmediato y trabaja en segundo
//     plano; si se le acaba el tiempo, se vuelve a llamar con la misma corrida.
//   * Desde la app: `Authorization: Bearer <sesión del usuario>` y {asunto_id}. Revisa ese
//     asunto en ese momento, solo si el usuario tiene acceso a él.
// Todo lo que encuentra se guarda con robot_guardar_revision() en una sola transacción.

import { createClient } from "npm:@supabase/supabase-js@2";
import { leerAsunto, type Pendiente } from "./revision.ts";

const SB_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ??
  JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}").default;
const admin = createClient(SB_URL, SERVICE_KEY, { auth: { persistSession: false, autoRefreshToken: false } });

const CONCURRENCIA = 4;          // expedientes consultados a la vez
const PRESUPUESTO_MS = 55_000;    // amplio margen: una tanda lenta no debe rebasar el límite de 150 s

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

async function barridoCompleto(corrida: string, token: string) {
  const inicio = Date.now();
  let revisados = 0;
  while (Date.now() - inicio < PRESUPUESTO_MS) {
    const { data, error } = await admin.rpc("robot_asuntos_pendientes", { p_corrida: corrida, p_limite: CONCURRENCIA });
    if (error) { console.error(error); return; }
    if (!data?.length) { console.log(`barrido ${corrida} terminado: ${revisados} asuntos en esta tanda`); return; }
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
      body: JSON.stringify({ corrida }),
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
    const corrida = typeof body.corrida === "string" ? body.corrida : new Date().toISOString();
    // @ts-ignore EdgeRuntime existe en Supabase
    EdgeRuntime.waitUntil(barridoCompleto(corrida, token));
    return json({ ok: true, corrida }, 202);
  }

  // 2. Revisión inmediata pedida por un usuario
  const jwt = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
  const { data: u } = await admin.auth.getUser(jwt);
  if (!u?.user) return json({ error: "Inicia sesión" }, 401);
  const asuntoId = body.asunto_id;
  if (typeof asuntoId !== "string") return json({ error: "Falta asunto_id" }, 400);

  const usuario = createClient(SB_URL, req.headers.get("apikey") ?? SERVICE_KEY, {
    global: { headers: { Authorization: `Bearer ${jwt}` } },
    auth: { persistSession: false, autoRefreshToken: false },
  });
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
