// OMwhisper — диктовка по горячей клавише через tinyasr (локально, без интернета).
// Держишь клавишу (по умолчанию правый Ctrl) и говоришь, отпускаешь — текст вставляется в активное поле.
// Короткое нажатие — режим «без рук»: запись идёт до следующего нажатия. Esc — отмена.
// Звук живёт только в памяти: из микрофона в массив, оттуда через pipe в tinyasr. На диск не пишется.

import AppKit
import AVFoundation
import ApplicationServices
import ServiceManagement

// движок и модель лежат внутри OMwhisper.app (см. app/build.sh)
let tinyasrURL = Bundle.main.url(forAuxiliaryExecutable: "tinyasr")!
let modelsPath = Bundle.main.resourceURL!.appendingPathComponent("models").path
let tapThreshold: TimeInterval = 0.35      // короче — это «тап», включает режим без рук
let maxRecording: TimeInterval = 10 * 60   // страховка для режима без рук

// MARK: - Настройки

struct HotKey {
    let id: String
    let title: String
    let keyCode: UInt16
    let mask: UInt   // device-dependent бит из NSEvent.modifierFlags.rawValue
}

let hotKeys: [HotKey] = [
    HotKey(id: "rctrl", title: "Правый Ctrl", keyCode: 62, mask: 0x0000_2000),
    HotKey(id: "ropt", title: "Правый Option", keyCode: 61, mask: 0x0000_0040),
    HotKey(id: "rcmd", title: "Правый Cmd", keyCode: 54, mask: 0x0000_0010),
    HotKey(id: "fn", title: "Fn", keyCode: 63, mask: NSEvent.ModifierFlags.function.rawValue),
]

let languages: [(id: String, title: String)] = [
    ("ru", "Русский"), ("en", "English"), ("uk", "Українська"), ("auto", "Авто (в 3 раза медленнее)"),
]

enum Prefs {
    static var hotKeyId: String {
        get { UserDefaults.standard.string(forKey: "hotKey") ?? "rctrl" }
        set { UserDefaults.standard.set(newValue, forKey: "hotKey") }
    }
    static var lang: String {
        get { UserDefaults.standard.string(forKey: "lang") ?? "ru" }
        set { UserDefaults.standard.set(newValue, forKey: "lang") }
    }
    static var hotKey: HotKey { hotKeys.first { $0.id == hotKeyId } ?? hotKeys[0] }
    /// автозапуск уже включали один раз (дальше решает пункт меню «Запускать при входе»)
    static var loginItemSetUp: Bool {
        get { UserDefaults.standard.bool(forKey: "loginItemSetUp") }
        set { UserDefaults.standard.set(newValue, forKey: "loginItemSetUp") }
    }
}

// MARK: - Микрофон → 16 кГц моно

final class Recorder {
    private let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    private var samples: [Float] = []
    private let lock = NSLock()
    private(set) var running = false
    var onLevel: ((Float) -> Void)?

    func start() throws {
        lock.lock(); samples.removeAll(keepingCapacity: true); lock.unlock()
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.channelCount > 0, fmt.sampleRate > 0 else {
            throw NSError(domain: "OMwhisper", code: 1, userInfo: [NSLocalizedDescriptionKey: "Микрофон не найден"])
        }
        converter = AVAudioConverter(from: fmt, to: target)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in self?.process(buf) }
        engine.prepare()
        try engine.start()
        running = true
    }

    private func process(_ buf: AVAudioPCMBuffer) {
        guard let conv = converter else { return }
        let cap = AVAudioFrameCount(Double(buf.frameLength) * target.sampleRate / buf.format.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return }
        var fed = false
        var error: NSError?
        conv.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buf
        }
        guard error == nil, let ch = out.floatChannelData?[0], out.frameLength > 0 else { return }
        let p = UnsafeBufferPointer(start: ch, count: Int(out.frameLength))
        var sum: Float = 0
        for v in p { sum += v * v }
        let rms = (sum / Float(p.count)).squareRoot()
        lock.lock(); samples.append(contentsOf: p); lock.unlock()
        let db = 20 * log10(max(rms, 1e-7))
        let level = min(max((db + 55) / 40, 0), 1)
        DispatchQueue.main.async { self.onLevel?(level) }
    }

    func stop() -> [Float] {
        if running {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            running = false
        }
        lock.lock(); defer { lock.unlock() }
        let s = samples
        samples = []
        return s
    }
}

// MARK: - tinyasr

func transcribe(_ samples: [Float], lang: String, done: @escaping (Result<String, Error>) -> Void) {
    DispatchQueue.global(qos: .userInitiated).async {
        let p = Process()
        p.executableURL = tinyasrURL
        p.arguments = ["--models", modelsPath, "-l", lang, "-"]
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        do { try p.run() } catch {
            DispatchQueue.main.async { done(.failure(error)) }
            return
        }
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) } // f32le
        DispatchQueue.global(qos: .userInitiated).async {
            inPipe.fileHandleForWriting.write(data)
            try? inPipe.fileHandleForWriting.close()
        }
        let out = outPipe.fileHandleForReading.readDataToEndOfFile()
        let err = errPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        // tinypar делит длинный текст (>300 знаков) на абзацы пустой строкой: абзацы сохраняем,
        // переносы внутри абзаца склеиваем
        let text = String(decoding: out, as: UTF8.self)
            .components(separatedBy: "\n\n")
            .map { $0.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        DispatchQueue.main.async {
            if p.terminationStatus == 0 {
                done(.success(text))
            } else {
                let msg = String(decoding: err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                done(.failure(NSError(domain: "tinyasr", code: Int(p.terminationStatus), userInfo: [NSLocalizedDescriptionKey: msg])))
            }
        }
    }
}

// MARK: - Вставка в активное поле

func paste(_ text: String) {
    let pb = NSPasteboard.general
    let saved: [[NSPasteboard.PasteboardType: Data]] = pb.pasteboardItems?.map { item in
        var d: [NSPasteboard.PasteboardType: Data] = [:]
        for t in item.types { if let v = item.data(forType: t) { d[t] = v } }
        return d
    } ?? []
    pb.clearContents()
    let item = NSPasteboardItem()
    item.setString(text, forType: .string)
    item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType")) // менеджерам буфера: не запоминать
    pb.writeObjects([item])
    let mine = pb.changeCount

    let src = CGEventSource(stateID: .combinedSessionState)
    let v: CGKeyCode = 9 // V
    let down = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: true)
    let up = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: false)
    down?.flags = .maskCommand
    up?.flags = .maskCommand
    down?.post(tap: .cghidEventTap)
    up?.post(tap: .cghidEventTap)

    // вернуть то, что было в буфере обмена
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
        guard pb.changeCount == mine else { return }
        pb.clearContents()
        if !saved.isEmpty {
            pb.writeObjects(saved.map { dict in
                let it = NSPasteboardItem()
                for (t, v) in dict { it.setData(v, forType: t) }
                return it
            })
        }
    }
}

// MARK: - Плашка с волной голоса

enum OverlayMode: Equatable {
    case recording(handsFree: Bool)
    case transcribing
    case message(String)
}

final class WaveView: NSView {
    var levels = [Float](repeating: 0, count: 30)
    var mode: OverlayMode = .recording(handsFree: false)
    var phase: CGFloat = 0

    func push(_ level: Float) {
        // немного сглаживаем и даём «пикам» опадать плавно
        let prev = levels.last ?? 0
        let v = max(level, prev * 0.6)
        levels.removeFirst()
        levels.append(v)
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 1, dy: 1)
        let bg = NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2)
        NSColor(white: 0.07, alpha: 0.9).setFill()
        bg.fill()
        NSColor(white: 1, alpha: 0.14).setStroke()
        bg.lineWidth = 1
        bg.stroke()

        switch mode {
        case .recording(let handsFree):
            let pulse = 0.55 + 0.45 * abs(sin(phase))
            NSColor.systemRed.withAlphaComponent(pulse).setFill()
            NSBezierPath(ovalIn: NSRect(x: 16, y: bounds.midY - 5, width: 10, height: 10)).fill()
            let x0: CGFloat = 36
            let x1: CGFloat = bounds.width - (handsFree ? 40 : 18)
            let n = levels.count
            let step = (x1 - x0) / CGFloat(n)
            let w = max(2, step * 0.55)
            let maxH = bounds.height - 18
            for i in 0..<n {
                let l = CGFloat(levels[i])
                let h = max(3, l * maxH)
                let rect = NSRect(x: x0 + CGFloat(i) * step + (step - w) / 2, y: bounds.midY - h / 2, width: w, height: h)
                NSColor(white: 1, alpha: 0.45 + 0.55 * l).setFill()
                NSBezierPath(roundedRect: rect, xRadius: w / 2, yRadius: w / 2).fill()
            }
            if handsFree, let img = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold)) {
                let tinted = img.tinted(NSColor(white: 1, alpha: 0.75))
                tinted.draw(in: NSRect(x: bounds.width - 30, y: bounds.midY - 7, width: 12, height: 14))
            }
        case .transcribing:
            for i in 0..<3 {
                let a = 0.35 + 0.65 * max(0, sin(phase * 1.4 - CGFloat(i) * 0.7))
                NSColor(white: 1, alpha: a).setFill()
                let x = bounds.midX - 20 + CGFloat(i) * 16
                NSBezierPath(ovalIn: NSRect(x: x, y: bounds.midY - 4, width: 8, height: 8)).fill()
            }
        case .message(let text):
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: NSColor(white: 1, alpha: 0.9),
            ]
            let s = NSAttributedString(string: text, attributes: attrs)
            let size = s.size()
            s.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
        }
    }
}

extension NSImage {
    func tinted(_ color: NSColor) -> NSImage {
        let img = self.copy() as! NSImage
        img.lockFocus()
        color.set()
        NSRect(origin: .zero, size: img.size).fill(using: .sourceAtop)
        img.unlockFocus()
        return img
    }
}

final class Overlay {
    private let panel: NSPanel
    private let view = WaveView(frame: NSRect(x: 0, y: 0, width: 250, height: 46))
    private var timer: Timer?
    private var hideWork: DispatchWorkItem?

    init() {
        panel = NSPanel(contentRect: view.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = view
    }

    func show(_ mode: OverlayMode) {
        hideWork?.cancel()
        var wasRecording = false
        if case .recording = view.mode, panel.isVisible { wasRecording = true }
        if case .recording = mode, !wasRecording {
            view.levels = [Float](repeating: 0, count: view.levels.count)
        }
        view.mode = mode
        view.needsDisplay = true
        if !panel.isVisible {
            let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
            if let f = screen?.visibleFrame {
                panel.setFrameOrigin(NSPoint(x: f.midX - view.frame.width / 2, y: f.minY + 28))
            }
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.12; panel.animator().alphaValue = 1 }
        }
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.view.phase += 0.12
                self.view.needsDisplay = true
            }
        }
    }

    func level(_ l: Float) { view.push(l) }

    func flash(_ text: String, for seconds: TimeInterval = 1.4) {
        show(.message(text))
        hide(after: seconds)
    }

    func hide(after delay: TimeInterval = 0) {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.18; self.panel.animator().alphaValue = 0 }) {
                self.panel.orderOut(nil)
                self.timer?.invalidate()
                self.timer = nil
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}

// MARK: - Приложение

enum Phase { case idle, recording, transcribing }

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let recorder = Recorder()
    private let overlay = Overlay()
    private var monitors: [Any] = []
    private var phase: Phase = .idle
    private var keyDownAt = Date()
    private var keyHeld = false
    private var handsFree = false
    private var stopOnRelease = false
    private var otherKeyDuringHold = false
    private var trusted = false
    private var trustTimer: Timer?
    private var capTimer: Timer?

    func applicationDidFinishLaunching(_ n: Notification) {
        if NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").count > 1 {
            NSApp.terminate(nil)
            return
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        setIcon()
        enableLoginItemOnce()

        recorder.onLevel = { [weak self] l in
            guard let self, self.phase == .recording else { return }
            self.overlay.level(l)
        }

        AVCaptureDevice.requestAccess(for: .audio) { _ in }
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        trusted = AXIsProcessTrustedWithOptions(opts)
        installMonitors()
        // доступ могут выдать позже: пока его нет, проверяем раз в 2 с и переустанавливаем перехват клавиш
        trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = AXIsProcessTrusted()
            if now != self.trusted {
                self.trusted = now
                self.installMonitors()
                self.setIcon()
            }
        }
    }

    // MARK: клавиши

    private func installMonitors() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors = []
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] e in self?.flags(e) }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] e in self?.flags(e); return e }) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in self?.keyDown(e) }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in self?.keyDown(e); return e }) { monitors.append(m) }
    }

    private func flags(_ e: NSEvent) {
        let key = Prefs.hotKey
        guard e.keyCode == key.keyCode else {
            // другой модификатор нажат, пока держим клавишу диктовки, — это сочетание клавиш, а не диктовка
            if keyHeld, !handsFree, phase == .recording { otherKeyDuringHold = true }
            return
        }
        let down = e.modifierFlags.rawValue & key.mask != 0
        if down, !keyHeld {
            keyHeld = true
            hotKeyDown()
        } else if !down, keyHeld {
            keyHeld = false
            hotKeyUp()
        }
    }

    private func keyDown(_ e: NSEvent) {
        guard phase == .recording else { return }
        if e.keyCode == 53 { // Esc
            cancel()
            return
        }
        if keyHeld, !handsFree { otherKeyDuringHold = true }
    }

    private func hotKeyDown() {
        switch phase {
        case .idle:
            start()
        case .recording where handsFree:
            stopOnRelease = true
        default:
            break
        }
    }

    private func hotKeyUp() {
        guard phase == .recording else { return }
        if stopOnRelease { finish(); return }
        if otherKeyDuringHold { cancel(silent: true); return }
        if Date().timeIntervalSince(keyDownAt) < tapThreshold {
            handsFree = true
            overlay.show(.recording(handsFree: true))
            return
        }
        finish()
    }

    // MARK: запись

    private func start() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            overlay.flash("Нужен доступ к микрофону", for: 2.5)
            return
        }
        do { try recorder.start() } catch {
            overlay.flash(error.localizedDescription, for: 2.5)
            return
        }
        phase = .recording
        keyDownAt = Date()
        handsFree = false
        stopOnRelease = false
        otherKeyDuringHold = false
        overlay.show(.recording(handsFree: false))
        setIcon()
        capTimer = Timer.scheduledTimer(withTimeInterval: maxRecording, repeats: false) { [weak self] _ in self?.finish() }
    }

    private func reset() {
        capTimer?.invalidate()
        capTimer = nil
        handsFree = false
        stopOnRelease = false
        otherKeyDuringHold = false
    }

    private func cancel(silent: Bool = false) {
        _ = recorder.stop()
        reset()
        phase = .idle
        setIcon()
        if silent { overlay.hide() } else { overlay.flash("Отменено", for: 0.8) }
    }

    private func finish() {
        let samples = recorder.stop()
        reset()
        guard samples.count > 16000 / 3 else { // меньше ~0,3 с
            phase = .idle
            setIcon()
            overlay.hide()
            return
        }
        phase = .transcribing
        setIcon()
        overlay.show(.transcribing)
        transcribe(samples, lang: Prefs.lang) { [weak self] result in
            guard let self else { return }
            self.phase = .idle
            self.setIcon()
            switch result {
            case .success(let text) where !text.isEmpty:
                self.overlay.hide()
                paste(text)
            case .success:
                self.overlay.flash("Не расслышал")
            case .failure(let err):
                NSLog("OMwhisper: tinyasr failed: \(err.localizedDescription)")
                self.overlay.flash("Ошибка распознавания", for: 2.5)
            }
        }
    }

    // MARK: значок и меню

    private func setIcon() {
        guard let button = statusItem?.button else { return }
        let name: String
        var tint: NSColor? = nil
        switch phase {
        case .idle: name = trusted ? "waveform" : "exclamationmark.triangle"
        case .recording: name = "mic.fill"; tint = .systemRed
        case .transcribing: name = "ellipsis"
        }
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "OMwhisper")
        img?.isTemplate = true
        button.image = img
        button.contentTintColor = tint
        button.toolTip = "Диктовка: держи \(Prefs.hotKey.title)"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let name = NSMenuItem(title: "OMwhisper · локально, звук не сохраняется", action: nil, keyEquivalent: "")
        name.isEnabled = false
        menu.addItem(name)
        let head = NSMenuItem(title: "Держи \(Prefs.hotKey.title) и говори", action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        let hint = NSMenuItem(title: "Короткое нажатие: без рук · Esc: отмена", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(hint)

        if !trusted {
            menu.addItem(.separator())
            menu.addItem(item("⚠️ Включить в «Универсальном доступе»…", #selector(openAccessibility)))
        }
        if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            if trusted { menu.addItem(.separator()) }
            menu.addItem(item("⚠️ Разрешить микрофон…", #selector(openMicrophone)))
        }

        menu.addItem(.separator())
        let keys = NSMenuItem(title: "Клавиша", action: nil, keyEquivalent: "")
        let keysMenu = NSMenu()
        for k in hotKeys {
            let it = item(k.title, #selector(pickKey(_:)))
            it.representedObject = k.id
            it.state = k.id == Prefs.hotKeyId ? .on : .off
            keysMenu.addItem(it)
        }
        keys.submenu = keysMenu
        menu.addItem(keys)

        let langs = NSMenuItem(title: "Язык", action: nil, keyEquivalent: "")
        let langsMenu = NSMenu()
        for l in languages {
            let it = item(l.title, #selector(pickLang(_:)))
            it.representedObject = l.id
            it.state = l.id == Prefs.lang ? .on : .off
            langsMenu.addItem(it)
        }
        langs.submenu = langsMenu
        menu.addItem(langs)

        menu.addItem(.separator())
        let login = item("Запускать при входе", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(item("Выйти", #selector(quit), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
        it.target = self
        return it
    }

    @objc private func pickKey(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { Prefs.hotKeyId = id; keyHeld = false; setIcon() }
    }

    @objc private func pickLang(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { Prefs.lang = id }
    }

    @objc private func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func openMicrophone() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
    }

    /// Автозапуск при входе включён по умолчанию: при первом запуске приложение само добавляет себя
    /// в «Объекты входа». Если потом выключить его в меню, повторно не включается.
    private func enableLoginItemOnce() {
        guard !Prefs.loginItemSetUp else { return }
        do {
            if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
            Prefs.loginItemSetUp = true
        } catch {
            NSLog("OMwhisper: login item: \(error.localizedDescription)")
        }
    }

    @objc private func toggleLogin() {
        Prefs.loginItemSetUp = true
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch {
            NSLog("OMwhisper: login item: \(error.localizedDescription)")
            overlay.flash("Не получилось: \(error.localizedDescription)", for: 3)
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
