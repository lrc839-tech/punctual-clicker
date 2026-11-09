import AppKit
import ApplicationServices

/// Pure key pairing. A captured 4 is consumed through its matching release even
/// after focus or mode changes; repeating a held key cannot create a new start.
struct ImmediateStartKeyDecision {
    struct Result: Equatable {
        let consume: Bool
        let requestStart: Bool
    }
    private(set) var captured = Set<UInt16>()
    static func isStartKey(_ code: UInt16) -> Bool { code == 21 || code == 86 }
    mutating func handle(code: UInt16, isDown: Bool, isRepeat: Bool,
                         hasForbiddenModifiers: Bool, enabled: Bool,
                         canCapture: Bool, canStart: Bool) -> Result {
        if captured.contains(code) {
            if !isDown { captured.remove(code) }
            return Result(consume: true, requestStart: false)
        }
        guard Self.isStartKey(code), isDown, enabled, canCapture,
              !hasForbiddenModifiers else { return Result(consume: false, requestStart: false) }
        captured.insert(code)
        return Result(consume: true, requestStart: !isRepeat && canStart)
    }
    mutating func clear() { captured.removeAll() }
}

/// Scoped, main-run-loop start shortcut. This tap owns only 4; the active
/// 1/2/3 controller passes that key through to it. UI/start work is deferred out
/// of the tap callback and rechecked before dispatch.
final class ImmediateStartHotkey {
    var canCapture: (() -> Bool)?
    var canStart: (() -> Bool)?
    var onStart: (() -> Void)?
    var onUnavailable: ((String) -> Void)?

    private static let keyboardMask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
    private static let forbidden: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var requestedEnabled = false
    private var blockedUntilExplicitEnable = false
    private var reportedUnavailable = false
    private var keys = ImmediateStartKeyDecision()
    private var generation = UUID()
    private var pendingStart: UUID?

    var isAvailable: Bool {
        requestedEnabled && !blockedUntilExplicitEnable && tap.map(CGEvent.tapIsEnabled(tap:)) == true
    }

    func setEnabled(_ enabled: Bool) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.setEnabled(enabled) }; return
        }
        if !enabled {
            requestedEnabled = false; cancelPendingStart()
            blockedUntilExplicitEnable = false; reportedUnavailable = false
            finishDrainIfPossible(); return
        }
        if requestedEnabled {
            if let tap, !CGEvent.tapIsEnabled(tap: tap) {
                disableForSystemFailure("系统已禁用快捷键 4；请切换出大麦方案再切回后重试。")
            }
            return
        }
        requestedEnabled = true
        // A tap retained to drain a previously held key can resume listening;
        // that old key remains paired and cannot start a new run.
        if let tap, CGEvent.tapIsEnabled(tap: tap) { return }
        guard !blockedUntilExplicitEnable else { return }
        if tap != nil {
            // A disabled retained drain cannot receive its missing keyUp. Do
            // not leave its source registered when installing a fresh tap.
            keys.clear(); destroyTap()
        }
        install()
    }

    func cancelPendingStart() {
        generation = UUID(); pendingStart = nil
    }

    private func install() {
        guard AXIsProcessTrusted() else {
            unavailable("快捷键 4 需要当前程序的辅助功能权限；按钮仍可使用。")
            return
        }
        do {
            let before = Set(try Self.eventTaps().map(\.eventTapID))
            guard let newTap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                options: .defaultTap, eventsOfInterest: Self.keyboardMask,
                callback: { _, type, event, userInfo in
                    guard let userInfo else { return Unmanaged.passUnretained(event) }
                    return Unmanaged<ImmediateStartHotkey>.fromOpaque(userInfo).takeUnretainedValue()
                        .handle(type: type, event: event)
                }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
                unavailable("无法启用快捷键 4 的键盘拦截；请检查当前程序权限，按钮仍可使用。")
                return
            }
            tap = newTap
            let entries = try Self.eventTaps().filter {
                !before.contains($0.eventTapID) && $0.tappingProcess == getpid() &&
                    $0.tapPoint == .cgSessionEventTap && $0.options == .defaultTap
            }
            guard entries.count == 1, let entry = entries.first, entry.enabled,
                  entry.eventsOfInterest & Self.keyboardMask == Self.keyboardMask,
                  CGEvent.tapIsEnabled(tap: newTap),
                  let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newTap, 0) else {
                destroyTap(); unavailable("系统未授予完整快捷键 4 按下／松开拦截能力；按钮仍可使用。")
                return
            }
            source = runLoopSource
            CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        } catch {
            destroyTap(); unavailable("无法校验快捷键 4 的键盘拦截权限；按钮仍可使用。")
        }
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            disableForSystemFailure("快捷键 4 的键盘拦截已失效；请切换出大麦方案再切回后重试。")
            return pass
        }
        guard type == .keyDown || type == .keyUp else { return pass }
        guard let code = UInt16(exactly: event.getIntegerValueField(.keyboardEventKeycode)) else { return pass }
        if type == .keyDown, code == 53 { cancelPendingStart(); return pass }
        guard ImmediateStartKeyDecision.isStartKey(code) else { return pass }
        let held = keys.captured.contains(code)
        // Do not query window/focus state for unrelated keys or captured repeat/up.
        let scope = held ? false : (canCapture?() ?? false)
        let result = keys.handle(code: code, isDown: type == .keyDown,
            isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
            hasForbiddenModifiers: !event.flags.intersection(Self.forbidden).isEmpty,
            enabled: requestedEnabled && !blockedUntilExplicitEnable,
            canCapture: scope, canStart: held ? false : (canStart?() ?? false))
        if result.requestStart { enqueueStart() }
        finishDrainIfPossible()
        return result.consume ? nil : pass
    }

    private func enqueueStart() {
        guard pendingStart == nil else { return }
        let id = UUID(), expectedGeneration = generation
        pendingStart = id
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingStart == id, self.generation == expectedGeneration else { return }
            self.pendingStart = nil
            guard self.isAvailable, self.canCapture?() == true, self.canStart?() == true else { return }
            self.onStart?()
        }
    }
    private func disableForSystemFailure(_ message: String) {
        blockedUntilExplicitEnable = true; cancelPendingStart(); keys.clear(); destroyTap(); unavailable(message)
    }
    private func unavailable(_ message: String) {
        guard !reportedUnavailable else { return }
        reportedUnavailable = true
        DispatchQueue.main.async { [weak self] in self?.onUnavailable?(message) }
    }
    private func finishDrainIfPossible() {
        if !requestedEnabled && keys.captured.isEmpty { destroyTap() }
    }
    private func destroyTap() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        source = nil
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
    }
    private static func eventTaps() throws -> [CGEventTapInformation] {
        for _ in 0..<3 {
            var count: UInt32 = 0
            guard CGGetEventTapList(0, nil, &count) == .success, count <= 4096 else { throw TapError.unavailable }
            if count == 0 { return [] }
            var entries = Array(repeating: CGEventTapInformation(), count: Int(count)), actual: UInt32 = 0
            let result = entries.withUnsafeMutableBufferPointer { CGGetEventTapList(count, $0.baseAddress, &actual) }
            guard result == .success else { throw TapError.unavailable }
            if actual <= count { return Array(entries.prefix(Int(actual))) }
        }
        throw TapError.unavailable
    }
    private enum TapError: Error { case unavailable }
    deinit {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
    }
}
