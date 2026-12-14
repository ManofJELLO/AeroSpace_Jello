import AppKit
import Common

@MainActor
private var activeRefreshTask: Task<(), any Error>? = nil
@MainActor
private var activeRefreshTaskGeneration = 0
@MainActor
private var lastRefreshTask: Task<(), any Error>? = nil

@MainActor
func scheduleCancellableCompleteRefreshSession(
    _ event: RefreshSessionEvent,
    optimisticallyPreLayoutWorkspaces: Bool = false,
) {
    activeRefreshTask?.cancel()
    activeRefreshTaskGeneration += 1
    let generation = activeRefreshTaskGeneration
    // Wait for the previous (possibly cancelled) refresh to actually stop, so that heavy sessions never interleave.
    // Tracked separately from activeRefreshTask, which light sessions clear to record that nothing is owed anymore
    let prev = lastRefreshTask
    let task = Task.startUnstructured { @MainActor in
        // Cleared on the way out, so that a non-nil activeRefreshTask means a refresh is still owed rather than
        // that one ran at some point. Without this every light session sees a stale finished task, believes it
        // cancelled pending work, and schedules a complete refresh -- on every pointer move. The generation check
        // stops a task that is finishing from dropping a newer one's reference
        defer { if activeRefreshTaskGeneration == generation { activeRefreshTask = nil } }
        _ = await prev?.result
        try checkCancellation(.cancellable)
        await runHeavyCompleteRefreshSession(
            event,
            assumeCancellable: true,
            optimisticallyPreLayoutWorkspaces: optimisticallyPreLayoutWorkspaces,
        )
    }
    activeRefreshTask = task
    lastRefreshTask = task
}

/// The process AeroSpace itself just brought to the front, and the deadline for the activation notification it will
/// produce.
///
/// macOS answers every focus change with `didActivateApplicationNotification`. When *we* caused the focus change that
/// notification carries no news, and treating it as news costs two full layout passes over every visible workspace.
/// Those passes write AX frames on the very app threads the next pointer move has to talk to
@MainActor private var selfInflictedActivation: (pid: Int32, windowId: OpaqueWindowId, deadline: ContinuousClock.Instant)? = nil

/// Claims the activation notification that focusing `window` is about to produce
@MainActor func expectSelfInflictedActivation(of window: Window) {
    selfInflictedActivation = (window.macAppUnsafe.pid, window.windowId, .now + .milliseconds(500))
}

/// Whether AeroSpace has asked macOS to focus some window other than `nativeFocused`, and is still waiting for that
/// to happen.
///
/// The focus request is carried out on the target app's own thread, so for a moment afterwards macOS still reports
/// the previous window as focused. Believing it would revert the model to a window the pointer has already left, and
/// nothing would put it right until the pointer moved again
@MainActor func isAwaitingSelfInflictedFocus(insteadOf nativeFocused: Window?) -> Bool {
    guard let pending = selfInflictedActivation, pending.deadline > .now else { return false }
    return pending.windowId != nativeFocused?.windowId
}

/// Whether `pid` is the activation AeroSpace asked for, and it arrived before the request went stale
@MainActor func consumeSelfInflictedActivation(_ pid: Int32?) -> Bool {
    guard let expected = selfInflictedActivation, let pid, expected.pid == pid else { return false }
    selfInflictedActivation = nil
    return expected.deadline > .now
}

@MainActor
func runHeavyCompleteRefreshSession(
    _ event: RefreshSessionEvent,
    assumeCancellable: Bool,
    layoutWorkspaces shouldLayoutWorkspaces: Bool = true,
    optimisticallyPreLayoutWorkspaces: Bool = false,
) async {
    let state = signposter.beginInterval(#function, "event: \(event) axTaskLocalAppThreadToken: \(axTaskLocalAppThreadToken?.idForDebug)")
    defer { signposter.endInterval(#function, state) }
    if !TrayMenuModel.shared.isEnabled { return }
    let res = await Result {
        try await $refreshSessionEvent.withValue(event) {
            let nativeFocused = try await getNativeFocusedWindow(.cancellable)
            if let nativeFocused { try await debugWindowsIfRecording(nativeFocused, .cancellable) }
            updateFocusCache(nativeFocused)

            if shouldLayoutWorkspaces && optimisticallyPreLayoutWorkspaces { try await layoutWorkspaces() }

            await refreshModel_nonCancellable()
            try await refresh()
            gcMonitors()

            updateTrayText()
            SecureInputPanel.shared.refresh()
            try await normalizeLayoutReason()
            if shouldLayoutWorkspaces { try await layoutWorkspaces() }
        }
    }
    switch res {
        case .success(()): break
        case .failure(let err as CancellationError): check(assumeCancellable, "Non cancellable refresh session was canceled: \(err) (\(type(of: err)))")
        case .failure(let err): die("Illegal error: \(err)")
    }
}

@MainActor
func runLightSession<T>(
    _ event: RefreshSessionEvent,
    _: RunSessionGuard,
    /// Pass `false` from a mouse drag. Every mouse event would otherwise schedule a full world refresh that the next
    /// event immediately cancels, and the mouse-up handler schedules a real one once the drag is over
    scheduleCompleteRefresh: Bool = true,
    body: @MainActor () async throws -> T,
) async throws -> T {
    let state = signposter.beginInterval(#function, "event: \(event) axTaskLocalAppThreadToken: \(axTaskLocalAppThreadToken?.idForDebug)")
    defer { signposter.endInterval(#function, state) }
    // Whatever was pending has work in it that somebody is waiting on -- a window closing schedules the re-layout
    // that fills the gap it left. Sessions that don't schedule a replacement have to put it back, or that work is
    // simply swallowed
    let cancelledPendingRefresh = activeRefreshTask != nil
    activeRefreshTask?.cancel() // Give priority to runSession
    activeRefreshTask = nil
    return try await $refreshSessionEvent.withValue(event) {
        // Focus-follows-mouse already knows the window it is about to focus, so asking the *outgoing* app which
        // window it considers focused buys nothing and blocks on that app's AX thread. It takes care of the focus
        // cache and of the native focus itself, via noteFocusGivenTo and nativeFocus(raise:)
        let focusBefore: Window?
        if event.isFocusFollowsMouse {
            focusBefore = nil
        } else {
            let nativeFocused = try await getNativeFocusedWindow(.cancellable)
            if let nativeFocused { try await debugWindowsIfRecording(nativeFocused, .cancellable) }
            updateFocusCache(nativeFocused)
            focusBefore = globalFocus.windowOrNil
        }

        await refreshModel_nonCancellable()
        let result = try await body()
        await refreshModel_nonCancellable()

        let focusAfter = globalFocus.windowOrNil

        updateTrayText()
        SecureInputPanel.shared.refresh()
        if !event.isFocusFollowsMouse { try await layoutWorkspaces() }
        if !event.isFocusFollowsMouse && focusBefore != focusAfter {
            focusAfter?.nativeFocus() // syncFocusToMacOs
        }
        // A focus-follows-mouse session lays out nothing and schedules nothing, which is what keeps it quick. That
        // is only safe when it had nothing to swallow -- having cancelled a pending refresh, it owes one back --
        // and when nothing it ran could have changed the tree. An on-focus-changed callback can move, resize or
        // re-parent a window, and skipping the layout would leave that change invisible until something else
        // happened to trigger one
        let mayHaveChangedTheTree = event.isFocusFollowsMouse && !config.onFocusChanged.isEmpty
        if (!event.isFocusFollowsMouse && scheduleCompleteRefresh) || cancelledPendingRefresh || mayHaveChangedTheTree {
            scheduleCancellableCompleteRefreshSession(event)
        }
        return result
    }
}

enum RunSessionGuard: Sendable {
    case forceRun

    @MainActor
    static var isServerEnabled: Self? { TrayMenuModel.shared.isEnabled ? forceRun : nil }
    @MainActor
    static func isServerEnabled(orIsEnableCommand command: (any Command)?) -> Self? {
        command is EnableCommand ? .forceRun : .isServerEnabled
    }
    @MainActor
    static func checkServerIsEnabledOrDie(fileId: MyFileId = #myFileId) -> Self {
        .isServerEnabled ?? dieT("server is disabled", fileId: fileId)
    }
}

@MainActor
func refreshModel_nonCancellable() async {
    if refreshSessionEvent?.isFocusFollowsMouse == true {
        await checkOnFocusChangedCallbacks_nonCancellable()
    } else {
        Workspace.garbageCollectUnusedWorkspaces()
        Workspace.forceAssignWorkspaces()
        await checkOnFocusChangedCallbacks_nonCancellable()
        normalizeContainers()
    }
}

@MainActor
private func refresh() async throws {
    // Garbage collect terminated apps and windows before working with all windows
    let mapping: [MacApp: ResOrTimeout<[OpaqueWindowId: WindowLifeStatus]>] = try await MacApp
        .refreshAllAndGetAliveWindowIds(frontmostAppBundleId: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    let aliveWindowIds = mapping.values.compactMap(\.valueOrNilIfTimeout).flatMap(\.keys).toSet()
    let timedOutApps = mapping.filter { $0.value == .timeout }.keys.toSet()

    for window in MacWindow.allWindows {
        if !aliveWindowIds.contains(window.windowId) && !timedOutApps.contains(window.macApp) {
            window.lifeStatus = .dead
            window.garbageCollect(skipClosedWindowsCache: false)
        }
    }
    for (app, windows) in mapping {
        for (windowId, lifeStatus) in windows.valueOrNilIfTimeout ?? [:] {
            try await MacWindow.getOrRegister(windowId: windowId, macApp: app)?.lifeStatus = lifeStatus
        }
    }

    // Garbage collect workspaces after apps, because workspaces contain apps.
    Workspace.garbageCollectUnusedWorkspaces()
}

func refreshObs(_: AXObserver, _: AXUIElement, notif: CFString, _: UnsafeMutableRawPointer?) {
    let notif = notif as String
    Task.startUnstructured { @MainActor in
        if !TrayMenuModel.shared.isEnabled { return }
        scheduleCancellableCompleteRefreshSession(.ax(notif))
    }
}

enum OptimalHideCorner {
    case bottomLeftCorner, bottomRightCorner
}

@MainActor
private func layoutWorkspaces() async throws {
    if !TrayMenuModel.shared.isEnabled {
        for workspace in Workspace.all {
            workspace.allLeafWindowsRecursive.forEach { ($0 as! MacWindow).unhideFromCorner() } // todo as!
            try await workspace.layoutWorkspace() // Unhide tiling windows from corner
        }
        return
    }
    let monitors = globalUnsortedMonitorInfos
    var monitorToOptimalHideCorner: [Point: OptimalHideCorner] = [:]
    for monitor in monitors {
        let xOff = monitor.width * 0.1
        let yOff = monitor.height * 0.1
        // brc = bottomRightCorner
        let brc1 = monitor.rect.bottomRightCorner + Point(x: 2, y: -yOff)
        let brc2 = monitor.rect.bottomRightCorner + Point(x: -xOff, y: 2)
        let brc3 = monitor.rect.bottomRightCorner + Point(x: 2, y: 2)

        // blc = bottomLeftCorner
        let blc1 = monitor.rect.bottomLeftCorner + Point(x: -2, y: -yOff)
        let blc2 = monitor.rect.bottomLeftCorner + Point(x: xOff, y: 2)
        let blc3 = monitor.rect.bottomLeftCorner + Point(x: -2, y: 2)

        func contains(_ monitor: MonitorInfo, _ point: Point) -> Int { monitor.rect.contains(point) ? 1 : 0 }
        let important = 10

        let corner: OptimalHideCorner =
            monitors.sumOfInt { contains($0, blc1) + contains($0, blc2) + important * contains($0, blc3) } <
            monitors.sumOfInt { contains($0, brc1) + contains($0, brc2) + important * contains($0, brc3) }
            ? .bottomLeftCorner
            : .bottomRightCorner
        monitorToOptimalHideCorner[monitor.rect.topLeftCorner] = corner
    }

    // to reduce flicker, first unhide visible workspaces, then hide invisible ones
    for monitor in monitors {
        let workspace = monitor.visibleWorkspace
        workspace.allLeafWindowsRecursive.forEach { ($0 as! MacWindow).unhideFromCorner() } // todo as!
        try await workspace.layoutWorkspace()
    }
    for workspace in Workspace.all where !workspace.isVisible {

        // hotfix: A concurrent refresh session may garbage collect the workspace while this loop is suspended
        // todo: drop this hotfix after we linearize all sessions
        guard let monitorInfo = workspace.nodeMonitorInfo else { continue }

        let corner = monitorToOptimalHideCorner[monitorInfo.rect.topLeftCorner] ?? .bottomRightCorner
        for window in workspace.allLeafWindowsRecursive {
            try await (window as! MacWindow).hideInCorner(corner) // todo as!
        }
    }
}

@MainActor
private func normalizeContainers() {
    // Can't do it only for visible workspace because most of the commands support --window-id and --workspace flags
    for workspace in Workspace.all {
        workspace.normalizeContainers()
    }
}
