#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -O -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}" -o "$out/cala-report-redaction" \
    Sources/Cala/{AppPaths,CrashReporter,CrashSummary,DiagnosticReport,Redactor,ReportLog,TasksCore,Telemetry}.swift \
    Checks/ReportRedaction/main.swift
"$out/cala-report-redaction" "$out"
