# Operational runbook

This document describes the normal installation and operation of the Berlin
neighborhood-temperature pipeline. Reconstructing the 1995–2025 historical archive
is a separate, optional procedure documented in
[docs/historical-rebuild.md](docs/historical-rebuild.md).

## Operating requirements

- Docker Engine and the Docker Compose plugin.
- `uv` and Python 3.11.
- The repository's tracked `pyproject.toml`, `uv.lock`, `.env.example`,
  `docker/postgres.yml`, canonical SQL schema, and HOSTRADA reference manifest.
- The externally distributed
  [HOSTRADA reference archive](https://www.ohexel.com/files/hostrada-reference-1995-2025.pgcustom).
- Optionally, the externally distributed static-input archive.
- A persistent Docker volume for PostgreSQL and a persistent `DAGSTER_HOME`
  directory for Dagster run history.

The first verified clean-room installation completed in approximately ten
minutes. It created 542,040 ICON grid cells and imported approximately
4.76 million reference rows without reconstructing historical temperature.

## First installation

From the repository root:

```bash
cp .env.example .env
```

Edit `.env`, including `POSTGRES_PASSWORD`. Do not commit `.env`.

```bash
uv sync --frozen
```

```bash
docker compose --env-file .env -f docker/postgres.yml up -d
```

```bash
export DAGSTER_HOME="$PWD/.dagster_home"
```

Verify the external HOSTRADA archive before starting the expensive spatial
bootstrap:

```bash
uv run --env-file .env python -m src.hostrada_snapshot verify \
  --archive /path/to/hostrada-reference-1995-2025.pgcustom
```

Initialize all operational dependencies:

```bash
uv run --env-file .env python -m src.bootstrap \
  --reference-archive /path/to/hostrada-reference-1995-2025.pgcustom
```

To preserve automatic acquisition while providing a fallback:

```bash
uv run --env-file .env python -m src.bootstrap \
  --reference-archive /path/to/hostrada-reference-1995-2025.pgcustom \
  --static-snapshot /path/to/static-inputs.tar.xz
```

To avoid static-source network requests entirely:

```bash
uv run --env-file .env python -m src.bootstrap \
  --reference-archive /path/to/hostrada-reference-1995-2025.pgcustom \
  --static-snapshot /path/to/static-inputs.tar.xz \
  --offline
```

The ICON grid comes from the MPI-M grid server over plain HTTP, because DWD's
Open Data server no longer serves it. The download is checked against a pinned
SHA-256; see [docs/data-sources.md](docs/data-sources.md#dwd-icon-forecast-grid).

`--offline` applies to static data acquisition, not the initial Docker/Python
dependency installation or subsequent live DWD forecast processing.

The successful JSON summary must report:

```json
{
  "status": "ready",
  "hostrada_snapshot": {
    "status": "imported"
  },
  "plr_display_names": {
    "status": "installed",
    "plr_count": 542
  },
  "weather_sensor_default_status": "STOPPED"
}
```

An already initialized installation reports
`"hostrada_snapshot": {"status": "already_installed"}` instead. The PLR-name
lookup likewise reports `"already_installed"` on subsequent runs.

### Expected static and reference state

| Contract | Expected |
| --- | ---: |
| Berlin PLRs | 542 |
| Analyst-facing PLR display names | 542 |
| Raw population rows | 542 |
| Accepted population rows | 540 |
| Rejected population rows | 2 |
| ICON grid cells | 542,040 |
| ICON-to-PLR bridge rows | 1,678 |
| Berlin forecast-mask cells | 465 |
| PLR historical-reference rows | 4,747,920 |
| Berlin historical-reference rows | 8,760 |
| Included historical Berlin observations | 271,559 |

The bridge and forecast-mask counts reflect the committed geography and the
default 5,000 m mask buffer. Deliberately changing the spatial configuration
may change those values.

## Manual forecast processing

Inspect supported arguments and lead times:

```bash
uv run --env-file .env python -m src.run_forecast --help
```

Process an explicit UTC model run:

```bash
uv run --env-file .env python -m src.run_forecast \
  --run-time 20260824T1600 \
  --lead-time PT000H00M
```

The example timestamp documents the format; old example runs should not be
expected to remain available upstream. On Debian/GNU/Linux, choose a recent
candidate dynamically:

```bash
uv run --env-file .env python -m src.run_forecast \
  --run-time "$(date -u -d '2 hours ago' +%Y%m%dT%H00)"
```

Run labels represent **UTC**. For example, 18:00 UTC is 20:00 Berlin-local
time during daylight saving. Very recent runs may be incomplete; old runs may
have been removed from DWD. The command reports missing source fields and a
representative upstream URL before starting a failing Dagster materialization.

Existing validated local GRIB files can still be reprocessed after upstream
removal. If all four fields are already retained, the command does not contact
DWD for that partition.

### Materialize a complete 25-point forecast

An existing database needs the additive forecast-serving views once; this
command preserves all existing data:

```bash
bash scripts/bootstrap_database.sh
```

Process lead hours 0 through 24 sequentially for the same UTC model run:

```bash
uv run --env-file .env python -m src.run_forecast_horizon \
  --run-time "$(date -u -d '2 hours ago' +%Y%m%dT%H00)"
```

The command downloads up to four forecast fields per lead, skips partitions
that already pass the final PostgreSQL quality gate, and can be restarted
after an interruption. Its final quality result must report:

```text
plr_count:              542
lead_hour_count:         25
forecast_row_count:  13,550
summary_row_count:      542
```

It requires the existing compact historical-reference snapshot but does not
query or rebuild historical hourly HOSTRADA observations.

### Optionally extract individual historical-year trajectories

This extension requires the original populated
`analytical.hostrada_plr_hourly` table. The ordinary reference snapshot stores
only aggregate statistics and cannot recover individual historical years.

After a complete 25-point forecast is available, extract just its matching
Berlin-local calendar hours for historical years 1995–2025:

```bash
uv run --env-file .env python -m src.historical_temperature_trajectories
```

Alternatively, materialize a forecast and extract its historical lines in one
explicitly opted-in command:

```bash
uv run --env-file .env python -m src.run_forecast_horizon \
  --run-time "$(date -u -d '2 hours ago' +%Y%m%dT%H00)" \
  --historical-trajectories
```

The expected result is:

```text
plr_count:                  542
historical_year_count:       31
lead_hour_count:             25
historical_row_count:   420,050
```

The extraction makes 775 targeted lookups against the existing
`(source_month_utc, valid_time_utc, plr_id)` primary key. A complete existing
cache is reused, and a failed refresh preserves the previous cache. Only the
current forecast's historical lines are retained.

## Dagster monitoring and automation

Use the same `DAGSTER_HOME` in every shell:

```bash
export DAGSTER_HOME="$PWD/.dagster_home"
```

List registered definitions:

```bash
uv run --env-file .env dg list defs
```

Start Dagster:

```bash
uv run --env-file .env dagster dev \
  -m src.dagster_pipeline.definitions
```

Open the local URL shown by Dagster. Sensors are under Automation:

| Sensor | Starts | Default |
| --- | --- | --- |
| `dwd_icon_d2_ruc_availability_sensor` | forecast partitions | stopped |
| `historical_trajectories_sensor` | `historical_temperature_trajectories` job, once a run's 25 leads are complete | running |
| `dashboard_export_sensor` | `static_dashboard_export` job, after the historical lines of that run | running |

The two dashboard sensors react to asset materializations, so they do
nothing until forecast partitions are materialized. For automatic
ingestion, switch on `dwd_icon_d2_ruc_availability_sensor`.

Availability sensor behavior:

- Stopped by default; starting the webserver does not enable it.
- Polls during minutes `:30`–`:59` of each hour.
- Requires all four forecast fields for the same run and lead time.
- Skips partitions whose final temperature/population contract is already
  valid, that have a run queued, running or succeeded, or that have used all
  five attempts.
- Looks at the three newest forecast runs, newest first, and submits at most
  ten new forecast partitions per evaluation.
- The `icon_d2_ruc_forecast` job uses Dagster's in-process executor.
- Preserves forecast run history and asset lineage under `DAGSTER_HOME`.

The manual forecast runner does not require the sensor to be started.

## Inspect the serving layer

Load the project environment into the current trusted shell when using the
database user/name variables directly:

```bash
set -a
source .env
set +a
```

Check the current partition and population-quality accounting:

```bash
docker compose --env-file .env -f docker/postgres.yml \
  exec -T postgres psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "
    SELECT
      run_time_utc,
      lead_time,
      COUNT(*) AS plr_count,
      COUNT(*) FILTER (
        WHERE population_status = 'available'
      ) AS accepted_population,
      COUNT(*) FILTER (
        WHERE population_status = 'rejected_source_record'
      ) AS rejected_population
    FROM analytical.current_plr_weather_context
    GROUP BY run_time_utc, lead_time;
  "
```

Expected: one partition, 542 PLRs, 540 available population records, and two
explicitly rejected records.

Inspect values:

```bash
docker compose --env-file .env -f docker/postgres.yml \
  exec -T postgres psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "
    SELECT
      plr_id,
      plr_name,
      valid_time_utc,
      valid_time_berlin,
      temperature_c,
      apparent_temperature_shade_c,
      plr_apparent_temperature_median_c,
      berlin_apparent_temperature_median_c,
      population_65plus,
      population_status
    FROM analytical.current_plr_weather_context
    ORDER BY plr_id
    LIMIT 10;
  "
```

Inspect the complete current temperature series for one planning area:

```bash
docker compose --env-file .env -f docker/postgres.yml \
  exec -T postgres psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "
    SELECT
      lead_hour,
      valid_time_berlin,
      ROUND(forecast_temperature_c::numeric, 1) AS forecast_c,
      ROUND(historical_temperature_median_c::numeric, 1) AS median_c,
      ROUND(temperature_difference_c::numeric, 1) AS difference_c
    FROM analytical.current_plr_temperature_forecast_25h
    WHERE plr_id = '01100101'
    ORDER BY lead_hour;
  "
```

Inspect the compact one-row-per-PLR summary:

```bash
docker compose --env-file .env -f docker/postgres.yml \
  exec -T postgres psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "
    SELECT
      plr_id,
      plr_name,
      max_forecast_temperature_c,
      max_forecast_temperature_at_berlin,
      max_temperature_difference_c,
      max_temperature_difference_at_berlin,
      sum_temperature_difference_c,
      population_65plus,
      population_status
    FROM analytical.current_plr_temperature_summary_25h
    ORDER BY max_temperature_difference_c DESC
    LIMIT 10;
  "
```

Inspect the historical-year plotting lines for one neighborhood:

```bash
docker compose --env-file .env -f docker/postgres.yml \
  exec -T postgres psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "
    SELECT
      plr_name,
      historical_year,
      lead_hour,
      valid_time_berlin,
      ROUND(historical_temperature_c::numeric, 1) AS historical_c,
      ROUND(forecast_temperature_c::numeric, 1) AS forecast_c
    FROM analytical.current_plr_temperature_history_25h
    WHERE plr_id = '01100101'
    ORDER BY historical_year, lead_hour
    LIMIT 30;
  "
```

Validate installed historical references without requiring historical source
files:

```bash
uv run --env-file .env python -m src.hostrada_snapshot validate
```

## Static-source fallback maintenance

Create an optional archive from an existing installation's retained static
source files:

```bash
uv run --env-file .env python -m src.static_snapshot create \
  --output /path/to/static-inputs.tar.xz
```

Inspect its internal source manifest:

```bash
uv run --env-file .env python -m src.static_snapshot inspect \
  --archive /path/to/static-inputs.tar.xz
```

Restore one source manually if necessary:

```bash
uv run --env-file .env python -m src.static_snapshot restore \
  --archive /path/to/static-inputs.tar.xz \
  --source lor_plr
```

The restore operation verifies the selected file and refuses to overwrite an
existing conflicting file.

## Forecast retention

Forecast model runs are retained for a maximum of 24 hours. The same rolling
UTC cutoff applies to downloaded GRIB files, their metadata sidecars, and the
seven forecast-only PostgreSQL tables. HOSTRADA observations, historical
references, geography, population, and other static inputs are never included.

Each successful forecast materialization automatically removes expired forecast
rows and files. To inspect the current candidates without deleting anything,
run:

```bash
uv run --env-file .env python -m src.retention.weather_raw
```

To apply cleanup immediately, use an explicit `--apply`:

```bash
uv run --env-file .env python -m src.retention.weather_raw --apply
```

The default window is 24 hours. Set `FORECAST_RETENTION_HOURS` in `.env` to a
whole number from 1 through 24 if a shorter window is appropriate. Values over
24 are rejected, and expired partitions cannot be pinned. The previous
`WEATHER_RAW_RETENTION_DAYS` and `WEATHER_RAW_PINNED_PARTITIONS` settings no
longer apply.

Dagster computes its visible forecast partition window when the code location
loads. Restart Dagster, or reload its code location in the interface, to drop
older partitions from the display. The sensor and database/file cleanup always
calculate their current cutoff when they run, even if the interface has not
been reloaded.

PostgreSQL makes deleted space available for reuse through normal vacuuming;
an immediate reduction in the database file size is not guaranteed. Deleted
GRIB files and database forecast rows cannot be recovered unless the same
upstream forecast is still available and reprocessed.

## Database lifecycle

Stop the container while preserving the volume:

```bash
docker compose --env-file .env -f docker/postgres.yml stop
```

Restart it:

```bash
docker compose --env-file .env -f docker/postgres.yml up -d
```

`scripts/bootstrap_database.sh` is the internal, idempotent schema operation
used by `python -m src.bootstrap`; it is not a separate required installation
step. The two named SQL files under `sql/` are the complete supported database
initialization surface.

### Destructive reset

`scripts/reset_database.sh` exists as an explicit convenience for local
development. It **deletes the current Compose project's PostgreSQL volume and
all database state**, including imported references and forecast results.

Only run it after confirming that `.env` selects the intended Compose project:

```bash
bash scripts/reset_database.sh
```

The script requires the confirmation text `RESET`. Afterward, rerun the full
operational bootstrap, not the historical backfill.

## Isolated second installation

To run a clean-room installation beside an existing database, set different
values in the second checkout's `.env`:

```dotenv
POSTGRES_PORT=55432
POSTGRES_CONTAINER_NAME=capstone_cleanroom_postgres
COMPOSE_PROJECT_NAME=capstone_cleanroom
```

Set `DAGSTER_HOME` to the second checkout's own directory. Docker volumes,
containers, exposed ports, and Dagster run history remain independent.

## Failure handling

| Symptom | Meaning | Action |
| --- | --- | --- |
| Missing `.env` or required PostgreSQL variable | Local configuration is incomplete. | Copy `.env.example`, fill all required values, and retry. |
| Reference checksum or archive-size mismatch | Archive does not match the committed manifest. | Obtain the correct archive; do not bypass verification. |
| PLR geography fingerprint mismatch | Installed LOR geography differs from the reference snapshot. | Restore the matching geography or rebuild the reference deliberately. |
| Static source unavailable | An official endpoint or network connection is unavailable. | Supply `--static-snapshot`; use `--offline` when appropriate. |
| ICON grid download fails | The MPI-M server is unreachable or serves different bytes. | Supply `--static-snapshot`. Review a changed file before updating the pinned checksum. |
| Population direct download fails | The provider's opaque direct URL may have changed. | The downloader restores the verified bundled CSV automatically; see [docs/data-sources.md](docs/data-sources.md). |
| Requested forecast run unavailable | Run is unpublished, incomplete, outside retention, or entered in local time. | Choose another UTC run; inspect missing fields shown by the runner. |
| Sensor shows no runs | The sensor is stopped or outside its polling window. | Enable it explicitly or use the manual forecast runner. |
| Existing schema rejected | The database is partial or incompatible. | Inspect the target; do not reset the wrong volume. |

## Known bugs

### Dagster context and `from __future__ import annotations`

**Problem**: If you use `from __future__ import annotations`, Python stores
`context: dg.AssetCheckExecutionContext` as a string annotation. Dagster 1.13.15
then fails to recognize it as the valid context type.

**Solution**: Do not use `from __future__ import annotations` in modules containing
`@dg.asset`, `@dg.asset_check`, `@sensor`, or similar Dagster-decorated functions
whose context parameters are type-annotated. Ruff enforces this (rule `TID251`).

For test selection, see [docs/testing.md](docs/testing.md). For source
reconstruction, see [docs/historical-rebuild.md](docs/historical-rebuild.md).
