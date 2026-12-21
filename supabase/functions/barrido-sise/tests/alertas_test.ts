// deno test supabase/functions/barrido-sise/tests/
import { assert, assertEquals } from "jsr:@std/assert@1";
import { armarMensaje, fechaCorta, horaCorrida, type Pendientes, ultimoEntrante } from "../alertas.ts";

const act = (n: number, destacada = false, exp = "e1") => ({
  actuacion_id: `a${n}`, expediente_id: exp, nombre_interno: "Cliente · amparo laboral", numero: "124/2026",
  tipo_asunto: "amparo_indirecto", organo: "Juzg. Séptimo Distrito Trabajo, Zapopan", fecha: "2026-12-16",
  titulo: destacada ? "La Justicia de la Unión ampara y protege" : `Acuerdo de trámite número ${n}`, destacada,
});
const base: Pendientes = { usuario_id: "u", nombre: "Ana", whatsapp: "+520000000001", telegram_chat_id: "1", canales: ["whatsapp"], actuaciones: [], folios: [] };
const AHORA = new Date("2026-12-21T01:00:30Z");   // 20-dic 19:00 en UTC-6

Deno.test("fechas en UTC-6 y en formato corto", () => {
  assertEquals(horaCorrida(AHORA), "20-dic 19:00");
  assertEquals(horaCorrida(new Date("2026-01-01T05:59:00Z")), "31-dic 23:59");
  assertEquals(fechaCorta("2026-12-16"), "16-dic");
});

Deno.test("mensaje: la sentencia va antes que los acuerdos y cuenta expedientes", () => {
  const m = armarMensaje({ ...base, actuaciones: [act(1, true), act(2), act(3, false, "e2")] }, AHORA, "https://app.test");
  const l = m.split("\n");
  assertEquals(l[0], "*Lawgic Amparo* · 20-dic 19:00");
  assertEquals(l[1], "3 actuaciones nuevas en 2 expedientes");
  assert(m.indexOf("*Sentencias, resoluciones y suspensiones*") < m.indexOf("*Otros acuerdos*"));
  assert(m.includes("• AI 124/2026 · Cliente · amparo laboral (Juzg. Séptimo Distrito Trabajo, Zapopan)\n  16-dic: La Justicia de la Unión ampara y protege"));
  assertEquals(l.at(-1), "https://app.test");
});

Deno.test("mensaje: folio turnado, singular y sin marcado para Telegram", () => {
  const folio = { folio_id: "f", folio: "10000003/2026", nombre_interno: "Demanda nueva", organo_nombre: "Juzgado Primero de Distrito en el Estado de Hidalgo",
    tipo_asunto_pjf: "Amparo Indirecto", numero_expediente: "77/2026", en_monitoreo: true, pendiente_de: null };
  const m = armarMensaje({ ...base, actuaciones: [act(1)], folios: [folio] }, AHORA, "https://app.test", false);
  assert(!m.includes("*"));
  assert(m.includes("1 actuación nueva en 1 expediente y 1 folio turnado"));
  assert(m.includes("• Folio 10000003/2026 · Demanda nueva\n  Juzgado Primero de Distrito en el Estado de Hidalgo, expediente 77/2026. Ya está en monitoreo."));
  assert(m.indexOf("Folios turnados") < m.indexOf("Acuerdos"));
  const falta = armarMensaje({ ...base, folios: [{ ...folio, en_monitoreo: false, pendiente_de: "el órgano no está en el catálogo" }] }, AHORA, "x");
  assert(falta.includes("Falta completar el alta (el órgano no está en el catálogo)."));
});

Deno.test("mensaje: se corta por cantidad o por tamaño, avisa cuántos faltan y cabe en WhatsApp", () => {
  const muchas = Array.from({ length: 45 }, (_, i) => ({ ...act(i), titulo: "x".repeat(400) }));
  const m = armarMensaje({ ...base, actuaciones: muchas }, AHORA, "https://app.test");
  const puestos = m.split("\n").filter((x) => x.startsWith("• ")).length;
  assert(puestos >= 10 && puestos < 20, `puso ${puestos}`);          // con títulos largos manda el tamaño
  assert(m.includes(`Hay ${45 - puestos} más en la app.`));
  assert(m.length <= 4096, `mide ${m.length}`);
  const cortas = armarMensaje({ ...base, actuaciones: Array.from({ length: 45 }, (_, i) => act(i)) }, AHORA, "https://app.test");
  assertEquals(cortas.split("\n").filter((x) => x.startsWith("• ")).length, 20);   // con títulos cortos manda la cantidad
  assert(cortas.includes("Hay 25 más en la app."));
});

Deno.test("ventana de WhatsApp: toma el entrante más reciente del número, con o sin signos", () => {
  const msgs = [{ from: "520000000002", timestamp: "900" }, { from: "520000000001", timestamp: "500" }, { from: "520000000001", timestamp: "700" }];
  assertEquals(ultimoEntrante(msgs, "+52 000 000 0001"), 700);
  assertEquals(ultimoEntrante(msgs, "+520000000009"), 0);
});

import { armarCorreo, textoPublicado } from "../alertas.ts";

Deno.test("correo: un solo correo con número de expediente, resumen del robot y texto publicado", () => {
  const larga = "Visto el estado procesal de los autos, se tiene por rendido el informe justificado de la autoridad responsable y se da vista a la parte quejosa por el plazo de tres días para que manifieste lo que a su interés convenga. ".repeat(2);
  const conResumen = { ...act(1, true), sintesis: larga, resumen: "El juzgado tuvo por rendido el informe y dio vista por tres días." };
  const corta = { ...act(2), titulo: "AUDIENCIA CELEBRADA.", sintesis: null, resumen: null };
  const sinResumen = { ...act(3, false, "e2"), sintesis: larga + " <b>&", resumen: null };
  const c = armarCorreo({ ...base, actuaciones: [conResumen, corta, sinResumen] }, AHORA, "https://app.test");
  assertEquals(c.asunto, "Lawgic Amparo: 3 actuaciones nuevas en 2 expedientes (20-dic 19:00)");
  assertEquals(c.html.split("AI 124/2026").length - 1, 3);                       // un bloque por actuación
  assert(c.html.includes("El juzgado tuvo por rendido el informe y dio vista por tres días."));
  assert(c.html.includes("Texto publicado en el SISE"));
  assert(c.html.indexOf("Sentencias, resoluciones y suspensiones") < c.html.indexOf("Otros acuerdos"));
  // Un texto corto es su propio resumen y no se repite debajo.
  assertEquals(c.html.split("AUDIENCIA CELEBRADA.").length - 1, 1);
  // Sin resumen del modelo se dice, y el texto publicado va escapado.
  assert(c.html.includes("No se pudo generar el resumen"));
  assert(c.html.includes("&lt;b&gt;&amp;") && !c.html.includes("<b>&"));
  assert(c.texto.includes("AI 124/2026 · Cliente · amparo laboral") && c.texto.endsWith("https://app.test"));
  assertEquals(textoPublicado(corta), "AUDIENCIA CELEBRADA.");
});

import { resumirEnCascada } from "../alertas.ts";

Deno.test("resumen en cascada: si falla un modelo sigue el siguiente, y dice cuál respondió", async () => {
  const llamados: string[] = [];
  const pedir = (falla: string[]) => (modelo: string, _t: string) => {
    llamados.push(modelo);
    return falla.includes(modelo) ? Promise.reject(new Error("429: saturado")) : Promise.resolve(`resumen de ${modelo}`);
  };
  assertEquals(await resumirEnCascada("texto", ["a", "b", "c"], pedir([])), { resumen: "resumen de a", modelo: "a" });
  assertEquals(llamados, ["a"]);                                   // el primero bastó: no se llama a los demás
  llamados.length = 0;
  assertEquals(await resumirEnCascada("texto", ["a", "b", "c"], pedir(["a", "b"])), { resumen: "resumen de c", modelo: "c" });
  assertEquals(llamados, ["a", "b", "c"]);
  assertEquals(await resumirEnCascada("texto", ["a", "b", "c"], pedir(["a", "b", "c"])), null);
});

import { convieneEsperar, sinResumen } from "../alertas.ts";

Deno.test("el correo espera su resumen hasta una hora, y después sale sin él", () => {
  const larga = "x".repeat(300), t0 = Date.parse("2026-12-21T01:00:00Z");
  const hace = (min: number) => new Date(t0 - min * 60_000).toISOString();
  const falta = { ...act(1), sintesis: larga, resumen: null, detectado_en: hace(5) };
  const lista = { ...act(2), sintesis: larga, resumen: "Listo.", detectado_en: hace(5) };
  const corta = { ...act(3), titulo: "AUDIENCIA CELEBRADA.", sintesis: null, resumen: null, detectado_en: hace(5) };
  assertEquals(sinResumen([falta, lista, corta]).map((a) => a.actuacion_id), ["a1"]);   // el texto corto no cuenta
  assertEquals(convieneEsperar([falta, lista, corta], t0), true);
  assertEquals(convieneEsperar([lista, corta], t0), false);                              // nada que esperar
  assertEquals(convieneEsperar([{ ...falta, detectado_en: hace(61) }], t0), false);      // pasó la hora: sale sin resumen
  assertEquals(convieneEsperar([{ ...falta, detectado_en: hace(61) }, { ...falta, actuacion_id: "a9", detectado_en: hace(20) }], t0), true);
});

Deno.test("correo de complemento: dice que son resúmenes de actuaciones ya avisadas", () => {
  const c = armarCorreo({ ...base, actuaciones: [{ ...act(1), sintesis: "y".repeat(300), resumen: "El juzgado admitió la demanda." }] }, AHORA, "https://app.test", true);
  assertEquals(c.asunto, "Lawgic Amparo: resumen pendiente de 1 actuación (20-dic 19:00)");
  assert(c.html.includes("Resumen pendiente de 1 actuación que ya se te avisó") && c.html.includes("El juzgado admitió la demanda."));
});

Deno.test("correo a un destinatario del expediente: sin nombre interno ni liga a la app, y dice quién lo manda", () => {
  const a = { ...act(1), nombre_interno: "", sintesis: "z".repeat(300), resumen: "El juzgado admitió la demanda." };
  const c = armarCorreo({ ...base, actuaciones: [a] }, AHORA, "", { externo: true, despacho: "Despacho A" });
  assert(c.html.includes("AI 124/2026") && c.html.includes("El juzgado admitió la demanda."));
  assert(!c.html.includes("Abrir Lawgic Amparo") && !c.html.includes("Cliente · amparo laboral"));
  assert(c.html.includes("Recibes este aviso porque Despacho A registró este correo para los avisos de este expediente."));
  assert(c.texto.includes("Aviso enviado por Despacho A a través de Lawgic Amparo."));
  // Aunque llegara un nombre interno, a un externo no se le muestra.
  const conNombre = armarCorreo({ ...base, actuaciones: [{ ...a, nombre_interno: "Estrategia interna" }] }, AHORA, "", { externo: true });
  assert(!conNombre.html.includes("Estrategia interna") && !conNombre.texto.includes("Estrategia interna"));
});
