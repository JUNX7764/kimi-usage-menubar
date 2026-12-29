#!/bin/bash
# 编译并打包 KimiUsage 菜单栏小工具
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
APP="$DIR/KimiUsage.app"

# 版本注入：tag 即版本（git describe），无 tag 退化短 hash，未提交改动追加 -dirty。
# 打包时写进产物 Info.plist 自定义键（CUBuildVersion），app 运行时读 Bundle——不能生成第二个 .swift：
# 多文件编译下只有根目录 main.swift 包含 top-level 命令行入口
VERSION_DESCRIBE="$(git -C "$DIR" describe --tags --always --dirty 2>/dev/null || echo unknown)"
COMMIT="$(git -C "$DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"

echo "== 版本 ${VERSION_DESCRIBE}（commit ${COMMIT}）=="

# All three Usage apps share the same flat icon generator.
if [ ! -f "$DIR/AppIcon.icns" ]; then
    (cd "$DIR" && swift scripts/icon_gen.swift)
fi

echo "== 校验 macOS 26+ SDK =="
# 液态玻璃背景（macOS 26+ 原生 NSPopover chrome）与可用性判定依赖新 SDK；旧 SDK 无法保证该路径的编译语义。
SDK_VERSION="$(xcrun --show-sdk-version 2>/dev/null || true)"
SDK_MAJOR="${SDK_VERSION%%.*}"
if ! [[ "$SDK_MAJOR" =~ ^[0-9]+$ ]] || [ "$SDK_MAJOR" -lt 26 ]; then
    echo "错误: 需要 macOS 26+ SDK 编译（xcrun --show-sdk-version 返回「${SDK_VERSION:-空}」）" >&2
    exit 1
fi
echo "== SDK ${SDK_VERSION} =="

echo "== 编译 Swift 源码 =="
# 必须显式指定部署目标：本机 CLT 默认 target 是 macosx28.0（比当前系统 macOS 27 新），
# 缺省编译出的二进制 minos=28.0 会被 LaunchServices 拒绝（"不能与此版本 macOS 配合使用"）。
# 多文件编译：只有根目录 main.swift 允许 top-level 代码，入口已迁出 KimiUsage.swift；
# 显式列出全部源文件，不用全目录通配符，保持 arm64 / macOS 13 部署目标。
swiftc -O -target arm64-apple-macos13.0 -o "$DIR/KimiUsage-bin" \
  "$DIR/Sources/QuotaCycleHistory.swift" \
  "$DIR/Sources/QuotaCycleStore.swift" \
  "$DIR/Sources/QuotaCycleCoordinator.swift" \
  "$DIR/Sources/QuotaCycleHistoryView.swift" \
  "$DIR/Sources/PanelCustomization.swift" \
  "$DIR/Sources/PanelMaterial.swift" \
  "$DIR/Sources/PanelPresentation.swift" \
  "$DIR/Sources/PanelMotion.swift" \
  "$DIR/Sources/PanelHeading.swift" \
  "$DIR/Sources/MoonPhaseView.swift" \
  "$DIR/Sources/MoonQuotaMeter.swift" \
  "$DIR/Sources/MoonPanel.swift" \
  "$DIR/Sources/MoonDetailSection.swift" \
  "$DIR/Sources/MoonPanelPreview.swift" \
  "$DIR/Sources/KimiPanelVisuals.swift" \
  "$DIR/Sources/UsageDatabase.swift" \
  "$DIR/Sources/ClientUsage.swift" \
  "$DIR/Sources/NowledgeUsage.swift" \
  "$DIR/Sources/QuotaOverview.swift" \
  "$DIR/Sources/QuotaPace.swift" \
  "$DIR/Sources/PanelHover.swift" \
  "$DIR/Sources/AnonymousStats.swift" \
  "$DIR/KimiUsage.swift" \
  "$DIR/main.swift"

echo "== 打包 .app =="
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
mkdir -p "$APP/Contents/Resources"
cp "$DIR/Info.plist" "$APP/Contents/Info.plist"
cp "$DIR/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
mv "$DIR/KimiUsage-bin" "$APP/Contents/MacOS/KimiUsage"
chmod +x "$APP/Contents/MacOS/KimiUsage"

# 产物版本号取 describe 的数字前缀（v1.0.0 / v1.0.0-3-gx → 1.0.0）；无 tag 时 0.0.0
PLIST_VERSION="0.0.0"
case "$VERSION_DESCRIBE" in
    v[0-9]*)
        PLIST_VERSION="${VERSION_DESCRIBE#v}"
        PLIST_VERSION="${PLIST_VERSION%%-*}"
        ;;
esac
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $PLIST_VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $PLIST_VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CUBuildVersion string ${VERSION_DESCRIBE}" "$APP/Contents/Info.plist"

# 就地更新脚本随包内置：app 菜单点击更新时由独立进程运行（从 GitHub Releases 下载
# 发布包替换，不依赖 clone 目录），见 KimiUsage.swift onUpdateApp
cp "$DIR/scripts/update.sh" "$APP/Contents/Resources/update.sh"
chmod +x "$APP/Contents/Resources/update.sh"

echo "== ad-hoc 签名 =="
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"

echo "== 完成: ${APP}（版本 ${VERSION_DESCRIBE}）=="
