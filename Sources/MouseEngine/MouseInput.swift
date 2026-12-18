import AppKit
import ForwardCore

@MainActor
final class MouseInput {
    private(set) var heldControls = Set<MouseControl>()
    private(set) var appSwitcherControls = Set<MouseControl>()
    private var wheel = WheelInterpreter()
    var horizontalWheel = ThumbWheelInterpreter()
    var horizontalNatural = true
    // Includes clicks waiting for a second press.
    private var gestures: [MouseControl: ButtonGesture] = [:]
    private var gestureTasks: [MouseControl: Task<Void, Never>] = [:]
    private var actionAnchors: [MouseControl: (press: CGPoint, click: CGPoint?)] = [:]
    private var launcher: (control: MouseControl, panel: LauncherPanel)?
    private var dragPointer: PointerOutput?
    var appliedConfiguration: MouseConfiguration?
    private var suppressedControls = Set<MouseControl>()
    let mouse: LogitechMouse
    private unowned let engine: MouseEngine
    var enabled: Bool { appliedConfiguration != nil }

    init(mouse: LogitechMouse, engine: MouseEngine) {
        self.mouse = mouse
        self.engine = engine
        mouse.onPress = { [weak self] control, down in self?.physicalPress(control, down: down) }
        mouse.onMovement = { [weak self] dx, dy in
            guard let self, self.enabled, !self.engine.isRecordingShortcut,
                let control = self.gestures.keys.first(where: {
                    self.gestures[$0]?.isPressed == true && self.reportsMovement($0)
                })
            else { return }
            let deadline = self.gestures[control]?.nextDeadline
            var events: [ButtonGesture.Event] = []
            if let deadline {
                let now = ProcessInfo.processInfo.systemUptime
                if now >= deadline { events = self.gestures[control]?.advance(to: now) ?? [] }
            }
            events += self.gestures[control]?.move(dx: dx, dy: dy) ?? []
            self.updateLauncher(for: control)
            self.perform(events, from: control)
            if self.gestures[control]?.nextDeadline != deadline { self.updateGestureTimer(for: control) }
        }
        mouse.onScroll = { [weak self] scroll, multiplier in
            guard let self, self.enabled, self.engine.preferences.wheelEnabled else { return }
            let pixels = self.wheel.pixels(
                for: scroll, multiplier: multiplier, speed: self.engine.preferences.wheelSpeed,
                natural: self.engine.preferences.wheelNatural,
                acceleration: self.engine.preferences.wheelAcceleration, at: ProcessInfo.processInfo.systemUptime)
            guard pixels != 0 else { return }
            let label =
                (self.engine.preferences.testMode ? "Test: " : "") + "Main wheel → \(pixels > 0 ? "up" : "down")"
            if self.engine.lastAction != label { self.engine.lastAction = label }
            if !self.engine.preferences.testMode && !WheelOutput.send(pixels: pixels) {
                self.engine.status = "Scrolling could not be sent. Check Accessibility."
            }
        }
        mouse.onHorizontalScroll = { [weak self] scroll, stepsPerDelta in
            guard let self, self.enabled, self.engine.preferences.horizontalSpeed != 1 else { return }
            let pixels = self.horizontalWheel.pixels(
                delta: scroll.delta, stepsPerDelta: stepsPerDelta,
                speed: self.engine.preferences.horizontalSpeed, natural: self.horizontalNatural)
            guard pixels != 0 else { return }
            let label =
                (self.engine.preferences.testMode ? "Test: " : "") + "Thumb wheel → \(pixels > 0 ? "left" : "right")"
            if self.engine.lastAction != label { self.engine.lastAction = label }
            if !self.engine.preferences.testMode && !WheelOutput.send(pixels: 0, horizontal: pixels) {
                self.engine.status = "Scrolling could not be sent. Check Accessibility."
            }
        }
    }

    func disable() {
        cancelInput()
        appliedConfiguration = nil
    }

    private func finishAppSwitch(_ control: MouseControl) {
        if appSwitcherControls.remove(control) != nil { engine.releaseCommandIfIdle() }
    }

    func cancelInput(testMode: Bool? = nil) {
        hideLauncher()
        suppressedControls.formUnion(heldControls)
        for control in Array(gestures.keys) {
            perform(gestures[control]?.cancel() ?? [], from: control, testMode: testMode)
        }
        for control in appSwitcherControls { finishAppSwitch(control) }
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
        if !down { finishAppSwitch(control) }
        if suppressedControls.contains(control) {
            if !down { suppressedControls.remove(control) }
            return
        }
        guard enabled, !engine.isRecordingShortcut, engine.preferences.controls.contains(control) else {
            if down { suppressedControls.insert(control) }
            return
        }
        // Every button report repeats the state of all held buttons.
        guard down != (gestures[control]?.isPressed ?? false) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard down else {
            if launcher?.control == control { hideLauncher() }
            let events = gestures[control]?.up(at: now) ?? []
            if gestures[control]?.isActive == true, let anchor = actionAnchors[control] {
                actionAnchors[control] = (anchor.press, anchor.press)
            }
            perform(events, from: control)
            updateGestureTimer(for: control)
            if engine.preferences.buttons[control].dragScroll { dragPointer = nil }
            return
        }
        // Movement reports don't say which button is held, so two dragging buttons can't share them.
        if reportsMovement(control), let other = gestures.keys.first(where: {
            gestures[$0]?.isPressed == true && reportsMovement($0)
        }) {
            hideLauncher()
            for button in [control, other] {
                finishAppSwitch(button)
                gestureTasks.removeValue(forKey: button)?.cancel()
                let events = gestures[button]?.cancel() ?? []
                gestures[button] = nil
                perform(events, from: button)
                actionAnchors[button] = nil
            }
            dragPointer = nil
            suppressedControls.formUnion([control, other])
            engine.append("Cancelled: \(other.name) and \(control.name) were held together")
            return
        }
        let mapping = engine.preferences.buttons[control]
        let options = ButtonGesture.Options(
            holdDelay: mapping.hold.isNone ? nil : mapping.holdMilliseconds / 1000,
            dragDistance: 120 / mapping.dragSensitivity, verticalZoom: mapping.verticalZoom,
            zoomSpeed: mapping.zoomSpeed, discardFirstReport: mouse.connection?.discardFirstMovement ?? false,
            dragScroll: mapping.dragScroll, scrollSpeed: mapping.dragSensitivity,
            doubleClickInterval: mapping.doubleClick.isNone ? nil : NSEvent.doubleClickInterval,
            launcher: ButtonSlot.directions.contains { mapping[$0].appPath != nil })
        var gesture = gestures[control] ?? ButtonGesture()
        let events = gesture.down(at: now, options: options)
        gestures[control] = gesture
        perform(events, from: control)
        let anchor = CGEvent(source: nil)?.location ?? .zero
        actionAnchors[control] = (anchor, actionAnchors[control]?.click)
        if mapping.dragScroll { dragPointer = PointerOutput(at: anchor) }
        engine.lastAction = "\(control.name) pressed…"
        updateGestureTimer(for: control)
    }

    private func hideLauncher() {
        launcher?.panel.orderOut(nil)
        launcher = nil
    }

    private func updateLauncher(for control: MouseControl) {
        guard let gesture = gestures[control], gesture.isSelecting else { return }
        if launcher == nil {
            let panel = LauncherPanel(mapping: engine.preferences.buttons[control])
            launcher = (control, panel)
            panel.highlight(gesture.previewDirection)
            panel.orderFrontRegardless()
        } else {
            launcher?.panel.highlight(gesture.previewDirection)
        }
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
        let testMode = testMode ?? engine.preferences.testMode
        for event in events {
            switch event {
            case .action(let slot): perform(slot, of: control, testMode: testMode)
            case .zoom(let zoom): perform(zoom, from: control, testMode: testMode)
            case .pointer(let dx, let dy):
                // Keep normal cursor movement in test mode too.
                if dragPointer?.send(dx: dx, dy: dy) != true {
                    engine.status = "Pointer movement could not be sent. Check Accessibility."
                }
            case .scroll(let scroll):
                engine.lastAction = (testMode ? "Test: " : "") + "\(control.name) drag → Scroll & navigate"
                if !testMode && dragPointer?.sendScroll(scroll) != true {
                    engine.status = "Scrolling could not be sent. Check Accessibility."
                }
            }
        }
    }

    private func perform(_ slot: ButtonSlot, of control: MouseControl, testMode: Bool) {
        let action = engine.preferences.buttons[control][slot]
        let anchor = actionAnchors[control]
        let location = (slot == .click ? anchor?.click : nil) ?? anchor?.press ?? .zero
        if slot == .click { actionAnchors[control]?.click = nil }
        let name = slot == .doubleClick ? "double click" : slot.rawValue
        engine.lastAction = (testMode ? "Test: " : "") + "\(control.name) \(name) → \(action.label)"
        engine.append(engine.lastAction)
        guard !testMode, !action.isNone else { return }
        let sent = ActionOutput.send(action, at: location) { [weak engine] error in
            engine?.status = "Could not open app. \(error.localizedDescription)"
        }
        if sent {
            if let shortcut = action.shortcut, shortcut.keyCode == 48,
                shortcut.modifiers == CGEventFlags.maskCommand.rawValue
            {
                appSwitcherControls.insert(control)
                if !heldControls.contains(control) { finishAppSwitch(control) }
            }
        } else if action.kind == .app {
            engine.status = "App not found. Choose an installed app in Settings."
        } else {
            engine.status =
                action.kind == .script
                ? "Script could not be started. Check its path, executable permission, and #! interpreter."
                : "\(control.name) action could not be sent. Check Accessibility."
        }
    }

    private func perform(_ zoom: ZoomAction, from control: MouseControl, testMode: Bool) {
        switch zoom {
        case .begin:
            engine.lastAction = "\(control.name) drag → Zoom"
            engine.append("Zoom began")
        case .magnify(let amount):
            engine.lastAction = "\(control.name) drag \(amount > 0 ? "up → Zoom in" : "down → Zoom out")"
        case .end, .cancel: engine.append(zoom == .end ? "Zoom ended" : "Zoom cancelled")
        case .click: break
        }
        if !testMode && !ZoomOutput.send(zoom, at: actionAnchors[control]?.press ?? .zero) {
            engine.status = "Zoom could not be sent. Check Accessibility."
        }
    }

}
