# сборка динамического плагина BCG matrix (plugins/bcg-matrix): node — только на этой стадии, в образ идёт один JS-файл
FROM node:22-slim AS plugins
WORKDIR /build
COPY plugins/bcg-matrix/package.json plugins/bcg-matrix/package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY plugins/bcg-matrix/src ./src
RUN npm run build

FROM apache/superset:6.1.0

USER root
# только драйверы, без инициализации и подключений; версии закреплены, как и сам образ:
# clickhouse-connect — для ClickHouse, psycopg2 — для SQL API Cube (протокол Postgres).
# Superset 6.x живёт в uv-окружении /app/.venv — ставим туда же.
RUN uv pip install --no-cache --python /app/.venv/bin/python clickhouse-connect==1.14.0 psycopg2-binary==2.9.13

# свой конфиг: /app/pythonpath уже в PYTHONPATH образа
COPY superset_config.py /app/pythonpath/superset_config.py
# логотип для темы (brandLogoUrl)
COPY assets/vc-logo.svg /app/superset/static/assets/images/vc-logo.svg
# динамический плагин: Superset загружает его по bundle_url из таблицы dynamic_plugin
COPY --from=plugins /build/dist/bcg-matrix.js /app/superset/static/assets/plugins/bcg-matrix.js

USER superset
