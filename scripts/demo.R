#!/usr/bin/env Rscript
# Demostración completamente local: no consulta APIs, no guarda ni envía alertas.
source("R/monitor.R", encoding = "UTF-8")
cfg <- load_config()
examples <- jsonlite::fromJSON("tests/fixtures.json", simplifyVector = FALSE)
for (detail in examples) {
  result <- match_tender(detail, cfg)
  cat(detail$CodigoExterno, "|", detail$Nombre, "\n")
  cat("  Alerta:", result$matched, "| Agencia:", result$is_agency,
      "| Prioridad:", result$priority, "| Temas:", paste(result$themes, collapse = ", "), "\n\n")
}
