# Monitor de licitaciones — R + GitHub Actions + Supabase

Monitor activo para Maximiliano Romero. Consulta Mercado Público una vez al día,
guarda el historial en Supabase y envía alertas por ntfy. El correo está desactivado.

La primera ejecución real, el 12 de octubre de 2026, terminó correctamente:
14 licitaciones descubiertas y guardadas con sus detalles, sin coincidencias en
la ventana inicial de tres días. ntfy aceptó una notificación de prueba. La
programación diaria está activa a las 07:17 UTC; las claves están en los secrets
de GitHub y no forman parte del código.

## Qué monitorea

Dos filtros obligatorios, sin excepciones:

1. Comprador: Agencia de Calidad de la Educación (RUT o nombre), Servicios
   Locales de Educación, Subsecretaría del Ministerio de Educación Pública,
   Subsecretaría de Educación Superior y municipalidades (incluye nombres sin
   "de", excluye asociaciones). No distingue tildes, mayúsculas ni espacios.
2. Temas: muy alta (psicometría, impacto, evaluación educacional, muestreo
   estadístico); alta (estadística, encuestas, investigación social, políticas
   públicas); media (ciencia de datos, capacitación especializada). Se asigna
   la mayor prioridad, salvo capacitación cuyo objeto sea enseñar. Se excluyen
   compras y servicios ajenos mediante patrones del título.

Las alertas requieren estado publicado y cierre futuro verificable al envío,
según el último detalle almacenado. No se refrescan los estados desde la API
antes de enviar; verifica la ficha vigente. El correo sigue desactivado.
Las reglas se aplican a nuevos detalles y a coincidencias aún no notificadas.
No se reclasifica el historial ni se reenvían alertas antiguas. No hay
excepción temática para la Agencia. No se utilizan APIs de IA ni se leen
archivos PDF de las bases. Los patrones están en config/monitor.yml.

## Archivos principales

| Archivo | Función |
|---|---|
| `scripts/monitor.R` | Punto de entrada de la ejecución diaria |
| `R/monitor.R` | API, filtros, persistencia y notificaciones |
| `config/monitor.yml` | RUT, temas, canales y límites |
| `sql/setup.sql` | Dos tablas privadas para Supabase |
| `.github/workflows/monitor.yml` | Ejecución diaria y manual en GitHub |
| `.Renviron.example` | Plantilla local para las credenciales |
| `scripts/demo.R` | Demostración con datos ficticios y sin conexiones |
| `tests/run.R` | Pruebas locales de filtros y recuperación |

## 1. Probar en tu computador

Necesitas R y puedes abrir `monitor-licitaciones.Rproj` en Positron o RStudio.
Trabaja desde la carpeta del proyecto. En la consola de R:

```r
source("scripts/install.R")
source("scripts/demo.R", encoding = "UTF-8")
source("tests/run.R", encoding = "UTF-8")
```

La demostración muestra cinco casos ficticios: una compra de muebles de la
Agencia, dos estudios relevantes, computadores sin coincidencias y un servicio
psicométrico identificado solo por sus ítems. No necesita credenciales, no
escribe en Supabase ni envía mensajes.

## 2. Preparar Supabase

Elige el proyecto que quieras usar, abre **SQL Editor**, pega el contenido de
`sql/setup.sql` y ejecútalo. Se crean `mp_tenders` y `mp_state`. Sus nombres no
dependen de otras tablas. RLS está activado; no se conceden permisos a clientes
anónimos ni a usuarios autenticados. Solo el proceso con clave backend accede.

Copia la URL del proyecto y una clave **secret** (`sb_secret_...`) en la
configuración privada. También se admite la clave antigua `service_role`.
Las claves `anon` y `publishable` no sirven para este job. Mantén habilitada la
Data API y el esquema `public`; el SQL concede los permisos necesarios a
`service_role`. Si aparece un error de tabla no expuesta, revisa la configuración
de Data API del proyecto antes de cambiar permisos.

No uses el SMTP de Supabase Auth para estas alertas: el script se conecta
directamente al proveedor SMTP que configures.

## 3. Configurar ntfy

**ntfy:** instala la app y suscríbete al topic
`licitaciones-max-c9ea0218e595be3265dec345`. Ya está configurado en el workflow.
Puedes reemplazarlo con el secret opcional `NTFY_TOPIC`.
El servidor predeterminado es `https://ntfy.sh`. Puedes usar otro
servidor HTTPS y un token de acceso con permiso de publicación. En un servidor
con topics públicos, quien conoce el topic puede leer sus mensajes; usa un
nombre largo aleatorio o configura acceso privado. No incluyas claves en el
nombre ni en el contenido del mensaje.

El correo está desactivado en `config/monitor.yml`; esta instalación no
necesita credenciales SMTP ni configura envíos de email.

## 4. Primera ejecución real

Obtén un ticket personal desde la página oficial de ChileCompra usando Clave
Única. La versión distribuida no contiene tickets ni claves reales.

En la consola de R, copia la plantilla y completa el archivo con tus valores:

```r
file.copy(".Renviron.example", ".Renviron", overwrite = FALSE)
# Editar .Renviron antes de continuar.
readRenviron(".Renviron")
source("R/monitor.R", encoding = "UTF-8")
run_monitor()
```

O desde una terminal situada en el proyecto:

```bash
Rscript scripts/monitor.R
```

La primera ejecución consulta los últimos **3 días**, incluido el día actual
en Chile. No descarga automáticamente el historial completo de la Agencia.
Para incorporar además todas las oportunidades actualmente activas, cambia
`bootstrap_active: true` **antes de la primera ejecución**; esto puede generar
muchas consultas y alertas, y los detalles pueden completarse en varios días.
Las licitaciones cerradas no generan alertas. «Nueva» significa que el monitor no la había alertado antes.

Para seguir oportunidades abiertas antiguas desde el comienzo, usa la opción
de bootstrap. Para un historial desde una fecha pasada, amplía `initial_days`
antes de arrancar. La recuperación diaria es automática desde el checkpoint.

## 5. Configurar GitHub y activar el workflow

1. El proyecto está instalado en el repositorio
   [macsyt1/monitor-licitaciones](https://github.com/macsyt1/monitor-licitaciones).
   Los scripts y `.github/` están en la raíz. No subas `.Renviron`.
2. En **Settings → Secrets and variables → Actions → New repository secret**,
   crea los siguientes secrets. Nunca subas `.Renviron`.

| Secret | Valor |
|---|---|
| `MP_TICKET` | Ticket personal de ChileCompra |
| `SUPABASE_SECRET_KEY` | Clave backend secret o service_role |
| `NTFY_TOPIC` | Opcional; reemplaza el topic predeterminado |
| `NTFY_SERVER` | Opcional; si falta usa `https://ntfy.sh` |
| `NTFY_TOKEN` | Opcional, según el acceso del servidor/topic |

3. En **Actions → Monitor diario de licitaciones → Run workflow**, ejecútalo
   manualmente. Comprueba que el job termina en verde, aparecen registros en
   `mp_tenders` y recibes las oportunidades detectadas por ntfy.
   Si no hay coincidencias, no se envían notificaciones.
4. El cron corre cada día a las **07:17 UTC**, aproximadamente 03:17 o 04:17 en
   Santiago según la época del año. Tu computador puede estar apagado.

GitHub puede retrasar o perder ejecuciones programadas durante alta demanda;
el checkpoint permite recuperar fechas en el siguiente job. El workflow debe
estar en la rama predeterminada. En repositorios públicos GitHub puede
desactivar el cron tras 60 días sin actividad. Los minutos disponibles dependen
del plan de tu cuenta; revisa el uso tras las primeras ejecuciones.

## Cómo evita pérdidas y duplicados

1. Consulta los listados diarios, en todos los estados, con dos días de
   solapamiento. Tras una interrupción comienza desde el último día guardado.
2. Inserta los códigos nuevos antes de descargar detalles. La clave primaria
   evita filas duplicadas y una consulta fallida no borra la tarea pendiente.
3. Descarga el detalle una vez, clasifica y guarda el resultado. Los fallos se
   reintentan en ejecuciones posteriores; los detalles pendientes antiguos no
   se pierden aunque salgan de la ventana de fechas.
4. Registra `ntfy_sent_at` y `email_sent_at` **después** de un envío correcto.
   Si falla el correo, ntfy no se vuelve a enviar por ese motivo, y viceversa.

La entrega tiene semántica **al menos una vez**: si el proveedor recibe un mensaje
pero el proceso falla antes de guardar la confirmación, puede haber una alerta
repetida. No se promete entrega exactamente una vez. Evita ejecutar el script
local y el workflow simultáneamente; GitHub ya serializa sus propios jobs.

El detalle guardado representa la primera consulta exitosa: esta versión no
monitoriza modificaciones, cambios de cierre ni cambios de estado posteriores.
Verifica siempre la ficha actual antes de preparar una oferta. Los cambios en
palabras clave se aplican a los detalles pendientes y futuros; todavía no hay
una opción automática de reclasificación del historial.

## Límites, pendientes y diagnóstico

ChileCompra publica un límite de 10.000 solicitudes diarias por ticket y
recomienda descargas masivas nocturnas. El monitor reserva hasta 8.000 por
ejecución dentro de un presupuesto propio de 9.000 por día chileno; todos los
intentos y reintentos consumen esa reserva. Una reserva interrumpida no se
devuelve, para evitar exceder el límite al ejecutar de nuevo. Una ejecución
que llega al resumen libera la reserva no consumida; no ejecutar procesos
locales y de Actions simultáneamente. Usa un ticket
dedicado: las consultas desde otras aplicaciones no se contabilizan aquí.

Se descargan hasta 3.000 detalles por ejecución, con una pausa mínima de 0,4 s
por solicitud. Las consultas transitorias se reintentan hasta tres veces con
espera exponencial (2 y 4 segundos), contabilizando cada solicitud. Si cambia
el día chileno se reserva un presupuesto nuevo sin superar el límite por
ejecución. Si no queda presupuesto se conservan los pendientes sin intentos ficticios.
Tras 10 fallos consecutivos se interrumpe la descarga de detalles y se procesan
las alertas ya disponibles. Los resultados se distinguen así:

- SUCCESS: todos los detalles procesados.
- PARTIAL SUCCESS: pendientes recuperables; advertencia y resumen en Actions,
  salida 0 (GitHub no ofrece un estado nativo de éxito parcial).
- FAILURE: problemas de listados, notificaciones, credenciales, persistencia,
  pendientes de 72 horas o más, o 10 fallos consecutivos sin progreso.

Los límites de antigüedad y fallos consecutivos son configurables.
No aumentes el presupuesto sobre el límite del servicio. Si se agota la reserva
diaria, espera al siguiente día chileno. Los códigos HTTP y categorías de
respuesta se registran sin URLs, tickets ni cuerpos de respuesta.

Consulta **Actions → ejecución → logs**. Los logs muestran cantidades, códigos
con detalles pendientes y canales con fallos; omiten tickets y claves. Para
verificar la instalación mediante SQL Editor:

```sql
select count(*) as total,
       count(*) filter (where detail_fetched_at is null) as detalles_pendientes,
       count(*) filter (where matched and ntfy_sent_at is null) as ntfy_pendientes,
       count(*) filter (where matched and email_sent_at is null) as correo_pendiente
from public.mp_tenders;
select key, value from public.mp_state;
```

Para probar solo un canal, cambia su valor en `config/monitor.yml`; las
notificaciones del canal desactivado permanecen pendientes para cuando lo
actives. La demo y las pruebas nunca envían notificaciones reales.

## Fuentes oficiales verificadas el 12 de octubre de 2026

- [API de Mercado Público](https://www.chilecompra.cl/api/)
- [Diccionario de licitaciones](https://www.chilecompra.cl/wp-content/uploads/2026/03/Documentacion-API-Mercado-Publico-Licitaciones.pdf)
- [Ficha de la Agencia que confirma el RUT](https://www.mercadopublico.cl/Procurement/Modules/RFB/DetailsAcquisition.aspx?idlicitacion=721703-31-LR26)
- [Claves API de Supabase](https://supabase.com/docs/guides/getting-started/api-keys)
- [Publicación JSON en ntfy](https://docs.ntfy.sh/publish/#publish-as-json)
- [Eventos programados en GitHub Actions](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#schedule)
- [Cliente SMTP de R/curl](https://jeroen.r-universe.dev/curl/doc/manual.html)

Supabase ya está instalado en el proyecto Kumon (`ewgprcbxuotbgqrtfegw`):
se crearon las tablas `mp_tenders` y `mp_state` mediante la migración
`monitor_licitaciones_ntfy`. Se verificaron RLS, permisos y lectura/escritura
del backend mediante una transacción revertida, sin dejar datos de prueba.
El repositorio privado es `macsyt1/monitor-licitaciones`. El workflow de
pruebas se ejecuta al subir cambios. Los secrets necesarios ya están configurados y el monitor diario está activo. La URL
de Supabase ya está configurada en el workflow; no necesita un secret propio.

## Verificación de esta entrega

La demo y las pruebas pasan con R 4.3.3: 43 comprobaciones de filtros,
normalización, paginación, checkpoints, pendientes, presupuesto y confirmaciones
de envío. También se verificó la serialización REST contra un servidor local
simulado y se consultó una ficha real de la Agencia con el ticket de prueba
publicado en la documentación oficial. Ese ticket no se incluye en el proyecto.
La conexión real con Mercado Público y Supabase pasó la primera ejecución. ntfy
confirmó la aceptación de una notificación de prueba; la llegada al teléfono
depende de estar suscrito al topic en la app.
