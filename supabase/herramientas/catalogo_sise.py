#!/usr/bin/env python3
"""Levanta el catálogo completo de órganos del SISE público y escribe la migración con lo que
falta en la base.

    python3 catalogo_sise.py bajar   <carpeta>          # una consulta por grupo, con pausa
    python3 catalogo_sise.py migrar  <carpeta> > ../migrations/AAAAMMDDhhmmss_organos_completos.sql

El combo de circuitos del SISE (consulta/busquedaacuerdos.aspx, FiltroOrgano_ddlCircuito) NO usa
el número de circuito como id: del 1 al 10, el 20 y el 30 coinciden, pero el Décimo Primero es el
41, el Décimo Tercero el 46, el Trigésimo Segundo el 109. El levantamiento del 11-sep-2026 recorrió
del 1 al 32 y por eso dejó fuera 18 circuitos. Aquí se leen los ids del propio combo y, además,
los grupos sin circuito (centros auxiliares) que el handler responde.
Se usa curl: el Python de Homebrew falla el TLS de dgej.cjf.gob.mx.
"""
import glob, html, json, os, re, subprocess, sys, time, unicodedata

BASE = "https://www.dgej.cjf.gob.mx/SiseInternet/"
HANDLER = BASE + "Handlers/Filtro/FiltrosHandler.ashx"
BUSQUEDA = BASE + "consulta/busquedaacuerdos.aspx"
MIGRACIONES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "migrations")
# Grupos del handler que no son órganos del PJF (autoridades locales): no entran al catálogo.
EXCLUIDOS = {121, 127}
ORDINAL = {"PRIMER": 1, "SEGUNDO": 2, "TERCER": 3, "CUARTO": 4, "QUINTO": 5, "SEXTO": 6, "SÉPTIMO": 7,
           "OCTAVO": 8, "NOVENO": 9}
DECENA = {"DÉCIMO": 10, "VIGÉSIMO": 20, "TRIGÉSIMO": 30}


def curl(*args):
    return subprocess.run(["curl", "-s", "-m", "40", *args], capture_output=True, check=True).stdout.decode("utf-8", "replace")


def bloqueado(texto):
    return bool(re.search(r"Solicitud HTTP Bloqueada|ACCESO DENEGADO", texto, re.I))


def bajar(carpeta):
    os.makedirs(carpeta, exist_ok=True)
    pagina = curl(BUSQUEDA)
    if bloqueado(pagina):
        sys.exit("El SISE bloqueó la consulta; no se insiste.")
    with open(os.path.join(carpeta, "circuitos.html"), "w") as f:
        f.write(pagina)
    for n in range(1, 131):
        r = curl("-X", "POST", HANDLER, "-H", "Referer: " + BASE, "-d", f"method=GetData&comboSrc=1&selectedOption={n}")
        if bloqueado(r):
            sys.exit(f"El SISE bloqueó la consulta en el grupo {n}; no se insiste.")
        with open(os.path.join(carpeta, f"{n}.json"), "w") as f:
            f.write(r)
        time.sleep(0.6)


def numero_circuito(nombre):
    """'DÉCIMO TERCER CIRCUITO' → 13."""
    p = nombre.upper().replace("CIRCUITO", "").split()
    n = 0
    for x in p:
        n += DECENA.get(x, 0) + ORDINAL.get(x.replace("PRIMERO", "PRIMER").replace("TERCERO", "TERCER"), 0)
    return n or None


def leer(carpeta):
    pagina = open(os.path.join(carpeta, "circuitos.html"), encoding="utf-8", errors="replace").read()
    sel = re.search(r'<select[^>]*id="FiltroOrgano_ddlCircuito"[^>]*>([\s\S]*?)</select>', pagina)
    circuitos = {int(v): html.unescape(t).strip() for v, t in re.findall(r'<option[^>]*value="(\d+)"[^>]*>([^<]*)', sel.group(1))}
    grupos = {}
    for ruta in glob.glob(os.path.join(carpeta, "[0-9]*.json")):
        n = int(os.path.basename(ruta)[:-5])
        b = open(ruta, encoding="utf-8", errors="replace").read()
        try:
            b = json.loads(b)
        except ValueError:
            pass
        ops = [(int(v), re.sub(r"\s+", " ", html.unescape(t)).strip()) for v, t in re.findall(r'<option value="(\d+)">([^<]*)', b) if v != "0"]
        if ops and n not in EXCLUIDOS:
            grupos[n] = ops
    return circuitos, grupos


def tipo(nombre):
    if re.match(r"Juzgado\b.*\bde Distrito\b", nombre, re.I): return "juzgado_distrito"
    if re.search(r"Tribunal Colegiado de Apelaci", nombre, re.I): return "tribunal_colegiado_apelacion"
    if re.search(r"Tribunal Colegiado", nombre, re.I): return "tribunal_colegiado"
    if re.match(r"Pleno Regional", nombre, re.I): return "pleno_regional"
    return "otro"


# Extinto: el SISE le pone el periodo entre paréntesis, con varios formatos:
# "(2/4/2001 - 15/11/2022)", "(27/10/2003) - (15/12/2022)", "(16/01/2023-15/01/2024)".
# El sufijo "(-)" no trae fechas y no prueba extinción: esos órganos se dejan como vigentes.
RE_EXTINTO = re.compile(r"\s*\(\s*\d{1,2}/\d{1,2}/\d{4}.*$")


def corto(nombre):
    s = RE_EXTINTO.sub("", nombre)
    s = re.sub(r"^Juzgado ", "Juzg. ", s)
    s = s.replace(" de Distrito", " Distrito").replace("Tribunal Colegiado", "TCC")
    s = re.sub(r" en Materias? ", " ", s)
    s = re.sub(r" del (?:\w+ ){1,3}Circuito\b", "", s)
    return s.strip(" .,")


def titulo_circuito(s):
    return " ".join(w.capitalize() for w in s.split())


def nombre_grupo(ops):
    """Los grupos sin circuito son centros auxiliares: el nombre sale de sus propios órganos."""
    m = re.search(r"Centro Auxiliar de la (\w+) Regi[oó]n", ops[0][1])
    return f"Centro Auxiliar de la {m.group(1)} Región" if m else "Otros órganos"


def q(s):
    return "'" + s.replace("'", "''") + "'"


def base_actual():
    """Órganos ya sembrados por las migraciones anteriores: id → (circuito, nombre, activo)."""
    base = {}
    for ruta in sorted(glob.glob(os.path.join(MIGRACIONES, "*.sql"))):
        if "organos_completos" in ruta:
            continue
        for m in re.finditer(r"\((\d+), (\d+), '\w+', '((?:[^']|'')*)', '(?:[^']|'')*'(?:, '[^']*')?, (true|false)\)", open(ruta).read()):
            base[int(m.group(1))] = (int(m.group(2)), m.group(3).replace("''", "'"), m.group(4) == "true")
    return base


def migrar(carpeta):
    circuitos, grupos = leer(carpeta)
    base = base_actual()
    total = sum(len(o) for o in grupos.values())
    out = []
    w = out.append
    w("-- =====================================================================")
    w("-- Catálogo completo de órganos del PJF (SISE público).")
    w("-- El levantamiento del 11-sep-2026 recorrió los grupos 1 a 32 del handler, pero el SISE no")
    w("-- numera así sus circuitos: el Décimo Primero es el grupo 41, el Décimo Tercero el 46, el")
    w("-- Trigésimo Segundo el 109. Quedaron fuera 18 circuitos, y los grupos 31 y 32 se rotularon")
    w("-- como circuitos cuando son centros auxiliares.")
    w(f"-- Generado con supabase/herramientas/catalogo_sise.py: {total} órganos en {len(grupos)} grupos.")
    w("-- circuitos.id sigue siendo el id del grupo en el SISE; el número de circuito va en `numero`.")
    w("-- =====================================================================")
    w("ALTER TABLE circuitos ADD COLUMN IF NOT EXISTS numero smallint;   -- NULL: centro auxiliar")
    w("COMMENT ON COLUMN circuitos.id IS 'Id del grupo en el combo de circuitos del SISE; no siempre es el número de circuito';")
    w("")
    w("INSERT INTO circuitos (id, nombre, entidades, numero) VALUES")
    filas = []
    for n in sorted(grupos):
        if n in circuitos:
            filas.append(f"  ({n}, {q(titulo_circuito(circuitos[n]))}, '', {numero_circuito(circuitos[n])})")
        else:
            filas.append(f"  ({n}, {q(nombre_grupo(grupos[n]))}, '', NULL)")
    w(",\n".join(filas))
    w("ON CONFLICT (id) DO UPDATE SET nombre = EXCLUDED.nombre, numero = EXCLUDED.numero;")
    w("")
    nuevos, cambios = [], []
    for n in sorted(grupos):
        for i, nom in grupos[n]:
            act = not RE_EXTINTO.search(nom)
            if i not in base:
                nuevos.append(f"  ({i}, {n}, {q(tipo(nom))}, {q(nom)}, {q(corto(nom))}, '{i}', {'true' if act else 'false'})")
            elif (base[i][0], ' '.join(base[i][1].split()), base[i][2]) != (n, nom, act):
                cambios.append(f"UPDATE organos SET circuito_id = {n}, nombre = {q(nom)}, activo = {'true' if act else 'false'} WHERE id = {i};   -- antes: {base[i][1]}")
    w(f"-- {len(nuevos)} órganos que no estaban.")
    w("INSERT INTO organos (id, circuito_id, tipo, nombre, nombre_corto, clave_pjf, activo) VALUES")
    w(",\n".join(nuevos))
    w("ON CONFLICT (id) DO NOTHING;")
    w("")
    if cambios:
        w(f"-- {len(cambios)} órganos que el SISE ya nombra o agrupa distinto.")
        out.extend(cambios)
        w("")
    w("-- Los dos juzgados extintos de Guanajuato se habían colgado de un circuito 16 creado a mano;")
    w("-- el Décimo Sexto Circuito es el grupo 45 del SISE.")
    w("UPDATE organos SET circuito_id = 45 WHERE circuito_id = 16;")
    w("DELETE FROM circuitos WHERE id = 16 AND NOT EXISTS (SELECT 1 FROM organos WHERE circuito_id = 16);")
    w("SELECT setval(pg_get_serial_sequence('organos', 'id'), (SELECT max(id) FROM organos));")
    print("\n".join(out))
    faltan = sorted(set(base) - {i for o in grupos.values() for i, _ in o})
    print(f"nuevos={len(nuevos)} cambios={len(cambios)} en_base_y_no_en_sise={faltan}", file=sys.stderr)


if __name__ == "__main__":
    if len(sys.argv) != 3 or sys.argv[1] not in ("bajar", "migrar"):
        sys.exit(__doc__)
    (bajar if sys.argv[1] == "bajar" else migrar)(sys.argv[2])
