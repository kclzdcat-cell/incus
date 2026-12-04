#!/bin/bash
# ============================================================
#  SingBox 多节点出口 + Incus 实例对接  安装脚本 - LazyCat
#
#  宿主机流量不走代理; 每台 Incus NAT 实例走各自对接的节点。
#  安装完成后输入 sing-box 进入中文控制台。
#
#  本文件由 src/build.sh 生成 (install-head.sh + sbm.sh + install-tail.sh)。
# ============================================================

PINNED_VERSION="1.14.7"
SINGBOX_VERSION="${SINGBOX_VERSION:-$PINNED_VERSION}"
# 官方 Release 资产的 SHA-256 (取自 GitHub API 的 digest 字段, 仅对 PINNED_VERSION 有效)
SHA256_AMD64="f75e976ec0159c7d4734708d66247303a3f5c923614aa37c5764bfd82e57b97a"
SHA256_ARM64="281d1ac13395622b14c79db146403fdae6d16b1eb7ac421dfbc29e55a6e0d54a"
# GitHub 直连失败时依次尝试的前缀 (下载后同样校验 SHA-256)
GH_MIRRORS="https://mirror.ghproxy.com/"

CORE_BIN="/usr/local/bin/sing-box-core"
WRAPPER_BIN="/usr/local/bin/sing-box"
LIB_DIR="/usr/local/lib/sing-box-mgr"
SBM="$LIB_DIR/sbm.sh"
ETC_DIR="/etc/sing-box"
STATE_DIR="$ETC_DIR/mgr"
SETTINGS_FILE="$STATE_DIR/settings.json"
NODES_FILE="$STATE_DIR/nodes.json"

line()  { echo "----------------------------------------"; }
err()   { echo "错误: $*" >&2; }
warn()  { echo "注意: $*" >&2; }

confirm() {
    local ans def="${2:-n}" hint="[y/N]"
    [ "$def" = "y" ] && hint="[Y/n]"
    read -r -p "$1 $hint: " ans || return 1
    [ -z "$ans" ] && ans="$def"
    case "$ans" in
        y|Y|yes|YES|Yes) return 0 ;;
        *) return 1 ;;
    esac
}

# ------------------------------------------------------------
# 1. 基础检查
# ------------------------------------------------------------
check_root() {
    if [ "$(id -u)" -ne 0 ]; then
        err "请使用 root 运行本脚本。"
        exit 1
    fi
}

check_os() {
    if ! command -v apt-get >/dev/null 2>&1 || ! command -v systemctl >/dev/null 2>&1; then
        err "本脚本只支持使用 apt 和 systemd 的 Debian / Ubuntu。"
        exit 1
    fi
    case "$(uname -m)" in
        x86_64)  ARCH="amd64"; CORE_SHA256="$SHA256_AMD64" ;;
        aarch64) ARCH="arm64"; CORE_SHA256="$SHA256_ARM64" ;;
        *) err "不支持的 CPU 架构: $(uname -m)"; exit 1 ;;
    esac
    OS_ID=""
    if [ -r /etc/os-release ]; then
        OS_ID=$(. /etc/os-release && echo "$ID")
    fi
}

check_deps() {
    local need="" opt="" pkgs="" c p
    echo "正在检查依赖..."
    # 命令:软件包
    for c in jq:jq curl:curl tar:tar ip:iproute2 nft:nftables flock:util-linux sha256sum:coreutils; do
        if ! command -v "${c%%:*}" >/dev/null 2>&1; then
            need="$need ${c%%:*}"
            pkgs="$pkgs ${c##*:}"
        fi
    done
    for c in conntrack:conntrack column:bsdextrautils; do
        if ! command -v "${c%%:*}" >/dev/null 2>&1; then
            opt="$opt ${c%%:*}"
            pkgs="$pkgs ${c##*:}"
        fi
    done
    if [ -z "$need" ] && [ -z "$opt" ]; then
        echo "依赖齐全。"
        return 0
    fi
    line
    [ -n "$need" ] && echo "缺少必需的命令:$need"
    if [ -n "$opt" ]; then
        echo "缺少可选的命令:$opt"
        echo "  conntrack: 换绑 / 解绑后立刻清掉该实例的旧连接 (没有也能用, 旧连接会自己超时)"
        echo "  column   : 控制台表格对齐"
    fi
    echo "对应的软件包:$pkgs"
    line
    if confirm "是否现在用 apt 安装这些软件包?" "y"; then
        apt-get update
        for p in $pkgs; do
            apt-get install -y "$p" || warn "软件包 $p 安装失败。"
        done
    fi
    for c in jq curl tar ip nft flock sha256sum; do
        if ! command -v "$c" >/dev/null 2>&1; then
            err "必需的命令 $c 仍然缺失, 无法继续。"
            exit 1
        fi
    done
}

check_kvm() {
    if [ -e /dev/kvm ]; then
        echo "/dev/kvm 存在, 可以创建 KVM 实例。"
        return 0
    fi
    line
    echo "没有找到 /dev/kvm。"
    echo "这台机器目前无法运行 KVM 实例 (需要宿主机商家开启嵌套虚拟化,"
    echo "并且本机内核加载了 kvm_intel / kvm_amd 模块)。"
    echo "节点管理和已有实例的对接仍然可以用, 但“一键创建 KVM 实例”会不可用。"
    line
    confirm "是否仍然继续安装?" || exit 1
}

check_incus() {
    local n
    if ! command -v incus >/dev/null 2>&1; then
        line
        echo "没有检测到 Incus。"
        if apt-cache policy incus 2>/dev/null | grep -q 'Candidate: [0-9]'; then
            if [ "$OS_ID" = "ubuntu" ]; then
                echo "软件源里有 incus 包。按 Incus 官方文档, Ubuntu 上跑虚拟机还需要 qemu-system。"
                if confirm "是否现在执行 apt-get install incus qemu-system ?" "y"; then
                    apt-get install -y incus qemu-system || { err "Incus 安装失败。"; exit 1; }
                else
                    echo "已取消。请自行安装 Incus 后重新运行本脚本。"; exit 1
                fi
            else
                echo "软件源里有 incus 包 (Debian 13 起自带, 含虚拟机所需依赖)。"
                if confirm "是否现在执行 apt-get install incus ?" "y"; then
                    apt-get install -y incus || { err "Incus 安装失败。"; exit 1; }
                else
                    echo "已取消。请自行安装 Incus 后重新运行本脚本。"; exit 1
                fi
            fi
        else
            echo "当前软件源里没有 incus 包 (Debian 12 / Ubuntu 22.04 等旧版本需要 Zabbly 仓库)。"
            echo "请按 https://github.com/zabbly/incus 的说明添加仓库并安装 Incus,"
            echo "然后重新运行本脚本。"
            exit 1
        fi
    fi

    if ! incus info >/dev/null 2>&1; then
        systemctl start incus >/dev/null 2>&1
        sleep 2
        if ! incus info >/dev/null 2>&1; then
            err "Incus 已安装但连不上守护进程。请检查: systemctl status incus"
            exit 1
        fi
    fi
    echo "Incus 版本: $(incus version 2>/dev/null | awk -F': ' '/Server/ {print $2}')"

    n=$(incus storage list --format csv 2>/dev/null | grep -c .)
    BRIDGES=$(incus network list --format json 2>/dev/null \
        | jq -r '.[] | select(.managed == true and .type == "bridge") | .name')
    if [ "$n" -eq 0 ] || [ -z "$BRIDGES" ]; then
        line
        echo "Incus 还没有初始化 (没有存储池或没有受管网桥)。"
        echo "可以执行 incus admin init --minimal 做最简初始化:"
        echo "  创建一个 dir 存储池 default 和一个带 NAT 的网桥 incusbr0。"
        echo "如果你想自己规划存储 (zfs / btrfs / lvm), 请选否, 手动执行 incus admin init 后再运行本脚本。"
        line
        if confirm "是否现在执行 incus admin init --minimal ?" "y"; then
            incus admin init --minimal || { err "Incus 初始化失败。"; exit 1; }
            BRIDGES=$(incus network list --format json 2>/dev/null \
                | jq -r '.[] | select(.managed == true and .type == "bridge") | .name')
        else
            echo "已取消。"; exit 1
        fi
    fi
    if [ -z "$BRIDGES" ]; then
        err "Incus 里没有受管网桥, 无法继续。"
        exit 1
    fi
}

choose_bridge() {
    local i sel b old nat v6
    declare -a list
    old=$(jq -r '.bridge // ""' "$SETTINGS_FILE" 2>/dev/null)
    i=1
    for b in $BRIDGES; do
        list[$i]="$b"
        i=$((i + 1))
    done
    if [ "${#list[@]}" -eq 1 ]; then
        BRIDGE="${list[1]}"
    else
        line
        echo "请选择实例所在的 Incus 受管网桥:"
        for i in "${!list[@]}"; do
            echo " [$i] ${list[$i]}  $(incus network get "${list[$i]}" ipv4.address 2>/dev/null)"
        done
        line
        read -r -p "请输入网桥序号${old:+ (回车沿用 $old)}: " sel
        case "$sel" in *[!0-9]*) err "选择无效。"; exit 1 ;; esac
        if [ -z "$sel" ] && [ -n "$old" ]; then
            BRIDGE="$old"
        elif [ -n "$sel" ] && [ -n "${list[$sel]:-}" ]; then
            BRIDGE="${list[$sel]}"
        else
            err "选择无效。"; exit 1
        fi
    fi
    BRIDGE_CIDR=$(incus network get "$BRIDGE" ipv4.address 2>/dev/null)
    case "$BRIDGE_CIDR" in
        */*) ;;
        *) err "网桥 $BRIDGE 没有 IPv4 地址 (ipv4.address=$BRIDGE_CIDR), 无法用于 NAT 实例。"; exit 1 ;;
    esac
    echo "已选择网桥: $BRIDGE ($BRIDGE_CIDR)"

    nat=$(incus network get "$BRIDGE" ipv4.nat 2>/dev/null)
    if [ "$nat" != "true" ]; then
        warn "网桥 $BRIDGE 的 ipv4.nat 不是 true, 实例将无法通过 NAT 上网。"
        if confirm "是否执行 incus network set $BRIDGE ipv4.nat true ?" "y"; then
            incus network set "$BRIDGE" ipv4.nat true || warn "设置失败, 请稍后手动处理。"
        fi
    fi

    BLOCK_V6="true"
    v6=$(incus network get "$BRIDGE" ipv6.address 2>/dev/null)
    if [ -n "$v6" ] && [ "$v6" != "none" ]; then
        line
        echo "网桥 $BRIDGE 开着 IPv6 ($v6)。"
        echo "实例的 IPv6 流量不会经过节点, 如果宿主机有 IPv6, 就会从宿主机的 v6 地址漏出去。"
        echo "建议关闭: incus network set $BRIDGE ipv6.address none"
        echo "(影响这个网桥上的全部实例; 实例重新获取地址后生效)"
        line
        if confirm "是否现在关闭网桥 $BRIDGE 的 IPv6?" "y"; then
            if incus network set "$BRIDGE" ipv6.address none; then
                echo "已关闭网桥 IPv6。"
            else
                warn "关闭失败, 请稍后手动执行上面的命令。"
            fi
        else
            BLOCK_V6="false"
            warn "你选择保留网桥 IPv6: 实例的 IPv6 流量将不受本工具约束, 可能从宿主机 v6 出口漏出。"
        fi
    fi
}

choose_wan() {
    local interfaces iface i sel def old defidx=""
    declare -a iface_list
    echo
    echo "正在检测网卡接口..."
    def=$(ip -4 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')
    old=$(jq -r '.wan_iface // ""' "$SETTINGS_FILE" 2>/dev/null)
    [ -n "$old" ] && ip link show "$old" >/dev/null 2>&1 && def="$old"
    interfaces=$(ip -o link show | awk -F': ' '{print $2}' | sed 's/@.*//' \
        | grep -vE '^(lo|tun|docker|veth|incusbr|lxdbr|virbr|tap|br-)')
    i=1
    for iface in $interfaces; do
        [ "$iface" = "$BRIDGE" ] && continue
        iface_list[$i]="$iface"
        [ "$iface" = "$def" ] && defidx="$i"
        i=$((i + 1))
    done
    if [ "${#iface_list[@]}" -eq 0 ]; then
        err "未检测到有效物理网卡。"
        exit 1
    fi
    line
    echo "请选择通往公网的物理网卡:"
    for i in "${!iface_list[@]}"; do
        if [ "$i" = "$defidx" ]; then
            echo " [$i] ${iface_list[$i]}  (默认路由所在网卡)"
        else
            echo " [$i] ${iface_list[$i]}"
        fi
    done
    line
    read -r -p "请输入网卡序号${defidx:+ (回车选 $defidx)}: " sel
    [ -z "$sel" ] && sel="$defidx"
    case "$sel" in *[!0-9]*) err "选择无效。"; exit 1 ;; esac
    if [ -z "$sel" ] || [ -z "${iface_list[$sel]:-}" ]; then
        err "选择无效。"
        exit 1
    fi
    WAN_IFACE="${iface_list[$sel]}"
    echo "已选择网卡: $WAN_IFACE"
}

choose_split() {
    local old c
    old=$(jq -r '.split // false' "$SETTINGS_FILE" 2>/dev/null)
    echo
    line
    echo "是否启用分流? (GitHub/软件源等不走节点, 经公网网卡直连)"
    echo "注意: 分流的那部分流量, 出口是宿主机的本机IP, 不是节点IP。"
    echo " 1. 是 - 启用分流"
    echo " 2. 否 - 实例流量全部走节点 (推荐)"
    line
    if [ "$old" = "true" ]; then
        read -r -p "请输入选项 (1-2, 回车沿用 1): " c
        [ -z "$c" ] && c=1
    else
        read -r -p "请输入选项 (1-2, 回车选 2): " c
        [ -z "$c" ] && c=2
    fi
    if [ "$c" = "1" ]; then
        ENABLE_SPLIT="true"
        echo "已启用分流模式"
    else
        ENABLE_SPLIT="false"
        echo "实例流量全部走节点"
    fi
}

# ------------------------------------------------------------
# 2. 旧版脚本遗留物
# ------------------------------------------------------------
LEGACY_NETS="140.82.112.0/20 143.55.64.0/20 185.199.108.0/22 192.30.252.0/22 20.201.28.0/24 4.208.26.0/24 44.205.64.0/20 52.1.184.0/21 54.198.86.0/24"

legacy_mangle_lines() {
    # $1 = 链名。输出旧脚本加进去的规则 (iptables -S 的格式)
    local pat="0x114|--dport 22 -j ACCEPT|--sport 22 -j ACCEPT" n
    command -v iptables >/dev/null 2>&1 || return 0
    for n in $LEGACY_NETS; do
        pat="$pat|-d ${n//./\\.} -j ACCEPT"
    done
    iptables -t mangle -S "$1" 2>/dev/null | grep -E -- "^-A $1 .*($pat)"
}

detect_legacy() {
    local p
    LEGACY_FOUND=""
    if [ -f /etc/systemd/system/keep-alive.service ] || systemctl is-active --quiet keep-alive 2>/dev/null; then
        LEGACY_FOUND="$LEGACY_FOUND
  - keep-alive.service (旧的路由保活服务)"
    fi
    if [ -f /root/keep_alive.sh ]; then
        LEGACY_FOUND="$LEGACY_FOUND
  - /root/keep_alive.sh"
    fi
    if ip link show tun0 >/dev/null 2>&1 && grep -qs '"interface_name": *"tun0"' "$ETC_DIR/config.json"; then
        LEGACY_FOUND="$LEGACY_FOUND
  - tun0 (旧配置创建的全局 tun, 停掉旧内核后自动消失)"
    fi
    if ip -4 rule show 2>/dev/null | grep -q 'lookup 100$'; then
        LEGACY_FOUND="$LEGACY_FOUND
  - ip rule: from all lookup 100 (把整机流量送进 tun0 的规则)"
    fi
    for p in 10 15 50 60 70; do
        if ip -4 rule show 2>/dev/null | awk -v p="$p:" '$1 == p' | grep -q 'lookup main'; then
            LEGACY_FOUND="$LEGACY_FOUND
  - ip rule: 优先级 $p 的 lookup main 例外规则 (SSH / fwmark / 内网段 / GitHub / Docker)"
        fi
    done
    if [ -n "$(ip -4 route show table 100 2>/dev/null)" ]; then
        LEGACY_FOUND="$LEGACY_FOUND
  - 路由表 100 (default dev tun0)"
    fi
    if [ -n "$(legacy_mangle_lines PREROUTING)$(legacy_mangle_lines OUTPUT)" ]; then
        LEGACY_FOUND="$LEGACY_FOUND
  - iptables mangle 表里的 0x114 connmark 规则和 SSH / GitHub / Docker 的 ACCEPT 规则"
    fi
    if [ -f "$ETC_DIR/config.json" ] && [ ! -d "$STATE_DIR" ]; then
        LEGACY_FOUND="$LEGACY_FOUND
  - $ETC_DIR/config.json (旧的单节点配置, 会先备份再替换)"
    fi
    [ -n "$LEGACY_FOUND" ]
}

cleanup_legacy() {
    local p n chain row cnt ts
    CLEANED=""

    if [ -f /etc/systemd/system/keep-alive.service ] || systemctl is-active --quiet keep-alive 2>/dev/null; then
        systemctl disable --now keep-alive >/dev/null 2>&1
        rm -f /etc/systemd/system/keep-alive.service
        CLEANED="$CLEANED
  - 已停止、禁用并删除 keep-alive.service"
    fi
    if [ -f /root/keep_alive.sh ]; then
        rm -f /root/keep_alive.sh
        CLEANED="$CLEANED
  - 已删除 /root/keep_alive.sh"
    fi

    # 先删规则再停旧内核: 规则一删, 整机流量立刻回到主路由表
    cnt=0
    n=0
    while ip -4 rule del priority 100 table 100 2>/dev/null; do
        cnt=$((cnt + 1)); n=$((n + 1)); [ "$n" -gt 200 ] && break
    done
    for p in 10 15 50 60 70; do
        n=0
        while ip -4 rule del priority "$p" table main 2>/dev/null; do
            cnt=$((cnt + 1)); n=$((n + 1)); [ "$n" -gt 200 ] && break
        done
    done
    [ "$cnt" -gt 0 ] && CLEANED="$CLEANED
  - 已删除旧的策略路由 $cnt 条 (lookup 100 以及优先级 10/15/50/60/70 的 lookup main 例外)"

    if [ -n "$(ip -4 route show table 100 2>/dev/null)" ]; then
        ip -4 route flush table 100 2>/dev/null
        CLEANED="$CLEANED
  - 已清空路由表 100"
    fi

    cnt=0
    for chain in PREROUTING OUTPUT; do
        while read -r row; do
            [ -n "$row" ] || continue
            # shellcheck disable=SC2086
            if iptables -t mangle ${row/-A/-D} 2>/dev/null; then
                cnt=$((cnt + 1))
            fi
        done <<< "$(legacy_mangle_lines "$chain")"
    done
    [ "$cnt" -gt 0 ] && CLEANED="$CLEANED
  - 已删除 iptables mangle 表里的旧规则 $cnt 条 (0x114 connmark、SSH / GitHub / Docker 例外)"

    if systemctl is-active --quiet sing-box 2>/dev/null; then
        systemctl stop sing-box >/dev/null 2>&1
        CLEANED="$CLEANED
  - 已停止旧的 sing-box 服务 (tun0 随之消失)"
    fi
    if ip link show tun0 >/dev/null 2>&1; then
        CLEANED="$CLEANED
  - 注意: tun0 仍然存在, 它不是旧 sing-box 留下的 (可能属于别的程序), 没有动它"
    fi

    if [ -f "$ETC_DIR/config.json" ] && [ ! -d "$STATE_DIR" ]; then
        ts=$(date +%Y%m%d%H%M%S)
        LEGACY_CONFIG="$ETC_DIR/config.json.legacy-$ts"
        cp -f "$ETC_DIR/config.json" "$LEGACY_CONFIG"
        CLEANED="$CLEANED
  - 已把旧配置备份为 $LEGACY_CONFIG"
    fi
    systemctl daemon-reload
}

handle_legacy() {
    LEGACY_CONFIG=""
    if ! detect_legacy; then
        echo "没有发现旧版脚本的遗留物。"
        return 0
    fi
    echo
    line
    echo "检测到旧版单节点脚本留下的东西:$LEGACY_FOUND"
    line
    echo "新版不再把整机流量送进 tun, 这些都需要清理, 否则宿主机流量仍会走旧的代理。"
    echo "清理时旧节点的代理会立即停用; SSH 走主路由表, 不会断。"
    if ! confirm "是否现在清理?" "y"; then
        echo "已取消安装。旧版规则和新版不能共存。"
        exit 1
    fi
    cleanup_legacy
    echo "清理完成:$CLEANED"
}

# 把旧 config.json 里 tag 为 proxy 的出站导入成第一个节点
import_legacy_node() {
    local node
    [ -n "$LEGACY_CONFIG" ] && [ -f "$LEGACY_CONFIG" ] || return 0
    [ "$(jq -r '.nodes | length' "$NODES_FILE" 2>/dev/null)" = "0" ] || return 0
    node=$(jq -c '
        ([.outbounds[]? | select(.tag == "proxy")] | .[0]) as $o
        | if $o == null then empty
          elif $o.type == "socks" then
            {name: "旧节点", type: "socks", server: $o.server, port: $o.server_port,
             username: ($o.username // ""), password: ($o.password // ""), uot: ($o.udp_over_tcp == true)}
          elif $o.type == "shadowsocks" then
            {name: "旧节点", type: "shadowsocks", server: $o.server, port: $o.server_port,
             method: $o.method, password: $o.password, uot: ($o.udp_over_tcp == true)}
          elif $o.type == "vless" then
            {name: "旧节点", type: "vless", server: $o.server, port: $o.server_port,
             uuid: $o.uuid, flow: ($o.flow // ""),
             security: (if $o.tls.reality.enabled == true then "reality"
                        elif $o.tls.enabled == true then "tls" else "none" end),
             sni: ($o.tls.server_name // ""), fingerprint: ($o.tls.utls.fingerprint // ""),
             public_key: ($o.tls.reality.public_key // ""), short_id: ($o.tls.reality.short_id // ""),
             insecure: false}
          else empty end' "$LEGACY_CONFIG" 2>/dev/null)
    if [ -z "$node" ]; then
        echo "旧配置里没有解析出可导入的节点 (文件可能不是合法 JSON), 请稍后在控制台里手动添加。"
        return 0
    fi
    echo
    echo "旧配置里的节点: $(jq -r '"\(.type) \(.server):\(.port)"' <<< "$node")"
    if confirm "是否把它导入为新版的第一个节点 (n1)?" "y"; then
        jq -n --argjson n "$node" '{nodes: [$n + {idx: 1, id: "n1"}]}' > "$NODES_FILE.tmp" \
            && mv -f "$NODES_FILE.tmp" "$NODES_FILE" && chmod 600 "$NODES_FILE"
        echo "已导入。旧配置里若开了 udp_over_tcp, 这里按原样保留。"
    fi
}

# ------------------------------------------------------------
# 3. 安装内核
# ------------------------------------------------------------
verify_tarball() {
    local f="$1" sum
    [ -s "$f" ] || return 1
    if [ "$SINGBOX_VERSION" != "$PINNED_VERSION" ]; then
        return 0
    fi
    sum=$(sha256sum "$f" | awk '{print $1}')
    if [ "$sum" != "$CORE_SHA256" ]; then
        warn "SHA-256 校验不一致 (期望 $CORE_SHA256, 实际 $sum), 丢弃该文件。"
        return 1
    fi
    return 0
}

install_core() {
    local name url work tgz bin m got=0
    echo
    echo "正在安装 Sing-box 内核..."
    if [ -x "$CORE_BIN" ] && "$CORE_BIN" version 2>/dev/null | head -n 1 | grep -q " $SINGBOX_VERSION\$"; then
        echo "内核已是 v$SINGBOX_VERSION, 跳过下载。"
        return 0
    fi
    if [ "$SINGBOX_VERSION" != "$PINNED_VERSION" ]; then
        warn "你指定了 v$SINGBOX_VERSION。本脚本生成的配置是按 v$PINNED_VERSION 的文档写的, 且该版本没有内置校验值。"
        confirm "是否继续?" || exit 1
    fi
    name="sing-box-${SINGBOX_VERSION}-linux-${ARCH}"
    url="https://github.com/SagerNet/sing-box/releases/download/v${SINGBOX_VERSION}/${name}.tar.gz"
    work=$(mktemp -d /tmp/sing-box-install.XXXXXX) || exit 1
    tgz="$work/sing-box.tar.gz"

    if [ -s /root/sing-box.tar.gz ]; then
        echo "发现 /root/sing-box.tar.gz, 尝试使用这个本地文件..."
        cp -f /root/sing-box.tar.gz "$tgz"
        if verify_tarball "$tgz"; then got=1; else rm -f "$tgz"; fi
    fi
    if [ "$got" = "0" ]; then
        echo "从 GitHub 下载 sing-box v${SINGBOX_VERSION} (${ARCH})..."
        if curl -fL --connect-timeout 15 --max-time 600 -o "$tgz" "$url" && verify_tarball "$tgz"; then
            got=1
        fi
    fi
    if [ "$got" = "0" ]; then
        for m in $GH_MIRRORS; do
            echo "GitHub 下载失败，尝试备用源 $m ..."
            rm -f "$tgz"
            if curl -fL --connect-timeout 15 --max-time 600 -o "$tgz" "${m}${url}" && verify_tarball "$tgz"; then
                got=1
                break
            fi
        done
    fi
    if [ "$got" = "0" ]; then
        rm -rf "$work"
        err "sing-box 下载失败，请检查网络连接"
        echo "你可以手动下载下面这个文件, 放到 /root/sing-box.tar.gz 后重新运行:"
        echo "  $url"
        exit 1
    fi

    if ! tar -xzf "$tgz" -C "$work"; then
        rm -rf "$work"
        err "解压失败"
        exit 1
    fi
    bin=$(find "$work" -type f -name sing-box | head -n 1)
    if [ -z "$bin" ] || ! chmod +x "$bin" || ! "$bin" version >/dev/null 2>&1; then
        rm -rf "$work"
        err "压缩包里没有可运行的 sing-box"
        exit 1
    fi
    install -m 755 "$bin" "$CORE_BIN"
    rm -rf "$work"
    echo "Sing-box 版本: $("$CORE_BIN" version | head -n 1)"
}

# ------------------------------------------------------------
# 4. 写入控制台 / 守护脚本、systemd 单元
# ------------------------------------------------------------
write_wrapper() {
    cat > "$WRAPPER_BIN" << 'EOF'
#!/bin/bash
# sing-box 命令入口:
#   不带参数   -> 进入中文控制台
#   带参数     -> 原样交给内核 /usr/local/bin/sing-box-core (version / check / run ...)
if [ "$#" -eq 0 ]; then
    exec /usr/local/lib/sing-box-mgr/sbm.sh menu
fi
exec /usr/local/bin/sing-box-core "$@"
EOF
    chmod 755 "$WRAPPER_BIN"
}

write_units() {
    cat > /etc/systemd/system/sing-box.service << 'EOF'
[Unit]
Description=sing-box Service (multi-node egress, managed by sing-box-mgr)
Documentation=https://sing-box.sagernet.org/
After=network.target nss-lookup.target network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/sing-box-core run -c /etc/sing-box/config.json
Restart=always
RestartSec=3
LimitNOFILE=1048576
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW CAP_SYS_PTRACE CAP_DAC_READ_SEARCH
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW CAP_SYS_PTRACE CAP_DAC_READ_SEARCH
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF

    # 守护先于 Incus 启动: 实例开机自启之前, 对接规则和兜底路由就已经在了
    cat > /etc/systemd/system/sing-box-guard.service << 'EOF'
[Unit]
Description=sing-box-mgr Routing Guard (policy rules / route tables / nft)
After=local-fs.target
Before=incus.service incus-startup.service

[Service]
Type=simple
ExecStartPre=-/usr/local/lib/sing-box-mgr/sbm.sh apply
ExecStart=/usr/local/lib/sing-box-mgr/sbm.sh guard
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF

    # systemd-networkd 默认会在重启 / 重新配置时删掉"不是它自己加的"策略路由
    if systemctl is-enabled --quiet systemd-networkd 2>/dev/null || systemctl is-active --quiet systemd-networkd 2>/dev/null; then
        mkdir -p /etc/systemd/networkd.conf.d
        cat > /etc/systemd/networkd.conf.d/90-sing-box-mgr.conf << 'EOF'
# 由 sing-box-mgr 安装: 不要清理其他程序添加的策略路由和路由
[Network]
ManageForeignRoutingPolicyRules=no
ManageForeignRoutes=no
EOF
        NETWORKD_DROPIN=1
    fi
    systemctl daemon-reload
}

write_sbm() {
    cat > "$SBM" << 'SBM_PAYLOAD_EOF_7f3a9c'
#!/bin/bash
# ============================================================
#  SingBox 多节点出口 · Incus 实例对接  控制台 / 路由守护
#  LazyCat
#
#  本文件由 install.sh 安装到 /usr/local/lib/sing-box-mgr/sbm.sh
#  /usr/local/bin/sing-box (不带参数) 会进入这里的中文控制台。
#
#  子命令:
#    menu        中文控制台 (默认)
#    apply       幂等地应用路由表 / 策略路由 / nft 规则 (一次)
#    guard       守护循环, 由 sing-box-guard.service 调用
#    regen       由节点清单重新生成 config.json, 校验后重启内核
#    gen-config  只把生成的 config.json 打印到标准输出 (不落盘)
#    status      打印状态总览
#    uninstall   卸载
# ============================================================

SBM_VERSION="2.1.0"

CORE_BIN="${SBM_CORE_BIN:-/usr/local/bin/sing-box-core}"
ETC_DIR="${SBM_ETC_DIR:-/etc/sing-box}"
RUN_DIR="${SBM_RUN_DIR:-/run/sing-box-mgr}"
LIB_DIR="/usr/local/lib/sing-box-mgr"
STATE_DIR="$ETC_DIR/mgr"
CONFIG_FILE="$ETC_DIR/config.json"
NODES_FILE="$STATE_DIR/nodes.json"
BINDS_FILE="$STATE_DIR/bindings.json"
SETTINGS_FILE="$STATE_DIR/settings.json"
LOCK_FILE="$RUN_DIR/lock"

CORE_SERVICE="sing-box"
GUARD_SERVICE="sing-box-guard"

# ---- 路由设计用到的常量 ------------------------------------
TABLE_BASE=100          # 节点 nX 的路由表号 = 100 + X  (101, 102, ...)
PRIO_MARK=2100          # ip rule: 端口转发回包 (fwmark) -> main
PRIO_BIND=2200          # ip rule: from <实例IP> lookup <节点表>
FWMARK="0x5342"         # connmark / fwmark, 标记"从公网网卡进来的连接"
NFT_TABLE="sbmgr"       # 本工具独占的 nft 表名 (ip / ip6 两个族)
TUN_PREFIX="tun-n"      # 节点 nX 的 tun 设备名 = tun-nX
TEST_PORT_BASE=20800    # 节点 nX 的本地测试入站 = 127.0.0.1:(20800 + X)
MAX_NODES=99
GUARD_INTERVAL=3
AUTO_EVERY=2            # 守护每隔几轮巡检一次 Incus (自动对接新实例 / 释放已删除实例的节点)
AUTO_WAIT=45            # 运行中但还查不到内网 IP 的新实例 (多半是刚开机), 最多等它这么多秒再分配地址
SPEED_URLS="https://osk-jp-ping.vultr.com/vultr.com.1000MB.bin https://hnd-jp-ping.vultr.com/vultr.com.1000MB.bin https://proof.ovh.net/files/1Gb.dat https://nbg1-speed.hetzner.com/1GB.bin"

DEFAULT_SPLIT_DOMAINS='["github.com","githubusercontent.com","githubassets.com","github.io","docker.io","docker.com","dockerhub.com","debian.org","ubuntu.com","canonical.com","centos.org","fedoraproject.org","redhat.com","alpinelinux.org","archlinux.org","npmjs.org","npmjs.com","yarnpkg.com","pypi.org","pythonhosted.org","golang.org","go.dev","proxy.golang.org","maven.org","mvnrepository.com","rubygems.org","crates.io","packagist.org","cloudflare.com","fastly.net","akamai.net"]'

# ============================================================
#  通用小工具
# ============================================================
line()  { echo "----------------------------------------"; }
dline() { echo "========================================"; }
err()   { echo "错误: $*" >&2; }
warn()  { echo "注意: $*" >&2; }

pause() {
    echo
    read -r -p "按回车键继续..." _ || true
}

# confirm "提示" [y|n(默认)]
confirm() {
    local ans def="${2:-n}" hint="[y/N]"
    [ "$def" = "y" ] && hint="[Y/n]"
    read -r -p "$1 $hint: " ans || return 1
    [ -z "$ans" ] && ans="$def"
    case "$ans" in
        y|Y|yes|YES|Yes) return 0 ;;
        *) return 1 ;;
    esac
}

# ask 变量名 "提示" ["默认值"]
ask() {
    local __v __p="$2"
    [ -n "${3:-}" ] && __p="$2 [$3]"
    read -r -p "$__p: " __v || __v=""
    [ -z "$__v" ] && __v="${3:-}"
    printf -v "$1" '%s' "$__v"
}

need_root() {
    if [ "$(id -u)" -ne 0 ]; then
        err "请使用 root 运行。"
        exit 1
    fi
}

is_ipv4() {
    local ip="$1" a b c d
    case "$ip" in
        ''|*[!0-9.]*) return 1 ;;
    esac
    IFS=. read -r a b c d <<< "$ip"
    [ -n "$a" ] && [ -n "$b" ] && [ -n "$c" ] && [ -n "$d" ] || return 1
    [ "$a" -le 255 ] && [ "$b" -le 255 ] && [ "$c" -le 255 ] && [ "$d" -le 255 ] 2>/dev/null
}

is_ifname() {
    case "$1" in
        ''|*[!A-Za-z0-9_.@-]*) return 1 ;;
    esac
    [ "${#1}" -le 15 ]
}

is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

ip2int() {
    local a b c d
    IFS=. read -r a b c d <<< "$1"
    echo $(( (a << 24) + (b << 16) + (c << 8) + d ))
}

int2ip() {
    echo "$(( ($1 >> 24) & 255 )).$(( ($1 >> 16) & 255 )).$(( ($1 >> 8) & 255 )).$(( $1 & 255 ))"
}

# 表格输出: 标准输入为制表符分隔的行
tbl() {
    if command -v column >/dev/null 2>&1; then
        column -t -s "$(printf '\t')"
    else
        cat
    fi
}

shuffle_lines() {
    if command -v shuf >/dev/null 2>&1; then
        shuf
    else
        awk 'BEGIN{srand()} {print rand() "\t" $0}' | sort -n | cut -f2-
    fi
}

# write_json 目标文件   (内容从标准输入读; 校验是合法 JSON 后原子替换)
write_json() {
    local target="$1" tmp
    tmp=$(mktemp "${target}.XXXXXX") || return 1
    if cat > "$tmp" && jq -e . "$tmp" >/dev/null 2>&1; then
        chmod 600 "$tmp"
        mv -f "$tmp" "$target"
    else
        rm -f "$tmp"
        return 1
    fi
}

ensure_state() {
    mkdir -p "$STATE_DIR" "$RUN_DIR" 2>/dev/null
    chmod 700 "$STATE_DIR" 2>/dev/null
    [ -s "$NODES_FILE" ]    || echo '{"nodes":[]}'    | write_json "$NODES_FILE"
    [ -s "$BINDS_FILE" ]    || echo '{"bindings":[],"excluded":[]}' | write_json "$BINDS_FILE"
    if [ ! -s "$SETTINGS_FILE" ]; then
        jq -n --argjson sd "$DEFAULT_SPLIT_DOMAINS" '{
            wan_iface: "", bridge: "", bridge_cidr: "",
            split: false, split_domains: $sd,
            block_unbound: false, block_ipv6: true,
            auto_bind: true, tun_stack: "gvisor",
            dns_server: "8.8.8.8", dns_type: "tcp",
            log_level: "info"
        }' | write_json "$SETTINGS_FILE"
    fi
}

# ---- settings.json 读写 ------------------------------------
sget()      { jq -r --arg k "$1" '.[$k] | if . == null then "" else tostring end' "$SETTINGS_FILE" 2>/dev/null; }
sget_bool() { [ "$(jq -r --arg k "$1" '.[$k] == true' "$SETTINGS_FILE" 2>/dev/null)" = "true" ]; }
sset()      { jq --arg k "$1" --argjson v "$2" '.[$k] = $v' "$SETTINGS_FILE" | write_json "$SETTINGS_FILE"; }
sset_str()  { jq --arg k "$1" --arg v "$2" '.[$k] = $v' "$SETTINGS_FILE" | write_json "$SETTINGS_FILE"; }

# 新实例自动对接: 没有这个键 (旧版升级上来) 时按"开"处理
auto_bind_on() { [ "$(jq -r '.auto_bind != false' "$SETTINGS_FILE" 2>/dev/null)" = "true" ]; }

core_active()  { systemctl is-active --quiet "$CORE_SERVICE" 2>/dev/null; }
guard_active() { systemctl is-active --quiet "$GUARD_SERVICE" 2>/dev/null; }

# ============================================================
#  config.json 生成 (全部用 jq 构造, 不拼接字符串)
# ============================================================
# build_config [节点清单文件]   -> 标准输出
build_config() {
    local nodes="${1:-$NODES_FILE}"
    jq -n \
        --slurpfile N "$nodes" \
        --slurpfile S "$SETTINGS_FILE" \
        --argjson test_base "$TEST_PORT_BASE" \
        --argjson default_split "$DEFAULT_SPLIT_DOMAINS" '
    def clean: with_entries(select(.value != null and .value != ""));

    def outbound:
        if .type == "socks" then
            ({type: "socks", tag: .id, server: .server, server_port: .port, version: "5",
              username: (.username // ""), password: (.password // "")} | clean)
            + (if .uot == true then {udp_over_tcp: true} else {} end)
        elif .type == "shadowsocks" then
            {type: "shadowsocks", tag: .id, server: .server, server_port: .port,
             method: .method, password: .password}
            + (if .uot == true then {udp_over_tcp: true} else {} end)
        elif .type == "vless" then
            ({type: "vless", tag: .id, server: .server, server_port: .port,
              uuid: .uuid, flow: (.flow // "")} | clean)
            + {packet_encoding: "xudp"}
            + (if (.security // "none") == "none" then {}
               else {tls: (
                    ({enabled: true, server_name: (.sni // "")} | clean)
                    + (if .insecure == true then {insecure: true} else {} end)
                    + (if .security == "reality" then
                            {utls: {enabled: true, fingerprint: (if (.fingerprint // "") == "" then "chrome" else .fingerprint end)},
                             reality: {enabled: true, public_key: .public_key, short_id: (.short_id // "")}}
                       elif (.fingerprint // "") != "" then
                            {utls: {enabled: true, fingerprint: .fingerprint}}
                       else {} end)
                    )}
               end)
        else error("未知的节点类型: \(.type)") end;

    ($N[0].nodes // []) as $nodes
    | ($S[0] // {}) as $s
    | ($s.dns_server // "8.8.8.8") as $dns_ip
    | ($s.dns_type // "tcp") as $dns_type
    | (if ($s.tun_stack == "mixed" or $s.tun_stack == "system") then $s.tun_stack else "gvisor" end) as $stack
    | [$nodes[] | "tun-" + .id]  as $tuns
    | [$nodes[] | "test-" + .id] as $tests
    | (if (($s.split_domains // []) | length) > 0 then $s.split_domains else $default_split end) as $split_domains
    | {
        log: {level: ($s.log_level // "info"), timestamp: true},

        dns: {
            servers: (
                [{type: "local", tag: "dns-local"}]
                + [$nodes[] | {type: $dns_type, tag: ("dns-" + .id), server: $dns_ip, detour: .id}]
            ),
            rules: [$nodes[] | {inbound: ["tun-" + .id, "test-" + .id], action: "route", server: ("dns-" + .id)}],
            final: "dns-local",
            strategy: "ipv4_only"
        },

        inbounds: [
            $nodes[]
            | {type: "tun", tag: ("tun-" + .id), interface_name: ("tun-" + .id),
               address: ["198.18.\(.idx).1/30"], mtu: 1500,
               auto_route: false, stack: $stack},
              {type: "mixed", tag: ("test-" + .id), listen: "127.0.0.1",
               listen_port: ($test_base + .idx)}
        ],

        outbounds: (
            [$nodes[] | outbound]
            + [({type: "direct", tag: "direct", bind_interface: ($s.wan_iface // "")} | clean)]
        ),

        route: {
            rules: (
                if ($nodes | length) == 0 then []
                else
                    (if $s.split == true then
                        [{inbound: $tuns, action: "sniff"},
                         {inbound: $tuns, protocol: "dns", action: "hijack-dns"}]
                     else [] end)
                    + [{inbound: $tuns, port: 53, action: "hijack-dns"}]
                    + [$nodes[] | {inbound: ["test-" + .id], action: "route", outbound: .id}]
                    + [{inbound: $tuns, ip_is_private: true, action: "reject"}]
                    + (if $s.split == true then
                        [{inbound: $tuns, domain_suffix: $split_domains, action: "route", outbound: "direct"}]
                       else [] end)
                    + [$nodes[] | {inbound: ["tun-" + .id], action: "route", outbound: .id}]
                    + [{inbound: ($tuns + $tests), action: "reject"}]
                end
            ),
            final: "direct",
            default_domain_resolver: "dns-local"
        }
    }'
}

# 等内核起来并且所有节点的 tun 都出现 (最多约 12 秒)
wait_core() {
    local i idx ok idxs
    idxs=$(jq -r '.nodes[].idx' "$NODES_FILE" 2>/dev/null)
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24; do
        if core_active; then
            ok=1
            for idx in $idxs; do
                ip link show "${TUN_PREFIX}${idx}" >/dev/null 2>&1 || ok=0
            done
            [ "$ok" = "1" ] && [ "$i" -ge 3 ] && return 0
        fi
        sleep 0.5
    done
    return 1
}

# apply_config [候选节点清单文件]
#   生成 -> sing-box-core check -> 通过才替换并重启; 失败保留旧配置。
#   给了候选节点清单时, 只有校验通过才会把它提交成正式的 nodes.json。
apply_config() {
    local cand="${1:-}" src tmp out unchanged=0 had_bak=0
    src="$NODES_FILE"
    [ -n "$cand" ] && src="$cand"
    tmp="$ETC_DIR/.config.candidate.$$.json"

    if ! build_config "$src" > "$tmp" 2> "$tmp.err"; then
        err "生成配置失败, 已保留旧配置。原因:"
        cat "$tmp.err" >&2
        rm -f "$tmp" "$tmp.err"
        return 1
    fi
    rm -f "$tmp.err"

    if [ ! -x "$CORE_BIN" ]; then
        err "找不到内核 $CORE_BIN, 无法校验配置, 已保留旧配置。"
        rm -f "$tmp"
        return 1
    fi
    if ! out=$("$CORE_BIN" check -c "$tmp" 2>&1); then
        err "内核校验 (sing-box-core check) 未通过, 已保留旧配置。原因:"
        echo "$out" >&2
        rm -f "$tmp"
        return 1
    fi

    cmp -s "$tmp" "$CONFIG_FILE" 2>/dev/null && unchanged=1

    if [ -f "$CONFIG_FILE" ]; then
        cp -f "$CONFIG_FILE" "$CONFIG_FILE.bak"
        had_bak=1
    fi
    if [ -n "$cand" ]; then
        cp -f "$NODES_FILE" "$NODES_FILE.bak"
        chmod 600 "$cand"
        mv -f "$cand" "$NODES_FILE"
    fi
    chmod 600 "$tmp"
    mv -f "$tmp" "$CONFIG_FILE"

    if [ "$unchanged" = "1" ] && core_active; then
        apply_network
        echo "配置内容没有变化, 无需重启内核。"
        return 0
    fi

    echo "配置校验通过, 正在重启内核 (所有已对接实例的连接会瞬断一次)..."
    systemctl restart "$CORE_SERVICE"
    if wait_core; then
        apply_network
        echo "新配置已生效。"
        return 0
    fi

    err "内核用新配置启动失败, 正在回滚到旧配置。最近的日志:"
    journalctl -u "$CORE_SERVICE" -n 15 --no-pager 2>/dev/null >&2
    if [ -n "$cand" ] && [ -f "$NODES_FILE.bak" ]; then
        cp -f "$NODES_FILE.bak" "$NODES_FILE"
    fi
    if [ "$had_bak" = "1" ]; then
        cp -f "$CONFIG_FILE.bak" "$CONFIG_FILE"
    else
        # 之前没有配置可回滚 (首次生成): 按回滚后的节点清单重新生成
        build_config > "$CONFIG_FILE" 2>/dev/null
    fi
    systemctl restart "$CORE_SERVICE"
    wait_core
    apply_network
    return 1
}

# ============================================================
#  路由表 / 策略路由 / nft  (幂等, 守护和控制台共用)
# ============================================================
sysctl_set() {
    local f="/proc/sys/$1"
    [ -w "$f" ] || return 0
    [ "$(cat "$f" 2>/dev/null)" = "$2" ] || echo "$2" > "$f" 2>/dev/null
}

# 输出:  NODE <idx>            每个节点一行
#        BIND <实例IP> <idx>   每个有效对接一行
plan_lines() {
    jq -rn --slurpfile N "$NODES_FILE" --slurpfile B "$BINDS_FILE" '
        ($N[0].nodes // []) as $nodes
        | ($nodes[] | "NODE \(.idx)"),
          ( ($B[0].bindings // [])[] as $b
            | $nodes[] | select(.id == $b.node)
            | "BIND \($b.ip) \(.idx)" )'
}

# 同步 PRIO_BIND 优先级上的规则。$1 = 期望的 "源IP 表号" 列表 (每行一条)
# 先加缺的, 再删多的: 换绑时新旧规则短暂并存, 不会出现"两条都没有"的窗口。
sync_bind_rules() {
    local desired="$1" actual src tbl row key seen=""
    actual=$(ip -4 rule show 2>/dev/null | awk -v p="${PRIO_BIND}:" '$1 == p')

    while read -r src tbl; do
        [ -n "$src" ] || continue
        if ! printf '%s\n' "$actual" | awk -v s="$src" -v t="$tbl" \
            'NF == 5 && $2 == "from" && $3 == s && $4 == "lookup" && $5 == t {f = 1} END {exit !f}'; then
            if ip -4 rule add priority "$PRIO_BIND" from "$src" lookup "$tbl" 2>/dev/null; then
                echo "已添加对接规则: from $src lookup $tbl"
            fi
        fi
    done <<< "$desired"

    while read -r row; do
        [ -n "$row" ] || continue
        # shellcheck disable=SC2086
        set -- $row
        if [ "$#" -eq 5 ] && [ "$2" = "from" ] && [ "$4" = "lookup" ]; then
            key="$3 $5"
            if printf '%s\n' "$desired" | grep -qxF "$key" && ! printf '%s\n' "$seen" | grep -qxF "$key"; then
                seen="$seen
$key"
                continue
            fi
            ip -4 rule del priority "$PRIO_BIND" from "$3" lookup "$5" 2>/dev/null \
                && echo "已移除多余规则: from $3 lookup $5"
        else
            # 形状不认识的规则: 按它自己的完整条件去删, 绝不只按优先级删 (那样可能误删有效规则)
            shift
            # shellcheck disable=SC2068
            if ip -4 rule del priority "$PRIO_BIND" $@ 2>/dev/null; then
                echo "已移除无法识别的规则: $row"
            elif [ ! -e "$RUN_DIR/warned.rule" ]; then
                echo "优先级 $PRIO_BIND 上有一条不是本工具添加的规则, 删不掉, 请手动检查: $row" >&2
                : > "$RUN_DIR/warned.rule"
            fi
        fi
    done <<< "$actual"
}

# fwmark 规则: 有且只有一条
sync_mark_rule() {
    local n
    n=$(ip -4 rule show 2>/dev/null | awk -v p="${PRIO_MARK}:" '$1 == p' | grep -c "fwmark $FWMARK lookup main")
    if [ "$n" -eq 0 ]; then
        ip -4 rule add priority "$PRIO_MARK" fwmark "$FWMARK" lookup main 2>/dev/null \
            && echo "已添加端口转发回包规则: fwmark $FWMARK lookup main"
    fi
    while [ "$n" -gt 1 ]; do
        ip -4 rule del priority "$PRIO_MARK" fwmark "$FWMARK" lookup main 2>/dev/null
        n=$((n - 1))
    done
}

# 生成 ip 族的 nft 规则文本。参数: wan br gw dns block(0/1) elems(逗号分隔)
nft_rules_v4() {
    local wan="$1" br="$2" gw="$3" dns="$4" block="$5" elems="$6"
    echo "table ip $NFT_TABLE"
    echo "delete table ip $NFT_TABLE"
    echo "table ip $NFT_TABLE {"
    echo "    set bound {"
    echo "        type ipv4_addr"
    if [ -n "$elems" ]; then
        echo "        elements = { $elems }"
    fi
    echo "    }"
    # 从公网网卡进来的新连接打 connmark; 实例回包时还原成 fwmark, 走主路由表
    echo "    chain pre_mangle {"
    echo "        type filter hook prerouting priority -150; policy accept;"
    if [ -n "$wan" ]; then
        echo "        iifname \"$wan\" ct state new ct mark set $FWMARK"
    fi
    if [ -n "$br" ]; then
        echo "        iifname \"$br\" ct mark $FWMARK meta mark set $FWMARK"
    fi
    echo "    }"
    # 已对接实例发给网桥网关 (Incus dnsmasq) 的 DNS, 改写目的地址后会被策略路由送进 tun
    echo "    chain pre_nat {"
    echo "        type nat hook prerouting priority -100; policy accept;"
    if [ -n "$br" ] && [ -n "$gw" ] && [ -n "$dns" ]; then
        echo "        iifname \"$br\" ip saddr @bound ip daddr $gw udp dport 53 dnat to $dns"
        echo "        iifname \"$br\" ip saddr @bound ip daddr $gw tcp dport 53 dnat to $dns"
    fi
    echo "    }"
    # 兜底: 已对接实例的转发流量只允许去 tun (或是端口转发的回包), 否则丢弃
    echo "    chain forward {"
    echo "        type filter hook forward priority 0; policy accept;"
    if [ -n "$br" ]; then
        echo "        iifname \"$br\" ct mark $FWMARK accept"
        echo "        iifname \"$br\" oifname \"$br\" accept"
        echo "        iifname \"$br\" ip saddr @bound oifname \"${TUN_PREFIX}*\" accept"
        echo "        iifname \"$br\" ip saddr @bound drop"
        if [ "$block" = "1" ]; then
            echo "        iifname \"$br\" drop"
        fi
    fi
    echo "    }"
    echo "}"
}

nft_rules_v6() {
    local br="$1"
    echo "table ip6 $NFT_TABLE"
    echo "delete table ip6 $NFT_TABLE"
    echo "table ip6 $NFT_TABLE {"
    echo "    chain forward {"
    echo "        type filter hook forward priority 0; policy accept;"
    echo "        iifname \"$br\" drop"
    echo "        oifname \"$br\" drop"
    echo "    }"
    echo "}"
}

# nft_sync 族 规则文本    (内容没变且表还在就不动)
nft_sync() {
    local fam="$1" rules="$2" sum old
    sum=$(printf '%s\n' "$rules" | cksum)
    old=$(cat "$RUN_DIR/nft.$fam.sum" 2>/dev/null)
    if [ "$sum" = "$old" ] && nft list table "$fam" "$NFT_TABLE" >/dev/null 2>&1; then
        return 0
    fi
    if printf '%s\n' "$rules" | nft -f - 2> "$RUN_DIR/nft.$fam.err"; then
        echo "$sum" > "$RUN_DIR/nft.$fam.sum"
        echo "已(重新)加载 nft 表: $fam $NFT_TABLE"
    else
        rm -f "$RUN_DIR/nft.$fam.sum"
        echo "加载 nft 表 $fam $NFT_TABLE 失败: $(head -n 3 "$RUN_DIR/nft.$fam.err" | tr '\n' ' ')" >&2
        return 1
    fi
}

_apply_network() {
    local wan br cidr gw dns block v6 plan kind a b idx tbl dev desired="" elems=""

    [ -s "$SETTINGS_FILE" ] && [ -s "$NODES_FILE" ] && [ -s "$BINDS_FILE" ] || return 0

    IFS='|' read -r wan br cidr dns block v6 <<< "$(jq -r '
        [ (.wan_iface // ""), (.bridge // ""), (.bridge_cidr // ""), (.dns_server // "8.8.8.8"),
          (if .block_unbound == true then "1" else "0" end),
          (if .block_ipv6 == false then "0" else "1" end) ] | join("|")' "$SETTINGS_FILE" 2>/dev/null)"

    is_ifname "$wan" || wan=""
    is_ifname "$br"  || br=""
    gw="${cidr%%/*}"
    is_ipv4 "$gw"  || gw=""
    is_ipv4 "$dns" || dns=""

    if ! plan=$(plan_lines 2>/dev/null); then
        echo "读取节点清单 / 对接关系失败, 本轮不改动路由。" >&2
        return 1
    fi

    sysctl_set net/ipv4/ip_forward 1
    # 端口转发进来的包, 反向路由查出来是 tun, 严格模式的 rp_filter 会把它丢掉
    [ -n "$wan" ] && sysctl_set "net/ipv4/conf/$wan/rp_filter" 2

    # ---- 每个节点一张路由表 ----
    while read -r kind a b; do
        [ "$kind" = "NODE" ] || continue
        is_uint "$a" || continue
        idx="$a"
        tbl=$((TABLE_BASE + idx))
        dev="${TUN_PREFIX}${idx}"
        # 兜底路由: tun 没了 (节点挂 / 内核停) 就直接不可达, 不会漏到主路由表
        if ! ip -4 route show table "$tbl" 2>/dev/null | grep -q '^unreachable default'; then
            ip -4 route replace unreachable default table "$tbl" metric 65535 2>/dev/null \
                && echo "表 $tbl: 已添加 unreachable 兜底路由"
        fi
        if ip link show "$dev" >/dev/null 2>&1; then
            sysctl_set "net/ipv4/conf/$dev/rp_filter" 2
            if ! ip -4 route show table "$tbl" 2>/dev/null | grep -q "^default dev $dev "; then
                ip -4 route replace default dev "$dev" table "$tbl" metric 10 2>/dev/null \
                    && echo "表 $tbl: 已添加 default dev $dev"
            fi
        fi
    done <<< "$plan"

    # ---- 对接规则 ----
    while read -r kind a b; do
        [ "$kind" = "BIND" ] || continue
        is_ipv4 "$a" && is_uint "$b" || continue
        desired="$desired$a $((TABLE_BASE + b))
"
        if [ -n "$elems" ]; then elems="$elems, $a"; else elems="$a"; fi
    done <<< "$plan"

    sync_mark_rule
    sync_bind_rules "$desired"

    # ---- nft ----
    if command -v nft >/dev/null 2>&1; then
        nft_sync ip "$(nft_rules_v4 "$wan" "$br" "$gw" "$dns" "$block" "$elems")"
        if [ -n "$br" ] && [ "$v6" = "1" ]; then
            nft_sync ip6 "$(nft_rules_v6 "$br")" 2>/dev/null || true
        else
            nft delete table ip6 "$NFT_TABLE" 2>/dev/null && rm -f "$RUN_DIR/nft.ip6.sum"
        fi
    else
        echo "找不到 nft 命令, 无法维护 connmark / 兜底规则。" >&2
    fi
    return 0
}

apply_network() {
    mkdir -p "$RUN_DIR" 2>/dev/null
    if command -v flock >/dev/null 2>&1; then
        (
            flock -w 15 9 || exit 0
            _apply_network
        ) 9> "$LOCK_FILE"
    else
        _apply_network
    fi
}

cmd_guard() {
    local n=0
    echo "sing-box 路由守护已启动 (每 ${GUARD_INTERVAL}s 巡检一次)"
    while true; do
        apply_network
        n=$((n + 1))
        if [ $((n % AUTO_EVERY)) -eq 0 ]; then
            auto_task
        fi
        sleep "$GUARD_INTERVAL"
    done
}

# 换绑 / 解绑后清掉该实例的旧连接跟踪 (装了 conntrack 才做)
flush_conntrack() {
    command -v conntrack >/dev/null 2>&1 || return 0
    conntrack -D -s "$1" >/dev/null 2>&1
    return 0
}

# ============================================================
#  节点清单
# ============================================================
node_count() { jq -r '.nodes | length' "$NODES_FILE" 2>/dev/null; }

# 列表行:  id|名称|协议|地址|已对接实例(或 -)
node_lines() {
    jq -r --slurpfile B "$BINDS_FILE" '
        def proto:
            if .type == "socks" then "SOCKS5"
            elif .type == "shadowsocks" then "SS(" + (.method // "?") + ")"
            elif .type == "vless" then
                (if .security == "reality" then "VLESS+Reality"
                 elif .security == "tls" then "VLESS+TLS"
                 else "VLESS" end)
            else .type end;
        (($B[0].bindings // []) | map({key: .node, value: .instance}) | from_entries) as $bm
        | .nodes | sort_by(.idx)[]
        | [.id, (.name // .id), proto, "\(.server):\(.port)", ($bm[.id] // "-")] | join("|")' "$NODES_FILE"
}

node_name() { jq -r --arg id "$1" '.nodes[] | select(.id == $id) | (.name // .id)' "$NODES_FILE"; }
node_idx()  { jq -r --arg id "$1" '.nodes[] | select(.id == $id) | .idx' "$NODES_FILE"; }

free_node_ids() {
    jq -rn --slurpfile N "$NODES_FILE" --slurpfile B "$BINDS_FILE" '
        (($B[0].bindings // []) | map(.node)) as $used
        | ($N[0].nodes // []) | sort_by(.idx)[]
        | select(.id as $x | ($used | index($x)) == null) | .id'
}

print_nodes() {
    local lines
    lines=$(node_lines)
    if [ -z "$lines" ]; then
        echo "（还没有节点）"
        return 1
    fi
    {
        printf '编号\t名称\t协议\t服务器\t对接实例\n'
        printf '%s\n' "$lines" | tr '|' '\t'
    } | tbl
}

# ---- 节点表单用的全局变量 ----
f_reset() {
    F_name=""; F_type=""; F_server=""; F_port=""
    F_username=""; F_password=""; F_method=""; F_uot="false"
    F_uuid=""; F_flow=""; F_security="none"; F_sni=""; F_fp=""
    F_pbk=""; F_sid=""; F_insecure="false"
}

# 由 F_* 变量生成一个节点对象 (不含 id / idx)
mk_node_json() {
    jq -n \
        --arg name "$F_name" --arg type "$F_type" --arg server "$F_server" --arg port "$F_port" \
        --arg username "$F_username" --arg password "$F_password" \
        --arg method "$F_method" --arg uot "$F_uot" \
        --arg uuid "$F_uuid" --arg flow "$F_flow" --arg security "$F_security" \
        --arg sni "$F_sni" --arg fp "$F_fp" --arg pbk "$F_pbk" --arg sid "$F_sid" \
        --arg insecure "$F_insecure" '
        {name: $name, type: $type, server: $server, port: ($port | tonumber)}
        + (if $type == "socks" then
                {username: $username, password: $password, uot: ($uot == "true")}
           elif $type == "shadowsocks" then
                {method: $method, password: $password, uot: ($uot == "true")}
           else
                {uuid: $uuid, flow: $flow, security: $security, sni: $sni,
                 fingerprint: $fp, public_key: $pbk, short_id: $sid,
                 insecure: ($insecure == "true")}
           end)'
}

valid_port() {
    is_uint "$1" && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

# node_form [现有节点JSON]   成功后结果在 NODE_FORM_JSON
node_form() {
    local cur="$1" def_choice="" choice m yn
    NODE_FORM_JSON=""
    [ -n "$cur" ] || cur='{}'
    cf() { jq -r --arg k "$1" '.[$k] | if . == null then "" else tostring end' <<< "$cur"; }

    f_reset
    case "$(cf type)/$(cf security)" in
        socks/*)        def_choice=1 ;;
        vless/reality)  def_choice=4 ;;
        vless/tls)      def_choice=5 ;;
        vless/*)        def_choice=2 ;;
        shadowsocks/*)  def_choice=3 ;;
    esac

    line
    echo "请选择代理协议:"
    echo " 1. SOCKS5"
    echo " 2. VLESS (TCP)"
    echo " 3. Shadowsocks"
    echo " 4. VLESS + Reality"
    echo " 5. VLESS + TLS"
    line
    ask choice "请输入协议序号" "$def_choice"

    case "$choice" in
        1) F_type="socks" ;;
        2) F_type="vless"; F_security="none" ;;
        3) F_type="shadowsocks" ;;
        4) F_type="vless"; F_security="reality" ;;
        5) F_type="vless"; F_security="tls" ;;
        *) echo "选择无效。"; return 1 ;;
    esac

    ask F_name   "节点名称 (可留空, 自动命名)" "$(cf name)"
    ask F_server "地址 (IP或域名)" "$(cf server)"
    ask F_port   "端口" "$(cf port)"
    if [ -z "$F_server" ] || ! valid_port "$F_port"; then
        echo "地址不能为空, 端口必须是 1-65535。"
        return 1
    fi
    case "$F_server" in
        *[!A-Za-z0-9._:-]*) echo "地址里有不合法的字符。"; return 1 ;;
    esac

    case "$F_type" in
        socks)
            ask F_username "用户名 (可留空)" "$(cf username)"
            ask F_password "密码 (可留空)" "$(cf password)"
            ;;
        shadowsocks)
            ask F_password "密码" "$(cf password)"
            echo "请选择加密方式:"
            echo " 1. aes-256-gcm"
            echo " 2. aes-192-gcm"
            echo " 3. aes-128-gcm"
            echo " 4. 2022-blake3-aes-128-gcm"
            echo " 5. 2022-blake3-aes-256-gcm"
            echo " 6. 2022-blake3-chacha20-poly1305"
            echo " 7. chacha20-ietf-poly1305"
            echo " 8. xchacha20-ietf-poly1305"
            m="$(cf method)"
            if [ -n "$m" ]; then
                ask choice "请输入序号 (回车保留 $m)" ""
            else
                ask choice "请输入序号" ""
            fi
            case "$choice" in
                1) F_method="aes-256-gcm" ;;
                2) F_method="aes-192-gcm" ;;
                3) F_method="aes-128-gcm" ;;
                4) F_method="2022-blake3-aes-128-gcm" ;;
                5) F_method="2022-blake3-aes-256-gcm" ;;
                6) F_method="2022-blake3-chacha20-poly1305" ;;
                7) F_method="chacha20-ietf-poly1305" ;;
                8) F_method="xchacha20-ietf-poly1305" ;;
                "") F_method="$m" ;;
                *) echo "无效选择"; return 1 ;;
            esac
            if [ -z "$F_password" ] || [ -z "$F_method" ]; then
                echo "密码和加密方式不能为空。"
                return 1
            fi
            ;;
        vless)
            ask F_uuid "UUID" "$(cf uuid)"
            if [ -z "$F_uuid" ]; then
                echo "UUID 不能为空。"
                return 1
            fi
            if [ "$F_security" = "reality" ]; then
                ask F_pbk "Public Key (公钥)" "$(cf public_key)"
                ask F_sid "Short ID (可留空)" "$(cf short_id)"
                ask F_sni "Server Name (伪装域名，如 www.microsoft.com)" "$(cf sni)"
                if [ -z "$F_pbk" ] || [ -z "$F_sni" ]; then
                    echo "公钥和伪装域名不能为空。"
                    return 1
                fi
            elif [ "$F_security" = "tls" ]; then
                ask F_sni "Server Name / SNI (可留空, 默认用服务器地址)" "$(cf sni)"
                yn="n"; [ "$(cf insecure)" = "true" ] && yn="y"
                if confirm "是否跳过证书校验 (不安全)?" "$yn"; then F_insecure="true"; fi
            fi
            if [ "$F_security" != "none" ]; then
                echo "请选择 Flow 类型:"
                echo " 1. xtls-rprx-vision (Reality 推荐)"
                echo " 2. 无 (留空)"
                m="2"
                [ "$F_security" = "reality" ] && m="1"
                if [ -n "$(cf type)" ]; then
                    m="2"; [ "$(cf flow)" = "xtls-rprx-vision" ] && m="1"
                fi
                ask choice "请输入序号" "$m"
                case "$choice" in
                    1) F_flow="xtls-rprx-vision" ;;
                    *) F_flow="" ;;
                esac
                m="$(cf fingerprint)"
                [ -z "$m" ] && [ "$F_security" = "reality" ] && m="chrome"
                ask F_fp "uTLS 指纹 (chrome / firefox / safari / edge 等, TLS 模式可留空)" "$m"
            fi
            ;;
    esac

    if [ "$F_type" = "socks" ] || [ "$F_type" = "shadowsocks" ]; then
        echo "UDP over TCP 是 sing-box 私有协议, 只有服务端也是 sing-box 且开启了 UoT 才能用。"
        yn="n"; [ "$(cf uot)" = "true" ] && yn="y"
        if confirm "是否启用 UDP over TCP?" "$yn"; then F_uot="true"; fi
    fi

    NODE_FORM_JSON=$(mk_node_json) || return 1
    [ -n "$NODE_FORM_JSON" ]
}

# ---- 分享链接解析 ------------------------------------------
urldecode() {
    local s="${1//\\/\\\\}"
    printf '%b' "${s//%/\\x}"
}

b64d() {
    local s
    s=$(printf '%s' "$1" | tr '_-' '/+' | tr -d '\r\n ')
    while [ $(( ${#s} % 4 )) -ne 0 ]; do s="$s="; done
    printf '%s' "$s" | base64 -d 2>/dev/null
}

# qget 键   (从 PL_QUERY 里取, 已做 URL 解码)
qget() {
    local kv
    local -a parts
    IFS='&' read -r -a parts <<< "$PL_QUERY"
    for kv in "${parts[@]}"; do
        if [ "${kv%%=*}" = "$1" ]; then
            urldecode "${kv#*=}"
            return 0
        fi
    done
    return 1
}

split_hostport() {
    local hp="$1"
    PL_HOST=""; PL_PORT=""
    case "$hp" in
        \[*\]:*) PL_HOST="${hp%%\]*}"; PL_HOST="${PL_HOST#\[}"; PL_PORT="${hp##*\]:}" ;;
        *:*)     PL_HOST="${hp%:*}"; PL_PORT="${hp##*:}" ;;
        *)       return 1 ;;
    esac
    [ -n "$PL_HOST" ] && valid_port "$PL_PORT" || return 1
    case "$PL_HOST" in
        *[!A-Za-z0-9._:-]*) return 1 ;;
    esac
    return 0
}

# parse_link 链接   成功: PL_JSON 为节点对象; 失败: PL_ERR 为原因
parse_link() {
    local link="$1" scheme rest frag="" userinfo hostport ui v t dec
    PL_JSON=""; PL_ERR=""; PL_QUERY=""
    link=$(printf '%s' "$link" | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    case "$link" in
        *://*) ;;
        *) PL_ERR="不是分享链接"; return 1 ;;
    esac
    scheme="${link%%://*}"
    rest="${link#*://}"
    case "$rest" in *'#'*) frag="${rest#*#}"; rest="${rest%%#*}" ;; esac
    case "$rest" in *'?'*) PL_QUERY="${rest#*\?}"; rest="${rest%%\?*}" ;; esac
    rest="${rest%/}"

    f_reset
    F_name=$(urldecode "$frag")

    case "$scheme" in
        vless)
            case "$rest" in *@*) ;; *) PL_ERR="vless 链接缺少 uuid@地址"; return 1 ;; esac
            userinfo="${rest%@*}"; hostport="${rest##*@}"
            split_hostport "$hostport" || { PL_ERR="地址或端口不合法"; return 1; }
            F_type="vless"
            F_uuid=$(urldecode "$userinfo")
            t=$(qget type); [ -z "$t" ] && t="tcp"
            case "$t" in
                tcp|raw) ;;
                *) PL_ERR="暂不支持的传输方式 type=$t (只支持 tcp)"; return 1 ;;
            esac
            v=$(qget headerType)
            case "$v" in ""|none) ;; *) PL_ERR="暂不支持 headerType=$v"; return 1 ;; esac
            v=$(qget encryption)
            case "$v" in ""|none) ;; *) PL_ERR="暂不支持 VLESS encryption=$v"; return 1 ;; esac
            F_security=$(qget security); [ -z "$F_security" ] && F_security="none"
            case "$F_security" in
                none|tls|reality) ;;
                *) PL_ERR="暂不支持 security=$F_security"; return 1 ;;
            esac
            F_flow=$(qget flow)
            F_sni=$(qget sni); [ -z "$F_sni" ] && F_sni=$(qget peer)
            F_fp=$(qget fp)
            F_pbk=$(qget pbk)
            F_sid=$(qget sid)
            v=$(qget allowInsecure); [ -z "$v" ] && v=$(qget insecure)
            case "$v" in 1|true) F_insecure="true" ;; esac
            if [ "$F_security" = "reality" ]; then
                [ -n "$F_pbk" ] || { PL_ERR="Reality 链接缺少 pbk (公钥)"; return 1; }
                [ -n "$F_sni" ] || { PL_ERR="Reality 链接缺少 sni"; return 1; }
                [ -n "$F_fp" ] || F_fp="chrome"
            fi
            [ -n "$F_uuid" ] || { PL_ERR="缺少 UUID"; return 1; }
            ;;
        ss)
            v=$(qget plugin)
            [ -z "$v" ] || { PL_ERR="暂不支持带 plugin 的 ss 链接"; return 1; }
            case "$rest" in
                *@*)
                    userinfo="${rest%@*}"; hostport="${rest##*@}"
                    ui=$(urldecode "$userinfo")
                    case "$ui" in
                        *:*) ;;
                        *) ui=$(b64d "$ui") ;;
                    esac
                    ;;
                *)
                    dec=$(b64d "$rest")
                    case "$dec" in *@*) ;; *) PL_ERR="ss 链接无法解码"; return 1 ;; esac
                    ui="${dec%@*}"; hostport="${dec##*@}"
                    ;;
            esac
            case "$ui" in *:*) ;; *) PL_ERR="ss 链接里解不出 加密方式:密码"; return 1 ;; esac
            split_hostport "$hostport" || { PL_ERR="地址或端口不合法"; return 1; }
            F_type="shadowsocks"
            F_method="${ui%%:*}"
            F_password="${ui#*:}"
            [ -n "$F_method" ] && [ -n "$F_password" ] || { PL_ERR="ss 链接缺少加密方式或密码"; return 1; }
            ;;
        socks|socks5|socks5h)
            case "$rest" in
                *@*)
                    userinfo="${rest%@*}"; hostport="${rest##*@}"
                    ui=$(urldecode "$userinfo")
                    case "$ui" in
                        *:*) ;;
                        *) dec=$(b64d "$ui"); case "$dec" in *:*) ui="$dec" ;; esac ;;
                    esac
                    case "$ui" in
                        *:*) F_username="${ui%%:*}"; F_password="${ui#*:}" ;;
                        *)   F_username="$ui" ;;
                    esac
                    ;;
                *) hostport="$rest" ;;
            esac
            split_hostport "$hostport" || { PL_ERR="地址或端口不合法"; return 1; }
            F_type="socks"
            ;;
        *)
            PL_ERR="不支持的链接类型: $scheme://"
            return 1
            ;;
    esac

    F_server="$PL_HOST"; F_port="$PL_PORT"
    PL_JSON=$(mk_node_json) || { PL_ERR="生成节点数据失败"; return 1; }
    return 0
}

# nodes_append 源节点清单 节点JSON   -> 标准输出为追加后的清单 (自动分配最小空闲编号)
nodes_append() {
    jq --argjson max "$MAX_NODES" --argjson new "$2" '
        ([.nodes[].idx]) as $used
        | ([range(1; $max + 1) | select(. as $i | ($used | index($i)) == null)] | .[0]) as $idx
        | if $idx == null then error("节点数量已达上限")
          else .nodes += [ $new
                + {idx: $idx, id: ("n" + ($idx | tostring))}
                + {name: (if ($new.name // "") == "" then "节点" + ($idx | tostring) else $new.name end)} ]
          end' "$1"
}

menu_node_add() {
    local cand
    node_form "" || { pause; return; }
    cand="$STATE_DIR/.nodes.candidate.$$"
    if ! nodes_append "$NODES_FILE" "$NODE_FORM_JSON" > "$cand" 2>/dev/null; then
        rm -f "$cand"
        err "添加失败 (节点数量可能已达上限 $MAX_NODES)。"
        pause; return
    fi
    if apply_config "$cand"; then
        echo "节点已添加。"
    else
        rm -f "$cand"
        echo "节点没有添加。"
    fi
    pause
}

menu_node_import() {
    local cand next l ok=0 bad=0
    line
    echo "请粘贴分享链接 (vless:// ss:// socks://), 每行一条, 输入空行结束:"
    cand="$STATE_DIR/.nodes.candidate.$$"
    next="$cand.next"
    cp -f "$NODES_FILE" "$cand"
    while read -r l; do
        l=$(printf '%s' "$l" | tr -d '\r')
        [ -n "$l" ] || break
        if parse_link "$l"; then
            if nodes_append "$cand" "$PL_JSON" > "$next" 2>/dev/null; then
                mv -f "$next" "$cand"
                ok=$((ok + 1))
                echo "  已解析: $(jq -r '"\(.type) \(.server):\(.port) \(.name)"' <<< "$PL_JSON")"
            else
                rm -f "$next"
                bad=$((bad + 1))
                echo "  失败: 节点数量已达上限"
            fi
        else
            bad=$((bad + 1))
            echo "  失败: $PL_ERR"
        fi
    done
    if [ "$ok" -eq 0 ]; then
        rm -f "$cand"
        echo "没有可导入的节点。"
        pause; return
    fi
    echo "解析成功 $ok 条, 失败 $bad 条。"
    if apply_config "$cand"; then
        echo "已导入 $ok 个节点。"
    else
        rm -f "$cand"
        echo "导入被取消, 节点清单保持原样。"
    fi
    pause
}

menu_node_edit() {
    local id cur cand
    pick "请选择要修改的节点:" "$(node_lines | awk -F'|' '{print $1 "|" $1 "  " $2 "  " $3 "  " $4}')" || return
    id="$PICKED"
    cur=$(jq -c --arg id "$id" '.nodes[] | select(.id == $id)' "$NODES_FILE")
    echo "直接回车表示保留方括号里的当前值。"
    node_form "$cur" || { pause; return; }
    cand="$STATE_DIR/.nodes.candidate.$$"
    jq --arg id "$id" --argjson new "$NODE_FORM_JSON" '
        .nodes |= map(if .id == $id then
            ($new + {id: .id, idx: .idx}
             + {name: (if ($new.name // "") == "" then .name else $new.name end)})
        else . end)' "$NODES_FILE" > "$cand"
    if apply_config "$cand"; then
        echo "节点 $id 已修改。"
    else
        rm -f "$cand"
        echo "节点没有修改。"
    fi
    pause
}

menu_node_del() {
    local id inst idx cand ip
    pick "请选择要删除的节点:" "$(node_lines | awk -F'|' '{print $1 "|" $1 "  " $2 "  " $3 "  " $4 "  对接: " $5}')" || return
    id="$PICKED"
    idx=$(node_idx "$id")
    inst=$(jq -r --arg n "$id" '.bindings[] | select(.node == $n) | .instance' "$BINDS_FILE")
    if [ -n "$inst" ]; then
        if sget_bool block_unbound; then
            echo "该节点正对接着实例 $inst, 删除后该实例变为未对接 (当前策略: 断网)。"
        else
            echo "该节点正对接着实例 $inst, 删除后该实例变为未对接 (当前策略: 走本机IP)。"
        fi
    fi
    confirm "确认删除节点 $id ($(node_name "$id"))?" || return
    cand="$STATE_DIR/.nodes.candidate.$$"
    jq --arg id "$id" '.nodes |= map(select(.id != $id))' "$NODES_FILE" > "$cand"
    if [ -n "$inst" ]; then
        ip=$(jq -r --arg n "$id" '.bindings[] | select(.node == $n) | .ip' "$BINDS_FILE")
        cp -f "$BINDS_FILE" "$BINDS_FILE.bak"
        jq --arg n "$id" '.bindings |= map(select(.node != $n))' "$BINDS_FILE" | write_json "$BINDS_FILE"
    fi
    if apply_config "$cand"; then
        ip -4 route flush table $((TABLE_BASE + idx)) 2>/dev/null
        [ -n "$ip" ] && flush_conntrack "$ip"
        echo "节点 $id 已删除。"
    else
        rm -f "$cand"
        if [ -n "$inst" ]; then
            cp -f "$BINDS_FILE.bak" "$BINDS_FILE"
            apply_network
        fi
        echo "节点没有删除。"
    fi
    pause
}

# probe_node 编号   -> 标准输出 "出口IP|延迟ms"  (失败的字段为空)
probe_node() {
    local port=$((TEST_PORT_BASE + $1)) t ip="" u ms=""
    if t=$(curl -s -o /dev/null -m 8 -x "socks5h://127.0.0.1:$port" -w '%{time_total}' \
            http://www.gstatic.com/generate_204 2>/dev/null); then
        ms=$(awk -v t="$t" 'BEGIN {printf "%d", t * 1000}')
    fi
    for u in https://api.ipify.org https://checkip.amazonaws.com https://ipv4.icanhazip.com; do
        ip=$(curl -s -m 8 -x "socks5h://127.0.0.1:$port" "$u" 2>/dev/null | tr -d ' \r\n')
        is_ipv4 "$ip" && break
        ip=""
    done
    echo "$ip|$ms"
}

# 并发测试所有节点, 结果写到 PROBE_DIR/<idx>
probe_all() {
    local idx
    PROBE_DIR=$(mktemp -d "$RUN_DIR/probe.XXXXXX") || return 1
    for idx in $(jq -r '.nodes[].idx' "$NODES_FILE"); do
        ( probe_node "$idx" > "$PROBE_DIR/$idx" ) &
    done
    wait
}

host_exit_ip() {
    local ip u
    for u in https://api.ipify.org https://checkip.amazonaws.com https://ipv4.icanhazip.com; do
        ip=$(curl -s -m 8 "$u" 2>/dev/null | tr -d ' \r\n')
        if is_ipv4 "$ip"; then echo "$ip"; return 0; fi
    done
    echo "获取失败"
}

menu_node_test() {
    local id name proto addr inst idx r ip ms hostip
    if [ "$(node_count)" = "0" ]; then echo "（还没有节点）"; pause; return; fi
    if ! core_active; then
        echo "内核没有在运行, 无法测试。请先到 服务管理 里启动。"
        pause; return
    fi
    echo "正在通过各节点的本地测试入站检测出口 IP 和延迟..."
    hostip=$(host_exit_ip)
    probe_all || { pause; return; }
    {
        printf '编号\t名称\t协议\t出口IP\t延迟\t结果\n'
        while IFS='|' read -r id name proto addr inst; do
            [ -n "$id" ] || continue
            idx="${id#n}"
            r=$(cat "$PROBE_DIR/$idx" 2>/dev/null)
            ip="${r%%|*}"; ms="${r##*|}"
            if [ -z "$ip" ]; then
                printf '%s\t%s\t%s\t-\t-\t不通\n' "$id" "$name" "$proto"
            elif [ "$ip" = "$hostip" ]; then
                printf '%s\t%s\t%s\t%s\t%s\t异常: 出口与本机IP相同\n' "$id" "$name" "$proto" "$ip" "${ms:--}ms"
            else
                printf '%s\t%s\t%s\t%s\t%s\t正常\n' "$id" "$name" "$proto" "$ip" "${ms:--}ms"
            fi
        done <<< "$(node_lines)"
    } | tbl
    rm -rf "$PROBE_DIR"
    echo "宿主机自身出口: $hostip"
    pause
}

# speed_once 测速文件URL [代理地址]   -> 标准输出 "Mbps" (失败返回非 0)。下载约 12 秒, 取平均速度。
speed_once() {
    local url="$1" px="${2:-}" r code size spd
    if [ -n "$px" ]; then
        r=$(curl -s -o /dev/null -m 12 -x "$px" -w '%{http_code} %{size_download} %{speed_download}' "$url" 2>/dev/null)
    else
        r=$(curl -s -o /dev/null -m 12 -w '%{http_code} %{size_download} %{speed_download}' "$url" 2>/dev/null)
    fi
    # shellcheck disable=SC2086
    set -- $r
    code="${1:-}"; size="${2:-0}"; spd="${3:-0}"
    size="${size%%.*}"
    if [ "$code" = "200" ] && is_uint "$size" && [ "$size" -gt 2000000 ]; then
        awk -v s="$spd" 'BEGIN {printf "%.0f", s * 8 / 1000000}'
        return 0
    fi
    return 1
}

menu_node_speed() {
    local id name proto addr inst idx v url u base px
    if [ "$(node_count)" = "0" ]; then echo "（还没有节点）"; pause; return; fi
    if ! core_active; then
        echo "内核没有在运行, 无法测速。"
        pause; return
    fi
    line
    echo "节点测速: 在宿主机上经各节点的本地测试入站下载同一个大文件 (每项约 12 秒, 逐个进行)。"
    echo "这条路径不经过 tun 和实例, 测的是“节点线路本身”的下载速度。"
    line
    ask url "测速文件 URL (回车自动选择)" ""
    base=""
    if [ -n "$url" ]; then
        case "$url" in
            http://*|https://*) ;;
            *) echo "URL 必须以 http:// 或 https:// 开头。"; pause; return ;;
        esac
        printf '宿主机直连 (不走节点) ... '
        base=$(speed_once "$url" "") || base=""
        echo "${base:-失败}${base:+ Mbps}"
    else
        # 内置的几个测速文件偶尔会拒绝服务: 用直连逐个试, 第一个测成功的就定为本轮的测速文件
        printf '宿主机直连 (不走节点) ... '
        for u in $SPEED_URLS; do
            if base=$(speed_once "$u" ""); then
                url="$u"
                break
            fi
            base=""
        done
        if [ -z "$url" ]; then
            echo "失败"
            echo "内置的测速文件都连不上, 请手动输入一个大文件 (1GB 左右) 的下载地址再试。"
            pause; return
        fi
        echo "$base Mbps"
    fi
    echo "测速文件: $url"
    while IFS='|' read -r id name proto addr inst; do
        [ -n "$id" ] || continue
        idx="${id#n}"
        printf '%s %s ... ' "$id" "$name"
        px="socks5h://127.0.0.1:$((TEST_PORT_BASE + idx))"
        if v=$(speed_once "$url" "$px") || { sleep 1; v=$(speed_once "$url" "$px"); }; then
            echo "$v Mbps"
        else
            echo "失败"
        fi
    done <<< "$(node_lines)"
    line
    echo "怎么看结果 (拿它和实例里测到的下载速度比):"
    echo " - 节点速度 ≈ 实例里的速度: 瓶颈在节点线路 (中转机 / 落地机 / 落地宽带),"
    echo "   本机怎么调都不会更快。"
    echo " - 节点速度 明显高于 实例里的速度: 瓶颈在本机的 tun 这一段。"
    echo "   测速时用 top 看 sing-box-core 是否吃满一个核;"
    echo "   可到 高级设置 把 tun 协议栈换成 mixed 再测。"
    pause
}

menu_nodes() {
    local c
    while true; do
        echo
        dline
        echo "            节点管理"
        dline
        print_nodes
        line
        echo " 1. 添加节点 (手动录入)"
        echo " 2. 导入分享链接 (vless:// ss:// socks://)"
        echo " 3. 修改节点"
        echo " 4. 删除节点"
        echo " 5. 测试全部节点 (出口IP / 延迟)"
        echo " 6. 节点测速 (判断限速在节点线路还是在本机)"
        echo " 0. 返回"
        line
        read -r -p "请输入选项: " c || return
        case "$c" in
            1) menu_node_add ;;
            2) menu_node_import ;;
            3) menu_node_edit ;;
            4) menu_node_del ;;
            5) menu_node_test ;;
            6) menu_node_speed ;;
            0|"") return ;;
            *) echo "选项无效。" ;;
        esac
    done
}

# ============================================================
#  Incus 实例
# ============================================================
have_incus() { command -v incus >/dev/null 2>&1; }

# 读取实例列表到 INST_LINES, 每行:
#   名称|类型|运行状态|网卡设备|固定IP|ipv4过滤|设备是否实例自有|MAC|运行时IP
# load_instances light : 守护用的轻量查询 (不向每台实例要运行时状态)
load_instances() {
    local br json=""
    INST_LINES=""
    have_incus || return 1
    br=$(sget bridge)
    if [ "${1:-}" = "light" ]; then
        json=$(timeout 15 incus query "/1.0/instances?recursion=1" 2>/dev/null)
        jq -e 'type == "array"' >/dev/null 2>&1 <<< "$json" || json=""
    fi
    if [ -z "$json" ]; then
        json=$(timeout 60 incus list --format json 2>/dev/null) || return 1
        jq -e 'type == "array"' >/dev/null 2>&1 <<< "$json" || return 1
    fi
    INST_LINES=$(jq -r --arg br "$br" '
        .[]
        | ([ (.expanded_devices // {}) | to_entries[]
             | select(.value.type == "nic" and ((.value.network // .value.parent // "") == $br)) ] | .[0]) as $nic
        | ($nic.key // "") as $dev
        | (if $dev == "" then "" else (.config["volatile." + $dev + ".hwaddr"] // $nic.value.hwaddr // "") end) as $hw
        | ([ ((.state // {}).network // {}) | to_entries[]
             | select($hw != "" and ((.value.hwaddr // "") == $hw))
             | (.value.addresses // [])[]
             | select(.family == "inet" and .scope == "global") | .address ] | .[0] // "") as $sip
        | [ .name, .type, .status, $dev,
            ($nic.value["ipv4.address"] // ""),
            ($nic.value["security.ipv4_filtering"] // ""),
            (if $dev != "" and ((.devices // {}) | has($dev)) then "true" else "false" end),
            $hw, $sip ] | join("|")' <<< "$json") || return 1
    return 0
}

inst_field() { printf '%s\n' "$INST_LINES" | awk -F'|' -v n="$1" -v k="$2" '$1 == n {print $k; exit}'; }
inst_exists() { printf '%s\n' "$INST_LINES" | awk -F'|' -v n="$1" '$1 == n {f = 1} END {exit !f}'; }

type_label() {
    case "$1" in
        virtual-machine) echo "KVM" ;;
        container) echo "容器" ;;
        *) echo "$1" ;;
    esac
}

status_label() {
    case "$1" in
        Running) echo "运行中" ;;
        Stopped) echo "已停止" ;;
        *) echo "$1" ;;
    esac
}

lease_ip() {
    local br
    br=$(sget bridge)
    [ -n "$1" ] || return 0
    incus network list-leases "$br" --format json 2>/dev/null \
        | jq -r --arg hw "$1" '[.[] | select((.hwaddr // "") == $hw) | .address | select(test("^[0-9.]+$"))] | .[0] // empty'
}

# 单独向一台运行中的实例要它网卡上的地址 (需要 incus-agent; 拿不到就返回空)
state_ip() {
    [ -n "$2" ] || return 0
    timeout 15 incus query "/1.0/instances/$1/state" 2>/dev/null \
        | jq -r --arg hw "$2" '[ (.network // {}) | to_entries[]
            | select((.value.hwaddr // "") == $hw)
            | (.value.addresses // [])[]
            | select(.family == "inet" and .scope == "global") | .address ] | .[0] // empty' 2>/dev/null
}

# 实例当前的内网 IP: 固定IP > 运行时IP > DHCP 租约 > 单独查询运行状态
# (尽量沿用实例正在用的地址: 开启 ipv4 过滤后, 地址对不上的流量会被丢弃)
inst_ip() {
    local ip
    ip=$(inst_field "$1" 5)
    [ -z "$ip" ] && ip=$(inst_field "$1" 9)
    [ -z "$ip" ] && ip=$(lease_ip "$(inst_field "$1" 8)")
    if [ -z "$ip" ] && [ "$(inst_field "$1" 3)" = "Running" ]; then
        ip=$(state_ip "$1" "$(inst_field "$1" 8)")
    fi
    is_ipv4 "$ip" && echo "$ip"
}

# 从 Incus 读网桥地址, 有变化就更新 settings
refresh_bridge() {
    local br cidr old
    have_incus || return 0
    br=$(sget bridge)
    [ -n "$br" ] || return 0
    cidr=$(incus network get "$br" ipv4.address 2>/dev/null)
    case "$cidr" in
        */*) ;;
        *) return 0 ;;
    esac
    old=$(sget bridge_cidr)
    if [ "$cidr" != "$old" ]; then
        sset_str bridge_cidr "$cidr"
    fi
}

# 在网桥网段里找一个没人用的地址
alloc_free_ip() {
    local cidr gw plen net first last i cand used br
    br=$(sget bridge)
    cidr=$(sget bridge_cidr)
    gw="${cidr%%/*}"; plen="${cidr##*/}"
    is_ipv4 "$gw" && is_uint "$plen" && [ "$plen" -ge 16 ] && [ "$plen" -le 30 ] || return 1
    net=$(( $(ip2int "$gw") & (0xFFFFFFFF << (32 - plen)) & 0xFFFFFFFF ))
    first=$((net + 2)); last=$(( net + (1 << (32 - plen)) - 2 ))
    used=$(
        echo "$gw"
        printf '%s\n' "$INST_LINES" | awk -F'|' '{print $5; print $9}'
        jq -r '.bindings[].ip' "$BINDS_FILE" 2>/dev/null
        incus network list-leases "$br" --format json 2>/dev/null | jq -r '.[].address' 2>/dev/null
    )
    i="$first"
    while [ "$i" -le "$last" ]; do
        cand=$(int2ip "$i")
        if ! printf '%s\n' "$used" | grep -qxF "$cand"; then
            echo "$cand"
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

# pin_instance 实例名   固定内网 IP 并开启 ipv4 过滤; 成功后 IP 在 PIN_IP
pin_instance() {
    local name="$1" nic static filt islocal ip
    PIN_IP=""
    nic=$(inst_field "$name" 4)
    if [ -z "$nic" ]; then
        err "实例 $name 没有接在网桥 $(sget bridge) 上, 无法对接。"
        return 1
    fi
    static=$(inst_field "$name" 5)
    filt=$(inst_field "$name" 6)
    islocal=$(inst_field "$name" 7)
    ip=$(inst_ip "$name")
    if [ -z "$ip" ]; then
        ip=$(alloc_free_ip) || { err "网桥网段里找不到空闲地址。"; return 1; }
    fi
    if [ "$static" != "$ip" ] || [ "$filt" != "true" ]; then
        if [ "$islocal" = "true" ]; then
            incus config device set "$name" "$nic" "ipv4.address=$ip" security.ipv4_filtering=true >&2 || {
                err "给实例 $name 设置固定 IP / IP 过滤失败。"; return 1; }
        else
            incus config device override "$name" "$nic" "ipv4.address=$ip" security.ipv4_filtering=true >&2 || {
                err "给实例 $name 设置固定 IP / IP 过滤失败。"; return 1; }
        fi
        echo "  实例 $name: 已固定内网 IP $ip 并开启 security.ipv4_filtering"
    fi
    PIN_IP="$ip"
    return 0
}

# ---- 对接关系 ----------------------------------------------
bind_node_of() { jq -r --arg i "$1" '.bindings[] | select(.instance == $i) | .node' "$BINDS_FILE"; }
bind_ip_of()   { jq -r --arg i "$1" '.bindings[] | select(.instance == $i) | .ip' "$BINDS_FILE"; }

# 对 bindings.json 做"读-改-写" (控制台和守护都会改它, 用锁串行化)
binds_update() {
    mkdir -p "$RUN_DIR" 2>/dev/null
    if command -v flock >/dev/null 2>&1; then
        (
            flock -w 10 8
            jq "$@" "$BINDS_FILE" | write_json "$BINDS_FILE"
        ) 8> "$RUN_DIR/state.lock"
    else
        jq "$@" "$BINDS_FILE" | write_json "$BINDS_FILE"
    fi
}

# 对接 (同时把该实例移出"自动对接排除名单")
bind_set() {
    binds_update --arg i "$1" --arg ip "$2" --arg n "$3" '
        .bindings = ([.bindings[] | select(.instance != $i and .node != $n)]
                     + [{instance: $i, ip: $ip, node: $n}])
        | .excluded = ((.excluded // []) - [$i])'
}

bind_del() {
    binds_update --arg i "$1" '.bindings |= map(select(.instance != $i))'
}

# 排除名单: 手动解绑的实例, 守护不会再自动给它分配节点 (手动对接后解除)
excl_add() { binds_update --arg i "$1" '.excluded = (((.excluded // []) + [$i]) | unique)'; }
excl_del() { binds_update --arg i "$1" '.excluded = ((.excluded // []) - [$i])'; }
excl_has() { jq -e --arg i "$1" '(.excluded // []) | index($i) != null' "$BINDS_FILE" >/dev/null 2>&1; }

# 让 bindings.json 跟上 Incus 的现状 (实例被删 / 固定 IP 被改 / 节点不存在)
reconcile_bindings() {
    local inst ip node cur changed=0
    load_instances || { warn "读取 Incus 实例列表失败, 对接关系保持原样。"; return 1; }
    while IFS='|' read -r inst ip node; do
        [ -n "$inst" ] || continue
        if ! inst_exists "$inst"; then
            echo "实例 $inst 已不存在, 移除它的对接关系。"
            bind_del "$inst"; changed=1
            continue
        fi
        if [ -z "$(node_idx "$node")" ]; then
            echo "节点 $node 已不存在, 移除实例 $inst 的对接关系。"
            bind_del "$inst"; changed=1
            continue
        fi
        cur=$(inst_field "$inst" 5)
        if is_ipv4 "$cur" && [ "$cur" != "$ip" ]; then
            echo "实例 $inst 的固定 IP 已变为 $cur, 同步对接规则。"
            bind_set "$inst" "$cur" "$node"; changed=1
        fi
    done <<< "$(jq -r '.bindings[] | "\(.instance)|\(.ip)|\(.node)"' "$BINDS_FILE")"
    [ "$changed" = "1" ] && apply_network
    return 0
}

# 可对接的实例 (接在受管网桥上的)
bindable_instances() { printf '%s\n' "$INST_LINES" | awk -F'|' '$1 != "" && $4 != "" {print $1}'; }

unbound_instances() {
    local n
    for n in $(bindable_instances); do
        [ -z "$(bind_node_of "$n")" ] && echo "$n"
    done
}

print_instances() {
    local name type st nic static filt islocal hw sip node ip
    if [ -z "$INST_LINES" ]; then
        echo "（Incus 里还没有实例）"
        return 1
    fi
    {
        printf '实例\t类型\t运行\t内网IP\t对接节点\n'
        while IFS='|' read -r name type st nic static filt islocal hw sip; do
            [ -n "$name" ] || continue
            if [ -z "$nic" ]; then
                printf '%s\t%s\t%s\t-\t不在网桥上(不受管理)\n' "$name" "$(type_label "$type")" "$(status_label "$st")"
                continue
            fi
            ip="$static"; [ -z "$ip" ] && ip="$sip"; [ -z "$ip" ] && ip="-"
            [ -n "$static" ] && ip="$ip(固定)"
            node=$(bind_node_of "$name")
            if [ -n "$node" ]; then node="$node $(node_name "$node")"; else node="未对接"; fi
            printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$(type_label "$type")" "$(status_label "$st")" "$ip" "$node"
        done <<< "$INST_LINES"
    } | tbl
}

# bind_free_nodes "实例列表"   把空闲节点随机分给这些实例。结果: AUTO_N (成功数) AUTO_LEFT (没分到的)
bind_free_nodes() {
    local insts="$1" nodes inst node
    AUTO_N=0; AUTO_LEFT=""
    nodes=$(free_node_ids | shuffle_lines)
    for inst in $insts; do
        node=$(printf '%s\n' "$nodes" | sed -n '1p')
        if [ -z "$node" ]; then
            AUTO_LEFT="$AUTO_LEFT $inst"
            continue
        fi
        if pin_instance "$inst"; then
            nodes=$(printf '%s\n' "$nodes" | sed '1d')
            bind_set "$inst" "$PIN_IP" "$node"
            flush_conntrack "$PIN_IP"
            echo "  $inst ($PIN_IP)  ->  $node $(node_name "$node")"
            AUTO_N=$((AUTO_N + 1))
        else
            AUTO_LEFT="$AUTO_LEFT $inst"
        fi
    done
}

# 控制台里的"自动对接": 所有未对接实例 (包括之前手动解绑过的)
do_auto_bind() {
    local insts inst
    load_instances || { err "读取 Incus 实例列表失败。"; return 1; }
    insts=$(unbound_instances)
    if [ -z "$insts" ]; then
        echo "没有未对接的实例。"
        return 0
    fi
    bind_free_nodes "$insts"
    apply_network
    echo "本次对接了 $AUTO_N 台实例。"
    if [ -n "$AUTO_LEFT" ]; then
        line
        echo "以下实例没有分到节点 (空闲节点不够或设置失败):"
        for inst in $AUTO_LEFT; do echo "  - $inst"; done
        echo "请先到 节点管理 里添加节点; 添加后守护会自动把它们对接上 (自动对接开着的话)。"
    fi
}

# 守护周期性调用:
#   1. 实例在 Incus 里被删了 (连续 3 次查不到) -> 释放它占用的节点
#   2. 实例的固定 IP 被改了 -> 同步对接规则
#   3. 自动对接开着时 -> 给新出现的未对接实例随机分配空闲节点
# 不管实例是在控制台里建的, 还是用 incus 命令 / 面板建的, 都会被发现。
auto_task() {
    local inst ip node cur f miss changed=0 insts="" cand now t names pruned left ready
    have_incus || return 0
    [ -s "$SETTINGS_FILE" ] && [ -s "$BINDS_FILE" ] && [ -n "$(sget bridge)" ] || return 0
    # Incus 还没起来或查询失败: 什么都不动, 下一轮再说
    load_instances light || return 0
    mkdir -p "$RUN_DIR/miss" "$RUN_DIR/pinfail" "$RUN_DIR/wait" 2>/dev/null

    while IFS='|' read -r inst ip node; do
        [ -n "$inst" ] || continue
        f="$RUN_DIR/miss/$inst"
        if ! inst_exists "$inst"; then
            miss=$(cat "$f" 2>/dev/null)
            is_uint "$miss" || miss=0
            miss=$((miss + 1))
            if [ "$miss" -ge 3 ]; then
                bind_del "$inst"
                rm -f "$f"
                flush_conntrack "$ip"
                changed=1
                echo "实例 $inst 已不存在, 已释放它占用的节点 $node"
            else
                echo "$miss" > "$f"
            fi
            continue
        fi
        rm -f "$f"
        cur=$(inst_field "$inst" 5)
        if is_ipv4 "$cur" && [ "$cur" != "$ip" ]; then
            bind_set "$inst" "$cur" "$node"
            changed=1
            echo "实例 $inst 的固定 IP 变为 $cur, 已同步对接规则"
        fi
    done <<< "$(jq -r '.bindings[] | "\(.instance)|\(.ip)|\(.node)"' "$BINDS_FILE" 2>/dev/null)"

    # 排除名单里已经不存在的实例名, 顺手清掉
    names=$(printf '%s\n' "$INST_LINES" | awk -F'|' '$1 != "" {print $1}' | jq -R . | jq -cs .)
    pruned=$(jq -c --argjson names "$names" '[(.excluded // [])[] | select(. as $x | $names | index($x) != null)]' "$BINDS_FILE" 2>/dev/null)
    if [ -n "$pruned" ] && [ "$pruned" != "$(jq -c '.excluded // []' "$BINDS_FILE" 2>/dev/null)" ]; then
        binds_update --argjson e "$pruned" '.excluded = $e'
    fi

    if auto_bind_on; then
        now=$(date +%s)
        for cand in $(unbound_instances); do
            excl_has "$cand" && continue
            # 上次给它固定 IP 失败过: 60 秒内不再重试, 免得刷屏
            t=$(cat "$RUN_DIR/pinfail/$cand" 2>/dev/null)
            if is_uint "$t" && [ $((now - t)) -lt 20 ]; then continue; fi
            insts="$insts $cand"
        done
        left=""
        if [ -n "$insts" ] && [ -z "$(free_node_ids)" ]; then
            left="$insts"
        elif [ -n "$insts" ]; then
            ready=""
            for cand in $insts; do
                f="$RUN_DIR/wait/$cand"
                # 实例正在运行, 却既没有固定 IP 也查不到它在用的地址: 多半是刚开机, DHCP 还没完成。
                # 这时抢着给它固定另一个地址, 会和它马上要拿到的地址对不上 (开了 IP 过滤就不通),
                # 所以先等它拿到地址; 等满 AUTO_WAIT 秒还查不到, 再由我们分配。
                if [ "$(inst_field "$cand" 3)" = "Running" ] && [ -z "$(inst_ip "$cand")" ]; then
                    t=$(cat "$f" 2>/dev/null)
                    if ! is_uint "$t"; then
                        echo "$now" > "$f"
                        echo "实例 $cand 正在启动, 等它拿到内网 IP 后自动对接 (最多等 ${AUTO_WAIT} 秒)"
                        continue
                    fi
                    if [ $((now - t)) -lt "$AUTO_WAIT" ]; then continue; fi
                    echo "实例 $cand 等了 ${AUTO_WAIT} 秒仍查不到内网 IP, 改为由本工具分配一个固定 IP"
                fi
                rm -f "$f"
                ready="$ready $cand"
            done
            if [ -n "$ready" ]; then
                echo "发现未对接的实例, 自动分配空闲节点:"
                bind_free_nodes "$ready"
                [ "$AUTO_N" -gt 0 ] && changed=1
                if [ -n "$(free_node_ids)" ]; then
                    # 还有空闲节点却没对接上 = 固定 IP 失败, 过一会儿再试
                    for cand in $AUTO_LEFT; do echo "$now" > "$RUN_DIR/pinfail/$cand"; done
                else
                    left="$AUTO_LEFT"
                fi
            fi
        fi
        # "没分到节点"只在名单变化时提示一次
        if [ "$left" != "$(cat "$RUN_DIR/auto.left" 2>/dev/null)" ]; then
            [ -n "$left" ] && echo "空闲节点不够, 以下实例暂时没有对接:$left  (添加节点后会自动对接)"
            printf '%s' "$left" > "$RUN_DIR/auto.left"
        fi
    fi

    [ "$changed" = "1" ] && apply_network
    return 0
}

menu_bind_manual() {
    local inst node old lines l
    load_instances || { err "读取 Incus 实例列表失败。"; pause; return; }
    lines=""
    for inst in $(bindable_instances); do
        old=$(bind_node_of "$inst")
        if [ -n "$old" ]; then l="$inst|$inst  (当前: $old $(node_name "$old"), 选它即换绑)"; else l="$inst|$inst  (未对接)"; fi
        lines="$lines$l
"
    done
    pick "请选择实例:" "$(printf '%s' "$lines")" || return
    inst="$PICKED"
    old=$(bind_node_of "$inst")
    lines=$(for node in $(free_node_ids); do
        echo "$node|$node  $(node_name "$node")"
    done)
    if [ -z "$lines" ]; then
        echo "没有空闲节点 (一个节点只能给一台实例)。请先添加节点或解绑其他实例。"
        pause; return
    fi
    pick "请选择空闲节点:" "$lines" || return
    node="$PICKED"
    pin_instance "$inst" || { pause; return; }
    bind_set "$inst" "$PIN_IP" "$node"
    apply_network
    flush_conntrack "$PIN_IP"
    if [ -n "$old" ]; then
        echo "已换绑: $inst ($PIN_IP)  $old -> $node $(node_name "$node")  (内核未重启, 其他实例不受影响)"
    else
        echo "已对接: $inst ($PIN_IP) -> $node $(node_name "$node")"
    fi
    pause
}

menu_unbind() {
    local inst ip lines
    lines=$(jq -r '.bindings[] | "\(.instance)|\(.instance)  (\(.ip))  ->  \(.node)"' "$BINDS_FILE")
    pick "请选择要解绑的实例:" "$lines" || { pause; return; }
    inst="$PICKED"
    ip=$(bind_ip_of "$inst")
    if sget_bool block_unbound; then
        echo "解绑后该实例变为未对接, 当前策略: 断网。"
    else
        echo "解绑后该实例变为未对接, 当前策略: 走本机IP (等同普通 NAT 机)。"
    fi
    confirm "确认解绑 $inst?" || return
    bind_del "$inst"
    excl_add "$inst"
    apply_network
    [ -n "$ip" ] && flush_conntrack "$ip"
    echo "已解绑 $inst。"
    if auto_bind_on; then
        echo "它已加入自动对接的排除名单, 守护不会再自动给它分配节点; 手动对接一次即可解除。"
    fi
    pause
}

menu_reshuffle() {
    local insts nodes inst node left="" tmp
    load_instances || { err "读取 Incus 实例列表失败。"; pause; return; }
    insts=$(bindable_instances)
    if [ -z "$insts" ] || [ "$(node_count)" = "0" ]; then
        echo "没有实例或没有节点, 无法洗牌。"
        pause; return
    fi
    echo "将清空现有对接关系, 把全部节点随机重新分配给全部实例。"
    echo "所有实例的出口都会变化, 现有连接会断开。"
    confirm "确认全部重新洗牌?" || return
    nodes=$(jq -r '.nodes[].id' "$NODES_FILE" | shuffle_lines)
    tmp="$STATE_DIR/.bindings.candidate.$$"
    echo '{"bindings":[],"excluded":[]}' > "$tmp"
    for inst in $insts; do
        node=$(printf '%s\n' "$nodes" | sed -n '1p')
        if [ -z "$node" ]; then
            left="$left $inst"
            continue
        fi
        if pin_instance "$inst"; then
            nodes=$(printf '%s\n' "$nodes" | sed '1d')
            jq --arg i "$inst" --arg ip "$PIN_IP" --arg n "$node" \
                '.bindings += [{instance: $i, ip: $ip, node: $n}]' "$tmp" > "$tmp.next" && mv -f "$tmp.next" "$tmp"
            echo "  $inst ($PIN_IP)  ->  $node $(node_name "$node")"
        else
            left="$left $inst"
        fi
    done
    write_json "$BINDS_FILE" < "$tmp"
    rm -f "$tmp"
    apply_network
    for inst in $insts; do
        node=$(bind_ip_of "$inst")
        [ -n "$node" ] && flush_conntrack "$node"
    done
    echo "洗牌完成。"
    if [ -n "$left" ]; then
        line
        echo "以下实例没有分到节点 (节点不够或设置失败):"
        for inst in $left; do echo "  - $inst"; done
    fi
    pause
}

# ---- 创建 / 删除实例 ----------------------------------------
menu_instance_create() {
    local count prefix cpu mem disk img c i n name created=""
    if [ ! -e /dev/kvm ]; then
        err "没有 /dev/kvm, 这台机器无法创建 KVM 实例 (需要开启嵌套虚拟化)。"
        pause; return
    fi
    if [ -z "$(sget bridge)" ]; then
        err "还没有设置受管网桥, 请到 高级设置 里选择。"
        pause; return
    fi
    line
    echo "一键创建 KVM NAT 实例"
    line
    ask count  "创建数量" "1"
    ask prefix "名称前缀 (实例名 = 前缀 + 序号)" "vm"
    ask cpu    "CPU 核数" "1"
    ask mem    "内存 (GiB)" "1"
    ask disk   "硬盘 (GiB)" "10"
    echo "请选择镜像:"
    echo " 1. debian/12"
    echo " 2. debian/13"
    echo " 3. ubuntu/22.04"
    echo " 4. ubuntu/24.04"
    echo " 5. 手动输入 (images: 远程里的别名)"
    ask c "请输入序号" "1"
    case "$c" in
        1) img="debian/12" ;;
        2) img="debian/13" ;;
        3) img="ubuntu/22.04" ;;
        4) img="ubuntu/24.04" ;;
        5) ask img "镜像别名 (如 almalinux/9)" "" ;;
        *) echo "选择无效。"; pause; return ;;
    esac
    if ! is_uint "$count" || ! is_uint "$cpu" || ! is_uint "$mem" || ! is_uint "$disk" \
        || [ "$count" -lt 1 ] || [ "$count" -gt 20 ] || [ "$cpu" -lt 1 ] || [ "$mem" -lt 1 ] || [ "$disk" -lt 1 ] || [ -z "$img" ]; then
        echo "输入无效 (数量 1-20, CPU / 内存 / 硬盘为正整数)。"
        pause; return
    fi
    case "$prefix" in
        ''|[!A-Za-z]*|*[!A-Za-z0-9-]*) echo "名称前缀只能用字母、数字、连字符, 且以字母开头。"; pause; return ;;
    esac
    case "$img" in
        *[!A-Za-z0-9._/-]*) echo "镜像别名不合法。"; pause; return ;;
    esac
    echo "即将创建 $count 台: ${cpu} 核 / ${mem}GiB 内存 / ${disk}GiB 硬盘 / images:$img"
    confirm "确认创建?" "y" || return

    load_instances || { err "读取 Incus 实例列表失败。"; pause; return; }
    i=0; n=1
    while [ "$i" -lt "$count" ]; do
        while inst_exists "${prefix}${n}"; do n=$((n + 1)); done
        name="${prefix}${n}"
        echo "正在创建 $name (首次使用某个镜像需要下载, 请耐心等待)..."
        if ! incus init "images:$img" "$name" --vm -c "limits.cpu=$cpu" -c "limits.memory=${mem}GiB"; then
            err "创建 $name 失败, 已停止后续创建。"
            break
        fi
        if ! incus config device override "$name" root "size=${disk}GiB" >/dev/null 2>&1; then
            incus config device set "$name" root "size=${disk}GiB" >/dev/null 2>&1 \
                || warn "$name: 设置硬盘大小失败, 使用了存储池默认大小。"
        fi
        load_instances
        if pin_instance "$name"; then
            incus start "$name" || warn "$name: 启动失败, 请用 incus start $name 查看原因。"
            created="$created $name"
        else
            warn "$name: 固定 IP 失败, 实例已创建但没有启动。"
        fi
        i=$((i + 1)); n=$((n + 1))
    done
    load_instances
    if [ -n "$created" ]; then
        echo "已创建:$created"
        if [ -z "$(free_node_ids)" ]; then
            echo "当前没有空闲节点, 新实例暂时处于未对接状态 (添加节点后可自动对接)。"
        elif auto_bind_on; then
            echo "自动对接已开启, 正在给新实例分配节点..."
            do_auto_bind
        elif confirm "是否现在给未对接的实例自动分配节点?" "y"; then
            do_auto_bind
        fi
    fi
    pause
}

menu_instance_delete() {
    local inst ip lines
    load_instances || { err "读取 Incus 实例列表失败。"; pause; return; }
    lines=$(printf '%s\n' "$INST_LINES" | awk -F'|' '$1 != "" {print $1 "|" $1 "  (" $2 ", " $3 ")"}')
    pick "请选择要删除的实例:" "$lines" || { pause; return; }
    inst="$PICKED"
    echo "将强制停止并删除实例 $inst, 实例里的数据无法恢复。"
    confirm "确认删除 $inst?" || return
    ip=$(bind_ip_of "$inst")
    if incus delete -f "$inst"; then
        bind_del "$inst"
        excl_del "$inst"
        apply_network
        [ -n "$ip" ] && flush_conntrack "$ip"
        echo "实例 $inst 已删除, 它占用的节点已释放。"
    else
        err "删除失败。"
    fi
    pause
}

menu_instances() {
    local c
    while true; do
        echo
        dline
        echo "            实例管理"
        dline
        if load_instances; then
            print_instances
        else
            echo "读取 Incus 实例列表失败 (Incus 是否在运行?)"
        fi
        line
        echo " 1. 一键创建 KVM NAT 实例"
        echo " 2. 删除实例"
        echo " 3. 刷新列表"
        echo " 0. 返回"
        line
        read -r -p "请输入选项: " c || return
        case "$c" in
            1) menu_instance_create ;;
            2) menu_instance_delete ;;
            3) ;;
            0|"") return ;;
            *) echo "选项无效。" ;;
        esac
    done
}

# ============================================================
#  状态总览
# ============================================================
# 从实例内部实测出口 IP (需要实例在运行、有 incus-agent、有 curl 或 wget)
inside_exit_ip() {
    local ip
    ip=$(timeout 25 incus exec "$1" -- sh -c \
        'curl -4 -s -m 10 https://api.ipify.org 2>/dev/null || wget -qO- -T 10 https://api.ipify.org 2>/dev/null' \
        2>/dev/null | tr -d ' \r\n')
    if is_ipv4 "$ip"; then echo "$ip"; else echo "测不到"; fi
}

show_status() {
    local inside="${1:-}" hostip name type st nic static filt islocal hw sip
    local node idx tbl r ip ms state exit_ip lat ipshow rules seen_ips="" real

    echo
    dline
    echo "            状态总览"
    dline
    if core_active; then
        echo "内核 sing-box : 运行中  ($("$CORE_BIN" version 2>/dev/null | head -n 1))"
    else
        echo "内核 sing-box : 未运行  (已对接实例此时全部断网)"
    fi
    if guard_active; then
        echo "路由守护      : 运行中"
    else
        echo "路由守护      : 未运行  (重启机器后对接关系不会自动恢复!)"
    fi
    if sget_bool split; then echo "分流          : 开 (GitHub / 软件源等走本机IP)"; else echo "分流          : 关"; fi
    if sget_bool block_unbound; then echo "未对接策略    : 一律断网"; else echo "未对接策略    : 走本机IP"; fi
    if auto_bind_on; then echo "新实例自动对接: 开"; else echo "新实例自动对接: 关"; fi
    echo "公网网卡 / 网桥: $(sget wan_iface) / $(sget bridge) ($(sget bridge_cidr))"
    echo "正在检测出口 IP..."
    hostip=$(host_exit_ip)
    echo "宿主机出口 IP : $hostip"
    line

    if ! load_instances; then
        echo "读取 Incus 实例列表失败 (Incus 是否在运行?)"
        return 1
    fi
    if [ -z "$INST_LINES" ]; then
        echo "（Incus 里还没有实例）"
        return 0
    fi
    if core_active; then
        probe_all || return 1
    else
        PROBE_DIR=""
    fi
    rules=$(ip -4 rule show 2>/dev/null | awk -v p="${PRIO_BIND}:" '$1 == p')

    {
        if [ -n "$inside" ]; then
            printf '实例\t内网IP\t节点\t出口IP\t延迟\t实例内实测\t状态\n'
        else
            printf '实例\t内网IP\t节点\t出口IP\t延迟\t状态\n'
        fi
        while IFS='|' read -r name type st nic static filt islocal hw sip; do
            [ -n "$name" ] || continue
            exit_ip="-"; lat="-"; real="-"
            if [ -z "$nic" ]; then
                ipshow="-"; node="-"; state="不在网桥上(不受管理)"
            else
                node=$(bind_node_of "$name")
                ipshow="$static"; [ -z "$ipshow" ] && ipshow="$sip"; [ -z "$ipshow" ] && ipshow="-"
                if [ -z "$node" ]; then
                    node="-"
                    if sget_bool block_unbound; then
                        state="未对接(断网)"
                    else
                        state="未对接(走本机IP)"; exit_ip="$hostip"
                    fi
                else
                    idx=$(node_idx "$node")
                    tbl=$((TABLE_BASE + idx))
                    ipshow=$(bind_ip_of "$name")
                    r=""
                    [ -n "$PROBE_DIR" ] && r=$(cat "$PROBE_DIR/$idx" 2>/dev/null)
                    ip="${r%%|*}"; ms="${r##*|}"
                    [ -n "$ip" ] && exit_ip="$ip"
                    [ -n "$ms" ] && lat="${ms}ms"
                    if ! core_active; then
                        state="内核未运行(已断网)"
                    elif ! ip link show "${TUN_PREFIX}${idx}" >/dev/null 2>&1; then
                        state="tun 缺失(已断网)"
                    elif ! printf '%s\n' "$rules" | grep -q "from $ipshow lookup $tbl\$" \
                        || ! ip -4 route show table "$tbl" 2>/dev/null | grep -q "^default dev ${TUN_PREFIX}${idx} "; then
                        state="路由缺失(守护会自动修复)"
                    elif [ -z "$ip" ]; then
                        state="节点不通"
                    elif [ "$ip" = "$hostip" ]; then
                        state="异常: 出口与本机IP相同"
                    elif printf '%s\n' "$seen_ips" | grep -qxF "$ip"; then
                        state="注意: 出口IP与其他节点重复"
                    else
                        state="正常"
                    fi
                    [ -n "$ip" ] && seen_ips="$seen_ips
$ip"
                    node="$node $(node_name "$node")"
                fi
                [ "$st" = "Running" ] || state="$state / 实例$(status_label "$st")"
                if [ -n "$inside" ] && [ "$st" = "Running" ]; then
                    real=$(inside_exit_ip "$name" < /dev/null)
                fi
            fi
            if [ -n "$inside" ]; then
                printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$ipshow" "$node" "$exit_ip" "$lat" "$real" "$state"
            else
                printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$ipshow" "$node" "$exit_ip" "$lat" "$state"
            fi
        done <<< "$INST_LINES"
    } | tbl
    [ -n "$PROBE_DIR" ] && rm -rf "$PROBE_DIR"
    line
    echo "说明: “出口IP / 延迟”是在宿主机上经该节点的本地测试入站测得的;"
    echo "      “实例内实测”是用 incus exec 在实例里直接访问得到的 (需要 incus-agent 和 curl / wget)。"
    return 0
}

menu_status() {
    local c
    reconcile_bindings >/dev/null 2>&1
    show_status
    echo
    read -r -p "输入 r 追加“实例内实测”一列重新检测, 直接回车返回: " c || return
    case "$c" in
        r|R) show_status inside; pause ;;
    esac
}

# ============================================================
#  开关 / 服务 / 高级设置
# ============================================================
menu_split() {
    line
    if sget_bool split; then
        echo "分流当前: 开  (下列域名后缀经宿主机公网网卡直连, 出口是本机IP)"
    else
        echo "分流当前: 关  (已对接实例的全部流量都走各自的节点)"
    fi
    jq -r '(.split_domains // []) | join("  ")' "$SETTINGS_FILE" | fold -s -w 76
    line
    echo " 1. 打开分流"
    echo " 2. 关闭分流"
    echo " 3. 添加一个直连域名后缀"
    echo " 4. 删除一个直连域名后缀"
    echo " 5. 恢复默认域名列表"
    echo " 0. 返回"
    line
    local c d
    read -r -p "请输入选项: " c || return
    case "$c" in
        1) sset split true ;;
        2) sset split false ;;
        3)
            ask d "域名后缀 (如 example.com)" ""
            case "$d" in
                ''|*[!A-Za-z0-9.-]*) echo "域名不合法。"; pause; return ;;
            esac
            jq --arg d "$d" '.split_domains = (((.split_domains // []) + [$d]) | unique)' "$SETTINGS_FILE" | write_json "$SETTINGS_FILE"
            ;;
        4)
            ask d "要删除的域名后缀" ""
            jq --arg d "$d" '.split_domains = ((.split_domains // []) | map(select(. != $d)))' "$SETTINGS_FILE" | write_json "$SETTINGS_FILE"
            ;;
        5) sset split_domains "$DEFAULT_SPLIT_DOMAINS" ;;
        *) return ;;
    esac
    apply_config
    pause
}

menu_unbound_policy() {
    local c
    line
    if sget_bool block_unbound; then
        echo "未对接策略当前: 一律断网"
    else
        echo "未对接策略当前: 走本机IP (等同普通 NAT 机)"
    fi
    line
    echo " 1. 未对接的实例走本机IP"
    echo " 2. 未对接的实例一律断网"
    echo " 0. 返回"
    line
    read -r -p "请输入选项: " c || return
    case "$c" in
        1) sset block_unbound false ;;
        2) sset block_unbound true ;;
        *) return ;;
    esac
    apply_network
    echo "已生效 (不需要重启内核)。"
    pause
}

menu_auto_bind() {
    local c
    line
    if auto_bind_on; then
        echo "新实例自动对接当前: 开"
    else
        echo "新实例自动对接当前: 关"
    fi
    echo "开启后, 守护进程每隔几秒检查一次 Incus:"
    echo "  - 发现未对接的实例 (无论是控制台、incus 命令还是面板创建的), 自动随机分配一个空闲节点"
    echo "  - 实例被删除后, 自动释放它占用的节点"
    echo "  - 手动解绑过的实例不会被自动重新对接"
    echo "新实例从创建到被对接一般有约 $((GUARD_INTERVAL * AUTO_EVERY + 2)) 秒间隔 (已开机但还没拿到内网 IP 的, 会等它拿到, 最多 ${AUTO_WAIT} 秒);"
    echo "如果连这几秒也不允许走本机IP, 请把“未对接策略”设为断网。"
    line
    echo " 1. 开启"
    echo " 2. 关闭"
    echo " 0. 返回"
    line
    read -r -p "请输入选项: " c || return
    case "$c" in
        1) sset auto_bind true; echo "已开启, 守护会在几秒内处理现有的未对接实例。" ;;
        2) sset auto_bind false; echo "已关闭。" ;;
        *) return ;;
    esac
    pause
}

menu_service() {
    local c
    while true; do
        echo
        dline
        echo "            服务管理"
        dline
        if core_active; then echo "内核 sing-box : 运行中"; else echo "内核 sing-box : 未运行"; fi
        if guard_active; then echo "路由守护      : 运行中"; else echo "路由守护      : 未运行"; fi
        line
        echo " 1. 启动内核"
        echo " 2. 停止内核 (已对接实例会断网, 宿主机不受影响)"
        echo " 3. 重启内核"
        echo " 4. 重启路由守护"
        echo " 5. 查看内核最近日志"
        echo " 6. 实时跟踪内核日志 (Ctrl+C 退出)"
        echo " 7. 查看路由守护日志"
        echo " 8. 查看当前策略路由 / 路由表 / nft 规则"
        echo " 9. 重新生成配置并校验"
        echo " 0. 返回"
        line
        read -r -p "请输入选项: " c || return
        case "$c" in
            1) systemctl start "$CORE_SERVICE"; wait_core; apply_network; pause ;;
            2) systemctl stop "$CORE_SERVICE"; echo "内核已停止。"; pause ;;
            3) systemctl restart "$CORE_SERVICE"; wait_core; apply_network; echo "内核已重启。"; pause ;;
            4) systemctl restart "$GUARD_SERVICE"; echo "路由守护已重启。"; pause ;;
            5) journalctl -u "$CORE_SERVICE" -n 60 --no-pager; pause ;;
            6) trap ':' INT; journalctl -u "$CORE_SERVICE" -f; trap - INT ;;
            7) journalctl -u "$GUARD_SERVICE" -n 60 --no-pager; pause ;;
            8) show_routing; pause ;;
            9) apply_config; pause ;;
            0|"") return ;;
            *) echo "选项无效。" ;;
        esac
    done
}

show_routing() {
    local idx
    line
    echo "策略路由 (本工具使用优先级 $PRIO_MARK 和 $PRIO_BIND):"
    ip -4 rule show
    line
    for idx in $(jq -r '.nodes | sort_by(.idx)[].idx' "$NODES_FILE"); do
        echo "路由表 $((TABLE_BASE + idx)) (节点 n$idx):"
        ip -4 route show table $((TABLE_BASE + idx)) 2>/dev/null | sed 's/^/    /'
    done
    line
    echo "nft 表 ip $NFT_TABLE:"
    nft list table ip "$NFT_TABLE" 2>/dev/null || echo "    (不存在)"
}

menu_advanced() {
    local c v lines
    while true; do
        echo
        dline
        echo "            高级设置"
        dline
        echo "公网网卡   : $(sget wan_iface)"
        echo "受管网桥   : $(sget bridge) ($(sget bridge_cidr))"
        echo "节点侧 DNS : $(sget dns_type)://$(sget dns_server)  (实例的 DNS 查询经各自节点发往这里)"
        echo "日志级别   : $(sget log_level)"
        v=$(sget tun_stack); [ -z "$v" ] && v="gvisor"
        echo "tun 协议栈 : $v"
        line
        echo " 1. 修改公网网卡"
        echo " 2. 修改受管网桥"
        echo " 3. 修改节点侧 DNS 服务器"
        echo " 4. 修改日志级别"
        echo " 5. 切换 tun 协议栈 (gvisor / mixed / system)"
        echo " 0. 返回"
        line
        read -r -p "请输入选项: " c || return
        case "$c" in
            1)
                lines=$(ip -o link show | awk -F': ' '{print $2}' | sed 's/@.*//' \
                    | grep -vE '^(lo|tun|docker|veth|incusbr|lxdbr|virbr|tap|br-)' | awk '{print $1 "|" $1}')
                pick "请选择通往公网的物理网卡:" "$lines" || continue
                sset_str wan_iface "$PICKED"
                apply_config
                pause
                ;;
            2)
                lines=$(incus network list --format json 2>/dev/null \
                    | jq -r '.[] | select(.managed == true and .type == "bridge") | "\(.name)|\(.name)  \(.config["ipv4.address"] // "")"')
                pick "请选择 Incus 受管网桥:" "$lines" || continue
                sset_str bridge "$PICKED"
                sset_str bridge_cidr ""
                refresh_bridge
                apply_network
                pause
                ;;
            3)
                ask v "DNS 服务器 IP" "$(sget dns_server)"
                if ! is_ipv4 "$v"; then echo "必须是 IPv4 地址。"; pause; continue; fi
                sset_str dns_server "$v"
                echo "查询方式: 1. tcp (兼容性最好)  2. https (DoH)  3. tls (DoT)  4. udp (节点必须支持 UDP)"
                ask v "请输入序号" "1"
                case "$v" in
                    2) sset_str dns_type https ;;
                    3) sset_str dns_type tls ;;
                    4) sset_str dns_type udp ;;
                    *) sset_str dns_type tcp ;;
                esac
                apply_config
                pause
                ;;
            4)
                echo "可选: trace debug info warn error"
                ask v "日志级别" "$(sget log_level)"
                case "$v" in
                    trace|debug|info|warn|error) sset_str log_level "$v"; apply_config ;;
                    *) echo "无效。" ;;
                esac
                pause
                ;;
            5)
                line
                echo "tun 协议栈决定 sing-box 怎样把 tun 里的 IP 包还原成 TCP / UDP 连接:"
                echo " 1. gvisor - 纯用户态协议栈, 不依赖宿主机防火墙, 兼容性最好 (默认)"
                echo " 2. mixed  - TCP 走内核协议栈, UDP 走 gvisor (sing-box 官方默认), TCP 吞吐通常更高"
                echo " 3. system - TCP / UDP 都走内核协议栈"
                echo "mixed / system 需要宿主机防火墙的 INPUT 放行 ${TUN_PREFIX}* 接口;"
                echo "切换会重启内核。切换后请立刻在实例里测一下能否上网, 不通就切回 gvisor。"
                line
                ask v "请输入序号 (回车不改)" ""
                case "$v" in
                    1) sset_str tun_stack gvisor ;;
                    2) sset_str tun_stack mixed ;;
                    3) sset_str tun_stack system ;;
                    *) continue ;;
                esac
                apply_config
                pause
                ;;
            0|"") return ;;
            *) echo "选项无效。" ;;
        esac
    done
}

# ============================================================
#  卸载
# ============================================================
do_uninstall() {
    local idx n keep=1
    line
    echo "卸载将会:"
    echo "  - 停止并移除 sing-box / sing-box-guard 两个服务"
    echo "  - 删除本工具的策略路由 (优先级 $PRIO_MARK / $PRIO_BIND)、各节点路由表、nft 表 $NFT_TABLE"
    echo "  - 删除内核、控制台脚本"
    echo "卸载后所有实例的出站流量都会回到本机IP (普通 NAT)。"
    echo "不会改动 Incus 里的实例, 也不会还原实例的固定 IP / ipv4 过滤和网桥的 IPv6 设置。"
    line
    confirm "确认卸载?" || return 1
    if confirm "是否同时删除 $ETC_DIR (节点清单、对接关系、配置)?"; then keep=0; fi

    systemctl disable --now "$GUARD_SERVICE" >/dev/null 2>&1
    systemctl disable --now "$CORE_SERVICE" >/dev/null 2>&1
    echo "已停止并禁用服务。"

    n=0
    while ip -4 rule del priority "$PRIO_BIND" 2>/dev/null; do n=$((n + 1)); [ "$n" -gt 500 ] && break; done
    while ip -4 rule del priority "$PRIO_MARK" 2>/dev/null; do n=$((n + 1)); [ "$n" -gt 600 ] && break; done
    echo "已删除策略路由 $n 条。"

    for idx in $(jq -r '.nodes[].idx' "$NODES_FILE" 2>/dev/null); do
        ip -4 route flush table $((TABLE_BASE + idx)) 2>/dev/null
    done
    echo "已清空各节点路由表。"

    nft delete table ip "$NFT_TABLE" 2>/dev/null
    nft delete table ip6 "$NFT_TABLE" 2>/dev/null
    echo "已删除 nft 表。"

    rm -f "/etc/systemd/system/$CORE_SERVICE.service" "/etc/systemd/system/$GUARD_SERVICE.service"
    rm -f /etc/systemd/networkd.conf.d/90-sing-box-mgr.conf
    systemctl daemon-reload
    rm -f /usr/local/bin/sing-box /usr/local/bin/sing-box-core
    rm -rf "$LIB_DIR" "$RUN_DIR"
    echo "已删除服务单元、内核、控制台脚本。"
    if [ "$keep" = "0" ]; then
        rm -rf "$ETC_DIR"
        echo "已删除 $ETC_DIR。"
    else
        echo "已保留 $ETC_DIR (重新安装后节点和对接关系会自动恢复)。"
    fi
    echo "卸载完成。"
    return 0
}

# ============================================================
#  选择器 / 主菜单
# ============================================================
# pick "标题" "键|显示文字 的多行文本"    结果在 PICKED
pick() {
    local title="$1" lines="$2" n=0 sel key label
    PICKED=""
    if [ -z "$lines" ]; then
        echo "（没有可选项）"
        return 1
    fi
    line
    echo "$title"
    while IFS='|' read -r key label; do
        [ -n "$key" ] || continue
        n=$((n + 1))
        echo " $n. $label"
    done <<< "$lines"
    echo " 0. 返回"
    line
    read -r -p "请输入序号: " sel || return 1
    if ! is_uint "$sel" || [ "$sel" -lt 1 ] || [ "$sel" -gt "$n" ]; then
        return 1
    fi
    PICKED=$(printf '%s\n' "$lines" | awk -F'|' '$1 != ""' | sed -n "${sel}p" | cut -d'|' -f1)
    [ -n "$PICKED" ]
}

main_menu() {
    local c
    if [ ! -s "$SETTINGS_FILE" ]; then
        err "还没有安装完成 (找不到 $SETTINGS_FILE), 请先运行 install.sh。"
        exit 1
    fi
    ensure_state
    refresh_bridge
    reconcile_bindings
    while true; do
        echo
        dline
        echo "   SingBox 多节点出口控制台 - LazyCat"
        dline
        if core_active; then printf '内核: 运行中'; else printf '内核: 未运行'; fi
        if guard_active; then printf '   守护: 运行中'; else printf '   守护: 未运行'; fi
        printf '   节点: %s   已对接: %s\n' "$(node_count)" "$(jq -r '.bindings | length' "$BINDS_FILE")"
        line
        echo "  1. 状态总览"
        echo "  2. 节点管理"
        echo "  3. 实例管理"
        echo "  4. 立即自动对接 (给全部未对接实例随机分配空闲节点)"
        echo "  5. 手动对接 / 换绑"
        echo "  6. 解绑"
        echo "  7. 全部重新洗牌"
        if sget_bool split; then echo "  8. 分流开关          [当前: 开]"; else echo "  8. 分流开关          [当前: 关]"; fi
        if sget_bool block_unbound; then echo "  9. 未对接策略        [当前: 断网]"; else echo "  9. 未对接策略        [当前: 走本机IP]"; fi
        if auto_bind_on; then echo " 10. 新实例自动对接    [当前: 开]"; else echo " 10. 新实例自动对接    [当前: 关]"; fi
        echo " 11. 服务管理 (启停 / 日志)"
        echo " 12. 高级设置 (网卡 / 网桥 / DNS / 协议栈)"
        echo " 13. 卸载"
        echo "  0. 退出"
        line
        read -r -p "请输入选项: " c || exit 0
        case "$c" in
            1) menu_status ;;
            2) menu_nodes ;;
            3) menu_instances ;;
            4) do_auto_bind; pause ;;
            5) menu_bind_manual ;;
            6) menu_unbind ;;
            7) menu_reshuffle ;;
            8) menu_split ;;
            9) menu_unbound_policy ;;
            10) menu_auto_bind ;;
            11) menu_service ;;
            12) menu_advanced ;;
            13) if do_uninstall; then exit 0; fi; pause ;;
            0|q|Q) exit 0 ;;
            *) echo "选项无效。" ;;
        esac
    done
}

# ============================================================
#  入口
# ============================================================
# 测试用: 只加载函数, 不执行任何动作
if [ -n "${SBM_SOURCE_ONLY:-}" ]; then
    return 0 2>/dev/null || exit 0
fi

case "${1:-menu}" in
    menu)        need_root; main_menu ;;
    apply)       need_root; ensure_state; apply_network ;;
    guard)       need_root; ensure_state; cmd_guard ;;
    regen)       need_root; ensure_state; apply_config ;;
    gen-config)  build_config ;;
    status)      need_root; ensure_state; show_status ;;
    uninstall)   need_root; do_uninstall ;;
    init-state)  need_root; ensure_state ;;
    version)     echo "sing-box-mgr $SBM_VERSION" ;;
    __parse-link)
        if parse_link "$2"; then
            echo "$PL_JSON"
        else
            echo "$PL_ERR" >&2
            exit 1
        fi
        ;;
    *)
        echo "用法: sbm.sh [menu|apply|guard|regen|gen-config|status|uninstall|version]"
        exit 1
        ;;
esac
SBM_PAYLOAD_EOF_7f3a9c
}

# ------------------------------------------------------------
# 5. 主流程
# ------------------------------------------------------------
echo
echo "========================================"
echo "   SingBox 多节点出口部署 - LazyCat"
echo "========================================"
echo
echo "宿主机流量不走代理; 每台 Incus NAT 实例走各自对接的节点。"
echo

check_root
check_os
check_deps
check_kvm
check_incus
choose_bridge
choose_wan
choose_split
handle_legacy
install_core

echo
echo "正在写入控制台、守护脚本和 systemd 单元..."
mkdir -p "$LIB_DIR" "$STATE_DIR"
chmod 700 "$STATE_DIR"
write_sbm
chmod 755 "$SBM"
write_wrapper
NETWORKD_DROPIN=0
write_units

"$SBM" init-state || { err "初始化状态文件失败。"; exit 1; }
jq --arg wan "$WAN_IFACE" --arg br "$BRIDGE" --arg cidr "$BRIDGE_CIDR" \
   --argjson split "$ENABLE_SPLIT" --argjson v6 "$BLOCK_V6" '
    .wan_iface = $wan | .bridge = $br | .bridge_cidr = $cidr
    | .split = $split | .block_ipv6 = $v6' "$SETTINGS_FILE" > "$SETTINGS_FILE.tmp" \
    && mv -f "$SETTINGS_FILE.tmp" "$SETTINGS_FILE" && chmod 600 "$SETTINGS_FILE"

import_legacy_node

echo
echo "正在启动服务..."
systemctl enable sing-box sing-box-guard >/dev/null 2>&1
systemctl restart sing-box-guard
if ! "$SBM" regen; then
    err "生成或校验配置失败, 内核没有用新配置启动。请把上面的报错发给我。"
    exit 1
fi

echo
echo "========================================"
echo "所有配置已完成。"
echo "========================================"
echo "内核            : $CORE_BIN  ($("$CORE_BIN" version | head -n 1))"
echo "控制台          : 输入 sing-box 进入 (带参数时原样交给内核, 如 sing-box version)"
echo "配置文件        : $ETC_DIR/config.json (自动生成, 请不要手工修改)"
echo "节点 / 对接数据 : $STATE_DIR/"
echo "公网网卡 / 网桥 : $WAN_IFACE / $BRIDGE ($BRIDGE_CIDR)"
if [ "$NETWORKD_DROPIN" = "1" ]; then
    echo "已写入 /etc/systemd/networkd.conf.d/90-sing-box-mgr.conf"
    echo "  (让 systemd-networkd 不清理本工具的策略路由; 下次 networkd 重启或开机后生效)"
fi
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    echo "注意: 检测到 ufw 已启用。如果实例无法上网, 请按 Incus 文档给网桥放行转发。"
fi
echo
echo "查看 sing-box 日志 : journalctl -u sing-box -f"
echo "查看守护日志       : journalctl -u sing-box-guard -f"
echo "重启服务           : systemctl restart sing-box sing-box-guard"
echo
echo "下一步: 输入 sing-box , 在“节点管理”里添加节点, 再用“自动对接”分配给实例。"
