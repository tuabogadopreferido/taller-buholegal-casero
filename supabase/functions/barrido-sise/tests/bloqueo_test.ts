// Prueba del bloqueo del WAF del SISE: deno test supabase/functions/barrido-sise/tests/
// La página imita la que el CJF devolvió el 12-nov-2026 (HTTP 200, ~600 bytes).
import { assert, assertEquals } from "jsr:@std/assert@1";
import { detectarBloqueo, SiseBloqueado } from "../sise.ts";
import { leerAsunto } from "../revision.ts";

const WAF = `<html><head><title>Solicitud HTTP Bloqueada</title></head><body>
<h1>¡ACCESO DENEGADO!</h1><p>La solicitud NO CUMPLE con las políticas de seguridad.</p>
<p>Your support ID is: 14736523119876543210</p></body></html>`;

Deno.test("detecta la página del WAF y extrae el ID de soporte", () => {
  const b = detectarBloqueo(WAF);
  assert(b instanceof SiseBloqueado);
  assertEquals(b!.soporte, "14736523119876543210");
});

Deno.test("una página normal del SISE no es bloqueo", () => {
  assertEquals(detectarBloqueo("<span>Número de Expediente Asignado: 1132/2026</span>"), null);
});

Deno.test("leerAsunto reporta error con bloqueado=true, no no_localizado, y no reintenta", async () => {
  const original = globalThis.fetch;
  let llamadas = 0;
  globalThis.fetch = (() => { llamadas++; return Promise.resolve(new Response(WAF, { status: 200 })); }) as typeof fetch;
  try {
    const l = await leerAsunto({ asunto_id: "x", organo_id: 5747, tipo: "amparo_indirecto", numero: "1132/2026", huellas: [], sin_sintesis: [] });
    assertEquals(l.resultado, "error");
    assertEquals(l.bloqueado, true);
    assert(l.error?.includes("bloqueó"));
    assertEquals(llamadas, 1);
  } finally { globalThis.fetch = original; }
});
