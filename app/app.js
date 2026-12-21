// Lawgic Amparo · aplicación (Supabase Auth + base de datos con reglas por fila)
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const { SUPABASE_URL, SUPABASE_KEY } = window.LAWGIC_CONFIG || {};
const sb = SUPABASE_URL && SUPABASE_KEY ? createClient(SUPABASE_URL, SUPABASE_KEY) : null;
const $ = (s, r = document) => r.querySelector(s);
const $$ = (s, r = document) => [...r.querySelectorAll(s)];
const TZ = "America/Mexico_City";

const estado = { usuario: null, perfil: null, despachos: [], despacho: null, expedientes: [], folios: [], organos: null, ruta: "expedientes", detalle: null, filtro: "" };

// ---------- utilidades ----------
const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const MESES = ["ene", "feb", "mar", "abr", "may", "jun", "jul", "ago", "sep", "oct", "nov", "dic"];
function fecha(iso) { // "2026-10-16" → "16 oct 2026" (sin conversión de zona: es una fecha del calendario)
  if (!iso) return "—";
  const [a, m, d] = iso.slice(0, 10).split("-");
  return `${Number(d)} ${MESES[Number(m) - 1]} ${a}`;
}
function fechaHora(ts) { // marca de tiempo → hora del centro de México (UTC-6)
  if (!ts) return "—";
  return new Date(ts).toLocaleString("es-MX", { timeZone: TZ, day: "numeric", month: "short", year: "numeric", hour: "2-digit", minute: "2-digit" }) + " (UTC-6)";
}
function iniciales(s) { return (s || "?").split(/\s+/).filter(Boolean).slice(0, 2).map((p) => p[0]).join("").toUpperCase(); }
function toast(t) { const el = $("#toast"); el.textContent = t; el.classList.remove("hidden"); clearTimeout(toast.t); toast.t = setTimeout(() => el.classList.add("hidden"), 4200); }
function logos() { const tpl = $("#logo").innerHTML; $$("[data-logo]").forEach((el) => (el.innerHTML = tpl)); }
const TIPOS = { amparo_indirecto: "Amparo indirecto", amparo_directo: "Amparo directo", amparo_revision: "Amparo en revisión", queja: "Queja" };
const ORGANO_POR_TIPO = { amparo_indirecto: ["juzgado_distrito"], amparo_directo: ["tribunal_colegiado"], amparo_revision: ["tribunal_colegiado"], queja: ["tribunal_colegiado"] };
const CLASES = {
  sentencia: ["Sentencia", "p-violet"], suspension_provisional: ["Suspensión provisional", "p-amber"], suspension_definitiva: ["Suspensión definitiva", "p-amber"],
  admision: ["Admisión", "p-green"], prevencion: ["Prevención", "p-red"], desechamiento: ["Desechamiento", "p-red"], requerimiento: ["Requerimiento", "p-red"],
  diferimiento: ["Diferimiento", "p-amber"], audiencia: ["Audiencia", "p-blue"], recurso: ["Recurso", "p-violet"], ejecutoria: ["Ejecutoria", "p-violet"],
  cumplimiento: ["Cumplimiento", "p-blue"], informe_previo: ["Informe previo", "p-gray"], informe_justificado: ["Informe justificado", "p-gray"],
  alegatos: ["Alegatos", "p-gray"], tramite: ["Trámite", "p-gray"], otro: ["Trámite", "p-gray"],
};
const pillClase = (c) => { const [t, k] = CLASES[c] || CLASES.otro; return `<span class="pill ${k}">${t}</span>`; };

// ---------- acceso ----------
let modoAcceso = "entrar";
function pintarAcceso(msg, tipo = "err") {
  $("#acc-msg").innerHTML = msg ? `<div class="msg ${tipo}">${esc(msg)}</div>` : "";
}
$$(".tabs button").forEach((b) => b.addEventListener("click", () => {
  modoAcceso = b.dataset.tab;
  $$(".tabs button").forEach((x) => x.classList.toggle("on", x === b));
  const crear = modoAcceso === "crear";
  $("#solo-crear").classList.toggle("hidden", !crear);
  $("#acc-titulo").textContent = crear ? "Crea tu cuenta" : "Inicia sesión";
  $("#acc-sub").textContent = crear ? "Tu cuenta crea tu propio despacho. Después podrás invitar a tu equipo." : "Entra con tu correo y tu contraseña.";
  $("#acc-btn").textContent = crear ? "Crear cuenta" : "Entrar";
  $("[name=password]").autocomplete = crear ? "new-password" : "current-password";
  pintarAcceso("");
}));
$("#f-acceso").addEventListener("submit", async (e) => {
  e.preventDefault();
  const f = new FormData(e.target);
  const btn = $("#acc-btn"); btn.disabled = true;
  try {
    if (modoAcceso === "crear") {
      const { data, error } = await sb.auth.signUp({
        email: f.get("email"), password: f.get("password"),
        options: { data: { nombre: f.get("nombre"), despacho: f.get("despacho") }, emailRedirectTo: location.origin },
      });
      if (error) throw error;
      if (!data.session) pintarAcceso("Te enviamos un correo para confirmar tu cuenta. Abre el enlace y después inicia sesión.", "ok");
    } else {
      const { error } = await sb.auth.signInWithPassword({ email: f.get("email"), password: f.get("password") });
      if (error) throw error;
    }
  } catch (err) {
    const m = err.message || String(err);
    pintarAcceso(/Invalid login/i.test(m) ? "Correo o contraseña incorrectos." : /not confirmed/i.test(m) ? "Falta confirmar tu correo: revisa tu bandeja." : m);
  } finally { btn.disabled = false; }
});
$("#salir").addEventListener("click", () => sb.auth.signOut());

// ---------- carga ----------
async function entrar(usuario) {
  estado.usuario = usuario;
  $("#acceso").classList.add("hidden"); $("#app").classList.remove("hidden");
  const [{ data: perfil }, { data: membresias, error }] = await Promise.all([
    sb.from("usuarios").select("nombre,email").eq("id", usuario.id).maybeSingle(),
    sb.from("membresias").select("rol, alcance, despacho:despachos(id,nombre)").eq("usuario_id", usuario.id).eq("estado", "activo"),
  ]);
  if (error) { toast(error.message); return; }
  estado.perfil = perfil || { nombre: usuario.email, email: usuario.email };
  estado.despachos = (membresias || []).map((m) => ({ ...m.despacho, rol: m.rol }));
  const guardado = localStorage.getItem("lawgic.despacho");
  estado.despacho = estado.despachos.find((d) => d.id === guardado) || estado.despachos[0] || null;
  $("#u-nombre").textContent = estado.perfil.nombre; $("#u-email").textContent = estado.perfil.email;
  $("#u-av").textContent = iniciales(estado.perfil.nombre);
  $("#ws-sel").innerHTML = estado.despachos.map((d) => `<option value="${d.id}">${esc(d.nombre)}</option>`).join("");
  if (estado.despacho) $("#ws-sel").value = estado.despacho.id;
  pintarDespacho();
  await Promise.all([cargarExpedientes(), cargarFolios()]);
  ir(location.hash.slice(1) || "expedientes");
}
function pintarDespacho() {
  const d = estado.despacho;
  $("#ws-av").textContent = iniciales(d?.nombre || "D");
  $("#ws-rol").textContent = d ? { administrador: "Administrador", abogado: "Abogado", consulta: "Consulta" }[d.rol] : "Sin despacho";
  $("#btn-alta").classList.toggle("hidden", !d || d.rol === "consulta");
}
$("#ws-sel").addEventListener("change", async (e) => {
  estado.despacho = estado.despachos.find((d) => d.id === e.target.value);
  localStorage.setItem("lawgic.despacho", estado.despacho.id);
  pintarDespacho(); await Promise.all([cargarExpedientes(), cargarFolios()]); ir("expedientes");
});
async function cargarExpedientes() {
  if (!estado.despacho) { estado.expedientes = []; return; }
  const { data, error } = await sb.from("v_expedientes").select("*").eq("despacho_id", estado.despacho.id).order("ultima_actuacion_fecha", { ascending: false, nullsFirst: true });
  if (error) { toast(error.message); return; }
  estado.expedientes = data || [];
  const nov = estado.expedientes.reduce((n, e) => n + Number(e.novedades || 0), 0);
  $("#nav-total").textContent = estado.expedientes.length;
  $("#nav-nov").textContent = nov; $("#nav-nov").classList.toggle("hidden", !nov);
  const ult = estado.expedientes.map((e) => e.ultima_revision_en).filter(Boolean).sort().pop();
  $("#robot-ult").textContent = ult ? `Última revisión: ${fechaHora(ult)}` : "Aún no hay revisiones.";
}

async function cargarFolios() {
  if (!estado.despacho) { estado.folios = []; return; }
  const { data, error } = await sb.from("folios").select("*").eq("despacho_id", estado.despacho.id).is("archivado_en", null).order("creado_en", { ascending: false });
  // Si la base aún no tiene la tabla (migración sin aplicar), la sección queda vacía sin estorbar.
  estado.folios = error ? [] : data || [];
  estado.foliosError = error ? error.message : null;
  const n = estado.folios.filter((f) => f.estado !== "turnado" || !f.visto_en).length;
  $("#nav-fol").textContent = n; $("#nav-fol").classList.toggle("hidden", !n);
}
const foliosPorAvisar = () => estado.folios.filter((f) => f.estado === "turnado" && !f.visto_en);

// ---------- rutas ----------
function ir(ruta) {
  const [base, id] = ruta.split("/");
  estado.ruta = base;
  $$(".nav a").forEach((a) => a.classList.toggle("on", a.dataset.ruta === base || (base === "exp" && a.dataset.ruta === "expedientes")));
  if (location.hash.slice(1) !== ruta) history.replaceState(null, "", "#" + ruta);
  if (base === "exp" && id) return verExpediente(id);
  if (base === "novedades") return verNovedades();
  if (base === "folios") return verFolios();
  return verExpedientes();
}
$$(".nav a").forEach((a) => a.addEventListener("click", () => ir(a.dataset.ruta)));
window.addEventListener("hashchange", () => estado.usuario && ir(location.hash.slice(1) || "expedientes"));
$("#buscar").addEventListener("input", (e) => { estado.filtro = e.target.value.toLowerCase(); if (estado.ruta !== "expedientes") ir("expedientes"); else verExpedientes(); });

// ---------- lista ----------
function estadoExp(e) {
  if (!e.ultima_revision_en) return `<span class="pill p-blue"><i></i>En espera de la primera revisión</span>`;
  if (e.localizado === false) return `<span class="pill p-red"><i></i>No localizado en el SISE</span>`;
  if (e.ultimo_resultado === "error") return `<span class="pill p-amber"><i></i>El SISE no respondió</span>`;
  if (!e.monitoreo_activo) return `<span class="pill p-gray"><i></i>Monitoreo en pausa</span>`;
  return Number(e.novedades) ? `<span class="pill p-blue"><i></i>${e.novedades} nuevo${e.novedades > 1 ? "s" : ""}</span>` : `<span class="pill p-green"><i></i>Al día</span>`;
}
function verExpedientes() {
  const lista = estado.expedientes.filter((e) => !estado.filtro ||
    [e.numero, e.organo, e.nombre_interno, e.acto_reclamado, e.quejosos, e.neun].join(" ").toLowerCase().includes(estado.filtro));
  const nov = estado.expedientes.filter((e) => Number(e.novedades)).length;
  const total = estado.expedientes.reduce((n, e) => n + Number(e.total_actuaciones || 0), 0);
  $("#vista").innerHTML = `
  <div class="page">
    <div class="page-head"><div><div class="eyebrow">${esc(estado.despacho?.nombre || "")}</div><h1>Expedientes</h1>
      <p>Cada expediente se revisa en el SISE dos veces al día: entre 10:00 y 11:00, y entre 19:00 y 20:00. Lo nuevo aparece marcado hasta que lo abres.</p></div></div>
    ${foliosPorAvisar().map((f) => `<div class="msg ok" style="cursor:pointer" data-folio-aviso="${f.id}"><b>El folio ${esc(f.folio)} ya fue turnado:</b> expediente ${esc(f.numero_expediente || "")} · ${esc(f.organo_nombre || "")}. ${f.expediente_id ? "Ya está dado de alta y en monitoreo." : "Falta completar el alta."}</div>`).join("")}
    <div class="kpis">
      <div class="card kpi"><div class="lbl">Expedientes vigilados</div><div class="val">${estado.expedientes.filter((e) => e.monitoreo_activo).length}</div></div>
      <div class="card kpi"><div class="lbl">Con acuerdos nuevos</div><div class="val">${nov}</div></div>
      <div class="card kpi"><div class="lbl">Acuerdos registrados</div><div class="val">${total}</div></div>
      <div class="card kpi"><div class="lbl">Próxima revisión</div><div class="val">${proximaRevision()}</div></div>
    </div>
    <div class="card">${lista.length ? `
      <table><thead><tr><th>Expediente</th><th>Último acuerdo</th><th>Estado</th></tr></thead><tbody>
      ${lista.map((e) => `<tr data-id="${e.id}">
        <td><div class="exp-num">${esc(e.numero)}</div><div class="t-sub">${esc(TIPOS[e.tipo] || e.tipo)} · ${esc(e.organo_corto || e.organo)}</div><div class="t-sub"><b style="color:var(--ink)">${esc(e.nombre_interno)}</b></div></td>
        <td><div class="t-ult">${e.ultima_actuacion ? esc(e.ultima_actuacion) : '<span class="t-sub">Sin acuerdos registrados todavía</span>'}</div><div class="t-sub">${e.ultima_actuacion_fecha ? "Auto del " + fecha(e.ultima_actuacion_fecha) : ""}</div></td>
        <td>${estadoExp(e)}<div class="t-sub">${e.ultima_revision_en ? "Revisado " + fechaHora(e.ultima_revision_en) : ""}</div></td></tr>`).join("")}
      </tbody></table>` : estado.expedientes.length ? `<div class="vacio"><h3>Sin resultados</h3>Ningún expediente coincide con la búsqueda.</div>` :
      `<div class="vacio"><h3>Todavía no vigilas ningún expediente</h3>Da de alta tu primer amparo: número, juzgado o tribunal, y listo.<br><br>
        ${estado.despacho?.rol !== "consulta" ? '<button class="btn btn-dark" onclick="document.getElementById(\'btn-alta\').click()">+ Alta de expediente</button>' : ""}</div>`}
    </div>
  </div>`;
  $$("tbody tr[data-id]").forEach((tr) => tr.addEventListener("click", () => ir("exp/" + tr.dataset.id)));
  $$("[data-folio-aviso]").forEach((el) => el.addEventListener("click", () => ir("folios")));
}
function proximaRevision() {
  const ahora = new Date(new Date().toLocaleString("en-US", { timeZone: TZ }));
  const h = ahora.getHours();
  // Dos turnos de tres tandas: 10:00, 10:30 y 11:00, y 19:00, 19:30 y 20:00.
  return h < 10 ? "10:00 <small>hoy</small>" : h < 19 ? "19:00 <small>hoy</small>" : "10:00 <small>mañana</small>";
}

// ---------- folios sin expediente ----------
function estadoFolio(f) {
  if (f.estado === "turnado") return f.expediente_id
    ? `<span class="pill p-green"><i></i>Turnado · expediente ${esc(f.numero_expediente || "")}</span>`
    : `<span class="pill p-amber"><i></i>Turnado · falta completar el alta</span>`;
  if (!f.ultima_revision_en) return `<span class="pill p-blue"><i></i>En espera de la primera consulta</span>`;
  if (f.estado === "no_encontrado") return `<span class="pill p-red"><i></i>El portal no reconoce el folio</span>`;
  return `<span class="pill p-amber"><i></i>Presentada, sin turno todavía</span>`;
}
async function verFolios() {
  const puede = estado.despacho && estado.despacho.rol !== "consulta";
  const fs = estado.folios;
  $("#vista").innerHTML = `
  <div class="page">
    <div class="page-head"><div><div class="eyebrow">${esc(estado.despacho?.nombre || "")}</div><h1>Folios sin expediente</h1>
      <p>Demandas presentadas por el Portal de Servicios en Línea que todavía no tienen número. El robot consulta cada folio seis veces al día (10:00, 10:30 y 11:00; 19:00, 19:30 y 20:00); cuando el portal informa el juzgado y el expediente, lo da de alta y empieza a vigilarlo en el SISE.</p></div>
      ${puede ? '<div><button class="btn btn-dark" id="alta-folio">+ Seguir un folio</button></div>' : ""}</div>
    ${estado.foliosError ? `<div class="msg err">No se pudieron leer los folios: ${esc(estado.foliosError)}</div>` : ""}
    <div class="card">${fs.length ? `
      <table><thead><tr><th>Folio</th><th style="width:26%">Presentación</th><th>Estado</th><th style="width:150px"></th></tr></thead><tbody>
      ${fs.map((f) => `<tr>
        <td><div class="exp-num">${esc(f.folio)}</div><div class="t-sub"><b style="color:var(--ink)">${esc(f.nombre_interno)}</b></div>${f.quejoso ? `<div class="t-sub">Quejoso: ${esc(f.quejoso)}</div>` : ""}</td>
        <td><div class="t-ult">${f.fecha_registro ? fechaHora(f.fecha_registro) : '<span class="t-sub">Aún sin dato del portal</span>'}</div><div class="t-sub">${esc(f.occ || "")}</div></td>
        <td>${estadoFolio(f)}
          ${f.estado === "turnado" ? `<div class="t-sub">${esc(f.organo_nombre || "")}${f.tipo_asunto_pjf ? " · " + esc(f.tipo_asunto_pjf) : ""}</div>` : ""}
          ${f.pendiente_de && !f.expediente_id ? `<div class="t-sub">${esc(f.pendiente_de)}</div>` : ""}
          ${f.ultimo_error && f.estado !== "turnado" ? `<div class="t-sub">${esc(f.ultimo_error)}</div>` : ""}
          <div class="t-sub">${f.ultima_revision_en ? "Consultado " + fechaHora(f.ultima_revision_en) : ""}</div></td>
        <td><div style="display:flex;flex-direction:column;gap:6px;align-items:flex-end">
          ${f.expediente_id ? `<button class="btn btn-sm btn-dark" data-abrir="${f.expediente_id}">Abrir expediente</button>` : ""}
          ${f.estado === "turnado" && !f.expediente_id && puede ? `<button class="btn btn-sm btn-dark" data-completar="${f.id}">Completar alta</button>` : ""}
          ${f.estado !== "turnado" ? `<button class="btn btn-sm btn-ghost" data-consultar="${f.id}">Consultar ahora</button>` : ""}
          ${puede ? `<button class="btn btn-sm btn-ghost" data-archivar="${f.id}">${f.estado === "turnado" ? "Quitar de la lista" : "Dejar de seguir"}</button>` : ""}</div></td></tr>`).join("")}
      </tbody></table>` : `<div class="vacio"><h3>No sigues ningún folio</h3>Cuando presentes una demanda y solo tengas el acuse, captura aquí su folio. La aplicación avisa en cuanto la turnan.<br><br>
        ${puede ? '<button class="btn btn-dark" id="alta-folio-2">+ Seguir un folio</button>' : ""}</div>`}
    </div>
  </div>`;
  const porId = (id) => estado.folios.find((f) => f.id === id);
  $("#alta-folio")?.addEventListener("click", () => abrirAltaFolio());
  $("#alta-folio-2")?.addEventListener("click", () => abrirAltaFolio());
  $$("[data-abrir]").forEach((b) => b.addEventListener("click", () => ir("exp/" + b.dataset.abrir)));
  $$("[data-consultar]").forEach((b) => b.addEventListener("click", () => consultarFolioAhora(porId(b.dataset.consultar), b)));
  $$("[data-completar]").forEach((b) => b.addEventListener("click", () => {
    const f = porId(b.dataset.completar);
    abrirAlta({ folioId: f.id, numero: f.numero_expediente, nombre: f.nombre_interno, quejoso: f.quejoso, organoQ: f.organo_nombre, aviso: f.pendiente_de });
  }));
  $$("[data-archivar]").forEach((b) => b.addEventListener("click", async () => {
    const { error } = await sb.rpc("folio_actualizar", { p_folio: b.dataset.archivar, p_archivar: true });
    if (error) return toast(error.message);
    await cargarFolios(); verFolios();
  }));
  // Al abrir la lista, los turnos nuevos dejan de anunciarse.
  const nuevos = foliosPorAvisar();
  if (nuevos.length) {
    await Promise.all(nuevos.map((f) => sb.rpc("folio_actualizar", { p_folio: f.id, p_visto: true })));
    cargarFolios();
  }
}
async function consultarFolioAhora(f, btn) {
  if (btn) { btn.disabled = true; btn.innerHTML = '<span class="spinner"></span> Consultando'; }
  const { data, error } = await sb.functions.invoke("barrido-sise", { body: { folio_id: f.id } });
  if (error) {
    let m = error.message;
    try { m = (await error.context.json()).error || m; } catch { /* sin cuerpo */ }
    toast(m);
  } else if (data) {
    toast(data.bloqueado ? "El portal del PJF rechazó la consulta por su filtro de seguridad. Se reintentará en el próximo barrido."
      : data.error ? "El portal del PJF no respondió; se reintentará en el próximo barrido."
      : data.estado === "turnado" ? (data.expediente_id ? "Ya fue turnado: el expediente quedó dado de alta." : "Ya fue turnado. Falta completar el alta.")
      : data.estado === "no_encontrado" ? "El portal no reconoce ese folio. Revisa el número contra el acuse."
      : "Presentada, sin turno todavía.");
  }
  await Promise.all([cargarFolios(), cargarExpedientes()]);
  if (estado.ruta === "folios") verFolios();
}
const TABS_ALTA = (modo) => `<div class="tabs" style="margin-bottom:16px">
  <button type="button" data-modo="exp" class="${modo === "exp" ? "on" : ""}">Tengo el número de expediente</button>
  <button type="button" data-modo="folio" class="${modo === "folio" ? "on" : ""}">Solo tengo el folio del acuse</button></div>`;
function abrirAltaFolio() {
  if (!estado.despacho) return toast("Tu usuario no pertenece a ningún despacho.");
  const root = $("#modal-root");
  root.innerHTML = `<div class="overlay"><form class="modal" id="f-folio">
    <div class="modal-h"><div><div class="eyebrow">Nuevo seguimiento</div><h2>Seguir un folio de presentación</h2></div><button type="button" class="x" id="cerrar">×</button></div>
    <div class="modal-b">
      ${TABS_ALTA("folio")}
      <div id="alta-msg"></div>
      <div class="grid-2">
        <label class="field"><span>Folio del acuse</span><input class="input mono" name="folio" placeholder="10000001/2026" required pattern="\\s*\\d{1,9}/\\d{4}\\s*"></label>
        <label class="field"><span>Nombre interno</span><input class="input" name="nombre" placeholder="Cliente · asunto" required></label>
      </div>
      <label class="field"><span>Quejoso (opcional)</span><input class="input" name="quejoso" placeholder="Nombre de la parte quejosa"></label>
      <div class="t-sub">El folio está en el acuse de recepción del Portal de Servicios en Línea del PJF. Con él se consulta «Consulta tu Folio» hasta que aparezcan el juzgado y el número de expediente.</div>
    </div>
    <div class="modal-f"><button type="button" class="btn btn-ghost" id="cancelar">Cancelar</button><button class="btn btn-dark" id="alta-btn">Seguir el folio y consultarlo</button></div>
  </form></div>`;
  const cerrar = () => (root.innerHTML = "");
  $("#cerrar").onclick = cerrar; $("#cancelar").onclick = cerrar;
  $("[data-modo=exp]").addEventListener("click", () => abrirAlta());
  $("#f-folio").addEventListener("submit", async (ev) => {
    ev.preventDefault();
    const f = new FormData(ev.target);
    const btn = $("#alta-btn"); btn.disabled = true; btn.innerHTML = '<span class="spinner"></span> Guardando';
    const { data: id, error } = await sb.rpc("alta_folio", {
      p_despacho: estado.despacho.id, p_folio: String(f.get("folio")).trim(), p_nombre: String(f.get("nombre")).trim(),
      p_quejoso: String(f.get("quejoso") || "").trim() || null,
    });
    if (error) { btn.disabled = false; btn.textContent = "Seguir el folio y consultarlo"; $("#alta-msg").innerHTML = `<div class="msg err">${esc(error.message)}</div>`; return; }
    cerrar();
    await cargarFolios();
    ir("folios");
    const nuevo = estado.folios.find((x) => x.id === id);
    if (nuevo) consultarFolioAhora(nuevo);
  });
}

// ---------- novedades ----------
async function verNovedades() {
  $("#vista").innerHTML = `<div class="page"><div class="page-head"><div><div class="eyebrow">Últimos movimientos</div><h1>Novedades</h1><p>Los acuerdos más recientes de todos tus expedientes.</p></div></div><div class="card"><div class="vacio"><span class="spinner"></span></div></div></div>`;
  const porAsunto = Object.fromEntries(estado.expedientes.map((e) => [e.asunto_id, e]));
  const ids = Object.keys(porAsunto);
  if (!ids.length) { $(".page .card").innerHTML = `<div class="vacio"><h3>Sin movimientos</h3>Aún no hay expedientes dados de alta.</div>`; return; }
  const { data, error } = await sb.from("actuaciones").select("id,asunto_id,fecha,titulo,sintesis,clase,cuaderno,detectado_en,tipo,url_documento")
    .in("asunto_id", ids).order("fecha", { ascending: false }).order("detectado_en", { ascending: false }).limit(60);
  if (error) { toast(error.message); return; }
  $(".page .card").innerHTML = (data || []).length ? `<div class="tl">${data.map((a) => itemActuacion(a, porAsunto[a.asunto_id], true)).join("")}</div>` : `<div class="vacio"><h3>Sin movimientos</h3>El robot todavía no encuentra acuerdos.</div>`;
  $$(".tl [data-exp]").forEach((el) => el.addEventListener("click", () => ir("exp/" + el.dataset.exp)));
}
function itemActuacion(a, exp, conExpediente = false, fechasPub = {}) {
  const nuevo = exp && a.detectado_en > (exp.ultimo_visto_en || "");
  const [, m, d] = (a.fecha || "").split("-");
  return `<div class="tl-item ${nuevo ? "nuevo" : ""}">
    <div class="f-date"><b>${Number(d) || "—"}</b><small>${MESES[Number(m) - 1] || ""}</small></div>
    <div style="min-width:0;flex:1">
      <div class="f-meta">${pillClase(a.clase)}${nuevo ? '<span class="pill p-blue"><i></i>Nuevo</span>' : ""}
        <span>Auto del ${fecha(a.fecha)}</span>${fechasPub[a.id] ? `<span>· publicado el ${fecha(fechasPub[a.id])}</span>` : ""}${a.cuaderno ? `<span>· Cuaderno ${esc(a.cuaderno)}</span>` : ""}</div>
      ${conExpediente && exp ? `<div style="margin-top:6px;font-weight:700;cursor:pointer" data-exp="${exp.id}"><span class="mono">${esc(exp.numero)}</span> · ${esc(exp.nombre_interno)}</div>` : ""}
      <div class="f-text">${esc(a.sintesis || a.titulo)}</div>
      ${a.url_documento ? `<div style="margin-top:8px"><a href="${esc(a.url_documento)}" target="_blank" rel="noopener">Abrir la resolución (PDF del SISE)</a></div>` : ""}
      ${!a.sintesis && a.tipo === "acuerdo" ? `<div class="t-sub">Resumen de la lista del SISE; la síntesis completa se descarga en las próximas revisiones.</div>` : ""}
    </div></div>`;
}

// ---------- detalle ----------
async function verExpediente(id) {
  let e = estado.expedientes.find((x) => x.id === id);
  if (!e) { const r = await sb.from("v_expedientes").select("*").eq("id", id).maybeSingle(); e = r.data; }
  if (!e) { $("#vista").innerHTML = `<div class="page"><div class="vacio"><h3>Expediente no disponible</h3>No existe o no tienes acceso a él.</div></div>`; return; }
  estado.detalle = e;
  const vistoAntes = e.ultimo_visto_en;
  const { data: acts } = await sb.from("actuaciones").select("id,fecha,titulo,sintesis,clase,cuaderno,detectado_en,tipo,url_documento")
    .eq("asunto_id", e.asunto_id).order("fecha", { ascending: false }).order("detectado_en", { ascending: false });
  const ids = (acts || []).map((a) => a.id);
  const pub = {};
  if (ids.length) {
    const { data: fs } = await sb.from("actuacion_fechas").select("actuacion_id,fecha").eq("tipo", "publicacion_lista").in("actuacion_id", ids.slice(0, 300));
    (fs || []).forEach((f) => (pub[f.actuacion_id] = f.fecha));
  }
  const ds = e.datos_sise || {};
  const ultimo = (v) => (Array.isArray(v) ? v[v.length - 1] : v);
  // Correos que reciben los avisos de este expediente, además del usuario (hasta cinco).
  const { data: cs } = await sb.from("expediente_correos").select("email").eq("expediente_id", e.id).order("creado_en");
  const correos = (cs || []).map((c) => c.email);
  const audCons = ultimo(ds["Fecha señalada para audiencia constitucional(diferimiento)"]) || ds["Fecha señalada para audiencia constitucional"];
  const horaCons = ultimo(ds["Hora señalada para audiencia constitucional (diferimiento)"]) || ds["Hora señalada para audiencia constitucional"];
  const puedeEditar = estado.despacho && estado.despacho.rol !== "consulta";
  const exp = { ...e, ultimo_visto_en: vistoAntes };

  $("#vista").innerHTML = `
  <div class="page">
    <a class="back" id="volver">← Expedientes</a>
    <div class="page-head"><div><div class="eyebrow">${esc(TIPOS[e.tipo] || e.tipo)}</div>
      <h1><span class="mono">${esc(e.numero)}</span> · ${esc(e.nombre_interno)}</h1><p>${esc(e.organo)}</p></div>
      <div style="display:flex;gap:10px">
        ${e.url_sise ? `<a class="btn btn-ghost" href="${esc(e.url_sise)}" target="_blank" rel="noopener">Ver en el SISE</a>` : ""}
        <button class="btn btn-dark" id="revisar">Revisar ahora</button></div></div>
    <div class="det-grid">
      <div class="card">
        <div class="card-h"><h3>Acuerdos y resoluciones (${(acts || []).length})</h3><span class="t-sub">Fuente: SISE del PJF</span></div>
        <div class="tl">${(acts || []).length ? acts.map((a) => itemActuacion(a, exp, false, pub)).join("") :
          `<div class="vacio">${e.ultima_revision_en ? (e.localizado === false ? "<h3>No aparece en el SISE</h3>Revisa el número, el órgano y el tipo de asunto." : "<h3>Sin acuerdos publicados</h3>El SISE todavía no publica acuerdos de este expediente.") : "<h3>Primera revisión pendiente</h3>Pulsa «Revisar ahora» o espera el próximo barrido."}</div>`}</div>
      </div>
      <div style="display:grid;gap:18px">
        <div class="card"><div class="facts">
          <div class="fact"><small>NEUN</small><b class="mono">${esc(e.neun || "—")}</b></div>
          <div class="fact"><small>Presentación</small><b>${esc(ds["Fecha presentación"] || "—")}</b></div>
          <div class="fact" style="grid-column:1/-1;border-right:0"><small>Acto reclamado</small><b>${esc(e.acto_reclamado || "—")}</b></div>
          <div class="fact"><small>Suspensión provisional</small><b>${esc(ds["Sentido suspensión provisional"] || "—")}</b></div>
          <div class="fact"><small>Suspensión definitiva</small><b>${esc(ds["Sentido suspensión definitiva"] || "—")}</b></div>
          <div class="fact" style="grid-column:1/-1;border-right:0;border-bottom:0"><small>Audiencia constitucional</small><b>${audCons ? esc(audCons + (horaCons ? " · " + horaCons + " h" : "")) : "—"}</b></div>
        </div></div>
        <div class="dark-card"><div class="eyebrow" style="color:#7FE3C3">Monitoreo</div>
          <h3 style="margin-top:8px">${e.monitoreo_activo ? "Activo: mañana y tarde" : "En pausa"}</h3>
          <p>Última revisión: ${fechaHora(e.ultima_revision_en)}</p>
          ${puedeEditar ? `<button class="btn btn-sm" style="background:#fff;color:var(--ink);margin-top:14px" id="pausa">${e.monitoreo_activo ? "Pausar monitoreo" : "Reanudar monitoreo"}</button>` : ""}
        </div>
        <div class="card side-card"><h3>Correos de este expediente</h3>
          <p class="t-sub" style="margin:-4px 0 10px">Además de ti, reciben por correo los avisos de este expediente. Hasta cinco, uno por renglón. Los nuevos reciben lo que se detecte a partir de hoy.</p>
          ${puedeEditar
            ? `<textarea id="correos" rows="5" style="width:100%;border:1px solid var(--line);border-radius:10px;padding:10px;resize:vertical" placeholder="cliente@ejemplo.com">${esc(correos.join("\n"))}</textarea>
               <button class="btn btn-sm" style="margin-top:10px" id="guardar-correos">Guardar correos</button>`
            : (correos.length ? correos.map((c) => `<div class="row"><span>${esc(c)}</span></div>`).join("") : '<div class="t-sub">Ninguno.</div>')}
        </div>
        <div class="card side-card"><h3>Datos del SISE</h3>
          ${["Mesa", "Materia (amparo indirecto)", "Sub Materia", "Entidad federativa", "Sentido resolución inicial", "OCC"].filter((k) => ds[k]).map((k) =>
            `<div class="row"><span>${esc(k.replace(" (amparo indirecto)", ""))}</span><b>${esc(ultimo(ds[k]))}</b></div>`).join("") || '<div class="t-sub">Aparecen después de la primera revisión.</div>'}
        </div>
      </div>
    </div>
  </div>`;
  $("#volver").addEventListener("click", () => ir("expedientes"));
  $("#revisar").addEventListener("click", () => revisarAhora(e));
  $("#pausa")?.addEventListener("click", async () => {
    const { error } = await sb.from("expedientes").update({ monitoreo_activo: !e.monitoreo_activo }).eq("id", e.id);
    if (error) return toast(error.message);
    await cargarExpedientes(); verExpediente(e.id);
  });
  $("#guardar-correos")?.addEventListener("click", async () => {
    const lista = $("#correos").value.split(/[\n,;]+/).map((c) => c.trim()).filter(Boolean);
    const { data, error } = await sb.rpc("expediente_correos_guardar", { p_expediente: e.id, p_correos: lista });
    if (error) return toast(error.message);
    $("#correos").value = (data || []).join("\n");
    toast((data || []).length ? `Guardado: ${(data || []).length} ${(data || []).length === 1 ? "correo recibe" : "correos reciben"} los avisos de este expediente` : "Guardado: nadie más recibe los avisos de este expediente");
  });
  if (Number(e.novedades)) { await sb.rpc("marcar_visto", { p_expediente: e.id }); cargarExpedientes(); }
}
async function revisarAhora(e) {
  const btn = $("#revisar");
  if (btn) { btn.disabled = true; btn.innerHTML = '<span class="spinner"></span> Consultando el SISE'; }
  const { data, error } = await sb.functions.invoke("barrido-sise", { body: { asunto_id: e.asunto_id } });
  if (error) {
    let m = error.message;
    try { m = (await error.context.json()).error || m; } catch { /* sin cuerpo */ }
    toast(m);
  } else if (data) {
    toast(data.bloqueado ? "El SISE rechazó la consulta por su filtro de seguridad. Se reintentará en el próximo barrido."
      : data.resultado === "no_localizado" ? "El expediente no aparece en el SISE con ese órgano y tipo."
      : data.resultado === "error" ? "El SISE no respondió; se reintentará en el próximo barrido."
      : data.carga_inicial ? `Listo: ${data.nuevas} acuerdos cargados del SISE.`
      : data.nuevas ? `${data.nuevas} acuerdo${data.nuevas > 1 ? "s" : ""} nuevo${data.nuevas > 1 ? "s" : ""}.` : "Sin movimientos nuevos.");
  }
  await cargarExpedientes();
  if (estado.ruta === "exp") verExpediente(e.id);
}

// ---------- alta ----------
async function cargarOrganos() {
  if (estado.organos) return estado.organos;
  const { data, error } = await sb.from("organos").select("id,nombre,tipo,circuito_id,circuitos(nombre)").eq("activo", true).order("circuito_id").order("nombre").limit(2000);
  if (error) throw error;
  return (estado.organos = data);
}
const sinAcentos = (s) => s.normalize("NFD").replace(/[̀-ͯ]/g, "").toLowerCase();
$("#btn-alta").addEventListener("click", () => (estado.ruta === "folios" ? abrirAltaFolio() : abrirAlta()));
// pre: datos de un folio ya turnado cuyo expediente no se pudo dar de alta solo.
async function abrirAlta(pre = {}) {
  if (!estado.despacho) return toast("Tu usuario no pertenece a ningún despacho.");
  const root = $("#modal-root");
  root.innerHTML = `<div class="overlay"><form class="modal" id="f-alta">
    <div class="modal-h"><div><div class="eyebrow">Nuevo seguimiento</div><h2>Alta de expediente</h2></div><button type="button" class="x" id="cerrar">×</button></div>
    <div class="modal-b">
      ${pre.folioId ? "" : TABS_ALTA("exp")}
      <div id="alta-msg">${pre.aviso ? `<div class="msg info">${esc(pre.aviso)}. Elige el juzgado y el tipo de asunto para terminar el alta.</div>` : ""}</div>
      <label class="field"><span>Tipo de asunto</span><select class="input" name="tipo">${Object.entries(TIPOS).map(([k, v]) => `<option value="${k}">${v}</option>`).join("")}</select></label>
      <label class="field"><span>Juzgado o tribunal</span><input class="input" id="org-q" placeholder="Escribe: séptimo distrito administrativa jalisco" autocomplete="off">
        <div class="opciones" id="org-ops"></div><input type="hidden" name="organo"></label>
      <div class="grid-2">
        <label class="field"><span>Número de expediente</span><input class="input mono" name="numero" placeholder="1132/2026" value="${esc(pre.numero || "")}" required pattern="\\d{1,6}/\\d{4}"></label>
        <label class="field"><span>Nombre interno</span><input class="input" name="nombre" placeholder="Cliente · asunto" value="${esc(pre.nombre || "")}" required></label>
      </div>
      <label class="field"><span>Quejoso (opcional)</span><input class="input" name="quejoso" placeholder="Nombre de la parte quejosa" value="${esc(pre.quejoso || "")}"></label>
    </div>
    <div class="modal-f"><button type="button" class="btn btn-ghost" id="cancelar">Cancelar</button><button class="btn btn-dark" id="alta-btn">Dar de alta y consultar el SISE</button></div>
  </form></div>`;
  const cerrar = () => (root.innerHTML = "");
  $("#cerrar").onclick = cerrar; $("#cancelar").onclick = cerrar;
  $("[data-modo=folio]")?.addEventListener("click", () => abrirAltaFolio());
  if (pre.organoQ) $("#org-q").value = pre.organoQ.replace(/,.*$/, "");
  let organos = [];
  try { organos = await cargarOrganos(); } catch (err) { $("#alta-msg").innerHTML = `<div class="msg err">${esc(err.message)}</div>`; }
  const pintar = () => {
    const tipo = $("[name=tipo]").value, q = sinAcentos($("#org-q").value).split(/\s+/).filter(Boolean);
    const sel = $("[name=organo]").value;
    const ops = organos.filter((o) => ORGANO_POR_TIPO[tipo].includes(o.tipo) && q.every((w) => sinAcentos(o.nombre).includes(w))).slice(0, 40);
    $("#org-ops").innerHTML = ops.map((o) => `<div data-id="${o.id}" class="${String(o.id) === sel ? "sel" : ""}">${esc(o.nombre)}<small>${esc(o.circuitos?.nombre || "Sin circuito")} · SISE ${o.id}</small></div>`).join("") || `<div class="t-sub">Sin coincidencias.</div>`;
    $$("#org-ops [data-id]").forEach((d) => d.addEventListener("click", () => { $("[name=organo]").value = d.dataset.id; $("#org-q").value = d.firstChild.textContent; pintar(); }));
  };
  $("#org-q").addEventListener("input", () => { $("[name=organo]").value = ""; pintar(); });
  $("[name=tipo]").addEventListener("change", () => { $("[name=organo]").value = ""; pintar(); });
  pintar();
  $("#f-alta").addEventListener("submit", async (ev) => {
    ev.preventDefault();
    const f = new FormData(ev.target);
    if (!f.get("organo")) { $("#alta-msg").innerHTML = `<div class="msg err">Elige el juzgado o tribunal de la lista.</div>`; return; }
    const btn = $("#alta-btn"); btn.disabled = true; btn.innerHTML = '<span class="spinner"></span> Guardando';
    const { data: expId, error } = await sb.rpc("alta_expediente", {
      p_despacho: estado.despacho.id, p_organo: Number(f.get("organo")), p_tipo: f.get("tipo"),
      p_numero: String(f.get("numero")).trim(), p_nombre: String(f.get("nombre")).trim(), p_quejoso: String(f.get("quejoso") || "").trim() || null,
    });
    if (error) { btn.disabled = false; btn.textContent = "Dar de alta y consultar el SISE"; $("#alta-msg").innerHTML = `<div class="msg err">${esc(error.message)}</div>`; return; }
    if (pre.folioId) {
      const { error: e2 } = await sb.rpc("folio_ligar_expediente", { p_folio: pre.folioId, p_expediente: expId });
      if (e2) toast(e2.message);
      await cargarFolios();
    }
    cerrar();
    await cargarExpedientes();
    ir("exp/" + expId);
    const e = estado.expedientes.find((x) => x.id === expId);
    if (e) revisarAhora(e);
  });
}

// ---------- arranque ----------
logos();
if (!SUPABASE_URL || !SUPABASE_KEY) {
  $("#acceso").classList.remove("hidden");
  pintarAcceso("Falta configurar la conexión con Supabase (config.js).");
} else {
  sb.auth.onAuthStateChange((_ev, session) => {
    // Las consultas van fuera del callback: supabase-js recomienda no esperar dentro de él.
    if (session?.user && estado.usuario?.id !== session.user.id) setTimeout(() => entrar(session.user), 0);
    if (!session) { estado.usuario = null; $("#app").classList.add("hidden"); $("#acceso").classList.remove("hidden"); }
  });
  const { data: { session } } = await sb.auth.getSession();
  if (!session) $("#acceso").classList.remove("hidden");
}
