import Carbon
import Foundation

/// Raccourci clavier global (`⌥⌘L`) via Carbon — ne nécessite aucune permission d'accessibilité macOS.
@MainActor
final class GlobalHotKey {
    static let shared = GlobalHotKey()

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var onTrigger: (() -> Void)?

    func register(enabled: Bool, onTrigger: @escaping () -> Void) {
        self.onTrigger = onTrigger
        unregister()
        guard enabled else { return }

        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return noErr }
            let me = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
            Task { @MainActor in me.onTrigger?() }
            return noErr
        }, 1, &spec, selfPtr, &eventHandlerRef)

        let id = EventHotKeyID(signature: OSType(0x4C4C4D48), id: 1) // "LLMH"
        // ⌥⌘L (keyCode 37 = 'L')
        RegisterEventHotKey(UInt32(kVK_ANSI_L), UInt32(optionKey | cmdKey), id, GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    func unregister() {
        if let ref = hotKeyRef { UnregisterEventHotKey(ref); hotKeyRef = nil }
        if let h = eventHandlerRef { RemoveEventHandler(h); eventHandlerRef = nil }
    }
}
