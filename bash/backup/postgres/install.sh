#!/bin/bash

set -euo pipefail

# загрузка env
export $(grep -v '^#' .env | xargs)

# проверка переменной
if [ -z "${POSTGRES_VERSION:-}" ]; then
  echo "ERROR: POSTGRES_VERSION is not set in .env"
  exit 1
fi

echo "Installing PostgreSQL client version: $POSTGRES_VERSION"

# базовые пакеты
apt update
apt install -y wget gnupg lsb-release

# добавляем репозиторий PostgreSQL (если ещё нет)
if [ ! -f /etc/apt/sources.list.d/pgdg.list ]; then
  echo "Adding PostgreSQL repository..."
  echo "deb http://apt.postgresql.org/pub/repos/apt $(lsb_release -cs)-pgdg main" \
    > /etc/apt/sources.list.d/pgdg.list

  wget -qO - https://www.postgresql.org/media/keys/ACCC4CF8.asc | apt-key add -
fi

# обновляем список пакетов
apt update

# установка зависимостей
apt install -y \
  postgresql-client-$POSTGRES_VERSION \
  s3cmd \
  zip \
  unzip

# проверка
echo "Installed versions:"
pg_dump --version || true
s3cmd --version || true

echo "Installation completed successfully"
