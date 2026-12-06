#!/usr/bin/env bash
# Свежие данные по всей цепочке:
#   1. raw — новые дни до вчера + смена статусов (CDC); bronze/silver обновляют MV в момент вставки
#   2. dbt — bronze → silver → gold → cube, с тестами
# Дальше Cube сам замечает новые данные (refresh_key раз в минуту) и пересобирает rollup,
# в Superset — ⋯ → Refresh dashboard.
set -euo pipefail
cd "$(dirname "$0")"

python3 scripts/fresh_data.py --apply --no-dbt
docker compose run --rm dbt build
