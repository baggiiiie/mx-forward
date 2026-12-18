import AppKit
import ForwardCore

@MainActor
final class LauncherPanel: NSPanel {
    private var tiles: [ButtonSlot: NSView] = [:]
    private var selection: ButtonSlot?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(mapping: ButtonMapping) {
        let cursor = NSEvent.mouseLocation
        var frame = NSRect(x: cursor.x - 148, y: cursor.y - 118, width: 296, height: 236)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) }) {
            let bounds = screen.visibleFrame.insetBy(dx: 6, dy: 6)
            frame.origin.x = max(bounds.minX, min(frame.minX, bounds.maxX - frame.width))
            frame.origin.y = max(bounds.minY, min(frame.minY, bounds.maxY - frame.height))
        }
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        ignoresMouseEvents = true
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        animationBehavior = .none
        hasShadow = true
        let positions: [(ButtonSlot, CGFloat, CGFloat)] = [
            (.left, -98, 0), (.right, 98, 0), (.up, 0, 80), (.down, 0, -80)
        ]
        for (slot, dx, dy) in positions {
            let action = mapping[slot]
            let tile = NSView(frame: NSRect(x: 100 + dx, y: 82 + dy, width: 96, height: 72))
            tile.wantsLayer = true
            tile.layer?.cornerRadius = 17
            tile.layer?.borderColor = NSColor.white.withAlphaComponent(0.2).cgColor
            tile.layer?.borderWidth = 1
            tile.layer?.backgroundColor = Self.baseColor
            let icon = NSImageView(frame: NSRect(x: 28, y: 25, width: 40, height: 40))
            let title: String
            if let url = action.appURL {
                icon.image = NSWorkspace.shared.icon(forFile: url.path)
                title = url.deletingPathExtension().lastPathComponent
            } else {
                icon.image = NSImage(systemSymbolName: "arrow." + slot.rawValue, accessibilityDescription: nil)
                icon.symbolConfiguration = .init(pointSize: 20, weight: .medium)
                icon.contentTintColor = .white
                title = action.isNone ? "Unassigned" : action.label
            }
            let label = NSTextField(labelWithString: title)
            label.frame = NSRect(x: 5, y: 7, width: 86, height: 15)
            label.alignment = .center
            label.lineBreakMode = .byTruncatingTail
            label.font = .systemFont(ofSize: 11, weight: .medium)
            label.textColor = .white
            tile.addSubview(icon)
            tile.addSubview(label)
            if action.isNone { tile.alphaValue = 0.65 }
            contentView?.addSubview(tile)
            tiles[slot] = tile
        }
    }

    private static let baseColor = NSColor(white: 0.1, alpha: 0.92).cgColor

    func highlight(_ direction: ButtonSlot?) {
        guard selection != direction else { return }
        if let selection { tiles[selection]?.layer?.backgroundColor = Self.baseColor }
        selection = direction
        if let direction { tiles[direction]?.layer?.backgroundColor = NSColor.systemBlue.cgColor }
    }
}
