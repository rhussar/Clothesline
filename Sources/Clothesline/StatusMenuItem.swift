import AppKit

/// A menu-bar action that can change a preference without ending menu tracking.
/// AppKit normally dismisses a menu when a menu item's action is selected. A
/// button in the item's view receives its own clicks and keeps the menu open.
final class StatusMenuItem: NSMenuItem {
    private let checked: (() -> Bool)?
    private let update: ((StatusMenuItem) -> Void)?
    private let handler: (StatusMenuItem) -> Void

    init(_ title: String, key: String = "", shortcut: String? = nil,
         checked: (() -> Bool)? = nil, staysOpen: Bool = true,
         update: ((StatusMenuItem) -> Void)? = nil,
         handler: @escaping (StatusMenuItem) -> Void) {
        self.checked = checked
        self.update = update
        self.handler = handler
        super.init(title: title, action: #selector(activate), keyEquivalent: key)
        target = self
        if staysOpen {
            let button = StatusMenuButton(item: self, shortcut: shortcut, isToggle: checked != nil)
            button.target = self
            button.action = #selector(activate)
            view = button
        }
        refresh()
    }

    required init(coder: NSCoder) { fatalError() }

    private func refresh() {
        if let checked {
            let next: NSControl.StateValue = checked() ? .on : .off
            if state != next { state = next }
        }
        update?(self)
        (view as? StatusMenuButton)?.refresh()
    }

    static func refreshItems(in menu: NSMenu) {
        for item in menu.items {
            (item as? StatusMenuItem)?.refresh()
            if let submenu = item.submenu { refreshItems(in: submenu) }
        }
    }

    @objc private func activate() {
        guard isEnabled else { return }
        // Refresh from the actual preferences after the action. Radio choices
        // update their siblings, and a failed change keeps its previous tick.
        var root = menu
        while let parent = root?.supermenu { root = parent }
        handler(self)
        if let root { Self.refreshItems(in: root) } else { refresh() }
    }
}

/// Keeps the standard menu type size, state column and shortcut placement while
/// giving the entire row its own native, accessible button.
private final class StatusMenuButton: NSButton {
    private weak var item: StatusMenuItem?
    private let shortcut: String?
    private let isToggle: Bool
    private let menuFont = NSFont.menuFont(ofSize: 0)
    private var hoverArea: NSTrackingArea?
    private var hovered = false

    init(item: StatusMenuItem, shortcut: String?, isToggle: Bool) {
        self.item = item
        self.shortcut = shortcut
        self.isToggle = isToggle
        super.init(frame: .zero)
        setButtonType(isToggle ? .switch : .momentaryChange)
        isBordered = false
        focusRingType = .none
        font = menuFont
        autoresizingMask = [.width]
        let attributes: [NSAttributedString.Key: Any] = [.font: menuFont]
        let labelWidth = (item.title as NSString).size(withAttributes: attributes).width
        let shortcutWidth = shortcut.map { ($0 as NSString).size(withAttributes: attributes).width + 24 } ?? 0
        frame.size = NSSize(width: ceil(labelWidth + shortcutWidth + labelInset + 16), height: 24)
    }

    required init?(coder: NSCoder) { fatalError() }

    // Native menus reserve an extra state column for checkable rows. Keeping
    // the same inset for checked and unchecked items aligns them with the
    // submenu arrows, section titles and other menu labels.
    private var labelInset: CGFloat { isToggle ? 30 : 16 }

    func refresh() {
        guard let item else { return }
        if title != item.title { title = item.title }
        if isEnabled != item.isEnabled { isEnabled = item.isEnabled }
        if state != item.state { state = item.state }
        toolTip = item.toolTip
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hovered = false
        needsDisplay = true
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let item else { return }
        let selected = isEnabled && (hovered || item.isHighlighted)
        if selected {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
        let color: NSColor = !isEnabled ? .disabledControlTextColor : selected ? .selectedMenuItemTextColor : .labelColor
        let attributes: [NSAttributedString.Key: Any] = [.font: menuFont, .foregroundColor: color]
        let label = title as NSString
        let y = (bounds.height - label.size(withAttributes: attributes).height) / 2
        label.draw(at: NSPoint(x: labelInset, y: y), withAttributes: attributes)
        if item.state == .on {
            let tick = "✓" as NSString
            let width = tick.size(withAttributes: attributes).width
            tick.draw(at: NSPoint(x: labelInset - width - 7, y: y), withAttributes: attributes)
        }
        if let shortcut {
            let key = shortcut as NSString
            let width = key.size(withAttributes: attributes).width
            key.draw(at: NSPoint(x: bounds.width - width - 18, y: y), withAttributes: attributes)
        }
    }
}
