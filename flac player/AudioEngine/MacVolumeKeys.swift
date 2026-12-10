#if os(macOS)
import AppKit
import ApplicationServices
import CoreFoundation
import CoreGraphics
import Foundation
import IOKit.hidsystem

@MainActor
final class MacVolumeKeys {
    enum Action: Sendable {
        case adjust(Double), mute
    }

    var onAction: ((Action) -> Void)?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var exclusive = false
    private var activation = 0
    private let promptedKey = "MacVolumeKeyAccessibilityPrompted"

    func setExclusive(_ enabled: Bool) {
        if exclusive != enabled { activation &+= 1 }
        exclusive = enabled
        if enabled {
            refresh()
            if !AXIsProcessTrusted(), !UserDefaults.standard.bool(forKey: promptedKey) {
                DispatchQueue.main.async { [weak self] in self?.offerPermission() }
            }
        } else {
            removeTap()
        }
    }

    func refresh() {
        guard exclusive, tap == nil, AXIsProcessTrusted() else { return }
        let eventType = NSEvent.EventType.systemDefined.rawValue
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(1) << eventType,
            callback: { _, type, event, info in
                guard let info else { return Unmanaged.passUnretained(event) }
                let owner = Unmanaged<MacVolumeKeys>.fromOpaque(info).takeUnretainedValue()
                let consumed = MainActor.assumeIsolated { owner.handle(type: type, event: event) }
                return consumed ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return }
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            CFMachPortInvalidate(port)
            return
        }
        tap = port
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    private func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if exclusive, let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        guard exclusive, type.rawValue == UInt32(NSEvent.EventType.systemDefined.rawValue),
              let keyEvent = NSEvent(cgEvent: event), keyEvent.subtype.rawValue == 8 else {
            return false
        }
        let code = (keyEvent.data1 >> 16) & 0xffff
        let state = (keyEvent.data1 >> 8) & 0xff
        let flags = event.flags
        let step = OutputPolicy.hardwareVolumeStep(fine: flags.contains(.maskAlternate) && flags.contains(.maskShift))
        let action: Action
        switch code {
        case Int(NX_KEYTYPE_SOUND_UP): action = .adjust(step)
        case Int(NX_KEYTYPE_SOUND_DOWN): action = .adjust(-step)
        case Int(NX_KEYTYPE_MUTE): action = .mute
        default: return false
        }
        guard state == 0xA || state == 0xB else { return false }
        if state == 0xA, code != Int(NX_KEYTYPE_MUTE) || keyEvent.data1 & 1 == 0 {
            let activation = self.activation
            DispatchQueue.main.async { [weak self] in
                guard let self, self.exclusive, self.activation == activation else { return }
                self.onAction?(action)
            }
        }
        return true
    }

    private func offerPermission() {
        guard exclusive, !AXIsProcessTrusted(), !UserDefaults.standard.bool(forKey: promptedKey) else { return }
        UserDefaults.standard.set(true, forKey: promptedKey)
        let alert = NSAlert()
        alert.messageText = "Use volume keys in Exclusive Mode?"
        alert.informativeText = "Allow Accessibility access so the volume and mute keys control the selected audio device instead of the system output. Without access, use the Controls menu shortcuts while Flac Player is focused."
        alert.addButton(withTitle: "Request Access")
        alert.addButton(withTitle: "Not Now")
        if alert.runModal() == .alertFirstButtonReturn {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            refresh()
        }
    }

    private func removeTap() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
    }

    isolated deinit { removeTap() }
}

@MainActor
final class MacVolumeHUD {
    private var panel: NSPanel?
    private var hide: DispatchWorkItem?

    func show(volume: Double?, muted: Bool) {
        let label = NSTextField(labelWithString: muted ? "Muted" :
            volume.map { "Volume  \(Int(($0 * 100).rounded()))%" } ?? "Hardware volume unavailable")
        label.font = .systemFont(ofSize: 15, weight: .semibold)
        label.alignment = .center
        label.textColor = .white
        if panel == nil {
            let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 235, height: 56),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            window.level = .statusBar
            window.isOpaque = false
            window.backgroundColor = NSColor.black.withAlphaComponent(0.82)
            window.ignoresMouseEvents = true
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel = window
        }
        guard let panel, let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        let frame = screen.visibleFrame
        let content = NSView(frame: NSRect(origin: .zero, size: panel.frame.size))
        label.frame = NSRect(x: 8, y: 16, width: 219, height: 22)
        content.addSubview(label)
        panel.contentView = content
        panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.minY + 56))
        panel.orderFrontRegardless()
        hide?.cancel()
        let work = DispatchWorkItem { [weak panel] in panel?.orderOut(nil) }
        hide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }
}
#endif
