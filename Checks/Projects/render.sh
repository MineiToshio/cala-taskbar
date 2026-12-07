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

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export CALA_PROJECTS_CHECK_SUPPORT="$work/support"
mkdir -p "$CALA_PROJECTS_CHECK_SUPPORT/Cala"
print '{"language":"es","theme":"snow"}' > "$CALA_PROJECTS_CHECK_SUPPORT/Cala/config.json"

sed '/^if CommandLine.arguments.contains("--snapshot-docker")/,$d' Sources/Cala/main.swift > "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'
_ = NSApplication.shared
do {
    try MainActor.assumeIsolated {
        try ProjectsSnapshots.run(output: URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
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
    func openProjectsFixture(barTop: CGFloat, room: CGFloat, budget: CGFloat) {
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
        panel.appearance = NSAppearance(named: .aqua)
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
    sed -i '' -e '/^ *\.accessibilityAddTraits(selected ? \.isSelected : \[\])$/a\
                .onAppear { if ProjectsSnapshots.activeSource == fixtureSource { ProjectsSnapshots.tabActions[choice.title] = select } }\
' -e '/^ *\.accessibilityValue(isOpen ? tx(/a\
            .onAppear { if ProjectsSnapshots.activeSource == fixtureSource { ProjectsSnapshots.rowActions[id] = toggle } }\
' "$work/ProjectsViews.swift"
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
    func publishVercelTokenFixture() {
        publishTokenPresence(true, for: .vercel)
    }
    #endif
}
SWIFT

files=(${(f)"$(/usr/bin/find Sources/Cala -type f -name '*.swift' | /usr/bin/grep -Ev '^Sources/Cala/(main|AppPaths|Flyout|ProjectsService|ProjectsViews)\.swift$')"})
if [[ "$mode" == after ]]; then
    cp Sources/Cala/VercelTabStore.swift "$work/VercelTabStore.swift"
    cat >> "$work/VercelTabStore.swift" <<'SWIFT'

extension VercelTabStore {
    func publishFixture(_ value: VercelCore.Directory, project: VercelCore.Project, detail: VercelCore.Detail,
                        teamID: String, usage: VercelBilling.Summary, now: Date) {
        reset(hasToken: true)
        directory = value
        updatedAt = now
        lastAttempt = now
        details[project.id] = DetailRead(data: detail, attemptedAt: now)
        billing[teamID] = BillingRead(summary: usage, attemptedAt: now)
    }
}
SWIFT
    files=(${files:#Sources/Cala/VercelTabStore.swift} "$work/VercelTabStore.swift")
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
    "$work/ProjectsViews.swift" "$harness/Snapshots.swift" "${files[@]}"
"$work/projects-snapshots" "$output" -AppleShowScrollBars Always
