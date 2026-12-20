// Lector de «Consulta tu Folio» del Portal de Servicios en Línea del PJF.
// Es la consulta pública del acuse: con el folio de presentación devuelve la oficina de
// correspondencia y, cuando la demanda ya fue turnada, el órgano y el número de expediente.
// No pide sesión ni captcha (la búsqueda por folio no lleva token; la de «olvidé mi folio» sí,
// y esa no se usa).
import { decode, detectarBloqueo, txt } from "./sise.ts";

const URL_FOLIO = "https://www.serviciosenlinea.pjf.gob.mx/juicioenlinea/juicioenlinea/Presentacion/ConsultaDemanda";
const UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) LawgicAmparo/1.0";

export const RE_FOLIO = /^\d{1,9}\/\d{4}$/;

export interface Folio {
  estado: "turnado" | "en_espera" | "no_encontrado";
  folio: string;
  fecha_registro: string | null;   // ISO con zona -06:00
  occ: string | null;
  boleta_occ: string | null;
  organo: string | null;           // nombre del órgano tal como lo escribe el portal
  tipo_asunto: string | null;      // "Amparo Indirecto"…
  expediente: string | null;       // "123/2026"
  campos: Record<string, string>;  // todo lo que devolvió el portal
  aviso: string | null;            // texto del portal cuando no hay datos
}

// "31/08/2026 06:51:17 PM" (hora del centro) → "2026-08-31T18:51:17-06:00"
export function fechaRegistroISO(s?: string | null): string | null {
  const m = (s ?? "").match(/(\d{1,2})\/(\d{1,2})\/(\d{4})\s+(\d{1,2}):(\d{2})(?::(\d{2}))?\s*([AP])\.?\s*M\.?/i);
  if (!m) return null;
  let h = Number(m[4]) % 12;
  if (m[7].toUpperCase() === "P") h += 12;
  const p = (n: string | number) => String(n).padStart(2, "0");
  return `${m[3]}-${p(m[2])}-${p(m[1])}T${p(h)}:${m[5]}:${m[6] ?? "00"}-06:00`;
}

export function leerRespuesta(folio: string, html: string): Folio {
  const base: Folio = { estado: "no_encontrado", folio, fecha_registro: null, occ: null, boleta_occ: null, organo: null, tipo_asunto: null, expediente: null, campos: {}, aviso: null };
  const crudo = html.replace(/^\uFEFF/, "").trim();
  if (crudo.startsWith("@@")) return { ...base, aviso: decode(crudo.slice(2)).trim() };

  // Cada dato viene como <label class="…control-label…">Etiqueta:</label> … <label>valor</label>
  const campos: Record<string, string> = {};
  for (const m of crudo.matchAll(/<label[^>]*control-label[^>]*>([\s\S]*?)<\/label>[\s\S]*?<label[^>]*>([\s\S]*?)<\/label>/g)) {
    const k = txt(m[1]).replace(/:$/, "").trim();
    const v = txt(m[2]);
    if (k) campos[k] = v;
  }
  if (!Object.keys(campos).length) return { ...base, aviso: txt(crudo).slice(0, 200) || "El portal no devolvió datos" };

  const g = (re: RegExp) => { const k = Object.keys(campos).find((x) => re.test(x)); return k && campos[k] ? campos[k] : null; };
  const organo = g(/rgano Jurisdiccional/i);
  const exp = (g(/N[uú]mero de Expediente/i) ?? "").match(/\d{1,6}\/\d{4}/)?.[0] ?? null;
  return {
    estado: organo && exp ? "turnado" : "en_espera",
    folio, fecha_registro: fechaRegistroISO(g(/Fecha y Hora de Registro/i)),
    occ: g(/Oficina de Correspondencia/i), boleta_occ: g(/Boleta/i),
    organo, tipo_asunto: g(/Tipo de Asunto/i), expediente: exp, campos, aviso: null,
  };
}

export async function consultarFolio(folio: string): Promise<Folio> {
  folio = folio.trim();
  if (!RE_FOLIO.test(folio)) throw new Error("El folio debe tener la forma 10000001/2026");
  const url = `${URL_FOLIO}?numFolio=${encodeURIComponent(folio).replace(/%2F/g, "/")}`;
  let ultimo: unknown;
  for (let i = 0; i < 3; i++) {
    try {
      const r = await fetch(url, { headers: { "User-Agent": UA, "X-Requested-With": "XMLHttpRequest" }, signal: AbortSignal.timeout(30_000) });
      if (!r.ok) throw new Error(`HTTP ${r.status}`);
      const h = await r.text();
      const b = detectarBloqueo(h);
      if (b) throw b;
      return leerRespuesta(folio, h);
    } catch (e) {
      if ((e as Error).name === "SiseBloqueado") throw e;
      ultimo = e;
      await new Promise((ok) => setTimeout(ok, 1500 * (i + 1)));
    }
  }
  throw new Error(`El portal del PJF no respondió: ${ultimo}`);
}
