# Code-location image for the Berlin weather pipeline.
# Built on the Docker box from /srv/repos/<repo> and run as a Dagster code location.
FROM python:3.11-slim

COPY --from=ghcr.io/astral-sh/uv:0.11.33 /uv /usr/local/bin/uv

ENV UV_LINK_MODE=copy \
    UV_NO_CACHE=1 \
    UV_PYTHON_DOWNLOADS=never \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PYTHONPATH=/app \
    DAGSTER_HOME=/opt/dagster/dagster_home \
    PATH="/app/.venv/bin:${PATH}"

# libstdc++6: needed by the eccodes/netCDF4 wheels.
# postgresql-client: scripts/bootstrap_database.sh applies the schema with psql.
RUN apt-get update \
    && apt-get install -y --no-install-recommends libstdc++6 postgresql-client \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --uid 1000 --create-home --shell /usr/sbin/nologin app \
    && mkdir -p /app /opt/dagster/dagster_home \
    && chown app:app /app /opt/dagster/dagster_home

WORKDIR /app
USER app

# Layer 1: dependencies only, so source edits do not reinstall them.
COPY --chown=app:app pyproject.toml uv.lock README.md ./
RUN uv sync --locked --no-install-project --no-dev

# Layer 2: source, then the project itself.
COPY --chown=app:app src ./src
COPY --chown=app:app sql ./sql
COPY --chown=app:app scripts ./scripts
COPY --chown=app:app resources ./resources
COPY --chown=app:app snapshots ./snapshots
COPY --chown=app:app web ./web
RUN uv sync --locked --no-dev \
    && mkdir -p /app/data

# State that must survive a rebuild: mount volumes on /app/data (downloaded
# source files) and /app/web (published dashboard export).
# BOOTSTRAP_PSQL_MODE=local makes the bootstrap use this image's psql and
# pg_restore against POSTGRES_HOST instead of a local Compose container.
ENV BOOTSTRAP_PSQL_MODE=local
EXPOSE 4000

CMD ["dagster", "code-server", "start", "-h", "0.0.0.0", "-p", "4000", "-m", "src.dagster_pipeline.definitions"]
