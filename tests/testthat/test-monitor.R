cfg <- load_config("../../config/monitor.yml")
fixtures <- jsonlite::fromJSON("../../tests/fixtures.json", simplifyVector = FALSE)

testthat::test_that("Agencia también exige coincidencia temática", {
  result <- match_tender(fixtures[[1]], cfg)
  testthat::expect_false(result$matched)
  testthat::expect_true(result$is_agency)
  testthat::expect_true(result$eligible)
  changed <- fixtures[[1]]
  changed$Nombre <- "Evaluación de impacto"
  testthat::expect_identical(match_tender(changed, cfg)$priority, "muy_alta")
  changed$Comprador$RutUnidad <- NULL
  testthat::expect_true(match_tender(changed, cfg)$matched)
})
testthat::test_that("Instituciones admiten variantes y excluyen compradores ajenos", {
  for (name in c("I MUNICIPALIDAD VALDIVIA", "Ilustre Municipalidad  de Sagrada Familia",
                 "Servicio Local de Educación Pública Aysén", "SERVICIO LOCAL DE EDUCACION DE CHINCHORRO",
                 "SUBSECRETARIA DEL MINISTERIO DE EDUCACION PUBLICA", "Subsecretaría de Educación Superior")) {
    detail <- fixtures[[2]]
    detail$Comprador$NombreOrganismo <- name
    testthat::expect_true(match_tender(detail, cfg)$matched)
  }
  for (name in c("Instituto Nacional de Estadísticas", "Universidad Pública",
                 "Asociación de Municipalidades", "Asociación de Municipalidad de Ejemplo")) {
    detail <- fixtures[[2]]
    detail$Comprador$NombreOrganismo <- name
    testthat::expect_false(match_tender(detail, cfg)$matched)
  }
})
testthat::test_that("Prioridad máxima y coincidencias en ítems", {
  testthat::expect_setequal(match_tender(fixtures[[2]], cfg)$themes,
                          c("estadistica", "encuestas", "muestreo", "investigacion_social"))
  testthat::expect_identical(match_tender(fixtures[[2]], cfg)$priority, "muy_alta")
  testthat::expect_true("psicometria" %in% match_tender(fixtures[[3]], cfg)$themes)
  testthat::expect_false(match_tender(fixtures[[4]], cfg)$matched)
  testthat::expect_true("psicometria" %in% match_tender(fixtures[[5]], cfg)$themes)
  detail <- fixtures[[2]]
  detail$Nombre <- "Curso de análisis de datos"
  detail$Descripcion <- "Capacitación en estadística"
  testthat::expect_identical(match_tender(detail, cfg)$priority, "media")
  detail$Nombre <- "Estudio de opinión de adolescentes"
  detail$Descripcion <- ""
  testthat::expect_identical(match_tender(detail, cfg)$priority, "alta")
  detail$Nombre <- "Servicio de asesoría en medición de aprendizajes"
  testthat::expect_identical(match_tender(detail, cfg)$priority, "muy_alta")
})
testthat::test_that("Exclusiones contextuales evitan compras ajenas", {
  detail <- fixtures[[2]]
  for (title in c("Plan de datos para encuesta ENE", "Compra de computadores",
                  "Muestreo de aguas", "Estudio de mecánica de suelos",
                  "Arriendo gabinete psicotécnico", "Adquisición de instrumentos psicométricos")) {
    detail$Nombre <- title
    testthat::expect_false(match_tender(detail, cfg)$matched)
  }
})
testthat::test_that("Solo se entregan oportunidades publicadas con cierre futuro", {
  detail <- fixtures[[2]]
  detail$Estado <- "Publicada"
  detail$Fechas <- list(FechaCierre = "2026-12-20T12:00:00")
  now <- as.POSIXct("2026-12-19 12:00:00", tz = cfg$timezone)
  testthat::expect_true(is_open_tender(detail, cfg, now))
  detail$CodigoEstado <- 8
  testthat::expect_false(is_open_tender(detail, cfg, now))
  detail$CodigoEstado <- 5
  detail$Fechas$FechaCierre <- "2026-12-18T12:00:00"
  testthat::expect_false(is_open_tender(detail, cfg, now))
  detail$Fechas$FechaCierre <- NULL
  testthat::expect_false(is_open_tender(detail, cfg, now))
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
