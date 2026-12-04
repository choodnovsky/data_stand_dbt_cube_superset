FROM apache/superset:6.1.0

USER root
# только драйверы, без инициализации и подключений:
# clickhouse-connect — для ClickHouse, psycopg2 — для SQL API Cube (протокол Postgres)
RUN if command -v uv >/dev/null 2>&1 && [ -d /app/.venv ]; then \
        uv pip install --no-cache --python /app/.venv/bin/python clickhouse-connect psycopg2-binary; \
    else \
        pip install --no-cache-dir clickhouse-connect psycopg2-binary; \
    fi

# свой конфиг: /app/pythonpath уже в PYTHONPATH образа
COPY superset_config.py /app/pythonpath/superset_config.py
# логотип для темы (brandLogoUrl)
COPY assets/vc-logo.svg /app/superset/static/assets/images/vc-logo.svg

USER superset
