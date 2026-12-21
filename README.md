# Lawgic Amparo

Taller: monitoreo de expedientes de amparo del Poder Judicial de la Federación.

El usuario da de alta sus expedientes federales y la aplicación los consulta en el SISE público del PJF todos los días en dos turnos, de 10:00 a 11:00 y de 19:00 a 20:00 (UTC-6). Cada acuerdo o resolución nueva se guarda en la base de datos y aparece marcada en la app hasta que el usuario abre el expediente. Varios usuarios comparten un despacho, cada uno con su correo y su contraseña, y cada quien ve solo los expedientes que su rol le permite.

## Piezas

| Carpeta | Qué es |
|---|---|
| `app/` | La aplicación: acceso, lista de expedientes, novedades, ficha con todos los acuerdos y alta. HTML y JavaScript sin compilación; habla con Supabase desde el navegador. |
| `supabase/migrations/` | Esquema de la base (26 tablas, reglas por fila, alta de expedientes, funciones del robot), catálogo de 622 órganos del PJF y programación del barrido. |
| `supabase/functions/barrido-sise/` | El robot. Lee el SISE con la misma ruta de la skill `consulta-sise` (sin captcha ni sesión) y guarda lo nuevo. |
| `supabase/functions/_shared/openrouter.ts` | Conexión con OpenRouter con cascada de modelos gratuitos. |
| `db/` | Pruebas del esquema en un PostgreSQL local (`auth_local.sql` imita lo mínimo de Supabase). |

## Cómo funciona el monitoreo

1. **Alta.** El usuario elige el tipo de asunto, el juzgado o tribunal y el número. `alta_expediente()` crea el asunto (una sola vez aunque lo sigan varios despachos) y el seguimiento del despacho. La app pide en ese momento la primera lectura del SISE.
2. **Primera lectura.** Se guardan todos los acuerdos publicados, con la síntesis completa de los cinco más recientes, más NEUN, acto reclamado, audiencias y suspensiones. Esa carga no cuenta como novedad.
3. **Barridos en tres tandas por turno (10:00, 10:30 y 11:00; 19:00, 19:30 y 20:00).** `pg_cron` llama a la Edge Function con un token guardado en Vault. El robot revisa cada asunto con monitoreo activo, de cuatro en cuatro, y guarda los acuerdos y resoluciones que no tenía. Cada llamada trabaja unos 55 segundos y encadena la siguiente con la misma corrida. Si una llamada se corta, un rescate de pg_cron a los 15, 30 y 45 minutos de cada barrido retoma solo los expedientes que esa corrida dejó sin revisar.
4. **Novedades.** Lo detectado después de la última vez que el usuario abrió el expediente aparece como «Nuevo». También hay un botón «Revisar ahora» por expediente.

Lo que el SISE no publica no existe para el robot: un acuerdo sin publicar no aparece, y la síntesis es la del SISE, no el auto completo.

## Inteligencia artificial (OpenRouter)

`completar(mensajes)` prueba los modelos en orden y pasa al siguiente si uno falla, se queda sin cupo, tarda demasiado o responde vacío. Cascada actual, probada el 10-dic-2026:

1. `meta/muse-ember-1.1:free` (modelo principal)
2. `nvidia/nemotron-3-ultra-550b-a55b:free`
3. `nvidia/nemotron-3.5-super-vl:free`
4. `google/gemma-4-31b-it:free` (respaldo de otro proveedor)

La lista se cambia sin tocar código con el secreto `OPENROUTER_MODELOS` (separados por comas). La llave vive en el secreto `OPENROUTER_API_KEY` de Supabase y, en local, en `.env`, que Git ignora.

## Pruebas locales

```bash
createdb amparo_prueba && psql -d amparo_prueba -v ON_ERROR_STOP=1 -f db/auth_local.sql -f supabase/migrations/20261210120000_esquema.sql -f db/pruebas.sql
```

Comprueban accesos por despacho y rol, alta, registro de usuarios, personas y relaciones entre amparos, y el guardado del robot (carga inicial, novedades, síntesis pendientes, expediente no localizado).

## Despliegue

- **Base y robot:** proyecto de Supabase `purcqpuwycrqccrfongr`. Migraciones en orden; la función se publica con `supabase functions deploy barrido-sise --no-verify-jwt` (la función hace su propia verificación: token de pg_cron o sesión del usuario).
- **App:** Vercel publica la carpeta del repositorio, salvo lo que excluye `.vercelignore` (pruebas, migraciones, funciones y secretos); `vercel.json` sirve `app/index.html` en la raíz. `app/config.js` lleva la URL del proyecto y su llave publicable.

## Segunda función: seguimiento por folio (19-dic-2026)

Cuando la demanda ya se presentó por el Portal de Servicios en Línea y todavía no hay número de expediente, se da de alta el **folio del acuse**. El robot consulta «Consulta tu Folio» del portal (pública, sin sesión ni captcha) en cada barrido, antes de leer el SISE.

- Mientras el portal no informe órgano ni expediente, el folio queda como «Presentada, sin turno todavía».
- Cuando ya fue turnada, `robot_guardar_folio()` crea el asunto y el expediente del despacho, y en la misma corrida el SISE hace la primera lectura.
- Si el asunto no es de los que vigila la aplicación (un juicio oral mercantil, por ejemplo), el folio queda como «Turnado · falta completar el alta» y el usuario lo termina desde la app, con los datos ya llenos.
- Si el órgano no está en el catálogo o el despacho llegó al límite de su plan, el folio también queda así, pero el robot lo reintenta en cada barrido y da de alta el expediente en cuanto se puede.
- Si el portal no responde, el robot deja de consultar folios en esa llamada y el rescate de los 15 minutos los retoma. Entre tandas de dos folios hay una pausa de 1.5 s: el 19-dic-2026 el portal dejó de aceptar conexiones después de unas 90 consultas seguidas hechas a mano.

Piezas: `supabase/migrations/20261219120000_folios.sql`, `supabase/functions/barrido-sise/folio.ts`, la sección «Folios sin expediente» de `app/app.js`.

## Catálogo de órganos completo (19-dic-2026)

El alta automática cruza el nombre del órgano que da el portal con el catálogo de la base. El catálogo original traía 622 órganos de 14 circuitos: el levantamiento recorrió los grupos 1 a 32 del SISE, y el SISE no numera así sus circuitos (el Décimo Primero es el grupo 41, el Trigésimo Segundo el 109). Un folio turnado en Michoacán, Oaxaca o Hidalgo se habría quedado sin alta.

- `supabase/migrations/20261219130000_organos_completos.sql` agrega los 389 órganos que faltaban (quedan 1,013: 845 vigentes), nombra bien los 32 circuitos y los centros auxiliares, y guarda el número de circuito en `circuitos.numero`. `circuitos.id` sigue siendo el id del grupo en el SISE.
- `supabase/herramientas/catalogo_sise.py` vuelve a levantar el catálogo (`bajar`) y escribe la migración con lo que falte (`migrar`).
- El cruce es por nombre exacto, sin acentos ni signos. En una muestra de 7 folios turnados, los 7 nombres del portal coinciden con el SISE letra por letra. No se usa parecido aproximado: vigilar el juzgado equivocado es peor que pedir el dato.

## Dónde vive el código (18-dic-2026)

El código canónico está en `~/cerebro-legal/repos/Hackat-build/lawgic-amparo/`, clonado de GitHub. La copia que quedó en Drive (`LESSONS/CURSOS/Hackaton/Taller - Buho legal casero/`) es la del taller y ya no se edita.

## Pruebas

```bash
deno test --allow-net supabase/functions/barrido-sise/tests/
```

```bash
bash supabase/tests/probar.sh
```

Monta un PostgreSQL temporal, aplica las migraciones en orden (sin pg_cron, pg_net ni Vault, que solo existen en Supabase) y corre `supabase/tests/folios.sql` (alta, turno, alta automática, reintentos, reglas por fila) y `supabase/tests/organos.sql` (circuitos, nombres únicos, cruce con nombres reales del portal). Falla si alguna comprobación devuelve «f».

Cubren el bloqueo del filtro de seguridad del SISE: esa página llega con HTTP 200 y antes se registraba como «no localizado». Ahora la revisión queda como `error` con `bloqueado: true`, el barrido se pausa sin encadenar otra tanda y el rescate de pg_cron lo retoma a los 15 minutos.

## Alertas (20-dic-2026)

Al terminar cada corrida el robot manda **un mensaje por usuario** con lo nuevo: folios turnados, después sentencias, resoluciones y suspensiones, y al final los demás acuerdos. Código en `supabase/functions/barrido-sise/alertas.ts`; base en `20261220120000_alertas_tipos.sql` y `20261220120100_alertas.sql`.

- **A quién:** al usuario con una preferencia activa en `preferencias_alerta` (eventos `actuacion_nueva`, `sentencia_o_suspension`, `folio_turnado`), sobre los expedientes que puede ver. Su número va en `usuarios.whatsapp` y su chat de Telegram en `usuarios.telegram_chat_id`.
- **Qué no se avisa:** la carga inicial de un expediente y lo detectado antes de crear la preferencia.
- **Canal:** WhatsApp por Kapso. WhatsApp solo entrega texto libre si el destinatario escribió a la línea en las últimas 24 horas, y Meta acepta el envío fuera de esa ventana sin marcar error; por eso la ventana se comprueba antes de enviar. Con la ventana cerrada, o si el envío falla, sale por Telegram.
- **Constancia:** cada intento queda en `notificaciones` (canal, estado, id del proveedor o error). Lo que no salió por ningún canal sigue pendiente; el rescate de cada 15 minutos y la corrida siguiente lo reintentan.
- **Secretos de la función:** `KAPSO_API_KEY`, `KAPSO_PHONE_NUMBER_ID`, `TELEGRAM_BOT_TOKEN` y `APP_URL` (`supabase secrets set`). Ninguno vive en este repositorio.
- **Pendiente:** pantalla en la app para que cada usuario configure sus alertas; hoy se dan de alta en la base.

## Tope de asuntos por llamada (20-dic-2026)

El plan gratuito de Supabase corta una Edge Function por tiempo de procesador («CPU Time exceeded») tras unos 35 a 46 expedientes. La corrida terminaba solo gracias al rescate de los 15 minutos. Ahora cada llamada revisa 20 asuntos como máximo (`MAX_POR_LLAMADA`) y encadena la siguiente: 55 expedientes en tres llamadas y 12 segundos, sin corte.

## Tres tandas por turno (20-dic-2026)

La cartera se reparte en tres tandas (`asuntos.tanda`: 0, 1 y 2). Cada turno corre una tanda cada media hora: 10:00, 10:30 y 11:00 por la mañana; 19:00, 19:30 y 20:00 por la tarde (UTC-6). Cada expediente se sigue revisando dos veces al día.

- **Reparto equitativo:** un asunto nuevo entra a la tanda con menos asuntos en monitoreo (`tanda_menos_llena()`, disparador en `asuntos`). `reequilibrar_tandas()` corre al inicio de cada turno y corrige el desbalance que dejan las bajas, hasta que las tandas difieran en uno como máximo.
- **Cola por tanda:** `robot_asuntos_pendientes(corrida, límite, asunto, tanda)`. `lanzar_barrido(corrida, tanda)` manda la tanda a la función; `rescatar_barrido(corrida, tanda)` la retoma a los 10 y a los 20 minutos si le quedó algo.
- **Folios:** se consultan en las seis corridas.
- **Avisos:** al terminar cada tanda sale lo nuevo de esa tanda.
- **Capacidad:** con 300 expedientes son 100 por tanda, cinco llamadas encadenadas de 20. Probado en base de datos con 300 asuntos (100 por tanda); en producción se ha medido con 55 (20 + 20 + 15 en 12 segundos).
- Migraciones: `20261220130000_tandas_y_correo.sql` y `20261220130100_tandas_horario.sql` (esta última solo corre en Supabase: usa pg_cron).

## Correo con resumen (20-dic-2026)

Además del mensaje, el usuario puede pedir **un correo por corrida** (preferencia con canal `correo`). Por cada actuación lleva el número de expediente, el órgano, la fecha, el **resumen que redacta el robot** y, debajo, el texto publicado en el SISE. Mensaje y correo son independientes: cada uno se registra y se reintenta por separado.

- **Envío:** API transaccional de Sender (`SENDER_API_TOKEN`, `ALERTAS_FROM_EMAIL`).
- **Destino:** `usuarios.correo_avisos`; si está vacío, el correo de la cuenta. El correo con el que alguien se registró no siempre es el buzón que lee (`20261220160000_correo_avisos.sql`). La entrega se comprueba en el buzón del destinatario: que el proveedor acepte el envío no prueba que el usuario lo vea.
- **Resumen:** tres modelos gratuitos de OpenRouter en cascada (`OPENROUTER_API_KEY`; lista en `RESUMEN_MODELOS`, por omisión `nvidia/nemotron-3.5-super-vl:free`, `prime-intellect/intellect-4:free` y `nvidia/nemotron-3.5-lightning:free`). Si uno falla se intenta el siguiente, y a los que fallaron en los tres se les da una segunda vuelta. Los modelos gratuitos se saturan a menudo: el 20-dic-2026, de cinco probados, tres respondieron 429. El resumen y el modelo que lo dio se guardan en `actuaciones.resumen` y `resumen_modelo`. Un texto de menos de 220 caracteres es su propio resumen. Si ningún modelo responde, el correo sale con el texto publicado y lo dice.

## API para agentes (20-dic-2026)

Edge Function `api`: `https://<proyecto>.supabase.co/functions/v1/api`. Permite a un agente dar de alta y de baja expedientes y folios, leerlos y pedir una consulta al momento.

- **Llave:** encabezado `x-api-key` (o `Authorization: Bearer`). La base guarda solo la huella SHA-256 (`api_llaves`) y cada llave actúa a nombre de un usuario en un despacho, con sus mismas reglas. Diez llaves inválidas desde una dirección en 15 minutos, o 200 en total, bloquean la comprobación durante ese lapso (`api_intentos`). Una llave se da de alta insertando su huella y se revoca con `activa = false`.
- **Referencias:** un expediente se nombra por su id o por su número (`1418/2026`); si el número se repite en varios órganos, se acota con `organo_id` o `tipo`. Un folio, por su id o por el folio.
- **Baja:** archiva y saca del monitoreo; no borra nada. Un alta posterior del mismo expediente o folio lo reactiva.
- **Fechas:** en hora del centro de México (UTC-6).

| Ruta | Qué hace |
|---|---|
| `GET /` | Ayuda con todas las rutas |
| `GET /estado` | Conteos, reparto por tanda, horario |
| `GET /organos?q=` | Busca órganos vigentes; da el `organo_id` del alta |
| `GET /expedientes?estado=&q=` | Lista (`activos`, `archivados`, `todos`) |
| `GET /expedientes/{ref}?actuaciones=N` | Ficha con sus últimas N actuaciones, síntesis y resumen |
| `POST /expedientes` | Alta: `{organo_id` u `organo, tipo, numero, nombre, quejoso?}` |
| `DELETE /expedientes/{ref}` | Baja |
| `POST /expedientes/revisar` | Consulta el SISE en ese momento: `{expedientes: [ref…]}`, hasta 20 |
| `GET /folios`, `GET /folios/{ref}` | Lectura |
| `POST /folios` | Alta: `{folio, nombre, quejoso?}` |
| `DELETE /folios/{ref}` | Baja |
| `POST /folios/revisar` | Consulta el portal del PJF en ese momento: `{folios: [ref…]}`, hasta 6 |
| `GET /novedades?desde=` | Actuaciones detectadas desde una fecha (24 horas por omisión) |

Base: `20261220140000_api.sql` (funciones `api_*`, solo para el rol de servicio). Pruebas: `supabase/tests/api.sql`.

## El resumen llega aunque los modelos fallen (20-dic-2026)

Los modelos gratuitos se saturan. Para que el resumen no se pierda:

1. **El correo espera su resumen.** Si a una actuación le falta, el correo de esa vuelta no sale; `pg_cron` reintenta cada 10 minutos (`lanzar_avisos`, trabajo `barrido-sise-avisos`) hasta una hora después de detectada. El mensaje de WhatsApp o Telegram no espera.
2. **Pasada la hora, el correo sale** con el texto publicado y la actuación queda marcada (`notificaciones.sin_resumen`).
3. **Complemento.** En cada corrida de las 48 horas siguientes se vuelve a pedir ese resumen; cuando llega, sale un correo «resumen pendiente de N actuaciones» y se quita la marca.

Migraciones `20261220150000_resumen_garantizado.sql` y `20261220150100_avisos_horario.sql`.

## API: alta masiva, edición, llaves por agente y bitácora (20-dic-2026)

| Ruta | Qué hace |
|---|---|
| `POST /expedientes/lote`, `POST /folios/lote` | Alta masiva, hasta 100. Cada alta va por separado: la que falla no detiene a las demás |
| `PATCH /expedientes/{ref}` | `{nombre?, monitoreo?}`: renombra, pausa o reanuda sin dar de baja |
| `PATCH /folios/{ref}` | `{nombre}` |
| `GET /bitacora?limite=N` | Qué hizo cada llave |
| `GET /llaves`, `POST /llaves {nombre, admin?}`, `DELETE /llaves/{id o nombre}` | Solo llaves de administración. La llave nueva se muestra una única vez; la base guarda su huella |

Cada operación de escritura queda en `bitacora` con la llave que la hizo (`api_anotar`). Migración `20261220150200_api_agentes.sql`.

El conector MCP y el aviso de novedades a otros agentes viven fuera de este repositorio, en la infraestructura privada del despacho; ambos usan solo esta API.

## Correos por expediente (20-dic-2026)

Además del usuario, que recibe todo, cada expediente admite **hasta cinco correos** que reciben los avisos de ese expediente (un cliente, un corresponsal, un colega).

- **Dónde se capturan:** en la app, en la ficha del expediente («Correos de este expediente», uno por renglón); por la API con `PUT /expedientes/{ref}/correos {correos: […]}` o con `correos` en el alta. La lista se reemplaza completa; vacía, los quita.
- **Qué reciben:** un correo por corrida con lo nuevo de sus expedientes; quien está en varios recibe uno solo. Solo lo detectado después de su alta, nunca la carga inicial.
- **Qué ven:** número, nombre del expediente tal como está en la app, órgano, fecha, resumen y texto publicado. No llevan la liga a la app. El correo dice qué despacho lo registró y cómo dejar de recibirlo. El nombre del expediente lo lee un tercero: conviene nombrarlo pensando en eso (`20261220180000_correo_a_terceros_con_nombre.sql`).
- **Resumen:** la misma espera de hasta una hora que el correo del usuario. No hay correo de complemento para estos destinatarios.
- **Constancia:** tabla `avisos_externos` (correo, actuación, estado, id del proveedor). Cada cambio de la lista queda en la bitácora.
- Base: `20261220170000_correos_por_expediente.sql` (`expediente_correos`, `expediente_correos_guardar`, `robot_avisos_externos_pendientes`). Pruebas: `supabase/tests/correos.sql`.

## Informe de cada corrida por correo (20 y 21-dic-2026)

Después de cada corrida, cada administrador del despacho recibe un correo con el resultado del robot. Son seis al día, uno por corrida.

- **Éxito** (revisó todo): asunto «corrida de las 10:00 completa · N expedientes y M folios» y la lista con viñetas de los expedientes de esa tanda y de los folios. Al lado de cada uno va la nota que corresponda: actuaciones nuevas, «el SISE no lo localiza», folio turnado o sin turno.
- **Fallo** (quedó algo sin revisar): asunto «corrida de las 10:00 incompleta · N sin revisar» o «el robot no corrió a las 10:00», y la lista con viñetas solo de lo que faltó, con el motivo (el error que devolvió el SISE o el portal, o «no se consultó»).
- Sale a los **25 minutos** de iniciada la corrida, cuando ya pasaron sus dos rescates: **10:25, 10:55 y 11:25; 19:25, 19:55 y 20:25** (UTC-6). Cada diez minutos, durante la hora siguiente, se confirma que el proveedor de correo lo aceptó; si no, se reintenta. Tres intentos como máximo.
- El correo lo manda la **base de datos** (pg_cron y pg_net, directo a Sender), no la función `barrido-sise`. Por eso también llega cuando la función está caída o se quedó sin tiempo de procesador.
- Cuenta como revisado el expediente con una revisión iniciada desde la hora de la corrida y con respuesta del SISE; una revisión con error no cuenta. El folio, si se consultó desde esa hora y el portal respondió (los folios se consultan en las tres corridas). Lo dado de alta con la corrida ya iniciada no se espera en esa corrida.
- El horario de las corridas está escrito en dos lugares que deben coincidir: `20261220130100_tandas_horario.sql` (cuándo corre cada tanda) y `informe_corridas_vencidas()` (de qué corrida toca informar).
- Llaves en Vault: `sender_api_token` y `correo_remitente`. Constancia de cada envío en `informes_turno` (hora de la corrida, destinatario, resultado, intentos, confirmación).
- Base: `20261220190000_informe_turno.sql` y `20261221100000_informe_por_corrida.sql` (`informe_turno`, `informe_turno_correo`, `informe_turno_enviar`, `informe_corridas_vencidas`); horario en `20261221100100_informe_por_corrida_horario.sql`. `informe_turno()` sin tanda sigue dando el turno completo. Pruebas: `supabase/tests/informe.sql`.
