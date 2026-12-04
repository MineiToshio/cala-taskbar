#!/bin/zsh
set -euo pipefail

usage() {
    print -u2 'Usage: scripts/backtest-usage.sh <sessions-root> [as-of-ISO8601]'
    print -u2 '       scripts/backtest-usage.sh [--codex-sessions <root>] [--cala-history <copy> [--cala-cache <copy>]] [--as-of <ISO8601>] [--format text|ndjson]'
    exit 2
}

sessions='' calaHistory='' cache='' cutoff='' format=text self_check=no
if [[ ${1:-} == --self-check && $# -eq 2 ]]; then
    self_check=yes
    sessions=${2:a}
    cutoff=2026-11-18T00:00:00Z
elif [[ ${1:-} != -* && $# -ge 1 && $# -le 2 ]]; then
    sessions=${1:a}
    cutoff=${2:-}
else
    while (( $# > 0 )); do
        (( $# >= 2 )) && [[ -n "$2" ]] || usage
        case "$1" in
            --codex-sessions) sessions=${2:a} ;;
            --cala-history) calaHistory=${2:a} ;;
            --cala-cache) cache=${2:a} ;;
            --as-of) cutoff="$2" ;;
            --format) format="$2" ;;
            *) usage ;;
        esac
        shift 2
    done
fi
[[ -n "$sessions" || -n "$calaHistory" ]] || usage
[[ -z "$cache" || -n "$calaHistory" ]] || usage
[[ "$format" == text || "$format" == ndjson ]] || usage

cd "${0:A:h}/.."
baselineCommit=2e2f359
baselineHash=$(git rev-parse --verify "${baselineCommit}^{commit}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
historyFlags=(Usage UsageResets UsageWindow UsageJSON UsagePaceHistory UsageForecastTypes UsageCodexBackfill Zstd
              CalendarText AppPaths Config ClaudeStatusLine ModulePlan UsageForecast)

compile() {
    local source_dir=$1 target=$2
    shift 2
    local prepared="$work/${target}-sources"
    mkdir -p "$prepared"
    local unit
    local -a sources
    for unit in "${historyFlags[@]}"; do
        sources+=("$source_dir/${unit}.swift")
    done

    cat "$source_dir/UsageQuotaHistory.swift" Checks/UsageBacktest/HistoryHook.swift.inc > "$prepared/UsageQuotaHistory.swift"
    # The legacy renderer consults the process clock preferences directly. Its temporary copy
    # uses the recorded zone and a fixed 24-hour clock. The v2 formatter takes these as arguments.
    local -a pace_edits
    pace_edits=(-e 's/TimeZone\.current/BacktestClock.zone/g' -e 's/Calendar\.current/BacktestClock.calendar/g')
    if [[ " $* " == *" BACKTEST_LEGACY "* ]]; then
        pace_edits+=(
            -e 's/time\.formatted(\.dateTime\.hour()\.minute())/BacktestClock.clock(time)/'
            -e '/var locale = Locale.Components(locale: .current)/d'
            -e '/locale.languageComponents.languageCode = Locale.LanguageCode(tx("en", "es"))/d'
            -e 's/eta\.formatted(\.dateTime\.weekday(\.wide)\.locale(Locale(components: locale)))/BacktestClock.weekday(eta)/'
        )
    fi
    sed "${pace_edits[@]}" "$source_dir/UsagePace.swift" > "$prepared/UsagePace.swift"
    cat Checks/UsageBacktest/PaceHook.swift.inc >> "$prepared/UsagePace.swift"
    swiftc -whole-module-optimization -module-cache-path "${CALA_MODULE_CACHE:-$work/modules}" "$@" -o "$work/$target" \
        "${sources[@]}" "$prepared"/{UsageQuotaHistory,UsagePace}.swift Checks/UsageBacktest/*.swift
}

newStatus='modelo nuevo no disponible'
currentFlags=()
if rg -q 'struct ForecastTiming' Sources/Cala/UsageForecastTypes.swift; then
    currentFlags+=(-D BACKTEST_NEW)
    newStatus='v2'
    if rg -q 'static func forecastLine\(' Sources/Cala/UsagePace.swift; then
        currentFlags+=(-D BACKTEST_NEW_LINE)
        if rg -q 'capConfirmed: Bool = false' Sources/Cala/UsagePace.swift; then
            currentFlags+=(-D BACKTEST_NEW_CAP)
        fi
    else
        newStatus='v2 · línea de producción pendiente'
    fi
elif [[ "$self_check" == yes ]]; then
    currentFlags+=(-D BACKTEST_LEGACY)
fi
optimization=-O
if [[ "$self_check" == yes ]]; then optimization=-Onone; fi
compile Sources/Cala current "$optimization" "${currentFlags[@]}"

if [[ -n "$calaHistory" ]]; then
    cp -RL "$calaHistory" "$work/cala-current"
    if [[ -n "$cache" ]]; then
        cp "$cache" "$work/usage-cache.json"
        cache="$work/usage-cache.json"
    fi
    # Each production loader gets its own disposable copy, including the scanner.
    cp -R "$work/cala-current" "$work/cala-plan"
    cp -R "$work/cala-current" "$work/cala-baseline"
fi
planHistory='' currentHistory='' baselineHistory=''
if [[ -n "$calaHistory" ]]; then
    planHistory="$work/cala-plan"
    currentHistory="$work/cala-current"
    baselineHistory="$work/cala-baseline"
fi

"$work/current" prepare "$work" "$planHistory" "$cache" "$sessions" "$cutoff"
if [[ "$self_check" == yes ]]; then
    "$work/current" check Checks/UsageBacktest/baseline-v1.ndjson "$baselineHash"
    "$work/current" evaluate baseline "$baselineHash" "$work/plan.ndjson" "$currentHistory" > "$work/old.ndjson"
    "$work/current" evaluate new "$baselineHash" "$work/plan.ndjson" "$currentHistory" > "$work/new.ndjson"
    "$work/current" report "$work" "$baselineHash" "$newStatus"
    exit
fi

mkdir "$work/pinned"
git archive "$baselineHash" Sources/Cala | tar -xf - -C "$work/pinned"
compile "$work/pinned/Sources/Cala" baseline -O -D BACKTEST_LEGACY
"$work/baseline" evaluate baseline "$baselineHash" "$work/plan.ndjson" "$baselineHistory" > "$work/old.ndjson"
"$work/current" evaluate new "$baselineHash" "$work/plan.ndjson" "$currentHistory" > "$work/new.ndjson"

if [[ "$format" == ndjson ]]; then
    print -u2 -- "Nuevo: $newStatus"
    cat "$work/old.ndjson" "$work/new.ndjson"
else
    "$work/current" report "$work" "$baselineHash" "$newStatus"
fi
