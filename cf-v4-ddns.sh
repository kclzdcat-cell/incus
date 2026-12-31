#!/usr/bin/env bash
# LazyCat 精简安全版 Cloudflare DDNS（仅用 Scoped API Token，不碰 Global Key）
set -euo pipefail

# ====== 只改这里 4 项 ======
CF_TOKEN=""                 # 填你新建的 Scoped API Token（仅限特定域名 DNS 编辑）
CF_ZONE="lazycat.my"        # 一级域名
CF_RECORD="hinet-1"         # 二级前缀（如 hinet-1）或完整域名（如 hinet-1.lazycat.my）
CF_TYPE="A"                 # A (IPv4) 或 AAAA (IPv6)
# ===========================

CF_TTL=120
CF_PROXIED=false

# 补全完整域名
if [[ "$CF_RECORD" == "@" || "$CF_RECORD" == "$CF_ZONE" ]]; then
  FQDN="$CF_ZONE"
elif [[ "$CF_RECORD" == *".${CF_ZONE}" ]]; then
  FQDN="$CF_RECORD"
else
  FQDN="${CF_RECORD}.${CF_ZONE}"
fi

[[ -n "$CF_TOKEN" ]] || { echo "[ERROR] 请先在脚本顶部填写 CF_TOKEN" >&2; exit 1; }

# 1. 获取当前公网 IP（3 源兜底 + 简单校验）
get_ip() {
  local ip=""
  if [[ "$CF_TYPE" == "AAAA" ]]; then
    for u in "https://api6.ipify.org" "https://ipv6.icanhazip.com" "https://ifconfig.co/ip"; do
      ip=$(curl -6 -fsS --connect-timeout 5 --max-time 10 "$u" 2>/dev/null | tr -d '[:space:]' || true)
      [[ "$ip" == *:* && "$ip" =~ ^[0-9a-fA-F:]+$ ]] && { echo "$ip"; return 0; }
    done
  else
    for u in "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://checkip.amazonaws.com"; do
      ip=$(curl -4 -fsS --connect-timeout 5 --max-time 10 "$u" 2>/dev/null | tr -d '[:space:]' || true)
      [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && { echo "$ip"; return 0; }
    done
  fi
  return 1
}

WAN_IP=$(get_ip) || { echo "[ERROR] 获取公网 ${CF_TYPE} IP 失败" >&2; exit 1; }

# 2. 对比上次 IP，没变直接退出（支持 -f 强制更新）
IP_FILE="/var/tmp/.cf_ddns_${FQDN}_${CF_TYPE}.ip"
OLD_IP=$(cat "$IP_FILE" 2>/dev/null || true)
if [[ "${1:-}" != "-f" && "$WAN_IP" == "$OLD_IP" ]]; then
  exit 0
fi

cf_api() {
  if [[ -n "${3:-}" ]]; then
    curl -sS --connect-timeout 8 --max-time 15 -X "$1" \
      "https://api.cloudflare.com/client/v4$2" \
      -H "Authorization: Bearer ${CF_TOKEN}" \
      -H "Content-Type: application/json" \
      --data "$3"
  else
    curl -sS --connect-timeout 8 --max-time 15 -X "$1" \
      "https://api.cloudflare.com/client/v4$2" \
      -H "Authorization: Bearer ${CF_TOKEN}" \
      -H "Content-Type: application/json"
  fi
}

get_id() {
  printf '%s' "$1" | grep -oE '"id"[[:space:]]*:[[:space:]]*"[a-f0-9]{32}"' | head -n 1 | grep -oE '[a-f0-9]{32}' || true
}

# 3. 查 Zone ID（带缓存）
ZONE_FILE="/var/tmp/.cf_ddns_${CF_ZONE}.zone"
ZONE_ID=$(cat "$ZONE_FILE" 2>/dev/null || true)
if [[ ! "$ZONE_ID" =~ ^[a-f0-9]{32}$ ]]; then
  RESP=$(cf_api GET "/zones?name=${CF_ZONE}")
  ZONE_ID=$(get_id "$RESP")
  [[ -n "$ZONE_ID" ]] || { echo "[ERROR] 获取 Zone 失败: $RESP" >&2; exit 1; }
  echo "$ZONE_ID" > "$ZONE_FILE"
fi

# 4. 查记录 ID（不存在自动新建，存在则更新）
REC_RESP=$(cf_api GET "/zones/${ZONE_ID}/dns_records?type=${CF_TYPE}&name=${FQDN}")
REC_ID=$(get_id "$REC_RESP")
DATA="{\"type\":\"${CF_TYPE}\",\"name\":\"${FQDN}\",\"content\":\"${WAN_IP}\",\"ttl\":${CF_TTL},\"proxied\":${CF_PROXIED}}"

if [[ -n "$REC_ID" ]]; then
  UPD_RESP=$(cf_api PUT "/zones/${ZONE_ID}/dns_records/${REC_ID}" "$DATA")
else
  UPD_RESP=$(cf_api POST "/zones/${ZONE_ID}/dns_records" "$DATA")
fi

if printf '%s' "$UPD_RESP" | grep -qE '"success"[[:space:]]*:[[:space:]]*true'; then
  echo "$WAN_IP" > "$IP_FILE"
  echo "[$(date '+%F %T')] [OK] ${FQDN} (${CF_TYPE}): ${OLD_IP:-无} -> ${WAN_IP}"
else
  rm -f "$ZONE_FILE"
  echo "[$(date '+%F %T')] [ERROR] 更新失败: ${UPD_RESP}" >&2
  exit 1
fi
