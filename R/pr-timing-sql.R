timing_query_sql <- function(data, specs, columns, name, relation, window, missing_day) {
  con <- dbplyr::remote_con(data)
  flags <- nis_internal_names(data, c(columns, name), paste0(".nis_timing_flag_", seq_along(specs)))
  reserved <- c(columns, name, flags)
  source <- dbplyr::sql_render(data)
  for (i in seq_along(specs)) {
    source <- timing_system_sql(data, con, source, specs[[i]], reserved, flags[[i]], relation, window, missing_day)
  }
  fields <- DBI::dbQuoteIdentifier(con, columns)
  flag <- paste(DBI::dbQuoteIdentifier(con, flags), collapse = " OR ")
  sprintf(
    "SELECT %s, (%s) AS %s FROM (\n%s\n) AS timing_flags",
    paste(fields, collapse = ", "),
    flag,
    DBI::dbQuoteIdentifier(con, name),
    source
  )
}

timing_system_sql <- function(data, con, source, spec, reserved, flag, relation, window, missing_day) {
  layout <- spec$layout
  slots <- lapply(timing_slots(data, layout, reserved), function(ids) DBI::dbQuoteIdentifier(con, ids))
  index <- slots$index
  outcome <- slots$outcome
  days <- slots$days
  earliest <- slots$earliest
  match <- lapply(spec$rules, function(rule) nis_code_match_sql(con, rule, layout$procedure))
  usable <- nis_prday_day_sql(con, layout$day, nonnegative = TRUE)
  if (missing_day == "assume_same_day") {
    usable <- sprintf("COALESCE(%s, 0)", usable)
  }
  fields <- sprintf("%s AS %s", c(match[[1L]], match[[2L]], usable), c(index, outcome, days))
  candidates <- sprintf("CASE WHEN %s THEN %s END", index, days)
  result <- timing_result_sql(index, outcome, days, earliest, relation, window, missing_day)
  result <- nis_code_eligible_sql(con, spec$eligibility, result)
  sprintf(
    paste(
      "SELECT * EXCLUDE (%s), %s AS %s",
      "FROM (SELECT *, LEAST(%s) AS %s",
      "FROM (SELECT *, %s FROM (\n%s\n) AS timing_source) AS timing_slots) AS timing_index"
    ),
    paste(c(index, outcome, days, earliest), collapse = ", "),
    result,
    DBI::dbQuoteIdentifier(con, flag),
    paste(candidates, collapse = ", "),
    earliest,
    paste(fields, collapse = ", "),
    source
  )
}

timing_result_sql <- function(index, outcome, days, earliest, relation, window, missing_day) {
  disjunction <- function(terms) paste(terms, collapse = " OR ")
  comparison <- timing_relation_sql(days, earliest, relation, window)
  hits <- sprintf("(%s AND %s)", outcome, comparison)
  unknown_day <- function(i, o, day) sprintf("((%s OR %s) AND %s IS NULL)", i, o, day)
  conditions <- timing_result_conditions(index, outcome, days, hits, missing_day, unknown_day)
  success <- sprintf("COALESCE(%s, FALSE)", disjunction(conditions$hits))
  if (is.null(conditions$pending)) {
    return(success)
  }
  pending <- sprintf("(%s)", vapply(conditions$pending, disjunction, character(1)))
  sprintf("CASE WHEN %s THEN TRUE WHEN %s THEN NULL ELSE FALSE END", success, paste(pending, collapse = " AND "))
}

timing_relation_sql <- function(days, earliest, relation, window) {
  if (relation == "within_days") {
    return(sprintf("(%s - %s) BETWEEN 0 AND %d", days, earliest, window))
  }
  sprintf("%s %s %s", days, timing_relation_operator[[relation]], earliest)
}
