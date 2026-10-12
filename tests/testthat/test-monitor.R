cfg <- load_config("../../config/monitor.yml")
fixtures <- jsonlite::fromJSON("../../tests/fixtures.json", simplifyVector = FALSE)

testthat::test_that("Agencia se monitorea sin exigir temas", {
  result <- match_tender(fixtures[[1]], cfg)
  testthat::expect_true(result$matched)
  testthat::expect_true(result$is_agency)
  testthat::expect_length(result$themes, 0)
  changed <- fixtures[[1]]
  changed$Comprador$RutUnidad <- "61980230-6"
  testthat::expect_true(match_tender(changed, cfg)$is_agency)
})
testthat::test_that("Filtros nacionales usan tildes, título, descripción e ítems", {
  testthat::expect_setequal(match_tender(fixtures[[2]], cfg)$themes,
                          c("estadistica", "encuestas", "muestreo"))
  testthat::expect_setequal(match_tender(fixtures[[3]], cfg)$themes,
                          c("psicometria", "metodologias"))
  testthat::expect_false(match_tender(fixtures[[4]], cfg)$matched)
  testthat::expect_true("psicometria" %in% match_tender(fixtures[[5]], cfg)$themes)
  other <- fixtures[[4]]
  other$Descripcion <- "Material solicitado para la Agencia de Calidad de la Educación"
  testthat::expect_false(match_tender(other, cfg)$is_agency)
  other$Comprador$RutUnidad <- NULL
  other$Comprador$NombreOrganismo <- "AGENCIA DE CALIDAD DE LA EDUCACION"
  testthat::expect_true(match_tender(other, cfg)$is_agency)
  other$Comprador$RutUnidad <- "60000000-0"
  testthat::expect_false(match_tender(other, cfg)$is_agency)
})
testthat::test_that("Respuestas vacías y listados truncados se distinguen", {
  testthat::expect_length(validate_listing(list(Cantidad = 0, Listado = list())), 0)
  testthat::expect_length(validate_listing(list(Cantidad = 0, Listado = NULL)), 0)
  testthat::expect_error(validate_listing(list(Cantidad = 1, Listado = list())), "incompleto")
  testthat::expect_error(validate_listing(list(Codigo = 10500, Mensaje = "Error")), "Cantidad")
})
testthat::test_that("Checkpoint recupera días perdidos y solapa el día parcial", {
  today <- as.Date("2026-10-12")
  testthat::expect_equal(discovery_dates(NULL, today, cfg), seq(today - 2, today, by = "day"))
  testthat::expect_equal(discovery_dates("2026-10-07", today, cfg),
                        seq(as.Date("2026-10-05"), today, by = "day"))
})
testthat::test_that("Canales independientes reintentan solo envíos fallidos", {
  remaining <- c("DEMO-1", "DEMO-2")
  rows <- lapply(remaining, function(code) list(code = code))
  received <- character()
  sender <- function(batch) {
    code <- batch[[1]]$code
    if (code == "DEMO-2") stop("fallo simulado")
    received <<- c(received, code)
  }
  marker <- function(channel, codes) remaining <<- setdiff(remaining, codes)
  testthat::expect_message(failures <- deliver_channel("ntfy", rows, sender, marker), "pendiente")
  testthat::expect_equal(failures, 1L)
  testthat::expect_equal(remaining, "DEMO-2")
  retry <- lapply(remaining, function(code) list(code = code))
  testthat::expect_equal(deliver_channel("ntfy", retry, function(batch)
    received <<- c(received, batch[[1]]$code), marker), 0L)
  testthat::expect_equal(received, c("DEMO-1", "DEMO-2"))
  testthat::expect_length(remaining, 0)
  email_sent <- character()
  deliver_channel("email", rows, function(batch) NULL,
    function(channel, codes) email_sent <<- c(email_sent, codes), 30L)
  testthat::expect_setequal(email_sent, c("DEMO-1", "DEMO-2"))
})
testthat::test_that("Fallo al registrar un envío detiene el canal", {
  testthat::expect_error(deliver_channel("ntfy", list(list(code = "DEMO-1")),
    function(batch) NULL, function(channel, codes) stop("DB caída")), "DB caída")
})
testthat::test_that("Correo conserva caracteres españoles y líneas MIME", {
  row <- c(list(code = "DEMO-2"), detail_record(fixtures[[2]], cfg))
  message <- email_message(list(row), "from@example.org", "to@example.org")
  body <- strsplit(message, "\r\n\r\n", fixed = TRUE)[[1]][2]
  decoded <- rawToChar(jsonlite::base64_dec(gsub("[\r\n]", "", body)))
  testthat::expect_match(decoded, "Estudio de bienestar", fixed = TRUE)
  testthat::expect_match(decoded, "estadistica", fixed = TRUE)
  testthat::expect_true(all(nchar(strsplit(body, "\r\n", fixed = TRUE)[[1]]) <= 76))
})
