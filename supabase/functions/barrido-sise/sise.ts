// Lector del SISE público del PJF (dgej.cjf.gob.mx), sin captcha ni sesión.
// Es la misma ruta de la skill consulta-sise (scripts/sise.py), llevada a TypeScript:
//   1. vercaptura.aspx  → datos generales, lista de acuerdos y listado de resoluciones
//   2. VerAcuerdo.aspx  → síntesis completa de un acuerdo
// No toca los buscadores con captcha.

const BASE = "https://www.dgej.cjf.gob.mx/siseinternet";
const UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) LawgicAmparo/1.0";

// tipoasunto del SISE, verificados con la skill consulta-sise.
export const TIPO_SISE: Record<string, number> = {
  amparo_indirecto: 1,
  amparo_directo: 10,
  amparo_revision: 11,
  queja: 15,
};

export interface ParamsAcuerdo {
  listaAcOrd: string; listaCatOrg: string; listaNeun: string; listaAsuId: string;
  listaExped: string; listaFAuto: string; listaFPublicacion: string;
}
export interface Acuerdo {
  orden: number; fecha_auto: string; fecha_publicacion: string; cuaderno: string; resumen: string; params: ParamsAcuerdo;
}
export interface Resolucion { asunto: string; fecha_ingreso: string; tema: string; archivo: string | null }
export interface Expediente {
  encontrado: true; url: string; organo: string; neun: string; expediente: string; occ: string;
  datos: Record<string, string | string[]>; acuerdos: Acuerdo[]; resoluciones: Resolucion[];
}

// El filtro de seguridad (WAF) del CJF responde HTTP 200 con una página de ~600 bytes
// titulada «Solicitud HTTP Bloqueada». No es un expediente inexistente: es la fuente caída.
// No se reintenta ni se rodea (cambiar user-agent, etc.): es una política del sitio.
export class SiseBloqueado extends Error {
  constructor(public soporte: string | null) {
    super(`El SISE bloqueó la consulta (filtro de seguridad del CJF${soporte ? `, ID de soporte ${soporte}` : ""})`);
    this.name = "SiseBloqueado";
  }
}
export function detectarBloqueo(html: string): SiseBloqueado | null {
  const t = txt(html);
  if (!/Solicitud HTTP Bloqueada|ACCESO DENEGADO/i.test(t)) return null;
  const id = t.match(/(?:support|soporte)[^0-9]{0,40}(\d{6,})/i)?.[1] ?? t.match(/\b(\d{15,})\b/)?.[1] ?? null;
  return new SiseBloqueado(id);
}

async function get(url: string, intentos = 3): Promise<string> {
  let ultimo: unknown;
  for (let i = 0; i < intentos; i++) {
    try {
      const r = await fetch(url, { headers: { "User-Agent": UA }, signal: AbortSignal.timeout(45_000) });
      if (!r.ok) throw new Error(`HTTP ${r.status}`);
      const h = await r.text();
      const b = detectarBloqueo(h);
      if (b) throw b;
      return h;
    } catch (e) {
      if (e instanceof SiseBloqueado) throw e;
      ultimo = e;
      await new Promise((ok) => setTimeout(ok, 1500 * (i + 1)));
    }
  }
  throw new Error(`El SISE no respondió: ${ultimo}`);
}

const ENT: Record<string, string> = {
  amp: "&", lt: "<", gt: ">", quot: '"', apos: "'", nbsp: " ", aacute: "á", eacute: "é", iacute: "í", oacute: "ó",
  uacute: "ú", Aacute: "Á", Eacute: "É", Iacute: "Í", Oacute: "Ó", Uacute: "Ú", ntilde: "ñ", Ntilde: "Ñ", uuml: "ü",
  Uuml: "Ü", ordm: "º", ordf: "ª", deg: "°", iquest: "¿", iexcl: "¡", laquo: "«", raquo: "»", ndash: "–", mdash: "—",
};
export function decode(s: string): string {
  return s.replace(/&(#x[0-9a-f]+|#\d+|[a-z]+);/gi, (m, e: string) => {
    if (e[0] === "#") return String.fromCodePoint(e[1] === "x" || e[1] === "X" ? parseInt(e.slice(2), 16) : parseInt(e.slice(1), 10));
    return ENT[e] ?? m;
  });
}
export function txt(f: string): string {
  f = f.replace(/<script[\s\S]*?<\/script>|<style[\s\S]*?<\/style>/gi, "");
  return decode(f.replace(/<[^>]+>/g, " ").replace(/\s+/g, " ")).replace(/\s+/g, " ").trim();
}

// "16/10/2026" → "2026-10-16"
export function fechaISO(dmy?: string | null): string | null {
  const m = (dmy ?? "").match(/(\d{1,2})\/(\d{1,2})\/(\d{4})/);
  return m ? `${m[3]}-${m[2].padStart(2, "0")}-${m[1].padStart(2, "0")}` : null;
}

export function urlExpediente(org: number, exp: string, tipo: number): string {
  return `${BASE}/reportes/vercaptura.aspx?tipoasunto=${tipo}&organismo=${org}&expediente=${encodeURIComponent(exp).replace(/%2F/g, "/")}&tipoprocedimiento=0`;
}

export async function consultarExpediente(org: number, exp: string, tipo: number): Promise<Expediente | { encontrado: false; url: string }> {
  const url = urlExpediente(org, exp, tipo);
  const h = await get(url);
  const t = txt(h);
  if (!t.includes("Número de Expediente Asignado")) return { encontrado: false, url };

  const busca = (re: RegExp) => (t.match(re)?.[1] ?? "");
  const neun = busca(/Expediente Único Nacional:\s*(\d+)/);
  if (!/^\d+$/.test(neun)) return { encontrado: false, url };
  const mOrg = h.match(/id="lblNombreOrgano"[^>]*>([\s\S]*?)<\/span>/);

  // Pares etiqueta/valor de los datos generales; la página repite el bloque, se deduplica.
  const campos: Record<string, string[]> = {};
  for (const m of h.matchAll(/<td[^>]*>\s*([^<]{3,90}?)\s*<\/td>\s*<td[^>]*>\s*([^<]{0,200}?)\s*<\/td>/g)) {
    const lab = decode(m[1]).replace(/\s+/g, " ").trim();
    const val = decode(m[2]).replace(/\s+/g, " ").trim();
    if (!val || /^\d+$/.test(lab) || /^\d{2}-\d{2}-\d{4}$/.test(lab)) continue;
    (campos[lab] ??= []);
    if (!campos[lab].includes(val)) campos[lab].push(val);
  }
  const datos: Record<string, string | string[]> = {};
  for (const [k, v] of Object.entries(campos)) datos[k] = v.length === 1 ? v[0] : v;

  // Acuerdos: cada fila de grvAcuerdos trae sus celdas y su DoVerAcuerdo(...)
  const acuerdos: Acuerdo[] = [];
  const i = h.indexOf('id="grvAcuerdos"');
  if (i >= 0) {
    let tabla = h.slice(i);
    tabla = tabla.slice(0, tabla.indexOf("</table>"));
    for (const fila of tabla.matchAll(/<tr>([\s\S]*?)<\/tr>/g)) {
      const f = fila[1];
      const m = f.match(/DoVerAcuerdo\((\d+),(\d+),(\d+),(\d+),&quot;([^&]+)&quot;,&quot;([^&]+)&quot;,&quot;([^&]+)&quot;\)/);
      if (!m) continue;
      const [, org_, orden, neun_, asu, fa, fp, alias] = m;
      const cs = [...f.matchAll(/<td[^>]*>([\s\S]*?)<\/td>/g)].map((c) => txt(c[1]));
      const fAuto = fa.split(" ")[0], fPub = fp.split(" ")[0];
      acuerdos.push({
        orden: Number(orden), fecha_auto: fAuto, fecha_publicacion: fPub,
        cuaderno: cs[2] ?? "", resumen: cs[4] ?? "",
        params: { listaAcOrd: orden, listaCatOrg: org_, listaNeun: neun_, listaAsuId: asu, listaExped: alias, listaFAuto: fAuto, listaFPublicacion: fPub },
      });
    }
  }

  // Resoluciones (sentencias publicadas)
  const resoluciones: Resolucion[] = [];
  const j = h.indexOf("grvReporteSentencias");
  if (j >= 0) {
    const filas = [...h.slice(j).matchAll(/<tr>([\s\S]*?)<\/tr>/g)].slice(1);
    for (const fila of filas) {
      const cs = [...fila[1].matchAll(/<td[^>]*>([\s\S]*?)<\/td>/g)].map((c) => txt(c[1]));
      const a = fila[1].match(/AbrirVentana\('([^']+)'\)/);
      if (cs.length) resoluciones.push({ asunto: cs[0], fecha_ingreso: cs[1] ?? "", tema: cs[2] ?? "", archivo: a ? decode(a[1]) : null });
    }
  }

  return {
    encontrado: true, url, organo: mOrg ? txt(mOrg[1]) : "", neun,
    expediente: busca(/Expediente Asignado:\s*(\S+)/), occ: busca(/Correspondencia Común:\s*(\S+)/),
    datos, acuerdos, resoluciones,
  };
}

export async function sintesis(p: ParamsAcuerdo): Promise<string | null> {
  const qs = Object.entries(p).map(([k, v]) => `${k}=${encodeURIComponent(v).replace(/%2F/g, "/")}`).join("&");
  const t = txt(await get(`${BASE}/Actuaria/VerAcuerdo.aspx?${qs}`));
  const m = t.match(/Síntesis:\s*([\s\S]*)$/);
  const s = (m ? m[1] : "").trim();
  return s || null;
}
