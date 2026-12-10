import Perception
import CoreGraphics
import Foundation
import OpenScreensCore
import SwiftUI

// The laptop deck's keyboard, apart from how it is drawn: what each key
// sends, and which keys and modifiers are down. It is not tied to iOS so
// that the tests, which run on a Mac, can type on it.

/// One key of the laptop keyboard: what it does and how wide it is.
struct LaptopKey: Identifiable {
    enum Action {
        case character(String)
        case special(SpecialKey)
        /// fn swaps it for a key of its own, as Delete and the arrows do.
        case layered(SpecialKey, fn: SpecialKey)
        case modifier(ModifierKey)
        case fn
        case capsLock
    }

    enum Legend {
        /// A key with a single label.
        case single(String)
        /// A key with its shifted character over its own, like 1 and !.
        case pair(shifted: String, plain: String)
        /// A key whose label is a symbol, with small text under it.
        case symbol(String, caption: String?)
    }

    let id: String
    let legend: Legend
    let action: Action
    /// How wide the key is, against an ordinary letter key.
    var width: CGFloat = 1
    /// Where a wide key's label sits, as on a Mac.
    var alignment: Alignment = .center

    var repeatsWhenHeld: Bool {
        switch action {
        case .layered: true
        case .character(let character): character != " " || SpecialKey.space.repeatsWhenHeld
        case .special(let key): key.repeatsWhenHeld
        default: false
        }
    }

    static func letter(_ letter: String) -> LaptopKey {
        LaptopKey(id: letter, legend: .single(letter.uppercased()), action: .character(letter))
    }

    static func pair(_ plain: String, _ shifted: String) -> LaptopKey {
        LaptopKey(id: plain, legend: .pair(shifted: shifted, plain: plain), action: .character(plain))
    }

    static func modifier(
        _ id: String, _ modifier: ModifierKey, _ symbol: String, _ name: String,
        width: CGFloat, alignment: Alignment
    ) -> LaptopKey {
        LaptopKey(
            id: id, legend: .symbol(symbol, caption: name), action: .modifier(modifier),
            width: width, alignment: alignment)
    }
}

/// The keyboard's side of a connection: which keys are down, and what the
/// remote computer has been told about them.
///
/// The keys go through the same path a keyboard plugged into the phone does,
/// as presses and releases of keys in their places on a Mac keyboard. A
/// modifier is down on the Mac for exactly as long as a finger is on it, so
/// ⌘ held while C is tapped is ⌘C, and ⌘ held while Tab is tapped and
/// tapped again walks the app switcher, as it does on a MacBook. A key stays
/// down for as long as it is touched, which is what a Mac needs to see to
/// take a combination as one.
///
/// One hand is often busy with the trackpad, so a modifier tapped and let go
/// by itself holds on for the next key, and tapped twice stays on until it is
/// tapped again. Those are the latched modifiers the other key rows share.
@MainActor
@Perceptible
final class LaptopKeyboardInput {
    private let session: RemoteSession

    /// Modifier keys a finger is on.
    private(set) var heldModifiers: Set<ModifierKey> = []
    /// Whether a finger is on fn.
    private(set) var fnIsHeld = false
    /// Whether fn was tapped by itself, and so holds on for the next key.
    private(set) var fnIsLatched = false
    private(set) var capsLockIsOn = false

    /// When each held modifier went down, and whether a key has been pressed
    /// with it since. A modifier let go soon and unused was a tap.
    @PerceptionIgnored private var modifierPresses: [ModifierKey: (start: Date, used: Bool)] = [:]
    @PerceptionIgnored private var fnPress: (start: Date, used: Bool)?
    /// The latched modifiers pressed for a key, to let go of with it.
    @PerceptionIgnored private var latchedForKey: [Int: [ModifierKey]] = [:]
    @PerceptionIgnored private var lastTap: (key: ModifierKey, time: Date)?

    /// Held for longer than this, a modifier was being held for something,
    /// a ⌘-click on the trackpad perhaps, and not tapped.
    private static let longestTap: TimeInterval = 0.35

    init(session: RemoteSession) {
        self.session = session
    }

    /// Whether the fn layer is in force.
    var fnIsOn: Bool { fnIsHeld || fnIsLatched }

    var modifiersAreLocked: Bool { session.modifiersAreLocked }

    /// Whether a modifier key is to be shown as on: held, or latched.
    func isOn(_ key: ModifierKey) -> Bool {
        heldModifiers.contains(key) || session.latchedModifiers.contains(key.modifier)
    }

    // MARK: Modifiers

    func modifierDown(_ key: ModifierKey) {
        guard heldModifiers.insert(key).inserted else { return }
        modifierPresses[key] = (.now, false)
        session.hardwareModifier(key, down: true)
    }

    func modifierUp(_ key: ModifierKey) {
        guard heldModifiers.remove(key) != nil else { return }
        session.hardwareModifier(key, down: false)
        guard let press = modifierPresses.removeValue(forKey: key),
              !press.used, Date.now.timeIntervalSince(press.start) < Self.longestTap else { return }
        tapped(key)
    }

    /// A modifier tapped by itself latches for the next key; tapped again
    /// straight away it locks; tapped once more it lets go.
    private func tapped(_ key: ModifierKey) {
        let modifier = key.modifier
        let now = Date.now
        defer { lastTap = (key, now) }
        if session.latchedModifiers.contains(modifier) {
            if !session.modifiersAreLocked, let lastTap, lastTap.key.modifier == modifier,
               now.timeIntervalSince(lastTap.time) < Self.longestTap {
                session.modifiersAreLocked = true
            } else {
                session.toggleLatched(modifier)
            }
        } else {
            session.toggleLatched(modifier)
        }
    }

    func fnDown() {
        guard !fnIsHeld else { return }
        fnIsHeld = true
        fnPress = (.now, false)
    }

    func fnUp() {
        guard fnIsHeld else { return }
        fnIsHeld = false
        guard let press = fnPress, !press.used,
              Date.now.timeIntervalSince(press.start) < Self.longestTap else { return }
        fnIsLatched.toggle()
    }

    func toggleCapsLock() {
        capsLockIsOn.toggle()
        session.hardwareCapsLock(isOn: capsLockIsOn)
    }

    // MARK: Keys

    /// Presses a key, and says what was pressed, so that holding it repeats
    /// the same key and letting go releases it, whatever has changed since.
    func keyDown(_ key: LaptopKey) -> KeyStroke? {
        let latched = session.latchedModifiers
        let shift = latched.contains(.shift) || heldModifiers.contains { $0.modifier == .shift }
        guard let stroke = Self.stroke(for: key, fn: fnIsOn, shift: shift, capsLock: capsLockIsOn)
        else { return nil }

        for held in heldModifiers {
            modifierPresses[held]?.used = true
        }
        fnPress?.used = true

        // Latched modifiers go down with the key and up with it, unless a
        // finger is already holding one of the same kind.
        let pressedForKey = KeyModifiers.displayOrder
            .filter { modifier in
                latched.contains(modifier) && !heldModifiers.contains { $0.modifier == modifier }
            }
            .map(Self.leftKey(for:))
        for modifier in pressedForKey {
            session.hardwareModifier(modifier, down: true)
        }
        latchedForKey[stroke.key] = pressedForKey
        session.hardwareKeyDown(stroke)

        if !session.modifiersAreLocked {
            if !latched.isEmpty {
                session.latchedModifiers = []
            }
            fnIsLatched = false
        }
        return stroke
    }

    /// The key is still down and repeating.
    func keyRepeat(_ stroke: KeyStroke) {
        session.hardwareKeyDown(stroke)
    }

    func keyUp(_ stroke: KeyStroke) {
        session.hardwareKeyUp(key: stroke.key)
        for modifier in latchedForKey.removeValue(forKey: stroke.key) ?? [] {
            session.hardwareModifier(modifier, down: false)
        }
    }

    // MARK: Touches

    /// The keys a finger is on, for drawing them pressed.
    private(set) var pressedKeys: Set<String> = []
    /// Every key and where it is on the keyboard, to find the one a finger
    /// came down on.
    @PerceptionIgnored private var keys: [String: (key: LaptopKey, frame: CGRect)] = [:]
    /// What each pressed key sent, to repeat and release.
    @PerceptionIgnored private var strokes: [String: KeyStroke] = [:]
    @PerceptionIgnored private var repeats: [String: Task<Void, Never>] = [:]

    var hapticsEnabled: Bool { session.hapticsEnabled }

    func setFrame(_ frame: CGRect, for key: LaptopKey) {
        keys[key.id] = (key, frame)
    }

    /// The key under a finger: the one it landed on, or else the nearest,
    /// for a finger that came down in the gap between two.
    func key(at point: CGPoint) -> String? {
        if let hit = keys.first(where: { $0.value.frame.contains(point) }) {
            return hit.key
        }
        let near = keys.min { distance(from: point, to: $0.value.frame) < distance(from: point, to: $1.value.frame) }
        guard let near, distance(from: point, to: near.value.frame) < 8 else { return nil }
        return near.key
    }

    private func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        hypot(max(rect.minX - point.x, 0, point.x - rect.maxX), max(rect.minY - point.y, 0, point.y - rect.maxY))
    }

    /// A finger came down on a key. Says whether that did anything, for the
    /// tap felt under it.
    @discardableResult
    func touchDown(_ id: String) -> Bool {
        guard let key = keys[id]?.key, pressedKeys.insert(id).inserted else { return false }
        switch key.action {
        case .modifier(let modifier):
            modifierDown(modifier)
        case .fn:
            fnDown()
        case .capsLock:
            toggleCapsLock()
        case .character, .special, .layered:
            guard let stroke = keyDown(key) else { return false }
            strokes[id] = stroke
            if key.repeatsWhenHeld {
                repeats[id] = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(420))
                    while !Task.isCancelled {
                        self?.keyRepeat(stroke)
                        try? await Task.sleep(for: .milliseconds(60))
                    }
                }
            }
        }
        return true
    }

    /// The finger on a key came up, or was taken away.
    func touchUp(_ id: String) {
        guard pressedKeys.remove(id) != nil, let key = keys[id]?.key else { return }
        switch key.action {
        case .modifier(let modifier):
            modifierUp(modifier)
        case .fn:
            fnUp()
        case .capsLock:
            break
        case .character, .special, .layered:
            repeats.removeValue(forKey: id)?.cancel()
            if let stroke = strokes.removeValue(forKey: id) {
                keyUp(stroke)
            }
        }
    }

    /// A key pressed and let go at once, for VoiceOver.
    func tap(_ id: String) {
        touchDown(id)
        touchUp(id)
    }

    /// Lets go of everything the keyboard is holding down.
    func releaseAll() {
        for task in repeats.values {
            task.cancel()
        }
        repeats.removeAll()
        for stroke in strokes.values {
            keyUp(stroke)
        }
        strokes.removeAll()
        pressedKeys.removeAll()
        for (key, modifiers) in latchedForKey {
            session.hardwareKeyUp(key: key)
            for modifier in modifiers {
                session.hardwareModifier(modifier, down: false)
            }
        }
        latchedForKey.removeAll()
        for modifier in heldModifiers {
            session.hardwareModifier(modifier, down: false)
        }
        heldModifiers.removeAll()
        modifierPresses.removeAll()
        fnIsHeld = false
        fnPress = nil
        // Caps Lock too. A Mac has it on for as long as the key is reported
        // down, and left on by a keyboard that has gone it would capitalise
        // whatever is typed next, with no key on the screen saying so.
        if capsLockIsOn {
            capsLockIsOn = false
            session.hardwareCapsLock(isOn: false)
        }
    }

    // MARK: Keys and their places

    private static func leftKey(for modifier: KeyModifiers) -> ModifierKey {
        switch modifier {
        case .control: .leftControl
        case .option: .leftOption
        case .shift: .leftShift
        default: .leftCommand
        }
    }

    /// The press of a key, as a keyboard in the US layout would report it.
    static func stroke(for key: LaptopKey, fn: Bool, shift: Bool, capsLock: Bool) -> KeyStroke? {
        switch key.action {
        case .character(let character):
            if fn, let layered = fnLayer[character] {
                return stroke(forUsage: layered)
            }
            guard let usage = characterUsages[character] else { return nil }
            let isLetter = character.first?.isLetter == true
            let text: String = if isLetter {
                shift || capsLock ? character.uppercased() : character
            } else {
                shift ? shiftedCharacters[character] ?? character : character
            }
            return KeyStroke(
                key: usage,
                macKeyCode: KeyCodes.macKeyCode(forHIDUsage: usage),
                text: text,
                textWithoutOption: text,
                shortcutText: character)
        case .special(let special):
            return specialUsages[special].flatMap(stroke(forUsage:))
        case .layered(let special, let layered):
            return specialUsages[fn ? layered : special].flatMap(stroke(forUsage:))
        case .modifier, .fn, .capsLock:
            return nil
        }
    }

    /// A key that types no character: an arrow, Return, a function key.
    private static func stroke(forUsage usage: Int) -> KeyStroke? {
        guard let special = KeyCodes.keysym(forHIDUsage: usage) else { return nil }
        return KeyStroke(key: usage, macKeyCode: KeyCodes.macKeyCode(forHIDUsage: usage), special: special)
    }

    /// What the number row sends with fn down, standing in for the
    /// function row the keyboard leaves out to give the trackpad its room:
    /// Escape, then F1 to F12.
    private static let fnLayer: [String: Int] = {
        var layer: [String: Int] = ["`": 0x29, "-": 0x44, "=": 0x45]
        for (index, digit) in "1234567890".enumerated() {
            layer[String(digit)] = 0x3A + index
        }
        return layer
    }()

    /// Where each character's key is, as a USB keyboard usage.
    private static let characterUsages: [String: Int] = {
        var usages: [String: Int] = [
            "1": 0x1E, "2": 0x1F, "3": 0x20, "4": 0x21, "5": 0x22,
            "6": 0x23, "7": 0x24, "8": 0x25, "9": 0x26, "0": 0x27,
            " ": 0x2C, "-": 0x2D, "=": 0x2E, "[": 0x2F, "]": 0x30, "\\": 0x31,
            ";": 0x33, "'": 0x34, "`": 0x35, ",": 0x36, ".": 0x37, "/": 0x38,
        ]
        for (index, letter) in "abcdefghijklmnopqrstuvwxyz".enumerated() {
            usages[String(letter)] = 0x04 + index
        }
        return usages
    }()

    private static let shiftedCharacters: [String: String] = [
        "`": "~", "1": "!", "2": "@", "3": "#", "4": "$", "5": "%", "6": "^", "7": "&",
        "8": "*", "9": "(", "0": ")", "-": "_", "=": "+", "[": "{", "]": "}", "\\": "|",
        ";": ":", "'": "\"", ",": "<", ".": ">", "/": "?",
    ]

    private static let specialUsages: [SpecialKey: Int] = [
        .returnKey: 0x28, .escape: 0x29, .delete: 0x2A, .tab: 0x2B,
        .home: 0x4A, .pageUp: 0x4B, .forwardDelete: 0x4C, .end: 0x4D, .pageDown: 0x4E,
        .right: 0x4F, .left: 0x50, .down: 0x51, .up: 0x52,
    ]
}
