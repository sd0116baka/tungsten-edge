import AppKit
import ApplicationServices
import Combine

struct DockDesktop: Hashable {
    let id: Int
    let displayUUID: String
    let displayFrame: CGRect
    let number: Int
    let isCurrent: Bool
    let isFullscreen: Bool

    var name: String {
        if isFullscreen { return String(localized: "Full Screen") }
        return String(localized: "Desktop \(number)")
    }

    // CGRect is Equatable; the Space ID is the stable identity.
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct DesktopDockWindow: Hashable {
    let id: CGWindowID
    let pid: pid_t
    let bundleID: String
    let title: String
    let bounds: CGRect

    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct DesktopDockSnapshot: Equatable {
    struct Membership: Equatable {
        let pid: pid_t
        let desktopID: Int
    }

    var desktops: [DockDesktop] = []
    var membershipByWindow: [CGWindowID: Membership] = [:]
    var windows: [DesktopDockWindow] = []

    func desktopID(for windowID: CGWindowID?) -> Int? {
        guard let windowID else { return nil }
        return membershipByWindow[windowID]?.desktopID
    }
}

@MainActor
final class DesktopDockInventory: ObservableObject {
    static let shared = DesktopDockInventory()

    @Published private(set) var snapshot = DesktopDockSnapshot()
    private var refreshTimer: AnyCancellable?
    private var spaceChange: AnyCancellable?
    private var activation: Task<Void, Never>?
    private var movingWindowIDs: Set<CGWindowID> = []

    private init() {
        refresh()
        // Space creation, deletion, reordering and window moves do not always change the active Space.
        refreshTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            self?.refresh()
        }
        spaceChange = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refresh() }
    }

    @discardableResult
    private func refresh() -> Bool {
        let desktops = Self.desktops()
        guard !desktops.isEmpty,
              let inventory = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return false }
        var apps: [pid_t: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications {
            let pid = app.processIdentifier
            // LaunchServices can briefly publish duplicate or incomplete entries.
            guard pid > 0, !app.isTerminated, apps[pid] == nil else { continue }
            apps[pid] = app
        }
        let desktopIDs = Set(desktops.map(\.id))
        var next = DesktopDockSnapshot(desktops: desktops)
        for info in inventory {
            guard let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let layer = info[kCGWindowLayer as String] as? Int, layer >= 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let app = apps[pid], let bundleID = app.bundleIdentifier,
                  pid != ProcessInfo.processInfo.processIdentifier,
                  let memberships = WindowSpaceMembershipReader.spaceIDs(forWindowNumber: Int(id))
            else { continue }
            let spaces = memberships.filter(desktopIDs.contains)
            guard spaces.count == 1, let desktopID = spaces.first else { continue }
            // A minimized window may be missing from a single-window lookup. Keep
            // its owner from the same all-windows capture as its Space membership.
            next.membershipByWindow[id] = .init(pid: pid, desktopID: desktopID)

            // The tracker supplies AX-backed windows whenever available. WindowServer fills in the
            // standard windows macOS hides from AX while they are on another desktop.
            guard layer == 0, app.activationPolicy == .regular,
                  let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dictionary),
                  bounds.width >= 120, bounds.height >= 80,
                  let alpha = info[kCGWindowAlpha as String] as? Double, alpha > 0
            else { continue }
            let appName = app.localizedName ?? bundleID
            let title = WindowDisplayTitle.resolve(rawTitle: info[kCGWindowName as String] as? String,
                                                   fallbackName: appName)
            let candidate = DockWindowEligibilityPolicy.Candidate(
                bundleIdentifier: bundleID, appName: appName, title: title,
                subrole: nil, bounds: bounds, alpha: alpha, activationPolicy: app.activationPolicy,
                executablePath: app.executableURL?.path
            )
            guard DockWindowEligibilityPolicy().evaluate(candidate) == .keep else { continue }
            next.windows.append(DesktopDockWindow(id: id, pid: pid, bundleID: bundleID, title: title, bounds: bounds))
        }
        // The WindowServer delivers its list in z-order, which changes whenever a window is raised.
        next.windows.sort { $0.id < $1.id }
        if snapshot != next { snapshot = next }
        return true
    }

    static func desktops() -> [DockDesktop] {
        let layouts = ManagedSpaceLayoutReader.layouts()
        guard let primary = NSScreen.screens.first else { return [] }
        let otherScreens = NSScreen.screens.dropFirst().sorted {
            ($0.frame.minX, -$0.frame.maxY) < ($1.frame.minX, -$1.frame.maxY)
        }
        var desktopNumber = 0
        return ([primary] + otherScreens).flatMap { screen -> [DockDesktop] in
            guard let uuid = ManagedSpaceLayoutReader.displayUUIDString(for: screen),
                  let displayNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  let row = layouts.first(where: {
                      $0.displayIdentifier == uuid || (screen == primary && $0.displayIdentifier == "Main")
                  }) else { return [] }
            return row.layout.orderedSpaceIDs.map { id in
                let fullscreen = row.layout.fullscreenSpaceIDs.contains(id)
                if !fullscreen { desktopNumber += 1 }
                return DockDesktop(id: id, displayUUID: uuid,
                                   displayFrame: CGDisplayBounds(displayNumber.uint32Value),
                                   number: desktopNumber, isCurrent: row.layout.currentSpaceID == id,
                                   isFullscreen: fullscreen)
            }
        }
    }

    func canMove(_ window: DragPayload.DesktopWindow, to destination: Int) -> Bool {
        guard window.sourceDesktopID != destination, !movingWindowIDs.contains(window.id),
              let membership = snapshot.membershipByWindow[window.id],
              membership.pid == window.pid, membership.desktopID == window.sourceDesktopID,
              let origin = snapshot.desktops.first(where: { $0.id == window.sourceDesktopID }),
              let target = snapshot.desktops.first(where: { $0.id == destination })
        else { return false }
        return !origin.isFullscreen && !target.isFullscreen
    }

    func move(_ window: DragPayload.DesktopWindow, to destination: Int) {
        // WindowServer may have reassigned the window or removed the Space during the drag.
        guard refresh(), canMove(window, to: destination),
              DesktopMoveBridge.move(windowID: window.id, to: destination) else {
            NSSound.beep()
            return
        }

        movingWindowIDs.insert(window.id)
        Task {
            defer { movingWindowIDs.remove(window.id) }
            // The move is asynchronous. Publish only confirmed membership, never a guessed slot.
            for _ in 0..<40 {
                try? await Task.sleep(nanoseconds: 25_000_000)
                if WindowSpaceMembershipReader.spaceIDs(forWindowNumber: Int(window.id)) == [destination] {
                    break
                }
            }
            guard refresh(), let membership = snapshot.membershipByWindow[window.id],
                  membership.pid == window.pid, membership.desktopID == destination else {
                NSSound.beep()
                return
            }
        }
    }

    func activate(desktopID: Int, revealing windowID: CGWindowID? = nil, then action: @escaping @MainActor () -> Void = {}) {
        guard activation == nil,
              let target = Self.desktops().first(where: { $0.id == desktopID }) else { return }
        if target.isCurrent { action(); return }

        activation = Task {
            defer { activation = nil }
            // The WindowServer transition covers the whole screen. Only use it for
            // a window click on a single display, where no other display is affected.
            let transition = windowID != nil && NSScreen.screens.count == 1 ? DesktopWindowTransition() : nil
            defer { transition?.finish() }
            if await switchUsingSwipe(to: target) {
                action()
                if let transition, let windowID {
                    await waitForPresentation(of: windowID)
                    transition.finish()
                }
                refresh()
                return
            }
            transition?.finish()

            // Keep the existing route for OS versions without the validated gesture,
            // or when the pointer is on a different display from the target.
            let displayDesktops = Self.desktops().filter { $0.displayUUID == target.displayUUID }
            guard let index = displayDesktops.firstIndex(where: { $0.id == desktopID }) else { return }
            let selected = await Task.detached(priority: .userInitiated) {
                MissionControlDesktopPicker.select(index: index, count: displayDesktops.count,
                                                   displayFrame: target.displayFrame)
            }.value
            if selected, await waitForDesktop(desktopID, attempts: 60, interval: 50_000_000) {
                action()
                refresh()
            } else {
                NSSound.beep()
            }
        }
    }

    private func switchUsingSwipe(to target: DockDesktop) async -> Bool {
        let desktops = Self.desktops().filter { $0.displayUUID == target.displayUUID }
        guard let current = desktops.firstIndex(where: \.isCurrent),
              let destination = desktops.firstIndex(where: { $0.id == target.id }) else { return false }
        if current == destination { return true }

        // Post the entire jump before waiting. Waiting at each intermediate Space
        // gives WindowServer time to present its wallpaper during a window click.
        guard let pointer = CGEvent(source: nil)?.location, target.displayFrame.contains(pointer),
              DesktopSwipe.post(towardRight: current < destination, steps: abs(destination - current))
        else { return false }
        return await waitForDesktop(target.id, attempts: 50, interval: 10_000_000)
    }

    private func waitForDesktop(_ id: Int, attempts: Int, interval: UInt64) async -> Bool {
        for _ in 0..<attempts {
            if Self.desktops().contains(where: { $0.id == id && $0.isCurrent }) { return true }
            try? await Task.sleep(nanoseconds: interval)
        }
        return Self.desktops().contains(where: { $0.id == id && $0.isCurrent })
    }

    private func waitForPresentation(of windowID: CGWindowID) async {
        for _ in 0..<24 {
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0)
                as? [[String: Any]] ?? []
            let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let frontWindow = windows.first {
                $0[kCGWindowLayer as String] as? Int == 0 &&
                    $0[kCGWindowOwnerPID as String] as? pid_t == frontPID
            }
            if frontWindow?[kCGWindowNumber as String] as? CGWindowID == windowID {
                // Ordering changes can precede the corresponding composited frame.
                try? await Task.sleep(nanoseconds: 32_000_000)
                return
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func activate(window: DesktopDockWindow) {
        guard let desktopID = snapshot.desktopID(for: window.id) else { return }
        activate(desktopID: desktopID, revealing: window.id) {
            guard let app = NSRunningApplication(processIdentifier: window.pid),
                  app.bundleIdentifier == window.bundleID else { return }
            _ = app.unhide()
            let reader = AXWindowReader()
            let executor = AccessibilityWindowActionExecutor(reader: reader)
            if let handle = reader.captureHandle(forPID: window.pid, cgWindowID: window.id, messagingTimeout: 0.25) {
                let target = AccessibilityWindowActionExecutor.WindowTarget(
                    pid: window.pid, title: window.title, bounds: window.bounds
                )
                let actionHandle = AccessibilityWindowActionExecutor.fastHandle(from: handle, target: target)
                _ = executor.activate(actionHandle, requiresFocusedConfirmation: false, knownCGWindowID: window.id)
            } else if WindowSpaceMembershipReader.spaceIDs(forWindowNumber: Int(window.id))?.contains(desktopID) == true {
                _ = executor.focusWindowEarly(pid: window.pid, cgWindowID: window.id)
                if !app.isActive { _ = app.activate(options: []) }
            }
        }
    }
}

private enum MissionControlDesktopPicker {
    typealias DockNotification = @convention(c) (CFString, UnsafeRawPointer?) -> Void

    static func select(index: Int, count: Int, displayFrame: CGRect) -> Bool {
        guard AXIsProcessTrusted(),
              let framework = dlopen("/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices", RTLD_LAZY)
        else { return false }
        defer { dlclose(framework) }
        guard let symbol = dlsym(framework, "CoreDockSendNotification") else { return false }
        let notify = unsafeBitCast(symbol, to: DockNotification.self)
        let roots = ["com.apple.WindowManager", "com.apple.dock"].compactMap { identifier -> AXUIElement? in
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first else { return nil }
            let root = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.4)
            return root
        }

        func button() -> AXUIElement? {
            for root in roots {
                let displays = children(root).flatMap { child in
                    identifier(child) == "mc" ? children(child) : [child]
                }.filter { identifier($0) == "mc.display" }
                for display in displays where position(display) == displayFrame.origin {
                    guard let spaces = children(display).first(where: { identifier($0) == "mc.spaces" }),
                          let list = children(spaces).first(where: { identifier($0) == "mc.spaces.list" })
                    else { continue }
                    let buttons = children(list)
                    if buttons.count == count, buttons.indices.contains(index) { return buttons[index] }
                }
            }
            return nil
        }

        if let existing = button() {
            return AXUIElementPerformAction(existing, kAXPressAction as CFString) == .success
        }
        notify("com.apple.expose.awake" as CFString, nil)
        for _ in 0..<20 {
            Thread.sleep(forTimeInterval: 0.05)
            guard let target = button() else { continue }
            // Allow the desktop thumbnails to settle before pressing one.
            Thread.sleep(forTimeInterval: 0.2)
            if AXUIElementPerformAction(target, kAXPressAction as CFString) == .success { return true }
        }
        notify("com.apple.expose.awake" as CFString, nil)
        return false
    }

    private static func children(_ element: AXUIElement) -> [AXUIElement] {
        attribute(kAXChildrenAttribute, of: element) as? [AXUIElement] ?? []
    }

    private static func identifier(_ element: AXUIElement) -> String? {
        attribute(kAXIdentifierAttribute, of: element) as? String
    }

    private static func position(_ element: AXUIElement) -> CGPoint? {
        guard let value = attribute(kAXPositionAttribute, of: element),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let point = unsafeBitCast(value, to: AXValue.self)
        var position = CGPoint.zero
        return AXValueGetValue(point, .cgPoint, &position) ? position : nil
    }

    private static func attribute(_ attribute: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return value
    }
}

// Use WindowManager's asynchronous operation when available. Resolve its private
// selectors at runtime so unsupported system versions can still run the Dock.
private enum DesktopMoveBridge {
    static func move(windowID: CGWindowID, to desktopID: Int) -> Bool {
        let allocate = NSSelectorFromString("alloc")
        let initialize = NSSelectorFromString("initWithWindows:spaceID:")
        let perform = NSSelectorFromString("performWithWMBridgeDelegate")
        guard let cls = NSClassFromString("SLSBridgedMoveWindowsToManagedSpaceOperation"),
              let allocation = class_getClassMethod(cls, allocate),
              let initializer = class_getInstanceMethod(cls, initialize),
              let implementation = class_getInstanceMethod(cls, perform) else { return false }

        typealias Allocate = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>
        typealias Initialize = @convention(c) (AnyObject, Selector, NSArray, UInt64) -> Unmanaged<AnyObject>?
        typealias Perform = @convention(c) (AnyObject, Selector) -> Void
        let alloc = unsafeBitCast(method_getImplementation(allocation), to: Allocate.self)
        let initializeOperation = unsafeBitCast(method_getImplementation(initializer), to: Initialize.self)
        let execute = unsafeBitCast(method_getImplementation(implementation), to: Perform.self)
        let instance = alloc(cls, allocate).takeUnretainedValue()
        guard let operation = initializeOperation(instance, initialize, [NSNumber(value: windowID)], UInt64(desktopID))?.takeRetainedValue()
        else { return false }
        execute(operation, perform)
        return true
    }
}
