#!/bin/zsh
# Compile the real views into a standalone offscreen fixture executable.
set -euo pipefail
cd "${0:A:h}/../.."
if (( $# != 1 )); then
    print -u2 "Usage: $0 <output-directory>"
    exit 2
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export CALA_WEATHER_CHECK_SUPPORT="$work/support"
mkdir -p "$CALA_WEATHER_CHECK_SUPPORT/Cala"
cat > "$CALA_WEATHER_CHECK_SUPPORT/Cala/config.json" <<'JSON'
{"language":"es","theme":"system","weatherLocationMode":"manual","weatherCity":{"name":"Surquillo","latitude":-12.12,"longitude":-77.02},"trayLayout":{"__t_weather":"bar"}}
JSON

# Include the declarations in main.swift, then substitute a fixture entry point before Cala's startup.
sed '/^if CommandLine.arguments.contains("--snapshot-docker")/,$d' Sources/Cala/main.swift > "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'
_ = NSApplication.shared
try MainActor.assumeIsolated {
    try WeatherSnapshots.run(output: URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
}
SWIFT
sed 's#FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)\[0\]#URL(fileURLWithPath: ProcessInfo.processInfo.environment["CALA_WEATHER_CHECK_SUPPORT"]!, isDirectory: true)#' \
    Sources/Cala/AppPaths.swift > "$work/AppPaths.swift"
files=(${(f)"$(find Sources/Cala -type f -name '*.swift' ! -name '.*' \
    ! -path Sources/Cala/main.swift ! -path Sources/Cala/AppPaths.swift | LC_ALL=C sort)"})
sdk=${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}
flags=()
if [[ "${CALA_WEATHER_CHECK_NESTED_SANDBOX:-1}" == 0 ]]; then
    flags+=(-Xfrontend -disable-sandbox)
fi
swiftc "${flags[@]}" -sdk "$sdk" -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "${CALA_MODULE_CACHE:-$work/modules}" -whole-module-optimization -num-threads 4 \
    -framework OpenDirectory -o "$work/weather-snapshots" \
    "$work/main.swift" "$work/AppPaths.swift" Checks/Weather/Snapshots.swift "${files[@]}"
"$work/weather-snapshots" "$1" -AppleShowScrollBars Always
