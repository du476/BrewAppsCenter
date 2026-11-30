#!/bin/zsh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"

if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
  export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

echo "==> 1/4 编译 Release 原生二进制..."
SWIFT_FLAGS=(--build-system native)
if [[ -n "${SWIFTPM_DISABLE_SANDBOX:-}" ]]; then
  SWIFT_FLAGS+=(--disable-sandbox)
fi
if [[ -n "${BAC_SCRATCH_PATH:-}" ]]; then
  SWIFT_FLAGS+=(--scratch-path "$BAC_SCRATCH_PATH")
fi
if [[ -n "${CLANG_MODULE_CACHE_PATH:-}" ]]; then
  SWIFT_FLAGS+=(-Xswiftc -module-cache-path -Xswiftc "$CLANG_MODULE_CACHE_PATH")
fi
swift build -c release "${SWIFT_FLAGS[@]}" --product BrewAppsCenter

BIN_PATH="$(swift build -c release "${SWIFT_FLAGS[@]}" --show-bin-path)/BrewAppsCenter"
FINAL_APP_DIR="$PROJECT_DIR/dist/BrewAppsCenter.app"
STAGE_ROOT="/tmp/bac-app-stage-$$"
APP_DIR="$STAGE_ROOT/BrewAppsCenter.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RES_DIR="$CONTENTS_DIR/Resources"

echo "==> 2/4 组装 macOS .app 应用包..."
rm -rf "$STAGE_ROOT" "$FINAL_APP_DIR"
mkdir -p "$MACOS_DIR" "$RES_DIR" "$PROJECT_DIR/dist"

cp "$BIN_PATH" "$MACOS_DIR/BrewAppsCenter"
chmod 755 "$MACOS_DIR/BrewAppsCenter"
cp "$PROJECT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
printf "APPL????" > "$CONTENTS_DIR/PkgInfo"

echo "==> 3/4 生成高清原生应用图标 (AppIcon.icns)..."
swift -module-cache-path "${CLANG_MODULE_CACHE_PATH:-/tmp/swift-icon-module-cache}" -e '
import AppKit
import Foundation

let outIcnsPath = CommandLine.arguments[1]
let chunkSpecs: [(String, Int)] = [
    ("icp4", 16),
    ("icp5", 32),
    ("icp6", 64),
    ("ic07", 128),
    ("ic08", 256),
    ("ic09", 512),
    ("ic10", 1024)
]

func renderPNG(pixelDim: Int) -> Data {
    let dim = CGFloat(pixelDim)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelDim,
        pixelsHigh: pixelDim,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: dim, height: dim)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let rect = NSRect(x: 0, y: 0, width: dim, height: dim)
    let inset = dim * 0.08
    let cardRect = rect.insetBy(dx: inset, dy: inset)
    let radius = dim * 0.22
    let path = NSBezierPath(roundedRect: cardRect, xRadius: radius, yRadius: radius)

    let gradient = NSGradient(colors: [
        NSColor(calibratedRed: 0.09, green: 0.42, blue: 0.78, alpha: 1.0),
        NSColor(calibratedRed: 0.07, green: 0.65, blue: 0.62, alpha: 1.0)
    ])!
    gradient.draw(in: path, angle: -45)

    let barW = cardRect.width * 0.62
    let barH = cardRect.height * 0.20
    let barX = cardRect.minX + (cardRect.width - barW) / 2.0

    NSColor.white.withAlphaComponent(0.95).setFill()
    NSBezierPath(
        roundedRect: NSRect(x: barX, y: cardRect.midY + dim * 0.06, width: barW, height: barH),
        xRadius: barH * 0.35,
        yRadius: barH * 0.35
    ).fill()

    NSColor.white.withAlphaComponent(0.82).setFill()
    NSBezierPath(
        roundedRect: NSRect(x: barX, y: cardRect.midY - barH - dim * 0.06, width: barW, height: barH),
        xRadius: barH * 0.35,
        yRadius: barH * 0.35
    ).fill()

    let dotSize = barH * 0.34
    NSColor(calibratedRed: 0.20, green: 0.84, blue: 0.48, alpha: 1.0).setFill()
    NSBezierPath(ovalIn: NSRect(x: barX + barW - dotSize * 1.8, y: cardRect.midY + dim * 0.06 + (barH - dotSize)/2, width: dotSize, height: dotSize)).fill()
    NSColor(calibratedRed: 0.98, green: 0.68, blue: 0.16, alpha: 1.0).setFill()
    NSBezierPath(ovalIn: NSRect(x: barX + barW - dotSize * 1.8, y: cardRect.midY - barH - dim * 0.06 + (barH - dotSize)/2, width: dotSize, height: dotSize)).fill()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

func appendUInt32BE(_ value: UInt32, to data: inout Data) {
    var be = value.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

var body = Data()
for (tag, px) in chunkSpecs {
    let png = renderPNG(pixelDim: px)
    body.append(contentsOf: tag.utf8)
    appendUInt32BE(UInt32(8 + png.count), to: &body)
    body.append(png)
}

var icns = Data("icns".utf8)
appendUInt32BE(UInt32(8 + body.count), to: &icns)
icns.append(body)
try icns.write(to: URL(fileURLWithPath: outIcnsPath), options: .atomic)
' "$RES_DIR/AppIcon.icns"

echo "==> 4/4 执行非沙盒权限代码签名与完整性校验..."
/usr/bin/codesign --force --deep --entitlements "$PROJECT_DIR/Resources/BrewAppsCenter.entitlements" --sign - "$APP_DIR"
/usr/bin/codesign --verify --deep --strict "$APP_DIR"
/usr/bin/ditto "$APP_DIR" "$FINAL_APP_DIR"
rm -rf "$STAGE_ROOT"
/usr/bin/codesign --verify --deep --strict "$FINAL_APP_DIR"

echo "✅ 打包完成：$FINAL_APP_DIR ($(du -sh "$FINAL_APP_DIR" | awk "{print \$1}"))"
