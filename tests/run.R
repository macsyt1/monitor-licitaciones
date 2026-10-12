source("R/monitor.R", encoding = "UTF-8")
testthat::test_dir("tests/testthat", reporter = "summary", stop_on_failure = TRUE)
