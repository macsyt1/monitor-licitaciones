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
                  "daily_api_budget", "email_batch_size")) {
    value <- cfg[[field]]
    if (length(value) != 1L || !is.numeric(value) || is.na(value) ||
        value < 1 || value != floor(value)) stop("Configuración inválida: ", field)
  }
  if (!cfg$timezone %in% OlsonNames()) stop("Zona horaria inválida")
  if (cfg$daily_api_budget > 9000 || cfg$max_api_requests_per_run > cfg$daily_api_budget)
    stop("El presupuesto debe ser <= 9000 solicitudes diarias")
  if (cfg$overlap_days < 0 || cfg$request_delay_seconds < 0) stop("Configuración inválida")
  if (!setequal(names(cfg$channels), c("ntfy", "email")) ||
      !all(vapply(cfg$channels, function(x) is.logical(x) && length(x) == 1 && !is.na(x), logical(1))))
    stop("channels debe definir ntfy y email con true/false")
  for (patterns in cfg$themes) for (p in patterns) grepl(p, "", perl = TRUE)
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
reserve_budget <- function(cfg, today) {
  prior <- state_get("api_budget")
  used <- if (identical(scalar(prior$date), as.character(today))) as.integer(prior$reserved) else 0L
  available <- max(0L, cfg$daily_api_budget - used)
  reserved <- min(cfg$max_api_requests_per_run, available)
  # Reserva conservadora antes de consultar. También cubre un proceso abortado.
  state_set("api_budget", list(date = as.character(today), reserved = used + reserved))
  budget <- new.env(parent = emptyenv())
  budget$remaining <- reserved
  budget$used <- 0L
  budget$day <- today
  budget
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
  req <- httr2::req_timeout(req, 45)
  for (attempt in 1:3) {
    if (!identical(chile_today(cfg), budget$day))
      stop("Cambió el día en Chile; reanudar en una nueva ejecución", call. = FALSE)
    if (budget$remaining <= 0) stop("Presupuesto API agotado", call. = FALSE)
    budget$remaining <- budget$remaining - 1L
    budget$used <- budget$used + 1L
    Sys.sleep(cfg$request_delay_seconds)
    result <- tryCatch({
      response <- perform_safe(req, "Mercado Público", tries = 1)
      validate_listing(httr2::resp_body_json(response, simplifyVector = FALSE))
    }, error = function(e) NULL)
    if (!is.null(result)) return(result)
    if (attempt < 3) Sys.sleep(attempt)
  }
  stop("Mercado Público: consulta fallida o respuesta inválida", call. = FALSE)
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

match_tender <- function(detail, cfg) {
  buyer <- detail$Comprador %||% list()
  rut <- normalize_rut(buyer$RutUnidad)
  name <- normalize_text(scalar(buyer$NombreOrganismo))
  agency <- rut %in% vapply(cfg$agency_ruts, normalize_rut, character(1)) ||
    (!nzchar(rut) && name %in% vapply(cfg$agency_names, normalize_text, character(1)))
  items <- lapply(detail$Items$Listado %||% list(), function(item)
    paste(scalar(item$NombreProducto), scalar(item$Descripcion)))
  text <- normalize_text(c(scalar(detail$Nombre), scalar(detail$Descripcion), unlist(items)))
  themes <- names(cfg$themes)[vapply(cfg$themes, function(patterns)
    any(vapply(patterns, function(p) grepl(p, text, perl = TRUE), logical(1))), logical(1))]
  list(is_agency = agency, themes = themes, matched = agency || length(themes) > 0)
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
fetch_details <- function(cfg, budget) {
  pending <- sb_rows(list(select = "code", detail_fetched_at = "is.null",
                         order = "last_detail_attempt_at.asc.nullsfirst,first_seen_at.asc,code.asc"),
                     cap = cfg$max_details_per_run)
  failures <- 0L
  for (row in pending) {
    if (budget$remaining <= 0) break
    sb_request("mp_tenders", "PATCH", list(code = paste0("eq.", row$code)),
               list(last_detail_attempt_at = utc_now()), "return=minimal")
    detail <- tryCatch(mp_get(list(codigo = row$code), cfg, budget), error = function(e) NULL)
    if (length(detail) != 1 || !identical(scalar(detail[[1]]$CodigoExterno), row$code) ||
        is.null(detail[[1]]$Comprador) || is.null(detail[[1]]$Descripcion)) {
      failures <- failures + 1L
      message("Detalle pendiente de reintento: ", row$code)
      next
    }
    sb_request("mp_tenders", "PATCH", list(code = paste0("eq.", row$code)),
               detail_record(detail[[1]], cfg), "return=minimal")
  }
  list(failures = failures, pending = length(sb_rows(list(select = "code", detail_fetched_at = "is.null"))))
}

alert_text <- function(row) {
  reasons <- c(if (isTRUE(row$is_agency)) "Agencia de Calidad de la Educación", unlist(row$themes))
  paste0(row$title, "\nCódigo: ", row$code, "\nOrganismo: ", row$buyer_name,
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
  body <- list(topic = need_env("NTFY_TOPIC"), title = "Nueva licitación de interés",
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
notify_pending <- function(cfg) {
  failures <- 0L
  for (channel in names(cfg$channels)) {
    if (!isTRUE(cfg$channels[[channel]])) next
    query <- list(select = "*", matched = "eq.true", order = "first_seen_at.asc,code.asc")
    query[[paste0(channel, "_sent_at")]] <- "is.null"
    rows <- sb_rows(query)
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
  discovery_failed <- tryCatch({ discover(cfg, budget, today); FALSE }, error = function(e) {
    message("Consulta de listados incompleta. Se retomará desde el checkpoint."); TRUE
  })
  details <- fetch_details(cfg, budget)
  notification_failures <- notify_pending(cfg)
  message("Solicitudes MP: ", budget$used, "; detalles aún pendientes: ", details$pending)
  if (discovery_failed || details$failures > 0 || details$pending > 0 || notification_failures > 0)
    stop("Ejecución parcial: hay tareas pendientes; revisar logs y volver a ejecutar.", call. = FALSE)
  invisible(TRUE)
}
