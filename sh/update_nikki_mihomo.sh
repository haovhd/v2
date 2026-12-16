#!/bin/sh
# Nikki / OpenWrt Mihomo updater. Run as root: script [stable|alpha]
set -u

# Nikki and SSR Plus+ both resolve Mihomo to /usr/bin/mihomo on this device.
MIHOMO=/usr/bin/mihomo
BACKUP_DIR=/usr/bin/mihomo-backup
CHANNEL=stable
DOWNLOAD_ONLY=no

# Accept: script [stable|alpha] [--download-only], or script --download-only [stable|alpha].
for arg in "$@"; do
    case "$arg" in
        stable|alpha) CHANNEL=$arg ;;
        --download-only) DOWNLOAD_ONLY=yes ;;
        *) printf '用法：%s [stable|alpha] [--download-only]\n' "$0" >&2; exit 1 ;;
    esac
done
RETRIES=5
API_STABLE=https://api.github.com/repos/MetaCubeX/mihomo/releases/latest
API_ALPHA=https://api.github.com/repos/MetaCubeX/mihomo/releases/tags/Prerelease-Alpha
TMP=
LOCK_DIR=/var/lock/update_nikki_mihomo.lock
LOCK_HELD=no

log() { printf '\n[NIKKI-MIHOMO] %s\n' "$*"; }
die() { printf '\n[ FAIL ] %s\n' "$*" >&2; exit 1; }
cleanup() {
    [ -z "$TMP" ] || [ ! -d "$TMP" ] || rm -rf "$TMP"
    if [ "$LOCK_HELD" = yes ]; then rmdir "$LOCK_DIR" 2>/dev/null || :; fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

[ "$(id -u)" = 0 ] || die '请以 root 运行。'
for c in curl gzip sha256sum awk uname cp mv chmod mkdir date sleep jsonfilter grep head mktemp wc ls rm rmdir service pidof; do
    command -v "$c" >/dev/null 2>&1 || die "缺少命令：$c"
done
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    die "另一个 Mihomo 更新进程正在运行（锁：$LOCK_DIR）。若确认没有更新进程，可删除这个空锁目录后重试。"
fi
LOCK_HELD=yes
case "$CHANNEL" in
    stable) API=$API_STABLE; CHANNEL_NAME=Stable ;;
    alpha) API=$API_ALPHA; CHANNEL_NAME=Alpha ;;
    *) die '用法：脚本 [stable|alpha]' ;;
esac
[ -f "$MIHOMO" ] || die "Mihomo 文件不存在：$MIHOMO"
[ -x "$MIHOMO" ] || die "Mihomo 不可执行：$MIHOMO"
case "$(uname -m)" in
    # Use the baseline-compatible x86-64 build; regular amd64 releases require x86-64-v3.
    x86_64|amd64) ARCH=amd64-compatible ;;
    aarch64|arm64) ARCH=arm64 ;;
    armv7l|armv7) ARCH=armv7 ;;
    armv6l|armv6) ARCH=armv6 ;;
    armv5*) ARCH=armv5 ;;
    mipsel|mipsel_24kc) ARCH=mipsle ;;
    mips|mips_24kc) ARCH=mips ;;
    *) die "不支持的架构：$(uname -m)" ;;
esac

TMP="$(mktemp -d /tmp/mihomo-update.XXXXXX 2>/dev/null)" || die '无法创建临时目录。'
JSON=$TMP/release.json

# API JSON is retried from scratch; asset downloads resume partial files.
fetch_api() {
    url=$1 out=$2 n=1
    while [ "$n" -le "$RETRIES" ]; do
        rm -f "$out"
        printf '  请求尝试 %s/%s\n' "$n" "$RETRIES"
        if curl -fL --show-error --progress-bar --connect-timeout 20 --max-time 300 -o "$out" "$url" && [ -s "$out" ]; then
            printf '\n[  OK  ] 下载完成：%s（%s 字节）\n' "${out##*/}" "$(wc -c < "$out" | awk '{print $1}')"
            return 0
        fi
        rm -f "$out"
        n=$((n + 1)); [ "$n" -le "$RETRIES" ] && sleep 2
    done
    return 1
}

fetch_asset() {
    url=$1 out=$2 n=1
    while [ "$n" -le "$RETRIES" ]; do
        printf '  请求尝试 %s/%s；保留已有文件并续传\n' "$n" "$RETRIES"
        if curl -fL --show-error --progress-bar --connect-timeout 20 --max-time 900 --retry 2 --retry-all-errors -C - -o "$out" "$url" && [ -s "$out" ]; then
            printf '\n[  OK  ] 下载完成：%s（%s 字节）\n' "${out##*/}" "$(wc -c < "$out" | awk '{print $1}')"
            return 0
        fi
        n=$((n + 1)); [ "$n" -le "$RETRIES" ] && sleep 3
    done
    return 1
}

log "获取 $CHANNEL_NAME Release 信息"
fetch_api "$API" "$JSON" || die 'GitHub API 请求失败；请检查 curl 输出、DNS 和网络连接。'
VERSION=$(jsonfilter -i "$JSON" -e '@.tag_name' 2>/dev/null)
[ -n "$VERSION" ] || die 'API 响应中没有 tag_name。'
CURRENT=$($MIHOMO -v 2>/dev/null | awk 'NR==1 {print; exit}')
CURRENT_TAG=$(printf '%s\n' "$CURRENT" | grep -o 'v[0-9][0-9.]*' | head -n 1)
log "当前：${CURRENT:-未知}；远程：$VERSION"
if [ "$CURRENT_TAG" = "$VERSION" ] && [ "$DOWNLOAD_ONLY" != yes ]; then log '已经是此频道的最新版本。'; exit 0; fi
if [ "$CURRENT_TAG" = "$VERSION" ] && [ "$DOWNLOAD_ONLY" = yes ]; then
    log '当前已是最新版；download-only 将仍然下载并验证该版本。'
fi

ASSET="mihomo-linux-$ARCH-$VERSION.gz"
URL= DIGEST= i=0
while :; do
    NAME=$(jsonfilter -i "$JSON" -e "@.assets[$i].name" 2>/dev/null)
    [ -n "$NAME" ] || break
    if [ "$NAME" = "$ASSET" ]; then
        URL=$(jsonfilter -i "$JSON" -e "@.assets[$i].browser_download_url" 2>/dev/null)
        DIGEST=$(jsonfilter -i "$JSON" -e "@.assets[$i].digest" 2>/dev/null)
        break
    fi
    i=$((i + 1))
done
[ -n "$URL" ] || die "Release 中未找到资产：$ASSET（设备架构 $ARCH）"
GZ=$TMP/$ASSET
log "下载 $ASSET"
fetch_asset "$URL" "$GZ" || die '资产下载未完成；已保留临时部分文件仅供本次重试，尚未停止 Nikki 或替换 Mihomo。'

case "$DIGEST" in
    sha256:*)
        EXPECTED=${DIGEST#sha256:}
        ACTUAL=$(sha256sum "$GZ" | awk '{print $1}')
        [ "$ACTUAL" = "$EXPECTED" ] || die 'SHA256 校验失败。'
        log '官方 SHA256 校验通过。'
        ;;
    *) die 'Release API 未提供官方 SHA256 digest，拒绝安装未校验文件。' ;;
esac
NEW=$TMP/mihomo
gzip -dc "$GZ" > "$NEW" || die 'gzip 解压失败。'
[ -s "$NEW" ] || die '解压文件为空。'
chmod 755 "$NEW"
NEW_VERSION=$("$NEW" -v 2>&1) || {
    printf '%s\n' "$NEW_VERSION" >&2
    die '下载的 Mihomo 无法执行；上方为系统返回的具体错误。'
}
log "新版本：$(printf '%s\n' "$NEW_VERSION" | awk 'NR==1 {print; exit}')"

if [ "$DOWNLOAD_ONLY" = yes ]; then
    log 'download-only 验证完成；未备份、未停止 Nikki、未替换 Mihomo。'
    exit 0
fi

mkdir -p "$BACKUP_DIR" || die '无法创建备份目录。'
STAMP=$(date '+%Y%m%d-%H%M%S')
BACKUP=$BACKUP_DIR/mihomo-$STAMP
cp -p "$MIHOMO" "$BACKUP" || die '备份当前 Mihomo 失败。'
chmod 755 "$BACKUP" || die '无法设置备份权限。'
log "当前内核已备份：$BACKUP"

NIKKI_WAS_RUNNING=no
if pidof mihomo >/dev/null 2>&1 || [ -f /tmp/run/nikki/started.flag ]; then
    NIKKI_WAS_RUNNING=yes
fi
log "升级前 Nikki 状态：$([ "$NIKKI_WAS_RUNNING" = yes ] && printf '运行中' || printf '已停止')"

if [ "$NIKKI_WAS_RUNNING" = yes ]; then
    log '停止 Nikki'
    service nikki stop >/dev/null 2>&1 || die '停止 Nikki 失败；未修改 Mihomo。'
fi
STAGED=${MIHOMO}.new
if ! cp "$NEW" "$STAGED" || ! chmod 755 "$STAGED" || ! "$STAGED" -v >/dev/null 2>&1; then
    rm -f "$STAGED"
    if [ "$NIKKI_WAS_RUNNING" = yes ]; then service nikki start >/dev/null 2>&1 || :; fi
    die '暂存或测试新 Mihomo 失败；旧版本未替换。'
fi
if ! mv -f "$STAGED" "$MIHOMO"; then
    rm -f "$STAGED"
    if [ "$NIKKI_WAS_RUNNING" = yes ]; then service nikki start >/dev/null 2>&1 || :; fi
    die '替换 Mihomo 失败；旧版本未替换。'
fi

rollback() {
    log '升级验证失败，恢复备份'
    if [ "$NIKKI_WAS_RUNNING" = yes ]; then service nikki stop >/dev/null 2>&1 || :; fi
    if ! cp -p "$BACKUP" "$MIHOMO" || ! "$MIHOMO" -v >/dev/null 2>&1; then
        die "严重：旧内核恢复失败或无法执行，请手动恢复备份：$BACKUP"
    fi
    if [ "$NIKKI_WAS_RUNNING" = yes ]; then
        if ! service nikki start >/dev/null 2>&1; then
            die "旧内核已恢复，但 Nikki 重启失败；请检查服务。备份：$BACKUP"
        fi
        sleep 5
        if ! pidof mihomo >/dev/null 2>&1; then
            die "旧内核已恢复，但 Mihomo 进程未运行；请检查 Nikki。备份：$BACKUP"
        fi
        die '升级验证失败；旧 Mihomo 已恢复，Nikki 也已恢复运行。'
    fi
    die '新 Mihomo 文件验证失败；旧版本已恢复，Nikki 按升级前状态保持停止。'
}
if [ "$NIKKI_WAS_RUNNING" = yes ]; then
    service nikki start >/dev/null 2>&1 || rollback
    sleep 5
    pidof mihomo >/dev/null 2>&1 || rollback
else
    "$MIHOMO" -v >/dev/null 2>&1 || rollback
    log '升级前 Nikki 已停止；新内核已验证，Nikki 保持停止。'
fi

# Keep the two newest timestamped backups; glob order is oldest first.
set -- "$BACKUP_DIR"/mihomo-*
if [ -f "$1" ]; then
    while [ "$#" -gt 2 ]; do
        rm -f "$1" || die "无法清理旧备份：$1"
        shift
    done
fi
log "升级成功：$($MIHOMO -v 2>/dev/null | awk 'NR==1 {print; exit}')"
if [ "$NIKKI_WAS_RUNNING" = yes ]; then
    log 'Nikki 已恢复运行。'
else
    log 'Nikki 升级前已停止，当前保持停止。'
fi
log "备份：$BACKUP"
