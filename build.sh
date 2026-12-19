#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$ROOT_DIR/IsoZoom.app"
STAGE_DIR="$ROOT_DIR/.IsoZoom.app.staging"
MACOS_DIR="$STAGE_DIR/Contents/MacOS"
RES_DIR="$STAGE_DIR/Contents/Resources"

VERSION="${VERSION:-1.2.4}"
BUILD_NUMBER="${BUILD_NUMBER:-22}"
PACKAGE_ZIP=false

for arg in "$@"; do
  case "$arg" in
    --package)
      PACKAGE_ZIP=true
      ;;
    --version=*)
      VERSION="${arg#--version=}"
      ;;
    --build=*)
      BUILD_NUMBER="${arg#--build=}"
      ;;
    *)
      echo "Unknown option: $arg (supported: --package, --version=X.Y.Z, --build=N)" >&2
      exit 1
      ;;
  esac
done

echo "[1/4] Checking silent fake media assets..."
mkdir -p "$ROOT_DIR/assets"
if [[ ! -f "$ROOT_DIR/assets/silence.wav" ]]; then
  ffmpeg -y -f lavfi -i anullsrc=r=48000:cl=mono -t 1 -c:a pcm_s16le "$ROOT_DIR/assets/silence.wav" -loglevel error
fi
if [[ ! -f "$ROOT_DIR/assets/black.y4m" ]]; then
  ffmpeg -y -f lavfi -i color=c=black:s=160x120:r=1 -t 1 -pix_fmt yuv420p "$ROOT_DIR/assets/black.y4m" -loglevel error
fi

echo "[2/4] Preparing IsoZoom.app staging bundle (v${VERSION}, build ${BUILD_NUMBER})..."
rm -rf "$STAGE_DIR"
mkdir -p "$MACOS_DIR" "$RES_DIR/assets" "$RES_DIR/bin" "$RES_DIR/engine"
cp "$ROOT_DIR/assets/silence.wav" "$RES_DIR/assets/"
cp "$ROOT_DIR/assets/black.y4m" "$RES_DIR/assets/"
cp "$ROOT_DIR/isozoom" "$RES_DIR/bin/isozoom"
cp "$ROOT_DIR/engine/bootstrap_local_engine.sh" "$RES_DIR/engine/bootstrap_local_engine.sh"
cp "$ROOT_DIR/engine/local_asr_worker.py" "$RES_DIR/engine/local_asr_worker.py"
chmod +x "$RES_DIR/bin/isozoom" "$RES_DIR/engine/bootstrap_local_engine.sh" "$RES_DIR/engine/local_asr_worker.py"

cat > "$STAGE_DIR/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>IsoZoom</string>
    <key>CFBundleExecutable</key>
    <string>IsoZoom</string>
    <key>CFBundleIdentifier</key>
    <string>com.isozoom.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>IsoZoom</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.2</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>IsoZoom 需要「仅系统音频录制」权限，用于将隔离 Zoom 窗口的声音静音并在后台单独录制成音频文件。</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>IsoZoom 仅在你主动点击「临时发言」时临时读取真实麦克风并转发到 BlackHole 2ch，挂机时不会访问麦克风。</string>
    <key>NSCameraUsageDescription</key>
    <string>隔离窗口中的 Zoom 网页版在检测媒体设备时需要摄像头权限声明（默认不会开启摄像头）。</string>
</dict>
</plist>
EOF

echo "[3/4] Compiling Swift sources..."
mkdir -p /tmp/iso_zoom_modcache
swiftc \
  -O \
  -module-cache-path /tmp/iso_zoom_modcache \
  -target arm64-apple-macosx14.2 \
  -framework AppKit \
  -framework SwiftUI \
  -framework Combine \
  -framework AVFoundation \
  -framework CoreAudio \
  "$ROOT_DIR/Sources/ZoomURLConverter.swift" \
  "$ROOT_DIR/Sources/MicBridgeEngine.swift" \
  "$ROOT_DIR/Sources/ChromeManager.swift" \
  "$ROOT_DIR/Sources/ZoomMeetingMonitor.swift" \
  "$ROOT_DIR/Sources/TranscriptionEngine.swift" \
  "$ROOT_DIR/Sources/RecordingLibrary.swift" \
  "$ROOT_DIR/Sources/AudioTapEngine.swift" \
  "$ROOT_DIR/Sources/ControlPanel.swift" \
  "$ROOT_DIR/Sources/MenuBarController.swift" \
  "$ROOT_DIR/Sources/main.swift" \
  -o "$MACOS_DIR/IsoZoom"

echo "[4/4] Code-signing and installing IsoZoom.app atomically..."
codesign --force --deep --sign - --identifier com.isozoom.app "$STAGE_DIR"
codesign --verify --deep --strict "$STAGE_DIR"
rm -rf "$APP_DIR"
mv "$STAGE_DIR" "$APP_DIR"

echo "✅ Build succeeded: $APP_DIR"

if [[ "$PACKAGE_ZIP" == true ]]; then
  DIST_DIR="$ROOT_DIR/dist"
  ZIP_PATH="$DIST_DIR/IsoZoom-${VERSION}-arm64.zip"
  mkdir -p "$DIST_DIR"
  rm -f "$ZIP_PATH"
  ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" "$ZIP_PATH"
  SHA256="$(shasum -a 256 "$ZIP_PATH" | awk '{print $1}')"
  echo "$SHA256  $(basename "$ZIP_PATH")" > "${ZIP_PATH}.sha256"
  echo "📦 Packaged archive: $ZIP_PATH"
  echo "🔒 SHA256: $SHA256"
fi
