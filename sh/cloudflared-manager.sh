#!/bin/sh
# cloudflared 管理脚本：Alpine (OpenRC)、Debian/Ubuntu (systemd)
# 用法：sudo sh cloudflared-manager.sh [install [TOKEN]|update|repair-service|mode normal/low-memory|rollback|status|start|restart|stop|uninstall|diagnose]

set -u
SERVICE=cloudflared
BIN=/usr/bin/cloudflared
BACKUP=/usr/bin/cloudflared.bak
CONFIG_DIR=/etc/cloudflared
TOKEN_FILE=$CONFIG_DIR/token
SYSTEMD_UNIT=/etc/systemd/system/cloudflared.service
OPENRC_SCRIPT=/etc/init.d/cloudflared
LEGACY_SCRIPT=/etc/init.d/cloudflared.legacy

log() { printf '[*] %s\n' "$1"; }
warn() { printf '[!] %s\n' "$1" >&2; }
ok() { printf '[✓] %s\n' "$1"; }

[ "$(uname -s)" = Linux ] || { warn '仅支持 Linux'; exit 1; }
[ "$(id -u)" -eq 0 ] || { warn '请以 root 运行'; exit 1; }

if [ -f /etc/alpine-release ]; then
    DISTRO=Alpine
    INIT=openrc
elif [ -f /etc/debian_version ] || { [ -r /etc/os-release ] && grep -qE '^ID=(ubuntu|debian)$' /etc/os-release; }; then
    DISTRO=Debian/Ubuntu
    INIT=systemd
else
    warn '仅支持 Alpine、Debian 或 Ubuntu'
    exit 1
fi

case "$(uname -m)" in
    x86_64|amd64) ARCH_NAME=amd64 ;;
    aarch64|arm64) ARCH_NAME=arm64 ;;
    armv7l|armhf) ARCH_NAME=arm ;;
    *) warn "不支持的架构: $(uname -m)"; exit 1 ;;
esac

if [ "$INIT" = systemd ] && ! command -v systemctl >/dev/null 2>&1; then
    warn '未检测到 systemctl（需要 systemd）'; exit 1
fi
if [ "$INIT" = openrc ] && ! command -v rc-service >/dev/null 2>&1; then
    warn '未检测到 OpenRC (rc-service)'; exit 1
fi

install_deps() {
    if [ "$DISTRO" = Alpine ]; then
        command -v apk >/dev/null 2>&1 || { warn '未找到 apk'; return 1; }
        apk add --no-cache curl ca-certificates || return 1
    else
        command -v apt-get >/dev/null 2>&1 || { warn '未找到 apt-get'; return 1; }
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq || return 1
        apt-get install -y -qq --no-install-recommends curl ca-certificates || return 1
    fi
    command -v curl >/dev/null 2>&1 || { warn 'curl 安装后仍不可用'; return 1; }
    command -v install >/dev/null 2>&1 || { warn '缺少 install 命令'; return 1; }
}

fetch_latest() {
    command -v curl >/dev/null 2>&1 || { warn '缺少 curl'; return 1; }
    VERSION=$(curl -fsSL --max-time 20 https://api.github.com/repos/cloudflare/cloudflared/releases/latest \
        | grep '"tag_name"' | head -1 | sed 's/.*: "//;s/".*//') || return 1
    [ -n "$VERSION" ]
}

get_version() {
    if [ -x "$BIN" ]; then "$BIN" --version 2>/dev/null | head -1 || echo '版本读取失败'; else echo '未安装'; fi
}

version_number() {
    # 仅识别 x.y.z 形式，避免解析到构建信息中的其他数字。
    printf '%s\n' "$1" | sed -n 's/^[^0-9]*\([0-9][0-9.]*[0-9]\).*$/\1/p'
}

version_compare() {
    # 返回 0: 相等，1: 左边更新，2: 右边更新；版本段按数字比较。
    _left=$1 _right=$2
    _old_ifs=$IFS
    IFS=.
    set -- $_left
    _l1=${1:-0}; _l2=${2:-0}; _l3=${3:-0}
    set -- $_right
    _r1=${1:-0}; _r2=${2:-0}; _r3=${3:-0}
    IFS=$_old_ifs
    for _pair in "$_l1:$_r1" "$_l2:$_r2" "$_l3:$_r3"; do
        _l=${_pair%%:*}; _r=${_pair#*:}
        # 去掉前导零，避免 shell 将数字视为八进制。
        _l=$(printf '%s' "$_l" | sed 's/^0*//'); _l=${_l:-0}
        _r=$(printf '%s' "$_r" | sed 's/^0*//'); _r=${_r:-0}
        [ "$_l" = "$_r" ] && continue
        [ "${#_l}" -lt "${#_r}" ] && return 2
        [ "${#_l}" -gt "${#_r}" ] && return 1
        [ "$_l" -lt "$_r" ] && return 2 || return 1
    done
    return 0
}

# 模式文件仅保存 normal / low-memory；不读取为 shell 代码。
MEMORY_MODE_FILE=/etc/cloudflared.memory-mode
memory_detect() {
    # 同时检查主机内存和 cgroup 配额，取可见的最小值（KiB）。
    MEMORY_KB=$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo)
    CG_V2=$(awk -F: '$1 == "0" {print $3; exit}' /proc/self/cgroup)
    CG_V1=$(awk -F: '$2 ~ /(^|,)memory(,|$)/ {print $3; exit}' /proc/self/cgroup)
    for MEMORY_PATH in /sys/fs/cgroup/memory.max /sys/fs/cgroup/memory/memory.limit_in_bytes "/sys/fs/cgroup${CG_V2}/memory.max" "/sys/fs/cgroup/memory${CG_V1}/memory.limit_in_bytes"; do
        [ -r "$MEMORY_PATH" ] || continue
        MEMORY_BYTES=$(cat "$MEMORY_PATH")
        case "$MEMORY_BYTES" in ''|*[!0-9]*) continue ;; esac
        MEMORY_KB=$(awk -v current="$MEMORY_KB" -v limit="$MEMORY_BYTES" 'BEGIN {n=int(limit/1024); print (n>0 && n<current) ? n : current}')
    done
    if [ "${MEMORY_KB:-0}" -gt 0 ] && [ "$MEMORY_KB" -le 196608 ]; then
        MEMORY_MODE=low-memory
    else
        MEMORY_MODE=normal
    fi
}
memory_select() {
    if [ -n "${MEMORY_MODE_REQUEST:-}" ]; then
        MEMORY_MODE=$MEMORY_MODE_REQUEST
    elif [ -f "$MEMORY_MODE_FILE" ]; then
        IFS= read -r MEMORY_MODE < "$MEMORY_MODE_FILE" || return 1
    else
        memory_detect || return 1
    fi
    case "$MEMORY_MODE" in
        low-memory) MEMORY_LIMIT=32MiB; MEMORY_GOGC=50 ;;
        normal) MEMORY_LIMIT=off; MEMORY_GOGC=100 ;;
        *) echo 'ERROR: 模式只能为 normal 或 low-memory。' >&2; return 1 ;;
    esac
}
memory_label() {
    case "$1" in
        low-memory) printf '小内存模式' ;;
        normal) printf '普通模式' ;;
        *) printf '未知模式' ;;
    esac
}
memory_status() {
    if [ "$INIT" = systemd ]; then MEMORY_SERVICE_FILE="$SYSTEMD_UNIT"; else MEMORY_SERVICE_FILE="$OPENRC_SCRIPT"; fi
    if [ -r "$MEMORY_SERVICE_FILE" ] && grep -q 'GOMEMLIMIT=[0-9]' "$MEMORY_SERVICE_FILE"; then
        printf '小内存模式（服务配置）'
    elif [ -r "$MEMORY_SERVICE_FILE" ] && grep -q 'GOMEMLIMIT=off' "$MEMORY_SERVICE_FILE"; then
        printf '普通模式（服务配置）'
    elif [ -f "$MEMORY_MODE_FILE" ]; then
        MEMORY_SAVED=$(cat "$MEMORY_MODE_FILE")
        case "$MEMORY_SAVED" in
            normal) printf '普通模式（已保存，服务是否应用待确认）' ;;
            low-memory) printf '小内存模式（已保存，服务是否应用待确认）' ;;
            *) printf '模式记录无效' ;;
        esac
    else
        printf '未设置（旧服务或尚未安装）'
    fi
}
memory_install_prompt() {
    memory_detect || return 1
    MEMORY_RECOMMENDED=$MEMORY_MODE
    memory_select || return 1
    MEMORY_DEFAULT=$MEMORY_MODE
    printf '检测到可用内存上限约 %s MiB，推荐模式：%s\n' "$((MEMORY_KB / 1024))" "$(memory_label "$MEMORY_RECOMMENDED")"
    if [ -t 0 ]; then
        while :; do
            printf ' 1) 普通模式\n 2) 小内存模式\n请选择 [1/2，回车使用 %s]: ' "$(memory_label "$MEMORY_DEFAULT")"
            IFS= read -r MEMORY_CHOICE || { echo '输入已关闭，取消安装。' >&2; return 1; }
            case "$MEMORY_CHOICE" in
                1|normal) MEMORY_MODE_REQUEST=normal; break ;;
                2|low-memory) MEMORY_MODE_REQUEST=low-memory; break ;;
                '') MEMORY_MODE_REQUEST=$MEMORY_DEFAULT; break ;;
                *) echo '请输入 1 或 2。' ;;
            esac
        done
    else
        MEMORY_MODE_REQUEST=$MEMORY_DEFAULT
        echo "非交互运行，使用模式：$(memory_label "$MEMORY_MODE_REQUEST")"
    fi
    memory_select
}
memory_apply() {
    # 追加单独的 Service 段对 systemd 有效；OpenRC 在启动前读取 export。
    if [ "$INIT" = systemd ]; then
        printf '\n[Service]\nEnvironment="GOMEMLIMIT=%s" "GOGC=%s"\n' "$MEMORY_LIMIT" "$MEMORY_GOGC" >> "$1" || return 1
    else
        printf '\nexport GOMEMLIMIT=%s\nexport GOGC=%s\n' "$MEMORY_LIMIT" "$MEMORY_GOGC" >> "$1" || return 1
    fi
    (umask 077; printf '%s\n' "$MEMORY_MODE" > "$MEMORY_MODE_FILE") || return 1
    echo "内存模式：$(memory_label "$MEMORY_MODE")（GOMEMLIMIT=$MEMORY_LIMIT，GOGC=$MEMORY_GOGC）"
}


write_service() {
    memory_select || return 1
    mkdir -p "$CONFIG_DIR" || return 1
    chmod 700 "$CONFIG_DIR" || return 1
    if [ "$INIT" = systemd ]; then
        cat > "$SYSTEMD_UNIT" <<'UNIT'
[Unit]
Description=Cloudflare Tunnel (cloudflared)
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/cloudflared tunnel --no-autoupdate run --token-file /etc/cloudflared/token
Restart=always
RestartSec=5s

[Install]
WantedBy=multi-user.target
UNIT
        memory_apply "$SYSTEMD_UNIT" || return 1
        chmod 644 "$SYSTEMD_UNIT" || return 1
        # 仅迁移本脚本旧版生成的 OpenRC 脚本，避免 systemd-sysv-install 误处理。
        if [ -f "$OPENRC_SCRIPT" ] && grep -q '^#!/sbin/openrc-run' "$OPENRC_SCRIPT"; then
            [ ! -e "$LEGACY_SCRIPT" ] || { warn "$LEGACY_SCRIPT 已存在，拒绝覆盖旧脚本"; return 1; }
            mv "$OPENRC_SCRIPT" "$LEGACY_SCRIPT" || return 1
        fi
        systemctl daemon-reload || return 1
        systemctl enable "$SERVICE" || return 1
    else
        # OpenRC 通过受限权限的环境文件读取 Token，不将其写入进程参数。
        cat > "$OPENRC_SCRIPT" <<'OPENRC'
#!/sbin/openrc-run
description="Cloudflare Tunnel (cloudflared)"
command="/usr/bin/cloudflared"
command_args="tunnel --no-autoupdate run --token-file /etc/cloudflared/token"
# 前台运行，由 OpenRC 监护；退出后间隔 5 秒重新启动。
supervisor="supervise-daemon"
respawn_delay=5
respawn_max=0
pidfile="/run/${RC_SVCNAME}.pid"
output_log="/var/log/cloudflared.log"
error_log="/var/log/cloudflared.log"

depend() {
    need net
}
OPENRC
        memory_apply "$OPENRC_SCRIPT" || return 1
        chmod 755 "$OPENRC_SCRIPT" || return 1
        rc-update add "$SERVICE" default || return 1
    fi
}

service_action() {
    action=$1
    [ -x "$BIN" ] || { warn 'cloudflared 尚未安装'; return 1; }
    [ -s "$TOKEN_FILE" ] || { warn "Token 文件不存在或为空: $TOKEN_FILE"; return 1; }
    if [ "$INIT" = systemd ]; then
        systemctl "$action" "$SERVICE" || { warn "systemctl $action 失败"; return 1; }
        if [ "$action" = stop ]; then
            if ! systemctl is-active --quiet "$SERVICE"; then ok '服务已停止'; return 0; fi
        else
            sleep 1
            if systemctl is-active --quiet "$SERVICE"; then ok "服务${action}成功"; return 0; fi
        fi
    else
        rc-service "$SERVICE" "$action" || { warn "rc-service $action 失败"; return 1; }
        [ "$action" = stop ] && { ok '服务已停止'; return 0; }
        rc-service "$SERVICE" status >/dev/null 2>&1 && { ok "服务${action}成功"; return 0; }
    fi
    warn "服务${action}未达到预期状态；请检查服务日志"
    return 1
}

service_status() {
    if [ "$INIT" = systemd ]; then
        systemctl status "$SERVICE" --no-pager
    else
        rc-service "$SERVICE" status
    fi
}

install_binary() {
    _src=$1
    _tmp="$BIN.new.$$"
    install -m 755 "$_src" "$_tmp" || { rm -f "$_tmp"; return 1; }
    mv -f "$_tmp" "$BIN" || { rm -f "$_tmp"; return 1; }
}

do_install() {
    memory_install_prompt || return 1
    TOKEN=${1:-}
    if [ -z "$TOKEN" ]; then
        printf '请输入 Cloudflare Tunnel Token: '
        if [ -t 0 ]; then stty -echo 2>/dev/null || true; fi
        IFS= read -r TOKEN || true
        if [ -t 0 ]; then stty echo 2>/dev/null || true; fi
        printf '\n'
    fi
    [ -n "$TOKEN" ] || { warn 'Token 不能为空'; return 1; }
    install_deps || { warn '依赖安装失败'; return 1; }
    fetch_latest || { warn '获取 GitHub 最新版本失败'; return 1; }
    TMP=$(mktemp -d) || return 1
    trap 'rm -rf "$TMP"' 0 HUP INT TERM
    URL="https://github.com/cloudflare/cloudflared/releases/download/${VERSION}/cloudflared-linux-${ARCH_NAME}"
    log "正在下载 cloudflared ${VERSION}..."
    curl -fsSL --max-time 180 -o "$TMP/cloudflared" "$URL" || { warn '下载失败'; return 1; }
    chmod 755 "$TMP/cloudflared" || return 1
    "$TMP/cloudflared" --version >/dev/null 2>&1 || { warn '下载的二进制无法运行，未覆盖现有安装'; return 1; }

    # 保存安装前状态；后续步骤失败时恢复二进制和 Token。
    HAD_BIN=no; [ ! -e "$BIN" ] || { cp -p "$BIN" "$TMP/old-bin" || return 1; HAD_BIN=yes; }
    HAD_TOKEN=no; [ ! -e "$TOKEN_FILE" ] || { cp -p "$TOKEN_FILE" "$TMP/old-token" || return 1; HAD_TOKEN=yes; }
    HAD_UNIT=no; [ ! -e "$SYSTEMD_UNIT" ] || { cp -p "$SYSTEMD_UNIT" "$TMP/old-unit" || return 1; HAD_UNIT=yes; }
    HAD_OPENRC=no; [ ! -e "$OPENRC_SCRIPT" ] || { cp -p "$OPENRC_SCRIPT" "$TMP/old-openrc" || return 1; HAD_OPENRC=yes; }
    if [ -x "$BIN" ]; then cp -p "$BIN" "$BACKUP" || { warn '备份当前二进制失败'; return 1; }; fi

    if [ -x "$BIN" ] && [ -s "$TOKEN_FILE" ]; then
        service_action stop || return 1
    fi
    mkdir -p "$CONFIG_DIR" || return 1
    chmod 700 "$CONFIG_DIR" || return 1
    install_binary "$TMP/cloudflared" || { warn '安装二进制失败'; return 1; }
    umask 077
    printf '%s' "$TOKEN" > "$TOKEN_FILE" || { warn '写入 Token 文件失败'; return 1; }
    unset TOKEN
    chmod 600 "$TOKEN_FILE" || return 1
    if ! write_service; then
        warn '写入/启用服务失败，正在恢复安装前状态'
        if [ "$HAD_BIN" = yes ]; then cp -p "$TMP/old-bin" "$BIN"; else rm -f "$BIN"; fi
        if [ "$HAD_TOKEN" = yes ]; then cp -p "$TMP/old-token" "$TOKEN_FILE"; else rm -f "$TOKEN_FILE"; fi
        if [ "$HAD_UNIT" = yes ]; then cp -p "$TMP/old-unit" "$SYSTEMD_UNIT"; else rm -f "$SYSTEMD_UNIT"; fi
        if [ "$HAD_OPENRC" = yes ]; then cp -p "$TMP/old-openrc" "$OPENRC_SCRIPT"; else rm -f "$OPENRC_SCRIPT"; fi
        [ "$INIT" != systemd ] || systemctl daemon-reload >/dev/null 2>&1 || true
        return 1
    fi
    ok "cloudflared 已安装：$(get_version)"
    service_action start || { warn '已安装但服务未成功启动；请检查 Token、网络和服务日志'; return 1; }
    ok '安装完成，服务已启动并设置为开机启动'
}

do_update() {
    [ -x "$BIN" ] || { warn '尚未安装，请先安装'; return 1; }
    install_deps || { warn '依赖安装失败'; return 1; }
    fetch_latest || { warn '获取最新版失败'; return 1; }
    CURRENT_RAW=$($BIN --version 2>/dev/null | head -1)
    CURRENT_VERSION=$(version_number "$CURRENT_RAW")
    LATEST_VERSION=$(version_number "$VERSION")
    [ -n "$CURRENT_VERSION" ] && [ -n "$LATEST_VERSION" ] || {
        warn "无法解析版本号（当前: ${CURRENT_RAW:-未知}；最新: $VERSION）"; return 1;
    }
    log "当前版本：$CURRENT_VERSION；GitHub 最新版本：$LATEST_VERSION"
    version_compare "$CURRENT_VERSION" "$LATEST_VERSION"
    comparison=$?
    if [ "$comparison" -eq 0 ]; then ok '当前已是最新版本，无需更新'; return 0; fi
    if [ "$comparison" -eq 1 ]; then
        warn '本地版本高于 GitHub 最新正式版；为避免降级，不执行更新'
        return 0
    fi

    TMP=$(mktemp -d) || return 1
    trap 'rm -rf "$TMP"' 0 HUP INT TERM
    URL="https://github.com/cloudflare/cloudflared/releases/download/${VERSION}/cloudflared-linux-${ARCH_NAME}"
    curl -fsSL --max-time 180 -o "$TMP/cloudflared" "$URL" || { warn '下载失败'; return 1; }
    chmod 755 "$TMP/cloudflared" || return 1
    DOWNLOADED_RAW=$("$TMP/cloudflared" --version 2>/dev/null | head -1)
    DOWNLOADED_VERSION=$(version_number "$DOWNLOADED_RAW")
    [ -n "$DOWNLOADED_VERSION" ] && [ "$DOWNLOADED_VERSION" = "$LATEST_VERSION" ] || {
        warn "下载版本校验不符（期望 $LATEST_VERSION，实际 ${DOWNLOADED_VERSION:-无法解析}）"; return 1;
    }
    cp -p "$BIN" "$BACKUP" || { warn '备份现有版本失败，取消更新'; return 1; }
    install_binary "$TMP/cloudflared" || { cp -p "$BACKUP" "$BIN"; warn '更新失败，已恢复备份'; return 1; }
    ok "更新成功：$(get_version)"
    if [ -s "$TOKEN_FILE" ]; then service_action restart || return 1; fi
}

do_rollback() {
    [ -s "$BACKUP" ] || { warn "备份不存在：$BACKUP"; return 1; }
    cp -p "$BACKUP" "$BIN" && chmod 755 "$BIN" || { warn '回退失败'; return 1; }
    ok "已回退：$(get_version)"
    [ ! -s "$TOKEN_FILE" ] || service_action restart
}

do_uninstall() {
    printf '确认卸载程序和服务？Token 配置也会删除 (y/N): '
    IFS= read -r CONFIRM || true
    case "$CONFIRM" in
        y|Y|yes|YES)
            if [ "$INIT" = systemd ]; then
                systemctl disable --now "$SERVICE" >/dev/null 2>&1 || true
                rm -f "$SYSTEMD_UNIT"
                systemctl daemon-reload >/dev/null 2>&1 || true
                if [ -f "$LEGACY_SCRIPT" ]; then
                    warn "保留旧版 init 脚本：$LEGACY_SCRIPT（请确认不再需要后手动移除）"
                fi
            else
                rc-service "$SERVICE" stop >/dev/null 2>&1 || true
                rc-update del "$SERVICE" default >/dev/null 2>&1 || true
                rm -f "$OPENRC_SCRIPT"
            fi
            rm -f "$BIN" "$BACKUP" /var/log/cloudflared.log
            rm -rf "$CONFIG_DIR"
            ok 'cloudflared 和服务配置已卸载' ;;
        *) log '已取消' ;;
    esac
}

service_reconfigure() {
    # 在停止前备份服务与模式；失败后恢复，并恢复此前运行状态。
    REPAIR_TMP=$(mktemp -d) || return 1
    if [ "$INIT" = systemd ]; then REPAIR_SERVICE=$SYSTEMD_UNIT; else REPAIR_SERVICE=$OPENRC_SCRIPT; fi
    REPAIR_HAD_SERVICE=no; REPAIR_HAD_MODE=no; REPAIR_RUNNING=no
    if [ -e "$REPAIR_SERVICE" ]; then
        cp -p "$REPAIR_SERVICE" "$REPAIR_TMP/service" || { rmdir "$REPAIR_TMP"; return 1; }
        REPAIR_HAD_SERVICE=yes
    fi
    if [ -e "$MEMORY_MODE_FILE" ]; then
        cp -p "$MEMORY_MODE_FILE" "$REPAIR_TMP/mode" || { rm -rf "$REPAIR_TMP"; return 1; }
        REPAIR_HAD_MODE=yes
    fi
    if service_status >/dev/null 2>&1; then REPAIR_RUNNING=yes; fi
    if ! service_action stop; then rm -rf "$REPAIR_TMP"; return 1; fi
    if write_service && service_action start; then
        rm -rf "$REPAIR_TMP"
        return 0
    fi
    echo '服务应用失败，正在恢复原服务配置和模式。' >&2
    service_action stop >/dev/null 2>&1 || true
    REPAIR_OK=yes
    if [ "$REPAIR_HAD_SERVICE" = yes ]; then
        cp -p "$REPAIR_TMP/service" "$REPAIR_SERVICE" || REPAIR_OK=no
    else
        rm -f "$REPAIR_SERVICE" || REPAIR_OK=no
    fi
    if [ "$REPAIR_HAD_MODE" = yes ]; then
        cp -p "$REPAIR_TMP/mode" "$MEMORY_MODE_FILE" || REPAIR_OK=no
    else
        rm -f "$MEMORY_MODE_FILE" || REPAIR_OK=no
    fi
    if [ "$INIT" = systemd ]; then systemctl daemon-reload || REPAIR_OK=no; fi
    if [ "$REPAIR_RUNNING" = yes ] && [ "$REPAIR_OK" = yes ]; then
        service_action start || REPAIR_OK=no
    fi
    if [ "$REPAIR_OK" = yes ]; then
        echo '已恢复原配置及此前运行状态；本次操作失败。' >&2
        rm -rf "$REPAIR_TMP"
    else
        echo "恢复未完全成功，备份保留在：$REPAIR_TMP" >&2
    fi
    return 1
}

diagnose() {
    printf '软件版本：%s\n配置模式：%s\n' "$(get_version)" "$(memory_status)"
    service_status || true
    echo '--- 系统内存 ---'
    free -m || true
    echo '--- 可见内存上限（含容器配额）---'
    (memory_detect && printf '%s MiB\n' "$((MEMORY_KB / 1024))") || true
    echo '--- 运行进程（仅显示内存策略环境变量，不输出其他凭据）---'
    DIAG_FOUND=no
    for DIAG_PROC in /proc/[0-9]*; do
        [ -r "$DIAG_PROC/comm" ] || continue
        IFS= read -r DIAG_COMM < "$DIAG_PROC/comm" || continue
        [ "$DIAG_COMM" = "$SERVICE" ] || continue
        DIAG_FOUND=yes
        printf 'PID：%s\n' "${DIAG_PROC##*/}"
        awk '/^(VmRSS|VmHWM|Threads):/ {print}' "$DIAG_PROC/status" 2>/dev/null || true
        if [ -r "$DIAG_PROC/environ" ]; then
            DIAG_ENV=$(tr '\000' '\n' < "$DIAG_PROC/environ" | grep -E '^(GOMEMLIMIT|GOGC)=') || true
            if [ -n "$DIAG_ENV" ]; then printf '%s\n' "$DIAG_ENV"; else echo '进程未显式设置 GOMEMLIMIT/GOGC（使用运行时默认值）。'; fi
        else
            echo '无法读取进程内存策略。'
        fi
    done
    [ "$DIAG_FOUND" = yes ] || echo '未发现运行中的进程。'
    echo '--- 容器内存事件（累计值，不等于本次故障原因）---'
    DIAG_V2=$(awk -F: '$1=="0" {print $3; exit}' /proc/self/cgroup)
    DIAG_V1=$(awk -F: '$2 ~ /(^|,)memory(,|$)/ {print $3; exit}' /proc/self/cgroup)
    for DIAG_FILE in /sys/fs/cgroup/memory.events "/sys/fs/cgroup${DIAG_V2}/memory.events" /sys/fs/cgroup/memory/memory.failcnt "/sys/fs/cgroup/memory${DIAG_V1}/memory.failcnt"; do
        [ -r "$DIAG_FILE" ] || continue
        printf '%s\n' "$DIAG_FILE"
        cat "$DIAG_FILE" || true
    done
    echo '诊断完成。未输出 Token 或完整进程环境。'
}

case "${1:-menu}" in
    install) do_install "${2:-}" ;;
    update) do_update ;;
    repair-service|mode)
        if [ "$1" = mode ]; then
            MEMORY_MODE_REQUEST=${2:-}
            [ -n "$MEMORY_MODE_REQUEST" ] || { echo "用法：$0 mode normal|low-memory" >&2; exit 2; }
        fi
        memory_select || exit 1
        [ -x "$BIN" ] && [ -s "$TOKEN_FILE" ] || { warn '请先安装 cloudflared 并配置 Token'; exit 1; }
        service_reconfigure
        ;;
    rollback) do_rollback ;;
    diagnose) diagnose ;;
    status) printf '版本：%s\n' "$(get_version)"; service_status ;;
    restart|start|stop) service_action "$1" ;;
    uninstall) do_uninstall ;;
    menu)
        while :; do
            printf '\n========================================\n cloudflared 管理菜单（%s / %s）\n 当前版本：%s\n 当前模式：%s\n========================================\n' "$DISTRO" "$INIT" "$(get_version)" "$(memory_status)"
            printf ' 1) 安装（新系统）\n 2) 更新到最新版\n 3) 回退到备份版本\n 4) 查看状态\n 5) 重启服务\n 6) 停止服务\n 7) 卸载\n 8) 切换小内存模式\n 9) 切换普通模式\n d) 诊断状态\n 0) 退出\n请输入序号 (0-9/d): '
            IFS= read -r CHOICE || exit 0
            CHOICE=$(printf '%s' "$CHOICE" | tr -d '[:space:]')
            case "$CHOICE" in
                1) do_install "" || true ;;
                2) do_update || true ;;
                3) do_rollback || true ;;
                4) printf '版本：%s\n' "$(get_version)"; service_status || true ;;
                5) service_action restart || true ;;
                6) service_action stop || true ;;
                7) do_uninstall ;;
                8) sh "$0" mode low-memory || true ;;
                9) sh "$0" mode normal || true ;;
                d|D) diagnose ;;
                0) exit 0 ;;
                *) warn '无效选择' ;;
            esac
        done
        ;;
    *) echo "用法：$0 [install [TOKEN]|update|repair-service|mode normal/low-memory|rollback|status|start|restart|stop|uninstall|diagnose]"; exit 2 ;;
esac
