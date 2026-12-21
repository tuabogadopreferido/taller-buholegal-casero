// Avisos del robot. Al terminar una corrida se manda UN mensaje por usuario con todo lo
// nuevo: actuaciones (primero sentencias, resoluciones y suspensiones) y folios turnados.
//
// Canal: WhatsApp por Kapso. WhatsApp solo entrega texto libre si el destinatario escribió
// a la línea en las últimas 24 horas; Meta acepta el envío fuera de esa ventana y lo
// descarta después, sin error en la respuesta. Por eso la ventana se comprueba ANTES de
// enviar. Si está cerrada, o el envío falla, se usa Telegram. Lo que no sale por ningún
// canal queda pendiente y se reintenta en la corrida siguiente.
//
// Correo: además del mensaje, el usuario puede pedir UN correo por corrida (canal 'correo').
// Lleva, por cada actuación, el resumen que redacta el robot con un modelo de lenguaje gratuito y,
// debajo, el texto publicado en el SISE. Sale por la API transaccional de Sender. Mensaje y
// correo son independientes: cada uno se registra y se reintenta por separado.
//
// Secretos de la función: KAPSO_API_KEY, KAPSO_PHONE_NUMBER_ID, TELEGRAM_BOT_TOKEN,
// SENDER_API_TOKEN, ALERTAS_FROM_EMAIL, OPENROUTER_API_KEY y, opcionales, APP_URL y
// RESUMEN_MODELOS. Sin los de un canal, ese canal se omite.

// deno-lint-ignore no-explicit-any
type Cliente = any;

export interface ActuacionNueva {
  actuacion_id: string; expediente_id: string; nombre_interno: string; numero: string;
  tipo_asunto: string; organo: string; fecha: string; titulo: string; destacada: boolean;
  sintesis?: string | null; resumen?: string | null; por_mensaje?: boolean; por_correo?: boolean; detectado_en?: string;
}
export interface FolioTurnado {
  folio_id: string; folio: string; nombre_interno: string; organo_nombre: string | null;
  tipo_asunto_pjf: string | null; numero_expediente: string | null; en_monitoreo: boolean; pendiente_de: string | null;
  por_mensaje?: boolean; por_correo?: boolean;
}
export interface Pendientes {
  usuario_id: string; nombre: string; email?: string | null; whatsapp: string | null; telegram_chat_id: string | null;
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

// ---------------------------------------------------------------------------
// Resumen de cada actuación
// ---------------------------------------------------------------------------
// Modelos gratuitos de OpenRouter, en cascada: si uno falla (saturado, caído o sin respuesta)
// se intenta el siguiente. Probados con acuerdos reales el 20-dic-2026. Se cambian con el
// secreto RESUMEN_MODELOS (lista separada por comas). Varios razonan antes de responder:
// max_tokens deja margen para eso, y no se manda `temperature` (hay modelos que la rechazan).
const MODELOS = () => (Deno.env.get("RESUMEN_MODELOS") ??
  "nvidia/nemotron-3.5-super-vl:free,prime-intellect/intellect-4:free,nvidia/nemotron-3.5-lightning:free")
  .split(",").map((s) => s.trim()).filter(Boolean);
const ESPERA_POR_MODELO_MS = 25_000;
const MIN_PARA_RESUMIR = 220;   // un texto más corto ya es su propio resumen
const INSTRUCCION = `Eres asistente de un despacho de abogados en México. Recibirás el texto de una actuación de un juicio federal publicada en el SISE.
Resume en una a tres oraciones, en español llano, lo que el órgano jurisdiccional acordó, ordenó o resolvió.
Menciona plazos, fechas, apercibimientos y a quién se dirigen solo si el texto los contiene.
No agregues consecuencias, recomendaciones ni datos que no estén en el texto.
Si el texto es un fragmento o no permite saber qué se resolvió, dilo en una oración.
Responde solo con el resumen, sin encabezados ni viñetas.`;

/** Texto publicado de la actuación: la síntesis si existe; si no, el renglón de la lista. */
export const textoPublicado = (a: ActuacionNueva) => (a.sintesis?.trim() || a.titulo || "").replace(/\s+/g, " ").trim();

type Pedir = (modelo: string, texto: string) => Promise<string>;
/** Una petición a un modelo. Lanza si el modelo no responde o responde vacío. */
const pedirAOpenRouter: Pedir = async (modelo, texto) => {
  const r = await fetch("https://openrouter.ai/api/v1/chat/completions", {
    method: "POST",
    headers: { Authorization: `Bearer ${Deno.env.get("OPENROUTER_API_KEY")}`, "Content-Type": "application/json", "X-Title": "Lawgic Amparo" },
    body: JSON.stringify({
      model: modelo, max_tokens: 8000, reasoning: { effort: "low", exclude: true },
      messages: [{ role: "system", content: INSTRUCCION }, { role: "user", content: texto.slice(0, 12_000) }],
    }),
    signal: AbortSignal.timeout(ESPERA_POR_MODELO_MS),
  });
  const j = await r.json().catch(() => ({}));
  const out = String(j?.choices?.[0]?.message?.content ?? "").replace(/\s+/g, " ").trim();
  if (!r.ok || !out) throw new Error(`${r.status}: ${String(j?.error?.metadata?.raw ?? j?.error?.message ?? "respuesta vacía").slice(0, 160)}`);
  return out;
};

/** Recorre la cascada. Devuelve el primer resumen y el modelo que lo dio; null si todos fallan. */
export async function resumirEnCascada(texto: string, modelos: string[], pedir: Pedir = pedirAOpenRouter): Promise<{ resumen: string; modelo: string } | null> {
  for (const modelo of modelos) {
    try { return { resumen: await pedir(modelo, texto), modelo }; }
    catch (e) { console.warn(`resumen: ${modelo} falló (${String((e as Error).message ?? e).slice(0, 200)}); sigue el siguiente`); }
  }
  return null;
}

/** Resumen de una actuación. null si no hay llave, si no hace falta o si toda la cascada falló. */
export async function resumir(a: ActuacionNueva): Promise<{ resumen: string; modelo: string } | null> {
  const texto = textoPublicado(a);
  if (!Deno.env.get("OPENROUTER_API_KEY") || texto.length < MIN_PARA_RESUMIR) return null;
  return await resumirEnCascada(texto, MODELOS());
}

const PRESUPUESTO_RESUMENES_MS = 75_000;   // la función entera tiene 150 s
// El correo espera su resumen hasta una hora desde que se detectó la actuación; mientras
// tanto se reintenta cada 10 minutos. Pasada la hora sale con el texto publicado.
const ESPERA_RESUMEN_MS = 60 * 60_000;

/** Actuaciones que deberían llevar resumen del modelo y no lo tienen. */
export const sinResumen = (acts: ActuacionNueva[]) => acts.filter((a) => !a.resumen?.trim() && textoPublicado(a).length >= MIN_PARA_RESUMIR);
/** ¿Conviene esperar? Sí, si a alguna le falta el resumen y todavía está dentro de la hora. */
export function convieneEsperar(acts: ActuacionNueva[], ahora: number): boolean {
  return sinResumen(acts).some((a) => a.detectado_en !== undefined && ahora - Date.parse(a.detectado_en) < ESPERA_RESUMEN_MS);
}
/** Completa los resúmenes que falten y los guarda en la base. Va de dos en dos, porque los
 *  modelos gratuitos se saturan con facilidad, y da una segunda vuelta a los que fallaron. */
async function completarResumenes(admin: Cliente, acts: ActuacionNueva[]) {
  const faltan = () => acts.filter((a) => !a.resumen && textoPublicado(a).length >= MIN_PARA_RESUMIR).slice(0, 30);
  const porModelo = new Map<string, { actuacion_id: string; resumen: string }[]>();
  const inicio = Date.now();
  for (let vuelta = 0; vuelta < 2; vuelta++) {
    const lote = faltan();
    for (let i = 0; i < lote.length && Date.now() - inicio < PRESUPUESTO_RESUMENES_MS; i += 2) {
      await Promise.all(lote.slice(i, i + 2).map(async (a) => {
        const r = await resumir(a);
        if (!r) return;
        a.resumen = r.resumen;
        porModelo.set(r.modelo, [...(porModelo.get(r.modelo) ?? []), { actuacion_id: a.actuacion_id, resumen: r.resumen }]);
      }));
    }
  }
  for (const [modelo, lote] of porModelo) {
    const { error } = await admin.rpc("robot_guardar_resumenes", { p_resumenes: lote, p_modelo: modelo });
    if (error) console.error("resumen: no se pudieron guardar", error);
  }
}

// ---------------------------------------------------------------------------
// Correo
// ---------------------------------------------------------------------------
const esc = (s: string) => (s ?? "").replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
const MAX_TEXTO_CORREO = 2500;   // caracteres del texto publicado por actuación

function encabezado(p: Pendientes) {
  const expedientes = new Set(p.actuaciones.map((a) => a.expediente_id)).size;
  const partes: string[] = [];
  if (p.actuaciones.length) partes.push(`${p.actuaciones.length} ${p.actuaciones.length === 1 ? "actuación nueva" : "actuaciones nuevas"} en ${expedientes} ${expedientes === 1 ? "expediente" : "expedientes"}`);
  if (p.folios.length) partes.push(`${p.folios.length} ${p.folios.length === 1 ? "folio turnado" : "folios turnados"}`);
  return partes.join(" y ");
}

/** Un solo correo con todo lo nuevo: número de expediente, resumen del robot y texto publicado. */
export interface OpcionesCorreo {
  complemento?: boolean;   // resúmenes de actuaciones que ya se avisaron sin él
  externo?: boolean;       // destinatario sin cuenta (correo dado de alta en un expediente): sin liga a la app
  despacho?: string;       // quién le manda el aviso al destinatario externo
}
export function armarCorreo(p: Pendientes, ahora: Date, appUrl: string, opciones: OpcionesCorreo | boolean = {}): { asunto: string; html: string; texto: string } {
  const { complemento = false, externo = false, despacho = "" } = typeof opciones === "boolean" ? { complemento: opciones } : opciones;
  // El destinatario externo ve el nombre del expediente (decisión del Lic., 20-dic-2026); lo que no lleva es la liga a la app.
  const etiqueta = (a: ActuacionNueva) => (a.nombre_interno ? ` <span style="font-weight:400;color:#5b6676">· ${esc(a.nombre_interno)}</span>` : "");
  const cuando = horaCorrida(ahora);
  // Complemento: resúmenes de actuaciones que ya se avisaron sin él.
  const pendientes = p.actuaciones.length === 1 ? "Resumen pendiente de 1 actuación" : `Resúmenes pendientes de ${p.actuaciones.length} actuaciones`;
  const cuenta = complemento ? `${pendientes} que ya se ${p.actuaciones.length === 1 ? "te avisó" : "te avisaron"}` : encabezado(p);
  const organo = (a: ActuacionNueva) => a.organo.replace(/,?\s+con residencia en\s+/i, ", ");
  const numero = (a: ActuacionNueva) => `${SIGLAS[a.tipo_asunto] ? SIGLAS[a.tipo_asunto] + " " : ""}${a.numero}`;

  const bloque = (a: ActuacionNueva) => {
    const publicado = textoPublicado(a);
    const resumen = a.resumen?.trim() || (publicado.length < MIN_PARA_RESUMIR ? publicado : "");
    const muestraTexto = publicado && publicado !== resumen;
    return `<div style="border:1px solid #e2e5ea;border-radius:8px;padding:14px 16px;margin:0 0 12px">
<div style="font:700 16px Arial,sans-serif;color:#0f2a4a">${esc(numero(a))}${etiqueta(a)}</div>
<div style="font:13px Arial,sans-serif;color:#5b6676;margin:2px 0 10px">${esc(organo(a))} · acuerdo del ${esc(fechaCorta(a.fecha))}</div>
${resumen ? `<div style="font:15px/1.5 Georgia,serif;color:#1b2430"><b style="font:700 12px Arial,sans-serif;color:#0f2a4a;letter-spacing:.04em">RESUMEN</b><br>${esc(resumen)}</div>`
          : `<div style="font:13px Arial,sans-serif;color:#8a5a00">No se pudo generar el resumen; abajo va el texto publicado.</div>`}
${muestraTexto ? `<div style="font:12px/1.5 Arial,sans-serif;color:#5b6676;margin-top:10px;padding-top:10px;border-top:1px solid #eef0f3"><b>Texto publicado en el SISE</b><br>${esc(corto(publicado, MAX_TEXTO_CORREO))}</div>` : ""}
</div>`;
  };
  const bloqueFolio = (f: FolioTurnado) => {
    const destino = [f.organo_nombre, f.numero_expediente && `expediente ${f.numero_expediente}`].filter(Boolean).join(", ");
    const estado = f.en_monitoreo ? "Ya está en monitoreo." : `Falta completar el alta${f.pendiente_de ? ` (${f.pendiente_de})` : ""}.`;
    return `<div style="border:1px solid #e2e5ea;border-radius:8px;padding:14px 16px;margin:0 0 12px">
<div style="font:700 16px Arial,sans-serif;color:#0f2a4a">Folio ${esc(f.folio)} <span style="font-weight:400;color:#5b6676">· ${esc(f.nombre_interno)}</span></div>
<div style="font:15px/1.5 Georgia,serif;color:#1b2430;margin-top:6px">${esc(destino || "Turnado")}. ${esc(estado)}</div></div>`;
  };
  const seccion = (titulo: string, bloques: string[]) => bloques.length
    ? `<h2 style="font:700 13px Arial,sans-serif;color:#0f2a4a;letter-spacing:.06em;text-transform:uppercase;margin:22px 0 10px">${esc(titulo)}</h2>${bloques.join("\n")}` : "";
  const destacadas = p.actuaciones.filter((a) => a.destacada), otras = p.actuaciones.filter((a) => !a.destacada);

  const html = `<!doctype html><html lang="es"><body style="margin:0;background:#f4f5f7">
<div style="max-width:680px;margin:0 auto;padding:24px 16px;background:#ffffff">
<div style="border-top:3px solid #0f2a4a;border-bottom:1px solid #0f2a4a;padding:10px 0;font:700 18px Arial,sans-serif;color:#0f2a4a">Lawgic Amparo <span style="font-weight:400;font-size:13px;color:#5b6676">· revisión del ${esc(cuando)}</span></div>
<p style="font:15px Arial,sans-serif;color:#1b2430;margin:16px 0 0">${esc(cuenta)}</p>
${seccion("Folios turnados", p.folios.map(bloqueFolio))}
${seccion("Sentencias, resoluciones y suspensiones", destacadas.map(bloque))}
${seccion(destacadas.length ? "Otros acuerdos" : "Acuerdos", otras.map(bloque))}
${externo ? `<p style="font:13px Arial,sans-serif;color:#5b6676;margin:22px 0 0">Recibes este aviso porque ${esc(despacho || "el despacho")} registró este correo para los avisos de ${new Set(p.actuaciones.map((a) => a.expediente_id)).size === 1 ? "este expediente" : "estos expedientes"}. Para dejar de recibirlo, pídeselo al despacho.</p>`
           : `<p style="font:14px Arial,sans-serif;margin:22px 0 0"><a href="${esc(appUrl)}" style="color:#0f2a4a">Abrir Lawgic Amparo</a></p>`}
<p style="font:11px/1.5 Arial,sans-serif;color:#8a93a0;margin:18px 0 0;border-top:1px solid #eef0f3;padding-top:10px">El resumen lo redacta un modelo de lenguaje a partir del texto publicado en el SISE y puede contener errores. El texto publicado va debajo de cada resumen; la fuente oficial es el expediente.</p>
</div></body></html>`;

  const linea = (a: ActuacionNueva) => `${numero(a)}${a.nombre_interno ? " · " + a.nombre_interno : ""}\n${organo(a)} · acuerdo del ${fechaCorta(a.fecha)}\n${a.resumen?.trim() || corto(textoPublicado(a), 600)}`;
  const texto = [`Lawgic Amparo · revisión del ${cuando}`, cuenta, "",
    ...p.folios.map((f) => renglonFolio(f).replace(/^• /, "")), ...[...destacadas, ...otras].map(linea), "",
    externo ? `Aviso enviado por ${despacho || "el despacho"} a través de Lawgic Amparo.` : appUrl].join("\n\n").replace(/\n{3,}/g, "\n\n");
  return { asunto: `Lawgic Amparo: ${complemento ? pendientes.toLowerCase() : cuenta} (${cuando})`, html, texto };
}

export async function enviarCorreo(para: { email: string; nombre: string }, c: { asunto: string; html: string; texto: string }): Promise<Envio> {
  const token = Deno.env.get("SENDER_API_TOKEN"), de = Deno.env.get("ALERTAS_FROM_EMAIL");
  if (!token || !de) return { ok: false, error: "Correo sin configurar en la función" };
  try {
    const r = await fetch("https://api.sender.net/v2/message/send", {
      method: "POST",
      headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json", Accept: "application/json" },
      body: JSON.stringify({ from: { email: de, name: "Lawgic Amparo" }, to: { email: para.email, ...(para.nombre ? { name: para.nombre } : {}) }, subject: c.asunto, html: c.html, text: c.texto }),
      signal: AbortSignal.timeout(30_000),
    });
    const j = await r.json().catch(() => ({}));
    if (!r.ok || j?.success === false) return { ok: false, error: `Sender ${r.status}: ${JSON.stringify(j).slice(0, 300)}` };
    return { ok: true, id: `sender:${j?.emailId ?? j?.data?.emailId ?? j?.data?.id ?? j?.id ?? "aceptado"}` };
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
    const ahora = new Date();
    const registrar = (canal: string, e: Envio, acts: ActuacionNueva[], fols: FolioTurnado[]) =>
      admin.rpc("robot_registrar_alertas", {
        p_usuario: p.usuario_id, p_actuaciones: acts.map((a) => a.actuacion_id), p_folios: fols.map((f) => f.folio_id),
        p_canal: canal, p_estado: e.ok ? "enviado" : "fallido", p_id_proveedor: e.id ?? null, p_error: e.error ?? null,
      });
    let entregado = false;

    // 1. Mensaje: WhatsApp y, si no sale, Telegram.
    const mA = p.actuaciones.filter((a) => a.por_mensaje !== false), mF = p.folios.filter((f) => f.por_mensaje !== false);
    if (mA.length + mF.length) {
      const lote = { ...p, actuaciones: mA, folios: mF };
      let salio = false;
      if (canales.includes("whatsapp") && p.whatsapp) {
        const e = await enviarWhatsApp(p.whatsapp, armarMensaje(lote, ahora, appUrl, true));
        await registrar("whatsapp", e, mA, mF);
        salio = e.ok;
        if (!e.ok) console.warn(`alertas: WhatsApp no salió para ${p.usuario_id}: ${e.error}`);
      }
      if (!salio && canales.includes("telegram") && p.telegram_chat_id) {
        const e = await enviarTelegram(p.telegram_chat_id, armarMensaje(lote, ahora, appUrl, false));
        await registrar("telegram", e, mA, mF);
        salio = e.ok;
        if (!e.ok) console.warn(`alertas: Telegram no salió para ${p.usuario_id}: ${e.error}`);
      }
      if (salio) entregado = true;
      else if (canales.some((c) => c === "whatsapp" || c === "telegram")) console.error(`alertas: ${mA.length + mF.length} avisos por mensaje de ${p.usuario_id} quedaron pendientes`);
    }

    // 2. Correo: uno solo, con el resumen de cada actuación. Espera su resumen hasta una hora.
    const cA = p.actuaciones.filter((a) => a.por_correo), cF = p.folios.filter((f) => f.por_correo);
    if (cA.length + cF.length && canales.includes("correo") && p.email) {
      await completarResumenes(admin, cA);
      if (convieneEsperar(cA, Date.now())) {
        console.log(`alertas: el correo de ${p.usuario_id} espera ${sinResumen(cA).length} resumen(es); se reintenta en 10 minutos`);
      } else {
        const e = await enviarCorreo({ email: p.email, nombre: p.nombre }, armarCorreo({ ...p, actuaciones: cA, folios: cF }, ahora, appUrl));
        await admin.rpc("robot_registrar_alertas", {
          p_usuario: p.usuario_id, p_actuaciones: cA.map((a) => a.actuacion_id), p_folios: cF.map((f) => f.folio_id),
          p_canal: "correo", p_estado: e.ok ? "enviado" : "fallido", p_id_proveedor: e.id ?? null, p_error: e.error ?? null,
          p_sin_resumen: sinResumen(cA).map((a) => a.actuacion_id),
        });
        if (e.ok) entregado = true;
        else console.error(`alertas: el correo de ${p.usuario_id} no salió: ${e.error}`);
      }
    }
    if (entregado) avisados++;
  }
  return avisados;
}

/** Correos dados de alta en cada expediente: un correo por destinatario con lo nuevo de sus
 *  expedientes. Misma espera del resumen que el correo del usuario. Devuelve a cuántos se envió. */
export async function enviarAvisosExternos(admin: Cliente): Promise<number> {
  const { data, error } = await admin.rpc("robot_avisos_externos_pendientes");
  if (error) { console.error("avisos externos: no se pudo leer lo pendiente", error); return 0; }
  let enviados = 0;
  for (const p of (data ?? []) as { email: string; despacho: string | null; actuaciones: ActuacionNueva[] }[]) {
    await completarResumenes(admin, p.actuaciones);
    if (convieneEsperar(p.actuaciones, Date.now())) {
      console.log(`avisos externos: un correo espera ${sinResumen(p.actuaciones).length} resumen(es); se reintenta en 10 minutos`);
      continue;
    }
    const correo = armarCorreo({ usuario_id: "", nombre: "", email: p.email, whatsapp: null, telegram_chat_id: null, canales: ["correo"], actuaciones: p.actuaciones, folios: [] },
      new Date(), "", { externo: true, despacho: p.despacho ?? "" });
    const e = await enviarCorreo({ email: p.email, nombre: "" }, correo);
    await admin.rpc("robot_registrar_avisos_externos", {
      p_email: p.email, p_estado: e.ok ? "enviado" : "fallido", p_id_proveedor: e.id ?? null, p_error: e.error ?? null,
      p_items: p.actuaciones.map((a) => ({ expediente_id: a.expediente_id, actuacion_id: a.actuacion_id })),
      p_sin_resumen: sinResumen(p.actuaciones).map((a) => a.actuacion_id),
    });
    if (e.ok) enviados++;
    else console.error(`avisos externos: un correo no salió: ${e.error}`);
  }
  return enviados;
}

/** Complementos: resúmenes que no llegaron a tiempo para su correo. Se piden de nuevo y,
 *  si ya hay alguno, se manda un correo con ellos. Devuelve cuántos resúmenes se entregaron. */
export async function enviarResumenesPendientes(admin: Cliente): Promise<number> {
  const { data, error } = await admin.rpc("robot_resumenes_pendientes");
  if (error) { console.error("resumen: no se pudo leer lo pendiente", error); return 0; }
  const appUrl = Deno.env.get("APP_URL") ?? "https://taller-buholegal-casero.vercel.app";
  let entregados = 0;
  for (const p of (data ?? []) as { usuario_id: string; nombre: string; email: string; actuaciones: ActuacionNueva[] }[]) {
    await completarResumenes(admin, p.actuaciones);
    const listos = p.actuaciones.filter((a) => a.resumen?.trim());
    if (!listos.length || !p.email) continue;
    const correo = armarCorreo({ usuario_id: p.usuario_id, nombre: p.nombre, email: p.email, whatsapp: null, telegram_chat_id: null, canales: ["correo"], actuaciones: listos, folios: [] }, new Date(), appUrl, true);
    const e = await enviarCorreo({ email: p.email, nombre: p.nombre }, correo);
    if (!e.ok) { console.error(`resumen: el complemento de ${p.usuario_id} no salió: ${e.error}`); continue; }
    await admin.rpc("robot_resumen_entregado", { p_usuario: p.usuario_id, p_actuaciones: listos.map((a) => a.actuacion_id) });
    entregados += listos.length;
  }
  return entregados;
}
