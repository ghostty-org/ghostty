import AppKit
import GhosttyKit
import SwiftUI
import Testing

@testable import Ghostty

// MARK: - Modifiers

private let combinedFlags: NSEvent.ModifierFlags = [.shift, .control, .option, .command]

private let combinedMods = ghostty_input_mods_e(
    GHOSTTY_MODS_SHIFT.rawValue | GHOSTTY_MODS_CTRL.rawValue | GHOSTTY_MODS_ALT.rawValue
        | GHOSTTY_MODS_SUPER.rawValue)

/// `Ghostty.ghosttyMods(_:)` converts AppKit modifier flags to Ghostty mods.
struct GhosttyModsTests {
    @Test func noModifiers() {
        #expect(Ghostty.ghosttyMods([]) == GHOSTTY_MODS_NONE)
    }

    @Test(arguments: [
        (NSEvent.ModifierFlags.shift, GHOSTTY_MODS_SHIFT),
        (.control, GHOSTTY_MODS_CTRL),
        (.option, GHOSTTY_MODS_ALT),
        (.command, GHOSTTY_MODS_SUPER),
        (.capsLock, GHOSTTY_MODS_CAPS),
    ])
    func modifier(flags: NSEvent.ModifierFlags, expected: ghostty_input_mods_e) {
        #expect(Ghostty.ghosttyMods(flags) == expected)
    }

    @Test(arguments: [
        (NX_DEVICERSHIFTKEYMASK, GHOSTTY_MODS_SHIFT_RIGHT),
        (NX_DEVICERCTLKEYMASK, GHOSTTY_MODS_CTRL_RIGHT),
        (NX_DEVICERALTKEYMASK, GHOSTTY_MODS_ALT_RIGHT),
        (NX_DEVICERCMDKEYMASK, GHOSTTY_MODS_SUPER_RIGHT),
    ])
    func rightModifier(mask: Int32, expected: ghostty_input_mods_e) {
        let flags = NSEvent.ModifierFlags(rawValue: UInt(mask))
        #expect(Ghostty.ghosttyMods(flags) == expected)
    }

    @Test func combinedModifiers() {
        #expect(Ghostty.ghosttyMods(combinedFlags) == combinedMods)
    }

    @Test func combinedWithCapsLock() {
        let expected = ghostty_input_mods_e(
            GHOSTTY_MODS_SHIFT.rawValue | GHOSTTY_MODS_CAPS.rawValue)
        #expect(Ghostty.ghosttyMods([.shift, .capsLock]) == expected)
    }
}

/// `Ghostty.eventModifierFlags(mods:)` converts Ghostty mods to AppKit modifier flags.
struct EventModifierFlagsTests {
    @Test func noModifiers() {
        #expect(Ghostty.eventModifierFlags(mods: GHOSTTY_MODS_NONE) == [])
    }

    @Test(arguments: [
        (GHOSTTY_MODS_SHIFT, NSEvent.ModifierFlags.shift),
        (GHOSTTY_MODS_CTRL, .control),
        (GHOSTTY_MODS_ALT, .option),
        (GHOSTTY_MODS_SUPER, .command),
    ])
    func modifier(mods: ghostty_input_mods_e, expected: NSEvent.ModifierFlags) {
        #expect(Ghostty.eventModifierFlags(mods: mods) == expected)
    }

    @Test(arguments: [
        GHOSTTY_MODS_CAPS,
        GHOSTTY_MODS_NUM,
        GHOSTTY_MODS_SHIFT_RIGHT,
        GHOSTTY_MODS_CTRL_RIGHT,
        GHOSTTY_MODS_ALT_RIGHT,
        GHOSTTY_MODS_SUPER_RIGHT,
    ])
    func ignoredModifier(mods: ghostty_input_mods_e) {
        #expect(Ghostty.eventModifierFlags(mods: mods) == [])
    }

    @Test func combinedModifiers() {
        #expect(Ghostty.eventModifierFlags(mods: combinedMods) == combinedFlags)
    }
}

/// Conversions between AppKit and SwiftUI modifier flags.
struct EventModifiersTests {
    @Test(arguments: [
        (NSEvent.ModifierFlags.shift, EventModifiers.shift),
        (.control, .control),
        (.option, .option),
        (.command, .command),
        (.capsLock, .capsLock),
    ])
    func modifier(nsFlags: NSEvent.ModifierFlags, expected: EventModifiers) {
        #expect(EventModifiers(nsFlags: nsFlags) == expected)
    }

    @Test(arguments: [
        (EventModifiers.shift, NSEvent.ModifierFlags.shift),
        (.control, .control),
        (.option, .option),
        (.command, .command),
        (.capsLock, .capsLock),
    ])
    func modifier(swiftUIFlags: EventModifiers, expected: NSEvent.ModifierFlags) {
        #expect(NSEvent.ModifierFlags(swiftUIFlags: swiftUIFlags) == expected)
    }

    @Test func noModifiers() {
        #expect(EventModifiers(nsFlags: []) == [])
        #expect(NSEvent.ModifierFlags(swiftUIFlags: []) == [])
    }

    @Test func unsupportedFlagsAreDropped() {
        #expect(EventModifiers(nsFlags: [.shift, .function, .numericPad]) == .shift)
        #expect(NSEvent.ModifierFlags(swiftUIFlags: [.shift, .numericPad]) == .shift)
    }
}

// MARK: - Key actions

/// `Ghostty.Input.Action.cAction` converts a key action to its C value.
struct InputActionTests {
    @Test(arguments: [
        (Ghostty.Input.Action.release, GHOSTTY_ACTION_RELEASE),
        (.press, GHOSTTY_ACTION_PRESS),
        (.repeat, GHOSTTY_ACTION_REPEAT),
    ])
    func cAction(action: Ghostty.Input.Action, expected: ghostty_input_action_e) {
        #expect(action.cAction == expected)
    }
}

// MARK: - Binding flags

/// `Ghostty.Input.BindingFlags` wraps the C binding flags.
struct BindingFlagsTests {
    private static let combinedCFlags = ghostty_binding_flags_e(
        GHOSTTY_BINDING_FLAGS_CONSUMED.rawValue | GHOSTTY_BINDING_FLAGS_GLOBAL.rawValue)

    @Test func noFlags() {
        #expect(Ghostty.Input.BindingFlags(cFlags: ghostty_binding_flags_e(0)).isEmpty)
    }

    @Test func initCFlagsPreservesEachFlag() {
        let flags = Ghostty.Input.BindingFlags(cFlags: Self.combinedCFlags)
        #expect(flags == [.consumed, .global])
    }

    @Test func cFlagsCombinesFlags() {
        let flags: Ghostty.Input.BindingFlags = [.consumed, .global]
        #expect(flags.cFlags == Self.combinedCFlags)
    }
}
