#!/bin/zsh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"

SKIP_APP_BUILD=false
BUILD_DMG=true
BUILD_PKG=true
DO_INSTALL=false
INSTALL_DIR="/Applications"

usage() {
  cat <<'EOF'
用法: ./Scripts/build_installer.sh [选项]

选项:
  --skip-app-build        跳过编译 .app，直接复用 dist/BrewAppsCenter.app
  --dmg-only              仅生成 .dmg 拖拽安装包
  --pkg-only              仅生成 .pkg macOS 安装器包
  --install               打包完成后直接从安装包安装到本机（默认 /Applications）
  --install-dir <目录>    指定 --install 的目标目录（默认 /Applications）
  -h, --help              显示帮助信息

可选环境变量:
  INSTALLER_SIGN_IDENTITY 使用指定的 Developer ID Installer 证书对 .pkg 签名
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-app-build)
      SKIP_APP_BUILD=true
      shift
      ;;
    --dmg-only)
      BUILD_DMG=true
      BUILD_PKG=false
      shift
      ;;
    --pkg-only)
      BUILD_DMG=false
      BUILD_PKG=true
      shift
      ;;
    --install)
      DO_INSTALL=true
      shift
      ;;
    --install-dir)
      if [[ $# -lt 2 ]]; then
        echo "❌ --install-dir 需要一个目录参数" >&2
        exit 1
      fi
      INSTALL_DIR="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "❌ 未知参数: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

PLIST_BUDDY="/usr/libexec/PlistBuddy"
INFO_PLIST="$PROJECT_DIR/Resources/Info.plist"
APP_NAME="$("$PLIST_BUDDY" -c "Print :CFBundleName" "$INFO_PLIST" 2>/dev/null || echo "BrewAppsCenter")"
APP_VERSION="$("$PLIST_BUDDY" -c "Print :CFBundleShortVersionString" "$INFO_PLIST" 2>/dev/null || echo "1.0.0")"
BUNDLE_ID="$("$PLIST_BUDDY" -c "Print :CFBundleIdentifier" "$INFO_PLIST" 2>/dev/null || echo "com.brewappscenter.macos")"
MIN_MACOS="$("$PLIST_BUDDY" -c "Print :LSMinimumSystemVersion" "$INFO_PLIST" 2>/dev/null || echo "14.0")"

DIST_DIR="$PROJECT_DIR/dist"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"
FINAL_DMG="$DIST_DIR/${APP_NAME}-${APP_VERSION}.dmg"
FINAL_PKG="$DIST_DIR/${APP_NAME}-${APP_VERSION}.pkg"
CHECKSUM_FILE="$DIST_DIR/${APP_NAME}-${APP_VERSION}.sha256"

WORK_DIR="/tmp/bac-installer-$$"
MOUNT_POINT=""
INSTALL_MOUNT_POINT=""

cleanup() {
  if [[ -n "$MOUNT_POINT" && -d "$MOUNT_POINT" ]]; then
    /usr/bin/hdiutil detach "$MOUNT_POINT" -quiet 2>/dev/null || /usr/bin/hdiutil detach "$MOUNT_POINT" -force -quiet 2>/dev/null || true
  fi
  if [[ -n "$INSTALL_MOUNT_POINT" && -d "$INSTALL_MOUNT_POINT" ]]; then
    /usr/bin/hdiutil detach "$INSTALL_MOUNT_POINT" -quiet 2>/dev/null || /usr/bin/hdiutil detach "$INSTALL_MOUNT_POINT" -force -quiet 2>/dev/null || true
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

mkdir -p "$WORK_DIR" "$DIST_DIR"

if [[ "$SKIP_APP_BUILD" == "false" ]]; then
  echo "==> [Step 1] 编译并组装 ${APP_NAME}.app..."
  "$PROJECT_DIR/Scripts/build_app.sh"
else
  echo "==> [Step 1] 跳过编译，复用现有 ${APP_BUNDLE}..."
fi

if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "❌ 未找到应用包: $APP_BUNDLE" >&2
  exit 1
fi

/usr/bin/codesign --verify --deep --strict "$APP_BUNDLE"
echo "    ✓ 应用包签名校验通过 ($APP_NAME v$APP_VERSION)"

# Detect binary architectures for Distribution.xml
RAW_ARCHS="$(/usr/bin/lipo -archs "$APP_BUNDLE/Contents/MacOS/$APP_NAME" 2>/dev/null || uname -m)"
HOST_ARCHS="$(echo "$RAW_ARCHS" | tr ' ' ',')"

# ---------------------------------------------------------------------------
# Build native macOS .pkg installer (pkgbuild + productbuild)
# ---------------------------------------------------------------------------
if [[ "$BUILD_PKG" == "true" ]]; then
  echo "==> [Step 2] 生成原生 macOS 安装器 (.pkg)..."
  PKG_WORK="$WORK_DIR/pkg"
  PKG_ROOT="$PKG_WORK/root"
  PKG_SCRIPTS="$PKG_WORK/scripts"
  PKG_RESOURCES="$PKG_WORK/resources"
  COMPONENT_PLIST="$PKG_WORK/components.plist"
  COMPONENT_PKG="$PKG_WORK/${APP_NAME}-component.pkg"
  DISTRIBUTION_XML="$PKG_WORK/Distribution.xml"

  mkdir -p "$PKG_ROOT/Applications" "$PKG_SCRIPTS" "$PKG_RESOURCES"
  /usr/bin/ditto "$APP_BUNDLE" "$PKG_ROOT/Applications/${APP_NAME}.app"

  cp "$PROJECT_DIR/Resources/installer/scripts/preinstall" "$PKG_SCRIPTS/preinstall"
  cp "$PROJECT_DIR/Resources/installer/scripts/postinstall" "$PKG_SCRIPTS/postinstall"
  chmod 755 "$PKG_SCRIPTS/preinstall" "$PKG_SCRIPTS/postinstall"

  cp "$PROJECT_DIR/Resources/installer/welcome.html" "$PKG_RESOURCES/welcome.html"
  cp "$PROJECT_DIR/Resources/installer/conclusion.html" "$PKG_RESOURCES/conclusion.html"

  # Write explicit component plist so Installer.app always installs to /Applications
  # instead of relocating to another existing copy (e.g. dist/BrewAppsCenter.app).
  cat > "$COMPONENT_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<array>
    <dict>
        <key>BundleHasStrictIdentifier</key>
        <true/>
        <key>BundleIsRelocatable</key>
        <false/>
        <key>BundleIsVersionChecked</key>
        <true/>
        <key>BundleOverwriteAction</key>
        <string>upgrade</string>
        <key>RootRelativeBundlePath</key>
        <string>Applications/${APP_NAME}.app</string>
    </dict>
</array>
</plist>
EOF

  /usr/bin/pkgbuild \
    --root "$PKG_ROOT" \
    --component-plist "$COMPONENT_PLIST" \
    --scripts "$PKG_SCRIPTS" \
    --identifier "$BUNDLE_ID" \
    --version "$APP_VERSION" \
    --install-location "/" \
    "$COMPONENT_PKG" >/dev/null

  cat > "$DISTRIBUTION_XML" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>${APP_NAME} ${APP_VERSION}</title>
    <organization>${BUNDLE_ID}</organization>
    <welcome file="welcome.html" mime-type="text/html" />
    <conclusion file="conclusion.html" mime-type="text/html" />
    <options customize="never" require-scripts="false" hostArchitectures="${HOST_ARCHS}" />
    <domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true" />
    <volume-check>
        <allowed-os-versions>
            <os-version min="${MIN_MACOS}" />
        </allowed-os-versions>
    </volume-check>
    <choices-outline>
        <line choice="default">
            <line choice="${BUNDLE_ID}" />
        </line>
    </choices-outline>
    <choice id="default" />
    <choice id="${BUNDLE_ID}" visible="false">
        <pkg-ref id="${BUNDLE_ID}" />
    </choice>
    <pkg-ref id="${BUNDLE_ID}" version="${APP_VERSION}" onConclusion="none">${APP_NAME}-component.pkg</pkg-ref>
</installer-gui-script>
EOF

  rm -f "$FINAL_PKG"
  PRODUCTBUILD_ARGS=(
    --distribution "$DISTRIBUTION_XML"
    --resources "$PKG_RESOURCES"
    --package-path "$PKG_WORK"
  )
  if [[ -n "${INSTALLER_SIGN_IDENTITY:-}" ]]; then
    PRODUCTBUILD_ARGS+=(--sign "$INSTALLER_SIGN_IDENTITY")
  fi
  /usr/bin/productbuild "${PRODUCTBUILD_ARGS[@]}" "$FINAL_PKG" >/dev/null

  /usr/sbin/installer -pkginfo -pkg "$FINAL_PKG" >/dev/null
  echo "    ✓ 已生成: $FINAL_PKG ($(du -sh "$FINAL_PKG" | awk '{print $1}'))"
fi

# ---------------------------------------------------------------------------
# Build macOS .dmg disk image installer
# ---------------------------------------------------------------------------
if [[ "$BUILD_DMG" == "true" ]]; then
  echo "==> [Step 3] 生成 macOS 磁盘映像安装包 (.dmg)..."
  DMG_WORK="$WORK_DIR/dmg"
  DMG_STAGE="$DMG_WORK/stage"
  RW_DMG="$DMG_WORK/${APP_NAME}-rw.dmg"
  VOL_NAME="${APP_NAME} ${APP_VERSION}"

  mkdir -p "$DMG_STAGE/.background"
  /usr/bin/ditto "$APP_BUNDLE" "$DMG_STAGE/${APP_NAME}.app"
  ln -s /Applications "$DMG_STAGE/Applications"

  if [[ -f "$APP_BUNDLE/Contents/Resources/AppIcon.icns" ]]; then
    cp "$APP_BUNDLE/Contents/Resources/AppIcon.icns" "$DMG_STAGE/.VolumeIcon.icns"
  fi

  # Render crisp Finder background artwork using Swift + AppKit
  if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  fi
  swift -module-cache-path "${CLANG_MODULE_CACHE_PATH:-/tmp/swift-icon-module-cache}" -e '
import AppKit
import Foundation

let outPath = CommandLine.arguments[1]
let titleText = CommandLine.arguments[2]
let subtitleText = CommandLine.arguments[3]

let width = 660
let height = 420
let scale = 2
let pxW = width * scale
let pxH = height * scale

let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: pxW,
    pixelsHigh: pxH,
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .calibratedRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
)!
rep.size = NSSize(width: width, height: height)

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

let fullRect = NSRect(x: 0, y: 0, width: width, height: height)
let bgGradient = NSGradient(colors: [
    NSColor(calibratedRed: 0.96, green: 0.98, blue: 1.00, alpha: 1.0),
    NSColor(calibratedRed: 0.92, green: 0.96, blue: 0.98, alpha: 1.0)
])!
bgGradient.draw(in: fullRect, angle: -45)

// Soft accent header band
let headerRect = NSRect(x: 24, y: height - 92, width: width - 48, height: 68)
let headerPath = NSBezierPath(roundedRect: headerRect, xRadius: 14, yRadius: 14)
NSColor.white.withAlphaComponent(0.86).setFill()
headerPath.fill()
NSColor(calibratedRed: 0.09, green: 0.42, blue: 0.78, alpha: 0.14).setStroke()
headerPath.lineWidth = 1.0
headerPath.stroke()

let titlePara = NSMutableParagraphStyle()
titlePara.alignment = .center
let titleAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 20, weight: .semibold),
    .foregroundColor: NSColor(calibratedRed: 0.10, green: 0.15, blue: 0.22, alpha: 1.0),
    .paragraphStyle: titlePara
]
let subAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
    .foregroundColor: NSColor(calibratedRed: 0.34, green: 0.42, blue: 0.50, alpha: 1.0),
    .paragraphStyle: titlePara
]
(titleText as NSString).draw(in: NSRect(x: 36, y: height - 60, width: width - 72, height: 28), withAttributes: titleAttrs)
(subtitleText as NSString).draw(in: NSRect(x: 36, y: height - 84, width: width - 72, height: 20), withAttributes: subAttrs)

// Center drag arrow between left (175) and right (485) icon slots
let arrowY: CGFloat = 195
let arrowPath = NSBezierPath()
arrowPath.lineWidth = 4.0
arrowPath.lineCapStyle = .round
arrowPath.lineJoinStyle = .round
arrowPath.move(to: NSPoint(x: 288, y: arrowY))
arrowPath.line(to: NSPoint(x: 368, y: arrowY))
arrowPath.move(to: NSPoint(x: 352, y: arrowY + 13))
arrowPath.line(to: NSPoint(x: 370, y: arrowY))
arrowPath.line(to: NSPoint(x: 352, y: arrowY - 13))
NSColor(calibratedRed: 0.09, green: 0.48, blue: 0.76, alpha: 0.85).setStroke()
arrowPath.stroke()

// Subtle dashed drop-zone guide rings
let guideColor = NSColor(calibratedRed: 0.09, green: 0.48, blue: 0.76, alpha: 0.18)
guideColor.setStroke()
for centerX in [CGFloat(175), CGFloat(485)] {
    let ring = NSBezierPath(roundedRect: NSRect(x: centerX - 66, y: arrowY - 68, width: 132, height: 136), xRadius: 22, yRadius: 22)
    ring.lineWidth = 1.5
    let dash: [CGFloat] = [5, 5]
    ring.setLineDash(dash, count: 2, phase: 0)
    ring.stroke()
}

NSGraphicsContext.restoreGraphicsState()
let pngData = rep.representation(using: .png, properties: [:])!
try pngData.write(to: URL(fileURLWithPath: outPath), options: .atomic)
' "$DMG_STAGE/.background/background.png" "${APP_NAME} v${APP_VERSION}" "将 ${APP_NAME} 拖拽到右侧 Applications 文件夹即可完成安装"

  rm -f "$RW_DMG" "$FINAL_DMG"
  /usr/bin/hdiutil create \
    -volname "$VOL_NAME" \
    -srcfolder "$DMG_STAGE" \
    -ov \
    -format UDRW \
    -fs HFS+ \
    "$RW_DMG" >/dev/null

  ATTACH_OUTPUT="$(/usr/bin/hdiutil attach -readwrite -noverify -noautoopen "$RW_DMG")"
  MOUNT_POINT="$(echo "$ATTACH_OUTPUT" | awk -F'\t' '/\/Volumes\// {print $NF; exit}')"
  if [[ -z "$MOUNT_POINT" || ! -d "$MOUNT_POINT" ]]; then
    echo "❌ 挂载临时 DMG 失败" >&2
    exit 1
  fi

  if [[ -f "$MOUNT_POINT/.VolumeIcon.icns" && -x /usr/bin/SetFile ]]; then
    /usr/bin/SetFile -a C "$MOUNT_POINT" 2>/dev/null || true
    /usr/bin/SetFile -a V "$MOUNT_POINT/.VolumeIcon.icns" 2>/dev/null || true
  fi

  DISK_NAME="$(basename "$MOUNT_POINT")"

  # Best-effort Finder window geometry & background styling (skipped silently in headless environments)
  if /usr/bin/osascript >/dev/null 2>&1 <<EOF
with timeout of 15 seconds
    tell application "Finder"
        tell disk "${DISK_NAME}"
            open
            set current view of container window to icon view
            set toolbar visible of container window to false
            set statusbar visible of container window to false
            set the bounds of container window to {180, 140, 840, 560}
            set viewOptions to the icon view options of container window
            set arrangement of viewOptions to not arranged
            set icon size of viewOptions to 96
            set background picture of viewOptions to file ".background:background.png"
            set position of item "${APP_NAME}.app" of container window to {175, 225}
            set position of item "Applications" of container window to {485, 225}
            close
            open
            update without registering applications
            delay 1
            close
        end tell
    end tell
end timeout
EOF
  then
    echo "    ✓ 已写入 Finder 窗口布局与背景图"
  else
    echo "    ℹ 当前会话未启用 Finder GUI 布局写入，保留标准拖拽结构"
  fi

  sync
  for _attempt in 1 2 3 4 5; do
    if /usr/bin/hdiutil detach "$MOUNT_POINT" -quiet 2>/dev/null; then
      MOUNT_POINT=""
      break
    fi
    sleep 1
  done
  if [[ -n "$MOUNT_POINT" ]]; then
    /usr/bin/hdiutil detach "$MOUNT_POINT" -force -quiet
    MOUNT_POINT=""
  fi

  /usr/bin/hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -o "$FINAL_DMG" >/dev/null
  /usr/bin/hdiutil verify "$FINAL_DMG" >/dev/null
  echo "    ✓ 已生成并校验: $FINAL_DMG ($(du -sh "$FINAL_DMG" | awk '{print $1}'))"
fi

# ---------------------------------------------------------------------------
# Generate SHA-256 checksums
# ---------------------------------------------------------------------------
echo "==> [Step 4] 生成 SHA-256 校验清单..."
rm -f "$CHECKSUM_FILE"
(
  cd "$DIST_DIR"
  ARTIFACTS=()
  [[ -f "$(basename "$FINAL_DMG")" ]] && ARTIFACTS+=("$(basename "$FINAL_DMG")")
  [[ -f "$(basename "$FINAL_PKG")" ]] && ARTIFACTS+=("$(basename "$FINAL_PKG")")
  if [[ ${#ARTIFACTS[@]} -gt 0 ]]; then
    /usr/bin/shasum -a 256 "${ARTIFACTS[@]}" > "$(basename "$CHECKSUM_FILE")"
  fi
)
if [[ -f "$CHECKSUM_FILE" ]]; then
  echo "    ✓ 校验文件: $CHECKSUM_FILE"
fi

# ---------------------------------------------------------------------------
# Optional local installation from generated installer
# ---------------------------------------------------------------------------
if [[ "$DO_INSTALL" == "true" ]]; then
  echo "==> [Step 5] 安装 ${APP_NAME} 到 ${INSTALL_DIR}..."
  if [[ ! -d "$INSTALL_DIR" ]]; then
    mkdir -p "$INSTALL_DIR"
  fi
  TARGET_APP="${INSTALL_DIR}/${APP_NAME}.app"

  # Close any running instance cleanly before replacing
  if /usr/bin/pgrep -x "$APP_NAME" >/dev/null 2>&1; then
    /usr/bin/osascript -e "tell application \"${APP_NAME}\" to quit" >/dev/null 2>&1 || true
    sleep 1
    if /usr/bin/pgrep -x "$APP_NAME" >/dev/null 2>&1; then
      /usr/bin/pkill -x "$APP_NAME" >/dev/null 2>&1 || true
    fi
  fi

  if [[ -f "$FINAL_DMG" ]]; then
    INSTALL_ATTACH="$(/usr/bin/hdiutil attach -nobrowse -readonly -noverify "$FINAL_DMG")"
    INSTALL_MOUNT_POINT="$(echo "$INSTALL_ATTACH" | awk -F'\t' '/\/Volumes\// {print $NF; exit}')"
    if [[ -z "$INSTALL_MOUNT_POINT" || ! -d "$INSTALL_MOUNT_POINT/${APP_NAME}.app" ]]; then
      echo "❌ 从 DMG 挂载读取 ${APP_NAME}.app 失败" >&2
      exit 1
    fi
    rm -rf "$TARGET_APP"
    /usr/bin/ditto "$INSTALL_MOUNT_POINT/${APP_NAME}.app" "$TARGET_APP"
    for _attempt in 1 2 3; do
      if /usr/bin/hdiutil detach "$INSTALL_MOUNT_POINT" -quiet 2>/dev/null; then
        INSTALL_MOUNT_POINT=""
        break
      fi
      sleep 1
    done
    if [[ -n "$INSTALL_MOUNT_POINT" ]]; then
      /usr/bin/hdiutil detach "$INSTALL_MOUNT_POINT" -force -quiet
      INSTALL_MOUNT_POINT=""
    fi
  else
    rm -rf "$TARGET_APP"
    /usr/bin/ditto "$APP_BUNDLE" "$TARGET_APP"
  fi

  /usr/bin/xattr -dr com.apple.quarantine "$TARGET_APP" 2>/dev/null || true
  /usr/bin/codesign --verify --deep --strict "$TARGET_APP"
  /usr/bin/touch "$TARGET_APP"

  LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
  if [[ -x "$LSREGISTER" ]]; then
    "$LSREGISTER" -f "$TARGET_APP" >/dev/null 2>&1 || true
  fi
  echo "    ✓ 已成功安装并校验: $TARGET_APP"
fi

echo ""
echo "✅ 安装包构建完成："
[[ "$BUILD_DMG" == "true" ]] && echo "   • DMG: $FINAL_DMG"
[[ "$BUILD_PKG" == "true" ]] && echo "   • PKG: $FINAL_PKG"
[[ -f "$CHECKSUM_FILE" ]] && echo "   • SHA256: $CHECKSUM_FILE"
[[ "$DO_INSTALL" == "true" ]] && echo "   • 已安装: ${INSTALL_DIR}/${APP_NAME}.app"
