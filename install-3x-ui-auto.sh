#!/usr/bin/env bash
set -Eeuo pipefail

# ========= Настройки (можно переопределить через ENV) =========
PANEL_USER="${PANEL_USER:-admin}"
PANEL_PASS="${PANEL_PASS:-}"                  # если пусто -> сгенерируется
PANEL_PORT="${PANEL_PORT:-23247}"
PANEL_PATH="${PANEL_PATH:-}"                  # если пусто -> сгенерируется

INBOUND_PROTOCOL="${INBOUND_PROTOCOL:-vless}" # vless/vmess/trojan...
INBOUND_REMARK="${INBOUND_REMARK:-AUTO-VLESS-TCP}"
INBOUND_PORT="${INBOUND_PORT:-443}"

CLIENT_EMAIL="${CLIENT_EMAIL:-user1@auto.local}"
CLIENT_NAME="${CLIENT_NAME:-AUTO-CLIENT}"
CLIENT_ID="${CLIENT_ID:-$(cat /proc/sys/kernel/random/uuid)}"

OPEN_INBOUND_PORT="${OPEN_INBOUND_PORT:-true}" # открыть клиентский порт в UFW
OPEN_PANEL_PORT="${OPEN_PANEL_PORT:-false}"    # открыть порт панели наружу
# ===============================================================

if [[ $EUID -ne 0 ]]; then
  echo "Запусти от root: sudo bash $0"
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive

apt-get update -y
apt-get upgrade -y
apt-get install -y curl jq openssl ca-certificates

[[ -z "$PANEL_PASS" ]] && PANEL_PASS="$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 16)"
[[ -z "$PANEL_PATH" ]] && PANEL_PATH="$(openssl rand -hex 8)"

# Unattended install 3x-ui
export XUI_NONINTERACTIVE=1
export XUI_DB_TYPE=sqlite
export XUI_SSL_MODE=none
export XUI_USERNAME="$PANEL_USER"
export XUI_PASSWORD="$PANEL_PASS"
export XUI_WEB_BASE_PATH="$PANEL_PATH"
export XUI_PANEL_PORT="$PANEL_PORT"

VERSION="${XUI_VERSION:-v2.9.4}"
# Принудительно убираем TTY у install.sh: это гарантирует non-interactive режим.
bash <(curl -Ls "https://raw.githubusercontent.com/mhsanaei/3x-ui/${VERSION}/install.sh") "${VERSION}" </dev/null

XUI_BIN="$(command -v x-ui || true)"
if [[ -z "$XUI_BIN" && -x /usr/local/x-ui/x-ui ]]; then
  XUI_BIN="/usr/local/x-ui/x-ui"
fi
if [[ -z "$XUI_BIN" ]]; then
  echo "x-ui CLI не найден после установки."
  exit 1
fi

# На всякий случай выставим параметры панели еще раз
"$XUI_BIN" setting -username "$PANEL_USER" -password "$PANEL_PASS" -port "$PANEL_PORT" -webBasePath "$PANEL_PATH" >/dev/null
systemctl restart x-ui 2>/dev/null || true
sleep 2

API_TOKEN=""
for _ in {1..20}; do
  API_TOKEN="$("$XUI_BIN" setting -getApiToken true 2>/dev/null | awk '/apiToken:/ {print $2; exit}')"
  [[ -n "${API_TOKEN:-}" ]] && break
  sleep 1
done

# Фолбек: токен может быть записан инсталлером в /etc/x-ui/install-result.env
if [[ -z "${API_TOKEN:-}" && -r /etc/x-ui/install-result.env ]]; then
  # shellcheck disable=SC1091
  source /etc/x-ui/install-result.env
  API_TOKEN="${API_TOKEN:-${XUI_API_TOKEN:-}}"
fi

if [[ -z "${API_TOKEN:-}" ]]; then
  echo "Не удалось получить API token из x-ui."
  exit 1
fi

# Определяем, на каком протоколе доступен API (http/https)
ACTIVE_BASE=""
for scheme in http https; do
  base="${scheme}://127.0.0.1:${PANEL_PORT}/${PANEL_PATH}"
  resp="$(curl -ksS -H "Authorization: Bearer ${API_TOKEN}" "${base}/panel/api/inbounds/list" || true)"
  if echo "$resp" | jq -e 'has("success")' >/dev/null 2>&1; then
    ACTIVE_BASE="$base"
    break
  fi
done

if [[ -z "$ACTIVE_BASE" ]]; then
  echo "API панели недоступен (проверь panel port/basePath)."
  exit 1
fi

SUB_ID="$(openssl rand -hex 8)"

SETTINGS_STR="$(jq -nc \
  --arg id "$CLIENT_ID" \
  --arg email "$CLIENT_EMAIL" \
  --arg subId "$SUB_ID" \
  '{
    clients: [
      {
        id: $id,
        flow: "",
        email: $email,
        limitIp: 0,
        totalGB: 0,
        expiryTime: 0,
        enable: true,
        tgId: "",
        subId: $subId,
        reset: 0
      }
    ],
    decryption: "none",
    fallbacks: []
  }')"

STREAM_STR='{"network":"tcp","security":"none","tcpSettings":{"acceptProxyProtocol":false,"header":{"type":"none"}}}'
SNIFF_STR='{"enabled":true,"destOverride":["http","tls","quic","fakedns"],"metadataOnly":false,"routeOnly":false}'

PAYLOAD="$(jq -nc \
  --arg remark "$INBOUND_REMARK" \
  --arg protocol "$INBOUND_PROTOCOL" \
  --argjson port "$INBOUND_PORT" \
  --arg settings "$SETTINGS_STR" \
  --arg stream "$STREAM_STR" \
  --arg sniff "$SNIFF_STR" \
  '{
    up: 0,
    down: 0,
    total: 0,
    remark: $remark,
    enable: true,
    expiryTime: 0,
    listen: "",
    port: $port,
    protocol: $protocol,
    settings: $settings,
    streamSettings: $stream,
    sniffing: $sniff
  }')"

ADD_RESP="$(curl -ksS -X POST \
  -H "Authorization: Bearer ${API_TOKEN}" \
  -H "Content-Type: application/json" \
  -d "$PAYLOAD" \
  "${ACTIVE_BASE}/panel/api/inbounds/add")"

if [[ "$(echo "$ADD_RESP" | jq -r '.success // false')" != "true" ]]; then
  echo "Не удалось создать inbound:"
  echo "$ADD_RESP" | jq .
  exit 1
fi

INBOUND_ID="$(echo "$ADD_RESP" | jq -r '.obj.id // empty')"
if [[ -z "$INBOUND_ID" ]]; then
  INBOUND_ID="$(curl -ksS -H "Authorization: Bearer ${API_TOKEN}" \
    "${ACTIVE_BASE}/panel/api/inbounds/list" \
    | jq -r --argjson p "$INBOUND_PORT" '.obj[]?|select(.port==$p)|.id' | head -n1)"
fi

SERVER_IP="$(curl -4s --max-time 5 https://api4.ipify.org || true)"
[[ -z "${SERVER_IP:-}" ]] && SERVER_IP="$(hostname -I | awk '{print $1}')"

CLIENT_LINK=""
if [[ -n "$INBOUND_ID" ]]; then
  LINKS_RESP="$(curl -ksS -H "Authorization: Bearer ${API_TOKEN}" \
    "${ACTIVE_BASE}/panel/api/inbounds/getClientLinks/${INBOUND_ID}/${CLIENT_EMAIL}" || true)"
  CLIENT_LINK="$(echo "$LINKS_RESP" | jq -r '.obj[0] // empty' 2>/dev/null || true)"
fi

# Фолбек-ссылка (если API не вернул)
if [[ -z "$CLIENT_LINK" && "$INBOUND_PROTOCOL" == "vless" ]]; then
  SAFE_NAME="${CLIENT_NAME// /-}"
  CLIENT_LINK="vless://${CLIENT_ID}@${SERVER_IP}:${INBOUND_PORT}?type=tcp&security=none&encryption=none#${SAFE_NAME}"
fi

OUT_DIR="/root/3x-ui-output"
mkdir -p "$OUT_DIR"

cat > "${OUT_DIR}/client-info.txt" <<EOF
PANEL_URL_LOCAL: ${ACTIVE_BASE}/
PANEL_URL_PUBLIC: http://${SERVER_IP}:${PANEL_PORT}/${PANEL_PATH}/
PANEL_USER: ${PANEL_USER}
PANEL_PASS: ${PANEL_PASS}
API_TOKEN: ${API_TOKEN}

INBOUND_ID: ${INBOUND_ID}
INBOUND_PROTOCOL: ${INBOUND_PROTOCOL}
INBOUND_PORT: ${INBOUND_PORT}
CLIENT_EMAIL: ${CLIENT_EMAIL}
CLIENT_ID: ${CLIENT_ID}
CLIENT_SUB_ID: ${SUB_ID}

CLIENT_LINK:
${CLIENT_LINK}
EOF

jq -n \
  --arg protocol "$INBOUND_PROTOCOL" \
  --arg server "$SERVER_IP" \
  --argjson port "$INBOUND_PORT" \
  --arg uuid "$CLIENT_ID" \
  --arg email "$CLIENT_EMAIL" \
  --arg link "$CLIENT_LINK" \
  '{
    protocol: $protocol,
    server: $server,
    port: $port,
    uuid: $uuid,
    email: $email,
    share_link: $link
  }' > "${OUT_DIR}/client-config.json"

# UFW (если активен)
if command -v ufw >/dev/null 2>&1; then
  if ufw status | grep -q "Status: active"; then
    if [[ "$OPEN_INBOUND_PORT" == "true" ]]; then
      ufw allow "${INBOUND_PORT}/tcp" >/dev/null
    fi
    if [[ "$OPEN_PANEL_PORT" == "true" ]]; then
      ufw allow "${PANEL_PORT}/tcp" >/dev/null
    fi
  fi
fi

echo "========================================"
echo "Готово."
echo "Панель (локально): ${ACTIVE_BASE}/"
echo "Панель (публично): http://${SERVER_IP}:${PANEL_PORT}/${PANEL_PATH}/"
echo "Логин: ${PANEL_USER}"
echo "Пароль: ${PANEL_PASS}"
echo ""
echo "Ссылка клиента:"
echo "${CLIENT_LINK}"
echo ""
echo "Файлы:"
echo "  ${OUT_DIR}/client-info.txt"
echo "  ${OUT_DIR}/client-config.json"
echo "========================================"
