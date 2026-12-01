#!/bin/sh
set -eu

# Entrypoint cangkang FrankenPHP: code di-mount dari host ke /app.
# Tugas: render Caddyfile, bootstrap composer vendor kalau kosong,
# tulis config.inc.php sekali, fix permission, lalu exec frankenphp.
APP_ROOT=/app
CONFIG="$APP_ROOT/config.inc.php"

: "${APP_URL:=http://localhost:8080}"
: "${DB_DRIVER:=mysqli}"
: "${DB_HOST:=db}"
: "${DB_NAME:=ojs}"
: "${DB_USER:=ojs}"
: "${DB_PASSWORD:=ojs}"
: "${SALT:=${DB_PASSWORD}}"
: "${INSTALLED:=On}"
: "${TIME_ZONE:=Asia/Jakarta}"
: "${FORCE_SSL:=Off}"
: "${MAX_UPLOAD_SIZE:=20m}"
: "${SKIP_COMPOSER:=0}"
# on = semua request dianggap https (TLS berakhir di Cloudflare/Traefik).
# set off hanya kalau container diakses langsung via http (tes lokal).
: "${ASSUME_HTTPS:=on}"

# OJS 3.5 memakai Laravel Encrypter: app_key HARUS 'base64:' + 32 byte
# mentah untuk cipher aes-256-*. Kalau kosong/salah panjang, semua
# request 500 "Unsupported cipher or incorrect key length".
if [ -z "${APP_KEY:-}" ] && [ -f "$CONFIG" ]; then
    APP_KEY=$(sed -n 's/^app_key *= *\(base64:[A-Za-z0-9+\/=]*\).*/\1/p' "$CONFIG" | head -1)
fi
if [ -z "${APP_KEY:-}" ]; then
    APP_KEY="base64:$(head -c 32 /dev/urandom | base64 | tr -d '\n')"
    echo "entrypoint: APP_KEY baru dibuat. Simpan nilainya di .env agar session tidak putus saat recreate."
fi
export APP_KEY

# Render Caddyfile: request_body max_size butuh byte, bukan "20m".
# Konversi kasar: K/M/G suffix -> byte. Nilai tanpa suffix dianggap byte.
to_bytes() {
    case "$1" in
        *[Kk]) echo "$((${1%[Kk]} * 1024))" ;;
        *[Mm]) echo "$((${1%[Mm]} * 1024 * 1024))" ;;
        *[Gg]) echo "$((${1%[Gg]} * 1024 * 1024 * 1024))" ;;
        *) echo "$1" ;;
    esac
}
export MAX_UPLOAD_SIZE_CADDY HTTPS_DEFAULT
MAX_UPLOAD_SIZE_CADDY=$(to_bytes "$MAX_UPLOAD_SIZE")
HTTPS_DEFAULT=$([ "$ASSUME_HTTPS" = "on" ] && echo on || echo off)
envsubst '${MAX_UPLOAD_SIZE_CADDY} ${HTTPS_DEFAULT}' \
    < /etc/frankenphp/Caddyfile.template \
    > /etc/frankenphp/Caddyfile
echo "entrypoint: Caddyfile render, max_body=$(to_bytes "$MAX_UPLOAD_SIZE")B https_default=$HTTPS_DEFAULT"

# Cookie Secure hanya saat trafik datang lewat https. Di produksi TLS ada
# di Cloudflare/Traefik, jadi browser melihat https dan flag ini valid.
# Tes lokal http (ASSUME_HTTPS=off) tidak boleh kena, session jadi hilang.
COOKIE_INI=/usr/local/etc/php/conf.d/zz-cookie-secure.ini
if [ "$HTTPS_DEFAULT" = "on" ]; then
    echo "session.cookie_secure = 1" > "$COOKIE_INI"
else
    rm -f "$COOKIE_INI"
fi

# Bootstrap composer vendor kalau kosong. Tiga project terpisah.
# SKIP_COMPOSER=1 untuk skip (misal vendor di-mount prebuilt).
if [ "$SKIP_COMPOSER" != "1" ]; then
    for d in lib/pkp plugins/generic/citationStyleLanguage plugins/paymethod/paypal; do
        if [ -f "$APP_ROOT/$d/composer.json" ] && [ ! -d "$APP_ROOT/$d/vendor" ]; then
            echo "entrypoint: composer install $d"
            composer install --no-dev --no-interaction --no-progress --optimize-autoloader \
                -d "$APP_ROOT/$d" || exit 1
        fi
    done
fi

# Frontend build output dibuat di host (npm ci && npm run build), bukan
# di sini — image tidak bawa node. Ingatkan kalau belum ada.
if [ ! -f "$APP_ROOT/js/build.js" ] && [ ! -f "$APP_ROOT/styles/build.css" ]; then
    echo "entrypoint: WARNING js/build.js + styles/build.css tidak ada."
    echo "entrypoint: WARNING jalan di host: npm ci && npm run build"
fi

# config.inc.php hanya dibuat sekali. Kalau operator sudah mengeditnya
# (misal lewat volume), file itu tidak ditimpa.
if [ ! -f "$CONFIG" ]; then
    echo "entrypoint: membuat config.inc.php dari template"

    # ponytail: sed pakai delimiter '|'. Password/salt yang mengandung
    # '|', '&' atau '\' akan merusak output — set lewat config.inc.php manual.
    sed \
        -e "s|^app_key =.*|app_key = ${APP_KEY}|" \
        -e "s|^installed = .*|installed = ${INSTALLED}|" \
        -e "s|^base_url = .*|base_url = \"${APP_URL}\"|" \
        -e "s|^driver = .*|driver = ${DB_DRIVER}|" \
        -e "s|^host = .*|host = ${DB_HOST}|" \
        -e "s|^username = .*|username = ${DB_USER}|" \
        -e "s|^password = .*|password = ${DB_PASSWORD}|" \
        -e "s|^name = .*|name = ${DB_NAME}|" \
        -e "s|^salt = .*|salt = \"${SALT}\"|" \
        -e "s|^time_zone = .*|time_zone = \"${TIME_ZONE}\"|" \
        -e "s|^force_ssl = .*|force_ssl = ${FORCE_SSL}|" \
        -e "s|^restful_urls = .*|restful_urls = On|" \
        -e "s|^trust_x_forwarded_for = .*|trust_x_forwarded_for = On|" \
        "$APP_ROOT/config.TEMPLATE.inc.php" > "$CONFIG"
fi

# Config lama bisa punya app_key kosong sehingga semua request 500.
# Isi in-place, jangan sentuh baris lain.
if ! grep -qE "^app_key *= *base64:" "$CONFIG"; then
    echo "entrypoint: app_key kosong/tidak valid di config.inc.php, mengisi."
    sed -i "s|^app_key =.*|app_key = ${APP_KEY}|" "$CONFIG"
fi

chown www-data:www-data "$CONFIG" 2>/dev/null || true
chmod 640 "$CONFIG"

# Volume mount dari host sering root-owned; samakan ke www-data agar
# FrankenPHP bisa tulis files/cache/public.
for d in files cache registry public; do
    mkdir -p "$APP_ROOT/$d"
    chown -R www-data:www-data "$APP_ROOT/$d" 2>/dev/null || true
    chmod -R 775 "$APP_ROOT/$d" 2>/dev/null || true
done

echo "entrypoint: APP_URL=$APP_URL DB_HOST=$DB_HOST"
exec "$@"
