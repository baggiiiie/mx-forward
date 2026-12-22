import ForwardCore
import Foundation
import IOKit.hid

enum MouseError: LocalizedError {
    case message(String)
    case timeout
    case hidpp1(UInt8)
    case hidpp2(UInt8)
    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .timeout: return "Mouse response timed out"
        case .hidpp1(let code), .hidpp2(let code):
            return String(format: "HID++ error 0x%02X", code)
        }
    }
}

@MainActor
package final class LogitechHub {
    private struct Pending {
        let id: UUID
        let endpoint: UInt
        let device: UInt8
        let feature: UInt8
        let address: UInt8
        let continuation: CheckedContinuation<HIDPacket, Error>
    }
    private let recoveryURL: URL?

    package init(recoveryURL: URL? = nil) { self.recoveryURL = recoveryURL }

    deinit {
        if let manager {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(manager, 0)
        }
        for device in devices.values { IOHIDDeviceClose(device, 0) }
    }

    private var discoveryEnabled = true
    private var manager: IOHIDManager?
    private(set) var devices: [UInt: IOHIDDevice] = [:]
    private var pending: [UUID: Pending] = [:]
    private var requestQueues: [UInt: [CheckedContinuation<Void, Never>]] = [:]
    private var probes: [UInt: Task<Void, Never>] = [:]
    private var probeGenerations: [UInt: UUID] = [:]
    private var nextSoftwareID: UInt8 = 8
    private(set) var mice: [LogitechMouse] = []
    var onConnect: (LogitechMouse) -> Void = { _ in }
    var isDiscovering: Bool { !probes.isEmpty }
    var onStatus: (String) -> Void = { _ in }
    var onLog: (String) -> Void = { _ in }

    func start(scanOccupied: Bool = true) throws {
        discoveryEnabled = true
        if manager != nil {
            rescan(scanOccupied: scanOccupied)
            return
        }
        let value = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        manager = value
        IOHIDManagerSetDeviceMatchingMultiple(
            value,
            [
                [
                    kIOHIDVendorIDKey: 0x046D,
                    kIOHIDProductIDKey: 0xC548,
                    kIOHIDPrimaryUsagePageKey: 0xFF00,
                    kIOHIDPrimaryUsageKey: 1,
                ],
                [kIOHIDVendorIDKey: 0x046D, kIOHIDProductIDKey: 0xB034],
            ] as CFArray)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(
            value,
            { context, _, _, device in
                guard let context else { return }
                MainActor.assumeIsolated {
                    Unmanaged<LogitechHub>.fromOpaque(context).takeUnretainedValue().matched(device)
                }
            }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(
            value,
            { context, _, _, device in
                guard let context else { return }
                MainActor.assumeIsolated {
                    Unmanaged<LogitechHub>.fromOpaque(context).takeUnretainedValue().removed(device)
                }
            }, context)
        IOHIDManagerRegisterInputReportCallback(
            value,
            { context, _, sender, _, reportID, bytes, length in
                guard let context, let sender, reportID == 0x10 || reportID == 0x11 else { return }
                var data = Array(UnsafeBufferPointer(start: bytes, count: length))
                if length == (reportID == 0x10 ? 6 : 19) { data.insert(UInt8(reportID), at: 0) }
                MainActor.assumeIsolated {
                    Unmanaged<LogitechHub>.fromOpaque(context).takeUnretainedValue()
                        .received(data, endpoint: UInt(bitPattern: sender))
                }
            }, context)
        IOHIDManagerScheduleWithRunLoop(value, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        let result = IOHIDManagerOpen(value, 0)
        guard result == kIOReturnSuccess else {
            IOHIDManagerUnscheduleFromRunLoop(value, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(value, 0)
            manager = nil
            throw MouseError.message(
                String(
                    format:
                        "Cannot open Logitech mouse devices (0x%08X). Check Input Monitoring, then restart MX Forward.",
                    result))
        }
        onStatus("Looking for your MX Master 3S…")
    }

    func rescan(scanOccupied: Bool = true) {
        guard discoveryEnabled else { return }
        for key in devices.keys where probes[key] == nil {
            if !scanOccupied && mice.contains(where: { $0.connection?.endpoint == key }) { continue }
            beginProbe(key)
        }
    }

    func stopDiscovery() async {
        discoveryEnabled = false
        let tasks = Array(probes.values)
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
    }

    private func key(_ device: IOHIDDevice) -> UInt {
        UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
    }

    private func matched(_ device: IOHIDDevice) {
        let id = key(device)
        guard devices[id] == nil else { return }
        let bluetooth = isBluetooth(device)
        if bluetooth {
            let elements = IOHIDDeviceCopyMatchingElements(
                device, [kIOHIDElementTypeKey: kIOHIDElementTypeOutput.rawValue] as CFDictionary, 0)
                as? [IOHIDElement] ?? []
            guard elements.contains(where: { IOHIDElementGetReportID($0) == 0x11 }) else { return }
        }
        let result = IOHIDDeviceOpen(device, 0)
        guard result == kIOReturnSuccess else {
            onStatus(
                String(format: "Logitech mouse device unavailable (0x%08X). Check Input Monitoring.", result))
            return
        }
        devices[id] = device
        onLog(bluetooth ? "Bluetooth mouse connected" : "Bolt receiver connected")
        beginProbe(id)
    }

    func isBluetooth(_ device: IOHIDDevice) -> Bool {
        let transport = IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String ?? ""
        return transport.hasPrefix("Bluetooth")
    }

    private func beginProbe(_ id: UInt) {
        guard discoveryEnabled, let device = devices[id] else { return }
        let bluetooth = isBluetooth(device)
        let slots: ClosedRange<UInt8> = bluetooth ? 0xFF...0xFF : 1...6
        let generation = UUID()
        probeGenerations[id] = generation
        probes[id] = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.probeGenerations[id] == generation {
                    self.probes[id] = nil
                    self.probeGenerations[id] = nil
                }
            }
            for slot in slots {
                guard !Task.isCancelled, self.devices[id] != nil else { return }
                if self.mouse(at: id, slot: slot) != nil { continue }
                let transport = bluetooth ? "Bluetooth" : "Bolt slot \(slot)"
                do {
                    let ping = try await self.request(id, slot, 0, 1, [0, 0, 0xA7])
                    guard ping.payload.count >= 3, ping.payload[0] >= 2, ping.payload[2] == 0xA7 else {
                        continue
                    }
                    let nameFeature = try await self.feature(0x0005, id, slot)
                    let size = try await self.request(id, slot, nameFeature, 0)
                    let length = min(Int(size.payload[0]), 80)
                    var bytes: [UInt8] = []
                    while bytes.count < length {
                        let chunk = try await self.request(id, slot, nameFeature, 1, [UInt8(bytes.count)])
                        bytes += chunk.payload.prefix(min(16, length - bytes.count))
                    }
                    let name = String(decoding: bytes, as: UTF8.self)
                    guard name.localizedCaseInsensitiveContains("MX Master 3S") else { continue }
                    let information = try await self.feature(0x0003, id, slot)
                    let unitID = try await self.unitID(id, slot, information)
                    let special = try await self.request(id, slot, 0, 0, [0x1B, 0x04])
                    let index = special.payload[0]
                    guard index != 0 else { throw MouseError.message("Missing button control feature") }
                    let count = try await self.request(id, slot, index, 0)
                    var availableControls = Set<MouseControl>()
                    var movementControls = Set<MouseControl>()
                    for position in 0..<min(Int(count.payload[0]), 64) {
                        let info = try await self.request(id, slot, index, 1, [UInt8(position)])
                        guard info.payload.count >= 5, info.payload[4] & 0x20 != 0,
                            let control = MouseControl(
                                rawValue: UInt16(info.payload[0]) << 8 | UInt16(info.payload[1]))
                        else { continue }
                        availableControls.insert(control)
                        if info.payload.count >= 9, info.payload[8] & 1 != 0 {
                            movementControls.insert(control)
                        }
                    }
                    guard availableControls.contains(.forward) else {
                        throw MouseError.message("Forward button does not support software control.")
                    }
                    let key: String
                    if unitID != 0 {
                        key = String(unitID)
                    } else if let serial = IOHIDDeviceGetProperty(device, kIOHIDSerialNumberKey as CFString) as? String,
                        !serial.isEmpty {
                        key = serial.utf8.map { String(format: "%02x", $0) }.joined() + "-\(slot)"
                    } else {
                        throw MouseError.message("Cannot identify this mouse safely. Reconnect it.")
                    }
                    guard !self.mice.contains(where: { $0.connection?.key == key }) else { continue }
                    let connection = LogitechMouse.Connection(
                        endpoint: id, slot: slot, feature: index, unitID: unitID,
                        key: key, informationFeature: information,
                        discardFirstMovement: special.payload[2] >= 5, availableControls: availableControls,
                        movementControls: movementControls)
                    let mouse = LogitechMouse(hub: self, connection: connection, recoveryURL: self.recoveryURL)
                    self.mice.append(mouse)
                    do { try await mouse.recoverInterruptedSession() } catch {
                        guard mouse.connection != nil else { continue }
                        let message = "Recovery pending: \(error.localizedDescription). Retry Pause, or power-cycle the mouse."
                        self.onLog(message)
                        self.onStatus(message)
                    }
                    guard mouse.connection != nil else { continue }
                    self.onConnect(mouse)
                    if !mouse.recoveryPending { self.onStatus("\(name) connected · \(transport)") }
                    self.onLog("\(name) connected · \(transport) · identity feature \(information)")
                    self.onLog(
                        "Available buttons: \(availableControls.sorted().map(\.name).joined(separator: ", "))"
                    )
                    self.onLog(
                        "Button feature version \(special.payload[2]); initial movement filter \(special.payload[2] >= 5 ? "on" : "off")"
                    )
                } catch {
                    guard !Task.isCancelled else { return }
                    if case MouseError.hidpp1(4) = error { continue }
                    if case MouseError.hidpp1(9) = error { continue }
                    self.onLog("\(transport): \(error.localizedDescription)")
                }
            }
            if self.mice.isEmpty {
                self.onStatus("Waiting for your MX Master 3S. Move the mouse to wake it.")
            }
        }
    }

    private func removed(_ device: IOHIDDevice) {
        let id = key(device)
        probes.removeValue(forKey: id)?.cancel()
        probeGenerations.removeValue(forKey: id)
        devices.removeValue(forKey: id)
        let failures = pending.values.filter { $0.endpoint == id }
        for p in failures {
            pending.removeValue(forKey: p.id)
            p.continuation.resume(throwing: MouseError.message("Mouse device disconnected"))
        }
        for mouse in mice where mouse.connection?.endpoint == id { mouse.disconnect() }
        IOHIDDeviceClose(device, 0)
    }

    func forget(_ mouse: LogitechMouse) {
        mice.removeAll { $0 === mouse }
    }

    private func mouse(at endpoint: UInt, slot: UInt8) -> LogitechMouse? {
        mice.first { $0.connection?.endpoint == endpoint && $0.connection?.slot == slot }
    }

    private func received(_ bytes: [UInt8], endpoint: UInt) {
        guard let packet = HIDPacket.parse(bytes) else { return }
        let error = packet.error
        if let p = pending.values.first(where: {
            $0.endpoint == endpoint && $0.device == packet.device
                && $0.feature == (error?.feature ?? packet.feature)
                && $0.address == (error?.address ?? packet.address)
        }) {
            pending.removeValue(forKey: p.id)
            if let error {
                let failure = packet.feature == 0x8F
                    ? MouseError.hidpp1(error.code) : MouseError.hidpp2(error.code)
                p.continuation.resume(throwing: failure)
            } else {
                p.continuation.resume(returning: packet)
            }
            return
        }
        if packet.softwareID == 0 { mouse(at: endpoint, slot: packet.device)?.received(packet) }
    }

    func unitID(_ endpoint: UInt, _ slot: UInt8, _ information: UInt8) async throws -> UInt32 {
        let identity = try await request(endpoint, slot, information, 0)
        guard identity.payload.count >= 5 else {
            throw MouseError.message("Incomplete mouse identity response")
        }
        return identity.payload[1...4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    func feature(_ number: UInt16, _ endpoint: UInt, _ slot: UInt8) async throws -> UInt8 {
        let response = try await request(endpoint, slot, 0, 0, [UInt8(number >> 8), UInt8(number & 255)])
        guard response.payload[0] != 0 else {
            throw MouseError.message(String(format: "Missing HID++ feature %04X", number))
        }
        return response.payload[0]
    }

    func request(
        _ endpoint: UInt, _ slot: UInt8, _ feature: UInt8,
        _ function: UInt8, _ payload: [UInt8] = []
    ) async throws -> HIDPacket {
        try Task.checkCancellation()
        // Keep discovery and mouse commands from overlapping on the same receiver.
        if requestQueues[endpoint] == nil {
            requestQueues[endpoint] = []
        } else {
            await withCheckedContinuation { requestQueues[endpoint]!.append($0) }
        }
        defer {
            if requestQueues[endpoint]!.isEmpty {
                requestQueues[endpoint] = nil
            } else {
                requestQueues[endpoint]!.removeFirst().resume()
            }
        }
        try Task.checkCancellation()
        guard let device = devices[endpoint] else { throw MouseError.message("Mouse device unavailable") }
        let softwareID = nextSoftwareID
        nextSoftwareID = nextSoftwareID == 14 ? 8 : nextSoftwareID + 1
        let bytes = HIDPacket.request(
            device: slot, feature: feature, function: function,
            softwareID: softwareID, payload: payload, longReport: isBluetooth(device))
        let id = UUID()
        let response: HIDPacket = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = Pending(
                    id: id, endpoint: endpoint, device: slot, feature: feature,
                    address: bytes[3], continuation: continuation)
                let result = bytes.withUnsafeBufferPointer {
                    IOHIDDeviceSetReport(
                        device, kIOHIDReportTypeOutput, CFIndex(bytes[0]), $0.baseAddress!, bytes.count)
                }
                if result != kIOReturnSuccess {
                    pending.removeValue(forKey: id)?.continuation.resume(
                        throwing: MouseError.message(String(format: "HID write failed: 0x%08X", result)))
                }
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(850))
                    guard let self, let request = self.pending.removeValue(forKey: id) else { return }
                    let device = slot == 0xFF ? "Bluetooth" : "Bolt slot \(slot)"
                    self.onLog("\(device) timeout: feature \(feature), function \(function)")
                    request.continuation.resume(throwing: MouseError.timeout)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.pending.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
            }
        }
        try Task.checkCancellation()
        return response
    }
}
