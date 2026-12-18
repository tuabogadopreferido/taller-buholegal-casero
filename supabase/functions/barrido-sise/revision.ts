// Lectura de un asunto en el SISE, sin tocar la base de datos.
// La usa la Edge Function y se puede probar sola con Deno.
import { consultarExpediente, fechaISO, SiseBloqueado, sintesis, TIPO_SISE, urlExpediente } from "./sise.ts";

export const SINTESIS_CARGA_INICIAL = 5; // al dar de alta: síntesis completa de los 5 acuerdos más recientes
export const SINTESIS_NUEVAS = 20;       // en cada barrido: síntesis de lo nuevo
export const SINTESIS_RELLENO = 3;       // y de hasta 3 acuerdos viejos que se guardaron sin ella

export interface Pendiente {
  asunto_id: string; organo_id: number; tipo: string; numero: string; huellas: string[]; sin_sintesis: string[];
}
export interface Lectura {
  resultado: "sin_cambios" | "no_localizado" | "error";
  datos: Record<string, unknown> | null;
  actuaciones: Record<string, unknown>[];
  error: string | null;
  bloqueado?: boolean; // el WAF del SISE rechazó la consulta: la fuente está caída, no el expediente
}

export async function leerAsunto(a: Pendiente): Promise<Lectura> {
  const tipo = TIPO_SISE[a.tipo];
  if (!tipo) return { resultado: "error", datos: null, actuaciones: [], error: `El SISE no tiene código conocido para ${a.tipo}` };
  try {
    const d = await consultarExpediente(a.organo_id, a.numero, tipo);
    if (!d.encontrado) {
      return { resultado: "no_localizado", datos: { url: d.url }, actuaciones: [], error: `No aparece en el SISE: ${d.url}` };
    }
    const conocidas = new Set(a.huellas ?? []);
    const primera = conocidas.size === 0;
    const acts = d.acuerdos.map((ac) => ({
      huella: `sise:${ac.params.listaAsuId}:${ac.orden}`,
      orden: ac.orden,
      tipo: "acuerdo",
      fecha: fechaISO(ac.fecha_auto),
      fecha_publicacion: fechaISO(ac.fecha_publicacion),
      titulo: ac.resumen || "Acuerdo",
      cuaderno: ac.cuaderno || null,
      sintesis: null as string | null,
      params: ac.params,
    }));

    const nuevas = acts.filter((x) => !conocidas.has(x.huella)).sort((x, y) => y.orden - x.orden);
    const faltantes = new Set(a.sin_sintesis ?? []);
    const objetivo = [
      ...nuevas.slice(0, primera ? SINTESIS_CARGA_INICIAL : SINTESIS_NUEVAS),
      ...acts.filter((x) => faltantes.has(x.huella)).sort((x, y) => y.orden - x.orden).slice(0, SINTESIS_RELLENO),
    ];
    for (const x of objetivo) {
      try { x.sintesis = await sintesis(x.params); } catch (e) {
        // se queda con el resumen y se completa en otro barrido; si el SISE ya bloquea, no se insiste
        if (e instanceof SiseBloqueado) break;
      }
    }

    const salida: Record<string, unknown>[] = acts.map(({ params: _p, orden: _o, ...x }) => x);
    for (const r of d.resoluciones) {
      salida.push({
        huella: `sise-res:${r.fecha_ingreso}:${r.tema}`.slice(0, 200),
        tipo: "sentencia",
        fecha: fechaISO(r.fecha_ingreso),
        titulo: `Resolución publicada${r.tema ? `: ${r.tema}` : ""}`,
        url: r.archivo,
      });
    }

    const g = (k: string) => {
      const v = d.datos[k] ?? d.datos[k.replace(" ", "  ")];
      return Array.isArray(v) ? v[v.length - 1] : v;
    };
    const datos = {
      neun: d.neun,
      acto_reclamado: g("Actos reclamados específicos") ?? g("Actos reclamados") ?? null,
      fecha_presentacion: fechaISO(g("Fecha presentación") as string),
      url: d.url,
      datos: { ...d.datos, "Órgano": d.organo, "NEUN": d.neun, "OCC": d.occ },
    };
    return { resultado: "sin_cambios", datos, actuaciones: salida.filter((x) => x.fecha), error: null };
  } catch (e) {
    if (e instanceof SiseBloqueado) {
      return { resultado: "error", datos: { url: urlExpediente(a.organo_id, a.numero, tipo) }, actuaciones: [], error: e.message, bloqueado: true };
    }
    return { resultado: "error", datos: { url: urlExpediente(a.organo_id, a.numero, tipo) }, actuaciones: [], error: String(e).slice(0, 500) };
  }
}

