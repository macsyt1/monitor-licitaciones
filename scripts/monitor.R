#!/usr/bin/env Rscript
options(warn = 1)
if (file.exists(".Renviron")) readRenviron(".Renviron")
source("R/monitor.R", encoding = "UTF-8")
tryCatch({
  result <- run_weekly_monitor()
  summary <- Sys.getenv("GITHUB_STEP_SUMMARY")
  if (nzchar(summary)) cat("## Monitor semanal: ", toupper(result$status),
    "\n\n- Licitaciones activas: ", result$active,
    "\n- Candidatas tras filtro preliminar: ", result$candidates,
    "\n- Solicitudes API: ", result$api_requests,
    "\n- Detalles requeridos: ", result$required_details,
    "\n- Detalles completados: ", result$details$completed,
    "\n- Detalles activos pendientes: ", result$details$pending,
    "\n- Fallos de detalle: ", result$details$failures,
    "\n- Fallos de notificación: ", result$notification_failures, "\n",
    sep = "", file = summary, append = TRUE)
  if (identical(result$status, "failure")) {
    message("FAILURE: cobertura insuficiente, caída sostenida o notificaciones fallidas.")
    quit(status = 1)
  }
  if (identical(result$status, "partial")) {
    message("PARTIAL SUCCESS: pendientes activos limitados, se revisarán si siguen abiertos.")
    if (identical(Sys.getenv("GITHUB_ACTIONS"), "true"))
      cat("::warning::Monitor parcial: revisar cobertura en el resumen.\n")
  } else message("SUCCESS: monitor semanal completado.")
}, error = function(e) {
  # No imprimir errores arbitrarios de bibliotecas: pueden contener credenciales.
  if (inherits(e, c("mp_fatal", "mp_retryable", "mp_budget")) ||
      startsWith(conditionMessage(e), "Falta configurar ")) message(conditionMessage(e))
  message("FAILURE: revisar configuración, conectividad o persistencia.")
  quit(status = 1)
})
