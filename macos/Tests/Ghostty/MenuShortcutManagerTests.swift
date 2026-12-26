import AppKit
import Foundation
import Testing
@testable import Ghostty

struct MenuShortcutManagerTests {
    @MainActor @Test func performableClipboardShortcutsArePopulated() throws {
        let config = try TemporaryConfig("")
        let manager = Ghostty.MenuShortcutManager()
        let copy = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "")
        let paste = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "")

        manager.syncMenuShortcut(config, action: "copy_to_clipboard", menuItem: copy, includePerformable: true)
        manager.syncMenuShortcut(config, action: "paste_from_clipboard", menuItem: paste, includePerformable: true)
        #expect(copy.keyEquivalent == "c")
        #expect(copy.keyEquivalentModifierMask == .command)
        #expect(paste.keyEquivalent == "v")
        #expect(paste.keyEquivalentModifierMask == .command)
    }

    @MainActor @Test func performableCopyShortcutUnbindAndRemap() throws {
        let config = try TemporaryConfig("keybind=super+c=unbind")
        let manager = Ghostty.MenuShortcutManager()
        let copy = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "")

        manager.syncMenuShortcut(config, action: "copy_to_clipboard", menuItem: copy, includePerformable: true)
        #expect(copy.keyEquivalent.isEmpty)
        #expect(copy.keyEquivalentModifierMask.isEmpty)

        try config.reload("""
            keybind=super+c=unbind
            keybind=performable:super+shift+c=copy_to_clipboard
            """)
        manager.reset()
        manager.syncMenuShortcut(config, action: "copy_to_clipboard", menuItem: copy, includePerformable: true)
        #expect(copy.keyEquivalent == "c")
        #expect(copy.keyEquivalentModifierMask == [.command, .shift])
    }

    @MainActor @Test func performableUndoRedoShortcutsArePopulated() throws {
        let config = try TemporaryConfig("")
        let manager = Ghostty.MenuShortcutManager()
        let undo = NSMenuItem(title: "Undo", action: nil, keyEquivalent: "")
        let redo = NSMenuItem(title: "Redo", action: nil, keyEquivalent: "")

        manager.syncMenuShortcut(config, action: "undo", menuItem: undo, includePerformable: true)
        manager.syncMenuShortcut(config, action: "redo", menuItem: redo, includePerformable: true)
        #expect(undo.keyEquivalent == "z")
        #expect(undo.keyEquivalentModifierMask == .command)
        #expect(redo.keyEquivalent == "z")
        #expect(redo.keyEquivalentModifierMask == [.command, .shift])
    }

    @MainActor @Test func performableShortcutUnbindAndRemap() throws {
        _ = NSApplication.shared
        let config = try TemporaryConfig("")
        let manager = Ghostty.MenuShortcutManager()
        let target = ShortcutTarget()
        let menu = NSMenu()
        menu.autoenablesItems = false
        let redo = NSMenuItem(title: "Redo", action: #selector(ShortcutTarget.performShortcut(_:)), keyEquivalent: "")
        redo.target = target
        menu.addItem(redo)
        let original = try shortcutEvent("z", modifiers: [.command, .shift], keyCode: 0x06)
        let remapped = try shortcutEvent("y", modifiers: [.command, .shift], keyCode: 0x10)

        manager.syncMenuShortcut(config, action: "redo", menuItem: redo, includePerformable: true)
        #expect(redo.keyEquivalent == "z")
        #expect(redo.keyEquivalentModifierMask == [.command, .shift])
        #expect(manager.performGhosttyBindingMenuKeyEquivalent(with: original))
        #expect(target.performCount == 1)

        try config.reload("keybind=super+shift+z=unbind")
        manager.reset()
        manager.syncMenuShortcut(config, action: "redo", menuItem: redo, includePerformable: true)
        #expect(redo.keyEquivalent.isEmpty)
        #expect(redo.keyEquivalentModifierMask.isEmpty)
        #expect(!manager.performGhosttyBindingMenuKeyEquivalent(with: original))
        #expect(target.performCount == 1)

        try config.reload("""
            keybind=super+shift+z=unbind
            keybind=performable:super+shift+y=redo
            """)
        manager.reset()
        manager.syncMenuShortcut(config, action: "redo", menuItem: redo, includePerformable: true)
        #expect(redo.keyEquivalent == "y")
        #expect(redo.keyEquivalentModifierMask == [.command, .shift])
        #expect(!manager.performGhosttyBindingMenuKeyEquivalent(with: original))
        #expect(manager.performGhosttyBindingMenuKeyEquivalent(with: remapped))
        #expect(target.performCount == 2)
    }

    @MainActor @Test func performableShortcutRespectsTargetValidation() throws {
        _ = NSApplication.shared
        let config = try TemporaryConfig("")
        let manager = Ghostty.MenuShortcutManager()
        let target = ShortcutTarget()
        let menu = NSMenu()
        // Leave the item enabled even when the target says it cannot perform the action.
        menu.autoenablesItems = false
        let item = NSMenuItem(title: "Copy", action: #selector(ShortcutTarget.performShortcut(_:)), keyEquivalent: "")
        item.target = target
        menu.addItem(item)
        manager.syncMenuShortcut(config, action: "copy_to_clipboard", menuItem: item, includePerformable: true)
        let event = try shortcutEvent("c", modifiers: .command, keyCode: 0x08)

        target.canPerform = false
        #expect(item.isEnabled)
        #expect(!manager.performGhosttyBindingMenuKeyEquivalent(with: event))
        #expect(target.validationCount > 0)
        #expect(target.performCount == 0)
        #expect(item.keyEquivalent == "c")
        #expect(item.keyEquivalentModifierMask == .command)

        target.canPerform = true
        #expect(manager.performGhosttyBindingMenuKeyEquivalent(with: event))
        #expect(target.performCount == 1)
        #expect(item.keyEquivalent == "c")
        #expect(item.keyEquivalentModifierMask == .command)
    }

    @MainActor @Test func performableShortcutRespectsMenuItemValidationWithoutAutoenable() throws {
        _ = NSApplication.shared
        let config = try TemporaryConfig("")
        let manager = Ghostty.MenuShortcutManager()
        let target = MenuItemShortcutTarget()
        let menu = NSMenu()
        menu.autoenablesItems = false
        let item = NSMenuItem(
            title: "Copy", action: #selector(MenuItemShortcutTarget.performShortcut(_:)), keyEquivalent: "")
        item.target = target
        menu.addItem(item)
        manager.syncMenuShortcut(config, action: "copy_to_clipboard", menuItem: item, includePerformable: true)
        let event = try shortcutEvent("c", modifiers: .command, keyCode: 0x08)

        target.canPerform = false
        #expect(item.isEnabled)
        #expect(!manager.performGhosttyBindingMenuKeyEquivalent(with: event))
        #expect(target.validationCount > 0)
        #expect(target.performCount == 0)

        let previousValidationCount = target.validationCount
        target.canPerform = true
        #expect(item.isEnabled)
        #expect(manager.performGhosttyBindingMenuKeyEquivalent(with: event))
        #expect(target.validationCount > previousValidationCount)
        #expect(target.performCount == 1)
    }

    @MainActor private func shortcutEvent(
        _ characters: String,
        modifiers: NSEvent.ModifierFlags,
        keyCode: UInt16
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode))
    }

    @Test(.bug("https://github.com/ghostty-org/ghostty/issues/779", id: 779))
    func unbindShouldDiscardDefault() async throws {
        let config = try TemporaryConfig("keybind = super+d=unbind")

        let item = NSMenuItem(title: "Split Right", action: #selector(BaseTerminalController.splitRight(_:)), keyEquivalent: "d")
        item.keyEquivalentModifierMask = .command
        let manager = await Ghostty.MenuShortcutManager()
        await manager.reset()
        await manager.syncMenuShortcut(config, action: "new_split:right", menuItem: item)

        #expect(item.keyEquivalent.isEmpty)
        #expect(item.keyEquivalentModifierMask.isEmpty)

        try config.reload("")

        await manager.reset()
        await manager.syncMenuShortcut(config, action: "new_split:right", menuItem: item)

        #expect(item.keyEquivalent == "d")
        #expect(item.keyEquivalentModifierMask == .command)
    }

    @MainActor @Test func physicalBackquoteUsesCurrentKeyboardLayout() throws {
        let config = try TemporaryConfig("keybind=super+backquote=toggle_quick_terminal")
        let expected = try #require(KeyboardLayout.character(for: 0x32, modifiers: .command))
        let item = NSMenuItem(title: "Quick Terminal", action: nil, keyEquivalent: "")
        let manager = Ghostty.MenuShortcutManager()

        manager.reset()
        manager.syncMenuShortcut(config, action: "toggle_quick_terminal", menuItem: item)

        #expect(item.keyEquivalent == String(expected))
        #expect(item.keyEquivalentModifierMask == .command)
        #expect(!item.allowsAutomaticKeyEquivalentLocalization)
        #expect(!item.allowsAutomaticKeyEquivalentMirroring)
    }

    @Test(.bug("https://github.com/ghostty-org/ghostty/issues/11396", id: 11396))
    func overrideDefault() async throws {
        let config = try TemporaryConfig("keybind=super+h=goto_split:left")

        let hideItem = NSMenuItem(title: "Hide Ghostty", action: "hide:", keyEquivalent: "h")
        hideItem.keyEquivalentModifierMask = .command

        let goToLeftItem = NSMenuItem(title: "Select Split Left", action: "splitMoveFocusLeft:", keyEquivalent: "")

        let manager = await Ghostty.MenuShortcutManager()
        await manager.reset()

        await manager.syncMenuShortcut(config, action: nil, menuItem: hideItem)
        await manager.syncMenuShortcut(config, action: "goto_split:left", menuItem: goToLeftItem)

        #expect(hideItem.keyEquivalent.isEmpty)
        #expect(hideItem.keyEquivalentModifierMask.isEmpty)

        #expect(goToLeftItem.keyEquivalent == "h")
        #expect(goToLeftItem.keyEquivalentModifierMask == .command)
    }
}

@MainActor private final class MenuItemShortcutTarget: NSObject, NSMenuItemValidation {
    var canPerform = true
    var validationCount = 0
    var performCount = 0

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        validationCount += 1
        return canPerform
    }

    @objc func performShortcut(_ sender: Any?) {
        performCount += 1
    }
}

@MainActor private final class ShortcutTarget: NSObject, NSUserInterfaceValidations {
    var canPerform = true
    var validationCount = 0
    var performCount = 0

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        validationCount += 1
        return canPerform
    }

    @objc func performShortcut(_ sender: Any?) {
        performCount += 1
    }
}
