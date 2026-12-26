#!/bin/bash
# KimiUsage 就地更新：下载并验证 Release，暂存成功后换包；启动失败恢复旧版本。
set -euo pipefail

REPO="JUNX7764/kimi-usage-menubar"
API_URL="https://api.github.com/repos/${REPO}/releases?per_page=20"
APP_NAME="KimiUsage.app"
EXECUTABLE="KimiUsage"
LABEL="com.local.kimi-usage"
MYUID="$(id -u)"
AGENT_PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"

TMP=""
WORK=""
BACKUP=""
INSTALLED=""
AGENT_PREF=0   # 偏好：plist 存在且指向本副本（启动/回滚阶段按它 bootstrap）
JOB_LOADED=0   # 加载态：launchd job 的 program 是本副本（停旧阶段按它 bootout）
BOOTSTRAPPED=0 # 本轮成功加载过的 job；启动失败时可与进程存活状态不同
STOPPED=0
SUCCESS=0
NEW_VERSION=""
[ "$#" -eq 2 ] || { echo "!! 需要目标版本和当前应用路径"; exit 1; }
TARGET_TAG="$1"
INSTALLED="$2"
[[ "$TARGET_TAG" =~ ^v?[0-9]+(\.[0-9]+)+$ ]] || { echo "!! 目标版本无效"; exit 1; }
[[ "$(basename "$INSTALLED")" = "$APP_NAME" && -d "$(dirname "$INSTALLED")" && ! -L "$INSTALLED" ]] ||
    { echo "!! 应用路径无效，请确认应用名为 ${APP_NAME} 且不是替身"; exit 1; }
INSTALL_DIR="$(cd "$(dirname "$INSTALLED")" && pwd -P)"
INSTALLED="$INSTALL_DIR/$APP_NAME"
# 换包两步 mv 之间被 SIGKILL/断电的自愈标记：应用目录缺失时从这里找回暂存的旧包
PENDING_MARK="$INSTALL_DIR/.${APP_NAME}.update-pending"

valid_bundle() {
    local bundle="$1" plist="$1/Contents/Info.plist"
    [ -d "$bundle" ] && [ ! -L "$bundle" ] && [ -x "$bundle/Contents/MacOS/$EXECUTABLE" ] &&
        [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist" 2>/dev/null)" = "$LABEL" ] &&
        [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$plist" 2>/dev/null)" = "$EXECUTABLE" ]
}

# 复制兜底也先在同一文件系统内完成。复制失败不能在正式位置留下半个 .app。
restore_backup() {
    local backup="$1" copy_dir attempt
    for attempt in 1 2 3; do
        [ ! -e "$INSTALLED" ] && [ ! -L "$INSTALLED" ] || return 1
        if mv "$backup" "$INSTALLED" 2>/dev/null; then return 0; fi
        if [ "$attempt" != 3 ]; then sleep 0.2; fi
    done
    copy_dir="$(mktemp -d "$INSTALL_DIR/.${APP_NAME}.restore.XXXXXX")" || return 1
    if cp -R "$backup" "$copy_dir/$APP_NAME" 2>/dev/null &&
       valid_bundle "$copy_dir/$APP_NAME" && [ ! -e "$INSTALLED" ] && [ ! -L "$INSTALLED" ] &&
       mv "$copy_dir/$APP_NAME" "$INSTALLED" 2>/dev/null; then
        rmdir "$copy_dir" 2>/dev/null || true
        echo "!! 已改用复制恢复，原备份保留在：$backup"
        return 0
    fi
    rmdir "$copy_dir" 2>/dev/null || true
    return 1
}

heal_interrupted_update() {
    [ -f "$PENDING_MARK" ] || return 0
    local work
    if valid_bundle "$INSTALLED"; then
        rm -f "$PENDING_MARK" || return 1
        return 0
    fi
    work="$(head -n 1 "$PENDING_MARK" 2>/dev/null || true)"
    local old="${work}/old/${APP_NAME}"
    # 标记只能指向本应用旁的暂存目录。遇到异常路径或损坏备份时保留标记，允许重试。
    if [[ "$work" = "$INSTALL_DIR/.${APP_NAME}.update."* && "${work##*.}" =~ ^[a-zA-Z0-9]+$ &&
          "${work%/*}" = "$INSTALL_DIR" && ! -L "$work" && ! -L "$work/old" ]] && valid_bundle "$old"; then
        echo "==> 检测到上次更新中断（应用目录缺失），从暂存目录恢复旧版本"
        if restore_backup "$old"; then
            rm -f "$PENDING_MARK" || return 1
            rmdir "$work/old" "$work/new" "$work" 2>/dev/null || true
            echo "✅ 已恢复旧版本：${INSTALLED}"
            return 0
        fi
    fi
    echo "!! 上次更新中断且无法自动恢复（备份暂存目录：${work:-未知}）"
    return 1
}
if ! heal_interrupted_update; then
    exit 1
fi

valid_bundle "$INSTALLED" || { echo "!! 当前应用路径或标识无效"; exit 1; }
BINARY="${INSTALLED}/Contents/MacOS/${EXECUTABLE}"
# 从下载目录直接运行的应用会被 Gatekeeper 挂载到只读的 App Translocation 位置，
# 暂存与换包必然失败；在联网下载前就给出可操作的指引。
case "$INSTALLED" in
    *"/AppTranslocation/"*) echo "!! ${APP_NAME} 正在从临时位置运行（App Translocation），无法原地更新。请退出应用，把它拖入「应用程序」文件夹后重新打开再更新"; exit 1 ;;
esac

# 仅匹配实际可执行路径；遇到同名的其他副本时中止，绝不按名称杀进程。
processes() { ps -axo pid=,comm=; }
target_pids() {
    while read -r pid command; do
        case "$command" in "$BINARY") echo "$pid";; esac
    done < <(processes)
}
other_copy_running() {
    while read -r pid command; do
        case "$command" in
          "$BINARY") ;;
          *"/${EXECUTABLE}") return 0;;
        esac
    done < <(processes)
    return 1
}
stop_target() {
    local pid
    while read -r pid; do [ -z "$pid" ] || kill "$pid" 2>/dev/null || true; done < <(target_pids)
}
version_newer() {
    /usr/bin/osascript -l JavaScript - "$1" "$2" <<'JXA'
function run(a) {
  function parts(s) { let m = /^v?(\d+(?:\.\d+)+)(?:-.+)?$/.exec(s); return m ? m[1].split('.').map(Number) : null; }
  let n = parts(a[0]), o = parts(a[1]); if (!n || !o) return 'no';
  for (let i = 0; i < Math.max(n.length, o.length); i++) {
    let x = n[i] || 0, y = o[i] || 0; if (x !== y) return x > y ? 'yes' : 'no';
  }
  return 'no';
}
JXA
}

loaded_program() {
    local info
    info="$(launchctl print "gui/${MYUID}/${LABEL}" 2>/dev/null)" || return 1
    awk '/^[[:space:]]*program = / { sub(/^[[:space:]]*program = /, ""); print; exit }' <<< "$info"
}

# 偏好与加载态解耦：
# - JOB_LOADED（加载态）：print 成功且 program 是本副本 → 停旧阶段按它 bootout；program
#   不是本副本仍中止（安全校验保留）。
# - AGENT_PREF（偏好）：plist 存在且 ProgramArguments 指向本副本 → 启动/回滚阶段按它
#   bootstrap 保活。plist 缺失或指向别处时视为 OFF：不中止、不 bootstrap、不动别人的
#   plist；「job 已加载但 plist 缺失」不再永久阻断更新（App 侧开关 bootout 后遗留的
#   中间态可正常推进，回滚后按偏好重新 bootstrap 旧版保活）。
inspect_launch_agent() {
    JOB_LOADED=0
    AGENT_PREF=0
    if LOADED_BINARY="$(loaded_program)"; then
        [ "$LOADED_BINARY" = "$BINARY" ] || { echo "!! 已加载的 LaunchAgent 指向另一副本或无法确认，已中止"; exit 1; }
        JOB_LOADED=1
    fi
    if [ -f "$AGENT_PLIST" ]; then
        AGENT_BINARY="$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$AGENT_PLIST" 2>/dev/null || true)"
        if [ "$AGENT_BINARY" = "$BINARY" ]; then
            AGENT_PREF=1
        fi
    fi
}

# 联网前快速失败校验：在创建临时目录与下载 Release 之前拦截版本不可比较、降级、多副本冲突与 LaunchAgent 指向异常。
OLD_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CUBuildVersion' "${INSTALLED}/Contents/Info.plist")" || { echo "!! 当前应用缺少构建版本"; exit 1; }
# 非 tag 构建（git describe 失败产物 unknown / 短 hash）无法比较版本，报错要可操作而不是误导
[[ "$OLD_VERSION" =~ ^v?[0-9]+(\.[0-9]+)+(-.+)?$ ]] || { echo "!! 当前应用版本号不可比较（非 tag 构建：${OLD_VERSION}），请重新安装 Release 后再更新"; exit 1; }
[ "$(version_newer "$TARGET_TAG" "$OLD_VERSION")" = yes ] || { echo "!! 目标版本必须高于当前应用"; exit 1; }
if other_copy_running; then
    echo "!! 检测到另一应用副本正在运行，已中止"
    exit 1
fi
inspect_launch_agent

TMP="$(mktemp -d)" || { echo "!! 无法创建下载临时目录，已中止"; exit 1; }

start_and_wait() {
    if [ "$AGENT_PREF" = 1 ]; then
        if launchctl bootstrap "gui/${MYUID}" "$AGENT_PLIST"; then
            BOOTSTRAPPED=1
        else
            echo "!! LaunchAgent 加载失败，尝试直接启动应用"
            open -n "$INSTALLED" || { echo "!! 应用启动命令失败"; return 1; }
        fi
    else
        open -n "$INSTALLED" || { echo "!! 应用启动命令失败"; return 1; }
    fi
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        if [ -n "$(target_pids)" ]; then
            sleep 1
            if [ -n "$(target_pids)" ]; then
                return 0
            fi
        fi
        sleep 1
    done
    echo "!! ${EXECUTABLE} 启动后未稳定驻留"
    return 1
}

rollback() {
    echo "==> 更新失败，恢复旧版本"
    set +e
    # 停旧时可能尚无 job。只卸载本轮成功加载、且当前仍指向本副本的服务。
    if [ "$BOOTSTRAPPED" = 1 ] && [ "$(loaded_program)" = "$BINARY" ]; then
        launchctl bootout "gui/${MYUID}/${LABEL}" >/dev/null 2>&1
    fi
    # 停旧超时时旧包仍在运行，避免再 open -n 拉起第二个实例。
    if [ ! -d "$BACKUP" ] && [ -n "$(target_pids)" ]; then return 0; fi
    stop_target
    sleep 1
    if [ -d "$BACKUP" ]; then
        if [ -d "$INSTALLED" ]; then
            mv "$INSTALLED" "$WORK/failed.app" || { echo "!! 无法移开新版本，备份保留在：$BACKUP"; return 1; }
        fi
        if ! restore_backup "$BACKUP"; then
            echo "!! 旧包恢复失败，备份保留在：${BACKUP}"
            return 1
        fi
    fi
    start_and_wait
}

on_exit() {
    local rc=$?
    trap - EXIT
    if [ "$rc" -ne 0 ] && [ "$STOPPED" = 1 ] && [ "$SUCCESS" = 0 ]; then
        rollback || rc=$?
    fi
    rm -rf "$TMP"
    # 应用目录存在（含回滚成功）即清掉自愈标记；缺失时保留，供下次运行自愈
    if [ "$STOPPED" = 1 ] && valid_bundle "$INSTALLED"; then
        rm -f "$PENDING_MARK"
    fi
    if [ -n "$WORK" ]; then
        if [ -n "$BACKUP" ] && [ -e "$BACKUP" ]; then
            echo "!! 更新备份保留在：${BACKUP}"
        else
            rm -rf "$WORK"
        fi
    fi
    exit "$rc"
}
trap on_exit EXIT

echo "==> 1/5 查找并下载最新可安装 Release"
# 不假设 releases/latest 一定带附件：人工建 Release 或上传中断时会留下空 Release。
# 用 macOS 自带 JXA 解析 GitHub JSON，跳过 draft/prerelease 及 ZIP/SHA256 不完整的条目。
if ! curl -fsSL --retry 2 --retry-delay 2 --max-time 60 \
    -H 'Accept: application/vnd.github+json' -H 'User-Agent: KimiUsage-Updater' \
    -o "${TMP}/releases.json" "$API_URL"; then
    echo "!! Release 信息获取失败，请检查网络后重试"
    exit 1
fi
if ! SELECTION="$(/usr/bin/osascript -l JavaScript - "${TMP}/releases.json" "$EXECUTABLE" "$TARGET_TAG" <<'JXA'
function run(argv) {
    const text = $.NSString.stringWithContentsOfFileEncodingError(argv[0], $.NSUTF8StringEncoding, null);
    if (!text) { return ""; }
    const releases = JSON.parse(text.js);
    if (!Array.isArray(releases)) { return ""; }
    const zipName = argv[1] + ".zip";
    for (const release of releases) {
        if (release.tag_name !== argv[2] || release.draft || release.prerelease || !Array.isArray(release.assets)) { continue; }
        let zip = null;
        let checksum = null;
        for (const asset of release.assets) {
            if (asset.name === zipName) { zip = asset; }
            if (asset.name === zipName + ".sha256") { checksum = asset; }
        }
        if (zip && checksum && typeof release.tag_name === "string") {
            return [zip.browser_download_url, checksum.browser_download_url, release.tag_name].join("\t");
        }
    }
    return "";
}
JXA
)"; then
    echo "!! Release 信息解析失败，已中止"
    exit 1
fi
if [ -z "$SELECTION" ]; then
    echo "!! 没有找到 ZIP 和 SHA256 齐全的 Release，已中止"
    exit 1
fi
IFS=$'\t' read -r ZIP_URL SHA256_URL RELEASE_TAG <<< "$SELECTION"
case "$ZIP_URL" in
    "https://github.com/${REPO}/releases/download/${TARGET_TAG}/${EXECUTABLE}.zip") ;;
    *) echo "!! Release 返回了非预期的 ZIP 地址，已中止"; exit 1 ;;
esac
case "$SHA256_URL" in
    "https://github.com/${REPO}/releases/download/${TARGET_TAG}/${EXECUTABLE}.zip.sha256") ;;
    *) echo "!! Release 返回了非预期的 SHA256 地址，已中止"; exit 1 ;;
esac
echo "==> 下载 ${RELEASE_TAG}（${ZIP_URL}）"
DOWNLOAD_PROGRESS=--silent
if [ -n "${UPDATE_PROGRESS_FILE:-}" ]; then
    DOWNLOAD_PROGRESS=--progress-bar
fi
if ! curl -fL "$DOWNLOAD_PROGRESS" --retry 2 --retry-delay 2 --max-time 180 -o "${TMP}/KimiUsage.zip" "$ZIP_URL" 2>"${UPDATE_PROGRESS_FILE:-/dev/null}"; then
    echo "!! 发布包下载失败，请稍后重试"
    exit 1
fi

echo "==> 2/5 校验发布包"
# SHA256 校验：release.sh 随包上传 KimiUsage.zip.sha256，缺失或不匹配即中止
if ! curl -fsSL --retry 2 --retry-delay 2 --max-time 60 -o "${TMP}/KimiUsage.zip.sha256" "$SHA256_URL"; then
    echo "!! 校验文件下载失败（Release 缺少 SHA256 或网络异常），已中止"
    exit 1
fi
# 对固定 ZIP 计算摘要，与 release.sh 生成的单行清单逐字节比对。
if ! (cd "$TMP" && shasum -a 256 KimiUsage.zip | cmp -s - KimiUsage.zip.sha256); then
    echo "!! 发布包 SHA256 校验失败，已中止"
    exit 1
fi
if ! unzip -q -o "${TMP}/KimiUsage.zip" -d "$TMP"; then
    echo "!! 发布包解压失败，已中止"
    exit 1
fi
NEW_APP="${TMP}/${APP_NAME}"
NEW_BINARY="${NEW_APP}/Contents/MacOS/${EXECUTABLE}"
if ! valid_bundle "$NEW_APP"; then
    echo "!! 发布包内容异常（应用标识或可执行文件无效）"
    exit 1
fi
if ! NEW_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CUBuildVersion' "${NEW_APP}/Contents/Info.plist")"; then
    echo "!! 发布包缺少构建版本"
    exit 1
fi
[ "$NEW_VERSION" = "$TARGET_TAG" ] || { echo "!! 发布包构建版本与目标不符"; exit 1; }
[ "$(version_newer "$NEW_VERSION" "$OLD_VERSION")" = yes ] || { echo "!! 目标版本必须高于当前应用"; exit 1; }
if ! codesign --verify --deep --strict "$NEW_APP"; then
    echo "!! 新版本签名校验未通过，已中止"
    exit 1
fi
if ! "$NEW_BINARY" --self-test; then
    echo "!! 新版本离线自检未通过，已中止"
    exit 1
fi

# 下载耗时期间状态可能变化：进入暂存前再次复核多副本冲突与 LaunchAgent 状态。
if other_copy_running; then
    echo "!! 检测到另一应用副本正在运行，已中止"
    exit 1
fi
inspect_launch_agent

echo "==> 3/5 在安装位置旁暂存新版本"
WORK="$(mktemp -d "$(dirname "$INSTALLED")/.${APP_NAME}.update.XXXXXX")" || { echo "!! 无法在应用旁创建暂存目录（磁盘空间或位置权限不足），已中止"; exit 1; }
STAGE="${WORK}/new/${APP_NAME}"
BACKUP="${WORK}/old/${APP_NAME}"
mkdir -p "$(dirname "$STAGE")" "$(dirname "$BACKUP")"
if ! cp -R "$NEW_APP" "$STAGE"; then
    echo "!! 暂存新版本失败（磁盘空间或权限不足），已中止"
    exit 1
fi
if ! valid_bundle "$STAGE" ||
    [ "$(/usr/libexec/PlistBuddy -c 'Print :CUBuildVersion' "$STAGE/Contents/Info.plist")" != "$NEW_VERSION" ] ||
    ! codesign --verify --deep --strict "$STAGE"; then
    echo "!! 暂存后的新版本内容异常，已中止"
    exit 1
fi
if ! valid_bundle "$INSTALLED" ||
    [ "$(/usr/libexec/PlistBuddy -c 'Print :CUBuildVersion' "$INSTALLED/Contents/Info.plist")" != "$OLD_VERSION" ]; then
    echo "!! 下载期间当前应用已发生变化，已中止"
    exit 1
fi
inspect_launch_agent

echo "==> 4/5 停止 ${LABEL} 并切换版本"
if other_copy_running; then echo "!! 检测到另一应用副本正在运行，已中止"; exit 1; fi
if [ "$JOB_LOADED" = 1 ]; then
    launchctl bootout "gui/${MYUID}/${LABEL}"
fi
STOPPED=1
stop_target
for ((i=0; i<25; i++)); do
    [ -z "$(target_pids)" ] && break
    sleep 0.2
done
if [ -n "$(target_pids)" ]; then
    echo "!! 旧进程仍未退出，取消换包"
    exit 1
fi
# 换包前落自愈标记：两步 mv 之间进程被杀时，下次运行 update.sh 可从此找回旧包
printf '%s\n' "$WORK" > "${PENDING_MARK}.tmp.$$"
mv "${PENDING_MARK}.tmp.$$" "$PENDING_MARK"
mv "$INSTALLED" "$BACKUP"
if ! mv "$STAGE" "$INSTALLED"; then
    echo "!! 新版本移入安装位置失败，将恢复旧版本"
    exit 1
fi
if [ "$(/usr/libexec/PlistBuddy -c 'Print :CUBuildVersion' "${INSTALLED}/Contents/Info.plist")" != "$NEW_VERSION" ]; then
    echo "!! 安装后的版本校验失败"
    exit 1
fi

echo "==> 5/5 启动并检查新版本"
start_and_wait
rm -f "$PENDING_MARK"
rm -rf "$BACKUP"
BACKUP=""
rm -rf "$WORK"
WORK=""
SUCCESS=1
echo "✅ 更新完成：${INSTALLED}（版本 ${NEW_VERSION}）"
