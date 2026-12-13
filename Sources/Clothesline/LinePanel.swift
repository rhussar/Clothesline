import AppKit

/// A transparent strip at the top of the screen. It floats over other apps
/// without taking focus and lets clicks pass through everywhere except the photos.
final class LinePanel: NSPanel {
    // Joining other apps is what makes the panel eligible for their full-screen Spaces.
    static let overlayBehavior: NSWindow.CollectionBehavior =
        [.canJoinAllSpaces, .canJoinAllApplications, .stationary, .ignoresCycle]

    static func overlayLevel(inFullScreen: Bool) -> NSWindow.Level {
        inFullScreen ? .statusBar : .floating
    }

    init(content: NSView) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .floating
        collectionBehavior = Self.overlayBehavior
        hidesOnDeactivate = false
        isMovable = false
        becomesKeyOnlyIfNeeded = true
        ignoresMouseEvents = true
        contentView = content
    }

    /// Two-finger swipes and the scroll wheel, for moving along a long line.
    var onScroll: ((NSEvent) -> Void)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .scrollWheel, let onScroll {
            onScroll(event)
        } else {
            super.sendEvent(event)
        }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// The line hangs on the screen you are using, which is the one with the
    /// pointer: that is where you just took the screenshot.
    static func screenUnderPointer() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main ?? NSScreen.screens.first
    }

    func placeOnScreen(_ screen: NSScreen? = nil, inFullScreen: Bool? = nil) {
        guard let screen = screen ?? Self.screenUnderPointer() else { return }
        let isFullScreen = inFullScreen ?? FullScreen.isActive(on: screen)
        let visible = isFullScreen ? screen.frame : screen.visibleFrame
        // The system menu bar slides in and out in full screen. Keep the
        // line below its band in both states, including on notched screens.
        let top = isFullScreen
            ? visible.maxY - max(NSStatusBar.system.thickness, screen.safeAreaInsets.top)
            : visible.maxY
        level = Self.overlayLevel(inFullScreen: isFullScreen)
        let target = NSRect(x: visible.minX, y: top - Layout.panelHeight,
                            width: visible.width, height: Layout.panelHeight)
        if frame != target { setFrame(target, display: true) }
    }
}
