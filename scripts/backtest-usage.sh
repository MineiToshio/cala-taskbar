#!/bin/zsh
set -euo pipefail

usage() {
    print -u2 'Usage: scripts/backtest-usage.sh <sessions-root> [as-of-ISO8601]'
    print -u2 '       scripts/backtest-usage.sh [--codex-sessions <root>] [--cala-history <copy> [--cala-cache <copy>]] [--as-of <ISO8601>] [--format text|ndjson|summary] [--summary-output <path>]'
    print -u2 'Set CALA_BACKTEST_ZONE to override the local timezone for Codex rollouts.'
    exit 2
}

sessions='' calaHistory='' cache='' cutoff='' format=text self_check=no summary=''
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
            --summary-output) summary=${2:a} ;;
            *) usage ;;
        esac
        shift 2
    done
fi
[[ -n "$sessions" || -n "$calaHistory" ]] || usage
[[ -z "$cache" || -n "$calaHistory" ]] || usage
[[ "$format" == text || "$format" == ndjson || "$format" == summary ]] || usage

cd "${0:A:h}/.."
# Release checks run in a copy without .git; they pass the real repository in CALA_BACKTEST_REPO.
repo=${CALA_BACKTEST_REPO:-.}
baselineCommit=2e2f359
baselineHash=$(git -C "$repo" rev-parse --verify "${baselineCommit}^{commit}")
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
    # Config in the current build includes weather settings. The pinned baseline predates them.
    if [[ -f "$source_dir/WeatherCore.swift" ]]; then sources+=("$source_dir/WeatherCore.swift"); fi
    if [[ -f "$source_dir/UsageClaudeRenewal.swift" ]]; then sources+=("$source_dir/UsageClaudeRenewal.swift"); fi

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
    if [[ "$target" == current && "$newStatus" == *'adaptación temporal'* ]]; then
        # The merged first-round UI predates this enum case. Use its existing undated-risk copy and fitting.
        sed -i '' '/^            case \.nearReset:$/i\
            case .riskWithoutTime:\
                return fitted([tx("May run out before reset · timing uncertain", "Podría agotarse antes del reinicio · hora incierta"), summary],\
                              tone: .normal, detail: detail, accessible: summary + ". " + estimate)
' "$prepared/UsagePace.swift"
    fi
    cat Checks/UsageBacktest/PaceHook.swift.inc >> "$prepared/UsagePace.swift"
    swiftc -whole-module-optimization -module-cache-path "${CALA_MODULE_CACHE:-$work/modules}" "$@" -o "$work/$target" \
        "${sources[@]}" "$prepared"/{UsageQuotaHistory,UsagePace}.swift Checks/UsageBacktest/*.swift
}

newStatus='v2 · formateador de producción'
if ! grep -Eq 'case .*riskWithoutTime' Sources/Cala/UsagePace.swift; then
    newStatus='v2 · formateador de producción y adaptación temporal de riesgo sin hora'
fi
optimization=-O
if [[ "$self_check" == yes ]]; then optimization=-Onone; fi
compile Sources/Cala current "$optimization" -D BACKTEST_NEW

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
mkdir "$work/pinned"
git -C "$repo" archive "$baselineHash" Sources/Cala | tar -xf - -C "$work/pinned"
compile "$work/pinned/Sources/Cala" baseline "$optimization" -D BACKTEST_LEGACY
if [[ "$self_check" == yes ]]; then
    for evaluator in baseline current; do
        "$work/$evaluator" check Checks/UsageBacktest/baseline-v1.ndjson "$baselineHash"
    done
fi
"$work/baseline" evaluate baseline "$baselineHash" "$work/plan.ndjson" "$baselineHistory" > "$work/old.ndjson"
"$work/current" evaluate new "$baselineHash" "$work/plan.ndjson" "$currentHistory" > "$work/new.ndjson"

if [[ "$format" == ndjson ]]; then
    print -u2 -- "Nuevo: $newStatus"
    cat "$work/old.ndjson" "$work/new.ndjson"
else
    "$work/current" report "$work" "$baselineHash" "$newStatus" "$format" "$summary"
fi
