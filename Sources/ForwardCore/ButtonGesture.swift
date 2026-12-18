import Foundation

public enum ButtonSlot: String, Codable, CaseIterable {
    case click, doubleClick, hold, up, down, left, right
    public static let directions: [ButtonSlot] = [.up, .down, .left, .right]
}

public enum ZoomAction: Equatable {
    case click
    case begin
    case magnify(Double)
    case end
    case cancel
}

public enum DragScrollAction: Equatable {
    case begin
    case move(x: Int32, y: Int32)
    case end
    case cancel
}

/// Recognizes clicks, holds, directional drags, zooming, and drag scrolling.
public struct ButtonGesture {
    public struct Options: Equatable {
        /// Nil turns holds into clicks.
        public var holdDelay: TimeInterval?
        public var doubleClickInterval: TimeInterval?
        /// Movement in HID counts needed to pick a direction.
        public var dragDistance: Double
        /// Vertical movement zooms continuously instead of picking up or down.
        public var verticalZoom: Bool
        public var zoomSpeed: Double
        public var discardFirstReport: Bool
        public var launcher: Bool
        public var dragScroll: Bool
        public var scrollSpeed: Double

        public init(
            holdDelay: TimeInterval? = nil, dragDistance: Double = 120, verticalZoom: Bool = false,
            zoomSpeed: Double = 1, discardFirstReport: Bool = false,
            dragScroll: Bool = false, scrollSpeed: Double = 1,
            doubleClickInterval: TimeInterval? = nil, launcher: Bool = false
        ) {
            self.launcher = launcher
            self.holdDelay = holdDelay
            self.doubleClickInterval = doubleClickInterval
            self.dragDistance = dragDistance
            self.verticalZoom = verticalZoom
            self.zoomSpeed = zoomSpeed
            self.discardFirstReport = discardFirstReport
            self.dragScroll = dragScroll
            self.scrollSpeed = scrollSpeed
        }
    }

    public enum Event: Equatable {
        case action(ButtonSlot)
        case zoom(ZoomAction)
        case scroll(DragScrollAction)
        case pointer(dx: Int16, dy: Int16)
    }

    private enum State { case idle, pending, selecting, zooming, scrolling, done }
    private static let continuousDragThreshold = 20.0

    private var state = State.idle
    private var options = Options()
    private var deadline: TimeInterval?
    private var clickDeadline: TimeInterval?
    private var pressedAt: TimeInterval = 0
    private var discardFirst = false
    private var x = 0.0
    private var y = 0.0
    private var scrollX = 0.0
    private var scrollY = 0.0

    public init() {}

    private var outsideCenter: Bool { max(abs(x), abs(y)) >= max(12, options.dragDistance * 0.2) }
    public var isSelecting: Bool { state == .selecting }
    public var previewDirection: ButtonSlot? {
        guard isSelecting, outsideCenter else { return nil }
        if options.verticalZoom && abs(y) >= abs(x) { return nil }
        return direction
    }

    private var direction: ButtonSlot {
        if abs(x) > abs(y) { return x < 0 ? .left : .right }
        return y < 0 ? .up : .down
    }

    public var isPressed: Bool { state != .idle }
    public var isActive: Bool { isPressed || clickDeadline != nil }
    public var nextDeadline: TimeInterval? { state == .pending ? deadline : clickDeadline }

    @discardableResult
    public mutating func down(at time: TimeInterval, options: Options) -> [Event] {
        guard state == .idle else { return [] }
        precondition(options.dragDistance.isFinite && options.dragDistance > 0)
        let events = advance(to: time)
        let pendingClick = clickDeadline
        self = ButtonGesture()
        clickDeadline = pendingClick
        pressedAt = time
        state = .pending
        self.options = options
        self.options.scrollSpeed = options.scrollSpeed.isFinite ? max(0.25, min(3, options.scrollSpeed)) : 1
        deadline = options.holdDelay.map { time + $0 }
        discardFirst = options.discardFirstReport
        return events
    }

    public mutating func move(dx: Int16, dy: Int16) -> [Event] {
        guard state != .idle else { return [] }
        if discardFirst {
            discardFirst = false
            return []
        }
        let pointer: [Event] = options.dragScroll && (dx != 0 || dy != 0) ? [.pointer(dx: dx, dy: dy)] : []
        let events = movement(dx: dx, dy: dy)
        let click = events.isEmpty ? [] : finishClick()
        return click + pointer + events
    }

    private mutating func movement(dx: Int16, dy: Int16) -> [Event] {
        guard state != .done else { return [] }
        if state == .scrolling { return scroll(Double(dx), Double(dy)) }
        if state == .zooming { return magnify(Double(dy)) }
        x += Double(dx)
        y += Double(dy)
        if isSelecting { return [] }
        if options.dragScroll {
            guard max(abs(x), abs(y)) >= Self.continuousDragThreshold else { return [] }
            state = .scrolling
            return [.scroll(.begin)] + scroll(x, y)
        }
        if options.verticalZoom && abs(y) >= Self.continuousDragThreshold && abs(y) >= abs(x) {
            state = .zooming
            return [.zoom(.begin)] + magnify(y)
        }
        if options.launcher {
            guard outsideCenter else { return [] }
            state = .selecting
            deadline = nil
            return finishClick()
        }
        guard max(abs(x), abs(y)) >= options.dragDistance else { return [] }
        state = .done
        return [.action(direction)]
    }

    public mutating func advance(to time: TimeInterval) -> [Event] {
        var events: [Event] = []
        if state == .idle, let clickDeadline, time >= clickDeadline { events = finishClick() }
        if state == .pending, let deadline, time >= deadline {
            events += finishClick() + [.action(.hold)]
            state = .done
        }
        return events
    }

    public mutating func up(at time: TimeInterval) -> [Event] {
        defer {
            state = .idle
            deadline = nil
        }
        switch state {
        case .idle, .done: return []
        case .selecting:
            guard let slot = previewDirection else { return [] }
            return [.action(slot)]
        case .zooming: return [.zoom(.end)]
        case .scrolling: return [.scroll(.end)]
        case .pending:
            // A late hold timer must not turn a long press into a click.
            if let deadline, time >= deadline { return finishClick() + [.action(.hold)] }
            if clickDeadline != nil {
                clickDeadline = nil
                return [.action(.doubleClick)]
            }
            if let interval = options.doubleClickInterval, time < pressedAt + interval {
                clickDeadline = pressedAt + interval
                return []
            }
            return [.action(.click)]
        }
    }

    public mutating func cancel() -> [Event] {
        defer { self = ButtonGesture() }
        if state == .scrolling { return [.scroll(.cancel)] }
        return state == .zooming ? [.zoom(.cancel)] : []
    }

    private mutating func finishClick() -> [Event] {
        guard clickDeadline != nil else { return [] }
        clickDeadline = nil
        return [.action(.click)]
    }

    private mutating func scroll(_ dx: Double, _ dy: Double) -> [Event] {
        // Content follows the hand, like natural trackpad scrolling.
        scrollX += dx * options.scrollSpeed
        scrollY += dy * options.scrollSpeed
        let px = Int32(scrollX.rounded(.towardZero))
        let py = Int32(scrollY.rounded(.towardZero))
        scrollX -= Double(px)
        scrollY -= Double(py)
        return px == 0 && py == 0 ? [] : [.scroll(.move(x: px, y: py))]
    }

    private func magnify(_ vertical: Double) -> [Event] {
        guard vertical != 0 else { return [] }
        // HID movement is positive down; pinch magnification is positive in.
        let amount = -vertical * 0.0015 * options.zoomSpeed
        return [.zoom(.magnify(max(-0.25, min(0.25, amount))))]
    }
}
