#!/usr/bin/env Rscript
options(warn = 1)
if (file.exists(".Renviron")) readRenviron(".Renviron")
source("R/monitor.R", encoding = "UTF-8")
tryCatch({
  result <- run_monitor()
  if (identical(result$status, "partial")) {
    message("PARTIAL SUCCESS: pendientes conservados para la próxima ejecución.")
    if (identical(Sys.getenv("GITHUB_ACTIONS"), "true"))
      cat("::warning::Monitor parcial: revisar pendientes y antigüedad en los logs.\n")
  } else message("SUCCESS: monitor completado.")
  summary <- Sys.getenv("GITHUB_STEP_SUMMARY")
  if (nzchar(summary)) cat("## Monitor: ", toupper(result$status),
    "\n\n- Solicitudes API: ", result$api_requests,
    "\n- Detalles completados: ", result$details$completed,
    "\n- Detalles pendientes: ", result$details$pending,
    "\n- Antigüedad máxima (horas): ", round(result$oldest_pending_hours, 1), "\n",
    sep = "", file = summary, append = TRUE)
}, error = function(e) {
  # No imprimir errores arbitrarios de bibliotecas: pueden contener credenciales.
  if (inherits(e, "mp_fatal") || startsWith(conditionMessage(e), "Falta configurar ") ||
      startsWith(conditionMessage(e), "Ejecución crítica:")) message(conditionMessage(e))
  message("FAILURE: revisar configuración, conectividad y tareas pendientes.")
  quit(status = 1)
})
