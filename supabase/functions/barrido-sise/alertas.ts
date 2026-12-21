// Avisos del robot. Al terminar una corrida se manda UN mensaje por usuario con todo lo
// nuevo: actuaciones (primero sentencias, resoluciones y suspensiones) y folios turnados.
//
// Canal: WhatsApp por Kapso. WhatsApp solo entrega texto libre si el destinatario escribió
// a la línea en las últimas 24 horas; Meta acepta el envío fuera de esa ventana y lo
// descarta después, sin error en la respuesta. Por eso la ventana se comprueba ANTES de
// enviar. Si está cerrada, o el envío falla, se usa Telegram. Lo que no sale por ningún
// canal queda pendiente y se reintenta en la corrida siguiente.
//
// Secretos de la función: KAPSO_API_KEY, KAPSO_PHONE_NUMBER_ID, TELEGRAM_BOT_TOKEN y,
// opcional, APP_URL. Sin los de un canal, ese canal se omite.

// deno-lint-ignore no-explicit-any
type Cliente = any;

export interface ActuacionNueva {
  actuacion_id: string; expediente_id: string; nombre_interno: string; numero: string;
  tipo_asunto: string; organo: string; fecha: string; titulo: string; destacada: boolean;
}
export interface FolioTurnado {
  folio_id: string; folio: string; nombre_interno: string; organo_nombre: string | null;
  tipo_asunto_pjf: string | null; numero_expediente: string | null; en_monitoreo: boolean; pendiente_de: string | null;
}
export interface Pendientes {
  usuario_id: string; nombre: string; whatsapp: string | null; telegram_chat_id: string | null;
  canales: string[] | null; actuaciones: ActuacionNueva[]; folios: FolioTurnado[];
}
interface Envio { ok: boolean; id?: string; error?: string }

const SIGLAS: Record<string, string> = {
  amparo_indirecto: "AI", amparo_directo: "AD", amparo_revision: "AR", queja: "Queja",
  reclamacion: "Reclamación", inconformidad: "Inconformidad", incidente: "Incidente",
};
const MESES = ["ene", "feb", "mar", "abr", "may", "jun", "jul", "ago", "sep", "oct", "nov", "dic"];
const MAX_RENGLONES = 20;
const MAX_CARACTERES = 3800;   // un mensaje de WhatsApp o de Telegram admite 4,096
const MAX_TITULO = 150;

const corto = (s: string, n: number) => {
  const t = (s ?? "").replace(/\s+/g, " ").trim();
  return t.length > n ? t.slice(0, n - 1).trimEnd() + "…" : t;
};
/** "2026-12-16" → "16-dic" */
export const fechaCorta = (iso: string) => {
  const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(iso ?? "");
  return m ? `${m[3]}-${MESES[Number(m[2]) - 1]}` : "";
};
/** Hora de la corrida en UTC-6 (México no tiene horario de verano): "20-dic 19:00". */
export const horaCorrida = (d: Date) => {
  const l = new Date(d.getTime() - 6 * 3600_000);
  const p = (n: number) => String(n).padStart(2, "0");
  return `${p(l.getUTCDate())}-${MESES[l.getUTCMonth()]} ${p(l.getUTCHours())}:${p(l.getUTCMinutes())}`;
};

function renglon(a: ActuacionNueva) {
  const sigla = SIGLAS[a.tipo_asunto] ?? "";
  return `• ${sigla ? sigla + " " : ""}${a.numero} · ${corto(a.nombre_interno, 50)} (${corto(a.organo.replace(/,?\s+con residencia en\s+/i, ", "), 75)})\n  ${fechaCorta(a.fecha)}: ${corto(a.titulo, MAX_TITULO)}`;
}
function renglonFolio(f: FolioTurnado) {
  const destino = [f.organo_nombre, f.numero_expediente && `expediente ${f.numero_expediente}`].filter(Boolean).join(", ");
  const estado = f.en_monitoreo ? "Ya está en monitoreo." : `Falta completar el alta${f.pendiente_de ? ` (${f.pendiente_de})` : ""}.`;
  return `• Folio ${f.folio} · ${corto(f.nombre_interno, 50)}\n  ${corto(destino || "Turnado", 160)}. ${estado}`;
}

/** Texto del aviso. `negritas` usa el marcado de WhatsApp (*así*); Telegram va en texto simple. */
export function armarMensaje(p: Pendientes, ahora: Date, appUrl: string, negritas = true): string {
  const b = (s: string) => (negritas ? `*${s}*` : s);
  const destacadas = p.actuaciones.filter((a) => a.destacada);
  const otras = p.actuaciones.filter((a) => !a.destacada);
  const expedientes = new Set(p.actuaciones.map((a) => a.expediente_id)).size;
  const partes: string[] = [];
  if (p.actuaciones.length) {
    partes.push(`${p.actuaciones.length} ${p.actuaciones.length === 1 ? "actuación nueva" : "actuaciones nuevas"} en ${expedientes} ${expedientes === 1 ? "expediente" : "expedientes"}`);
  }
  if (p.folios.length) partes.push(`${p.folios.length} ${p.folios.length === 1 ? "folio turnado" : "folios turnados"}`);

  const lineas = [`${b("Lawgic Amparo")} · ${horaCorrida(ahora)}`, partes.join(" y ")];
  // Se agregan renglones mientras quepan: tope de cantidad y de tamaño del mensaje.
  let cupo = MAX_RENGLONES, largo = lineas.join("\n").length, puestos = 0;
  const seccion = (titulo: string, renglones: string[]) => {
    const caben: string[] = [];
    for (const r of renglones) {
      if (cupo <= 0 || largo + r.length + 1 > MAX_CARACTERES) { cupo = 0; break; }
      caben.push(r); cupo--; largo += r.length + 1;
    }
    if (!caben.length) return;
    lineas.push("", b(titulo), ...caben);
    largo += titulo.length + 4; puestos += caben.length;
  };
  seccion("Folios turnados", p.folios.map(renglonFolio));
  seccion("Sentencias, resoluciones y suspensiones", destacadas.map(renglon));
  seccion(destacadas.length ? "Otros acuerdos" : "Acuerdos", otras.map(renglon));
  const total = p.actuaciones.length + p.folios.length;
  if (total > puestos) lineas.push("", `Hay ${total - puestos} más en la app.`);
  lineas.push("", appUrl);
  return lineas.join("\n");
}

const soloDigitos = (s: string) => s.replace(/\D/g, "");

/** ¿El número escribió a la línea en las últimas 24 horas? La API de Kapso no filtra por
 *  número, así que se leen los entrantes recientes y se busca el suyo. */
export async function ventanaAbierta(numero: string, ahora = Date.now()): Promise<boolean> {
  const key = Deno.env.get("KAPSO_API_KEY"), linea = Deno.env.get("KAPSO_PHONE_NUMBER_ID");
  if (!key || !linea) return false;
  const r = await fetch(`https://api.kapso.ai/platform/v1/whatsapp/messages?direction=inbound&limit=100&phone_number_id=${linea}`, {
    headers: { "X-API-Key": key, "User-Agent": "Mozilla/5.0" }, signal: AbortSignal.timeout(15_000),
  });
  if (!r.ok) throw new Error(`Kapso respondió ${r.status} al leer los mensajes entrantes`);
  const { data } = await r.json() as { data?: { from?: string; timestamp?: string }[] };
  return ultimoEntrante(data ?? [], numero) > ahora / 1000 - 24 * 3600 + 300;   // 5 min de margen
}
/** Marca de tiempo (segundos) del entrante más reciente de ese número; 0 si no hay. */
export function ultimoEntrante(mensajes: { from?: string; timestamp?: string }[], numero: string): number {
  const n = soloDigitos(numero);
  return mensajes.filter((m) => soloDigitos(m.from ?? "") === n).reduce((max, m) => Math.max(max, Number(m.timestamp) || 0), 0);
}

export async function enviarWhatsApp(numero: string, texto: string): Promise<Envio> {
  const key = Deno.env.get("KAPSO_API_KEY"), linea = Deno.env.get("KAPSO_PHONE_NUMBER_ID");
  if (!key || !linea) return { ok: false, error: "WhatsApp sin configurar en la función" };
  try {
    if (!(await ventanaAbierta(numero))) return { ok: false, error: "Ventana de 24 horas de WhatsApp cerrada" };
    const r = await fetch(`https://api.kapso.ai/meta/whatsapp/v24.0/${linea}/messages`, {
      method: "POST",
      headers: { "X-API-Key": key, "Content-Type": "application/json", "User-Agent": "Mozilla/5.0" },
      body: JSON.stringify({ messaging_product: "whatsapp", to: soloDigitos(numero), type: "text", text: { body: texto.slice(0, 4096) } }),
      signal: AbortSignal.timeout(20_000),
    });
    const j = await r.json().catch(() => ({}));
    const id = j?.messages?.[0]?.id;
    return r.ok && id ? { ok: true, id } : { ok: false, error: `Kapso ${r.status}: ${JSON.stringify(j).slice(0, 300)}` };
  } catch (e) { return { ok: false, error: String((e as Error).message ?? e).slice(0, 300) }; }
}

export async function enviarTelegram(chatId: string, texto: string): Promise<Envio> {
  const token = Deno.env.get("TELEGRAM_BOT_TOKEN");
  if (!token) return { ok: false, error: "Telegram sin configurar en la función" };
  try {
    const r = await fetch(`https://api.telegram.org/bot${token}/sendMessage`, {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ chat_id: chatId, text: texto.slice(0, 4096), disable_web_page_preview: true }),
      signal: AbortSignal.timeout(20_000),
    });
    const j = await r.json().catch(() => ({}));
    return j?.ok ? { ok: true, id: `tg:${j.result?.message_id}` } : { ok: false, error: `Telegram ${r.status}: ${String(j?.description ?? "").slice(0, 200)}` };
  } catch (e) { return { ok: false, error: String((e as Error).message ?? e).slice(0, 300) }; }
}

/** Manda lo pendiente. Devuelve cuántos usuarios recibieron aviso. */
export async function enviarAlertas(admin: Cliente): Promise<number> {
  const { data, error } = await admin.rpc("robot_alertas_pendientes");
  if (error) { console.error("alertas: no se pudo leer lo pendiente", error); return 0; }
  const appUrl = Deno.env.get("APP_URL") ?? "https://taller-buholegal-casero.vercel.app";
  let avisados = 0;
  for (const p of (data ?? []) as Pendientes[]) {
    const canales = p.canales ?? [];
    const lote = { p_usuario: p.usuario_id, p_actuaciones: p.actuaciones.map((a) => a.actuacion_id), p_folios: p.folios.map((f) => f.folio_id) };
    const registrar = (canal: string, e: Envio) =>
      admin.rpc("robot_registrar_alertas", { ...lote, p_canal: canal, p_estado: e.ok ? "enviado" : "fallido", p_id_proveedor: e.id ?? null, p_error: e.error ?? null });
    const ahora = new Date();
    let entregado = false;
    if (canales.includes("whatsapp") && p.whatsapp) {
      const e = await enviarWhatsApp(p.whatsapp, armarMensaje(p, ahora, appUrl, true));
      await registrar("whatsapp", e);
      entregado = e.ok;
      if (!e.ok) console.warn(`alertas: WhatsApp no salió para ${p.usuario_id}: ${e.error}`);
    }
    if (!entregado && canales.includes("telegram") && p.telegram_chat_id) {
      const e = await enviarTelegram(p.telegram_chat_id, armarMensaje(p, ahora, appUrl, false));
      await registrar("telegram", e);
      entregado = e.ok;
      if (!e.ok) console.warn(`alertas: Telegram no salió para ${p.usuario_id}: ${e.error}`);
    }
    if (entregado) avisados++;
    else console.error(`alertas: ${lote.p_actuaciones.length + lote.p_folios.length} avisos de ${p.usuario_id} quedaron pendientes`);
  }
  return avisados;
}
