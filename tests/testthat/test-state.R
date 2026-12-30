# Dobles de los servicios externos: prueban recuperación sin acceso a cuentas.
cfg <- load_config("../../config/monitor.yml")
fixtures <- jsonlite::fromJSON("../../tests/fixtures.json", simplifyVector = FALSE)
with_monitor_mocks <- function(mocks, code) {
  env <- environment(run_monitor)
  originals <- lapply(names(mocks), get, envir = env)
  names(originals) <- names(mocks)
  on.exit(for (name in names(originals)) assign(name, originals[[name]], envir = env))
  for (name in names(mocks)) assign(name, mocks[[name]], envir = env)
  force(code)
}

testthat::test_that("Paginación consulta más de mil filas sin saltarlas", {
  records <- lapply(1:1201, function(i) list(code = paste0("DEMO-", i)))
  pages <- integer()
  with_monitor_mocks(list(sb_request = function(table, method = "GET", query = list(), ...) {
    offset <- query$offset
    pages <<- c(pages, offset)
    if (offset >= length(records)) return(list())
    records[seq(offset + 1, min(offset + query$limit, length(records)))]
  }), {
    result <- sb_rows(list(select = "code"))
    testthat::expect_length(result, 1201)
    testthat::expect_equal(pages, c(0, 500, 1000))
    testthat::expect_equal(result[[1201]]$code, "DEMO-1201")
  })
})
testthat::test_that("Checkpoint avanza solo después de guardar códigos", {
  calls <- character()
  with_monitor_mocks(list(
    state_get = function(key) NULL,
    mp_get = function(query, cfg, budget) { calls <<- c(calls, paste0("list:", query$fecha)); fixtures[1] },
    enqueue = function(rows) {
      calls <<- c(calls, "save")
      if (sum(calls == "save") == 2) stop("DB caída")
    },
    state_set = function(key, value) calls <<- c(calls, paste0("checkpoint:", value))
  ), {
    testthat::expect_error(discover(cfg, new.env(), as.Date("2026-10-12")), "DB caída")
    testthat::expect_equal(calls,
      c("list:10102026", "save", "checkpoint:2026-10-10", "list:11102026", "save"))
  })
})
testthat::test_that("Detalle fallido sigue pendiente aunque el siguiente se guarde", {
  writes <- list()
  budget <- new.env()
  budget$remaining <- 10L
  budget$day <- chile_today(cfg)
  budget$used <- 0L
  with_monitor_mocks(list(
    sb_rows = function(query, cap = Inf) {
      if (identical(query$select, "code") && is.infinite(cap)) return(list(list(code = "DEMO-1-LE26")))
      list(list(code = "DEMO-1-LE26"), list(code = "DEMO-2-LE26"))
    },
    mp_get = function(query, cfg, budget) {
      budget$used <- budget$used + 1L
      if (query$codigo == "DEMO-1-LE26") stop(mp_condition("API caída")) else fixtures[2]
    },
    sb_request = function(table, method, query, body, prefer) writes[[length(writes) + 1]] <<- body
  ), {
    testthat::expect_message(result <- fetch_details(cfg, budget), "pendiente")
    testthat::expect_equal(result$pending, 1L)
    testthat::expect_equal(result$failures, 1L)
    testthat::expect_length(writes, 3)
    testthat::expect_null(writes[[1]]$detail_fetched_at)
    testthat::expect_true(writes[[3]]$matched)
  })
})
testthat::test_that("Reserva diaria limita una segunda ejecución manual", {
  prior <- list(date = "2026-10-12", reserved = 8000)
  with_monitor_mocks(list(
    state_get = function(key) prior,
    state_set = function(key, value) prior <<- value
  ), {
    budget <- reserve_budget(cfg, as.Date("2026-10-12"))
    testthat::expect_equal(budget$remaining, 1000)
    testthat::expect_equal(prior$reserved, 9000)
    testthat::expect_equal(reserve_budget(cfg, as.Date("2026-10-12"))$remaining, 0)
    testthat::expect_equal(reserve_budget(cfg, as.Date("2026-10-13"))$remaining, 8000)
  })
})

testthat::test_that("Cambio de día renueva reserva sin exceder el límite por ejecución", {
  day <- as.Date("2026-12-15")
  prior <- NULL
  with_monitor_mocks(list(chile_today = function(cfg) day,
    state_get = function(key) prior,
    state_set = function(key, value) prior <<- value), {
    budget <- reserve_budget(cfg, day)
    budget$used <- budget$day_used <- 53L
    budget$remaining <- budget$remaining - 53L
    day <- day + 1L
    testthat::expect_message(ok <- budget_available(cfg, budget), "Nuevo día")
    testthat::expect_true(ok)
    testthat::expect_equal(budget$remaining, 7947)
    testthat::expect_equal(budget$used, 53L)
    testthat::expect_equal(budget$day_used, 0L)
    testthat::expect_equal(prior$reserved, 7947)
    budget$day_used <- 10L
    release_budget(budget)
    testthat::expect_equal(prior$reserved, 10)
  })
})
testthat::test_that("Sin presupuesto no se registran intentos ficticios", {
  budget <- new.env()
  budget$day <- chile_today(cfg)
  budget$remaining <- 0L
  budget$used <- 0L
  with_monitor_mocks(list(
    sb_rows = function(query, cap = Inf) list(list(code = "DEMO-1")),
    sb_request = function(...) stop("No debe escribir"),
    mp_get = function(...) stop("No debe consultar")
  ), {
    result <- fetch_details(cfg, budget)
    testthat::expect_true(result$deferred)
    testthat::expect_equal(result$pending, 1L)
    testthat::expect_equal(result$failures, 0L)
  })
})
testthat::test_that("Agotamiento entre consultas no registra intento ficticio", {
  budget <- new.env()
  budget$day <- chile_today(cfg)
  budget$remaining <- 1L
  budget$used <- 0L
  with_monitor_mocks(list(
    sb_rows = function(query, cap = Inf) list(list(code = "DEMO-1")),
    sb_request = function(...) stop("No debe escribir"),
    mp_get = function(...) stop(mp_condition("Presupuesto agotado", "mp_budget"))
  ), {
    result <- fetch_details(cfg, budget)
    testthat::expect_true(result$deferred)
    testthat::expect_equal(result$failures, 0L)
  })
})
testthat::test_that("Resultados parciales y errores críticos se distinguen", {
  details <- list(failures = 1L, completed = 30L, pending = 1L, deferred = FALSE, consecutive = 1L)
  age <- 1
  notify <- 0L
  with_monitor_mocks(list(
    validate_credentials = function(cfg) TRUE,
    reserve_budget = function(cfg, today) { b <- new.env(); b$used <- 45L; b },
    discover = function(...) NULL,
    fetch_details = function(...) details,
    notify_pending = function(...) notify,
    oldest_pending_hours = function() age,
    release_budget = function(...) NULL
  ), {
    testthat::expect_identical(suppressMessages(run_monitor(cfg))$status, "partial")
    age <- 73
    testthat::expect_error(suppressMessages(run_monitor(cfg)), "crítica")
    age <- 1
    notify <- 1L
    testthat::expect_error(suppressMessages(run_monitor(cfg)), "crítica")
    notify <- 0L
    details$pending <- details$failures <- details$consecutive <- 0L
    testthat::expect_identical(suppressMessages(run_monitor(cfg))$status, "success")
    details$pending <- details$failures <- details$consecutive <- 10L
    details$completed <- 0L
    testthat::expect_error(suppressMessages(run_monitor(cfg)), "crítica")
  })
})
testthat::test_that("API reintenta errores transitorios y no filtra credenciales", {
  budget <- new.env()
  budget$day <- chile_today(cfg)
  budget$remaining <- 5L
  budget$used <- budget$day_used <- 0L
  calls <- 0L
  with_monitor_mocks(list(
    need_env = function(name) "ticket-ficticio",
    mp_attempt = function(req) {
      calls <<- calls + 1L
      if (calls == 1L) list(reason = "HTTP 503", fatal = FALSE, retry = TRUE)
      else list(rows = list())
    }
  ), {
    testthat::expect_length(mp_get(list(fecha = "15122026"), cfg, budget), 0L)
    testthat::expect_equal(budget$used, 2L)
    testthat::expect_equal(calls, 2L)
  })
  with_monitor_mocks(list(
    need_env = function(name) "ticket-ficticio",
    mp_attempt = function(req) list(reason = "HTTP 401", fatal = TRUE, retry = FALSE)
  ), {
    testthat::expect_error(mp_get(list(fecha = "15122026"), cfg, budget), "HTTP 401", class = "mp_fatal")
    testthat::expect_equal(budget$used, 3L)
  })
})

testthat::test_that("Instantánea semanal descarta cierres, estados y exclusiones explícitas", {
  make <- function(code, title, state = 5, close = "2030-01-08T12:00:00", buyer = NULL)
    list(CodigoExterno = code, Nombre = title, CodigoEstado = state, FechaCierre = close, Comprador = buyer)
  rows <- list(make("A", "Servicio de asesoría"),
               make("B", "Evaluación de impacto"),
               make("C", "Estadística", close = "2029-12-30T12:00:00"),
               make("D", "Encuestas", state = 8),
               make("E", "Compra de computadores"),
               make("F", "Encuestas", buyer = list(NombreOrganismo = "Instituto Nacional de Estadísticas")),
               make("G", "Servicio de evaluación", close = NULL),
               make("B", "Evaluación de impacto"))
  now <- as.POSIXct("2030-01-01 10:00:00", tz = cfg$timezone)
  candidates <- weekly_candidates(rows, cfg, now)
  testthat::expect_equal(vapply(candidates, function(row) row$CodigoExterno, ""), c("A", "B", "G"))
  ranked <- prioritize_candidates(candidates, cfg)
  testthat::expect_identical(ranked[[1]]$CodigoExterno, "B")
  testthat::expect_length(weekly_candidates(list(), cfg, now), 0)
  testthat::expect_length(prioritize_candidates(list(), cfg), 0)
})
testthat::test_that("Los detalles semanales se limitan a códigos activos y al orden de prioridad", {
  candidates <- list(list(CodigoExterno = "B"), list(CodigoExterno = "A"))
  with_monitor_mocks(list(sb_rows = function(query, cap = Inf) {
    testthat::expect_identical(query$detail_fetched_at, "is.null")
    testthat::expect_identical(query$code, "in.(B,A)")
    list(list(code = "A"), list(code = "B"))
  }), {
    testthat::expect_identical(vapply(weekly_pending(candidates), function(row) row$code, ""),
      c("B", "A"))
    testthat::expect_length(weekly_pending(list()), 0)
  })
})
testthat::test_that("Cobertura semanal diferencia incidentes aislados de fallos críticos", {
  details <- list(pending = 0, consecutive = 0, deferred = FALSE)
  testthat::expect_identical(weekly_status(details, 100, 0, cfg), "success")
  details$pending <- 5
  testthat::expect_identical(weekly_status(details, 100, 0, cfg), "partial")
  details$pending <- 6
  testthat::expect_identical(weekly_status(details, 100, 0, cfg), "failure")
  details$pending <- 1
  details$consecutive <- 10
  testthat::expect_identical(weekly_status(details, 100, 0, cfg), "failure")
  details$consecutive <- 0
  testthat::expect_identical(weekly_status(details, 100, 1, cfg), "failure")
})
testthat::test_that("Modo semanal no reintenta históricos ni alerta si falla el listado", {
  row <- list(CodigoExterno = "LIVE", Nombre = "Evaluación de impacto", CodigoEstado = 5,
              FechaCierre = "2099-01-01T10:00:00")
  b <- new.env()
  b$used <- 1L
  saved <- notified <- NULL
  released <- 0L
  mocks <- list(
    validate_credentials = function(...) NULL,
    reserve_budget = function(...) b,
    mp_get = function(query, ...) {
      testthat::expect_identical(query, list(estado = "activas"))
      list(row)
    },
    enqueue = function(rows) saved <<- rows,
    weekly_pending = function(candidates) {
      testthat::expect_identical(candidates, list(row))
      list(list(code = "LIVE"))
    },
    process_detail_rows = function(pending, cfg, budget, deadline) {
      testthat::expect_identical(pending, list(list(code = "LIVE")))
      testthat::expect_true(deadline > as.numeric(Sys.time()))
      list(completed = 1L, failures = 0L, deferred = FALSE, consecutive = 0L)
    },
    notify_pending = function(cfg, active_codes) { notified <<- active_codes; 0L },
    release_budget = function(...) released <<- released + 1L
  )
  with_monitor_mocks(mocks, {
    result <- suppressMessages(run_weekly_monitor(cfg))
    testthat::expect_identical(result$status, "success")
    testthat::expect_identical(saved, list(row))
    testthat::expect_identical(notified, "LIVE")
    testthat::expect_equal(released, 1L)
  })
  mocks$mp_get <- function(...) stop(mp_condition("HTTP 503"))
  mocks$enqueue <- mocks$notify_pending <- function(...) stop("No debe procesar")
  with_monitor_mocks(mocks, {
    testthat::expect_error(run_weekly_monitor(cfg), "HTTP 503", class = "mp_retryable")
    testthat::expect_equal(released, 2L)
  })
})
testthat::test_that("Un plazo de descarga vencido no consume peticiones", {
  with_monitor_mocks(list(budget_available = function(...) stop("No debe consultar")), {
    result <- process_detail_rows(list(list(code = "LIVE")), cfg, new.env(), deadline = 0)
    testthat::expect_true(result$deferred)
    testthat::expect_equal(result$completed, 0L)
  })
})
testthat::test_that("Notificaciones semanales no usan códigos fuera del listado activo", {
  detail <- fixtures[[2]]
  detail$Estado <- "Publicada"
  detail$CodigoEstado <- 5
  detail$Fechas <- list(FechaCierre = "2099-01-01T10:00:00")
  row <- c(list(code = "LIVE"), detail_record(detail, cfg))
  sent <- character()
  with_monitor_mocks(list(
    sb_rows = function(...) list(row),
    send_ntfy = function(row) sent <<- c(sent, row$code),
    mark_sent = function(...) NULL
  ), {
    testthat::expect_equal(notify_pending(cfg, active_codes = character()), 0L)
    testthat::expect_length(sent, 0L)
    testthat::expect_equal(notify_pending(cfg, active_codes = "LIVE"), 0L)
    testthat::expect_identical(sent, "LIVE")
  })
})
