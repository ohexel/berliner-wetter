#!/usr/bin/env bash

# Apply the canonical schema to an empty database, or verify an existing one.
set -euo pipefail

project_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_root"

# BOOTSTRAP_PSQL_MODE=docker (default) runs psql inside the local Compose
# postgres service. BOOTSTRAP_PSQL_MODE=local runs the psql client on this
# machine against POSTGRES_HOST:POSTGRES_PORT, as inside the pipeline image.
psql_mode="${BOOTSTRAP_PSQL_MODE:-docker}"

if [[ "$psql_mode" == docker ]]; then
    if [[ ! -f .env ]]; then
        echo "Missing .env. Run: cp .env.example .env" >&2
        exit 1
    fi

    set -a
    source .env
    set +a
elif [[ "$psql_mode" != local ]]; then
    echo "BOOTSTRAP_PSQL_MODE must be docker or local." >&2
    exit 1
fi

required_variables=(
    POSTGRES_HOST
    POSTGRES_PORT
    POSTGRES_DB
    POSTGRES_USER
    POSTGRES_PASSWORD
)

for variable_name in "${required_variables[@]}"; do
    if [[ -z "${!variable_name:-}" ]]; then
        echo "Missing required environment variable: ${variable_name}" >&2
        exit 1
    fi
done

postgres_exec() {
    if [[ "$psql_mode" == local ]]; then
        PGHOST="$POSTGRES_HOST" \
        PGPORT="$POSTGRES_PORT" \
        PGPASSWORD="$POSTGRES_PASSWORD" \
            "$@"
    else
        docker compose \
            --env-file .env \
            -f docker/postgres.yml \
            exec -T postgres "$@"
    fi
}

psql_command() {
    postgres_exec psql \
        --set=ON_ERROR_STOP=1 \
        -U "$POSTGRES_USER" \
        -d "$POSTGRES_DB" \
        "$@"
}

echo "Waiting for PostgreSQL..."
postgres_ready=0

for _attempt in {1..120}; do
    if postgres_exec pg_isready \
        -U "$POSTGRES_USER" \
        -d "$POSTGRES_DB" \
        >/dev/null 2>&1
    then
        postgres_ready=1
        break
    fi

    sleep 1
done

if [[ "$postgres_ready" != 1 ]]; then
    echo "PostgreSQL did not become ready within 120 seconds." >&2
    exit 1
fi

schema_count="$(
    psql_command \
        --tuples-only \
        --no-align \
        --command "
            SELECT COUNT(*)
            FROM pg_namespace
            WHERE nspname IN ('raw', 'normalized', 'analytical')
        "
)"

case "$schema_count" in
    0)
        echo "Applying canonical project schema: sql/bootstrap_schema.sql"
        psql_command --single-transaction < sql/bootstrap_schema.sql
        ;;
    3)
        schema_is_compatible="$(
            psql_command \
                --tuples-only \
                --no-align \
                --command "
                    SELECT (
                        to_regclass('normalized.plr') IS NOT NULL
                        AND to_regclass(
                            'analytical.hostrada_plr_hourly_reference'
                        ) IS NOT NULL
                        AND to_regclass(
                            'analytical.hostrada_berlin_hourly_reference'
                        ) IS NOT NULL
                        AND to_regclass(
                            'analytical.current_plr_weather_context'
                        ) IS NOT NULL
                        AND to_regprocedure(
                            'analytical.hostrada_reference_expected_hours(integer)'
                        ) IS NOT NULL
                    )::INTEGER
                "
        )"

        if [[ "$schema_is_compatible" != 1 ]]; then
            echo "Existing project schemas do not match the canonical contract." >&2
            echo "Refusing to modify existing data." >&2
            exit 1
        fi

        echo "Canonical project schema already exists; preserving all data."
        ;;
    *)
        echo "Found ${schema_count} of the three required project schemas." >&2
        echo "Refusing to modify a partially initialized database." >&2
        exit 1
        ;;
esac

snapshot_gate_installed="$(
    psql_command \
        --tuples-only \
        --no-align \
        --command "
            SELECT (
                to_regprocedure(
                    'analytical.check_hostrada_reference_snapshot(text,integer)'
                ) IS NOT NULL
            )::INTEGER
        "
)"

if [[ "$snapshot_gate_installed" != 1 ]]; then
    echo "Installing the additive HOSTRADA snapshot validation function."
    psql_command --single-transaction \
        < sql/hostrada_reference_snapshot_validation.sql
fi

display_names_installed="$(
    psql_command \
        --tuples-only \
        --no-align \
        --command "
            SELECT (
                to_regclass('analytical.plr_display_name') IS NOT NULL
                AND (
                    SELECT COUNT(*)
                    FROM information_schema.columns
                    WHERE table_schema = 'analytical'
                      AND table_name IN (
                          'plr_weather_context',
                          'current_plr_weather_context'
                      )
                      AND column_name = 'plr_name'
                ) = 2
            )::INTEGER
        "
)"

if [[ "$display_names_installed" != 1 ]]; then
    echo "Installing analyst-facing PLR display names without changing existing data."
    psql_command --single-transaction < sql/plr_display_names.sql
fi

forecast_horizon_installed="$(
    psql_command \
        --tuples-only \
        --no-align \
        --command "
            SELECT (
                to_regclass(
                    'analytical.current_plr_temperature_forecast_25h'
                ) IS NOT NULL
                AND to_regclass(
                    'analytical.current_plr_temperature_summary_25h'
                ) IS NOT NULL
                AND (
                    SELECT COUNT(*)
                    FROM information_schema.columns
                    WHERE table_schema = 'analytical'
                      AND (
                          (
                              table_name = 'current_plr_temperature_forecast_25h'
                              AND column_name IN (
                                  'forecast_apparent_temperature_c',
                                  'historical_apparent_temperature_median_c',
                                  'apparent_temperature_difference_c'
                              )
                          )
                          OR (
                              table_name = 'current_plr_temperature_summary_25h'
                              AND column_name =
                                  'max_apparent_temperature_difference_c'
                          )
                      )
                ) = 4
            )::INTEGER
        "
)"

if [[ "$forecast_horizon_installed" != 1 ]]; then
    echo "Installing the additive 25-point temperature forecast serving views."
    psql_command --single-transaction < sql/plr_temperature_forecast_25h.sql
fi

historical_trajectories_installed="$(
    psql_command \
        --tuples-only \
        --no-align \
        --command "
            SELECT (
                to_regclass('analytical.plr_temperature_history_25h')
                    IS NOT NULL
                AND to_regclass(
                    'analytical.current_plr_temperature_history_25h'
                ) IS NOT NULL
                AND to_regprocedure(
                    'analytical.refresh_plr_temperature_history_25h(timestamptz)'
                ) IS NOT NULL
                AND EXISTS (
                    SELECT 1
                    FROM information_schema.columns
                    WHERE table_schema = 'analytical'
                      AND table_name = 'plr_temperature_history_25h'
                      AND column_name =
                          'historical_apparent_temperature_c'
                )
                AND EXISTS (
                    SELECT 1
                    FROM information_schema.columns
                    WHERE table_schema = 'analytical'
                      AND table_name =
                          'current_plr_temperature_history_25h'
                      AND column_name =
                          'historical_apparent_temperature_c'
                )
            )::INTEGER
        "
)"

if [[ "$historical_trajectories_installed" != 1 ]]; then
    historical_storage_needs_apparent="$(
        psql_command \
            --tuples-only \
            --no-align \
            --command "
                SELECT (
                    to_regclass(
                        'analytical.plr_temperature_history_25h'
                    ) IS NOT NULL
                    AND NOT EXISTS (
                        SELECT 1
                        FROM information_schema.columns
                        WHERE table_schema = 'analytical'
                          AND table_name =
                              'plr_temperature_history_25h'
                          AND column_name =
                              'historical_apparent_temperature_c'
                    )
                )::INTEGER
            "
    )"

    if [[ "$historical_storage_needs_apparent" = 1 ]]; then
        echo "Extending materialized trajectories with apparent temperature."
        psql_command --single-transaction \
            < sql/plr_apparent_temperature_history_25h.sql
    fi

    echo "Installing optional historical-year temperature trajectory storage."
    psql_command --single-transaction < sql/plr_temperature_history_25h.sql
fi

psql_command --command "
    SELECT
        current_database() AS database_name,
        postgis_version() AS postgis_version,
        'canonical schema ready' AS status
"

echo "Database bootstrap complete."
