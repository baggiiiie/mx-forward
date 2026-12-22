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
    private var inputs: [MouseInput] = []
    func releaseCommandIfIdle() {
        if inputs.allSatisfy({ $0.appSwitcherControls.isEmpty }) { KeyboardOutput.releaseCommand() }
    }

    package var enabled: Bool { inputs.contains(where: \.enabled) }
    @Published package private(set) var busy = false
    package var connected: Bool { !inputs.isEmpty }
    @Published package private(set) var accessibility = false
    @Published package private(set) var inputMonitoring = false
    @Published package private(set) var logitechRunning = false
    package var needsRelease: Bool { inputs.contains { !$0.enabled && $0.mouse.claimed } }
    package var heldControls: Set<MouseControl> {
        inputs.reduce(into: []) { $0.formUnion($1.heldControls) }
    }
    @Published package private(set) var configError: String?
    private let configURL: URL?
    private var configModified: Date?
    private var configTask: Task<Void, Never>?
    private let hub: LogitechHub
    private var horizontalNatural = true
    private let startsHardware: Bool
    private let persistsSettings: Bool
    private let preferenceStore: UserDefaults
    private var settingsTask: Task<Void, Never>?
    private var recordingShortcut = false
    package var isRecordingShortcut: Bool { recordingShortcut }

    package var canEnable: Bool {
        inputs.contains { !$0.mouse.recoveryPending && !$0.mouse.claimed }
            && !enabled && !busy && !sleeping && !quitting
            && !logitechRunning && preferences.hasMappings
            && (preferences.testMode || accessibility)
    }
    private var operationEpoch = 0
    private var sleeping = false
    private var quitting = false
    private var maintenanceCycle = 0
    private var monitorTask: Task<Void, Never>?
    private var wakeObservers: [NSObjectProtocol] = []

    package init(
        hub device: LogitechHub? = nil, configURL: URL? = nil,
        initialPreferences: Preferences? = nil, startsHardware: Bool = true,
        persistsSettings: Bool = true, preferenceStore: UserDefaults = .standard
    ) {
        self.hub = device ?? LogitechHub()
        self.configURL = configURL
        self.startsHardware = startsHardware
        self.persistsSettings = persistsSettings
        self.preferenceStore = preferenceStore
        self.preferences = initialPreferences ?? Preferences.load(defaults: preferenceStore)
        hub.onLog = { [weak self] in self?.append($0) }
        hub.onStatus = { [weak self] text in
            guard let self, !self.enabled else { return }
            self.status = text
        }
        hub.onConnect = { [weak self] mouse in
            guard let self else { return }
            let input = MouseInput(mouse: mouse, engine: self)
            input.horizontalNatural = self.horizontalNatural
            self.inputs.append(input)
            mouse.onDisconnect = { [weak self, weak input] in
                guard let self, let input else { return }
                input.disable()
                self.inputs.removeAll { $0 === input }
                self.status = self.connected ? self.mappingStatus : "Waiting for your MX Master 3S"
            }
            if self.preferences.resumeMappings { self.scheduleSettingsApply() }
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
                    self.releaseImmediately()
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
                    self.discover()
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
        for input in inputs { input.cancelInput(testMode: old.testMode) }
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
        if recording { for input in inputs { input.cancelInput() } }
    }

    func append(_ text: String) {
        log.append("\(Date().formatted(date: .omitted, time: .standard))  \(text)")
        if log.count > 60 { log.removeFirst(log.count - 60) }
    }

    private func refreshSystemState() {
        guard startsHardware else { return }
        let natural = UserDefaults.standard.object(forKey: "com.apple.swipescrolldirection") as? Bool ?? true
        if horizontalNatural != natural {
            horizontalNatural = natural
            for input in inputs {
                input.horizontalNatural = natural
                input.horizontalWheel.cancel()
            }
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

    private var mappingStatus: String {
        let count = inputs.filter(\.enabled).count
        if count == 0 { return "\(inputs.count) connected · mappings paused" }
        let mode = preferences.testMode ? "Test mode active" : "Mappings active"
        return count == 1 ? mode : "\(mode) · \(count) mice"
    }

    private func connectIfNeeded(scanOccupied: Bool = true) {
        guard startsHardware, !sleeping, !quitting, !logitechRunning else { return }
        do { try hub.start(scanOccupied: scanOccupied) } catch {
            if status != error.localizedDescription { append(error.localizedDescription) }
            status = error.localizedDescription
        }
    }

    package func discover() {
        guard !enabled, !busy else { return }
        for input in inputs where !input.mouse.claimed { input.mouse.disconnect() }
        connectIfNeeded()
    }

    private func maintainConnection() async {
        guard !sleeping, !quitting, !busy else { return }
        // Stagger checks (6s) and scans for additional mice (12s) on the 3s timer.
        maintenanceCycle = (maintenanceCycle + 1) % 4
        connectIfNeeded(scanOccupied: maintenanceCycle == 1)
        if logitechRunning || (!preferences.testMode && !accessibility) {
            if enabled || needsRelease { await restoreAll() }
            status = logitechRunning ? "Waiting for Logitech's mouse agent to stop"
                : "Waiting for Accessibility permission for MX Forward Agent"
            return
        }
        let epoch = operationEpoch
        for input in inputs where input.enabled && maintenanceCycle.isMultiple(of: 2) {
            let valid: Bool
            do {
                do {
                    valid = try await input.mouse.verifyClaim()
                } catch MouseError.timeout {
                    guard epoch == operationEpoch, !busy, input.enabled else { return }
                    append("Mouse check timed out. Retrying with mappings active.")
                    valid = try await input.mouse.verifyClaim()
                }
            } catch {
                append(error.localizedDescription)
                valid = false
            }
            guard epoch == operationEpoch, !busy else { return }
            if !valid {
                busy = true
                input.disable()
                await restore(input)
                busy = false
                if !input.mouse.claimed { input.mouse.disconnect() }
            }
        }
        await applyCurrentSettings()
    }

    package func enable() async {
        refreshSystemState()
        guard canEnable else { return }
        await applyCurrentSettings(enabling: true)
    }

    private func applyCurrentSettings(enabling: Bool = false) async {
        guard startsHardware, !busy, !sleeping, !quitting, !logitechRunning else { return }
        let configuration = preferences.hardwareConfiguration
        operationEpoch += 1
        let epoch = operationEpoch
        busy = true
        defer {
            busy = false
            if configuration != preferences.hardwareConfiguration { scheduleSettingsApply() }
        }
        var changed = false
        for input in inputs {
            guard epoch == operationEpoch else { return }
            let mouse = input.mouse
            if input.appliedConfiguration == configuration { continue }
            if mouse.claimed {
                input.disable()
                await restore(input)
                guard epoch == operationEpoch else { return }
                if mouse.claimed { continue }
            }
            if mouse.recoveryPending {
                mouse.disconnect()
                continue
            }
            guard enabling || preferences.resumeMappings, preferences.hasMappings,
                preferences.testMode || accessibility, mouse.connection != nil else { continue }
            do {
                try await mouse.claim(
                    configuration.controls, movement: configuration.movementControls,
                    wheelMode: configuration.wheelMode, horizontalInverted: configuration.horizontalInverted,
                    horizontalDiverted: configuration.horizontalDiverted)
                guard epoch == operationEpoch else {
                    await restore(input)
                    return
                }
                guard mouse.connection != nil else { continue }
                input.appliedConfiguration = configuration
                if !preferences.resumeMappings { preferences.resumeMappings = true }
                changed = true
            } catch {
                status = error.localizedDescription
                append(status)
            }
        }
        if changed {
            status = mappingStatus
            append(status)
        } else if connected && !preferences.hasMappings && !needsRelease {
            status = "No mouse controls enabled"
        }
    }

    package func pause() async {
        guard !busy else { return }
        if preferences.resumeMappings { preferences.resumeMappings = false }
        await restoreAll()
        if !needsRelease { status = "Paused · buttons returned to the mouse" }
    }

    private func restore(_ input: MouseInput) async {
        do { try await input.mouse.release() } catch {
            status = "Could not restore a button. Retry Pause, or power-cycle the mouse."
            append(error.localizedDescription)
        }
    }

    private func restoreAll() async {
        operationEpoch += 1
        busy = true
        for input in inputs { input.disable() }
        for input in inputs { await restore(input) }
        busy = false
    }

    private func releaseImmediately() {
        for input in inputs {
            input.disable()
            _ = input.mouse.releaseImmediately()
        }
    }

    /// Stop input and restore all mice without changing the saved Enable/Pause choice.
    package func shutdown() async -> Bool {
        quitting = true
        operationEpoch += 1
        monitorTask?.cancel()
        configTask?.cancel()
        settingsTask?.cancel()
        for observer in wakeObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        wakeObservers.removeAll()
        for input in inputs { input.disable() }
        await hub.stopDiscovery()
        let deadline = ContinuousClock.now + .seconds(20)
        while busy && ContinuousClock.now < deadline && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if busy { releaseImmediately() } else { await restoreAll() }
        return !needsRelease && !inputs.contains { $0.mouse.recoveryPending }
    }
}
