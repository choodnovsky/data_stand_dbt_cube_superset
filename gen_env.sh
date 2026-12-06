#!/usr/bin/env bash
# создаёт .env из .env.example, заполняя пустые секреты случайными значениями
set -euo pipefail
cd "$(dirname "$0")"     # .env и .env.example лежат рядом со скриптом, откуда бы его ни запустили
[ -f .env ] && { echo ".env уже существует — не перезаписываю"; exit 1; }

gen() { openssl rand -hex 24; }

sed \
  -e "s|^CH_PASSWORD=$|CH_PASSWORD=$(gen)|" \
  -e "s|^SUPERSET_SECRET_KEY=$|SUPERSET_SECRET_KEY=$(openssl rand -base64 42 | tr -d '\n')|" \
  -e "s|^SUPERSET_ADMIN_PASSWORD=$|SUPERSET_ADMIN_PASSWORD=$(gen)|" \
  -e "s|^CUBE_API_SECRET=$|CUBE_API_SECRET=$(openssl rand -hex 32)|" \
  -e "s|^CUBE_SQL_PASSWORD=$|CUBE_SQL_PASSWORD=$(gen)|" \
  .env.example > .env

grep -qxF '.env' .gitignore 2>/dev/null || echo '.env' >> .gitignore
echo "Готово: .env создан, добавлен в .gitignore"
