#!/bin/zsh
set -euo pipefail

usage() {
    print -u2 'Usage: scripts/backtest-usage-real.sh --cala-history <copy> --cala-cache <copy> --codex-sessions <root> --as-of <ISO8601> [--summary-output <path>]'
    exit 2
}

typeset -A args
original=("$@")
while (( $# > 0 )); do
    (( $# >= 2 )) && [[ -n "$2" ]] || usage
    case "$1" in
        --cala-history|--cala-cache|--codex-sessions|--as-of|--summary-output)
            [[ -z "${args[$1]:-}" ]] || usage
            args[$1]="$2" ;;
        *) usage ;;
    esac
    shift 2
done
for required in --cala-history --cala-cache --codex-sessions --as-of; do
    [[ -n "${args[$required]:-}" ]] || usage
done
export CALA_BACKTEST_ZONE="${CALA_BACKTEST_ZONE:-America/Lima}"
exec "${0:A:h}/backtest-usage.sh" "${original[@]}"
