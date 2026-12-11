import AppKit
import ApplicationServices
import CoreGraphics
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

private enum MacroEventKind: String, Codable {
    case keyDown
    case keyUp
    case flagsChanged
    case mouseMoved
    case leftMouseDown
    case leftMouseUp
    case leftMouseDragged
    case rightMouseDown
    case rightMouseUp
    case rightMouseDragged
    case otherMouseDown
    case otherMouseUp
    case otherMouseDragged

    init?(eventType: CGEventType) {
        switch eventType {
        case .keyDown: self = .keyDown
        case .keyUp: self = .keyUp
        case .flagsChanged: self = .flagsChanged
        case .mouseMoved: self = .mouseMoved
        case .leftMouseDown: self = .leftMouseDown
        case .leftMouseUp: self = .leftMouseUp
        case .leftMouseDragged: self = .leftMouseDragged
        case .rightMouseDown: self = .rightMouseDown
        case .rightMouseUp: self = .rightMouseUp
        case .rightMouseDragged: self = .rightMouseDragged
        case .otherMouseDown: self = .otherMouseDown
        case .otherMouseUp: self = .otherMouseUp
        case .otherMouseDragged: self = .otherMouseDragged
        default: return nil
        }
    }

    var cgEventType: CGEventType {
        switch self {
        case .keyDown: return .keyDown
        case .keyUp: return .keyUp
        case .flagsChanged: return .flagsChanged
        case .mouseMoved: return .mouseMoved
        case .leftMouseDown: return .leftMouseDown
        case .leftMouseUp: return .leftMouseUp
        case .leftMouseDragged: return .leftMouseDragged
        case .rightMouseDown: return .rightMouseDown
        case .rightMouseUp: return .rightMouseUp
        case .rightMouseDragged: return .rightMouseDragged
        case .otherMouseDown: return .otherMouseDown
        case .otherMouseUp: return .otherMouseUp
        case .otherMouseDragged: return .otherMouseDragged
        }
    }

    var isKeyboard: Bool {
        self == .keyDown || self == .keyUp || self == .flagsChanged
    }
}

private struct RecordedEvent: Codable {
    let time: TimeInterval
    let kind: MacroEventKind
    let keyCode: UInt16
    let button: Int64
    let x: Double
    let y: Double
    let flags: UInt64
}

@MainActor
private final class MacroRecorder: ObservableObject {
    @Published private(set) var events: [RecordedEvent] = []
    @Published private(set) var isRecording = false
    @Published private(set) var isPlaying = false
    @Published private(set) var duration: TimeInterval = 0
    @Published var errorMessage: String?

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var recordingStartedAt: CFTimeInterval = 0
    private var lastMouseEventAt: CFTimeInterval = 0
    private var playbackTask: Task<Void, Never>?

    func startRecording() {
        guard !isPlaying else { return }

        let trusted = AXIsProcessTrustedWithOptions([
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true
        ] as CFDictionary)
        guard trusted else {
            errorMessage = "请在“系统设置 > 隐私与安全性 > 辅助功能”中允许本程序，然后重新开始录制。"
            return
        }

        events = []
        duration = 0
        recordingStartedAt = CACurrentMediaTime()
        lastMouseEventAt = 0

        let eventTypes: [CGEventType] = [
            .keyDown, .keyUp, .flagsChanged, .mouseMoved,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged
        ]
        let mask = eventTypes.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let eventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: macroEventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            errorMessage = "无法监听系统输入。请在“系统设置 > 隐私与安全性 > 输入监控”中允许本程序，并重新打开应用。"
            return
        }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0) else {
            CFMachPortInvalidate(eventTap)
            errorMessage = "无法创建键盘监听器。"
            return
        }

        tap = eventTap
        runLoopSource = source
        isRecording = true
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: true)
    }

    func stopRecording() {
        guard isRecording else { return }
        duration = CACurrentMediaTime() - recordingStartedAt
        isRecording = false
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap {
            CFMachPortInvalidate(tap)
        }
        runLoopSource = nil
        tap = nil
    }

    func toggleRecording() {
        isRecording ? stopRecording() : startRecording()
    }

    func play(loopCount: Int) {
        guard !isRecording, !isPlaying, !events.isEmpty else { return }
        let sequence = events
        let totalDuration = duration
        isPlaying = true
        playbackTask = Task { [weak self] in
            guard let self else { return }
            for _ in 0..<loopCount {
                var previousTime: TimeInterval = 0
                for item in sequence {
                    let delay = max(0, item.time - previousTime)
                    if delay > 0 {
                        do {
                            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        } catch {
                            self.finishPlayback()
                            return
                        }
                    }
                    guard !Task.isCancelled else {
                        self.finishPlayback()
                        return
                    }
                    self.post(item)
                    previousTime = item.time
                }
                let remaining = max(0, totalDuration - previousTime)
                if remaining > 0 {
                    do {
                        try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                    } catch {
                        self.finishPlayback()
                        return
                    }
                }
            }
            self.finishPlayback()
        }
    }

    func stopPlayback() {
        playbackTask?.cancel()
        finishPlayback()
    }

    func saveMacro() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "我的按键宏.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let data = try JSONEncoder.prettyMacro.encode(MacroFile(duration: duration, events: events))
            try data.write(to: url, options: .atomic)
        } catch {
            errorMessage = "保存失败：\(error.localizedDescription)"
        }
    }

    func loadMacro() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let macro = try JSONDecoder().decode(MacroFile.self, from: Data(contentsOf: url))
            guard !macro.events.isEmpty,
                  macro.events.count <= 100_000,
                  macro.duration >= 0, macro.duration <= 86_400,
                  zip(macro.events, macro.events.dropFirst()).allSatisfy({ $0.0.time <= $0.1.time }),
                  macro.events.allSatisfy({ $0.time >= 0 && $0.time <= macro.duration }) else {
                errorMessage = "宏文件内容无效或不包含可回放的操作。"
                return
            }
            stopRecording()
            stopPlayback()
            events = macro.events
            duration = macro.duration
        } catch {
            errorMessage = "载入失败：\(error.localizedDescription)"
        }
    }

    fileprivate func record(_ event: CGEvent, type: CGEventType) {
        guard isRecording, let kind = MacroEventKind(eventType: type) else { return }
        let now = CACurrentMediaTime()
        if kind == .mouseMoved || kind == .leftMouseDragged ||
            kind == .rightMouseDragged || kind == .otherMouseDragged {
            guard now - lastMouseEventAt >= 0.025 else { return }
            lastMouseEventAt = now
        }

        let location = event.location
        events.append(RecordedEvent(
            time: now - recordingStartedAt,
            kind: kind,
            keyCode: UInt16(event.getIntegerValueField(.keyboardEventKeycode)),
            button: event.getIntegerValueField(.mouseEventButtonNumber),
            x: location.x,
            y: location.y,
            flags: event.flags.rawValue
        ))
    }

    private func post(_ item: RecordedEvent) {
        let event: CGEvent?
        if item.kind.isKeyboard {
            event = CGEvent(
                keyboardEventSource: nil,
                virtualKey: CGKeyCode(item.keyCode),
                keyDown: item.kind != .keyUp
            )
            if item.kind == .flagsChanged {
                event?.type = .flagsChanged
            }
        } else {
            let button = CGMouseButton(rawValue: UInt32(clamping: item.button)) ?? .left
            event = CGEvent(
                mouseEventSource: nil,
                mouseType: item.kind.cgEventType,
                mouseCursorPosition: CGPoint(x: item.x, y: item.y),
                mouseButton: button
            )
        }
        event?.flags = CGEventFlags(rawValue: item.flags)
        event?.post(tap: .cghidEventTap)
    }

    private func finishPlayback() {
        playbackTask = nil
        isPlaying = false
    }
}

private struct MacroFile: Codable {
    let duration: TimeInterval
    let events: [RecordedEvent]
}

private extension JSONEncoder {
    static var prettyMacro: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}

private func macroEventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        CGEvent.tapEnable(tap: proxy, enable: true)
        return Unmanaged.passUnretained(event)
    }
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let recorder = Unmanaged<MacroRecorder>.fromOpaque(userInfo).takeUnretainedValue()
    DispatchQueue.main.async {
        recorder.record(event, type: type)
    }
    return Unmanaged.passUnretained(event)
}

@main
struct MacKeyMacroApp: App {
    var body: some Scene {
        WindowGroup {
            MacroWindow()
                .frame(minWidth: 420, minHeight: 340)
        }
    }
}

private struct MacroWindow: View {
    @StateObject private var recorder = MacroRecorder()

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "keyboard.badge.ellipsis")
                .font(.system(size: 42))
                .foregroundStyle(.tint)
            Text("Mac 按键精灵")
                .font(.title2.bold())

            HStack(spacing: 12) {
                Button {
                    recorder.toggleRecording()
                } label: {
                    Label(recorder.isRecording ? "停止录制" : "开始录制",
                          systemImage: recorder.isRecording ? "stop.circle.fill" : "record.circle")
                }
                .tint(recorder.isRecording ? .red : .accentColor)
                .keyboardShortcut("r", modifiers: [.command, .shift])

                Button {
                    recorder.play(loopCount: loopCount)
                } label: {
                    Label("播放", systemImage: "play.fill")
                }
                .disabled(recorder.isRecording || recorder.isPlaying || recorder.events.isEmpty)
                .keyboardShortcut("p", modifiers: [.command, .shift])

                Button {
                    recorder.stopPlayback()
                } label: {
                    Label("停止播放", systemImage: "stop.fill")
                }
                .disabled(!recorder.isPlaying)
            }

            Stepper("循环次数：\(loopCount)", value: $loopCount, in: 1...1000)
                .frame(maxWidth: 240)

            HStack(spacing: 20) {
                Label("操作：\(recorder.events.count)", systemImage: "list.number")
                Label("时长：\(recorder.duration, specifier: "%.1f") 秒", systemImage: "clock")
            }
            .font(.callout)
            .foregroundStyle(.secondary)

            HStack {
                Button("载入宏…") { recorder.loadMacro() }
                Button("保存宏…") { recorder.saveMacro() }
                    .disabled(recorder.events.isEmpty || recorder.isRecording)
            }

            Text(statusText)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)

            Text("录制前请关闭不必要的窗口。播放期间可随时点“停止播放”。")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .padding(28)
        .alert("操作失败", isPresented: Binding(
            get: { recorder.errorMessage != nil },
            set: { if !$0 { recorder.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { recorder.errorMessage = nil }
        } message: {
            Text(recorder.errorMessage ?? "")
        }
    }

    @State private var loopCount = 1

    private var statusText: String {
        if recorder.isRecording { return "正在录制键盘和鼠标操作…" }
        if recorder.isPlaying { return "正在播放宏…" }
        if recorder.events.isEmpty { return "先开始录制，再停止并播放；宏可以保存为 JSON 文件。" }
        return "已准备好播放或保存当前宏。"
    }
}
