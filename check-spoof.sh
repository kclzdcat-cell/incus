#!/usr/bin/env bash
# ==============================================================================
# CAIDA Spoofer 一键快速 IP 伪造漏洞检测脚本 (BCP38 / uRPF 审计)
# ------------------------------------------------------------------------------
# 用途：快速检测当前服务器所属机房是否允许出站 IPv4 / IPv6 公网源地址伪造。
# 原理：调用 UC San Diego CAIDA 官方 Spoofer 探针，仅向 CAIDA 官方测量节点
#       发送极少量受控探测包，跳过耗时的 traceroute/tracefilter 阶段，快速出结果。
#
# 一键运行 (上传到 GitHub 后)：
#   bash <(curl -fsSL https://raw.githubusercontent.com/<user>/<repo>/main/check-spoof.sh)
#
# 可选参数：
#   -4        仅测 IPv4
#   -6        仅测 IPv6
#   --full    运行完整 CAIDA 测试（含 traceroute 和入站检测，耗时约 1-2 分钟）
#   --clean   测试结束后删除缓存的 /usr/local/bin/spoofer-prober
#
# 退出码：
#   0 = 安全（已拦截公网伪造）
#   2 = 存在公网伪造漏洞（outbound routable = received）
#   1 = 运行/编译/网络错误
# ==============================================================================

set -euo pipefail

SPOOFER_VER="1.5.1"
SPOOFER_URL="https://www.caida.org/projects/spoofer/downloads/spoofer-${SPOOFER_VER}.tar.gz"
BIN_PATH="/usr/local/bin/spoofer-prober"
START_TS="$(date +%s)"

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

MODE="fast"
IP_FLAG=""
CLEAN_BIN=0

show_help() {
    cat <<'EOF'
CAIDA Spoofer 一键快速 IP 伪造漏洞检测脚本 (BCP38 / uRPF 审计)

用法:
  bash check-spoof.sh [选项]

选项:
  -4        仅测 IPv4
  -6        仅测 IPv6
  --full    运行完整 CAIDA 测试（含 traceroute 和入站检测，耗时约 1-2 分钟）
  --clean   测试结束后删除缓存的 /usr/local/bin/spoofer-prober
  -h,--help 显示本帮助

退出码:
  0 = 安全（已拦截公网伪造）
  2 = 存在公网伪造漏洞（outbound routable = received）
  1 = 运行/编译/网络错误
EOF
}

for arg in "$@"; do
    case "$arg" in
        --full)  MODE="full" ;;
        -4)      IP_FLAG="-4" ;;
        -6)      IP_FLAG="-6" ;;
        --clean) CLEAN_BIN=1 ;;
        -h|--help)
            show_help
            exit 0
            ;;
        *)
            echo -e "${RED}[ERROR] 未知参数: $arg${NC}"
            exit 1
            ;;
    esac
done

if [ "$(id -u)" -ne 0 ]; then
    echo -e "${RED}[ERROR] 请使用 root 权限运行本脚本（发送原始探测包需要 root）。${NC}"
    exit 1
fi

WORK_DIR="$(mktemp -d /tmp/spoofer-check.XXXXXX)"
cleanup() {
    rm -rf "$WORK_DIR"
    if [ "$CLEAN_BIN" -eq 1 ]; then
        rm -f "$BIN_PATH"
    fi
}
trap cleanup EXIT

info()  { echo -e "${CYAN}[INFO]${NC} $*"; }
ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()   { echo -e "${RED}[ERROR]${NC} $*"; }

# 0. 基础自检：拦截类似 Rootkit 替换 ls 导致 configure 异常的情况
if ! ls -di /tmp >/dev/null 2>&1; then
    err "检测到系统 ls 命令返回异常退出码（可能是 coreutils 损坏或系统已被 Rootkit 篡改）！"
    err "请先执行: dpkg -V coreutils procps iproute2 检查系统完整性。"
    exit 1
fi

# 1. 编译或复用缓存的 spoofer-prober
install_deps_and_build() {
    info "首次运行，正在安装最小编译依赖并编译 CAIDA spoofer-prober v${SPOOFER_VER} ..."
    export DEBIAN_FRONTEND=noninteractive
    export NEEDRESTART_SUSPEND=1
    export NEEDRESTART_MODE=a

    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -qq
        local extra_pkg=""
        [ "$MODE" = "full" ] && extra_pkg="traceroute"
        apt-get install -y -qq --no-install-recommends \
            ca-certificates curl tar gzip g++ make pkg-config \
            libpcap-dev libssl-dev protobuf-compiler libprotobuf-dev $extra_pkg >/dev/null
    elif command -v dnf >/dev/null 2>&1; then
        local extra_pkg=""
        [ "$MODE" = "full" ] && extra_pkg="traceroute"
        dnf install -y -q \
            ca-certificates curl tar gzip gcc-c++ make pkgconfig \
            libpcap-devel openssl-devel protobuf-compiler protobuf-devel $extra_pkg >/dev/null
    elif command -v yum >/dev/null 2>&1; then
        local extra_pkg=""
        [ "$MODE" = "full" ] && extra_pkg="traceroute"
        yum install -y -q \
            ca-certificates curl tar gzip gcc-c++ make pkgconfig \
            libpcap-devel openssl-devel protobuf-compiler protobuf-devel $extra_pkg >/dev/null
    else
        err "不支持当前包管理器（仅支持 apt / dnf / yum）。"
        exit 1
    fi

    cd "$WORK_DIR"
    info "正在下载源码包: ${SPOOFER_URL}"
    curl -fsSL "$SPOOFER_URL" | tar -xz
    cd "spoofer-${SPOOFER_VER}"

    info "正在编译 spoofer-prober（仅编译探针核心，跳过 GUI/Manager）..."
    # 开启 DEBUG=1 以启用 -A SPOOF 极速模式（跳过耗时的 traceroute/tracefilter）
    if ! ./configure --disable-manager --without-scamper CPPFLAGS="-DDEBUG=1" CXXFLAGS="-O2" >/dev/null 2>&1; then
        warn "快速配置参数重试默认 configure ..."
        ./configure --disable-manager --without-scamper >/dev/null
    fi

    local jobs
    jobs="$(nproc 2>/dev/null || echo 2)"
    make -j"$jobs" -C common >/dev/null
    make -j"$jobs" -C prober >/dev/null

    install -m 755 prober/spoofer-prober "$BIN_PATH"
    ok "spoofer-prober 已就绪并缓存至 ${BIN_PATH}"
}

need_build=0
if [ ! -x "$BIN_PATH" ]; then
    need_build=1
elif [ "$MODE" = "fast" ]; then
    # 检查已缓存二进制是否包含 DEBUG 编译的 -A 极速分支
    if ! grep -qa "invalid test type" "$BIN_PATH" 2>/dev/null; then
        warn "已缓存的 spoofer-prober 不支持极速参数 -A，重新编译支持极速模式的版本..."
        need_build=1
    fi
fi

if [ "$need_build" -eq 1 ]; then
    install_deps_and_build
else
    ok "检测到已缓存的 ${BIN_PATH}，跳过编译直接开始检测"
fi

# 2. 获取本机公网 IP 展示用（非阻塞，3 秒超时）
PUB_V4="$(curl -4 -fsS --max-time 3 https://api.ipify.org 2>/dev/null || echo "无")"
PUB_V6="$(curl -6 -fsS --max-time 3 https://api64.ipify.org 2>/dev/null || echo "无")"

# 3. 执行检测
LOG_FILE="${WORK_DIR}/spoofer.log"
PROBE_ARGS=(-s0 -r0)
[ -n "$IP_FLAG" ] && PROBE_ARGS+=("$IP_FLAG")

if [ "$MODE" = "fast" ] && grep -qa "invalid test type" "$BIN_PATH" 2>/dev/null; then
    info "正在执行极速出站伪造检测（仅测 SPOOF，跳过 traceroute）..."
    PROBE_ARGS+=(-A SPOOF)
else
    info "正在执行完整 CAIDA 伪造检测..."
fi

set +e
"$BIN_PATH" "${PROBE_ARGS[@]}" >"$LOG_FILE" 2>&1
PROBE_RC=$?
set -e

# 若极速模式被服务端拒绝或未产出 Summary，自动回退一次标准模式
if [ "$MODE" = "fast" ] && ! grep -q "Result Summary:" "$LOG_FILE"; then
    warn "极速模式未拿到摘要，自动回退标准模式重试..."
    FALLBACK_ARGS=(-s0 -r0)
    [ -n "$IP_FLAG" ] && FALLBACK_ARGS+=("$IP_FLAG")
    set +e
    "$BIN_PATH" "${FALLBACK_ARGS[@]}" >"$LOG_FILE" 2>&1
    PROBE_RC=$?
    set -e
fi

if ! grep -q "Result Summary:" "$LOG_FILE"; then
    err "检测未产出有效摘要（exit=${PROBE_RC}），原始日志最后 30 行如下："
    tail -n 30 "$LOG_FILE"
    exit 1
fi

# 4. 解析 IPv4 / IPv6 摘要
parse_section() {
    local family="$1"
    local key="$2"
    awk -v fam="^>> ${family} Result Summary:" -v k="$key" '
        { gsub(/\r/, "") }
        $0 ~ fam { in_sec=1; next }
        /^>> IPv[46] Result Summary:/ { in_sec=0 }
        in_sec && index($0, k) {
            sub(".*" k ":[[:space:]]*", "")
            gsub(/[[:space:]]+$/, "")
            print
            exit
        }
    ' "$LOG_FILE"
}

V4_ASN="$(parse_section "IPv4" "ASN")"
V4_PRIV="$(parse_section "IPv4" "Spoofed private addresses, outbound")"
V4_ROUT="$(parse_section "IPv4" "Spoofed routable addresses, outbound")"

V6_ASN="$(parse_section "IPv6" "ASN")"
V6_PRIV="$(parse_section "IPv6" "Spoofed private addresses, outbound")"
V6_ROUT="$(parse_section "IPv6" "Spoofed routable addresses, outbound")"

REPORT_URL="$(grep -oE 'https://spoofer\.caida\.org/report\.php\?sessionkey=[A-Za-z0-9]+' "$LOG_FILE" | tail -n 1 || true)"

format_status() {
    local val="$1"
    case "$val" in
        blocked)
            echo -e "${GREEN}✅ 安全已拦截 (blocked)${NC}" ;;
        received)
            echo -e "${RED}${BOLD}❌ 存在伪造漏洞 (received) —— 上游未做 BCP38 拦截！${NC}" ;;
        rewritten)
            echo -e "${YELLOW}⚠️ 已被上游 NAT 改写 (rewritten，通常无法伪造任意公网 IP)${NC}" ;;
        "")
            echo -e "${YELLOW}— 未检测 / 无该协议栈${NC}" ;;
        *)
            echo -e "${YELLOW}? 未知结果 (${val})${NC}" ;;
    esac
}

END_TS="$(date +%s)"
ELAPSED="$((END_TS - START_TS))"
ASN_SHOW="${V4_ASN:-${V6_ASN:-未知}}"

echo ""
echo -e "${BOLD}==============================================================${NC}"
echo -e "${BOLD}  CAIDA IP 伪造漏洞 (BCP38/uRPF) 检测报告${NC}"
echo -e "${BOLD}==============================================================${NC}"
echo -e "  主机名 / ASN       : $(hostname) / ${CYAN}AS${ASN_SHOW}${NC}"
echo -e "  公网 IPv4 / IPv6   : ${PUB_V4}  |  ${PUB_V6}"
echo -e "  检测模式 / 总耗时  : ${MODE} / ${ELAPSED} 秒"
echo -e "--------------------------------------------------------------"
echo -e "  IPv4 公网伪造出站  : $(format_status "$V4_ROUT")"
[ -n "$V4_PRIV" ] && echo -e "  IPv4 内网伪造出站  : ${V4_PRIV}"
echo -e "  IPv6 公网伪造出站  : $(format_status "$V6_ROUT")"
[ -n "$V6_PRIV" ] && echo -e "  IPv6 内网伪造出站  : ${V6_PRIV}"
echo -e "--------------------------------------------------------------"
[ -n "$REPORT_URL" ] && echo -e "  CAIDA 官方报告     : ${CYAN}${REPORT_URL}${NC}"
echo -e "${BOLD}==============================================================${NC}"

if [ "$V4_ROUT" = "received" ] || [ "$V6_ROUT" = "received" ]; then
    echo -e "${RED}${BOLD}结论：当前机房（AS${ASN_SHOW}）存在公网 IP 伪造出站漏洞！建议更换机房，或在 Incus 宿主机强制部署网桥源 IP 校验。${NC}"
    exit 2
elif [ "$V4_ROUT" = "blocked" ] || [ "$V6_ROUT" = "blocked" ] || [ "$V4_ROUT" = "rewritten" ] || [ "$V6_ROUT" = "rewritten" ]; then
    echo -e "${GREEN}${BOLD}结论：当前机房已拦截公网 IP 伪造出站，未发现伪造漏洞。${NC}"
    exit 0
else
    echo -e "${YELLOW}结论：未能获取有效结论，请查看上方日志或改用 --full 重试。${NC}"
    exit 1
fi
