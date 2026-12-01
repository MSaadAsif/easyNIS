# Most fixtures are small. Reserve parallelism for test files and let
# resource tests set their own DuckDB workload options.
withr::local_options(
  easyNIS.duckdb_config = list(threads = 1L),
  .local_envir = testthat::teardown_env()
)
