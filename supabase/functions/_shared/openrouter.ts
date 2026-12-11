// Conexión de Lawgic Amparo con OpenRouter, con cascada de modelos.
// Pide la respuesta al primer modelo; si falla (error, límite de uso, tiempo agotado
// o respuesta vacía), pasa al siguiente, y así hasta agotar la lista.
//
// Variables de entorno:
//   OPENROUTER_API_KEY   la llave (secreto de Supabase; en local, el archivo .env)
//   OPENROUTER_MODELOS   opcional: lista separada por comas que reemplaza la cascada de abajo

// Cascada por omisión: modelos gratuitos que respondieron en la prueba del 10-dic-2026.
// El cuarto es de otro proveedor, por si el servicio gratuito de Nvidia se cae.
export const MODELOS_POR_OMISION = [
  "meta/muse-ember-1.1:free",                 // 1º: modelo elegido por el Lic.
  "nvidia/nemotron-3-ultra-550b-a55b:free",   // 2º: respaldo
  "nvidia/nemotron-3.5-super-vl:free",        // 3º
  "google/gemma-4-31b-it:free",               // 4º: respaldo de otro proveedor
];

export interface Mensaje { role: "system" | "user" | "assistant"; content: string }
export interface Opciones {
  modelos?: string[];
  maxTokens?: number;
  temperatura?: number;
  json?: boolean;          // pide una respuesta en JSON
  timeoutMs?: number;      // por modelo
}
export interface Intento { modelo: string; ok: boolean; ms: number; error?: string }
export interface Respuesta { texto: string; modelo: string; intentos: Intento[] }

function env(k: string): string | undefined {
  // deno-lint-ignore no-explicit-any
  return (globalThis as any).Deno?.env.get(k);
}

export function cascada(): string[] {
  const propia = (env("OPENROUTER_MODELOS") ?? "").split(",").map((s) => s.trim()).filter(Boolean);
  return propia.length ? propia : MODELOS_POR_OMISION;
}

export async function completar(mensajes: Mensaje[], o: Opciones = {}): Promise<Respuesta> {
  const llave = env("OPENROUTER_API_KEY");
  if (!llave) throw new Error("Falta OPENROUTER_API_KEY");
  const modelos = o.modelos ?? cascada();
  const intentos: Intento[] = [];

  for (const modelo of modelos) {
    const t0 = Date.now();
    try {
      const r = await fetch("https://openrouter.ai/api/v1/chat/completions", {
        method: "POST",
        headers: {
          "Authorization": `Bearer ${llave}`,
          "Content-Type": "application/json",
          "HTTP-Referer": "https://taller-buholegal-casero.vercel.app",
          "X-Title": "Lawgic Amparo",
        },
        body: JSON.stringify({
          model: modelo,
          messages: mensajes,
          max_tokens: o.maxTokens ?? 1200,
          temperature: o.temperatura ?? 0.2,
          reasoning: { effort: "low" },   // los modelos que razonan no gastan todo el límite en pensar
          ...(o.json ? { response_format: { type: "json_object" } } : {}),
        }),
        signal: AbortSignal.timeout(o.timeoutMs ?? 60_000),
      });
      const cuerpo = await r.json().catch(() => ({}));
      if (!r.ok || cuerpo.error) {
        throw new Error(`HTTP ${r.status}: ${cuerpo.error?.message ?? "sin detalle"}`);
      }
      const texto = (cuerpo.choices?.[0]?.message?.content ?? "").trim();
      if (!texto) throw new Error("respuesta vacía");
      intentos.push({ modelo, ok: true, ms: Date.now() - t0 });
      return { texto, modelo: cuerpo.model ?? modelo, intentos };
    } catch (e) {
      intentos.push({ modelo, ok: false, ms: Date.now() - t0, error: String(e).slice(0, 300) });
    }
  }
  const detalle = intentos.map((i) => `${i.modelo}: ${i.error}`).join(" | ");
  throw new Error(`Ningún modelo de la cascada respondió. ${detalle}`);
}
