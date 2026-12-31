#!/usr/bin/env bash
# ==============================================================================
# LazyCat Cloudflare DDNS 一键交互部署脚本（Scoped API Token 安全版）
# 支持：
#   bash <(wget -qO- https://raw.githubusercontent.com/kclzdcat-cell/incus/main/cf-v4-ddns.sh)
#   bash <(curl -fsSL https://raw.githubusercontent.com/kclzdcat-cell/incus/main/cf-v4-ddns.sh)
#
# 功能：交互填写参数 -> 自动落盘 600 权限配置 -> 立即更新 DNS -> 自动安装开机持久化定时任务
# ==============================================================================
set -euo pipefail

BIN_PATH="/usr/local/bin/cf-ddns.sh"
CONF_PATH="/etc/cf-ddns.conf"
LOG_PATH="/var/log/cf-ddns.log"
SERVICE_NAME="cf-ddns"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info()  { printf "${CYAN}[INFO]${NC} %s\n" "$*"; }
ok()    { printf "${GREEN}[OK]${NC} %s\n" "$*"; }
warn()  { printf "${YELLOW}[WARN]${NC} %s\n" "$*"; }
err()   { printf "${RED}[ERROR]${NC} %s\n" "$*" >&2; }

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  err "请使用 root 用户运行此脚本"
  exit 1
fi

if ! command -v curl >/dev/null 2>&1; then
  err "未找到 curl，请先安装：apt-get update && apt-get install -y curl"
  exit 1
fi

read_tty() {
  local prompt="$1"
  local var_name="$2"
  local val=""
  printf "%b" "$prompt" >/dev/tty
  IFS= read -r val </dev/tty || true
  val="$(printf '%s' "$val" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  printf -v "$var_name" '%s' "$val"
}

write_worker_script() {
  cat > "$BIN_PATH" <<'WORKER_EOF'
#!/usr/bin/env bash
# LazyCat Cloudflare DDNS 后台自动更新脚本（由一键脚本自动生成）
set -euo pipefail

CONF_PATH="/etc/cf-ddns.conf"
LOG_PATH="/var/log/cf-ddns.log"
STATE_DIR="/var/tmp/cf-ddns"

[[ -f "$CONF_PATH" ]] || { echo "[ERROR] 缺少配置文件: $CONF_PATH" >&2; exit 1; }
# shellcheck disable=SC1090
source "$CONF_PATH"

FORCE=false
[[ "${1:-}" == "-f" ]] && FORCE=true

mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"

# 日志超过 2MB 自动保留最后 200 行
if [[ -f "$LOG_PATH" ]]; then
  log_size=$(wc -c < "$LOG_PATH" 2>/dev/null || echo 0)
  if (( log_size > 2097152 )); then
    tail -n 200 "$LOG_PATH" > "${LOG_PATH}.tmp" 2>/dev/null && mv -f "${LOG_PATH}.tmp" "$LOG_PATH" || true
  fi
fi

# 补全完整域名
if [[ "$CF_RECORD" == "@" || "$CF_RECORD" == "$CF_ZONE" ]]; then
  FQDN="$CF_ZONE"
elif [[ "$CF_RECORD" == *".${CF_ZONE}" ]]; then
  FQDN="$CF_RECORD"
else
  FQDN="${CF_RECORD}.${CF_ZONE}"
fi

# 互斥锁防并发
if command -v flock >/dev/null 2>&1; then
  exec 9>"${STATE_DIR}/lock_${FQDN}.lock"
  flock -n 9 || exit 0
fi

get_ip() {
  local family="$1" ip=""
  if [[ "$family" == "6" ]]; then
    for u in "https://api6.ipify.org" "https://ipv6.icanhazip.com" "https://ifconfig.co/ip"; do
      ip=$(curl -6 -fsS --connect-timeout 6 --max-time 10 "$u" 2>/dev/null | tr -d '[:space:]' || true)
      if [[ "$ip" == *:* && "$ip" =~ ^[0-9a-fA-F:]+$ ]]; then
        local lo
        lo=$(printf '%s' "$ip" | tr '[:upper:]' '[:lower:]')
        [[ "$lo" != "::" && "$lo" != "::1" && "$lo" != fe80:* && "$lo" != fc* && "$lo" != fd* ]] && { echo "$ip"; return 0; }
      fi
    done
    ip=$(curl -6 -fsS --connect-timeout 6 --max-time 10 "https://[2606:4700:4700::1111]/cdn-cgi/trace" 2>/dev/null | sed -n 's/^ip=//p' | head -n 1 | tr -d '[:space:]' || true)
    [[ "$ip" == *:* && "$ip" =~ ^[0-9a-fA-F:]+$ ]] && { echo "$ip"; return 0; }
  else
    for u in "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://checkip.amazonaws.com"; do
      ip=$(curl -4 -fsS --connect-timeout 6 --max-time 10 "$u" 2>/dev/null | tr -d '[:space:]' || true)
      if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        echo "$ip"; return 0
      fi
    done
    ip=$(curl -4 -fsS --connect-timeout 6 --max-time 10 "https://1.1.1.1/cdn-cgi/trace" 2>/dev/null | sed -n 's/^ip=//p' | head -n 1 | tr -d '[:space:]' || true)
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && { echo "$ip"; return 0; }
  fi
  return 1
}

cf_api() {
  local method="$1" endpoint="$2" data="${3:-}"
  if [[ -n "$data" ]]; then
    curl -sS --connect-timeout 8 --max-time 15 -X "$method" \
      "https://api.cloudflare.com/client/v4${endpoint}" \
      -H "Authorization: Bearer ${CF_TOKEN}" \
      -H "Content-Type: application/json" \
      --data "$data"
  else
    curl -sS --connect-timeout 8 --max-time 15 -X "$method" \
      "https://api.cloudflare.com/client/v4${endpoint}" \
      -H "Authorization: Bearer ${CF_TOKEN}" \
      -H "Content-Type: application/json"
  fi
}

get_id() {
  printf '%s' "$1" | grep -oE '"id"[[:space:]]*:[[:space:]]*"[a-f0-9]{32}"' | head -n 1 | grep -oE '[a-f0-9]{32}' || true
}

cf_ok() {
  printf '%s' "$1" | grep -qE '"success"[[:space:]]*:[[:space:]]*true'
}

sync_one() {
  local rtype="$1" family="4"
  [[ "$rtype" == "AAAA" ]] && family="6"

  local wan_ip=""
  wan_ip=$(get_ip "$family") || { echo "[$(date '+%F %T')] [ERROR] 获取公网 IPv${family} 失败" >&2; return 1; }

  local ip_file="${STATE_DIR}/ip_${FQDN}_${rtype}"
  local old_ip=""
  [[ -f "$ip_file" ]] && old_ip=$(tr -d '[:space:]' < "$ip_file" 2>/dev/null || true)

  if [[ "$FORCE" != "true" && "$wan_ip" == "$old_ip" ]]; then
    return 0
  fi

  local zone_file="${STATE_DIR}/zone_${CF_ZONE}"
  local zone_id=""
  [[ -f "$zone_file" ]] && zone_id=$(tr -d '[:space:]' < "$zone_file" 2>/dev/null || true)
  if [[ ! "$zone_id" =~ ^[a-f0-9]{32}$ ]]; then
    local zresp
    zresp=$(cf_api GET "/zones?name=${CF_ZONE}")
    if ! cf_ok "$zresp"; then
      echo "[$(date '+%F %T')] [ERROR] 查询域名 ${CF_ZONE} 失败，请检查 Token 权限。CF 返回: ${zresp}" >&2
      return 1
    fi
    zone_id=$(get_id "$zresp")
    [[ -n "$zone_id" ]] || { echo "[$(date '+%F %T')] [ERROR] 未找到域名 ${CF_ZONE}，请确认 Token 已授权该域名。CF 返回: ${zresp}" >&2; return 1; }
    printf '%s' "$zone_id" > "$zone_file"
  fi

  local rresp rec_id
  rresp=$(cf_api GET "/zones/${zone_id}/dns_records?type=${rtype}&name=${FQDN}")
  if ! cf_ok "$rresp"; then
    rm -f "$zone_file"
    echo "[$(date '+%F %T')] [ERROR] 查询记录 ${FQDN} (${rtype}) 失败。CF 返回: ${rresp}" >&2
    return 1
  fi
  rec_id=$(get_id "$rresp")

  local data uresp
  data="{\"type\":\"${rtype}\",\"name\":\"${FQDN}\",\"content\":\"${wan_ip}\",\"ttl\":${CF_TTL:-120},\"proxied\":false}"
  if [[ -n "$rec_id" ]]; then
    uresp=$(cf_api PUT "/zones/${zone_id}/dns_records/${rec_id}" "$data")
  else
    uresp=$(cf_api POST "/zones/${zone_id}/dns_records" "$data")
  fi

  if cf_ok "$uresp"; then
    printf '%s' "$wan_ip" > "$ip_file"
    echo "[$(date '+%F %T')] [OK] ${FQDN} (${rtype}): ${old_ip:-无} -> ${wan_ip}"
    return 0
  else
    rm -f "$zone_file"
    echo "[$(date '+%F %T')] [ERROR] 更新 ${FQDN} (${rtype}) 失败。CF 返回: ${uresp}" >&2
    return 1
  fi
}

rc=0
if [[ "$CF_TYPE" == "A" || "$CF_TYPE" == "BOTH" ]]; then
  sync_one "A" || rc=1
fi
if [[ "$CF_TYPE" == "AAAA" || "$CF_TYPE" == "BOTH" ]]; then
  sync_one "AAAA" || rc=1
fi
exit "$rc"
WORKER_EOF
  chmod 700 "$BIN_PATH"
}

setup_persistence() {
  local interval="$1"
  if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    cat > "/etc/systemd/system/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=LazyCat Cloudflare DDNS Updater
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash -c '${BIN_PATH} >> ${LOG_PATH} 2>&1'
EOF

    cat > "/etc/systemd/system/${SERVICE_NAME}.timer" <<EOF
[Unit]
Description=Run LazyCat Cloudflare DDNS every ${interval} minute(s)

[Timer]
OnBootSec=20s
OnUnitActiveSec=${interval}min
AccuracySec=5s
Persistent=true

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload
    systemctl enable --now "${SERVICE_NAME}.timer" >/dev/null 2>&1
    # 如果之前装过同类 cron，清理掉避免重复执行
    if command -v crontab >/dev/null 2>&1; then
      local cur
      cur=$(crontab -l 2>/dev/null || true)
      if printf '%s\n' "$cur" | grep -Fq "$BIN_PATH"; then
        printf '%s\n' "$cur" | grep -Fv "$BIN_PATH" | crontab - 2>/dev/null || true
      fi
    fi
    ok "已启用 systemd 定时任务（${SERVICE_NAME}.timer），开机自启，每 ${interval} 分钟自动检测换 IP"
  elif command -v crontab >/dev/null 2>&1; then
    local cron_line="*/${interval} * * * * ${BIN_PATH} >> ${LOG_PATH} 2>&1"
    local cur
    cur=$(crontab -l 2>/dev/null || true)
    { printf '%s\n' "$cur" | grep -Fv "$BIN_PATH" | sed '/^[[:space:]]*$/d'; echo "$cron_line"; } | crontab -
    ok "已写入 crontab 定时任务，开机持久生效，每 ${interval} 分钟自动检测换 IP"
  else
    warn "未检测到 systemd 或 crontab，请手动配置定时执行：${BIN_PATH}"
  fi
}

uninstall_all() {
  if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    systemctl disable --now "${SERVICE_NAME}.timer" >/dev/null 2>&1 || true
    rm -f "/etc/systemd/system/${SERVICE_NAME}.service" "/etc/systemd/system/${SERVICE_NAME}.timer"
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi
  if command -v crontab >/dev/null 2>&1; then
    local cur
    cur=$(crontab -l 2>/dev/null || true)
    if printf '%s\n' "$cur" | grep -Fq "$BIN_PATH"; then
      printf '%s\n' "$cur" | grep -Fv "$BIN_PATH" | crontab - 2>/dev/null || true
    fi
  fi
  rm -rf "$BIN_PATH" "$CONF_PATH" "/var/tmp/cf-ddns"
  ok "已彻底卸载 Cloudflare DDNS（脚本、配置、定时任务与缓存均已清理）"
}

do_install() {
  echo ""
  printf "${CYAN}========== LazyCat Cloudflare DDNS 一键配置 ==========${NC}\n"
  echo "提示：请使用 Cloudflare 最小权限 API 令牌（特定域名 -> DNS 编辑），切勿使用 Global API Key！"
  echo ""

  local token="" zone="" record="" type_choice="" rtype="A" interval=""

  while [[ -z "$token" ]]; do
    read_tty "1) 请输入 Cloudflare API Token: " token
    [[ -n "$token" ]] || warn "API Token 不能为空，请重新输入"
  done

  while [[ -z "$zone" ]]; do
    read_tty "2) 请输入一级域名（例如 lazycat.my）: " zone
    zone="$(printf '%s' "$zone" | tr '[:upper:]' '[:lower:]')"
    [[ -n "$zone" ]] || warn "一级域名不能为空"
  done

  while [[ -z "$record" ]]; do
    read_tty "3) 请输入二级域名（例如 hinet-1 或 hinet-1.${zone}）: " record
    record="$(printf '%s' "$record" | tr '[:upper:]' '[:lower:]')"
    [[ -n "$record" ]] || warn "二级域名不能为空"
  done

  echo "4) 请选择解析类型："
  echo "   [1] IPv4 (A)（默认）"
  echo "   [2] IPv6 (AAAA)"
  echo "   [3] 双栈 (A + AAAA)"
  read_tty "请输入选项 [1-3]（直接回车默认 1）: " type_choice
  case "$type_choice" in
    2|AAAA|aaaa) rtype="AAAA" ;;
    3|BOTH|both) rtype="BOTH" ;;
    *)           rtype="A" ;;
  esac

  read_tty "5) 自动检测换 IP 间隔（分钟，默认 1）: " interval
  if [[ ! "$interval" =~ ^[0-9]+$ ]] || (( interval < 1 || interval > 59 )); then
    interval=1
  fi

  # 写入 600 权限配置文件（安全转义单引号）
  local esc_token esc_zone esc_record
  esc_token="${token//\'/\'\\\'\'}"
  esc_zone="${zone//\'/\'\\\'\'}"
  esc_record="${record//\'/\'\\\'\'}"

  cat > "$CONF_PATH" <<EOF
CF_TOKEN='${esc_token}'
CF_ZONE='${esc_zone}'
CF_RECORD='${esc_record}'
CF_TYPE='${rtype}'
CF_TTL=120
EOF
  chmod 600 "$CONF_PATH"

  write_worker_script

  # 清理旧缓存，确保立即执行一次完整验证与更新
  rm -rf /var/tmp/cf-ddns
  echo ""
  info "正在测试 Token 并立即执行首次 DNS 更新..."
  if "$BIN_PATH" -f | tee -a "$LOG_PATH"; then
    setup_persistence "$interval"
    echo ""
    ok "全部部署完成！"
    echo "  配置文件：${CONF_PATH}（权限 600）"
    echo "  执行脚本：${BIN_PATH}"
    echo "  更新日志：${LOG_PATH}"
    echo "  常用命令："
    echo "    手动强制更新：${BIN_PATH} -f"
    echo "    查看更新日志：cat ${LOG_PATH}"
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
      echo "    查看定时状态：systemctl status ${SERVICE_NAME}.timer --no-pager"
    fi
  else
    err "首次更新失败，未开启定时任务。请核对上面的 CF 报错信息（Token 或域名）后重新运行此脚本。"
    exit 1
  fi
}

# 支持传 --uninstall 直接卸载
if [[ "${1:-}" == "--uninstall" ]]; then
  uninstall_all
  exit 0
fi

# 已安装时展示快捷管理菜单，未安装直接进入交互部署
if [[ -f "$CONF_PATH" && -x "$BIN_PATH" ]]; then
  # shellcheck disable=SC1090
  source "$CONF_PATH"
  echo ""
  printf "${CYAN}========== 检测到已安装 LazyCat Cloudflare DDNS ==========${NC}\n"
  echo "  当前配置：域名=${CF_RECORD:-} / 主域=${CF_ZONE:-} / 类型=${CF_TYPE:-A}"
  echo ""
  echo "  [1] 重新配置并更新（覆盖 Token / 域名 / 间隔）"
  echo "  [2] 立即强制更新一次 DNS"
  echo "  [3] 查看最近更新日志"
  echo "  [4] 卸载清理"
  echo "  [0] 退出"
  menu_choice=""
  read_tty "请选择 [0-4]（默认 1）: " menu_choice
  case "${menu_choice:-1}" in
    1) do_install ;;
    2) "$BIN_PATH" -f | tee -a "$LOG_PATH" ;;
    3) [[ -f "$LOG_PATH" ]] && tail -n 30 "$LOG_PATH" || warn "暂无日志（IP 尚未变动或刚安装）" ;;
    4) uninstall_all ;;
    0) exit 0 ;;
    *) warn "无效选项"; exit 1 ;;
  esac
else
  do_install
fi
