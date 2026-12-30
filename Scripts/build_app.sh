#!/usr/bin/env bash
set -euo pipefail

# TintPane（私幕）一键编译、图标生成、组装与签名脚本
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

BUILD_CONFIG="release"
DO_INSTALL=false
DO_DMG=false
for arg in "$@"; do
    case "$arg" in
        --debug)
            BUILD_CONFIG="debug"
            ;;
        --release)
            BUILD_CONFIG="release"
            ;;
        --install)
            DO_INSTALL=true
            ;;
        --dmg)
            DO_DMG=true
            ;;
        -h|--help)
            echo "用法: bash Scripts/build_app.sh [--debug|--release] [--install] [--dmg]"
            echo "  --debug    使用 Debug 模式编译（适合开发快速验证）"
            echo "  --release  使用 Release 优化模式编译（默认）"
            echo "  --install  验签完成后自动停止旧进程、安装更新到 /Applications/TintPane.app 并启动"
            echo "  --dmg      生成用于 GitHub Release 分发的只读 .dmg 安装包并输出 SHA-256 校验值"
            echo "可选环境变量: CODESIGN_IDENTITY=\"证书名称\"（普通构建默认自动探测 \"TintPane Local Dev\"；单独 --dmg 分发默认使用固定标识通用自签名）"
            exit 0
            ;;
        *)
            echo "错误: 未知参数 '$arg'" >&2
            exit 1
            ;;
    esac
done

APP_NAME="TintPane"
BUNDLE_ID="com.tintpane.app"
APP_BUNDLE="$PROJECT_ROOT/build/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

TEMP_DIR="$(mktemp -d)"
cleanup() {
    rm -rf "$TEMP_DIR"
}
trap cleanup EXIT

echo "==> [1/4] 使用 SwiftPM 编译 (${BUILD_CONFIG})..."
cd "$PROJECT_ROOT"
swift build -c "$BUILD_CONFIG"
BIN_DIR="$(swift build -c "$BUILD_CONFIG" --show-bin-path)"
EXECUTABLE_PATH="$BIN_DIR/$APP_NAME"

if [[ ! -x "$EXECUTABLE_PATH" ]]; then
    echo "错误: 未找到编译产物 $EXECUTABLE_PATH" >&2
    exit 1
fi

echo "==> [2/4] 组装 ${APP_NAME}.app 目录结构..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$EXECUTABLE_PATH" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"
cp "$PROJECT_ROOT/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"

echo "==> [3/4] 生成原生应用图标 AppIcon.icns..."
ICON_PNG="$TEMP_DIR/icon_1024.png"
ICONSET_DIR="$TEMP_DIR/AppIcon.iconset"
mkdir -p "$ICONSET_DIR"

swift - "$ICON_PNG" <<'SWIFT'
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count > 1 else {
    fputs("缺少输出路径参数\n", stderr)
    exit(1)
}
let outputPath = CommandLine.arguments[1]
let size: CGFloat = 1024

guard let bitmap = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(size),
    pixelsHigh: Int(size),
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
) else {
    fputs("创建位图失败\n", stderr)
    exit(1)
}

NSGraphicsContext.saveGraphicsState()
guard let ctx = NSGraphicsContext(bitmapImageRep: bitmap) else {
    fputs("创建绘图上下文失败\n", stderr)
    exit(1)
}
NSGraphicsContext.current = ctx
let cg = ctx.cgContext
cg.setAllowsAntialiasing(true)
cg.setShouldAntialias(true)

// 外层圆角矩形底板（贴合 macOS 图标视觉规范）
let outerRect = CGRect(x: 82, y: 82, width: 860, height: 860)
let outerPath = CGPath(roundedRect: outerRect, cornerWidth: 196, cornerHeight: 196, transform: nil)

cg.saveGState()
cg.addPath(outerPath)
cg.clip()

let colorSpace = CGColorSpaceCreateDeviceRGB()
let bgColors = [
    CGColor(red: 0.14, green: 0.17, blue: 0.24, alpha: 1.0),
    CGColor(red: 0.06, green: 0.08, blue: 0.12, alpha: 1.0)
] as CFArray
if let bgGradient = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 1.0]) {
    cg.drawLinearGradient(
        bgGradient,
        start: CGPoint(x: 160, y: 940),
        end: CGPoint(x: 860, y: 100),
        options: []
    )
}

// 顶部柔和玻璃反光
let sheenColors = [
    CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.16),
    CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.0)
] as CFArray
if let sheenGradient = CGGradient(colorsSpace: colorSpace, colors: sheenColors, locations: [0.0, 1.0]) {
    cg.drawLinearGradient(
        sheenGradient,
        start: CGPoint(x: 512, y: 940),
        end: CGPoint(x: 512, y: 520),
        options: []
    )
}

// 模拟被防窥的窗口网格与内容条纹（左侧联系人栏 + 上方聊天记录暗化态）
let windowRect = CGRect(x: 176, y: 186, width: 672, height: 632)
let windowPath = CGPath(roundedRect: windowRect, cornerWidth: 72, cornerHeight: 72, transform: nil)
cg.setFillColor(CGColor(red: 0.11, green: 0.13, blue: 0.18, alpha: 0.88))
cg.addPath(windowPath)
cg.fillPath()

// 暗化的聊天内容占位横条
cg.setFillColor(CGColor(red: 0.55, green: 0.62, blue: 0.74, alpha: 0.22))
for i in 0..<4 {
    let y = CGFloat(690 - i * 86)
    let leftBar = CGRect(x: 224, y: y, width: 136, height: 34)
    cg.addPath(CGPath(roundedRect: leftBar, cornerWidth: 16, cornerHeight: 16, transform: nil))
    cg.fillPath()
}
for i in 0..<3 {
    let y = CGFloat(694 - i * 92)
    let width: CGFloat = (i == 1) ? 260 : 340
    let x: CGFloat = (i % 2 == 0) ? 416 : (800 - width)
    let bubble = CGRect(x: x, y: y, width: width, height: 42)
    cg.addPath(CGPath(roundedRect: bubble, cornerWidth: 18, cornerHeight: 18, transform: nil))
    cg.fillPath()
}

// 右下角透亮清晰窗格（呼应“私幕 / 打字清晰区”核心意象）
let clearPaneRect = CGRect(x: 416, y: 230, width: 384, height: 172)
let clearPanePath = CGPath(roundedRect: clearPaneRect, cornerWidth: 36, cornerHeight: 36, transform: nil)

let glowColors = [
    CGColor(red: 0.48, green: 0.84, blue: 1.0, alpha: 0.34),
    CGColor(red: 0.48, green: 0.84, blue: 1.0, alpha: 0.0)
] as CFArray
if let glowGradient = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0]) {
    let center = CGPoint(x: clearPaneRect.midX, y: clearPaneRect.midY)
    cg.drawRadialGradient(
        glowGradient,
        startCenter: center,
        startRadius: 30,
        endCenter: center,
        endRadius: 280,
        options: []
    )
}

let paneColors = [
    CGColor(red: 0.84, green: 0.94, blue: 1.0, alpha: 0.96),
    CGColor(red: 0.62, green: 0.82, blue: 0.98, alpha: 0.90)
] as CFArray
cg.saveGState()
cg.addPath(clearPanePath)
cg.clip()
if let paneGradient = CGGradient(colorsSpace: colorSpace, colors: paneColors, locations: [0.0, 1.0]) {
    cg.drawLinearGradient(
        paneGradient,
        start: CGPoint(x: clearPaneRect.minX, y: clearPaneRect.maxY),
        end: CGPoint(x: clearPaneRect.maxX, y: clearPaneRect.minY),
        options: []
    )
}
cg.restoreGState()

// 清晰窗格内极简输入光标意象
cg.setFillColor(CGColor(red: 0.14, green: 0.24, blue: 0.36, alpha: 0.78))
let cursorBar = CGRect(x: 454, y: 274, width: 16, height: 84)
cg.addPath(CGPath(roundedRect: cursorBar, cornerWidth: 8, cornerHeight: 8, transform: nil))
cg.fillPath()

// 主窗口细边框
cg.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.18))
cg.setLineWidth(6)
cg.addPath(windowPath)
cg.strokePath()

cg.restoreGState()

// 外轮廓高光细边
cg.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.24))
cg.setLineWidth(8)
cg.addPath(outerPath)
cg.strokePath()

NSGraphicsContext.restoreGraphicsState()

guard let pngData = bitmap.representation(using: .png, properties: [:]) else {
    fputs("导出 PNG 数据失败\n", stderr)
    exit(1)
}
try pngData.write(to: URL(fileURLWithPath: outputPath))
SWIFT

for dim in 16 32 128 256 512; do
    sips -z "$dim" "$dim" "$ICON_PNG" --out "$ICONSET_DIR/icon_${dim}x${dim}.png" >/dev/null
    dim2x=$((dim * 2))
    sips -z "$dim2x" "$dim2x" "$ICON_PNG" --out "$ICONSET_DIR/icon_${dim}x${dim}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"

echo "==> [4/4] 对 ${APP_NAME}.app 进行代码签名与校验..."
SELECTED_IDENTITY="${CODESIGN_IDENTITY:-}"
# 仅打包对外分发的 .dmg 且未指定证书时，默认使用通用自签名，避免带入本机私有开发证书
if [[ -z "$SELECTED_IDENTITY" && ( "$DO_DMG" == false || "$DO_INSTALL" == true ) ]]; then
    if security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"TintPane Local Dev\""; then
        SELECTED_IDENTITY="TintPane Local Dev"
    fi
fi

if [[ -n "$SELECTED_IDENTITY" && "$SELECTED_IDENTITY" != "-" ]]; then
    echo "    使用指定证书签名: $SELECTED_IDENTITY"
    codesign --force --deep --sign "$SELECTED_IDENTITY" --identifier "$BUNDLE_ID" "$APP_BUNDLE"
else
    if [[ "$DO_DMG" == true && "$DO_INSTALL" == false ]]; then
        echo "    公开分发打包模式，使用固定标识通用自签名 ($BUNDLE_ID)"
    else
        echo "    未检测到本地开发证书，使用固定标识自签名 ($BUNDLE_ID)"
        echo "    提示: 如需后续重复编译不重置系统“辅助功能”权限，可在“钥匙串访问”中创建名为 \"TintPane Local Dev\" 的代码签名证书。"
    fi
    codesign --force --deep --sign - --identifier "$BUNDLE_ID" "$APP_BUNDLE"
fi

codesign --verify --deep --strict "$APP_BUNDLE"
echo "构建完成: $APP_BUNDLE"

if [[ "$DO_DMG" == true ]]; then
    APP_VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PROJECT_ROOT/Resources/Info.plist" 2>/dev/null || true)"
    if [[ -z "$APP_VERSION" ]]; then
        echo "错误: 未能从 Resources/Info.plist 读取版本号 CFBundleShortVersionString" >&2
        exit 1
    fi
    ARCH="$(uname -m)"
    DMG_PATH="$PROJECT_ROOT/build/${APP_NAME}-v${APP_VERSION}-${ARCH}.dmg"
    DMG_STAGE="$TEMP_DIR/dmg-stage"

    echo "==> 正在生成分发安装包 ${DMG_PATH}..."
    rm -rf "$DMG_STAGE" "$DMG_PATH"
    mkdir -p "$DMG_STAGE"
    ditto "$APP_BUNDLE" "$DMG_STAGE/${APP_NAME}.app"
    ln -s /Applications "$DMG_STAGE/Applications"

    hdiutil create \
        -volname "$APP_NAME" \
        -srcfolder "$DMG_STAGE" \
        -ov \
        -format UDZO \
        "$DMG_PATH" >/dev/null

    DMG_SHA256="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"
    echo "分发镜像构建完成: $DMG_PATH"
    echo "SHA-256: $DMG_SHA256"
fi

if [[ "$DO_INSTALL" == true ]]; then
    INSTALL_TARGET="/Applications/${APP_NAME}.app"
    echo "==> [5/5] 正在安装至 ${INSTALL_TARGET} 并重启运行..."

    # 温和终止运行中的旧实例，等待其保存配置后退出
    if pgrep -x "$APP_NAME" >/dev/null 2>&1; then
        pkill -TERM -x "$APP_NAME" 2>/dev/null || true
        for _ in 1 2 3 4 5 6 7 8; do
            if ! pgrep -x "$APP_NAME" >/dev/null 2>&1; then
                break
            fi
            sleep 0.25
        done
        if pgrep -x "$APP_NAME" >/dev/null 2>&1; then
            pkill -KILL -x "$APP_NAME" 2>/dev/null || true
            sleep 0.2
        fi
    fi

    rm -rf "$INSTALL_TARGET"
    ditto "$APP_BUNDLE" "$INSTALL_TARGET"
    codesign --verify --deep --strict "$INSTALL_TARGET"
    sleep 0.35
    if ! open "$INSTALL_TARGET"; then
        sleep 0.6
        open "$INSTALL_TARGET"
    fi
    echo "安装并启动完成: $INSTALL_TARGET"
fi
