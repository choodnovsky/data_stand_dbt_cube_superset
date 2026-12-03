FROM python:3.12-slim

# git нужен dbt для `dbt deps` (пакеты из git-репозиториев) и проверки в `dbt debug`
RUN apt-get update \
    && apt-get install -y --no-install-recommends git \
    && rm -rf /var/lib/apt/lists/*

# версии совпадают с локальным .venv
RUN pip install --no-cache-dir dbt-core==1.12.6 dbt-clickhouse==1.10.3

WORKDIR /usr/app
ENV DBT_PROFILES_DIR=/usr/app

# docker compose run --rm dbt build  →  dbt build
ENTRYPOINT ["dbt"]
CMD ["--help"]
