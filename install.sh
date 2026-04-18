#!/usr/bin/env bash
set -euo pipefail

# === 1. Опрос пользователя ===
read -p "Введите ваш IP или домен: " IP_DOMAIN
read -p "Введите ваш email для SSL: " EMAIL
read -p "Введите имя пользователя для входа: " DASH_USER
read -p "Введите пароль для входа: " DASH_PASS

if [ -z "$IP_DOMAIN" ]; then echo "❌ IP или домен пустой!"; exit 1; fi

# === 2. Обновление системы и установка зависимостей ===
apt update && apt upgrade -y
apt install -y curl git jq apache2-utils nginx certbot python3-certbot-nginx unzip 

# === 3. Установка Docker ===
curl -fsSL https://get.docker.com | sh

# === 4. Клонирование репозитория Supabase self-hosted ===
REPO_DIR="$HOME/supabase-selfhost"
REPO_URL="https://github.com/supabase/supabase.git"
if [ -d "$REPO_DIR/.git" ]; then
  echo "Папка $REPO_DIR уже есть — обновляем репозиторий (git pull)."
  git -C "$REPO_DIR" pull --ff-only
elif [ -d "$REPO_DIR" ]; then
  echo "Папка $REPO_DIR существует, но это не клон Supabase — сохраняем как резервную копию и клонируем заново."
  mv "$REPO_DIR" "${REPO_DIR}.backup.$(date +%s)"
  git clone "$REPO_URL" "$REPO_DIR"
else
  git clone "$REPO_URL" "$REPO_DIR"
fi
cd "$REPO_DIR/docker" || { echo "❌ Нет каталога $REPO_DIR/docker"; exit 1; }

# === 5. Генерация .env ===
if [ ! -f .env ]; then
  cp .env.example .env
fi
upsert_env_key() {
  local key="$1"
  local value="$2"
  local tmp
  tmp=$(mktemp)
  grep -vE "^[[:space:]]*${key}=" .env >"$tmp" || true
  cat "$tmp" > .env
  rm -f "$tmp"
  echo "${key}=${value}" >> .env
}
# Секреты: заполнить только если ключа нет или значение пустое
set_secret_if_needed() {
  local key="$1"
  local nbytes="$2"
  if ! grep -qE "^[[:space:]]*${key}=" .env 2>/dev/null || \
     grep -qE "^[[:space:]]*${key}=[[:space:]]*$" .env 2>/dev/null; then
    upsert_env_key "$key" "$(openssl rand -hex "$nbytes")"
  fi
}
set_secret_if_needed POSTGRES_PASSWORD 16
set_secret_if_needed JWT_SECRET 20
set_secret_if_needed ANON_KEY 20
set_secret_if_needed SERVICE_ROLE_KEY 20
# Всегда подставляем актуальные домен и доступ в дашборд из этого запуска
upsert_env_key SITE_URL "https://$IP_DOMAIN"
upsert_env_key SUPABASE_PUBLIC_URL "https://$IP_DOMAIN"
upsert_env_key DASHBOARD_USERNAME "$DASH_USER"
upsert_env_key DASHBOARD_PASSWORD "$DASH_PASS"
# Для финального вывода (без дублирования переменных в скрипте)
POSTGRES_PASS=$(grep -E '^[[:space:]]*POSTGRES_PASSWORD=' .env | head -1 | cut -d= -f2-)
JWT_SECRET=$(grep -E '^[[:space:]]*JWT_SECRET=' .env | head -1 | cut -d= -f2-)
ANON_KEY=$(grep -E '^[[:space:]]*ANON_KEY=' .env | head -1 | cut -d= -f2-)
SERVICE_KEY=$(grep -E '^[[:space:]]*SERVICE_ROLE_KEY=' .env | head -1 | cut -d= -f2-)

# === 6. Запуск Docker Compose ===
docker compose up -d

# === 7. Настройка Nginx и Basic Auth ===
mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled
htpasswd -bc /etc/nginx/.htpasswd $DASH_USER $DASH_PASS
cat <<EOL > /etc/nginx/sites-available/supabase
server {
    listen 80;
    server_name $IP_DOMAIN;

    location / {
        proxy_pass http://localhost:8000;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;

        auth_basic "Restricted Area";
        auth_basic_user_file /etc/nginx/.htpasswd;
    }
}
EOL
ln -sf /etc/nginx/sites-available/supabase /etc/nginx/sites-enabled/supabase
nginx -t && systemctl restart nginx

# === 8. Выпуск SSL сертификата ===
certbot --nginx -d $IP_DOMAIN --agree-tos -m $EMAIL --redirect --non-interactive

# === 9. Настройка UFW (фаервол) ===
# Запрет всех входящих, разрешить исходящие
ufw default deny incoming
ufw default allow outgoing
# Разрешить SSH, HTTP, HTTPS
ufw allow ssh
ufw allow http
ufw allow https
# Закрыть порты Supabase (54321–54324)
ufw deny proto tcp from any to any port 54321:54324
# Включить UFW без интерактивного подтверждения
ufw --force enable

# === 10. Финальный вывод ===
echo "
✅ Установка Supabase self-hosted завершена!"
echo "  Dashboard: https://$IP_DOMAIN"
echo "  Username: $DASH_USER"
echo "  Password: $DASH_PASS"
echo "  Postgres password: $POSTGRES_PASS"
echo "  JWT_SECRET: $JWT_SECRET"
echo "  ANON_KEY: $ANON_KEY"
echo "  SERVICE_ROLE_KEY: $SERVICE_KEY"
