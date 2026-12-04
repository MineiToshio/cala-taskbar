#!/bin/zsh
set -euo pipefail

usage() {
    print -u2 'Usage: scripts/backtest-usage-real.sh --cala-history <copy> --cala-cache <copy> --codex-sessions <root> --as-of <ISO8601>'
    exit 2
}

typeset -A args
original=("$@")
while (( $# > 0 )); do
    (( $# >= 2 )) && [[ -n "$2" ]] || usage
    case "$1" in
        --cala-history|--cala-cache|--codex-sessions|--as-of)
            [[ -z "${args[$1]:-}" ]] || usage
            args[$1]="$2" ;;
        *) usage ;;
    esac
    shift 2
done
(( ${#args} == 4 )) || usage
exec "${0:A:h}/backtest-usage.sh" "${original[@]}"
