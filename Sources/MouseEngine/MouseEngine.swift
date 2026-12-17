import AppKit
import Combine
import ForwardCore
import IOKit.hid

@MainActor
package final class MouseEngine: ObservableObject {
    @Published package var preferences: Preferences {
        didSet {
            settingsChanged(from: oldValue)
        }
    }
    @Published package var status = "Ready to discover your mouse"
    @Published package var lastAction = "No button activity yet"
    @Published package private(set) var log: [String] = []
    @Published package private(set) var enabled = false
    @Published package private(set) var busy = false
    @Published package private(set) var connected = false
    @Published package private(set) var accessibility = false
    @Published package private(set) var inputMonitoring = false
    @Published package private(set) var logitechRunning = false
    @Published package private(set) var needsRelease = false
    @Published package private(set) var heldControls = Set<MouseControl>()
    @Published package private(set) var configError: String?
    private let configURL: URL?
    private var configModified: Date?
    private var configTask: Task<Void, Never>?
    private let mouse: LogitechMouse
    private var wheel = WheelInterpreter()
    private var horizontalWheel = ThumbWheelInterpreter()
    private var horizontalNatural = true
    private var appSwitcherControl: MouseControl?
    // Includes clicks waiting for a second press.
    private var gestures: [MouseControl: ButtonGesture] = [:]
    private var gestureTasks: [MouseControl: Task<Void, Never>] = [:]
    private var actionAnchors: [MouseControl: (press: CGPoint, click: CGPoint?)] = [:]
    private var dragPointer: PointerOutput?
    private let startsHardware: Bool
    private let persistsSettings: Bool
    private let preferenceStore: UserDefaults
    private var appliedConfiguration: MouseConfiguration?
    private var settingsTask: Task<Void, Never>?
    private var recordingShortcut = false
    package var isRecordingShortcut: Bool { recordingShortcut }
    private var suppressedControls = Set<MouseControl>()

    package var canEnable: Bool {
        connected && !enabled && !busy && !sleeping && !quitting && !needsRelease && !mouse.recoveryPending
            && !logitechRunning && preferences.hasMappings
            && (preferences.testMode || accessibility)
    }
    private var operationEpoch = 0
    private var sleeping = false
    private var quitting = false
    private var monitorTask: Task<Void, Never>?
    private var wakeObservers: [NSObjectProtocol] = []

    package init(
        mouse device: LogitechMouse? = nil, configURL: URL? = nil,
        initialPreferences: Preferences? = nil, startsHardware: Bool = true,
        persistsSettings: Bool = true, preferenceStore: UserDefaults = .standard
    ) {
        self.mouse = device ?? LogitechMouse()
        self.configURL = configURL
        self.startsHardware = startsHardware
        self.persistsSettings = persistsSettings
        self.preferenceStore = preferenceStore
        self.preferences = initialPreferences ?? Preferences.load(defaults: preferenceStore)
        mouse.onStatus = { [weak self] text in
            guard let self else { return }
            self.status = text
            self.connected = self.mouse.connection != nil
            if !self.busy { self.needsRelease = self.mouse.claimed && !self.enabled }
        }
        mouse.onLog = { [weak self] in self?.append($0) }
        mouse.onPress = { [weak self] control, down in self?.physicalPress(control, down: down) }
        mouse.onMovement = { [weak self] dx, dy in
            guard let self, self.enabled, !self.recordingShortcut,
                let control = self.gestures.keys.first(where: {
                    self.gestures[$0]?.isPressed == true && self.reportsMovement($0)
                })
            else { return }
            let deadline = self.gestures[control]?.nextDeadline
            let events = self.gestures[control]?.move(dx: dx, dy: dy) ?? []
            self.perform(events, from: control)
            if self.gestures[control]?.nextDeadline != deadline { self.updateGestureTimer(for: control) }
        }
        mouse.onScroll = { [weak self] scroll, multiplier in
            guard let self, self.enabled, self.preferences.wheelEnabled else { return }
            let pixels = self.wheel.pixels(
                for: scroll, multiplier: multiplier, speed: self.preferences.wheelSpeed,
                natural: self.preferences.wheelNatural,
                acceleration: self.preferences.wheelAcceleration, at: ProcessInfo.processInfo.systemUptime)
            guard pixels != 0 else { return }
            let label =
                (self.preferences.testMode ? "Test: " : "") + "Main wheel → \(pixels > 0 ? "up" : "down")"
            if self.lastAction != label { self.lastAction = label }
            if !self.preferences.testMode && !WheelOutput.send(pixels: pixels) {
                self.status = "Scrolling could not be sent. Check Accessibility."
            }
        }
        mouse.onHorizontalScroll = { [weak self] scroll, stepsPerDelta in
            guard let self, self.enabled, self.preferences.horizontalSpeed != 1 else { return }
            let pixels = self.horizontalWheel.pixels(
                delta: scroll.delta, stepsPerDelta: stepsPerDelta,
                speed: self.preferences.horizontalSpeed, natural: self.horizontalNatural)
            guard pixels != 0 else { return }
            let label =
                (self.preferences.testMode ? "Test: " : "") + "Thumb wheel → \(pixels > 0 ? "left" : "right")"
            if self.lastAction != label { self.lastAction = label }
            if !self.preferences.testMode && !WheelOutput.send(pixels: 0, horizontal: pixels) {
                self.status = "Scrolling could not be sent. Check Accessibility."
            }
        }
        mouse.onDisconnect = { [weak self] in
            self?.operationEpoch += 1
            self?.cancelInput()
            self?.enabled = false
            self?.appliedConfiguration = nil
            self?.needsRelease = false
            self?.append("Disconnected; waiting for the mouse to reconnect")
        }
        let notifications = NSWorkspace.shared.notificationCenter
        wakeObservers.append(
            notifications.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.sleeping = true
                    self.operationEpoch += 1
                    self.cancelInput()
                    self.enabled = false
                    self.needsRelease = !self.mouse.releaseImmediately()
                    self.status = "Paused for sleep"
                }
            })
        wakeObservers.append(
            notifications.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.sleeping = false
                    self.mouse.forgetConnection()
                    self.connected = self.mouse.connection != nil
                }
            })
        refreshSystemState()
        if configURL != nil {
            syncConfigFile()
            configTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    self?.syncConfigFile()
                }
            }
        }
        connectIfNeeded()
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let self else { return }
                self.refreshSystemState()
                await self.maintainConnection()
            }
        }
    }

    private func settingsChanged(from old: Preferences) {
        if persistsSettings {
            preferences.save(defaults: preferenceStore)
            if old.resumeMappings != preferences.resumeMappings { preferenceStore.synchronize() }
        }
        writeConfigFile(base: old)
        var previous = old
        previous.resumeMappings = preferences.resumeMappings
        guard previous != preferences else { return }
        cancelInput(testMode: old.testMode)
        if preferences.resumeMappings { scheduleSettingsApply() }
    }

    private func scheduleSettingsApply() {
        settingsTask?.cancel()
        settingsTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            self?.settingsTask = nil
            await self?.applyCurrentSettings()
        }
    }

    private func applyCurrentSettings() async {
        guard !busy, !sleeping, !quitting, preferences.resumeMappings else { return }
        if enabled && appliedConfiguration != preferences.hardwareConfiguration {
            await suspend(reason: "Applying mouse settings…")
        }
        if !preferences.hasMappings && !needsRelease { status = "No mouse controls enabled" }
        if !enabled && canEnable { await enable() }
    }

    /// Keep the old settings if the new ones can't be saved.
    package func updatePreferences(_ edited: Preferences, from base: Preferences) throws {
        syncConfigFile()
        let previous = preferences
        preferences = preferences.applyingEdits(from: base, to: edited)
        if let error = configError {
            preferences = previous
            throw MouseError.message(error)
        }
    }

    package func rewriteConfigFile() { writeConfigFile(force: true) }

    private func fileModified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path))?[
            .modificationDate] as? Date
    }

    private func syncConfigFile() {
        guard let url = configURL else { return }
        let modified = fileModified(url)
        guard modified == nil || modified != configModified else { return }
        configModified = modified
        guard modified != nil, let text = try? String(contentsOf: url, encoding: .utf8) else {
            writeConfigFile(force: true)
            return
        }
        do {
            let next = try ConfigJSON.apply(text, to: preferences)
            configError = nil
            if next != preferences {
                preferences = next
                append("Applied changes from \(url.lastPathComponent)")
            }
        } catch {
            let message = error.localizedDescription
            if configError != message { append("\(url.lastPathComponent): \(message)") }
            configError = message
        }
    }

    private func writeConfigFile(force: Bool = false, base: Preferences? = nil) {
        guard persistsSettings, let url = configURL else { return }
        if !force, let text = try? String(contentsOf: url, encoding: .utf8) {
            do {
                var current = try ConfigJSON.apply(text, to: base ?? preferences)
                current.resumeMappings = preferences.resumeMappings
                if current == preferences {
                    configError = nil
                    return
                }
            } catch {
                // Leave a broken file alone so the user can fix it.
                configError = error.localizedDescription
                return
            }
        }
        do {
            let destination = url.resolvingSymlinksInPath()
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try ConfigJSON.encode(preferences).write(to: destination, atomically: true, encoding: .utf8)
            configModified = fileModified(url)
            configError = nil
        } catch {
            configError = "Could not write \(url.path): \(error.localizedDescription)"
        }
    }

    package func setRecordingShortcut(_ recording: Bool) {
        guard recordingShortcut != recording else { return }
        recordingShortcut = recording
        if recording { cancelInput() }
    }

    private func connectIfNeeded() {
        guard startsHardware, !sleeping, !quitting, !busy, !enabled, !needsRelease,
            mouse.connection == nil
        else { return }
        guard !logitechRunning else {
            status = "Waiting for Logitech's mouse agent to stop"
            return
        }
        do { try mouse.start() } catch {
            let message = error.localizedDescription
            if status != message { append(message) }
            status = message
        }
    }

    private func maintainConnection() async {
        guard !sleeping, !quitting, !busy else { return }
        if enabled {
            if appliedConfiguration != preferences.hardwareConfiguration {
                await applyCurrentSettings()
            } else {
                await checkMouse()
            }
            return
        }
        guard !logitechRunning else {
            status = "Waiting for Logitech's mouse agent to stop"
            return
        }
        if needsRelease {
            await suspend(reason: "Buttons restored", forgetConnection: true)
            return
        }
        if mouse.recoveryPending {
            guard !mouse.isDiscovering else { return }
            mouse.forgetConnection()
            connected = false
        }
        connectIfNeeded()
        if preferences.resumeMappings && canEnable {
            await enable()
        } else if connected && preferences.resumeMappings && !preferences.testMode && !accessibility {
            let waiting = "Waiting for Accessibility permission for MX Forward Agent"
            if status != waiting { status = waiting }
        }
    }

    private func checkMouse() async {
        guard enabled, !busy else { return }
        if logitechRunning || (!preferences.testMode && !accessibility) {
            let reason =
                logitechRunning
                ? "Paused: Logitech's agent started" : "Paused: Accessibility permission is missing"
            await suspend(reason: reason)
            return
        }

        let epoch = operationEpoch
        do {
            let valid = try await mouse.verifyClaim()
            guard enabled, !busy, epoch == operationEpoch else { return }
            if !valid {
                await suspend(reason: "Button control was reset; reconnecting…", forgetConnection: true)
            }
        } catch {
            guard enabled, !busy, epoch == operationEpoch else { return }
            append(error.localizedDescription)
            await suspend(reason: "Waiting for the mouse to reconnect", forgetConnection: true)
        }
    }

    private func append(_ text: String) {
        log.append("\(Date().formatted(date: .omitted, time: .standard))  \(text)")
        if log.count > 60 { log.removeFirst(log.count - 60) }
    }

    private func refreshSystemState() {
        guard startsHardware else { return }
        let natural = UserDefaults.standard.object(forKey: "com.apple.swipescrolldirection") as? Bool ?? true
        if horizontalNatural != natural {
            horizontalNatural = natural
            horizontalWheel.cancel()
        }
        let trusted = AXIsProcessTrusted()
        if accessibility != trusted { accessibility = trusted }
        let monitoring = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        if inputMonitoring != monitoring { inputMonitoring = monitoring }
        // Free temporary app data after each scan to prevent memory growth.
        let logitech = autoreleasepool {
            NSWorkspace.shared.runningApplications.contains {
                $0.bundleIdentifier == "com.logi.cp-dev-mgr"
                    || $0.executableURL?.lastPathComponent == "logioptionsplus_agent"
            }
        }
        if logitechRunning != logitech { logitechRunning = logitech }
    }

    package func discover() {
        guard !enabled, !busy, !needsRelease else { return }
        mouse.forgetConnection()
        connected = false
        connectIfNeeded()
    }

    package func enable() async {
        guard startsHardware, !busy, !enabled, !needsRelease, !sleeping, !quitting,
            !mouse.recoveryPending
        else { return }
        refreshSystemState()
        guard !logitechRunning else {
            status = "Stop Logitech's background agent before enabling."
            return
        }
        guard preferences.hasMappings, preferences.testMode || accessibility
        else {
            status =
                "Choose a mouse control and grant Accessibility for live actions."
            return
        }
        busy = true
        defer {
            busy = false
            needsRelease = mouse.claimed && !enabled
            if enabled && appliedConfiguration != preferences.hardwareConfiguration {
                scheduleSettingsApply()
            }
        }
        operationEpoch += 1
        let epoch = operationEpoch
        let configuration = preferences.hardwareConfiguration
        do {
            try await mouse.claim(
                configuration.controls, movement: configuration.movementControls,
                wheelMode: configuration.wheelMode, horizontalInverted: configuration.horizontalInverted,
                horizontalDiverted: configuration.horizontalDiverted)
            guard epoch == operationEpoch else {
                try await mouse.release()
                return
            }
            if !preferences.resumeMappings { preferences.resumeMappings = true }
            appliedConfiguration = configuration
            enabled = true
            status =
                preferences.testMode
                ? "Test mode active · mouse actions are shown"
                : "Selected mouse mappings active"
            append(status)
        } catch {
            if epoch == operationEpoch { status = error.localizedDescription }
            append(error.localizedDescription)
        }
    }

    package func pause() async {
        guard !busy else { return }
        if preferences.resumeMappings { preferences.resumeMappings = false }
        await suspend(reason: "Paused · buttons returned to the mouse")
    }

    private func suspend(reason: String, forgetConnection: Bool = false) async {
        guard !busy else { return }
        operationEpoch += 1
        let epoch = operationEpoch
        cancelInput()
        enabled = false
        appliedConfiguration = nil
        busy = true
        defer {
            busy = false
            needsRelease = mouse.claimed
        }
        do {
            try await mouse.release()
            guard epoch == operationEpoch else { return }
            if forgetConnection {
                mouse.forgetConnection()
                connected = false
            }
            status = reason
            append(status)
        } catch {
            if epoch == operationEpoch {
                status = "Could not restore a button. Retry Pause, or power-cycle the mouse."
            }
            append(error.localizedDescription)
        }
    }

    private func finishAppSwitch() {
        guard appSwitcherControl != nil else { return }
        appSwitcherControl = nil
        KeyboardOutput.releaseCommand()
    }

    private func cancelInput(testMode: Bool? = nil) {
        suppressedControls.formUnion(heldControls)
        for control in Array(gestures.keys) {
            perform(gestures[control]?.cancel() ?? [], from: control, testMode: testMode)
        }
        finishAppSwitch()
        gestures.removeAll()
        actionAnchors.removeAll()
        dragPointer = nil
        for task in gestureTasks.values { task.cancel() }
        gestureTasks.removeAll()
        wheel.cancel()
        horizontalWheel.cancel()
    }

    private func reportsMovement(_ control: MouseControl) -> Bool {
        appliedConfiguration?.movementControls.contains(control) ?? false
    }

    private func physicalPress(_ control: MouseControl, down: Bool) {
        if down != heldControls.contains(control) {
            if down { heldControls.insert(control) } else { heldControls.remove(control) }
        }
        if !down && appSwitcherControl == control { finishAppSwitch() }
        if suppressedControls.contains(control) {
            if !down { suppressedControls.remove(control) }
            return
        }
        guard enabled, !recordingShortcut, preferences.controls.contains(control) else {
            if down { suppressedControls.insert(control) }
            return
        }
        // Every button report repeats the state of all held buttons.
        guard down != (gestures[control]?.isPressed ?? false) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard down else {
            let events = gestures[control]?.up(at: now) ?? []
            if gestures[control]?.isActive == true, let anchor = actionAnchors[control] {
                actionAnchors[control] = (anchor.press, anchor.press)
            }
            perform(events, from: control)
            updateGestureTimer(for: control)
            if preferences.buttons[control].dragScroll { dragPointer = nil }
            return
        }
        // Movement reports don't say which button is held, so two dragging buttons can't share them.
        if reportsMovement(control), let other = gestures.keys.first(where: {
            gestures[$0]?.isPressed == true && reportsMovement($0)
        }) {
            if appSwitcherControl == other { finishAppSwitch() }
            for button in [control, other] {
                gestureTasks.removeValue(forKey: button)?.cancel()
                let events = gestures[button]?.cancel() ?? []
                gestures[button] = nil
                perform(events, from: button)
                actionAnchors[button] = nil
            }
            dragPointer = nil
            suppressedControls.formUnion([control, other])
            append("Cancelled: \(other.name) and \(control.name) were held together")
            return
        }
        let mapping = preferences.buttons[control]
        let options = ButtonGesture.Options(
            holdDelay: mapping.hold.isNone ? nil : mapping.holdMilliseconds / 1000,
            dragDistance: 120 / mapping.dragSensitivity, verticalZoom: mapping.verticalZoom,
            zoomSpeed: mapping.zoomSpeed, discardFirstReport: mouse.connection?.discardFirstMovement ?? false,
            dragScroll: mapping.dragScroll, scrollSpeed: mapping.dragSensitivity,
            doubleClickInterval: mapping.doubleClick.isNone ? nil : NSEvent.doubleClickInterval)
        var gesture = gestures[control] ?? ButtonGesture()
        let events = gesture.down(at: now, options: options)
        gestures[control] = gesture
        perform(events, from: control)
        let anchor = CGEvent(source: nil)?.location ?? .zero
        actionAnchors[control] = (anchor, actionAnchors[control]?.click)
        if mapping.dragScroll { dragPointer = PointerOutput(at: anchor) }
        lastAction = "\(control.name) pressed…"
        updateGestureTimer(for: control)
    }

    private func updateGestureTimer(for control: MouseControl) {
        gestureTasks.removeValue(forKey: control)?.cancel()
        guard let gesture = gestures[control], gesture.isActive else {
            gestures[control] = nil
            actionAnchors[control] = nil
            return
        }
        guard let deadline = gesture.nextDeadline else { return }
        let delay = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        gestureTasks[control] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled, let self, self.enabled else { return }
            self.gestureTasks[control] = nil
            let events = self.gestures[control]?.advance(to: ProcessInfo.processInfo.systemUptime) ?? []
            self.perform(events, from: control)
            self.updateGestureTimer(for: control)
        }
    }

    private func perform(_ events: [ButtonGesture.Event], from control: MouseControl, testMode: Bool? = nil) {
        let testMode = testMode ?? preferences.testMode
        for event in events {
            switch event {
            case .action(let slot): perform(slot, of: control, testMode: testMode)
            case .zoom(let zoom): perform(zoom, from: control, testMode: testMode)
            case .pointer(let dx, let dy):
                // Keep normal cursor movement in test mode too.
                if dragPointer?.send(dx: dx, dy: dy) != true {
                    status = "Pointer movement could not be sent. Check Accessibility."
                }
            case .scroll(let scroll):
                lastAction = (testMode ? "Test: " : "") + "\(control.name) drag → Scroll & navigate"
                if !testMode && dragPointer?.sendScroll(scroll) != true {
                    status = "Scrolling could not be sent. Check Accessibility."
                }
            }
        }
    }

    private func perform(_ slot: ButtonSlot, of control: MouseControl, testMode: Bool) {
        let action = preferences.buttons[control][slot]
        let anchor = actionAnchors[control]
        let location = (slot == .click ? anchor?.click : nil) ?? anchor?.press ?? .zero
        if slot == .click { actionAnchors[control]?.click = nil }
        let name = slot == .doubleClick ? "double click" : slot.rawValue
        lastAction = (testMode ? "Test: " : "") + "\(control.name) \(name) → \(action.label)"
        append(lastAction)
        guard !testMode, !action.isNone else { return }
        if ActionOutput.send(action, at: location) {
            if let shortcut = action.shortcut, shortcut.keyCode == 48,
                shortcut.modifiers == CGEventFlags.maskCommand.rawValue
            {
                appSwitcherControl = control
                if !heldControls.contains(control) { finishAppSwitch() }
            }
        } else {
            status =
                action.kind == .script
                ? "Script could not be started. Check its path, executable permission, and #! interpreter."
                : "\(control.name) action could not be sent. Check Accessibility."
        }
    }

    private func perform(_ zoom: ZoomAction, from control: MouseControl, testMode: Bool) {
        switch zoom {
        case .begin:
            lastAction = "\(control.name) drag → Zoom"
            append("Zoom began")
        case .magnify(let amount):
            lastAction = "\(control.name) drag \(amount > 0 ? "up → Zoom in" : "down → Zoom out")"
        case .end, .cancel: append(zoom == .end ? "Zoom ended" : "Zoom cancelled")
        case .click: break
        }
        if !testMode && !ZoomOutput.send(zoom, at: actionAnchors[control]?.press ?? .zero) {
            status = "Zoom could not be sent. Check Accessibility."
        }
    }

    /// Stop input and restore the mouse without changing the saved Enable/Pause choice.
    package func shutdown() async -> Bool {
        quitting = true
        enabled = false
        appliedConfiguration = nil
        operationEpoch += 1
        monitorTask?.cancel()
        configTask?.cancel()
        settingsTask?.cancel()
        for observer in wakeObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        wakeObservers.removeAll()
        cancelInput()
        await mouse.stopDiscovery()
        let deadline = ContinuousClock.now + .seconds(20)
        while busy && ContinuousClock.now < deadline && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if busy {
            let restored = mouse.releaseImmediately()
            return restored && !mouse.recoveryPending
        }
        await suspend(reason: "Stopped · buttons returned to the mouse")
        return !mouse.claimed && !mouse.recoveryPending
    }
}
