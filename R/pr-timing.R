#' Flag procedure timing relative to an index procedure
#'
#' Flag an outcome procedure that falls within a specified time relation
#' to an index procedure.
#'
#' @details Each procedure uses the day from its corresponding PRDAY slot.
#' Use the prefix, full-code regular expression, and exact exclusion rules of
#' [nis_flag_pr()]. Timing compares slots within the same code system.
#' The earliest known index day is the reference. When either procedure is
#' absent, the flag is false. When both occur and a match cannot be
#' determined because a day is missing, non-finite, or negative, `missing_day` sets the
#' handling. The `within_days` window starts on the index day and includes
#' both endpoints.
#'
#' @template dot-data
#' @param index_pr Code definition for the index procedure, as in [nis_flag_pr()].
#' @param outcome_pr Code definition for the outcome procedure, as in [nis_flag_pr()].
#' @param name Single name for the new logical flag.
#' @param relation Timing relation: on_or_after, after, before, same_day, or
#'   within_days.
#' @param window Required non-negative integer for within_days; otherwise NULL.
#' @param missing_day How to handle unknown days: exclude returns FALSE,
#'   assume_same_day uses day 0, and indeterminate returns NA unless a
#'   determinate match is TRUE.
#' @param system Code system: icd10 uses I10_PR followed by a slot number;
#'   icd9 uses PR followed by a slot number. With `system = "both"`, supply
#'   named `icd9` and `icd10` definitions for each procedure.
#'
#' @return .data with the logical column named by name.
#' @family cohort-definition
#' @seealso [Define and save a cohort](https://msaadasif.github.io/easyNIS/articles/cohorts.html).
#' @export
#' @examples
#' nis <- nis_open(nis_example(2020)) |>
#'   dplyr::mutate(PRDAY1 = 0L, PRDAY2 = 1L) |>
#'   nis_flag_pr_timing("0270", "02L73", relation = "after")
#' nis |> dplyr::count(outcome_post_index) |> dplyr::collect()
nis_flag_pr_timing <- function(
  .data,
  index_pr,
  outcome_pr,
  name = "outcome_post_index",
  relation = c("on_or_after", "after", "before", "same_day", "within_days"),
  window = NULL,
  missing_day = c("exclude", "assume_same_day", "indeterminate"),
  system = c("icd10", "icd9", "both")
) {
  error_call <- rlang::current_call()
  relation <- match.arg(relation)
  missing_day <- match.arg(missing_day)
  system <- match.arg(system)
  data_names <- nis_names(.data)
  name <- timing_validate_name(name, .data, data_names, error_call)
  timing_validate_window(relation, window, error_call)
  if (relation == "within_days") {
    window <- as.integer(window)
  }
  specs <- timing_specs(.data, index_pr, outcome_pr, system, error_call)
  if (nis_is_duckdb(.data)) {
    sql <- timing_query_sql(.data, specs, data_names, name, relation, window, missing_day)
    return(nis_sql_mutate(.data, sql, c(data_names, name)))
  }
  timing_flag_frame(.data, specs, name, relation, window, missing_day)
}

timing_specs <- function(data, index_pr, outcome_pr, system, error_call) {
  if (system != "both") {
    return(list(timing_spec(data, index_pr, outcome_pr, system, error_call)))
  }
  index_pr <- nis_mixed_flag_definition(index_pr)
  outcome_pr <- nis_mixed_flag_definition(outcome_pr)
  lapply(c("icd9", "icd10"), function(era) {
    timing_spec(data, index_pr[[era]], outcome_pr[[era]], era, error_call)
  })
}

timing_flag_frame <- function(data, specs, name, relation, window, missing_day) {
  if (length(specs) == 1L) {
    return(timing_flag_frame_system(data, specs[[1L]], name, relation, window, missing_day))
  }
  flags <- nis_internal_names(data, c(nis_names(data), name), paste0(".nis_timing_flag_", seq_along(specs)))
  for (i in seq_along(specs)) {
    data <- timing_flag_frame_system(data, specs[[i]], flags[[i]], relation, window, missing_day)
  }
  result <- reduce_or(rlang::syms(flags))
  data |>
    dplyr::mutate(!!name := !!result) |>
    dplyr::select(-dplyr::all_of(flags))
}

timing_flag_frame_system <- function(data, spec, name, relation, window, missing_day) {
  reserved <- c(nis_names(data), name)
  slots <- timing_slots(data, spec$layout, reserved)
  fields <- timing_slot_fields(data, spec, slots, missing_day)
  index <- rlang::syms(slots$index)
  outcome <- rlang::syms(slots$outcome)
  days <- rlang::syms(slots$days)
  earliest <- timing_index_day(days, index)
  result <- timing_result(index, outcome, days, rlang::sym(slots$earliest), relation, window, missing_day)
  result <- nis_in_code_system(result, spec$eligibility)
  data |>
    dplyr::mutate(!!!fields) |>
    dplyr::mutate(!!slots$earliest := !!earliest) |>
    dplyr::mutate(!!name := !!result) |>
    dplyr::select(-dplyr::all_of(unlist(slots, use.names = FALSE)))
}

timing_spec <- function(data, index_pr, outcome_pr, system, error_call) {
  rules <- list(normalize_flag_definition(index_pr, "index_pr"), normalize_flag_definition(outcome_pr, "outcome_pr"))
  nis_validate_flag_rules(rules)
  data_names <- nis_names(data)
  layout <- nis_procedure_slots(data_names, system, error_call)
  if (!layout$has_days) {
    cli::cli_abort("No PRDAY<n> columns were found for procedure timing.", call = error_call)
  }

  list(layout = layout, rules = rules, eligibility = code_system_filter(data, data_names, "PR", system))
}

timing_validate_name <- function(name, data, data_names, error_call) {
  if (!is.character(name) || length(name) != 1L || is.na(name) || !nzchar(name)) {
    cli::cli_abort("name must be a single non-empty column name.", call = error_call)
  }
  name <- as.character(name)
  if (!identical(name, nis_internal_names(data, data_names, name))) {
    cli::cli_abort("name must not replace an existing column.", call = error_call)
  }
  name
}

timing_validate_window <- function(relation, window, error_call) {
  if (relation == "within_days") {
    if (!nis_is_nonnegative_integer(window)) {
      cli::cli_abort("window must be a single non-negative integer for within_days.", call = error_call)
    }
  } else if (!is.null(window)) {
    cli::cli_abort("window must be NULL unless relation is within_days.", call = error_call)
  }
}

timing_slots <- function(data, layout, reserved) {
  positions <- seq_along(layout$procedure)
  candidates <- list(
    index = paste0(".nis_timing_index_", positions),
    outcome = paste0(".nis_timing_outcome_", positions),
    days = paste0(".nis_timing_day_", positions),
    earliest = ".nis_timing_min_index_day"
  )
  aliases <- nis_internal_names(data, reserved, unlist(candidates, use.names = FALSE))
  utils::relist(aliases, candidates)
}

timing_slot_fields <- function(data, spec, slots, missing_day) {
  matches <- lapply(spec$rules, function(rule) {
    lapply(spec$layout$procedure, function(column) nis_code_match(rule, data, column))
  })
  days <- lapply(spec$layout$day, function(column) {
    day <- nis_procedure_day(column, data)$usable
    if (missing_day == "assume_same_day") rlang::expr(dplyr::coalesce(!!day, 0)) else day
  })
  stats::setNames(c(matches[[1L]], matches[[2L]], days), c(slots$index, slots$outcome, slots$days))
}

timing_index_day <- function(days, index_matches) {
  candidates <- Map(
    function(day, matched) {
      rlang::expr(dplyr::case_when(!!matched ~ !!day))
    },
    days,
    index_matches
  )
  rlang::expr(pmin(!!!candidates, na.rm = TRUE))
}

timing_result_conditions <- function(index, outcome, days, hits, missing_day, unknown_day) {
  # A known hit wins. Otherwise an unknown day matters only when both procedures occur.
  pending <- if (missing_day == "indeterminate") list(index, outcome, unknown_day(index, outcome, days))
  list(hits = hits, pending = pending)
}

timing_result <- function(index, outcome, days, index_day, relation, window, missing_day) {
  hits <- Map(
    function(day, matched) {
      comparison <- timing_relation_expr(day, index_day, relation, window)
      rlang::expr(!!matched & !!comparison)
    },
    days,
    outcome
  )
  unknown_day <- function(index, outcome, days) {
    Map(function(i, o, day) rlang::expr((!!i | !!o) & is.na(!!day)), index, outcome, days)
  }
  conditions <- timing_result_conditions(index, outcome, days, hits, missing_day, unknown_day)
  success <- timing_or_expr(conditions$hits)
  if (is.null(conditions$pending)) {
    return(success)
  }
  pending <- Reduce(function(x, y) rlang::expr(!!x & !!y), lapply(conditions$pending, timing_or_expr))
  rlang::expr(dplyr::case_when(
    !!success ~ TRUE,
    !!pending ~ NA,
    .default = FALSE
  ))
}

timing_relation_operator <- c(on_or_after = ">=", after = ">", before = "<", same_day = "=")

timing_relation_expr <- function(outcome_day, index_day, relation, window) {
  if (relation == "within_days") {
    return(rlang::expr(
      !!outcome_day - !!index_day >= 0 &
        !!outcome_day - !!index_day <= !!window
    ))
  }
  operator <- timing_relation_operator[[relation]]
  rlang::call2(if (operator == "=") "==" else operator, outcome_day, index_day)
}

timing_or_expr <- function(terms) {
  # A variadic maximum avoids a deeply nested chain of SQL OR expressions.
  rlang::expr(dplyr::coalesce(as.logical(pmax(!!!terms, na.rm = TRUE)), FALSE))
}
