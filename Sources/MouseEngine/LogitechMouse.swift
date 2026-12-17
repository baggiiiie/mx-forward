import ForwardCore
import Foundation
import IOKit.hid

@MainActor
final class LogitechMouse {
    struct Connection: Equatable {
        let endpoint: UInt
        let slot: UInt8
        let feature: UInt8
        let unitID: UInt32
        let key: String
        let informationFeature: UInt8
        let discardFirstMovement: Bool
        let availableControls: Set<MouseControl>
        /// Buttons that can report movement while held.
        let movementControls: Set<MouseControl>
    }
    private unowned let hub: LogitechHub
    private let legacyURL: URL?
    let recoveryURL: URL?
    private(set) var connection: Connection?
    private(set) var recoveryPending = false
    private var claims: [MouseControl: ControlReporting] = [:]
    private var movementClaims = Set<MouseControl>()
    private struct WheelClaim: Codable {
        var feature: UInt8
        var shiftFeature: UInt8
        let multiplier: UInt8
        let originalMode: UInt8
        let originalShift: [UInt8]
        let desiredMode: UInt8
        let desiredShift: [UInt8]?
    }
    private var wheelClaim: WheelClaim?
    private struct HorizontalClaim {
        let feature: UInt8
        let original: ThumbWheelReporting
        let inverted: Bool
        let stepsPerDelta: Double?
        var diverted: Bool { stepsPerDelta != nil }
    }
    private var horizontalClaim: HorizontalClaim?
    var claimed: Bool { !claims.isEmpty || wheelClaim != nil || horizontalClaim != nil }
    var onPress: (MouseControl, Bool) -> Void = { _, _ in }
    var onMovement: (Int16, Int16) -> Void = { _, _ in }
    var onScroll: (WheelScroll, UInt8) -> Void = { _, _ in }
    var onHorizontalScroll: (ThumbWheelScroll, Double) -> Void = { _, _ in }
    var onDisconnect: () -> Void = {}

    init(hub: LogitechHub, connection: Connection, recoveryURL: URL?) {
        self.hub = hub
        self.connection = connection
        legacyURL = recoveryURL
        self.recoveryURL = recoveryURL?.deletingPathExtension().appendingPathExtension("\(connection.key).json")
    }

    // A Bolt receiver can stay plugged in while its paired mouse changes.
    private func checkIdentity(_ c: Connection) async throws {
        guard c.slot != 0xFF else { return }
        let current = try await hub.unitID(c.endpoint, c.slot, c.informationFeature)
        guard current == c.unitID else {
            disconnect()
            throw MouseError.message("Mouse changed. Rediscovering…")
        }
    }

    func claim(
        _ controls: Set<MouseControl>, movement: Set<MouseControl> = [], wheelMode: WheelMode? = nil,
        horizontalInverted: Bool? = nil, horizontalDiverted: Bool = false
    ) async throws {
        guard let c = connection else { throw MouseError.message("Discover your mouse first.") }
        guard !recoveryPending else { throw MouseError.message("Mouse recovery is still pending.") }
        guard !claimed else { return }
        guard !controls.isEmpty || wheelMode != nil || horizontalInverted != nil || horizontalDiverted else {
            throw MouseError.message("Choose a mouse control to enable.")
        }
        let unavailable = controls.subtracting(c.availableControls)
        if !unavailable.isEmpty {
            throw MouseError.message(
                "Mouse control unavailable: \(unavailable.sorted().map(\.name).joined(separator: ", ")).")
        }
        let movement = movement.intersection(controls)
        let stationary = movement.subtracting(c.movementControls)
        if !stationary.isEmpty {
            throw MouseError.message(
                "Dragging isn't supported on: \(stationary.sorted().map(\.name).joined(separator: ", ")).")
        }
        do {
            try await checkIdentity(c)
            for control in controls.sorted() {
                let settings = try await readReporting(control, c)
                guard connection == c else {
                    throw MouseError.message("Mouse connection changed. Discover again.")
                }
                // Keep cleanup state even if the write succeeds but its reply is lost.
                let rawMovement = movement.contains(control)
                claims[control] = settings
                if rawMovement { movementClaims.insert(control) }
                try saveRecovery(c)
                _ = try await hub.request(
                    c.endpoint, c.slot, c.feature, 3,
                    settings.parameters(divert: true, rawMovement: rawMovement))
                let state = try await readReporting(control, c)
                guard state.temporarilyDiverted, state.remap == settings.remap,
                    state.rawMovement == rawMovement
                else {
                    throw MouseError.message("The mouse did not confirm control of \(control.name).")
                }
                hub.onLog("Claimed \(control.name)\(rawMovement ? " with raw movement" : "")")
            }
            if let wheelMode { try await claimWheel(wheelMode, c) }
            if horizontalInverted != nil || horizontalDiverted {
                try await claimHorizontal(horizontalInverted, diverted: horizontalDiverted, c)
            }
        } catch {
            // Cleanup must still run when the caller was cancelled.
            try? await Task {
                try await self.release()
                await self.disconnectIfUnavailable(c)
            }.value
            throw error
        }
    }

    func release() async throws {
        guard claimed, let c = connection else { return }
        do { try await checkIdentity(c) } catch {
            await disconnectIfUnavailable(c)
            throw error
        }
        var failure: Error?
        if horizontalClaim != nil {
            do { try await releaseHorizontal(c) } catch { failure = error }
        }
        if wheelClaim != nil {
            do { try await releaseWheel(c) } catch { failure = failure ?? error }
        }
        for control in claims.keys.sorted() {
            do {
                let settings = try await readReporting(control, c)
                _ = try await hub.request(c.endpoint, c.slot, c.feature, 3, settings.parameters(divert: false))
                let state = try await readReporting(control, c)
                guard !state.diverted, !state.persistent, state.remap == settings.remap,
                    !state.rawMovement
                else {
                    throw MouseError.message("Mouse did not confirm restoration of \(control.name).")
                }
                claims.removeValue(forKey: control)
                movementClaims.remove(control)
                hub.onLog("Restored \(control.name)")
            } catch { failure = failure ?? error }
        }
        try saveRecovery(c)
        if !claimed { recoveryPending = false }
        if let failure {
            await disconnectIfUnavailable(c)
            if connection == c { throw failure }
        }
    }

    /// Sleep cleanup cannot wait for a reply on the main run loop.
    func releaseImmediately() -> Bool {
        guard let c = connection, let device = hub.devices[c.endpoint] else { return !claimed }
        if let horizontal = horizontalClaim,
            writeImmediately(
                device, c, feature: horizontal.feature, function: 2,
                payload: horizontal.original.parameters(
                    inverted: horizontal.original.inverted, diverted: false))
        {
            horizontalClaim = nil
        }
        if let wheel = wheelClaim {
            let shiftRestored =
                wheel.desiredShift == nil
                || writeImmediately(
                    device, c, feature: wheel.shiftFeature, function: 1, payload: wheel.originalShift)
            let modeRestored = writeImmediately(
                device, c, feature: wheel.feature, function: 2, payload: [wheel.originalMode])
            if shiftRestored && modeRestored { wheelClaim = nil }
        }
        for control in claims.keys.sorted() {
            guard let settings = claims[control] else { continue }
            if writeImmediately(
                device, c, feature: c.feature, function: 3, payload: settings.parameters(divert: false))
            {
                claims.removeValue(forKey: control)
                movementClaims.remove(control)
            }
        }
        return !claimed
    }

    func verifyClaim() async throws -> Bool {
        guard claimed, let c = connection else { return false }
        try await checkIdentity(c)
        for control in claims.keys.sorted() {
            guard let original = claims[control] else { return false }
            let state = try await readReporting(control, c)
            guard state.temporarilyDiverted, state.remap == original.remap,
                state.rawMovement == movementClaims.contains(control)
            else { return false }
        }
        if let horizontal = horizontalClaim {
            let state = try await readHorizontal(c, feature: horizontal.feature)
            guard state.inverted == horizontal.inverted, state.diverted == horizontal.diverted else {
                return false
            }
        }
        if wheelClaim != nil { return try await verifyWheel(c) }
        return true
    }

    private func readReporting(_ control: MouseControl, _ c: Connection) async throws -> ControlReporting {
        let response: HIDPacket
        do {
            response = try await hub.request(c.endpoint, c.slot, c.feature, 2, control.query)
        } catch MouseError.timeout {
            // A missed receiver reply should not interrupt an otherwise healthy mapping.
            hub.onLog("Retrying settings read for \(control.name)")
            response = try await hub.request(c.endpoint, c.slot, c.feature, 2, control.query)
        }
        guard let state = ControlReporting(response.payload, control: control) else {
            throw MouseError.message("Unexpected settings response for \(control.name).")
        }
        return state
    }

    func disconnect() {
        guard connection != nil else { return }
        connection = nil
        claims.removeAll()
        movementClaims.removeAll()
        wheelClaim = nil
        horizontalClaim = nil
        hub.forget(self)
        onDisconnect()
    }

    private func disconnectIfUnavailable(_ c: Connection) async {
        guard connection == c,
            !claimed || recoveryURL.map({ FileManager.default.fileExists(atPath: $0.path) }) == true
        else { return }
        do {
            _ = try await hub.request(c.endpoint, c.slot, 0, 1, [0, 0, 0xA7])
        } catch MouseError.hidpp1(let code) where code == 0x04 || code == 0x09 {
            if connection == c { disconnect() }
        } catch {}
    }

    func received(_ packet: HIDPacket) {
        guard claimed, let c = connection else { return }
        if let wheel = wheelClaim, packet.feature == wheel.feature {
            if let scroll = WheelScroll(packet) { onScroll(scroll, wheel.multiplier) }
            return
        }
        if let horizontal = horizontalClaim, let steps = horizontal.stepsPerDelta,
            packet.feature == horizontal.feature
        {
            if let scroll = ThumbWheelScroll(packet) { onHorizontalScroll(scroll, steps) }
            return
        }
        guard c.feature == packet.feature else { return }
        if packet.function == 0 {
            for control in claims.keys.sorted() {
                onPress(control, packet.pressedControls.contains(control.rawValue))
            }
        } else if !movementClaims.isEmpty, let movement = packet.movement {
            onMovement(movement.dx, movement.dy)
        }
    }

}

extension LogitechMouse {
    private func claimWheel(_ mode: WheelMode, _ c: Connection) async throws {
        let wheel = try await hub.feature(0x2121, c.endpoint, c.slot)
        let shift = try await hub.feature(0x2110, c.endpoint, c.slot)
        let caps = try await hub.request(c.endpoint, c.slot, wheel, 0)
        let currentMode = try await hub.request(c.endpoint, c.slot, wheel, 1)
        let currentShift = try await hub.request(c.endpoint, c.slot, shift, 0)
        guard caps.payload[0] > 0, connection == c else {
            throw MouseError.message("Main-wheel settings unavailable. Reconnect the mouse.")
        }
        let desiredShift: [UInt8]?
        switch mode {
        case .unchanged: desiredShift = nil
        case .ratchet: desiredShift = [2, 255]
        case .freeSpin: desiredShift = [1, currentShift.payload[1]]
        }
        let settings = WheelClaim(
            feature: wheel, shiftFeature: shift, multiplier: caps.payload[0],
            // Clear diversion on restoration, including after an interrupted earlier session.
            originalMode: currentMode.payload[0] & ~1,
            originalShift: Array(currentShift.payload.prefix(2)),
            desiredMode: (currentMode.payload[0] | 3) & ~4, desiredShift: desiredShift)
        wheelClaim = settings
        try saveRecovery(c)
        if let desiredShift {
            _ = try await hub.request(c.endpoint, c.slot, shift, 1, desiredShift)
        }
        _ = try await hub.request(c.endpoint, c.slot, wheel, 2, [settings.desiredMode])
        guard try await verifyWheel(c) else {
            throw MouseError.message("The mouse did not confirm main-wheel control.")
        }
        hub.onLog("Claimed main wheel · \(mode.label)")
    }

    private func verifyWheel(_ c: Connection) async throws -> Bool {
        guard let wheel = wheelClaim else { return false }
        let mode = try await hub.request(c.endpoint, c.slot, wheel.feature, 1)
        guard mode.payload[0] == wheel.desiredMode else { return false }
        if let desired = wheel.desiredShift {
            let shift = try await hub.request(c.endpoint, c.slot, wheel.shiftFeature, 0)
            guard Array(shift.payload.prefix(2)) == desired else { return false }
        }
        return true
    }

    private func releaseWheel(_ c: Connection) async throws {
        guard let wheel = wheelClaim else { return }
        // Restore native scrolling even if the ratchet command fails.
        var failure: Error?
        if wheel.desiredShift != nil {
            do {
                _ = try await hub.request(c.endpoint, c.slot, wheel.shiftFeature, 1, wheel.originalShift)
                let shift = try await hub.request(c.endpoint, c.slot, wheel.shiftFeature, 0)
                guard Array(shift.payload.prefix(2)) == wheel.originalShift else {
                    throw MouseError.message("Mouse did not confirm the previous wheel mode.")
                }
            } catch { failure = error }
        }
        do {
            _ = try await hub.request(c.endpoint, c.slot, wheel.feature, 2, [wheel.originalMode])
            let mode = try await hub.request(c.endpoint, c.slot, wheel.feature, 1)
            guard mode.payload[0] == wheel.originalMode else {
                throw MouseError.message("Mouse did not confirm native scrolling.")
            }
        } catch { failure = failure ?? error }
        if let failure { throw failure }
        wheelClaim = nil
        hub.onLog("Restored main wheel")
    }

    private func writeImmediately(
        _ device: IOHIDDevice, _ c: Connection, feature: UInt8, function: UInt8, payload: [UInt8]
    ) -> Bool {
        let bytes = HIDPacket.request(
            device: c.slot, feature: feature, function: function, softwareID: 15, payload: payload,
            longReport: hub.isBluetooth(device))
        return bytes.withUnsafeBufferPointer {
            IOHIDDeviceSetReport(
                device, kIOHIDReportTypeOutput, CFIndex(bytes[0]), $0.baseAddress!, bytes.count)
                == kIOReturnSuccess
        }
    }
}

extension LogitechMouse {
    private func readHorizontal(_ c: Connection, feature: UInt8) async throws -> ThumbWheelReporting {
        let response = try await hub.request(c.endpoint, c.slot, feature, 1)
        guard let state = ThumbWheelReporting(response.payload) else {
            throw MouseError.message("Unexpected thumb-wheel settings response.")
        }
        return state
    }

    private func claimHorizontal(_ inverted: Bool?, diverted: Bool, _ c: Connection) async throws {
        let index = try await hub.feature(0x2150, c.endpoint, c.slot)
        let original = try await readHorizontal(c, feature: index)
        let inverted = inverted ?? original.inverted
        var stepsPerDelta: Double?
        if diverted {
            let info = try await hub.request(c.endpoint, c.slot, index, 0)
            guard let resolution = ThumbWheelResolution(info.payload) else {
                throw MouseError.message("Invalid thumb-wheel resolution.")
            }
            stepsPerDelta = resolution.stepsPerDelta
        }
        guard connection == c else { throw MouseError.message("Mouse connection changed. Reconnect.") }
        horizontalClaim = HorizontalClaim(
            feature: index, original: original, inverted: inverted, stepsPerDelta: stepsPerDelta)
        try saveRecovery(c)
        let desired = original.parameters(inverted: inverted, diverted: diverted)
        _ = try await hub.request(c.endpoint, c.slot, index, 2, desired)
        let confirmed = try await readHorizontal(c, feature: index)
        guard confirmed.bytes == desired else {
            throw MouseError.message("Mouse did not confirm thumb-wheel settings.")
        }
        hub.onLog("Horizontal direction · \(inverted ? "Reversed" : "Standard")")
        if diverted { hub.onLog("Claimed thumb wheel with custom speed") }
    }

    private func releaseHorizontal(_ c: Connection) async throws {
        guard let horizontal = horizontalClaim else { return }
        let current = try await readHorizontal(c, feature: horizontal.feature)
        let desired = current.parameters(inverted: horizontal.original.inverted, diverted: false)
        _ = try await hub.request(c.endpoint, c.slot, horizontal.feature, 2, desired)
        let confirmed = try await readHorizontal(c, feature: horizontal.feature)
        guard confirmed.bytes == desired else {
            throw MouseError.message("Mouse did not confirm restoration of horizontal scrolling.")
        }
        horizontalClaim = nil
        hub.onLog("Restored horizontal scrolling")
    }
}

extension LogitechMouse {
    private struct Recovery: Codable {
        var slot: UInt8
        var unitID: UInt32?
        var controls: [UInt16]
        var wheel: WheelClaim?
        var horizontalOriginal: [UInt8]?
        var horizontalInverted: Bool?
    }

    // Save native settings before changing the mouse so a restart can restore them.
    private func saveRecovery(_ c: Connection) throws {
        guard let recoveryURL, connection == c else { return }
        if !claimed {
            if FileManager.default.fileExists(atPath: recoveryURL.path) {
                try FileManager.default.removeItem(at: recoveryURL)
            }
            return
        }
        let recovery = Recovery(
            slot: c.slot, unitID: c.unitID == 0 ? nil : c.unitID,
            controls: claims.keys.map(\.rawValue), wheel: wheelClaim,
            horizontalOriginal: horizontalClaim?.original.bytes,
            horizontalInverted: horizontalClaim?.inverted)
        try FileManager.default.createDirectory(
            at: recoveryURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try JSONEncoder().encode(recovery).write(to: recoveryURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: recoveryURL.path)
    }

    func recoverInterruptedSession() async throws {
        guard let recoveryURL, let legacyURL, let c = connection else { return }
        let files = FileManager.default
        let source = files.fileExists(atPath: recoveryURL.path) ? recoveryURL : legacyURL
        guard files.fileExists(atPath: source.path) else { return }
        recoveryPending = true
        let file = try FileHandle(forReadingFrom: source)
        defer { try? file.close() }
        let data = try file.read(upToCount: 65536) ?? Data()
        guard data.count < 65536 else { throw MouseError.message("Hardware recovery file is too large") }
        let saved = try JSONDecoder().decode(Recovery.self, from: data)
        let sameMouse = saved.unitID.map { $0 != 0 && $0 == c.unitID }
            ?? (source == recoveryURL && c.unitID == 0 && saved.slot == c.slot)
        if source == legacyURL {
            guard sameMouse else {
                recoveryPending = false
                return
            }
            try files.moveItem(at: source, to: recoveryURL)
        }
        guard saved.controls.count <= MouseControl.allCases.count,
            Set(saved.controls).count == saved.controls.count
        else { throw MouseError.message("Invalid saved mouse controls") }
        guard sameMouse else {
            throw MouseError.message("Interrupted session belongs to another mouse or connection")
        }
        var recoveredClaims: [MouseControl: ControlReporting] = [:]
        var recoveredWheel: WheelClaim?
        var recoveredHorizontal: HorizontalClaim?
        for id in saved.controls {
            guard let control = MouseControl(rawValue: id), c.availableControls.contains(control) else {
                throw MouseError.message("Saved mouse control is unavailable: \(id)")
            }
            recoveredClaims[control] = try await readReporting(control, c)
        }
        if var wheel = saved.wheel {
            guard wheel.originalMode & 1 == 0, wheel.originalShift.count == 2,
                wheel.desiredShift == nil || wheel.desiredShift?.count == 2
            else {
                throw MouseError.message("Invalid saved wheel settings")
            }
            wheel.feature = try await hub.feature(0x2121, c.endpoint, c.slot)
            wheel.shiftFeature = try await hub.feature(0x2110, c.endpoint, c.slot)
            recoveredWheel = wheel
        }
        if let bytes = saved.horizontalOriginal {
            guard let original = ThumbWheelReporting(bytes) else {
                throw MouseError.message("Invalid saved thumb-wheel settings")
            }
            let index = try await hub.feature(0x2150, c.endpoint, c.slot)
            recoveredHorizontal = HorizontalClaim(
                feature: index, original: original,
                inverted: saved.horizontalInverted ?? original.inverted, stepsPerDelta: nil)
        }
        try Task.checkCancellation()
        guard connection == c else { throw MouseError.message("Mouse disconnected during recovery") }
        claims = recoveredClaims
        wheelClaim = recoveredWheel
        horizontalClaim = recoveredHorizontal
        try await release()
        // An empty journal is also removed by successful recovery.
        try saveRecovery(c)
        recoveryPending = false
        hub.onLog("Recovered native controls from the interrupted agent session")
    }
}
