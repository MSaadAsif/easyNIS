nis_cohort_membership <- function(cohort, saved, call) {
  missing <- rlang::quo_is_missing(cohort)
  if (saved && !missing) {
    cli::cli_abort("Omit `cohort` when using a saved cohort.", call = call)
  }
  if (saved) {
    return(rlang::quo(.in_cohort))
  }
  if (missing) {
    cli::cli_abort("Supply a `cohort` expression for the source sample.", call = call)
  }
  nis_design_cohort_expr(cohort, call)
}

nis_saved_cohort <- function(query, call) {
  definition <- nis_open_source_info(query)$cohort
  if (is.null(definition)) {
    return(NULL)
  }
  if (is.na(definition)) {
    cli::cli_abort("Open a saved cohort separately from other datasets.", call = call)
  }
  if (!".in_cohort" %in% nis_names(query)) {
    cli::cli_abort("Keep the `.in_cohort` membership column in a saved cohort query.", call = call)
  }
  definition
}

nis_open_cohort_definition <- function(con, paths) {
  # Group by path so duplicate footer entries cannot mask an unmarked part.
  markers <- DBI::dbGetQuery(
    con,
    paste0(
      "SELECT file_name, CASE WHEN count(*) = 1 THEN first(value::VARCHAR) END AS definition FROM parquet_kv_metadata(",
      nis_parquet_paths(con, paths),
      ") WHERE key = 'easyNIS_cohort'::BLOB GROUP BY file_name"
    )
  )
  if (nrow(markers) == 0L) {
    return(NULL)
  }
  definitions <- unique(markers$definition)
  if (!setequal(markers$file_name, paths) || length(definitions) != 1L) {
    return(NA_character_)
  }
  definitions[[1L]]
}
