#!/bin/zsh
set -euo pipefail
PROJECT_DIR="${0:A:h}"
BUILD_DIR="${TOOLS_BUILD_DIR:-$PROJECT_DIR/.build}"
APP_PATH="${TOOLS_APP_PATH:-/Applications/Tools.app}"
APP_PATH="${APP_PATH:A}"
SIGNING_IDENTITY="${TOOLS_SIGNING_IDENTITY:-Apple Development}"
STAGED_APP="$BUILD_DIR/packaging.noindex/Tools.app"

if ! /usr/bin/security find-identity -v -p codesigning | /usr/bin/grep -qF "$SIGNING_IDENTITY"; then
    echo "Нет сертификата подписи «$SIGNING_IDENTITY»." >&2
    echo "Откройте Xcode → Settings → Accounts, добавьте Apple ID и нажмите Manage Certificates → + → Apple Development." >&2
    exit 1
fi

# TOOLS_UNIVERSAL=1 builds for both Apple Silicon and Intel (release.sh uses it).
SWIFT_ARGS=(--package-path "$PROJECT_DIR" --scratch-path "$BUILD_DIR" -c release)
if [[ "${TOOLS_UNIVERSAL:-0}" == 1 ]]; then SWIFT_ARGS+=(--arch arm64 --arch x86_64); fi
swift build "${SWIFT_ARGS[@]}"
BIN_DIR=$(swift build "${SWIFT_ARGS[@]}" --show-bin-path)

rm -rf "$STAGED_APP"
mkdir -p "$STAGED_APP/Contents/MacOS" "$STAGED_APP/Contents/Resources" "$STAGED_APP/Contents/Library/LaunchDaemons"
cp "$BIN_DIR/Tools" "$STAGED_APP/Contents/MacOS/Tools"
cp "$BIN_DIR/SleepHelper" "$STAGED_APP/Contents/MacOS/SleepHelper"
cp "$PROJECT_DIR/Resources/Info.plist" "$STAGED_APP/Contents/Info.plist"
cp "$PROJECT_DIR/Resources/AppIcon.icns" "$STAGED_APP/Contents/Resources/AppIcon.icns"
cp "$PROJECT_DIR/Resources/LaunchDaemons/app.local.Tools.SleepHelper.plist" "$STAGED_APP/Contents/Library/LaunchDaemons/"

# A real signing identity keeps macOS permissions (screen recording, background items)
# stable across rebuilds. The helper is signed first, then the bundle that contains it.
/usr/bin/codesign --force --identifier app.local.Tools.SleepHelper \
    --sign "$SIGNING_IDENTITY" "$STAGED_APP/Contents/MacOS/SleepHelper"
/usr/bin/codesign --force --sign "$SIGNING_IDENTITY" "$STAGED_APP"
/usr/bin/codesign --verify --strict "$STAGED_APP"

# A running executable must not be replaced in place: quit Tools, install, then start it again.
WAS_RUNNING=0
if /usr/bin/pgrep -fx "$APP_PATH/Contents/MacOS/Tools" >/dev/null; then
    WAS_RUNNING=1
    /usr/bin/pkill -TERM -fx "$APP_PATH/Contents/MacOS/Tools" || true
    for _ in {1..50}; do
        /usr/bin/pgrep -fx "$APP_PATH/Contents/MacOS/Tools" >/dev/null || break
        sleep 0.1
    done
    if /usr/bin/pgrep -fx "$APP_PATH/Contents/MacOS/Tools" >/dev/null; then
        echo "Tools не завершился за 5 секунд. Закройте его и повторите build.sh." >&2
        exit 1
    fi
fi
# The helper keeps running under launchd: unlink its old binary instead of overwriting it in place.
# It notices the new file within 30 seconds and restarts itself.
rm -f "$APP_PATH/Contents/MacOS/SleepHelper"
/usr/bin/ditto "$STAGED_APP" "$APP_PATH"
/usr/bin/codesign --verify --strict "$APP_PATH"
echo "Готово: $APP_PATH"
if (( WAS_RUNNING )); then /usr/bin/open "$APP_PATH"; fi
