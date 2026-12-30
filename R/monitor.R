# Funciones sin ejecución automática: se pueden source() y probar por separado.
`%||%` <- function(x, y) if (is.null(x) || !length(x)) y else x
scalar <- function(x, default = "") {
  if (is.null(x) || !length(x) || is.na(x[[1]])) default else as.character(x[[1]])
}
normalize_text <- function(x) {
  x <- stringi::stri_trans_general(paste(x, collapse = " "), "Latin-ASCII")
  stringi::stri_trim_both(stringi::stri_replace_all_regex(tolower(x), "\\s+", " "))
}
normalize_rut <- function(x) toupper(gsub("[^0-9kK]", "", scalar(x)))
utc_now <- function() format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
chile_today <- function(cfg) as.Date(format(Sys.time(), "%Y-%m-%d", tz = cfg$timezone))
split_batches <- function(x, size) {
  if (!length(x)) return(list())
  split(x, ceiling(seq_along(x) / size))
}
need_env <- function(name) {
  x <- Sys.getenv(name)
  if (!nzchar(x)) stop("Falta configurar ", name, call. = FALSE)
  x
}
env_default <- function(name, default) {
  value <- Sys.getenv(name)
  if (nzchar(value)) value else default
}
load_config <- function(path = "config/monitor.yml") {
  cfg <- yaml::read_yaml(path)
  for (field in c("initial_days", "max_details_per_run", "max_api_requests_per_run",
                  "daily_api_budget", "email_batch_size", "max_pending_age_hours",
                  "max_consecutive_detail_failures")) {
    value <- cfg[[field]]
    if (length(value) != 1L || !is.numeric(value) || is.na(value) ||
        value < 1 || value != floor(value)) stop("Configuración inválida: ", field)
  }
  if (length(cfg$weekly_max_minutes) != 1L || !is.numeric(cfg$weekly_max_minutes) ||
      is.na(cfg$weekly_max_minutes) || cfg$weekly_max_minutes < 1 ||
      cfg$weekly_max_minutes > 150) stop("weekly_max_minutes inválido")
  if (length(cfg$weekly_max_pending_fraction) != 1L || !is.numeric(cfg$weekly_max_pending_fraction) ||
      is.na(cfg$weekly_max_pending_fraction) || cfg$weekly_max_pending_fraction < 0 ||
      cfg$weekly_max_pending_fraction > 0.1) stop("weekly_max_pending_fraction inválido")
  if (!cfg$timezone %in% OlsonNames()) stop("Zona horaria inválida")
  if (cfg$daily_api_budget > 9000 || cfg$max_api_requests_per_run > cfg$daily_api_budget)
    stop("El presupuesto debe ser <= 9000 solicitudes diarias")
  if (cfg$overlap_days < 0 || cfg$request_delay_seconds < 0) stop("Configuración inválida")
  if (!setequal(names(cfg$channels), c("ntfy", "email")) ||
      !all(vapply(cfg$channels, function(x) is.logical(x) && length(x) == 1 && !is.na(x), logical(1))))
    stop("channels debe definir ntfy y email con true/false")
  if (!setequal(names(cfg$themes), names(cfg$priorities)) ||
      !all(unlist(cfg$priorities) %in% c("media", "alta", "muy_alta")))
    stop("Prioridades temáticas inválidas")
  for (patterns in c(cfg$themes, cfg$institutions[c("include", "exclude")],
                     list(cfg$exclude_title))) for (p in patterns) grepl(p, "", perl = TRUE)
  cfg
}
validate_credentials <- function(cfg) {
  need_env("MP_TICKET")
  if (!grepl("^https://", need_env("SUPABASE_URL"))) stop("SUPABASE_URL debe usar HTTPS")
  key <- need_env("SUPABASE_SECRET_KEY")
  if (!grepl("^(sb_secret_|eyJ)", key)) stop("Usa una clave secret o service_role de Supabase")
  if (isTRUE(cfg$channels$ntfy)) {
    topic <- need_env("NTFY_TOPIC")
    if (!grepl("^[A-Za-z0-9_-]+$", topic)) stop("NTFY_TOPIC inválido")
    if (!grepl("^https://", env_default("NTFY_SERVER", "https://ntfy.sh")))
      stop("NTFY_SERVER debe usar HTTPS")
  }
  if (isTRUE(cfg$channels$email)) {
    for (n in c("SMTP_SERVER", "SMTP_USERNAME", "SMTP_PASSWORD", "EMAIL_FROM", "EMAIL_TO")) need_env(n)
    if (!grepl("^smtps?://", Sys.getenv("SMTP_SERVER"))) stop("Usa smtp:// o smtps://")
    for (n in c("EMAIL_FROM", "EMAIL_TO")) {
      if (!grepl("^[^[:space:]<>@]+@[^[:space:]<>@]+$", Sys.getenv(n)))
        stop(n, " debe contener una única dirección de correo sin nombre")
    }
  }
  invisible(TRUE)
}

# Los mensajes de error nunca incluyen URLs, tickets ni respuestas con secretos.
perform_safe <- function(req, label, tries = 3L) {
  for (attempt in seq_len(tries)) {
    response <- tryCatch(httr2::req_perform(req), error = function(e) NULL)
    if (!is.null(response)) return(response)
    if (attempt < tries) Sys.sleep(attempt)
  }
  stop(label, ": solicitud fallida; revisar configuración o disponibilidad.", call. = FALSE)
}
sb_request <- function(table, method = "GET", query = list(), body = NULL, prefer = NULL) {
  url <- paste0(sub("/+$", "", need_env("SUPABASE_URL")), "/rest/v1/", table)
  key <- need_env("SUPABASE_SECRET_KEY")
  req <- httr2::request(url)
  req <- httr2::req_headers(req, apikey = key)
  # Las nuevas sb_secret_ no son JWT: solo van en apikey.
  if (!startsWith(key, "sb_secret_")) req <- httr2::req_headers(req, Authorization = paste("Bearer", key))
  if (length(query)) req <- do.call(httr2::req_url_query, c(list(req), query))
  req <- httr2::req_method(req, method)
  req <- httr2::req_timeout(req, 60)
  if (!is.null(prefer)) req <- httr2::req_headers(req, Prefer = prefer)
  if (!is.null(body)) req <- httr2::req_body_json(req, body, auto_unbox = TRUE, null = "null")
  response <- perform_safe(req, paste("Supabase", table))
  if (method == "GET") httr2::resp_body_json(response, simplifyVector = FALSE) else invisible(NULL)
}
sb_rows <- function(query, cap = Inf) {
  rows <- list()
  repeat {
    n <- min(500L, cap - length(rows))
    if (n <= 0) break
    page <- sb_request("mp_tenders", query = c(query, list(limit = n, offset = length(rows))))
    rows <- c(rows, page)
    if (length(page) < n) break
  }
  rows
}
state_get <- function(key) {
  rows <- sb_request("mp_state", query = list(key = paste0("eq.", key), select = "value"))
  if (length(rows)) rows[[1]]$value else NULL
}
state_set <- function(key, value) {
  sb_request("mp_state", "POST", list(on_conflict = "key"),
             body = list(key = key, value = value),
             prefer = "resolution=merge-duplicates,return=minimal")
}
reserve_budget <- function(cfg, today, cap = cfg$max_api_requests_per_run) {
  prior <- state_get("api_budget")
  used <- if (identical(scalar(prior$date), as.character(today))) as.integer(prior$reserved) else 0L
  available <- max(0L, cfg$daily_api_budget - used)
  reserved <- min(cap, available)
  # Reserva conservadora antes de consultar. También cubre un proceso abortado.
  state_set("api_budget", list(date = as.character(today), reserved = used + reserved))
  budget <- new.env(parent = emptyenv())
  budget$remaining <- reserved
  budget$used <- 0L
  budget$day <- today
  budget$reserved <- reserved
  budget$day_used <- 0L
  budget
}
# El límite por ejecución sigue vigente aunque cambie la fecha en Chile.
budget_available <- function(cfg, budget) {
  today <- chile_today(cfg)
  if (!identical(today, budget$day)) {
    fresh <- reserve_budget(cfg, today, max(0L, cfg$max_api_requests_per_run - budget$used))
    budget$day <- fresh$day
    budget$remaining <- fresh$remaining
    budget$reserved <- fresh$reserved
    budget$day_used <- 0L
    message("Nuevo día en Chile: reserva API actualizada.")
  }
  budget$remaining > 0
}
# Solo en finalización controlada; un proceso abortado conserva su reserva.
# Requiere un único monitor a la vez (concurrency de Actions).
release_budget <- function(budget) {
  prior <- state_get("api_budget")
  if (identical(scalar(prior$date), as.character(budget$day))) {
    unused <- budget$reserved - budget$day_used
    if (unused > 0 && as.integer(prior$reserved) >= budget$reserved)
      state_set("api_budget", list(date = as.character(budget$day),
                                  reserved = as.integer(prior$reserved) - unused))
  }
  invisible(NULL)
}
mp_condition <- function(reason, class = "mp_retryable") {
  structure(list(message = reason, call = NULL), class = c(class, "error", "condition"))
}
# Nunca registrar conditionMessage de httr2, URL ni cuerpo de una respuesta.
mp_attempt <- function(req) {
  # Capturar el estado HTTP directamente en vez de confundirlo con transporte.
  req <- httr2::req_error(req, is_error = function(resp) FALSE)
  response <- tryCatch(httr2::req_perform(req), error = function(e)
    list(reason = "Transporte/timeout", fatal = FALSE, retry = TRUE))
  if (!inherits(response, "httr2_response")) return(response)
  status <- httr2::resp_status(response)
  if (status >= 400L) return(list(reason = paste("HTTP", status),
    fatal = status %in% c(401L, 403L), retry = status == 429L || status >= 500L))
  tryCatch(list(rows = validate_listing(httr2::resp_body_json(response, simplifyVector = FALSE))),
    error = function(e) list(reason = "Respuesta JSON/listado inválido", fatal = FALSE, retry = TRUE))
}
validate_listing <- function(payload) {
  if (!is.list(payload) || is.null(payload$Cantidad) || !"Listado" %in% names(payload))
    stop("Mercado Público: respuesta sin Cantidad/Listado", call. = FALSE)
  rows <- payload$Listado %||% list()
  count <- suppressWarnings(as.integer(payload$Cantidad))
  if (length(count) != 1 || is.na(count) || count != length(rows))
    stop("Mercado Público: listado incompleto o formato inesperado", call. = FALSE)
  if (length(rows) && any(!vapply(rows, function(x)
      grepl("^[A-Za-z0-9-]+$", scalar(x$CodigoExterno)), logical(1))))
    stop("Mercado Público: código inválido", call. = FALSE)
  rows
}
mp_get <- function(query, cfg, budget) {
  req <- httr2::request("https://api.mercadopublico.cl/servicios/v1/publico/licitaciones.json")
  req <- do.call(httr2::req_url_query, c(list(req), query, list(ticket = need_env("MP_TICKET"))))
  req <- httr2::req_timeout(req, if (identical(query$estado, "activas")) 90 else 45)
  for (attempt in 1:3) {
    if (!budget_available(cfg, budget))
      stop(mp_condition("Presupuesto API agotado", "mp_budget"))
    Sys.sleep(cfg$request_delay_seconds)
    # Revalidar después de la pausa para no cargar una consulta al día equivocado.
    if (!budget_available(cfg, budget))
      stop(mp_condition("Presupuesto API agotado", "mp_budget"))
    budget$remaining <- budget$remaining - 1L
    budget$used <- budget$used + 1L
    budget$day_used <- budget$day_used + 1L
    result <- mp_attempt(req)
    if (!is.null(result$rows)) return(result$rows)
    if (isTRUE(result$fatal)) stop(mp_condition(result$reason, "mp_fatal"))
    if (!isTRUE(result$retry) || attempt == 3L) stop(mp_condition(result$reason))
    Sys.sleep(2^attempt)
  }
}
enqueue <- function(rows) {
  records <- lapply(rows, function(x) list(code = scalar(x$CodigoExterno), title = scalar(x$Nombre)))
  for (batch in split_batches(records, 200)) {
    sb_request("mp_tenders", "POST", list(on_conflict = "code"), unname(batch),
               "resolution=ignore-duplicates,return=minimal")
  }
}
discovery_dates <- function(last, today, cfg) {
  start <- if (is.null(last)) today - cfg$initial_days + 1L else
    as.Date(scalar(last)) - cfg$overlap_days
  if (is.na(start) || start > today) stop("Checkpoint de fecha inválido")
  seq(start, today, by = "day")
}
discover <- function(cfg, budget, today) {
  last <- state_get("last_list_date")
  if (is.null(last) && isTRUE(cfg$bootstrap_active)) {
    enqueue(mp_get(list(estado = "activas"), cfg, budget))
  }
  dates <- discovery_dates(last, today, cfg)
  for (i in seq_along(dates)) {
    day <- dates[i]
    rows <- mp_get(list(fecha = format(day, "%d%m%Y")), cfg, budget)
    enqueue(rows)
    # Hoy puede estar incompleto: mañana se vuelve a consultar con solapamiento.
    state_set("last_list_date", as.character(day))
    message("Listado ", day, ": ", length(rows), " registros.")
  }
}

matches_any <- function(patterns, text) {
  any(vapply(patterns, function(p) grepl(p, text, perl = TRUE), logical(1)))
}
institution_match <- function(buyer, cfg) {
  rut <- normalize_rut(buyer$RutUnidad)
  name <- normalize_text(scalar(buyer$NombreOrganismo))
  agency <- rut %in% vapply(cfg$agency_ruts, normalize_rut, character(1)) ||
    name %in% vapply(cfg$agency_names, normalize_text, character(1))
  eligible <- agency || (!matches_any(cfg$institutions$exclude, name) &&
    (name %in% unlist(cfg$institutions$exact) ||
       matches_any(cfg$institutions$include, name)))
  list(is_agency = agency, eligible = eligible)
}
theme_priority <- function(themes, cfg) {
  levels <- c("media", "alta", "muy_alta")
  ranks <- match(unlist(cfg$priorities[intersect(themes, names(cfg$priorities))]), levels)
  if (length(ranks)) levels[max(ranks)] else "ninguna"
}
match_tender <- function(detail, cfg) {
  institution <- institution_match(detail$Comprador %||% list(), cfg)
  result <- list(is_agency = institution$is_agency, eligible = institution$eligible,
                 themes = character(), priority = "ninguna", matched = FALSE)
  if (!institution$eligible) return(result)
  title <- normalize_text(scalar(detail$Nombre))
  if (matches_any(cfg$exclude_title, title)) return(result)
  items <- lapply(detail$Items$Listado %||% list(), function(item)
    paste(scalar(item$NombreProducto), scalar(item$Descripcion)))
  text <- normalize_text(c(scalar(detail$Nombre), scalar(detail$Descripcion), unlist(items)))
  themes <- names(cfg$themes)[vapply(cfg$themes, matches_any, logical(1), text = text)]
  if ("capacitacion" %in% themes &&
      grepl("\\b(?:curso|cursos|taller|talleres|capacitacion|formacion|diplomado)\\b", title, perl = TRUE))
    themes <- "capacitacion"
  result$themes <- themes
  result$priority <- theme_priority(themes, cfg)
  result$matched <- length(themes) > 0
  result
}
# El estado y plazo se comprueban antes de enviar, con el último detalle guardado.
is_open_tender <- function(detail, cfg, now = Sys.time()) {
  code <- scalar(detail$CodigoEstado)
  status <- normalize_text(scalar(detail$Estado))
  if (nzchar(code)) {
    if (code != "5") return(FALSE)
  } else if (status != "publicada") return(FALSE)
  if (nzchar(status) && status != "publicada") return(FALSE)
  close <- scalar(detail$Fechas$FechaCierre, scalar(detail$FechaCierre))
  if (!grepl("^\\d{4}-\\d{2}-\\d{2}[T ]\\d{2}:\\d{2}:\\d{2}(\\.\\d+)?$", close, perl = TRUE)) return(FALSE)
  deadline <- as.POSIXct(gsub("T", " ", substr(close, 1, 19), fixed = TRUE),
                        format = "%Y-%m-%d %H:%M:%S", tz = cfg$timezone)
  !is.na(deadline) && deadline > now
}

tender_url <- function(code) paste0(
  "https://www.mercadopublico.cl/Procurement/Modules/RFB/DetailsAcquisition.aspx?idlicitacion=", code)
detail_record <- function(detail, cfg) {
  match <- match_tender(detail, cfg)
  list(title = scalar(detail$Nombre), buyer_name = scalar(detail$Comprador$NombreOrganismo),
       buyer_rut = scalar(detail$Comprador$RutUnidad), description = scalar(detail$Descripcion),
       publication_date = scalar(detail$Fechas$FechaPublicacion),
       closing_date = scalar(detail$Fechas$FechaCierre, scalar(detail$FechaCierre)),
       status = scalar(detail$Estado, scalar(detail$CodigoEstado)),
       url = tender_url(scalar(detail$CodigoExterno)), is_agency = match$is_agency,
       themes = unname(as.list(match$themes)), matched = match$matched,
       raw_detail = detail, detail_fetched_at = utc_now())
}
process_detail_rows <- function(pending, cfg, budget, deadline = Inf) {
  failures <- completed <- consecutive <- 0L
  deferred <- FALSE
  for (row in pending) {
    if (as.numeric(Sys.time()) >= deadline) { deferred <- TRUE; break }
    if (!budget_available(cfg, budget)) { deferred <- TRUE; break }
    before <- budget$used
    detail <- tryCatch(mp_get(list(codigo = row$code), cfg, budget),
                       mp_budget = function(e) e, mp_retryable = function(e) e)
    # Solo registrar intentos que realmente consumieron una solicitud.
    if (budget$used > before)
      sb_request("mp_tenders", "PATCH", list(code = paste0("eq.", row$code)),
                 list(last_detail_attempt_at = utc_now()), "return=minimal")
    if (inherits(detail, "mp_budget")) { deferred <- TRUE; break }
    reason <- if (inherits(detail, "mp_retryable")) conditionMessage(detail) else
      if (length(detail) != 1L || !identical(scalar(detail[[1]]$CodigoExterno), row$code) ||
          is.null(detail[[1]]$Comprador) || is.null(detail[[1]]$Descripcion))
        "Detalle incompleto o código distinto" else NULL
    if (!is.null(reason)) {
      failures <- failures + 1L
      consecutive <- consecutive + 1L
      message("Detalle pendiente de reintento: ", row$code, " (", reason, ").")
      if (consecutive >= cfg$max_consecutive_detail_failures) {
        message("Pausa preventiva: demasiados fallos consecutivos de detalle.")
        deferred <- TRUE
        break
      }
      next
    }
    sb_request("mp_tenders", "PATCH", list(code = paste0("eq.", row$code)),
               detail_record(detail[[1]], cfg), "return=minimal")
    completed <- completed + 1L
    consecutive <- 0L
  }
  list(failures = failures, completed = completed, deferred = deferred,
       consecutive = consecutive)
}
fetch_details <- function(cfg, budget) {
  pending <- sb_rows(list(select = "code", detail_fetched_at = "is.null",
                         order = "last_detail_attempt_at.asc.nullsfirst,first_seen_at.asc,code.asc"),
                     cap = cfg$max_details_per_run)
  result <- process_detail_rows(pending, cfg, budget)
  result$pending <- length(sb_rows(list(select = "code", detail_fetched_at = "is.null",
                                        order = "code.asc")))
  result
}

oldest_pending_hours <- function() {
  rows <- sb_rows(list(select = "first_seen_at", detail_fetched_at = "is.null",
                       order = "first_seen_at.asc,code.asc"), cap = 1L)
  if (!length(rows)) return(0)
  # PostgREST devuelve ISO 8601 UTC; la parte de fecha/hora precede al offset.
  stamp <- as.POSIXct(substr(scalar(rows[[1]]$first_seen_at), 1, 19),
                     format = "%Y-%m-%dT%H:%M:%S", tz = "UTC")
  if (is.na(stamp)) stop("Fecha de pendiente inválida", call. = FALSE)
  max(0, as.numeric(difftime(Sys.time(), stamp, units = "hours")))
}

alert_text <- function(row) {
  reasons <- unlist(row$themes)
  paste0(if (!is.null(row$priority)) paste0("Prioridad: ", toupper(gsub("_", " ", row$priority)), "\n"),
         row$title, "\nCódigo: ", row$code, "\nOrganismo: ", row$buyer_name,
         "\nPublicación: ", scalar(row$publication_date, "No informada"),
         "\nCierre (hora Chile): ", scalar(row$closing_date, "No informado"),
         "\nEstado al consultar: ", row$status, "\nCoincidencia: ", paste(reasons, collapse = ", "),
         "\n", row$url)
}
send_ntfy <- function(row) {
  server <- sub("/+$", "", env_default("NTFY_SERVER", "https://ntfy.sh"))
  req <- httr2::request(server)
  token <- Sys.getenv("NTFY_TOKEN")
  if (nzchar(token)) req <- httr2::req_headers(req, Authorization = paste("Bearer", token))
  body <- list(topic = need_env("NTFY_TOPIC"), title = paste("Licitación:", toupper(gsub("_", " ", scalar(row$priority)))),
               priority = switch(scalar(row$priority), muy_alta = 4L, alta = 3L, media = 3L, 3L),
               message = alert_text(row), click = row$url)
  req <- httr2::req_body_json(req, body, auto_unbox = TRUE)
  req <- httr2::req_timeout(req, 30)
  # No retry automático al publicar: un timeout puede ocurrir después del envío.
  perform_safe(req, "ntfy", tries = 1)
  invisible(NULL)
}
email_message <- function(rows, from, to) {
  subject <- paste("Monitor de licitaciones:", length(rows), "oportunidad(es)")
  body <- paste(vapply(rows, alert_text, character(1)), collapse = "\n\n--------------------\n\n")
  encoded <- jsonlite::base64_enc(charToRaw(enc2utf8(body)))
  encoded <- gsub("(.{76})", "\\1\r\n", gsub("[\r\n]", "", encoded), perl = TRUE)
  paste0("From: ", from, "\r\nTo: ", to, "\r\nSubject: ", subject,
         "\r\nMIME-Version: 1.0\r\nContent-Type: text/plain; charset=UTF-8",
         "\r\nContent-Transfer-Encoding: base64\r\n\r\n", encoded, "\r\n")
}
send_email <- function(rows) {
  from <- need_env("EMAIL_FROM")
  to <- need_env("EMAIL_TO")
  tryCatch(curl::send_mail(mail_from = from, mail_rcpt = to,
    message = email_message(rows, from, to), smtp_server = need_env("SMTP_SERVER"),
    use_ssl = "force", username = need_env("SMTP_USERNAME"), password = need_env("SMTP_PASSWORD"),
    verbose = FALSE, timeout = 60),
    error = function(e) stop("Correo: envío SMTP fallido", call. = FALSE))
  invisible(NULL)
}
deliver_channel <- function(channel, rows, sender, marker, batch_size = 1L) {
  failures <- 0L
  for (batch in split_batches(rows, batch_size)) {
    sent <- tryCatch({ sender(unname(batch)); TRUE }, error = function(e) FALSE)
    if (!sent) {
      failures <- failures + 1L
      message("Envío pendiente en ", channel, ": ", length(batch), " licitación(es).")
      next
    }
    # Si esta escritura falla, detenerse: el envío ya pudo haberse recibido.
    marker(channel, vapply(batch, function(x) x$code, character(1)))
  }
  failures
}
mark_sent <- function(channel, codes) {
  sb_request("mp_tenders", "PATCH", list(code = paste0("in.(", paste(codes, collapse = ","), ")")),
    setNames(list(utc_now()), paste0(channel, "_sent_at")), "return=minimal")
}
notify_pending <- function(cfg, active_codes = NULL) {
  failures <- 0L
  for (channel in names(cfg$channels)) {
    if (!isTRUE(cfg$channels[[channel]])) next
    query <- list(select = "*", matched = "eq.true", order = "first_seen_at.asc,code.asc")
    query[[paste0(channel, "_sent_at")]] <- "is.null"
    rows <- sb_rows(query)
    if (!is.null(active_codes)) rows <- Filter(function(row) row$code %in% active_codes, rows)
    # Revalidar incluso coincidencias históricas pendientes con las reglas nuevas.
    rows <- Filter(Negate(is.null), lapply(rows, function(row) {
      detail <- row$raw_detail
      if (is.null(detail)) return(NULL)
      match <- match_tender(detail, cfg)
      if (!match$matched || !is_open_tender(detail, cfg)) return(NULL)
      row$themes <- match$themes
      row$priority <- match$priority
      row
    }))
    sender <- if (channel == "ntfy") function(batch) send_ntfy(batch[[1]]) else send_email
    size <- if (channel == "email") cfg$email_batch_size else 1L
    failures <- failures + deliver_channel(channel, rows, sender, mark_sent, size)
    message("Canal ", channel, ": ", length(rows), " oportunidades procesadas.")
  }
  failures
}
run_monitor <- function(cfg = load_config()) {
  validate_credentials(cfg)
  today <- chile_today(cfg)
  budget <- reserve_budget(cfg, today)
  discovery_failed <- tryCatch({ discover(cfg, budget, today); FALSE },
    mp_budget = function(e) { message("Listados pendientes por presupuesto."); TRUE },
    mp_retryable = function(e) {
      message("Consulta de listados incompleta: ", conditionMessage(e), "."); TRUE
    })
  details <- fetch_details(cfg, budget)
  notification_failures <- notify_pending(cfg)
  age <- if (details$pending > 0L) oldest_pending_hours() else 0
  message("Solicitudes MP: ", budget$used, "; detalles completados: ", details$completed,
          "; fallos de detalle: ", details$failures, "; detalles aún pendientes: ", details$pending,
          "; antigüedad máxima (horas): ", round(age, 1),
          "; fallos de notificación: ", notification_failures)
  release_budget(budget)
  if (discovery_failed || notification_failures > 0L ||
      age >= cfg$max_pending_age_hours ||
      (details$completed == 0L && details$consecutive >= cfg$max_consecutive_detail_failures))
    stop("Ejecución crítica: listados, notificaciones o pendientes persistentes.", call. = FALSE)
  status <- if (details$pending > 0L || details$failures > 0L || details$deferred) "partial" else "success"
  invisible(list(status = status, details = details, oldest_pending_hours = age,
                 api_requests = budget$used))
}

# Modo semanal: la unidad de trabajo es una oportunidad que sigue abierta,
# no una cola histórica de compras que quizás ya fueron adjudicadas.
listing_close <- function(row, cfg) {
  close <- scalar(row$Fechas$FechaCierre, scalar(row$FechaCierre))
  if (!grepl("^\\d{4}-\\d{2}-\\d{2}[T ]\\d{2}:\\d{2}:\\d{2}(\\.\\d+)?$", close, perl = TRUE))
    return(as.POSIXct(NA_character_, tz = cfg$timezone))
  as.POSIXct(gsub("T", " ", substr(close, 1, 19), fixed = TRUE),
             format = "%Y-%m-%d %H:%M:%S", tz = cfg$timezone)
}
weekly_candidates <- function(rows, cfg, now = Sys.time()) {
  keep <- Filter(function(row) {
    status <- scalar(row$CodigoEstado)
    if (nzchar(status) && status != "5") return(FALSE)
    close <- listing_close(row, cfg)
    if (!is.na(close) && close <= now) return(FALSE)
    # Solo descartar títulos ya excluidos por la regla aprobada. La ausencia
    # de palabras clave positivas NO descarta: pueden aparecer en los ítems.
    if (matches_any(cfg$exclude_title, normalize_text(scalar(row$Nombre)))) return(FALSE)
    buyer <- row$Comprador %||% list()
    if (nzchar(scalar(buyer$NombreOrganismo)) && !institution_match(buyer, cfg)$eligible)
      return(FALSE)
    TRUE
  }, rows)
  codes <- vapply(keep, function(row) scalar(row$CodigoExterno), character(1))
  keep[!duplicated(codes)]
}
weekly_pending <- function(candidates) {
  if (!length(candidates)) return(list())
  codes <- vapply(candidates, function(row) scalar(row$CodigoExterno), character(1))
  # Paginación por grupos de códigos, no por la cola de todo el historial.
  pending <- unlist(lapply(split_batches(codes, 100), function(batch)
    sb_rows(list(select = "code", detail_fetched_at = "is.null",
                 code = paste0("in.(", paste(batch, collapse = ","), ")"),
                 order = "code.asc"))), recursive = FALSE)
  # Mantener primero los títulos que parecen relevantes, pero revisar también
  # los ambiguos para no perder oportunidades detectables solo en los ítems.
  order_codes <- vapply(candidates, function(row) scalar(row$CodigoExterno), character(1))
  unname(pending[order(match(vapply(pending, function(row) scalar(row$code), character(1)), order_codes))])
}
prioritize_candidates <- function(rows, cfg) {
  ranks <- vapply(rows, function(row) {
    title <- normalize_text(scalar(row$Nombre))
    themes <- names(cfg$themes)[vapply(cfg$themes, matches_any, logical(1), text = title)]
    match(theme_priority(themes, cfg), c("ninguna", "media", "alta", "muy_alta"))
  }, integer(1))
  rows[order(-ranks, seq_along(rows))]
}
weekly_status <- function(details, initial, notification_failures, cfg) {
  # Unos pocos detalles individuales no deben invalidar toda la consulta.
  # El denominador son los detalles nuevos/pendientes de ESTA semana.
  tolerance <- max(3L, floor(initial * cfg$weekly_max_pending_fraction))
  if (notification_failures > 0L ||
      details$consecutive >= cfg$max_consecutive_detail_failures ||
      details$pending > tolerance) return("failure")
  if (details$pending > 0L || details$deferred) "partial" else "success"
}
run_weekly_monitor <- function(cfg = load_config()) {
  validate_credentials(cfg)
  budget <- reserve_budget(cfg, chile_today(cfg))
  deadline <- as.numeric(Sys.time()) + cfg$weekly_max_minutes * 60
  # Si la instantánea activa falla, NO se envían alertas históricas ni se
  # reintentan compras cerradas. Error real para que Actions pueda detenerse.
  snapshot <- tryCatch(mp_get(list(estado = "activas"), cfg, budget),
    mp_retryable = function(e) { release_budget(budget); stop(e) },
    mp_budget = function(e) { release_budget(budget); stop(e) },
    mp_fatal = function(e) { release_budget(budget); stop(e) })
  candidates <- prioritize_candidates(weekly_candidates(snapshot, cfg), cfg)
  enqueue(candidates)
  pending <- weekly_pending(candidates)
  count <- length(pending)
  details <- process_detail_rows(head(pending, cfg$max_details_per_run), cfg, budget, deadline)
  details$pending <- count - details$completed
  if (count > cfg$max_details_per_run) details$deferred <- TRUE
  # Excluir también cierres ocurridos mientras se descargaban los detalles.
  active_codes <- vapply(weekly_candidates(snapshot, cfg), function(row)
    scalar(row$CodigoExterno), character(1))
  notification_failures <- notify_pending(cfg, active_codes)
  release_budget(budget)
  status <- weekly_status(details, count, notification_failures, cfg)
  message("Activas: ", length(snapshot), "; candidatas: ", length(candidates),
          "; detalles requeridos: ", count, "; completados: ", details$completed,
          "; pendientes activos: ", details$pending, "; fallos de detalle: ", details$failures,
          "; fallos de notificación: ", notification_failures, "; solicitudes API: ", budget$used)
  invisible(list(status = status, details = details, active = length(snapshot),
                 candidates = length(candidates), required_details = count,
                 notification_failures = notification_failures, api_requests = budget$used))
}
