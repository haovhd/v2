#!/bin/sh
# sing-box 管理脚本：Debian/Ubuntu (systemd) 与 Alpine (OpenRC)
# 配置：/root/sing-box/config.json
# 用法：sudo sh install-sing-box.sh [install|update|repair-service|mode normal/low-memory|check|start|stop|restart|status|diagnose]
set -eu

BIN=/usr/local/bin/sing-box
BASE=/root/sing-box
CONFIG=$BASE/config.json
SERVICE=sing-box
UNIT=/etc/systemd/system/sing-box.service
OPENRC=/etc/init.d/sing-box

fail() { echo "ERROR: $*" >&2; return 1; }

[ "$(uname -s)" = Linux ] || { echo 'ERROR: 仅支持 Linux。' >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || { echo 'ERROR: 请以 root 运行。' >&2; exit 1; }

CPU=$(uname -m)
case "$CPU" in
    x86_64|amd64) CORE=amd64 ;;
    aarch64|arm64) CORE=arm64 ;;
    armv7l|armv7|armhf) CORE=armv7 ;;
    armv6l) CORE=armv6 ;;
    i386|i486|i586|i686|x86) CORE=386 ;;
    riscv64) CORE=riscv64 ;;
    *) echo "ERROR: 不支持的 CPU 架构：$CPU" >&2; exit 1 ;;
esac

if [ -f /etc/alpine-release ]; then
    DISTRO=Alpine
    ASSET="linux-${CORE}-musl"
    INIT=openrc
elif [ -f /etc/debian_version ] || { [ -r /etc/os-release ] && grep -qE '^ID=(ubuntu|debian)$' /etc/os-release; }; then
    DISTRO=Debian/Ubuntu
    ASSET="linux-${CORE}"
    INIT=systemd
else
    echo 'ERROR: 仅支持 Alpine、Debian 或 Ubuntu。' >&2; exit 1
fi

if [ "$INIT" = systemd ] && ! command -v systemctl >/dev/null 2>&1; then
    echo 'ERROR: 未检测到 systemctl；当前环境可能不是 systemd 系统。' >&2; exit 1
fi
if [ "$INIT" = openrc ] && ! command -v rc-service >/dev/null 2>&1; then
    echo 'ERROR: 未检测到 OpenRC（rc-service）。' >&2; exit 1
fi

install_deps() {
    if [ "$DISTRO" = Alpine ]; then
        command -v apk >/dev/null 2>&1 || { echo 'ERROR: 缺少 apk。' >&2; return 1; }
        apk add --no-cache wget tar ca-certificates || return 1
    else
        command -v apt-get >/dev/null 2>&1 || { echo 'ERROR: 缺少 apt-get。' >&2; return 1; }
        export DEBIAN_FRONTEND=noninteractive
        apt-get update || return 1
        apt-get install -y --no-install-recommends wget tar ca-certificates || return 1
    fi
}

latest_tag() {
    # 精确匹配 JSON 的 tag_name 键；避免把同对象的 url 字段误当成版本标签。
    wget -qO- --timeout=30 https://api.github.com/repos/SagerNet/sing-box/releases/latest \
        | awk -F '"' '$2 == "tag_name" {print $4; exit}'
}

validate_release_tag() {
    case "$1" in
        v[0-9]*.[0-9]*.[0-9]*)
            case "$1" in *[!v0123456789.+-]*) return 1 ;; esac
            ;;
        *) return 1 ;;
    esac
}

version_from_output() {
    printf '%s\n' "$1" | awk '
      { for (i=1; i<=NF; i++) if ($i ~ /^v?[0-9]+\.[0-9]+\.[0-9]+([.-].*)?$/) { sub(/^v/, "", $i); sub(/[-+].*$/, "", $i); print $i; exit } }
    '
}

installed_version() {
    if [ -x "$BIN" ]; then
        RAW=$("$BIN" version 2>/dev/null | sed -n '1p' || true)
        VER=$(version_from_output "$RAW")
        [ -n "$VER" ] && printf '%s\n' "$VER" || printf '未知（%s）\n' "$RAW"
    else
        printf '未安装\n'
    fi
}

version_compare() {
    # 0 相同，1 本地较新，2 目标较新；仅比较主/次/修订版本号。
    _a=$1 _b=$2 _old_ifs=$IFS
    IFS=.
    set -- $_a; _a1=${1:-0}; _a2=${2:-0}; _a3=${3:-0}
    set -- $_b; _b1=${1:-0}; _b2=${2:-0}; _b3=${3:-0}
    IFS=$_old_ifs
    for _pair in "$_a1:$_b1" "$_a2:$_b2" "$_a3:$_b3"; do
        _x=${_pair%%:*}; _y=${_pair#*:}
        _x=$(printf '%s' "$_x" | sed 's/^0*//'); _x=${_x:-0}
        _y=$(printf '%s' "$_y" | sed 's/^0*//'); _y=${_y:-0}
        [ "$_x" = "$_y" ] && continue
        [ "${#_x}" -lt "${#_y}" ] && return 2
        [ "${#_x}" -gt "${#_y}" ] && return 1
        [ "$_x" -lt "$_y" ] && return 2 || return 1
    done
    return 0
}

check_update() {
    TAG=$(latest_tag) || { echo 'ERROR: 获取 GitHub 最新版本失败。' >&2; return 1; }
    validate_release_tag "$TAG" || { echo "ERROR: GitHub API 返回了无效版本标签：$TAG" >&2; return 1; }
    LATEST=${TAG#v}
    CURRENT=$(installed_version)
    echo "当前版本：$CURRENT"
    echo "最新版本：$LATEST"
    [ "$CURRENT" != '未安装' ] || { echo '尚未安装 sing-box。'; return 2; }
    CURRENT_NUM=$(version_from_output "$CURRENT")
    [ -n "$CURRENT_NUM" ] || { echo 'ERROR: 无法解析本机版本。' >&2; return 1; }
    if version_compare "$CURRENT_NUM" "$LATEST"; then CMP=0; else CMP=$?; fi
    case "$CMP" in
        0) echo '已是最新版，无需更新。' ;;
        1) echo '本机版本高于 GitHub 最新稳定版；为避免降级，跳过更新。' ;;
        2) echo "发现新版：$CURRENT_NUM -> $LATEST。" ;;
    esac
    return 0
}

# 模式文件仅保存 normal / low-memory；不读取为 shell 代码。
MEMORY_MODE_FILE=/etc/sing-box.memory-mode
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
        low-memory) MEMORY_LIMIT=40MiB; MEMORY_GOGC=50 ;;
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
    if [ "$INIT" = systemd ]; then MEMORY_SERVICE_FILE="$UNIT"; else MEMORY_SERVICE_FILE="$OPENRC"; fi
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

setup_service() {
    memory_select || return 1
    mkdir -p "$BASE/log" || return 1
    if [ "$INIT" = systemd ]; then
        cat > "$UNIT" <<'UNIT_CONTENT'
[Unit]
Description=sing-box service
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/sing-box run -c /root/sing-box/config.json
Restart=always
RestartSec=5s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
UNIT_CONTENT
        memory_apply "$UNIT" || return 1
        chmod 644 "$UNIT" || return 1
        systemctl daemon-reload || return 1
        systemctl enable "$SERVICE" || return 1
    else
        cat > "$OPENRC" <<'OPENRC_CONTENT'
#!/sbin/openrc-run
description="sing-box service"
command="/usr/local/bin/sing-box"
command_args="run -c /root/sing-box/config.json"
# 前台运行，由 OpenRC 监护；退出后间隔 5 秒重新启动。
supervisor="supervise-daemon"
respawn_delay=5
respawn_max=0
pidfile="/run/${RC_SVCNAME}.pid"
output_log="/root/sing-box/log/sing-box.log"
error_log="/root/sing-box/log/sing-box.log"

depend() {
    need net
}
OPENRC_CONTENT
        memory_apply "$OPENRC" || return 1
        chmod 755 "$OPENRC" || return 1
        rc-update add "$SERVICE" default || return 1
    fi
    echo "成功：服务配置完成（配置文件：$CONFIG）"
}

service_action() {
    ACTION=$1
    [ -x "$BIN" ] || { echo 'ERROR: sing-box 尚未安装。' >&2; return 1; }
    [ -s "$CONFIG" ] || { echo "ERROR: 配置文件不存在或为空：$CONFIG" >&2; return 1; }
    if [ "$INIT" = systemd ]; then
        systemctl "$ACTION" "$SERVICE" || { echo "ERROR: systemctl $ACTION 失败。" >&2; return 1; }
        sleep 1
        if [ "$ACTION" = stop ]; then
            systemctl is-active --quiet "$SERVICE" && { echo 'ERROR: 服务仍在运行。' >&2; return 1; }
        else
            systemctl is-active --quiet "$SERVICE" || { echo 'ERROR: 服务未能正常运行；查看 journalctl -u sing-box -n 30。' >&2; return 1; }
        fi
    else
        rc-service "$SERVICE" "$ACTION" || { echo "ERROR: rc-service $ACTION 失败。" >&2; return 1; }
        if [ "$ACTION" != stop ]; then
            rc-service "$SERVICE" status >/dev/null 2>&1 || { echo 'ERROR: 服务未能正常运行。' >&2; return 1; }
        fi
    fi
    echo "成功：sing-box 服务${ACTION}完成。"
}

service_status() {
    if [ "$INIT" = systemd ]; then
        systemctl status "$SERVICE" --no-pager
    else
        rc-service "$SERVICE" status
    fi
}

install_or_update() {
    MODE=$1
    if [ "$MODE" = install ]; then
        memory_install_prompt || return 1
    fi
    install_deps || { echo 'ERROR: 依赖安装失败。' >&2; return 1; }
    mkdir -p "$BASE/log" || return 1
    touch "$BASE/cache.db" "$BASE/log/sing-box.log" || return 1
    chmod 600 "$BASE/cache.db" || return 1

    TAG=$(latest_tag) || { echo 'ERROR: 获取 GitHub 最新版本失败。' >&2; return 1; }
    [ -n "$TAG" ] || { echo 'ERROR: 获取 GitHub 最新版本失败。' >&2; return 1; }
    LATEST=${TAG#v}
    CURRENT=$(installed_version)
    CURRENT_NUM=$(version_from_output "$CURRENT")
    if [ "$MODE" = update ] && [ "$CURRENT" = '未安装' ]; then
        echo 'ERROR: 尚未安装；请先执行 install。' >&2; return 1
    fi
    if [ -n "$CURRENT_NUM" ]; then
        if version_compare "$CURRENT_NUM" "$LATEST"; then CMP=0; else CMP=$?; fi
        if [ "$CMP" -eq 0 ] || [ "$CMP" -eq 1 ]; then
            echo "保留当前版本（$CURRENT_NUM），无需下载。"
            if [ "$MODE" = install ]; then
                if [ -s "$CONFIG" ]; then
                    "$BIN" check -c "$CONFIG" || return 1
                    service_action stop || return 1
                    setup_service && service_action start || return 1
                else
                    setup_service || return 1
                    echo "请先创建配置：$CONFIG，再启动服务。"
                fi
            fi
            return 0
        fi
        echo "正在更新 sing-box：$CURRENT_NUM -> $LATEST"
    else
        echo "正在安装 sing-box $TAG..."
    fi

    TMP=$(mktemp -d) || { echo 'ERROR: 无法创建临时目录。' >&2; return 1; }
    trap 'rm -rf "$TMP"' 0
    trap 'exit 1' HUP INT TERM
    PKG="sing-box-${LATEST}-${ASSET}.tar.gz"
    URL="https://github.com/SagerNet/sing-box/releases/download/${TAG}/${PKG}"
    wget -q --timeout=300 -O "$TMP/$PKG" "$URL" || { echo "ERROR: 下载失败：$URL" >&2; return 1; }
    tar -tzf "$TMP/$PKG" >/dev/null 2>&1 || { echo 'ERROR: 下载文件不是有效的 tar.gz。' >&2; return 1; }
    tar -xzf "$TMP/$PKG" -C "$TMP" || { echo 'ERROR: 解压失败。' >&2; return 1; }
    NEWBIN="$TMP/sing-box-${LATEST}-${ASSET}/sing-box"
    [ -s "$NEWBIN" ] || { echo 'ERROR: 压缩包中未找到 sing-box。' >&2; return 1; }
    chmod 755 "$NEWBIN" || return 1
    NEW_RAW=$("$NEWBIN" version 2>/dev/null | sed -n '1p' || true)
    NEW_VERSION=$(version_from_output "$NEW_RAW")
    [ "$NEW_VERSION" = "$LATEST" ] || { echo "ERROR: 二进制版本校验不符（期望 $LATEST，实际 ${NEW_VERSION:-无法解析}）。" >&2; return 1; }

    # 在同一目录暂存后原子替换；更新前保存可回滚副本。
    STAGED="${BIN}.new.$$"
    BACKUP="${BIN}.bak"
    install -m 755 "$NEWBIN" "$STAGED" || { rm -f "$STAGED"; return 1; }
    if [ -x "$BIN" ]; then
        cp -p "$BIN" "$BACKUP" || { rm -f "$STAGED"; echo 'ERROR: 备份旧二进制失败。' >&2; return 1; }
    fi
    mv -f "$STAGED" "$BIN" || { rm -f "$STAGED"; echo 'ERROR: 替换二进制失败。' >&2; return 1; }

    if [ -f "$CONFIG" ]; then
        WAS_RUNNING=no
        if service_status >/dev/null 2>&1; then
            WAS_RUNNING=yes
            # 必须用旧服务定义停止，再切换到新的进程监护方式。
            service_action stop || return 1
        fi
        setup_service || { echo 'ERROR: 服务配置失败；新二进制已安装，请检查服务配置。' >&2; return 1; }
        if [ "$INIT" = systemd ] && [ "$WAS_RUNNING" = yes ]; then
            service_action restart || {
                echo '服务重启失败，恢复旧版二进制。' >&2
                [ ! -s "$BACKUP" ] || cp -p "$BACKUP" "$BIN"
                systemctl restart "$SERVICE" >/dev/null 2>&1 || true
                return 1
            }
        elif [ "$INIT" = openrc ] && [ "$WAS_RUNNING" = yes ]; then
            service_action restart || {
                echo '服务重启失败，恢复旧版二进制。' >&2
                [ ! -s "$BACKUP" ] || cp -p "$BACKUP" "$BIN"
                rc-service "$SERVICE" restart >/dev/null 2>&1 || true
                return 1
            }
        fi
    else
        echo "提示：配置文件不存在：$CONFIG；已安装二进制，创建配置后再启动服务。"
        [ "$MODE" != install ] || setup_service
    fi
    echo "成功：当前版本 $(installed_version)"
}

service_reconfigure() {
    # 在停止前备份服务与模式；失败后恢复，并恢复此前运行状态。
    REPAIR_TMP=$(mktemp -d) || return 1
    if [ "$INIT" = systemd ]; then REPAIR_SERVICE=$UNIT; else REPAIR_SERVICE=$OPENRC; fi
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
    if setup_service && service_action start; then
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
    printf '软件版本：%s\n配置模式：%s\n' "$(installed_version)" "$(memory_status)"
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
    install) install_or_update install ;;
    update) install_or_update update ;;
    repair-service|mode)
        if [ "$1" = mode ]; then
            MEMORY_MODE_REQUEST=${2:-}
            [ -n "$MEMORY_MODE_REQUEST" ] || { echo "用法：$0 mode normal|low-memory" >&2; exit 2; }
        fi
        memory_select || exit 1
        [ -x "$BIN" ] && [ -s "$CONFIG" ] || { echo 'ERROR: 请先安装 sing-box 并准备配置。' >&2; exit 1; }
        "$BIN" check -c "$CONFIG" || exit 1
        service_reconfigure
        ;;
    check) install_deps && check_update ;;
    start|stop|restart) service_action "$1" ;;
    diagnose) diagnose ;;
    status) service_status ;;
    menu) ;;
    *) echo "用法：$0 [install|update|repair-service|mode normal/low-memory|check|start|stop|restart|status|diagnose]" >&2; exit 2 ;;
esac

[ "${1:-menu}" = menu ] || exit $?
while :; do
    printf '\n===============================================\n'
    printf '  sing-box 管理菜单（%s / %s）\n' "$DISTRO" "$CPU"
    printf '  当前版本：%s\n' "$(installed_version)"
    printf '  当前模式：%s\n' "$(memory_status)"
    printf '===============================================\n'
    printf '  1) 安装 sing-box 并配置服务\n  2) 检查新版\n  3) 更新 sing-box\n  4) 启动 sing-box\n  5) 停止 sing-box\n  6) 重启 sing-box\n  7) 查看服务状态\n  8) 切换小内存模式\n  9) 切换普通模式\n  d) 诊断状态\n  0) 退出\n请选择 [0-9/d]: '
    IFS= read -r choice || exit 0
    choice=$(printf '%s' "$choice" | tr -d '[:space:]')
    case "$choice" in
        1) install_or_update install || true ;;
        2) install_deps && check_update || true ;;
        3) install_or_update update || true ;;
        4) service_action start || true ;;
        5) service_action stop || true ;;
        6) service_action restart || true ;;
        7) service_status || true ;;
        8) sh "$0" mode low-memory || true ;;
        9) sh "$0" mode normal || true ;;
        d|D) diagnose ;;
        0) exit 0 ;;
        *) echo '无效选项。' ;;
    esac
done
/root/install-sing-box.sh
