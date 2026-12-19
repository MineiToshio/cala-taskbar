#!/bin/zsh
set -eu
if (( $# > 0 )); then
    if [[ "$1" == --backtest && $# -eq 2 && -x "${0:A:h}/backtest-usage.sh" ]]; then
        exec "${0:A:h}/backtest-usage.sh" "$2"
    fi
    print -u2 'Usage: scripts/check-usage.sh [--backtest <sessions-root>]'
    exit 2
fi
cd "$(dirname "$0")/.."
python3 Checks/UsagePace/passive-claude.py

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -O -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}" -o "$out/cala-usage" \
    Sources/Cala/{Usage,UsageClaudeRenewal,UsageResets,UsagePace,UsageWindow,UsageJSON,UsagePaceHistory,UsageForecastTypes,UsageQuotaHistory,UsageCodexBackfill,Zstd,UsageForecast}.swift \
    Sources/Cala/{CalendarText,AppPaths,Config,WeatherCore,ClaudeStatusLine,ModulePlan}.swift \
    Checks/UsagePace/{main,Resets,ClaudeRenewal}.swift
"$out/cala-usage" "$out"
