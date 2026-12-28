#!/bin/sh

# Kunci konfigurasi — abaikan nilai ENV dari luar container
unset UUID XRAY_PORT WS_PATH

readonly UUID="9c4e7b2a-8f1d-4d6e-a3c5-7b0e2f91d84c"
readonly XRAY_PORT="10000"
readonly WS_PATH="/vmess"

readonly WORK_DIR="/tmp/app"
readonly XRAY_CFG="${WORK_DIR}/xray.json"
readonly NGINX_CFG="${WORK_DIR}/nginx.conf"
readonly CERT_FILE="${WORK_DIR}/fullchain.pem"
readonly KEY_FILE="${WORK_DIR}/privkey.pem"

mkdir -p "$WORK_DIR" "$WORK_DIR/body" "$WORK_DIR/proxy" "$WORK_DIR/fastcgi" "$WORK_DIR/uwsgi" "$WORK_DIR/scgi" || exit 1

# 1. Buat config Xray (VMess AEAD + WS lokal, terima semua Host)
cat <<EOF > "$XRAY_CFG"
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "listen": "127.0.0.1",
      "port": ${XRAY_PORT},
      "protocol": "vmess",
      "settings": {
        "clients": [
          {
            "id": "${UUID}",
            "alterId": 0
          }
        ]
      },
      "streamSettings": {
        "network": "ws",
        "wsSettings": {
          "path": "${WS_PATH}"
        }
      }
    }
  ],
  "outbounds": [
    {
      "protocol": "freedom",
      "tag": "direct"
    },
    {
      "protocol": "blackhole",
      "tag": "blocked"
    }
  ]
}
EOF

# 2. Jalankan Xray (catat status tanpa mematikan Nginx jika gagal)
XRAY_BIN="$(command -v xray 2>/dev/null || echo /usr/bin/xray)"
XRAY_PID=""
XRAY_STATUS="not_found"

if [ -x "$XRAY_BIN" ]; then
  if "$XRAY_BIN" run -test -c "$XRAY_CFG" >/dev/null 2>&1; then
    "$XRAY_BIN" run -c "$XRAY_CFG" >/dev/null 2>&1 &
    XRAY_PID=$!
    sleep 1
    if kill -0 "$XRAY_PID" 2>/dev/null; then
      XRAY_STATUS="ok"
    else
      XRAY_STATUS="crashed"
    fi
  else
    XRAY_STATUS="invalid_config"
  fi
fi

# 3. Deteksi kapabilitas runtime (root, IPv6, dan cert generik fallback 443)
IS_ROOT=0
[ "$(id -u)" -eq 0 ] && IS_ROOT=1

NGINX_USER_LINE=""
[ "$IS_ROOT" -eq 1 ] && NGINX_USER_LINE="user root;"

HAS_IPV6=0
[ -f /proc/net/if_inet6 ] && HAS_IPV6=1

HAS_CERT=0
if [ "$IS_ROOT" -eq 1 ] && command -v openssl >/dev/null 2>&1; then
  if openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
    -keyout "$KEY_FILE" \
    -out "$CERT_FILE" \
    -subj "/CN=localhost" >/dev/null 2>&1; then
    HAS_CERT=1
  fi
fi

# 4. Generator config Nginx multi-port & catch-all domain
write_nginx_conf() {
  USE_IPV6="$1"
  USE_PRIV="$2"
  USE_HTTPS="$3"

  LISTEN_HTTP=""
  for P in 8080 3000 5000 8000; do
    LISTEN_HTTP="${LISTEN_HTTP}        listen ${P};
"
    if [ "$USE_IPV6" = "1" ]; then
      LISTEN_HTTP="${LISTEN_HTTP}        listen [::]:${P};
"
    fi
  done

  if [ "$USE_PRIV" = "1" ]; then
    LISTEN_HTTP="        listen 80;
${LISTEN_HTTP}"
    if [ "$USE_IPV6" = "1" ]; then
      LISTEN_HTTP="        listen [::]:80;
${LISTEN_HTTP}"
    fi
  fi

  HTTPS_BLOCK=""
  if [ "$USE_HTTPS" = "1" ] && [ -f "$CERT_FILE" ] && [ -f "$KEY_FILE" ]; then
    HTTPS_LISTEN="        listen 443 ssl;"
    if [ "$USE_IPV6" = "1" ]; then
      HTTPS_LISTEN="${HTTPS_LISTEN}
        listen [::]:443 ssl;"
    fi
    HTTPS_BLOCK="    server {
${HTTPS_LISTEN}
        server_name _;

        ssl_certificate ${CERT_FILE};
        ssl_certificate_key ${KEY_FILE};
        ssl_protocols TLSv1.2 TLSv1.3;
        ssl_ciphers HIGH:!aNULL:!MD5;
        ssl_prefer_server_ciphers on;

        location / {
            default_type text/plain;
            return 200 \"Service Running | host=\$host | port=\$server_port | scheme=\$scheme | xray=${XRAY_STATUS}\";
        }

        location ${WS_PATH} {
            proxy_redirect off;
            proxy_buffering off;
            proxy_pass http://127.0.0.1:${XRAY_PORT};
            proxy_http_version 1.1;
            proxy_set_header Upgrade \$http_upgrade;
            proxy_set_header Connection \$connection_upgrade;
            proxy_set_header Host \$host;
            proxy_set_header X-Real-IP \$remote_addr;
            proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
            proxy_read_timeout 3600;
            proxy_send_timeout 3600;
        }
    }"
  fi

  cat <<EOF > "$NGINX_CFG"
${NGINX_USER_LINE}
worker_processes 1;
pid ${WORK_DIR}/nginx.pid;
error_log ${WORK_DIR}/nginx-error.log warn;

events {
    worker_connections 1024;
}

http {
    default_type application/octet-stream;
    access_log off;
    sendfile on;
    keepalive_timeout 65;

    client_body_temp_path ${WORK_DIR}/body;
    proxy_temp_path       ${WORK_DIR}/proxy;
    fastcgi_temp_path     ${WORK_DIR}/fastcgi;
    uwsgi_temp_path       ${WORK_DIR}/uwsgi;
    scgi_temp_path        ${WORK_DIR}/scgi;

    map \$http_upgrade \$connection_upgrade {
        default upgrade;
        ''      close;
    }

    server {
${LISTEN_HTTP}        server_name _;

        location / {
            default_type text/plain;
            return 200 "Service Running | host=\$host | port=\$server_port | scheme=\$scheme | ready=${XRAY_STATUS}";
        }

        location ${WS_PATH} {
            proxy_redirect off;
            proxy_buffering off;
            proxy_pass http://127.0.0.1:${XRAY_PORT};
            proxy_http_version 1.1;
            proxy_set_header Upgrade \$http_upgrade;
            proxy_set_header Connection \$connection_upgrade;
            proxy_set_header Host \$host;
            proxy_set_header X-Real-IP \$remote_addr;
            proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
            proxy_read_timeout 3600;
            proxy_send_timeout 3600;
        }
    }

${HTTPS_BLOCK}
}
EOF
}

# 5. Start Nginx dengan fallback bertahap
NGINX_PID=""
start_nginx() {
  write_nginx_conf "$1" "$2" "$3"
  nginx -c "$NGINX_CFG" -t >/dev/null 2>&1 || return 1
  nginx -c "$NGINX_CFG" -g "daemon off;" >/dev/null 2>&1 &
  NGINX_PID=$!
  sleep 1
  if kill -0 "$NGINX_PID" 2>/dev/null; then
    return 0
  fi
  NGINX_PID=""
  return 1
}

STARTED=0
if start_nginx "$HAS_IPV6" "$IS_ROOT" "$HAS_CERT"; then
  STARTED=1
elif [ "$HAS_IPV6" -eq 1 ] && start_nginx 0 "$IS_ROOT" "$HAS_CERT"; then
  STARTED=1
elif start_nginx 0 0 0; then
  STARTED=1
fi

[ "$STARTED" -eq 1 ] || exit 1

cleanup() {
  [ -n "$NGINX_PID" ] && kill -TERM "$NGINX_PID" 2>/dev/null || true
  [ -n "$XRAY_PID" ] && kill -TERM "$XRAY_PID" 2>/dev/null || true
  wait 2>/dev/null || true
  exit 0
}
trap cleanup INT TERM

wait "$NGINX_PID"
