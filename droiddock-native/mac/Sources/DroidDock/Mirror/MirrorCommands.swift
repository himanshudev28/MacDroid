import AppKit

/// Everything the mirror can be told to do from the keyboard, the capsule's More menu and the picture's context menu:
/// one list, so the key that acts, the key a tooltip shows and the key a menu shows cannot drift apart.
///
/// Keys. The mirror window types into the phone, so every shortcut carries ⌘ (plain keys stay text; the camera's own
/// plain keys are the exception, it takes no text). None is a system shortcut (⌘H Hide, ⌘M Minimise, ⌘Q, ⌘`), and
/// none is one of the app's menu shortcuts (⌘0…⌘9 Go, ⌘U, ⇧⌘V, ⇧⌘M, ⌃⌘S, ⌥⌘S). ⌘+ / ⌘− / ⌘0 and ⌘W were here first.
enum MirrorCommand: CaseIterable {
    case back, home, recents
    case saveStill, copyStill, flipCamera, rotate, mute
    case larger, smaller, actualSize
    case dockLeft, dockRight, onTop, placement
    case stop

    struct Key {
        /// Lower-case character, as `charactersIgnoringModifiers` reports it (an arrow is its function-key scalar).
        let character: String
        let modifiers: NSEvent.ModifierFlags

        /// "⇧⌘H": modifiers in the system's menu order, then the key.
        var display: String {
            var s = ""
            if modifiers.contains(.control) { s += "⌃" }
            if modifiers.contains(.option) { s += "⌥" }
            if modifiers.contains(.shift) { s += "⇧" }
            if modifiers.contains(.command) { s += "⌘" }
            switch character {
            case MirrorCommand.leftArrow: return s + "←"
            case MirrorCommand.rightArrow: return s + "→"
            case "=": return s + "+"
            case "-": return s + "−"
            default: return s + character.uppercased()
            }
        }
    }

    static let leftArrow = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
    static let rightArrow = String(UnicodeScalar(NSRightArrowFunctionKey)!)

    /// The shortcut shown in tooltips and menus. `nil`: no shortcut (menu only).
    var key: Key? {
        switch self {
        case .back: Key(character: "b", modifiers: .command)
        case .home: Key(character: "h", modifiers: [.command, .shift])
        case .recents: Key(character: "r", modifiers: .command)
        case .saveStill: Key(character: "s", modifiers: .command)
        case .copyStill: Key(character: "c", modifiers: [.command, .shift])
        // The camera's plain keys (`MirrorSurfaceView.cameraKey`): shown, not matched here.
        case .flipCamera: Key(character: "f", modifiers: [])
        case .rotate: Key(character: "r", modifiers: [])
        case .mute: nil
        case .larger: Key(character: "=", modifiers: .command)
        case .smaller: Key(character: "-", modifiers: .command)
        case .actualSize: Key(character: "0", modifiers: .command)
        case .dockLeft: Key(character: Self.leftArrow, modifiers: [.command, .control])
        case .dockRight: Key(character: Self.rightArrow, modifiers: [.command, .control])
        case .onTop: Key(character: "t", modifiers: .command)
        case .placement: nil
        case .stop: Key(character: "w", modifiers: .command)
        }
    }

    /// Label followed by its shortcut, for a tooltip ("Back  ⌘B"), in the style the rest of the app uses.
    func hint(_ label: String) -> String { key.map { "\(label)  \($0.display)" } ?? label }

    /// The command a ⌘ key event stands for, or nil. Shift is part of the match except on ⌘+ / ⌘−, where the key itself
    /// needs Shift on some layouts ("+" is ⇧= on a US keyboard).
    static func match(_ e: NSEvent) -> MirrorCommand? {
        guard e.type == .keyDown, let raw = e.charactersIgnoringModifiers, !raw.isEmpty else { return nil }
        let mods = e.modifierFlags.intersection([.command, .control, .option, .shift])
        guard mods.contains(.command) else { return nil }
        let c = raw.lowercased()
        if mods.subtracting(.shift) == .command {
            if c == "=" || c == "+" { return .larger }
            if c == "-" || c == "_" { return .smaller }
        }
        // ⌘[ is the Mac's own "Back" (Safari, Finder); ⌘B is the one shown, as it is reachable on every layout.
        if mods == .command, c == "[" { return .back }
        return allCases.first { cmd in
            guard let k = cmd.key, k.modifiers.contains(.command) else { return false }
            return k.modifiers == mods && k.character == c
        }
    }
}

@MainActor
extension MirrorSession {
    /// The mirror's audio can be muted (the phone is streaming it, or said it will).
    var canMute: Bool {
        let m = AppModel.shared
        return isLive && (m.audio != nil || (audioExpected && m.audioError == nil))
    }

    func isAvailable(_ c: MirrorCommand) -> Bool {
        switch c {
        case .back, .home, .recents: isLive && !isCamera
        case .saveStill, .copyStill: isLive
        case .flipCamera: isLive && isCamera && !switchingLens && (!hasLenses || frontLens != nil)
        case .rotate: isLive && isCamera
        case .mute: canMute
        case .larger, .smaller, .actualSize, .dockLeft, .dockRight: placement == .popout && canResizeWindow
        case .onTop: placement == .popout
        case .placement, .stop: isActive
        }
    }

    /// Runs a command; false when it does not apply right now (the key then falls through to the menus).
    @discardableResult
    func run(_ c: MirrorCommand) -> Bool {
        guard isAvailable(c) else { return false }
        switch c {
        case .back: input.key("back")
        case .home: input.key("home")
        case .recents: input.key("recents")
        case .saveStill: screenshot()
        case .copyStill: copyStill()
        case .flipCamera: flipCamera()
        case .rotate: rotateManually()
        case .mute: toggleMute()
        case .larger: windowStep(.larger)
        case .smaller: windowStep(.smaller)
        case .actualSize: windowStep(.actual)
        case .dockLeft: toggleWindowDock(.left)
        case .dockRight: toggleWindowDock(.right)
        case .onTop: onTop.toggle()
        case .placement: setPlacement(inWindow: placement == .popout)
        case .stop: stop()
        }
        return true
    }

    func menuTitle(_ c: MirrorCommand) -> String {
        switch c {
        case .back: tr("Back")
        case .home: tr("Home")
        case .recents: tr("Recents")
        case .saveStill: tr("Save a still to Pictures/DroidDock")
        case .copyStill: tr("Copy a still")
        case .flipCamera: tr("Switch front/back camera")
        case .rotate: tr("Rotate the picture")
        case .mute: audioMuted ? tr("Unmute phone audio") : tr("Mute phone audio")
        case .larger: tr("Larger")
        case .smaller: tr("Smaller")
        case .actualSize: tr("Actual size")
        case .dockLeft: tr("Dock to the left edge")
        case .dockRight: tr("Dock to the right edge")
        case .onTop: tr("Keep on top")
        case .placement: placement == .popout ? tr("Show in the main window") : tr("Pop out")
        case .stop: isLive || phase == .connecting ? tr("Stop") : tr("Close")
        }
    }

    fileprivate func isChecked(_ c: MirrorCommand) -> Bool {
        switch c {
        case .onTop: onTop
        case .dockLeft: windowDock.contains(.left)
        case .dockRight: windowDock.contains(.right)
        default: false
        }
    }
}

/// The capsule's More menu and the picture's context menu: every command that applies right now, with its shortcut.
@MainActor
enum MirrorMenu {
    private static let groups: [[MirrorCommand]] = [
        [.back, .home, .recents],
        [.saveStill, .copyStill, .flipCamera, .rotate, .mute],
        [.larger, .smaller, .actualSize],
        [.dockLeft, .dockRight, .onTop, .placement],
        [.stop],
    ]

    static func make() -> NSMenu {
        let s = MirrorSession.shared
        let menu = NSMenu()
        menu.autoenablesItems = false
        for group in groups {
            let items = group.filter { s.isAvailable($0) }
            guard !items.isEmpty else { continue }
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            for c in items {
                let item = Item(title: s.menuTitle(c)) { MirrorSession.shared.run(c); MirrorSurfaceView.refocus() }
                if let k = c.key {
                    item.keyEquivalent = k.character
                    item.keyEquivalentModifierMask = k.modifiers
                }
                item.state = s.isChecked(c) ? .on : .off
                menu.addItem(item)
            }
        }
        return menu
    }

    /// Opens the menu from a button's action: at the pointer for a click, at the capsule when the button was pressed
    /// another way (VoiceOver, Full Keyboard Access). The chrome is held open while the menu is up.
    static func popUp(holding chrome: MirrorChrome?) {
        var at = NSEvent.mouseLocation
        let byPointer: Bool = {
            guard let t = NSApp.currentEvent?.type else { return false }
            return t == .leftMouseUp || t == .leftMouseDown || t == .rightMouseUp || t == .rightMouseDown
        }()
        if !byPointer, let f = (chrome?.barPanel ?? NSApp.keyWindow)?.frame { at = NSPoint(x: f.midX, y: f.midY) }
        chrome?.hold(true)
        make().popUp(positioning: nil, at: at, in: nil)
        chrome?.hold(false)
    }

    /// An NSMenuItem that runs a closure.
    private final class Item: NSMenuItem {
        private let run: () -> Void
        init(title: String, _ run: @escaping () -> Void) {
            self.run = run
            super.init(title: title, action: #selector(fire), keyEquivalent: "")
            target = self
        }
        @available(*, unavailable) required init(coder: NSCoder) { fatalError() }
        @objc private func fire() { run() }
    }
}
