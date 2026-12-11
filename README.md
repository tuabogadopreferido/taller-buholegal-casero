# Lawgic Amparo

Taller: monitoreo de expedientes de amparo del Poder Judicial de la Federación.

El usuario da de alta sus expedientes federales; la aplicación revisa a diario los acuerdos publicados, avisa por correo o WhatsApp cuando hay uno nuevo y calcula el plazo que abre. Varios usuarios comparten un despacho, cada uno con su contraseña y con acceso solo a los expedientes que su rol le permite.

## Estado

- `prototipo/index.html`: diseño navegable con el estilo de lawgic.mx. Se abre directo en el navegador. Todos los datos son ficticios.
- `db/schema.sql`: esquema de PostgreSQL 15 o superior. Tiene 26 tablas, reglas de acceso por fila y las funciones de alta, registro de personas y detección de relaciones.
- `db/pruebas.sql`: caso de prueba con dos despachos y cuatro usuarios que comprueba cada regla. Pasa completo en PostgreSQL 17.
- Pendiente: elegir dónde se aloja la base, la autenticación en la app y el monitoreo real de acuerdos.

Para correr las pruebas:

```bash
createdb amparo_prueba && psql -d amparo_prueba -v ON_ERROR_STOP=1 -f db/schema.sql -f db/pruebas.sql
```

## Cómo está pensada la base

- **Accesos.** Cada usuario entra con su nombre de usuario o correo y su contraseña, que se guarda cifrada. Un despacho agrupa usuarios con rol de administrador, abogado o consulta. Fuera del administrador, cada usuario ve solo los expedientes que tiene asignados. La regla vive en la base (Row Level Security): aunque una pantalla falle, la consulta no devuelve expedientes ajenos.
- **El expediente del PJF se guarda una vez.** `asuntos` lleva el número, el órgano y el tipo; `actuaciones` guarda acuerdos y promociones de todas las partes; `actuacion_fechas` guarda cada fecha (presentación, emisión, publicación y notificación a cada parte). Cada despacho lo sigue por su cuenta en `expedientes`, con sus plazos, notas y responsables privados.
- **Todas las personas nombradas.** `personas` y `menciones` registran a cada persona física, moral o autoridad que aparece en una actuación, sea parte o no, con su calidad, el pasaje donde se le nombra y la fecha. La misma persona escrita de dos formas («JUAN PEREZ LOPEZ», «Juan Pérez López») se reconoce como una sola.
- **Relaciones entre amparos.** `referencias` guarda los números de expediente que cita cada actuación. `detectar_relaciones()` cruza esas citas, las personas en común, el asunto de origen de una revisión o queja y los actos reclamados parecidos contra la misma autoridad, y asigna a cada relación un puntaje con la evidencia que la sustenta. Un usuario ve una relación solo si tiene acceso a los dos asuntos.

## Pantallas del prototipo

Inicio de sesión · Panel · Expedientes · Ficha del expediente · Alta de expediente · Audiencias y plazos · Usuarios y accesos · Alertas.
