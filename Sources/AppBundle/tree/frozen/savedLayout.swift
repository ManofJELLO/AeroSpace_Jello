import AppKit
import Common

/// The tiling layout written out when AeroSpace quits, so that a restart can put the windows back.
///
/// Restarting AeroSpace doesn't restart the apps it manages, so their windows keep their `CGWindowID`s across the
/// gap. That is what makes this possible at all: the saved tree refers to windows by id and finds the same windows
/// on the way back up. Without it every window is discovered fresh, assigned to whichever workspace its monitor is
/// showing, and the whole arrangement collapses onto one workspace -- which is what a `brew upgrade` used to do
struct SavedLayout: Codable {
    /// Discarded if the machine has rebooted since. Window ids are only unique within a boot, and a recycled id
    /// would otherwise put an unrelated window into the slot its predecessor held
    let bootTime: Int64
    let workspaces: [SavedWorkspace]
    /// Window id to the app that owned it, as a second check against a recycled id within one boot
    let windowApps: [String: String]
}

/// Every window id in here is a native `CGWindowID`. An ``OpaqueWindowId`` only means something to the process that
/// handed it out, and surviving a restart is the whole point of this file. It is also the format older builds wrote,
/// so the first launch after an upgrade can still read what the previous build left behind
struct SavedWorkspace: Codable {
    let name: String
    /// ``FrozenWindow/id`` holds the native id, widened
    let root: FrozenContainer
    let floatingWindowIds: [UInt32]
}

private let savedLayoutUrl: URL = FileManager.default
    .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent(aeroSpaceAppId, isDirectory: true)
    .appendingPathComponent("layout.json")

@MainActor
func saveLayoutForRestart() {
    if !config.restoreLayoutOnRestart || serverArgs.isReadOnly { return }
    var windowApps: [String: String] = [:]
    for window in MacWindow.allWindowsMap.values {
        guard let nativeId = window.nativeWindowIdForRestore else { continue }
        windowApps[String(nativeId)] = window.app.identityForRestore
    }
    let saved = SavedLayout(
        bootTime: systemBootTime(),
        workspaces: Workspace.all.map {
            SavedWorkspace(
                name: $0.name,
                root: FrozenContainer($0.rootTilingContainer).mapWindowIds { id in
                    MacWindow.allWindowsMap[id]?.nativeWindowIdForRestore.map { OpaqueWindowId(UInt64($0)) }
                },
                floatingWindowIds: $0.floatingWindows.compactMap { ($0 as? MacWindow)?.nativeWindowIdForRestore },
            )
        },
        windowApps: windowApps,
    )
    do {
        try FileManager.default.createDirectory(
            at: savedLayoutUrl.deletingLastPathComponent(),
            withIntermediateDirectories: true,
        )
        try JSONEncoder().encode(saved).write(to: savedLayoutUrl)
    } catch {
        // Losing the layout is a nuisance, not a reason to hold up a quit
    }
}

/// Puts the windows back where the previous run left them. Returns whether anything was restored, so that the
/// startup heuristic knows to keep its hands off the layout it just rebuilt
@MainActor
func restoreSavedLayout() async throws -> Bool {
    if !config.restoreLayoutOnRestart || serverArgs.isReadOnly { return false }
    guard let saved = readSavedLayout() else { return false }
    // Consume it either way. A snapshot that survived one failed restore would keep being retried against a world
    // that has moved on
    try? FileManager.default.removeItem(at: savedLayoutUrl)
    guard saved.bootTime == systemBootTime() else { return false }

    // An id that now belongs to a different app means ids have been recycled, and nothing in the snapshot can be
    // trusted to refer to the window it was written for. Restoring part of it would scatter windows rather than
    // place them
    for (rawId, app) in saved.windowApps {
        guard let nativeId = UInt32(rawId), let window = MacWindow.get(byNativeIdForRestore: nativeId) else { continue }
        if window.app.identityForRestore != app { return false }
    }

    var restoredAnything = false
    for savedWorkspace in saved.workspaces {
        let workspace = Workspace.get(byName: savedWorkspace.name)
        let prevRoot = workspace.rootTilingContainer
        let potentialOrphans = prevRoot.allLeafWindowsRecursive
        // Rebuild before detaching the old root, for the same reason restoreMacosFullscreenLayout does: the lookup
        // that finds each window walks down from the workspaces, so the windows have to stay reachable meanwhile
        restoreTreeRecursive(
            frozenContainer: savedWorkspace.root.mapWindowIds { id in
                UInt32(exactly: id.rawId).flatMap { MacWindow.get(byNativeIdForRestore: $0) }?.windowId
            },
            parent: workspace,
            index: INDEX_BIND_LAST,
            skipUnrestorableWindows: true,
        )
        prevRoot.unbindFromParent()
        // Measured before the orphan pass, which re-tiles windows the snapshot never mentioned. Counting those
        // would report a restore for an empty snapshot, and the startup heuristic would be skipped for nothing
        restoredAnything = restoredAnything
            || !workspace.rootTilingContainer.allLeafWindowsRecursive.isEmpty
            || !savedWorkspace.floatingWindowIds.isEmpty
        try await tileWindowsTheSnapshotDidNotClaim(potentialOrphans, on: workspace)
        for nativeId in savedWorkspace.floatingWindowIds {
            MacWindow.get(byNativeIdForRestore: nativeId)?.bindAsFloatingWindow(to: workspace)
        }
    }
    return restoredAnything
}

/// Re-tiles whichever of `candidates` the rebuilt tree didn't take.
///
/// A window opened while AeroSpace was down is not in the snapshot, but startup did bind it to a workspace, so it is
/// hanging off the root that gets detached. Left there it is orphaned: reachable from no workspace, and so invisible
/// to every command and impossible to tile again
@MainActor
func tileWindowsTheSnapshotDidNotClaim(_ candidates: [Window], on workspace: Workspace) async throws {
    for orphan in candidates - workspace.rootTilingContainer.allLeafWindowsRecursive {
        _ = try await orphan.relayoutWindow(on: workspace, .cancellable, forceTile: true)
    }
}

@MainActor
private func readSavedLayout() -> SavedLayout? {
    guard let data = try? Data(contentsOf: savedLayoutUrl) else { return nil }
    return try? JSONDecoder().decode(SavedLayout.self, from: data)
}

extension MacWindow {
    @MainActor
    fileprivate var nativeWindowIdForRestore: UInt32? { macApp.nativeWindowId(of: windowId) }

    /// A `CGWindowID` is unique across the whole window server, so there is no need to know the owning app up front
    @MainActor
    fileprivate static func get(byNativeIdForRestore nativeId: UInt32) -> MacWindow? {
        MacApp.allAppsMap.values.lazy
            .compactMap { $0.opaqueWindowId(of: nativeId) }
            .first
            .flatMap { MacWindow.allWindowsMap[$0] }
    }
}

extension AbstractApp {
    /// Enough to tell "the same app" from "a different app that inherited this window id"
    fileprivate var identityForRestore: String { rawAppBundleId ?? name ?? String(pid) }
}

/// Seconds since the epoch at which the machine booted
private func systemBootTime() -> Int64 {
    var tv = timeval()
    var size = MemoryLayout<timeval>.stride
    var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
    let ok = unsafe sysctl(&mib, 2, &tv, &size, nil, 0) == 0
    return ok ? Int64(tv.tv_sec) : 0
}
