"""Fail closed on edits to the reviewed spawn paths. Run from any directory."""
import hashlib
from pathlib import Path
import re


def fail(path, source, offset, message):
    line = source.count("\n", 0, offset) + 1
    raise SystemExit(f"FAIL {path}:{line}: {message}")


root = Path(__file__).resolve().parents[2]
sources = root / "Sources/Cala"
usage = sources / "Usage.swift"
coordinator = sources / "UsageClaudeRenewal.swift"


def audit(file, source):
    path = file.relative_to(root)
    # Remove whole comment lines only. Keep whitespace within string literals intact.
    source = re.sub(r"(?m)^[ \t]*//[^\n]*", lambda m: " " * len(m[0]), source)

    def check_section(pattern, digest, label):
        matches = list(re.finditer(pattern, source, re.M | re.S))
        if len(matches) != 1:
            fail(path, source, 0, f"expected exactly one {label}")
        section = matches[0]
        body = "\n".join(line.strip() for line in section[0].splitlines() if line.strip())
        if hashlib.sha256(body.encode()).hexdigest() != digest:
            fail(path, source, section.start(), f"review changes to {label} before updating its audit digest")
        return section

    def erase(section):
        return source[:section.start()] + re.sub(r"[^\n]", " ", section[0]) + source[section.end():]

    if file == usage:
        # Pin the entire subprocess gateway. Checking a few assignments misses argument
        # mutations, alternate runners, extra signals and calls through function aliases.
        gateway = check_section(r"^enum UsageProcess \{.*?^\}", "6346531261d70da23210ffebe7be209fe28a5617906904faa03344a421285733", "UsageProcess")
        command = 'let arguments = [executable, "-p", "ok", "--model", "haiku", "--max-turns", "1", "--tools", ""]'
        if gateway[0].count(command) != 1 or gateway[0].count("posix_spawn(") != 1:
            fail(path, source, gateway.start(), "expected exactly one Claude renewal command")
        source = erase(gateway)
        caller = check_section(r"^ +claudeRenewal\.renew\(read:.*?^ +\}\)$", "3193d5d52c4e4654b692ef403b762975778b2ad9f3b7245ce0044ccf66112594", "renewal call")
        fetch = re.search(r"^    private func fetch\(.*?^    \}", source, re.M | re.S)
        if not fetch or not fetch.start() < caller.start() < fetch.end():
            fail(path, source, caller.start(), "Claude may only launch from the usage fetch")
        source = erase(caller)
        expected = [
            'UsageProcess.readClaudeKeychain(service: service, account: account, cancel: cancel)',
            'UsageProcess.codexRPC(executable, request: request, timeout: 15, environment: processEnvironment, cancel: run)',
            'UsageProcess.codexRPC(executable, request: request, timeout: 10, environment: environment, cancel: cancel)',
            'UsageProcess.codexSchema(executable, directory: directory, environment: environment, cancel: cancel)',
        ]
        for call in expected:
            if source.count(call) != 1:
                fail(path, source, 0, f"missing or repeated call to {call.split('(')[0]}")
            source = source.replace(call, " " * len(call))
    if file == coordinator:
        section = check_section(r"^    func renew\(.*?^    \}", "bf680dae491932e312c80fbe70b0dcef6b71cd4c04c09181cdcaafc4be8a1970", "locking and launch sequence")
        source = erase(section)

    match = re.search(r"\brenewClaudeCredential\b|\bUsageProcess\s*\.\s*(?:run|codexRPC|codexSchema|readClaudeKeychain)\b", source)
    if match:
        fail(path, source, match.start(), "unexpected subprocess gateway reference")
    if not file.name.startswith("Usage") and file.name != "ClaudeStatusLine.swift":
        return
    match = re.search(
        r'\b(?:Process|NSTask|ToolProcess|LoginEnvironment|posix_spawnp?|exec[lv][ep]*|popen|fork|vfork|'
        r'loginEnvironment|loadLoginEnvironment|SIGKILL|SIGTERM)\b|'
        r'\.\s*(?:run(?=\s*\()|launch|renew|terminate|interrupt|openApplication)\b|'
        r'\b(?:system\s*\((?!\s*size:)|(?:kill|launch)\s*\()|(?<!#!)/(?:s?bin)/(?:zsh|bash|fish|sh)\b|--version', source
    )
    if match:
        fail(path, source, match.start(), "unexpected process, shell or version probe in usage")


for file in sorted(set(sources.rglob("*.swift")) | {usage, coordinator}):
    audit(file, file.read_text(encoding="utf-8"))

print("PASS Claude usage subprocess audit")
