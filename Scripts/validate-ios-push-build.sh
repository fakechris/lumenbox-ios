#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_ROOT="${BUILD_ROOT:-$ROOT/.build/inv2249-ios-push}"
PROJECT_DIR="$BUILD_ROOT/generated"
PROJECT_PATH="$PROJECT_DIR/LumenBox.xcodeproj"
PROJECT_SPEC="$BUILD_ROOT/project.yml"

mkdir -p "$PROJECT_DIR" "$BUILD_ROOT/App" "$BUILD_ROOT/Extensions/NotificationService" "$BUILD_ROOT/Extensions/ShareExtension"
sed \
    -e "s|^    path: \\.$|    path: $ROOT|" \
    -e "s|^      path: App/|      path: $BUILD_ROOT/App/|" \
    -e "s|^      path: Extensions/|      path: $BUILD_ROOT/Extensions/|" \
    "$ROOT/project.yml" >"$PROJECT_SPEC"
if ! xcodegen generate --spec "$PROJECT_SPEC" --project "$PROJECT_DIR" --project-root "$ROOT" >"$BUILD_ROOT/xcodegen.log" 2>&1; then
    printf 'FAIL xcodegen\n'
    rg -n 'error:|warning:|Error:' "$BUILD_ROOT/xcodegen.log" | tail -40 || true
    exit 1
fi
printf 'PASS xcodegen\n'

run_build() {
    local name="$1"
    shift
    local log="$BUILD_ROOT/$name.log"
    if "$@" >"$log" 2>&1; then
        printf 'PASS %s\n' "$name"
    else
        local status=$?
        printf 'FAIL %s (exit %s)\n' "$name" "$status"
        rg -n 'error:|warning:|Error:|BUILD FAILED|ARCHIVE FAILED' "$log" | tail -50 || true
        return "$status"
    fi
}

run_build simulator-build xcodebuild \
    -project "$PROJECT_PATH" \
    -scheme LumenBox \
    -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$BUILD_ROOT/DerivedDataSimulator" \
    CODE_SIGNING_ALLOWED=NO \
    build

run_build unsigned-archive xcodebuild \
    -project "$PROJECT_PATH" \
    -scheme LumenBox \
    -destination 'generic/platform=iOS' \
    -archivePath "$BUILD_ROOT/LumenBox-unsigned.xcarchive" \
    -derivedDataPath "$BUILD_ROOT/DerivedDataArchive" \
    CODE_SIGNING_ALLOWED=NO \
    archive

app="$BUILD_ROOT/LumenBox-unsigned.xcarchive/Products/Applications/LumenBox.app"
test "$(plutil -extract CFBundleIcons.CFBundlePrimaryIcon.CFBundleIconName raw "$app/Info.plist")" = AppIcon
test -s "$app/Assets.car"
printf 'PASS archived app icon\n'

"$ROOT/Scripts/archive-release-symbols.sh" "$BUILD_ROOT/LumenBox-unsigned.xcarchive" "$BUILD_ROOT/private-symbols"
printf 'PASS matching release dSYMs\n'
