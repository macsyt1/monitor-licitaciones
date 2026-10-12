#!/usr/bin/env Rscript
options(warn = 1)
if (file.exists(".Renviron")) readRenviron(".Renviron")
source("R/monitor.R", encoding = "UTF-8")
tryCatch(run_monitor(), error = function(e) {
  # Solo se muestran errores controlados, sin imprimir requests ni credenciales.
  if (startsWith(conditionMessage(e), "Falta configurar ")) message(conditionMessage(e))
  message("Monitor detenido: revisar configuración, conectividad y tareas pendientes.")
  quit(status = 1)
})
