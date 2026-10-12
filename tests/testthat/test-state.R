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
  with_monitor_mocks(list(
    sb_rows = function(query, cap = Inf) {
      if (identical(query$select, "code") && is.infinite(cap)) return(list(list(code = "DEMO-1-LE26")))
      list(list(code = "DEMO-1-LE26"), list(code = "DEMO-2-LE26"))
    },
    mp_get = function(query, cfg, budget) {
      if (query$codigo == "DEMO-1-LE26") stop("API caída") else fixtures[2]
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
