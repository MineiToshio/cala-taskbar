#!/bin/zsh
# Compile the real views and controller with a standalone entry point, as in Checks/Weather/render.sh.
set -euo pipefail
harness="${0:A:h}"
cd "$harness/../.."
mode=after
if (( $# == 3 )) && [[ "$1" == --before ]]; then
    mode=before
    cd "$2"
    shift 2
fi
if (( $# != 1 )); then
    print -u2 "Usage: $0 [--before <main-source-directory>] <output-directory>"
    exit 2
fi
output="${1:A}"
mkdir -p "$output"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/home/Library/Preferences"
export CALA_PROJECTS_CHECK_SUPPORT="$work/support"
mkdir -p "$CALA_PROJECTS_CHECK_SUPPORT/Cala"
print '{"language":"es","theme":"snow"}' > "$CALA_PROJECTS_CHECK_SUPPORT/Cala/config.json"

sed '/^if CommandLine.arguments.contains("--snapshot-docker")/,$d' Sources/Cala/main.swift > "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'
_ = NSApplication.shared
do {
    try MainActor.assumeIsolated {
        try ProjectsSnapshots.run(output: URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
        // SETTINGS_SNAPSHOTS
    }
} catch {
    fputs("Projects snapshot failed: \(error)\n", stderr)
    exit(1)
}
SWIFT
sed 's#FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)\[0\]#URL(fileURLWithPath: ProcessInfo.processInfo.environment["CALA_PROJECTS_CHECK_SUPPORT"]!, isDirectory: true)#' \
    Sources/Cala/AppPaths.swift > "$work/AppPaths.swift"

# Everything staged here is fixture-only. In both modes use the real layout and fit(),
# set synthetic screen metrics, and keep the window outside the display.
if [[ "$mode" == before ]]; then
    # Record the natural layout just before main's retained minHeight modifier.
    sed '/^        \.frame(minHeight: minimumHeight, alignment: .top)/i\
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) {\
            if ProjectsSnapshots.activeSource == fixtureSource { ProjectsSnapshots.naturalHeight = $0 }\
        }\
' Sources/Cala/Flyout.swift > "$work/Flyout.swift"
else
    # Use manual clocks for the license and the resize, and fire the real timer
    # callback explicitly. AppKit and SwiftUI still lay out the actual flyout.
    sed -E -e '/shrinkUntil = ProcessInfo|>= shrinkUntil/s/ProcessInfo.processInfo.systemUptime/FlyoutController.fixtureInputTime/' \
        -e '/let began = ProcessInfo|let progress = min\(1,/s/ProcessInfo.processInfo.systemUptime/FlyoutController.fixtureAnimationTime/' \
        -e '/^ *&& !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion$/d' \
        -e 's/^        RunLoop\.main\.add\(timer, forMode: \.common\)$/        \/\/ The fixture fires resizeTimer manually./' \
        Sources/Cala/Flyout.swift > "$work/Flyout.swift"
    if [[ "$(/usr/bin/grep -c 'FlyoutController.fixtureInputTime' "$work/Flyout.swift")" != 2 ||
          "$(/usr/bin/grep -c 'FlyoutController.fixtureAnimationTime' "$work/Flyout.swift")" != 2 ]] ||
       ! /usr/bin/grep -q 'The fixture fires resizeTimer manually.' "$work/Flyout.swift"; then
        print -u2 'The fixture clock substitutions no longer match Flyout.swift'
        exit 1
    fi
fi
sed -i '' -e '/^        let readingMail =/i\
        let fixtureSource = ProjectsSnapshots.Source(model: ObjectIdentifier(fm), token: fm.token)\
' -e '/^        \.coordinateSpace(name: "flyout")$/a\
        .environment(\\.projectsFixtureSource, fixtureSource)\
' "$work/Flyout.swift"
cat >> "$work/Flyout.swift" <<'SWIFT'

extension FlyoutController {
    func openProjectsFixture(barTop: CGFloat, room: CGFloat, budget: CGFloat, appearance: NSAppearance.Name = .aqua) {
        let visibleHeight = budget + 90
        let visibleFrame = NSRect(x: -10_000, y: barTop + room + 14 - visibleHeight, width: 2_000, height: visibleHeight)
        #if PROJECTS_BEFORE
        self.barTop = barTop
        centerX = -9_000
        screenFrame = visibleFrame
        fm.availableHeight = max(300, visibleFrame.height - 90)
        fm.roomAboveBar = max(0, visibleFrame.maxY - barTop - 14)
        fm.fromMore = false
        fm.minHeight = 0
        fm.kind = trayProjects
        fm.token += 1
        fit()
        #else
        preparePresentation(kind: trayProjects, barTop: barTop, centerX: visibleFrame.midX,
                            screenFrame: visibleFrame, visibleFrame: visibleFrame)
        #endif
        panel.appearance = NSAppearance(named: appearance)
        panel.orderFrontRegardless()
    }

    var projectsHost: NSView { host }
    var projectsRefitQueued: Bool { refitQueued }

    #if !PROJECTS_BEFORE
    static var fixtureInputTime: TimeInterval = 10
    static var fixtureAnimationTime: TimeInterval = 10

    static func expireFixtureInteraction() { fixtureInputTime += 1 }

    func advanceFixtureAnimation(by interval: TimeInterval) {
        Self.fixtureAnimationTime += interval
        resizeTimer?.fire()
    }

    var projectsIsAnimating: Bool { resizeTimer != nil }
    var projectsOpeningFinished: Bool { firstFitCompletedFor == fm.token }
    #endif

    @MainActor var projectsNaturalHeight: CGFloat {
        #if PROJECTS_BEFORE
        ProjectsSnapshots.naturalHeight
        #else
        host.fittingSize.height
        #endif
    }
}
SWIFT

# Observe the measured scroll document and the height actually applied to its
# layout. Their agreement marks the current tab and snapshot ready to capture.
sed -e '/^struct ProjectsPane: View {/a\
    @Environment(\\.projectsFixtureSource) private var fixtureSource\
' -e '/of: { \$0.size.height }) { contentHeight = \$0 }$/a\
                    .onGeometryChange(for: ProjectsSnapshots.Rows.self, of: {\
                        ProjectsSnapshots.Rows(tab: tab.title, repos: snapshot.projects.count, height: $0.size.height)\
                    }) { if ProjectsSnapshots.activeSource == fixtureSource { ProjectsSnapshots.measuredRows = $0 } }\
' -e '/^ *footer(now: now)$/a\
                    .onGeometryChange(for: ProjectsSnapshots.Layout.self, of: {\
                        ProjectsSnapshots.Layout(rows: .init(tab: tab.title, repos: snapshot.projects.count, height: contentHeight),\
                                                 footer: $0.frame(in: .named("flyout")))\
                    }) { if ProjectsSnapshots.activeSource == fixtureSource { ProjectsSnapshots.appliedLayout = $0 } }\
' Sources/Cala/ProjectsViews.swift > "$work/ProjectsViews.swift"
if [[ "$mode" == after ]]; then
    sed -i '' -e 's/Rows(tab: tab.title,/Rows(tab: tab?.title ?? "",/' \
        -e 's/rows: .init(tab: tab.title,/rows: .init(tab: tab?.title ?? "",/' \
        -e '/^ *\.accessibilityAddTraits(selected ? \.isSelected : \[\])$/a\
                .onAppear { if ProjectsSnapshots.activeSource == fixtureSource { ProjectsSnapshots.tabActions[choice.title] = select } }\
' -e '/^ *\.accessibilityValue(isOpen ? tx(/a\
            .onAppear { if ProjectsSnapshots.activeSource == fixtureSource { ProjectsSnapshots.rowActions[id] = toggle } }\
' -e '/^ *\.accessibilityValue(open ? tx(/a\
                .onAppear { if ProjectsSnapshots.activeSource == fixtureSource { ProjectsSnapshots.rowActions["domains|" + project.id] = toggleDomains } }\
' "$work/ProjectsViews.swift"
    if [[ "$(/usr/bin/grep -c 'rowActions\["domains|"' "$work/ProjectsViews.swift")" != 1 ]]; then
        print -u2 'The Vercel domains hook no longer matches ProjectsViews.swift'
        exit 1
    fi
fi

# Disable clone discovery in the fixture process. The service is never started.
sed '/func localClones() async -> \[String: String\] {/a\
        guard store != nil else { return [:] }\
' Sources/Cala/ProjectsService.swift > "$work/ProjectsService.swift"
cat >> "$work/ProjectsService.swift" <<'SWIFT'

extension ProjectsService {
    func publishFixture(_ value: ProjectsSnapshot, now: Date) {
        display = Display(status: .connected("fixture"), updatedAt: now)
        snapshot = value
    }

    #if !PROJECTS_BEFORE
    func publishNeonOnlyFixture(githubStatus: ProjectsGitHubStatus = .missing) {
        display = Display(status: githubStatus)
        connections = [:]
        snapshot = ProjectsSnapshot()
        publishTokenState(.missing, for: .vercel)
    }

    func publishVercelTokenFixture() {
        publishTokenState(.stored, for: .vercel)
    }
    #endif
}
SWIFT

files=(${(f)"$(/usr/bin/find Sources/Cala -type f -name '*.swift' | /usr/bin/grep -Ev '^Sources/Cala/(main|AppPaths|Flyout|ProjectsService|ProjectsViews)\.swift$')"})
if [[ "$mode" == after ]]; then
    # Fixture copies cannot run the Neon CLI or even look up an installation.
    /usr/bin/sed -i '' 's/^    let neon = NeonQuotaStore()$/    let neon = NeonQuotaStore.fixture()/' "$work/ProjectsService.swift"
    if ! /usr/bin/grep -q '^    let neon = NeonQuotaStore.fixture()$' "$work/ProjectsService.swift"; then
        print -u2 'The Neon guard no longer matches ProjectsService.swift'
        exit 1
    fi
    cp Sources/Cala/NeonQuotaStore.swift "$work/NeonQuotaStore.swift"
    cat >> "$work/NeonQuotaStore.swift" <<'SWIFT'

extension NeonQuotaStore {
    static func fixture() -> NeonQuotaStore {
        // The staged AppPaths points ConfigStore at the same isolated preferences used by Settings.
        NeonQuotaStore(config: ConfigStore.shared, defaults: .standard, now: Date.init,
                       read: { _, _ in preconditionFailure("Unexpected Neon read") },
                       locateOnDisk: { preconditionFailure("Unexpected Neon tool lookup") },
                       isExecutable: { _ in preconditionFailure("Unexpected Neon executable check") })
    }

    func publishFixture(_ snapshot: NeonQuota.Snapshot?, now: Date, connected: Bool = true,
                        problem: NeonProblem? = nil, toolName: String? = "neonctl",
                        connecting: Bool = false, refreshing: Bool = false, checked: Bool = true) {
        precondition(!active && worker == nil && toolCheck == nil, "The Neon fixture must stay idle")
        config.config.neonConnected = connected
        self.connected = connected
        self.snapshot = snapshot
        self.problem = problem
        self.toolName = toolName
        self.connecting = connecting
        self.refreshing = refreshing
        toolChecked = checked
        updateBar(at: now)
    }
}
SWIFT
    files=(${files:#Sources/Cala/NeonQuotaStore.swift} "$work/NeonQuotaStore.swift")

    cp Sources/Cala/VercelTabStore.swift "$work/VercelTabStore.swift"
    cat >> "$work/VercelTabStore.swift" <<'SWIFT'

extension VercelTabStore {
    /// Seeds every read so the tab never starts a fetch (and so never asks the Keychain for the token).
    func publishFixture(_ value: VercelCore.Directory, details: [String: DetailRead], billing: [String: BillingRead], now: Date) {
        // Freshness is measured from the moment of publishing, not from the start of the run: a slow run would
        // otherwise age the fixture past 120 s and let the tab start a real read (a Keychain access).
        let stamp = Date()
        reset(hasToken: true)
        directory = value
        updatedAt = now
        lastAttempt = stamp
        self.details = details.mapValues { read in
            var read = read
            read.attemptedAt = stamp
            return read
        }
        self.billing = billing.mapValues { read in
            var read = read
            read.attemptedAt = stamp
            return read
        }
    }

    var fixtureIdle: Bool { directoryTask == nil && detailTasks.isEmpty && billingTasks.isEmpty }

    /// Publishes one project's detail as already read, so the project screen starts no read.
    func publishFixtureDetail(_ id: String, _ read: DetailRead) {
        var read = read
        read.attemptedAt = Date()
        details[id] = read
    }

    func publishFixtureRateLimit(retryAt: Date) {
        rateLimit = VercelCore.RateLimit(retryAt: retryAt)
    }
}
SWIFT
    files=(${files:#Sources/Cala/VercelTabStore.swift} "$work/VercelTabStore.swift")

    # Project icons: seeded links and images drawn in code. The store is never started, so it reads no cache
    # folder and fetches nothing.
    cp Sources/Cala/ProjectIconStore.swift "$work/ProjectIconStore.swift"
    cat >> "$work/ProjectIconStore.swift" <<'SWIFT'

extension ProjectIconStore {
    /// Seeds links and images through the real normalization, without start(): no disk and no network.
    func publishFixture(links: [ProjectIconCore.Link], images: [String: NSImage], directory: URL) {
        Self.directoryOverride = directory
        setLinks(Dictionary(uniqueKeysWithValues: links.map { ($0.projectID, $0) }))
        entries.removeAll()
        icons.removeAll()
        for link in links {
            guard let avatar = link.avatar, let source = images[link.projectID] else { continue }
            if let normalized = Self.normalize(source), let image = NSImage(data: normalized.png) {
                entries[link.projectID] = Entry(avatar: avatar, file: nil, traits: normalized.traits)
                icons[link.projectID] = Icon(image: image, traits: normalized.traits)
            } else {
                // Rejected (blank): the row shows its initials, as after a real rejected fetch.
                entries[link.projectID] = Entry(avatar: avatar, rejected: true)
            }
        }
        revision += 1
    }

    var fixtureIdle: Bool { !started && tasks.isEmpty && preloadTask == nil && session == nil }
}
SWIFT
    files=(${files:#Sources/Cala/ProjectIconStore.swift} "$work/ProjectIconStore.swift")
fi

# The harness never reads the real Keychain: in its copy of ProjectsKeychain.swift the token read and the save
# throw, and the presence probe reports "unknown". Any fixture gap then fails as a Keychain error instead of
# asking macOS for the secret.
/usr/bin/sed -e '/^    func token(_ provider: ProjectsProvider) throws -> String? {$/a\
        throw ProjectsProblem.keychain
' -e '/^    func save(_ token: String?, for provider: ProjectsProvider) throws {$/a\
        throw ProjectsProblem.keychain
' -e '/^    func presence(_ provider: ProjectsProvider) -> ProjectsTokenState? {$/a\
        return nil
' Sources/Cala/ProjectsKeychain.swift > "$work/ProjectsKeychain.swift"
inserted=$(/usr/bin/diff Sources/Cala/ProjectsKeychain.swift "$work/ProjectsKeychain.swift" | /usr/bin/grep -c '^> ' || true)
if [[ "$inserted" != 3 ]]; then
    print -u2 "The Keychain guard no longer matches ProjectsKeychain.swift ($inserted of 3 insertions)"
    exit 1
fi
files=(${files:#Sources/Cala/ProjectsKeychain.swift} "$work/ProjectsKeychain.swift")
if [[ -n "${files[(r)Sources/Cala/ProjectsKeychain.swift]-}" || -z "${files[(r)$work/ProjectsKeychain.swift]-}" ]]; then
    print -u2 'The Keychain guard copy was not swapped into the sources'
    exit 1
fi

# Settings captures, when the Settings harness exists.
extra=()
if [[ "$mode" == after && -f "$harness/SettingsSnapshots.swift" ]]; then
    extra+=("$harness/SettingsSnapshots.swift")
    /usr/bin/sed -i '' 's#^        // SETTINGS_SNAPSHOTS$#        try ProjectsSettingsSnapshots.run(output: URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))#' "$work/main.swift"
    if ! /usr/bin/grep -q 'ProjectsSettingsSnapshots.run' "$work/main.swift"; then
        print -u2 'The Settings snapshot hook did not apply'
        exit 1
    fi
fi
sdk=${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}
flags=()
if [[ "$mode" == before ]]; then
    flags+=(-D PROJECTS_BEFORE)
fi
if [[ "${CALA_PROJECTS_CHECK_NESTED_SANDBOX:-1}" == 0 ]]; then
    flags+=(-Xfrontend -disable-sandbox)
fi
swiftc "${flags[@]}" -sdk "$sdk" -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "${CALA_MODULE_CACHE:-$work/modules}" -whole-module-optimization -num-threads 4 \
    -framework OpenDirectory -o "$work/projects-snapshots" \
    "$work/main.swift" "$work/AppPaths.swift" "$work/Flyout.swift" "$work/ProjectsService.swift" \
    "$work/ProjectsViews.swift" "$harness/Snapshots.swift" "${extra[@]}" "${files[@]}"
HOME="$work/home" CFFIXED_USER_HOME="$work/home" "$work/projects-snapshots" "$output" -AppleShowScrollBars Always
