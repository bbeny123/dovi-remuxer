#!/bin/bash
set -euo pipefail
unset CDPATH

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
build_root="$repo_dir/.build"
build_configuration=debug

usage() {
    printf 'Usage: bash Tools/build.sh [--release] [--build-root DIR]\n'
}

while (( $# )); do
    case "$1" in
        --release)
            build_configuration=release
            shift
            ;;
        --build-root)
            if [[ $# -lt 2 || -z "$2" || "$2" == -* ]]; then
                printf '%s\n' '--build-root requires a directory.' >&2
                exit 2
            fi
            build_root="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            printf 'Unknown argument: %s\n' "$1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

release_text="$(< "$repo_dir/Sources/DoviRemuxerCore/Resources/Release.txt")"
if [[ ! "$release_text" =~ ^[[:space:]]*([1-9][0-9]*)[[:space:]]*$ ]]; then
    printf '%s\n' 'Release.txt must contain a positive integer.' >&2
    exit 1
fi
app_release="${BASH_REMATCH[1]}"
mkdir -p "$build_root"
build_root="$(cd "$build_root" && pwd)"
export CLANG_MODULE_CACHE_PATH="$build_root/modules"
build_args=(
    --package-path "$repo_dir"
    --cache-path "$build_root/cache"
    --config-path "$build_root/config"
    --security-path "$build_root/security"
    --scratch-path "$build_root/build"
    --arch arm64 --disable-sandbox --disable-index-store
    -c "$build_configuration"
)
if [[ "$build_configuration" == release ]]; then
    build_args+=(-debug-info-format none -Xlinker -x)
    swift build "${build_args[@]}" --product dovi_remuxer
    swift build "${build_args[@]}" --product DoviRemuxerProcess
else
    mkdir -p "$build_root/localization"
    build_args+=(
        -Xswiftc -emit-localized-strings
        -Xswiftc -emit-localized-strings-path -Xswiftc "$build_root/localization"
    )
    swift build "${build_args[@]}"
fi

bin_dir="$(swift build "${build_args[@]}" --show-bin-path)"
app_name="Dovi Remuxer.app"
app="$build_root/$app_name"
stage="$(mktemp -d "$build_root/.packaging.XXXXXXXX")"
staged_app="$stage/$app_name"
previous_app="$stage/previous/$app_name"

clean_stage() {
    if [[ -e "$previous_app" || -L "$previous_app" ]] && [[ ! -e "$app" && ! -L "$app" ]]; then
        if ! mv "$previous_app" "$build_root/"; then
            printf 'Previous app is still at %s\n' "$previous_app" >&2
            return
        fi
    fi
    rm -rf "$stage"
}
trap clean_stage EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

app_plist="$staged_app/Contents/Info.plist"
executables="$staged_app/Contents/MacOS"
resources="$staged_app/Contents/Resources"
core_bundle="DoviRemuxer_DoviRemuxerCore.bundle"
mkdir -p "$executables" "$resources"
cp "$bin_dir/dovi_remuxer" "$executables/"
cp "$bin_dir/DoviRemuxerProcess" "$executables/dovi_remuxer_process"
cp "$repo_dir/Resources/AppIcon.icns" "$resources/"
cp -R "$bin_dir/$core_bundle" "$resources/"
cp "$repo_dir/Tools/Info.plist" "$app_plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $app_release.0.0" \
    -c "Add :CFBundleVersion string $app_release" \
    -c "Add :CFBundleLocalizations array" "$app_plist"
for localization in "$resources/$core_bundle/"*.lproj; do
    locale_name="${localization##*/}"
    locale_name="${locale_name%.lproj}"
    /usr/libexec/PlistBuddy -c "Add :CFBundleLocalizations: string $locale_name" "$app_plist"
done
codesign --force --sign - "$executables/dovi_remuxer_process"
codesign --force --sign - "$staged_app"
cp "$bin_dir/DoviRemuxerProcess" "$bin_dir/dovi_remuxer_process"

if [[ -e "$app" || -L "$app" ]]; then
    mkdir "$stage/previous"
    mv "$app" "$stage/previous/"
fi
mv "$staged_app" "$build_root/"

printf 'GUI: %s\n' "$app"
if [[ "$build_configuration" != release ]]; then
    printf 'Integration driver: %s\nChecks: %s\n' \
        "$bin_dir/DoviRemuxerIntegrationDriver" "$bin_dir/DoviRemuxerCoreChecks"
fi
