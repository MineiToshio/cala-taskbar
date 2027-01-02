#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

case "${1:-}" in
  '') NEXT_PUBLIC_POSTHOG_KEY= npm run build ;;
  --no-build) ;;
  *) echo "Usage: $0 [--no-build]" >&2; exit 2 ;;
esac

export CALA_PLAYWRIGHT_MODULE="${CALA_PLAYWRIGHT_MODULE:-playwright}"
# CALA_ENGINE=webkit runs the browser suites in WebKit (CALA_WEBKIT optionally names
# its executable). production and verify-tokens follow it too; performance,
# verify-mutations and baseline need CDP throttling or tracing and always use Chromium.
engine="${CALA_ENGINE:-chromium}"
case "$engine" in chromium|webkit) ;; *) echo "CALA_ENGINE must be chromium or webkit" >&2; exit 2 ;; esac
export CALA_CHROMIUM_ARGS="${CALA_CHROMIUM_ARGS:-[]}"
scratch=$(mktemp -d "${CALA_TEST_TMPDIR:-${TMPDIR:-$PWD}}/cala-site-tests.XXXXXX")
export TMPDIR="$scratch"
server=
cleanup() {
  if [[ -n "$server" ]]; then
    kill "$server" 2>/dev/null || true
    wait "$server" 2>/dev/null || true
  fi
  rm -rf "$scratch"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Bind and report the OS-assigned port from the same process.
python3 -u - out >"$scratch/server.log" 2>&1 <<'PY' &
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from sys import argv

with ThreadingHTTPServer(('127.0.0.1', 0), partial(SimpleHTTPRequestHandler, directory=argv[1])) as server:
    print(server.server_port, flush=True)
    server.serve_forever()
PY
server=$!
for ((attempt=0; attempt<100; attempt++)); do
  [[ -s "$scratch/server.log" ]] && break
  sleep 0.05
done
IFS= read -r port < "$scratch/server.log" || true
if [[ ! "$port" =~ ^[0-9]+$ ]]; then
  cat "$scratch/server.log" >&2
  echo 'Serving the static export with Playwright request interception.'
  export CALA_PLAYWRIGHT_PACKAGE="$CALA_PLAYWRIGHT_MODULE"
  export CALA_STATIC_EXPORT="$PWD/out"
  export CALA_PLAYWRIGHT_MODULE="$PWD/tests/intercept-export.cjs"
  port=8765
fi
base="http://127.0.0.1:$port"
failures=0
run() {
  local label=$1
  shift
  if "$@"; then
    echo "PASS $label"
  else
    echo "FAIL $label" >&2
    failures=$((failures+1))
  fi
}
run verify-strings python3 tests/verify-strings.py
run finalize-export node tests/finalize-export.cjs
run "installation (/en/, /es/, $engine)" node tests/installation.cjs "$base" "$engine"
run performance node tests/performance.cjs "$base/en/" "$scratch/performance.json"
run "verify-tokens ($engine)" env CALA_ENGINE="$engine" node tests/verify-tokens.cjs "$base/en/"
run verify-mutations env CALA_ENGINE=chromium python3 tests/verify-mutations.py "$base/en/"
run "production ($engine)" node tests/production.cjs "$base" "$engine"

# The touch suite visits both locale routes in one mobile browser context.
run "v12-mobile (/en/, /es/, $engine)" node tests/v12-mobile.cjs "$base/en/" "$engine"
bilingual=' windows edges tour v11-callouts v11-tour-widgets v12-autohide v12-widgets '
dual_routes=' matrix tour-pace v11-hero-frames v12-content v12-privacy-permissions '
for suite in matrix windows edges scroll tour tour-handoff tour-pace \
  v11-hero-frames v11-preview v11-tour-widgets v11-callouts v11-keys v11-features \
  v12-autohide v12-content v12-sizes v12-keys v12-pacing \
  v12-widgets v12-setup v12-privacy-permissions v12-zones-demo; do
  label='/en/'
  if [[ "$dual_routes" == *" $suite "* ]]; then label='/en/, /es/'; fi
  run "$suite ($label, $engine)" node "tests/$suite.cjs" "$base/en/" "$engine"
  if [[ "$bilingual" == *" $suite "* ]]; then
    run "$suite (/es/, $engine)" node "tests/$suite.cjs" "$base/es/" "$engine"
  fi
done
run baseline node tests/baseline.cjs "$base/en/" out "$scratch/baseline.json"
echo "$failures failed"
[[ "$failures" -eq 0 ]]
