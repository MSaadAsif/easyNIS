.nis_design_fields <- c("YEAR", "HOSP_NIS", "NIS_STRATUM", "DISCWT")
.nis_design_invalid_fields <- stats::setNames(paste0(".nis_bad_", .nis_design_fields), .nis_design_fields)

nis_sample_source <- function(data, cohort, call) {
  data <- dplyr::ungroup(data)
  definition <- nis_saved_cohort(data, call)
  saved <- !is.null(definition)
  membership <- nis_cohort_membership(cohort, saved, call)
  list(data = data, definition = definition, membership = membership, saved = saved)
}

nis_sample_input <- function(data, saved, call) {
  reserved <- c(
    .nis_cohort_structure_fields,
    if (!saved) ".in_cohort",
    ".nis_cohort",
    ".nis_valid",
    unname(.nis_design_invalid_fields)
  )
  if (!identical(reserved, nis_internal_names(data, nis_names(data), reserved))) {
    cli::cli_abort("Input column names beginning with the internal design names are reserved.", call = call)
  }
  data <- nis_design_input(data)
  absent <- setdiff(.nis_design_fields, nis_names(data))
  if (length(absent) > 0L) {
    cli::cli_abort("`.data` is missing design column{?s} {.val {absent}}.", call = call)
  }
  data
}

nis_design_input <- function(data) {
  if (!inherits(data, "tbl_sql")) {
    return(data)
  }
  query <- data$lazy_query
  # Reuse the rendered projection across the design queries. Preserve
  # dbplyr's original query when row selection or window context is pending.
  keep_query <- c(
    !inherits(query, "lazy_select_query"),
    isTRUE(query$distinct),
    !is.null(query$limit),
    length(dbplyr::op_sort(data)) > 0L,
    !is.null(dbplyr::op_frame(data))
  )
  if (any(keep_query)) {
    return(data)
  }
  nis_duckdb_translate_errors(dplyr::collapse(data))
}

nis_design_sample <- function(
  data,
  cohort,
  selected,
  quarter_prototype,
  annualize,
  call,
  saved = FALSE
) {
  prepared <- nis_sample_fields(data, cohort)
  summary <- nis_sample_summary(prepared, if (!saved) quarter_prototype)
  nis_sample_check_roster(summary$hospital_rows, call)
  check_transition <- !is.null(quarter_prototype) && .nis_icd_transition_year %in% summary$years
  collected_fields <- if (check_transition) union(selected, "DQTR") else selected
  collected <- nis_design_collect_cohort(prepared, collected_fields, call)
  if (annualize) {
    if (saved && check_transition) {
      nis_design_2015_warning(summary$years, collected)
    } else {
      nis_sample_annual_warnings(summary, collected)
    }
  }
  list(
    cohort_rows = collected[selected],
    hospital_rows = summary$hospital_rows,
    years = summary$years,
    input_rows = summary$input_rows,
    excluded = summary$excluded,
    coverage = summary$coverage
  )
}

nis_sample_fields <- function(data, cohort_quo) {
  nis_design_prepare_fields(dplyr::mutate(data, .nis_cohort = !!cohort_quo))
}

nis_sample_design_fields <- function(data) {
  invalid <- nis_design_invalid_exprs(data)
  any_invalid <- reduce_or(rlang::syms(names(invalid)))
  dplyr::mutate(data, !!!invalid, .nis_valid = !(!!any_invalid))
}

nis_design_invalid_exprs <- function(data) {
  invalid <- lapply(nis_sample_valid_exprs(data), function(valid) {
    rlang::expr(!dplyr::coalesce(!!valid, FALSE))
  })
  rlang::set_names(invalid, unname(.nis_design_invalid_fields))
}

nis_sample_valid_exprs <- function(data) {
  lapply(.nis_design_fields, nis_is_positive_finite_expr, data = data)
}

nis_sample_summary <- function(prepared, quarter_prototype) {
  keys <- c(".nis_valid", unname(.nis_design_invalid_fields), setdiff(.nis_design_fields, "DISCWT"))
  quarter_flags <- if (!is.null(quarter_prototype)) paste0(".nis_quarter_", 1:4)
  grouped <- if (nis_is_duckdb(prepared)) {
    sql <- nis_sample_roster_sql(prepared, quarter_prototype)
    nis_sql_result(prepared, sql, c(keys, "DISCWT", "n", quarter_flags))
  } else {
    nis_sample_group_local(prepared, keys, quarter_prototype)
  }
  design_groups <- nis_collect(grouped)
  excluded <- nis_sample_exclusions(design_groups)
  valid <- design_groups$.nis_valid
  hospital_rows <- design_groups[valid, .nis_design_fields]
  years <- sort(unique(hospital_rows$YEAR))
  coverage <- nis_sample_quarter_coverage(design_groups[valid, ], years, quarter_flags)
  input_rows <- sum(as.numeric(design_groups$n))
  list(hospital_rows = hospital_rows, years = years, excluded = excluded, coverage = coverage, input_rows = input_rows)
}

nis_sample_check_roster <- function(hospital_rows, call) {
  if (nrow(hospital_rows) == 0L) {
    cli::cli_abort("No discharges have valid design fields.", call = call)
  }
  if (anyDuplicated(hospital_rows[.nis_hospital_fields])) {
    cli::cli_abort("Each hospital must map to one stratum within a year.", call = call)
  }
}

nis_sample_group_local <- function(prepared, keys, quarter_prototype) {
  invalid_year <- rlang::sym(.nis_design_invalid_fields[["YEAR"]])
  quarter_flags <- nis_sample_quarter_flags(quarter_prototype)
  prepared |>
    dplyr::mutate(
      YEAR = dplyr::if_else(!(!!invalid_year), YEAR, NA),
      HOSP_NIS = dplyr::if_else(.nis_valid, HOSP_NIS, NA),
      NIS_STRATUM = dplyr::if_else(.nis_valid, NIS_STRATUM, NA)
    ) |>
    dplyr::group_by(dplyr::across(dplyr::all_of(keys))) |>
    dplyr::summarise(
      DISCWT = min(dplyr::if_else(.nis_valid, as.double(DISCWT), Inf), na.rm = TRUE),
      n = dplyr::n(),
      !!!quarter_flags,
      .groups = "drop"
    )
}

nis_sample_quarter_flags <- function(prototype) {
  if (is.null(prototype)) {
    return(list())
  }
  flags <- lapply(1:4, function(quarter) {
    matches <- if (is.character(prototype) || is.factor(prototype)) {
      rlang::expr(as.character(DQTR) %in% !!c(as.character(quarter), paste0("Q", quarter)))
    } else {
      rlang::expr(DQTR == !!quarter)
    }
    rlang::expr(any(.nis_valid & dplyr::coalesce(!!matches, FALSE), na.rm = TRUE))
  })
  stats::setNames(flags, paste0(".nis_quarter_", 1:4))
}

nis_sample_quarter_coverage <- function(summary, years, flags) {
  if (!length(flags)) {
    return(NULL)
  }
  lapply(years, function(year) {
    matches <- summary[summary$YEAR == year, flags, drop = FALSE]
    which(vapply(matches, any, logical(1)))
  })
}

nis_sample_exclusions <- function(design_groups) {
  excluded_count <- sum(design_groups$n[!design_groups$.nis_valid])
  excluded_by_field <- vapply(
    .nis_design_invalid_fields,
    function(column) {
      as.integer(sum(design_groups$n[design_groups[[column]]]))
    },
    integer(1)
  )
  year_counts <- design_groups |>
    dplyr::filter(!.nis_valid, !is.na(YEAR)) |>
    dplyr::group_by(YEAR) |>
    dplyr::summarise(n = sum(!!rlang::sym("n")), .groups = "drop") |>
    dplyr::arrange(YEAR)
  excluded <- list(total = excluded_count, by_field = excluded_by_field, by_year = year_counts)
  if (excluded_count > 0L) {
    fields <- names(excluded_by_field)[excluded_by_field > 0L]
    cli::cli_warn(c(
      "Excluded discharges with invalid design fields ({.field {fields}}) before cohort filtering.",
      i = "A discharge can fail more than one field. See the design's `nis_excluded` attribute for the audit."
    ))
  }
  excluded
}

nis_design_cohort_expr <- function(cohort_quo, call) {
  cohort_expr <- rlang::get_expr(cohort_quo)
  if (rlang::is_atomic(cohort_expr) && !is.logical(cohort_expr) && !inherits(cohort_expr, "sql")) {
    cli::cli_abort("`cohort` must evaluate to a logical vector.", call = call)
  }
  cohort_quo
}

nis_design_cohort_type <- function(prepared, call) {
  if (nis_is_duckdb(prepared)) {
    # LIMIT 0 inspects the expression's bound SQL type without reading rows.
    # Collection alone loses the distinction between SQL NULL and typed NA.
    query <- paste0(
      "SELECT typeof((SELECT \".nis_cohort\" FROM (",
      dbplyr::sql_render(prepared),
      ") AS cohort_type LIMIT 0)) AS cohort_type"
    )
    type <- nis_duckdb_translate_errors(
      DBI::dbGetQuery(dbplyr::remote_con(prepared), query)
    )$cohort_type
    if (identical(type, "\"NULL\"")) {
      return(dplyr::mutate(prepared, .nis_cohort = as.logical(!!rlang::sym(".nis_cohort"))))
    }
    logical_cohort <- identical(type, "BOOLEAN")
  } else if (is.data.frame(prepared)) {
    logical_cohort <- is.logical(prepared$.nis_cohort)
  } else {
    return(prepared)
  }
  if (!logical_cohort) {
    cli::cli_abort("`cohort` must evaluate to a logical vector.", call = call)
  }
  prepared
}

nis_design_collect_cohort <- function(prepared, collected_fields, call) {
  prepared <- nis_design_cohort_type(prepared, call)
  cohort_rows <- if (nis_is_duckdb(prepared) && !length(dbplyr::op_sort(prepared))) {
    columns <- c(collected_fields, ".nis_cohort")
    nis_sql_result(prepared, nis_design_cohort_sql(prepared, columns), columns)
  } else {
    prepared |>
      dplyr::filter(.nis_valid, .nis_cohort) |>
      dplyr::select(dplyr::all_of(collected_fields), .nis_cohort)
  }
  collected <- nis_collect(cohort_rows)
  if (!is.logical(collected$.nis_cohort)) {
    cli::cli_abort("`cohort` must evaluate to a logical vector.", call = call)
  }
  if (inherits(collected$DISCWT, "integer64")) {
    collected$DISCWT <- as.double(collected$DISCWT)
  }
  collected
}

nis_sample_annual_warnings <- function(summary, collected) {
  if (!is.null(summary$coverage)) {
    nis_design_quarter_warning(summary$coverage)
    nis_design_2015_warning(summary$years, collected)
  } else if (.nis_icd_transition_year %in% summary$years) {
    cli::cli_warn(c(
      "Cannot check the 2015 ICD-9/ICD-10 split without `DQTR`.",
      i = "Annualization counts 2015 as a whole year."
    ))
  }
}

nis_design_quarter_warning <- function(quarter_coverage) {
  if (any(lengths(quarter_coverage) < 4L)) {
    cli::cli_warn(c(
      "Annualization includes incomplete quarter coverage in `DQTR`.",
      i = paste0(
        "Partial years count as whole years. Exclude partial years or set ",
        "`annualize = FALSE` and apply a fractional-year factor with `nis_reweight()`."
      )
    ))
  }
}

nis_cohort_2015_quarters <- function(collected) {
  quarters <- collected$DQTR[collected$YEAR == .nis_icd_transition_year]
  unique(match(sub("^Q", "", as.character(quarters)), as.character(1:4)))
}

nis_design_2015_warning <- function(design_years, collected) {
  if (.nis_icd_transition_year %in% design_years) {
    cohort_quarters <- sort(nis_cohort_2015_quarters(collected))
    if (identical(cohort_quarters, .nis_icd_transition_quarters$icd10)) {
      cli::cli_warn(c(
        paste0(
          "The cohort includes only ICD-10-coded 2015 discharges (Q4); ",
          "2015 counts as a whole year in annualization, although the ",
          "cohort covers about one quarter of the year."
        ),
        i = "Exclude 2015 or set `annualize = FALSE` and apply a fractional-year factor with `nis_reweight()`."
      ))
    } else if (length(cohort_quarters) > 0L && all(cohort_quarters %in% .nis_icd_transition_quarters$icd9)) {
      cli::cli_warn(c(
        paste0(
          "The cohort includes only ICD-9-coded 2015 discharges (Q1-Q3); ",
          "2015 counts as a whole year in annualization, although the ",
          "cohort covers about three quarters of the year."
        ),
        i = "Exclude 2015 or set `annualize = FALSE` and apply a fractional-year factor with `nis_reweight()`."
      ))
    }
  }
}
