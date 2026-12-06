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

USER superset
