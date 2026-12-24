#!/bin/sh
# =============================================================================
#  EasyTier 客户端节点一键安装脚本（POSIX sh 版）
#  适用：Alpine Linux（OpenRC）/ Debian / Ubuntu（systemd）
#  需要：root、TUN 设备
# =============================================================================

set -eu

ET_VERSION="${ET_VERSION:-2.6.4}"
INSTALL_DIR="/opt/easytier"
CONF_DIR="/etc/easytier"
CONF_FILE="${CONF_DIR}/config.toml"
DATA_DIR="/var/lib/easytier"
LOG_DIR="/var/log/easytier"
SVC_NAME="easytier"
UNIT_FILE="/etc/systemd/system/easytier.service"
OPENRC_FILE="/etc/init.d/easytier"
CLI_LINK="/usr/local/bin/easytier-cli"
DEFAULT_PORT="11010"

NET_NAME=""
NET_SECRET=""
WEB_CONSOLE=""
VIRTUAL_IP=""
ASSUME_YES=""
FORCE=""
EXTRACT_DIR=""
PEERS_RAW=""
PEERS=""

INIT_SYSTEM=""
PKG_MANAGER=""
IS_ALPINE=""

msg()  { printf '%s\n' "$*"; }
info() { printf '[*] %s\n' "$*"; }
ok()   { printf '[+] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
die()  { printf '[x] %s\n' "$*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }

cleanup() {
    if [ -n "${EXTRACT_DIR:-}" ] && [ -d "$EXTRACT_DIR" ]; then
        rm -rf "$EXTRACT_DIR"
    fi
}
trap cleanup EXIT

ask() {
    prompt="$1"; default="${2:-}"; answer=""
    if [ -n "$ASSUME_YES" ]; then
        printf '%s\n' "$default"; return 0
    fi
    if [ -r /dev/tty ]; then
        printf '%s' "$prompt" > /dev/tty
        IFS= read -r answer < /dev/tty || answer=""
    else
        printf '%s' "$prompt"
        IFS= read -r answer || answer=""
    fi
    [ -n "$answer" ] || answer="$default"
    printf '%s\n' "$answer"
}

ask_secret() {
    prompt="$1"; answer=""
    if [ -n "$ASSUME_YES" ]; then
        printf '%s\n' "${2:-}"; return 0
    fi
    if [ -r /dev/tty ]; then
        printf '%s' "$prompt" > /dev/tty
        stty -echo < /dev/tty 2>/dev/null || true
        IFS= read -r answer < /dev/tty || answer=""
        stty echo < /dev/tty 2>/dev/null || true
        printf '\n' > /dev/tty
    else
        printf '%s' "$prompt"
        IFS= read -r answer || answer=""
        printf '\n' >&2
    fi
    printf '%s\n' "$answer"
}

usage() {
    cat <<'USAGE'
EasyTier 客户端节点安装脚本（POSIX sh，支持 Alpine / Debian / Ubuntu）

用法:
  sh easytier-client-install.sh [选项]

选项:
  --name <网络名称>       虚拟网络名称（必填）
  --secret <网络密码>     虚拟网络密钥（必填）
  --peer <地址>           共享节点地址，可重复
  --web <地址>            Web 管理端
  --ip <虚拟IP>           固定虚拟 IP
  --version <版本号>      EasyTier 版本（默认 2.6.4）
  -y, --yes               全自动
  --force                 跳过系统检查
  -h, --help              显示帮助
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --name)     NET_NAME="${2:-}"; shift 2 ;;
        --name=*)   NET_NAME="${1#*=}"; shift ;;
        --secret)   NET_SECRET="${2:-}"; shift 2 ;;
        --secret=*) NET_SECRET="${1#*=}"; shift ;;
        --peer)     PEERS_RAW="${PEERS_RAW} ${2:-}"; shift 2 ;;
        --peer=*)   PEERS_RAW="${PEERS_RAW} ${1#*=}"; shift ;;
        --web)      WEB_CONSOLE="${2:-}"; shift 2 ;;
        --web=*)    WEB_CONSOLE="${1#*=}"; shift ;;
        --ip)       VIRTUAL_IP="${2:-}"; shift 2 ;;
        --ip=*)     VIRTUAL_IP="${1#*=}"; shift ;;
        --version)  ET_VERSION="${2:-}"; shift 2 ;;
        --version=*) ET_VERSION="${1#*=}"; shift ;;
        -y|--yes)   ASSUME_YES=1; shift ;;
        --force)    FORCE=1; shift ;;
        -h|--help)  usage; exit 0 ;;
        "")         shift ;;
        *)          die "未知参数: $1" ;;
    esac
done

toml_escape() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

trim() {
    printf '%s' "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

normalize_peer() {
    p="$(trim "$1")"
    [ -z "$p" ] && return 0
    case "$p" in
        *://*) ;;
        *) p="tcp://$p" ;;
    esac
    rest="${p#*://}"
    case "$rest" in
        *:[0-9]*|[0-9]*|*:[0-9]*/) ;;
        *) p="${p%/}:${DEFAULT_PORT}" ;;
    esac
    printf '%s' "$p"
}

normalize_web() {
    w="$(trim "$1")"
    [ -z "$w" ] && return 0
    case "$w" in
        *://*) printf '%s' "$w" ;;
        *:*)   printf 'udp://%s' "$w" ;;
        *)     printf '%s' "$w" ;;
    esac
}

detect_pkg_manager() {
    if command -v apt-get >/dev/null 2>&1; then
        PKG_MANAGER="apt"
    elif command -v apk >/dev/null 2>&1; then
        PKG_MANAGER="apk"
    else
        PKG_MANAGER=""
    fi
}

detect_init() {
    if command -v systemctl >/dev/null 2>&1; then
        INIT_SYSTEM="systemd"
    elif command -v rc-service >/dev/null 2>&1; then
        INIT_SYSTEM="openrc"
    else
        INIT_SYSTEM=""
    fi
}

check_env() {
    step "环境检查"
    [ "$(id -u)" -eq 0 ] || die "请用 root 运行"

    if [ -f /etc/alpine-release ]; then
        IS_ALPINE=1
        ok "系统：Alpine $(cat /etc/alpine-release)"
    elif [ -r /etc/os-release ]; then
        . /etc/os-release
        idstr="${ID:-} ${ID_LIKE:-}"
        case "$idstr" in
            *debian*|*ubuntu*) ;;
            *)
                if [ -n "$FORCE" ]; then
                    warn "当前系统 ${PRETTY_NAME:-未知} 不在支持范围，按 --force 继续"
                else
                    die "本脚本面向 Alpine/Debian/Ubuntu，确认继续请加 --force"
                fi
                ;;
        esac
        ok "系统：${PRETTY_NAME:-unknown}"
    else
        die "无法识别系统"
    fi

    detect_pkg_manager
    detect_init
    [ -n "$PKG_MANAGER" ] || die "找不到包管理器"
    [ -n "$INIT_SYSTEM" ] || die "找不到 init 系统"
    command -v awk >/dev/null 2>&1 || die "缺少 awk"
    ok "包管理器：${PKG_MANAGER}  Init：${INIT_SYSTEM}  架构：$(uname -m)"
}

ensure_tun() {
    step "检查 TUN 设备"
    modprobe tun 2>/dev/null || true

    if [ -n "$IS_ALPINE" ]; then
        if [ -d /etc/modules-load.d ]; then
            echo "tun" > /etc/modules-load.d/easytier-tun.conf 2>/dev/null || true
        elif [ -f /etc/modules ]; then
            grep -q '^tun$' /etc/modules 2>/dev/null || echo "tun" >> /etc/modules 2>/dev/null || true
        else
            echo "tun" > /etc/modules 2>/dev/null || true
        fi
    fi

    if [ ! -e /dev/net/tun ]; then
        mkdir -p /dev/net 2>/dev/null || true
        mknod /dev/net/tun c 10 200 2>/dev/null || true
        chmod 600 /dev/net/tun 2>/dev/null || true
    fi

    if [ ! -c /dev/net/tun ]; then
        cat >&2 <<'HINT'
[x] 找不到 /dev/net/tun，无法创建虚拟网卡。
    1) 宿主机内核未加载 tun 模块 → modprobe tun
    2) 容器环境需 --device /dev/net/tun --cap-add NET_ADMIN
HINT
        exit 1
    fi
    ok "TUN 设备就绪：/dev/net/tun"
}

collect_params() {
    step "配置虚拟网络"

    if [ -z "$NET_NAME" ]; then
        msg ""
        msg "【1/4】虚拟网络名称"
        NET_NAME="$(ask '网络名称: ' '')"
    fi
    [ -n "$NET_NAME" ] || die "网络名称不能为空"

    if [ -z "$NET_SECRET" ]; then
        msg ""
        msg "【2/4】虚拟网络密码"
        s1="$(ask_secret '网络密码: ' '')"
        [ -n "$s1" ] || die "网络密码不能为空"
        s2="$(ask_secret '再输入一次确认: ' '')"
        [ "$s1" = "$s2" ] || die "两次输入的密码不一致"
        NET_SECRET="$s1"
    fi

    if [ -z "$PEERS_RAW" ]; then
        msg ""
        msg "【3/4】共享节点地址（多个用逗号或空格分隔）"
        PEERS_RAW="$(ask '共享节点: ' '')"
    fi
    [ -n "$PEERS_RAW" ] || die "共享节点地址不能为空"

    PEERS=""
    for item in $(printf '%s' "$PEERS_RAW" | tr ',' ' '); do
        np="$(normalize_peer "$item")"
        [ -n "$np" ] && PEERS="${PEERS} ${np}"
    done
    PEERS="$(trim "$PEERS")"
    [ -n "$PEERS" ] || die "共享节点地址解析后为空"

    if [ -z "$WEB_CONSOLE" ] && [ -z "$ASSUME_YES" ]; then
        msg ""
        msg "【4/4】Web 管理端（留空跳过）"
        WEB_CONSOLE="$(ask 'Web 管理端: ' '')"
    fi
    if [ -n "$WEB_CONSOLE" ]; then
        WEB_CONSOLE="$(normalize_web "$WEB_CONSOLE")"
    fi

    if [ -z "$VIRTUAL_IP" ] && [ -z "$ASSUME_YES" ]; then
        msg ""
        msg "【可选】固定虚拟 IP（留空则 DHCP）"
        VIRTUAL_IP="$(ask '固定虚拟 IP: ' '')"
    fi

    msg ""
    ok "网络名称   : ${NET_NAME}"
    ok "网络密码   : $(printf '%*s' "${#NET_SECRET}" '' | tr ' ' '*')"
    ok "共享节点   : ${PEERS}"
    ok "Web 管理端 : ${WEB_CONSOLE:-未启用}"
    ok "虚拟 IP    : ${VIRTUAL_IP:-自动分配(DHCP)}"
}

detect_arch() {
    m="$(uname -m)"
    case "$m" in
        x86_64|amd64)  echo "x86_64" ;;
        aarch64|arm64) echo "aarch64" ;;
        armv7l|armv7)  echo "armv7" ;;
        *) die "暂不支持的架构：$m" ;;
    esac
}

install_deps() {
    step "安装依赖"
    export DEBIAN_FRONTEND=noninteractive
    if [ "$PKG_MANAGER" = "apt" ]; then
        apt-get update -qq
        apt-get install -y -qq curl unzip ca-certificates iproute2 >/dev/null
    else
        apk update >/dev/null
        apk add --no-cache curl unzip ca-certificates iproute2 >/dev/null
    fi
    ok "依赖就绪"
}

download_and_install() {
    step "下载 EasyTier v${ET_VERSION}"
    arch="$(detect_arch)"
    primary="https://github.com/EasyTier/EasyTier/releases/download/v${ET_VERSION}/easytier-linux-${arch}-v${ET_VERSION}.zip"
    mirror="https://ghfast.top/${primary}"

    mkdir -p "$INSTALL_DIR"
    zip="${INSTALL_DIR}/et.zip"
    rm -f "$zip"

    info "架构 ${arch}，尝试官方源…"
    if ! curl -fL --connect-timeout 15 --retry 2 -o "$zip" "$primary" 2>/dev/null; then
        warn "官方源失败，改用镜像…"
        curl -fL --connect-timeout 15 --retry 2 -o "$zip" "$mirror" \
            || die "下载失败：$primary"
    fi
    [ -s "$zip" ] || die "下载文件为空"

    step "解压并安装"
    tmp="$(mktemp -d)"
    EXTRACT_DIR="$tmp"
    unzip -q -o "$zip" -d "$tmp"

    src="$tmp"
    if [ ! -f "$tmp/easytier-core" ]; then
        cand="$(find "$tmp" -maxdepth 3 -type f -name easytier-core | head -n 1 || true)"
        [ -n "$cand" ] || die "压缩包结构异常"
        src="$(dirname "$cand")"
    fi
    [ -f "$src/easytier-cli" ] || die "找不到 easytier-cli"

    install -m 0755 "$src/easytier-core" "${INSTALL_DIR}/easytier-core.new"
    install -m 0755 "$src/easytier-cli"  "${INSTALL_DIR}/easytier-cli.new"
    mv -f "${INSTALL_DIR}/easytier-core.new" "${INSTALL_DIR}/easytier-core"
    mv -f "${INSTALL_DIR}/easytier-cli.new"  "${INSTALL_DIR}/easytier-cli"
    rm -f "$zip"

    "${INSTALL_DIR}/easytier-core" --version >/dev/null 2>&1 || die "二进制无法执行"
    ln -sf "${INSTALL_DIR}/easytier-cli" "$CLI_LINK"
    ok "已安装：$("${INSTALL_DIR}/easytier-core" --version 2>/dev/null | head -n 1)"
}

service_restart_hint() {
    if [ "$INIT_SYSTEM" = "openrc" ]; then
        printf 'rc-service %s restart' "$SVC_NAME"
    else
        printf 'systemctl restart %s' "$SVC_NAME"
    fi
}

write_config() {
    step "生成配置文件"
    mkdir -p "$CONF_DIR" "$DATA_DIR" "$LOG_DIR"
    chmod 700 "$CONF_DIR"
    host="$(hostname -s 2>/dev/null || echo alpine)"

    {
        printf '# 由 easytier-client-install.sh 生成\n'
        printf 'instance_name = "default"\n'
        printf 'hostname = "%s"\n' "$(toml_escape "$host")"
        if [ -n "$VIRTUAL_IP" ]; then
            printf 'ipv4 = "%s"\n' "$(toml_escape "$VIRTUAL_IP")"
        else
            printf 'dhcp = true\n'
        fi
        printf '\n[network_identity]\n'
        printf 'network_name = "%s"\n' "$(toml_escape "$NET_NAME")"
        printf 'network_secret = "%s"\n' "$(toml_escape "$NET_SECRET")"
        for p in $PEERS; do
            printf '\n[[peer]]\n'
            printf 'uri = "%s"\n' "$(toml_escape "$p")"
        done
    } > "$CONF_FILE"
    chmod 600 "$CONF_FILE"
    ok "配置已写入：$CONF_FILE"
}

write_service() {
    if [ "$INIT_SYSTEM" = "openrc" ]; then
        write_openrc_service
    else
        write_systemd_unit
    fi
}

write_systemd_unit() {
    step "注册 systemd 服务"
    exec_args="-c ${CONF_FILE} --file-log-level info --file-log-dir ${LOG_DIR}"
    if [ -n "$WEB_CONSOLE" ]; then
        exec_args="${exec_args} -w \"${WEB_CONSOLE}\""
    fi
    cat > "$UNIT_FILE" <<UNITEOF
[Unit]
Description=EasyTier Client Node
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${DATA_DIR}
ExecStart=${INSTALL_DIR}/easytier-core ${exec_args}
Restart=always
RestartSec=5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
UNITEOF
    systemctl daemon-reload
    systemctl enable "$SVC_NAME" >/dev/null 2>&1 || true
    ok "systemd 服务已注册"
}

write_openrc_service() {
    step "注册 OpenRC 服务"
    extra_args=""
    if [ -n "$WEB_CONSOLE" ]; then
        extra_args="-w \"${WEB_CONSOLE}\""
    fi
    cat > "$OPENRC_FILE" <<OPENRCEOF
#!/sbin/openrc-run

name="EasyTier Client Node"
description="EasyTier Client Node"

command="${INSTALL_DIR}/easytier-core"
command_args="-c ${CONF_FILE} --file-log-level info --file-log-dir ${LOG_DIR} ${extra_args}"
command_background=true
pidfile="/run/${SVC_NAME}.pid"
directory="${DATA_DIR}"
output_log="${LOG_DIR}/openrc.log"
error_log="${LOG_DIR}/openrc.log"

depend() {
    need net
    after firewall
}

start_pre() {
    checkpath --directory --mode 0755 "${LOG_DIR}" "${DATA_DIR}"
}
OPENRCEOF
    chmod +x "$OPENRC_FILE"
    rc-update add "$SVC_NAME" default >/dev/null 2>&1 || true
    ok "OpenRC 服务已注册：$OPENRC_FILE"
}

service_is_active() {
    if [ "$INIT_SYSTEM" = "openrc" ]; then
        rc-service "$SVC_NAME" status >/dev/null 2>&1
    else
        systemctl is-active --quiet "$SVC_NAME"
    fi
}

restart_service() {
    step "启动服务"
    if [ "$INIT_SYSTEM" = "openrc" ]; then
        rc-service "$SVC_NAME" restart || rc-service "$SVC_NAME" start
    else
        systemctl restart "$SVC_NAME"
    fi
    i=1
    while [ "$i" -le 24 ]; do
        service_is_active && return 0
        sleep 0.5
        i=$((i + 1))
    done
    warn "服务未能启动，最近日志："
    if [ "$INIT_SYSTEM" = "openrc" ]; then
        tail -n 40 "${LOG_DIR}/openrc.log" 2>/dev/null || true
    else
        journalctl -u "$SVC_NAME" -n 40 --no-pager || true
    fi
    die "服务启动失败"
}

node_field() {
    "${INSTALL_DIR}/easytier-cli" node 2>/dev/null \
        | awk -F'|' -v k="$1" '$2 ~ k {v=$3; sub(/^[ \t]+/,"",v); sub(/[ \t]+$/,"",v); print v; exit}' \
        || true
}

print_verification() {
    vip="$(node_field 'Virtual IP')"
    hostname="$(node_field 'Hostname')"
    sleep 2
    peers="$("${INSTALL_DIR}/easytier-cli" peer 2>/dev/null | head -n 12 || true)"

    msg ""
    msg "=================================================================="
    msg " EasyTier 客户端节点安装完成"
    msg "=================================================================="
    msg " 网络名称   : ${NET_NAME}"
    msg " 共享节点   : ${PEERS}"
    msg " Web 管理端 : ${WEB_CONSOLE:-未启用}"
    msg " 虚拟 IP    : ${vip:-尚未分配}"
    msg " 主机名     : ${hostname:-未知}"
    msg ""
    msg " 重启服务   : $(service_restart_hint)"
    msg " 修改配置   : vi ${CONF_FILE}"
    if [ "$INIT_SYSTEM" = "openrc" ]; then
        msg " 查看日志   : tail -f ${LOG_DIR}/openrc.log"
    else
        msg " 查看日志   : journalctl -u ${SVC_NAME} -f"
    fi
    msg "=================================================================="
    msg ""
}

main() {
    msg "EasyTier 客户端节点安装脚本 (v${ET_VERSION})"
    msg "--------------------------------------------------------------"
    check_env
    ensure_tun
    collect_params
    install_deps
    download_and_install
    write_config
    write_service
    restart_service
    print_verification
}

main "$@"
