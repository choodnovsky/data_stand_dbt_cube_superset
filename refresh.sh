#!/usr/bin/env bash
# Свежие данные по всей цепочке:
#   1. raw — новые дни до вчера + смена статусов (CDC); bronze/silver обновляют MV в момент вставки
#   2. dbt — bronze → silver → gold → cube, с тестами
#   3. документация dbt с DAG для GitHub Pages → docs/dbt/index.html
# Дальше Cube сам замечает новые данные (refresh_key раз в минуту) и пересобирает rollup,
# в Superset — ⋯ → Refresh dashboard.
set -euo pipefail
cd "$(dirname "$0")"

python3 scripts/fresh_data.py --apply
docker compose run --rm dbt build
docker compose run --rm dbt docs generate --static
cp dbt/target/static_index.html docs/dbt/index.html
