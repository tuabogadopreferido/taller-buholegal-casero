// deno test --allow-read supabase/functions/barrido-sise/tests/
import { assertEquals } from "jsr:@std/assert@1";
import { fechaRegistroISO, leerRespuesta } from "../folio.ts";

const fixture = await Deno.readTextFile(new URL("./fixtures/folio_turnado.html", import.meta.url));

Deno.test("folio turnado: órgano, tipo, expediente y fecha", () => {
  const f = leerRespuesta("10000001/2026", fixture);
  assertEquals(f.estado, "turnado");
  assertEquals(f.organo, "Juzgado Séptimo de Distrito en Materia de Trabajo en el Estado de Jalisco, con residencia en Zapopan");
  assertEquals(f.tipo_asunto, "Amparo Indirecto");
  assertEquals(f.expediente, "123/2026");
  assertEquals(f.fecha_registro, "2026-08-31T18:51:17-06:00");
  assertEquals(f.boleta_occ, "20260000000000000 000");
});

Deno.test("folio sin turno: hay registro pero no órgano ni expediente", () => {
  const sinTurno = fixture
    .replace(/<div class="form-group">\s*<label[^>]*>Órgano Jurisdiccional:[\s\S]*?<\/div>\s*<\/div>/, "")
    .replace(/123\/2026/, "");
  const f = leerRespuesta("10000001/2026", sinTurno);
  assertEquals(f.estado, "en_espera");
  assertEquals(f.expediente, null);
  assertEquals(f.occ?.startsWith("Oficina de Correspondencia Común"), true);
});

Deno.test("folio inexistente: aviso del portal", () => {
  const f = leerRespuesta("99999999/2026", "@@No se encontró el folio.");
  assertEquals(f.estado, "no_encontrado");
  assertEquals(f.aviso, "No se encontró el folio.");
});

Deno.test("hora de la mañana y mediodía", () => {
  assertEquals(fechaRegistroISO("01/02/2026 12:05:00 AM"), "2026-02-01T00:05:00-06:00");
  assertEquals(fechaRegistroISO("01/02/2026 12:05:00 PM"), "2026-02-01T12:05:00-06:00");
});
