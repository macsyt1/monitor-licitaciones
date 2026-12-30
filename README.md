# Monitor de licitaciones — R + GitHub Actions + Supabase

Monitor personal de Maximiliano Romero. Consulta Mercado Público, conserva el historial
en Supabase y envía oportunidades por ntfy. El correo sigue desactivado.

## Operación semanal (v0.4.0)

- El workflow **Monitor semanal de licitaciones** se ejecuta los lunes a las 07:17 UTC
  (03:17/04:17 en Santiago, según horario). También admite ejecución manual en Actions.
- Consulta la instantánea de todas las licitaciones activas mediante la API oficial
  (`estado=activas`), en vez de recuperar los estados históricos de cada día.
- Descarta estados explícitamente no publicados, cierres pasados, títulos ya excluidos
  y compradores ajenos cuando el nombre está disponible en el listado. Los compradores
  desconocidos y los títulos ambiguos se verifican con el detalle, incluida la descripción
  y los ítems. Se priorizan títulos con coincidencias temáticas sin excluir los demás.
- Reutiliza detalles guardados; solicita solo los que faltan para las candidatas activas.
  No borra registros ni persigue pendientes antiguos que no aparezcan en la instantánea.
- Revalida ambos filtros y exige un estado publicado y cierre futuro en el último
  detalle almacenado, además de presencia en la instantánea activa. No refresca
  detalles almacenados: cambios de descripción, institución, estado o cierre de una
  ficha pueden necesitar una consulta manual; verifica la ficha actual antes de ofertar.
- Una compra que se publique y cierre entre dos lunes puede no detectarse. Esta
  frecuencia está pensada para alertas útiles, no para construir un censo histórico.

### Salud y pausa automática

- **SUCCESS:** todos los detalles requeridos completados y envíos sin fallos.
- **PARTIAL SUCCESS:** quedan pocos detalles activos (hasta el mayor de 3 o 5% de
  los detalles requeridos en la ejecución). Se informa explícitamente en el resumen
  y como advertencia de Actions. No se cuenta como fallo crítico.
- **FAILURE:** instantánea inválida/inaccesible, errores de credenciales, persistencia,
  notificaciones, más pendientes que la tolerancia o 10 fallos consecutivos de detalle.
  Un fallo de listado impide enviar alertas con el historial obsoleto.
- Después de **dos fallos críticos consecutivos de ejecuciones programadas semanales**,
  un job separado desactiva el propio workflow vía API de GitHub. No cuenta los fallos
  del cron diario anterior ni las ejecuciones manuales. Requiere permiso Actions:write
  del token de Actions; si GitHub rechaza la petición, el job falla visiblemente.
  Para reanudar: Actions → Monitor semanal de licitaciones → Enable workflow.
- No se ejecutan pruebas con credenciales en pull requests. No se introducen nuevos
  servicios, suscripciones ni claves. El workflow de pruebas permanece independiente.
- La pausa de descarga es preventiva a los 90 minutos (entre detalles); el timeout
  total del job sigue siendo 180 minutos incluyendo preparación y notificaciones.
  Se conservan los límites de 3.000 detalles, 8.000 solicitudes por ejecución y 9.000
  solicitudes por día chileno, así como el presupuesto de reintentos. El listado activo
  tiene timeout de 90 segundos por intento. Los códigos HTTP se distinguen de errores
  de transporte, sin registrar URL, ticket ni cuerpo de respuesta.

## Qué monitorea

Dos filtros obligatorios, sin excepciones:

1. Comprador: Agencia de Calidad de la Educación (RUT o nombre), Servicios Locales
   de Educación, Subsecretaría del Ministerio de Educación Pública, Subsecretaría
   de Educación Superior y municipalidades (incluye nombres sin "de", excluye
   asociaciones). Sin distinguir tildes, mayúsculas ni espacios.
2. Temas: muy alta (psicometría, impacto, evaluación educacional, muestreo estadístico);
   alta (estadística, encuestas, investigación social, políticas públicas); media
   (ciencia de datos, capacitación especializada). Se asigna la mayor prioridad,
   salvo capacitación cuyo objeto sea enseñar. Se excluyen compras y servicios
   ajenos mediante patrones del título.

Los patrones viven en `config/monitor.yml`. No se reclasifica masivamente el historial
ni se reenvían alertas enviadas. No se usan APIs de IA ni se leen PDFs de las bases.
El registro de entregas se genera después de un envío correcto; un fallo de persistencia
posterior a la entrega puede causar un duplicado (semántica al menos una vez).

## Archivos y pruebas

| Archivo | Función |
|---|---|
| `scripts/monitor.R` | Entrada de producción semanal |
| `R/monitor.R` | API, filtros, persistencia, notificaciones y modo semanal |
| `config/monitor.yml` | Instituciones, temas, canales y límites |
| `sql/setup.sql` | Dos tablas privadas para Supabase (sin cambios en v0.4.0) |
| `.github/workflows/monitor-weekly.yml` | Ejecución semanal, manual y pausa |
| `.github/workflows/checks.yml` | CI de pruebas sin secretos |
| `scripts/demo.R` | Demostración ficticia sin conexiones |
| `tests/run.R` | Pruebas locales |
| `.Renviron.example` | Plantilla privada para credenciales |

Para probar localmente desde la raíz con R:

```r
source("scripts/install.R")
source("scripts/demo.R", encoding = "UTF-8")
source("tests/run.R", encoding = "UTF-8")
```

Para una ejecución real, completa una copia privada de `.Renviron.example` como
`.Renviron` y corre `Rscript scripts/monitor.R`. No ejecutes local y Actions al
mismo tiempo. La función diaria anterior `run_monitor()` se conserva únicamente
para compatibilidad y las pruebas de recuperación; la entrada productiva usa
`run_weekly_monitor()`.

## Instalación, credenciales y seguimiento

El proyecto ya tiene las tablas `mp_tenders` y `mp_state` en Supabase, con RLS
y acceso backend. Para otra instalación, ejecuta `sql/setup.sql` en SQL Editor.
Los secrets del repositorio están configurados:

| Secret | Valor |
|---|---|
| MP_TICKET | Ticket personal de ChileCompra |
| SUPABASE_SECRET_KEY | Clave backend secret o service_role |
| NTFY_TOPIC | Opcional, reemplaza el topic predeterminado del workflow |
| NTFY_SERVER | Opcional, por defecto https://ntfy.sh |
| NTFY_TOKEN | Opcional, según servidor y topic |

En Actions → Monitor semanal de licitaciones → Run workflow puedes ejecutar
una consulta manual. Si no existen coincidencias no se envían notificaciones.
El canal ntfy ya configurado no cambia. En un topic público, quien conoce el
nombre puede leer mensajes; no publicar información privada ni credenciales.

Para verificar la instalación vía SQL Editor:

```sql
select count(*) as total,
       count(*) filter (where detail_fetched_at is null) as pendientes_historicos,
       count(*) filter (where ntfy_sent_at is not null) as ntfy_enviados
from public.mp_tenders;
```

Los pendientes históricos NO son la métrica de salud semanal; el resumen de Actions
registra únicamente los que seguían activos en la instantánea consultada.
GitHub puede retrasar o perder cron; los repositorios públicos inactivos también
pueden perder programación automática. No es un servicio con garantía de disponibilidad.

Fuentes:
- [API de Mercado Público](https://www.chilecompra.cl/api/)
- [Diccionario de licitaciones](https://www.chilecompra.cl/wp-content/uploads/2026/03/Documentacion-API-Mercado-Publico-Licitaciones.pdf)
- [Desactivar un workflow](https://docs.github.com/en/rest/actions/workflows#disable-a-workflow)
