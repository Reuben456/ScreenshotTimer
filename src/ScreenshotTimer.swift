import SwiftUI
import AppKit
import ApplicationServices
import Carbon.HIToolbox

// MARK: - Global hotkey

enum HotKeyChoice: String, CaseIterable {
    case s, r, t

    var label: String {
        switch self {
        case .s: return "\u{2303}\u{2325}\u{2318}S"
        case .r: return "\u{2303}\u{2325}\u{2318}R"
        case .t: return "\u{2303}\u{2325}\u{2318}T"
        }
    }

    var keyCode: UInt32 {
        switch self {
        case .s: return UInt32(kVK_ANSI_S)
        case .r: return UInt32(kVK_ANSI_R)
        case .t: return UInt32(kVK_ANSI_T)
        }
    }

    var modifiers: UInt32 { UInt32(controlKey | optionKey | cmdKey) }
}

/// Carbon hotkeys work system-wide and, unlike an NSEvent global monitor,
/// need no Accessibility grant and swallow the keystroke.
final class HotKey {
    static let shared = HotKey()
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    var onFire: (() -> Void)?

    private init() {}

    /// Returns false when the combination is already claimed by something else.
    @discardableResult
    func install(_ choice: HotKeyChoice) -> Bool {
        unregister()

        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                     eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, _, _ -> OSStatus in
                DispatchQueue.main.async { HotKey.shared.onFire?() }
                return noErr
            }, 1, &spec, nil, &handler)
        }

        let id = EventHotKeyID(signature: OSType(0x53545F31), id: 1)
        let status = RegisterEventHotKey(choice.keyCode, choice.modifiers,
                                         id, GetApplicationEventTarget(), 0, &ref)
        return status == noErr && ref != nil
    }

    func unregister() {
        if let r = ref { UnregisterEventHotKey(r); ref = nil }
    }
}

// MARK: - Clicking

enum ClickType: String, CaseIterable {
    case left
    case right
    case double

    var label: String {
        switch self {
        case .left:   return "Left"
        case .right:  return "Right"
        case .double: return "Double"
        }
    }
}

// MARK: - Timing

enum TimingMode: String, CaseIterable {
    case fixed
    case random

    var label: String {
        switch self {
        case .fixed:  return "Fixed"
        case .random: return "Random"
        }
    }
}

// MARK: - Controller

final class CaptureController: ObservableObject {
    /// Bounds the random-range sliders can span.
    static let rangeFloor: Double = 1
    static let rangeCeiling: Double = 120

    @Published var isRunning = false
    @Published var timingMode: TimingMode = .fixed
    @Published var interval: Double = 5
    @Published var outputURL: URL
    @Published var format: String = "png"
    @Published var keepLimitEnabled = false
    @Published var keepLimit: Double = 200

    @Published var randomMin: Double = 1
    @Published var randomMax: Double = 15

    @Published var hotKeyEnabled = true
    @Published var hotKeyChoice: HotKeyChoice = .s
    @Published private(set) var hotKeyFailed = false

    @Published var clickEnabled = false
    @Published var clickX: Double = 0
    @Published var clickY: Double = 0
    @Published var clickType: ClickType = .left
    /// How far ahead of each screenshot the click fires, in seconds.
    @Published var clickLead: Double = 0.5
    @Published private(set) var pickCountdown = 0
    @Published var accessibilityMissing = false

    @Published private(set) var count = 0
    @Published private(set) var lastFile = ""
    @Published private(set) var secondsToNext: Double = 0
    @Published private(set) var currentGap: Double = 0
    @Published var permissionProblem = false

    private var captureTimer: Timer?
    private var clickTimer: Timer?
    private var pickTimer: Timer?
    private var tickTimer: Timer?
    private var nextFire: Date?
    private var activityToken: NSObjectProtocol?
    private let queue = DispatchQueue(label: "capture", qos: .userInitiated)

    private static let validFormats: Set<String> = ["png", "jpg", "tiff"]

    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return f
    }()

    // Namespaced so these never collide with anything in the global defaults domain.
    private enum Key {
        static let outputPath = "ST.outputPath"
        static let interval = "ST.interval"
        static let format = "ST.format"
        static let keepEnabled = "ST.keepLimitEnabled"
        static let keepLimit = "ST.keepLimit"
        static let timingMode = "ST.timingMode"
        static let clickEnabled = "ST.clickEnabled"
        static let clickX = "ST.clickX"
        static let clickY = "ST.clickY"
        static let clickType = "ST.clickType"
        static let clickLead = "ST.clickLead"
        static let randomMin = "ST.randomMin"
        static let randomMax = "ST.randomMax"
        static let hotKeyEnabled = "ST.hotKeyEnabled"
        static let hotKeyChoice = "ST.hotKeyChoice"
    }

    init() {
        let d = UserDefaults.standard

        if let p = d.string(forKey: Key.outputPath), !p.isEmpty {
            outputURL = URL(fileURLWithPath: p)
        } else {
            let pics = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser
            outputURL = pics.appendingPathComponent("ScreenshotTimer")
        }

        if d.object(forKey: Key.interval) != nil {
            interval = min(3600, max(1, d.double(forKey: Key.interval)))
        }
        // Only accept a stored format we actually offer; anything else falls back to png.
        if let f = d.string(forKey: Key.format), Self.validFormats.contains(f) {
            format = f
        }
        if let m = d.string(forKey: Key.timingMode), let mode = TimingMode(rawValue: m) {
            timingMode = mode
        }
        keepLimitEnabled = d.bool(forKey: Key.keepEnabled)
        if d.object(forKey: Key.keepLimit) != nil {
            keepLimit = min(2000, max(10, d.double(forKey: Key.keepLimit)))
        }

        clickEnabled = d.bool(forKey: Key.clickEnabled)
        clickX = d.double(forKey: Key.clickX)
        clickY = d.double(forKey: Key.clickY)
        if let t = d.string(forKey: Key.clickType), let ct = ClickType(rawValue: t) {
            clickType = ct
        }
        if d.object(forKey: Key.clickLead) != nil {
            clickLead = min(5, max(0.1, d.double(forKey: Key.clickLead)))
        }

        if d.object(forKey: Key.randomMin) != nil {
            randomMin = clampToRange(d.double(forKey: Key.randomMin))
        }
        if d.object(forKey: Key.randomMax) != nil {
            randomMax = clampToRange(d.double(forKey: Key.randomMax))
        }
        if randomMax < randomMin { randomMax = randomMin }

        if d.object(forKey: Key.hotKeyEnabled) != nil {
            hotKeyEnabled = d.bool(forKey: Key.hotKeyEnabled)
        }
        if let h = d.string(forKey: Key.hotKeyChoice), let c = HotKeyChoice(rawValue: h) {
            hotKeyChoice = c
        }
    }

    private func clampToRange(_ v: Double) -> Double {
        min(Self.rangeCeiling, max(Self.rangeFloor, v.rounded()))
    }

    /// Keep the two range sliders from crossing over each other.
    func normalizeRange(movedMin: Bool) {
        randomMin = clampToRange(randomMin)
        randomMax = clampToRange(randomMax)
        if randomMin > randomMax {
            if movedMin { randomMax = randomMin } else { randomMin = randomMax }
        }
    }

    // MARK: Hotkey

    func applyHotKey() {
        if hotKeyEnabled {
            HotKey.shared.onFire = { [weak self] in self?.toggle() }
            hotKeyFailed = !HotKey.shared.install(hotKeyChoice)
        } else {
            HotKey.shared.unregister()
            hotKeyFailed = false
        }
        saveSettings()
    }

    func saveSettings() {
        let d = UserDefaults.standard
        d.set(outputURL.path, forKey: Key.outputPath)
        d.set(interval, forKey: Key.interval)
        d.set(format, forKey: Key.format)
        d.set(timingMode.rawValue, forKey: Key.timingMode)
        d.set(keepLimitEnabled, forKey: Key.keepEnabled)
        d.set(keepLimit, forKey: Key.keepLimit)
        d.set(clickEnabled, forKey: Key.clickEnabled)
        d.set(clickX, forKey: Key.clickX)
        d.set(clickY, forKey: Key.clickY)
        d.set(clickType.rawValue, forKey: Key.clickType)
        d.set(clickLead, forKey: Key.clickLead)
        d.set(randomMin, forKey: Key.randomMin)
        d.set(randomMax, forKey: Key.randomMax)
        d.set(hotKeyEnabled, forKey: Key.hotKeyEnabled)
        d.set(hotKeyChoice.rawValue, forKey: Key.hotKeyChoice)
    }

    // MARK: Start / stop

    func start() {
        guard !isRunning else { return }
        do {
            try FileManager.default.createDirectory(at: outputURL, withIntermediateDirectories: true)
        } catch {
            permissionProblem = true
            return
        }
        saveSettings()
        isRunning = true
        permissionProblem = false

        // Without this macOS App Nap throttles our timers once the window is
        // in the background, which is precisely when the app is meant to work.
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated],
            reason: "Capturing screenshots on a timer")

        capture()            // one straight away so there is instant feedback
        scheduleNext()

        let tick = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self = self, let next = self.nextFire else { return }
            self.secondsToNext = max(0, next.timeIntervalSinceNow)
        }
        tick.tolerance = 0.05
        RunLoop.main.add(tick, forMode: .common)
        tickTimer = tick
    }

    func stop() {
        guard isRunning else { return }
        captureTimer?.invalidate(); captureTimer = nil
        clickTimer?.invalidate(); clickTimer = nil
        tickTimer?.invalidate(); tickTimer = nil
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
        nextFire = nil
        secondsToNext = 0
        currentGap = 0
        isRunning = false
    }

    func toggle() { isRunning ? stop() : start() }

    func resetCount() { count = 0; lastFile = "" }

    /// The gap before the next shot: the fixed interval, or a fresh draw from 1...15.
    private func nextInterval() -> Double {
        switch timingMode {
        case .fixed:
            return interval
        case .random:
            let lo = Int(randomMin.rounded())
            let hi = max(lo, Int(randomMax.rounded()))
            return Double(Int.random(in: lo...hi))
        }
    }

    /// One-shot timer that re-arms itself, so a fresh random gap can be drawn each
    /// time and capture time never accumulates into the schedule.
    private func scheduleNext() {
        let gap = nextInterval()
        currentGap = gap
        nextFire = Date().addingTimeInterval(gap)

        // Fire the click `clickLead` seconds before the shot, so the UI has
        // time to react before it is captured. If the gap is shorter than the
        // lead, click straight away and let the full gap be the settle time.
        if clickEnabled {
            let delay = max(0, gap - clickLead)
            let ct = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
                guard let self = self, self.isRunning else { return }
                self.performClick()
            }
            ct.tolerance = 0.02
            RunLoop.main.add(ct, forMode: .common)
            clickTimer = ct
        }

        let t = Timer(timeInterval: gap, repeats: false) { [weak self] _ in
            guard let self = self, self.isRunning else { return }
            self.capture()
            self.scheduleNext()
        }
        t.tolerance = 0.05
        RunLoop.main.add(t, forMode: .common)
        captureTimer = t
    }

    // MARK: Clicking

    /// Cocoa reports the cursor from the bottom-left; CGEvent wants top-left.
    static func currentCursorCG() -> CGPoint {
        let cocoa = NSEvent.mouseLocation
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        return CGPoint(x: cocoa.x, y: mainHeight - cocoa.y)
    }

    /// Counts down, then records wherever the cursor is sitting.
    func pickPosition() {
        guard pickCountdown == 0 else { return }
        pickCountdown = 3
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
            guard let self = self else { timer.invalidate(); return }
            self.pickCountdown -= 1
            if self.pickCountdown <= 0 {
                timer.invalidate()
                let p = Self.currentCursorCG()
                self.clickX = p.x.rounded()
                self.clickY = p.y.rounded()
                self.saveSettings()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        pickTimer = t
    }

    var hasAccessibility: Bool { AXIsProcessTrusted() }

    /// Ask macOS to show the Accessibility prompt for this app.
    func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func performClick() {
        guard AXIsProcessTrusted() else {
            DispatchQueue.main.async { self.accessibilityMissing = true }
            return
        }
        DispatchQueue.main.async { self.accessibilityMissing = false }

        let pt = CGPoint(x: clickX, y: clickY)
        let src = CGEventSource(stateID: .hidSystemState)
        let isRight = (clickType == .right)
        let downType: CGEventType = isRight ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = isRight ? .rightMouseUp : .leftMouseUp
        let button: CGMouseButton = isRight ? .right : .left

        // Move first so the app under the cursor sees a normal approach.
        CGEvent(mouseEventSource: src, mouseType: .mouseMoved,
                mouseCursorPosition: pt, mouseButton: .left)?
            .post(tap: .cghidEventTap)

        let clicks = (clickType == .double) ? 2 : 1
        for i in 1...clicks {
            if let down = CGEvent(mouseEventSource: src, mouseType: downType,
                                  mouseCursorPosition: pt, mouseButton: button) {
                down.setIntegerValueField(.mouseEventClickState, value: Int64(i))
                down.post(tap: .cghidEventTap)
            }
            if let up = CGEvent(mouseEventSource: src, mouseType: upType,
                                mouseCursorPosition: pt, mouseButton: button) {
                up.setIntegerValueField(.mouseEventClickState, value: Int64(i))
                up.post(tap: .cghidEventTap)
            }
        }
    }

    // MARK: Capture

    private func capture() {
        let stamp = Self.stampFormatter.string(from: Date())
        let displays = max(1, NSScreen.screens.count)
        let ext = format

        var targets: [URL] = []
        if displays > 1 {
            for i in 1...displays {
                targets.append(outputURL.appendingPathComponent("shot-\(stamp)-display\(i).\(ext)"))
            }
        } else {
            targets.append(outputURL.appendingPathComponent("shot-\(stamp).\(ext)"))
        }

        let dir = outputURL
        let limit = keepLimitEnabled ? Int(keepLimit) : 0

        queue.async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-t", ext] + targets.map { $0.path }
            p.standardError = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice

            var ok = false
            do {
                try p.run()
                p.waitUntilExit()
                // screencapture can exit 0 while writing nothing when Screen
                // Recording permission is missing, so confirm the file landed.
                ok = p.terminationStatus == 0
                    && FileManager.default.fileExists(atPath: targets[0].path)
            } catch {
                ok = false
            }

            if ok, limit > 0 { Self.prune(dir: dir, ext: ext, keep: limit) }

            DispatchQueue.main.async {
                guard let self = self else { return }
                if ok {
                    self.count += 1
                    self.lastFile = targets[0].lastPathComponent
                    self.permissionProblem = false
                } else {
                    self.permissionProblem = true
                }
            }
        }
    }

    /// Keep only the `keep` newest shots in the folder.
    private static func prune(dir: URL, ext: String, keep: Int) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let shots = items.filter {
            $0.lastPathComponent.hasPrefix("shot-") && $0.pathExtension == ext
        }
        guard shots.count > keep else { return }

        let sorted = shots.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b                       // newest first
        }
        for url in sorted.dropFirst(keep) { try? fm.removeItem(at: url) }
    }

    // MARK: Helpers for the UI

    /// Average seconds between shots — the midpoint of the range in random mode.
    var averageGap: Double {
        switch timingMode {
        case .fixed:  return interval
        case .random: return (randomMin + randomMax) / 2.0
        }
    }

    /// Rough disk cost per hour at the current settings.
    var estimatedGBPerHour: Double {
        let perShotMB = (format == "png") ? 1.5 : (format == "tiff" ? 12.0 : 0.85)
        let shotsPerHour = 3600.0 / max(averageGap, 1)
        return perShotMB * shotsPerHour * Double(max(1, NSScreen.screens.count)) / 1000.0
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Where should screenshots be saved?"
        panel.directoryURL = outputURL
        if panel.runModal() == .OK, let url = panel.url {
            outputURL = url
            saveSettings()
        }
    }

    func revealFolder() {
        try? FileManager.default.createDirectory(at: outputURL, withIntermediateDirectories: true)
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: outputURL.path)
    }

    func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - View

struct ContentView: View {
    @ObservedObject var c: CaptureController

    private let intervalPresets: [Double] = [1, 2, 5, 10, 30, 60]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    shortcutSection
                    Divider()
                    VStack(alignment: .leading, spacing: 18) {
                        timingSection
                        clickSection
                        folderSection
                        formatSection
                        retentionSection
                    }
                    .disabled(c.isRunning)
                    .opacity(c.isRunning ? 0.55 : 1)
                }
                .padding(20)
            }

            if c.permissionProblem { permissionBanner }
            if c.accessibilityMissing { accessibilityBanner }

            Divider()
            footer
        }
        .frame(width: 430, height: 700)
    }

    // Status + big button

    private var header: some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                Circle()
                    .fill(c.isRunning ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 9, height: 9)
                Text(c.isRunning ? "Recording" : "Idle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(c.isRunning ? .primary : .secondary)
                Spacer()
                Text("\(c.count) captured")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundColor(.secondary)
            }

            Button(action: { c.toggle() }) {
                Text(c.isRunning ? "Stop" : "Start")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
            }
            .buttonStyle(.borderedProminent)
            .tint(c.isRunning ? .red : .accentColor)
            .keyboardShortcut(.defaultAction)

            HStack {
                if c.isRunning {
                    Text(String(format: "Next in %.1fs", c.secondsToNext))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundColor(.secondary)
                    if c.timingMode == .random {
                        Text("· this gap \(Int(c.currentGap))s")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                } else {
                    Text(c.hotKeyEnabled
                         ? "Settings unlock when stopped · \(c.hotKeyChoice.label) toggles"
                         : "Settings unlock when stopped")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                Spacer()
                if !c.lastFile.isEmpty {
                    Text(c.lastFile)
                        .font(.system(size: 11).monospaced())
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            .frame(height: 14)
        }
        .padding(20)
    }

    // Timing: fixed interval or random gaps

    private var timingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Timing")

            Picker("", selection: $c.timingMode) {
                Text("Fixed interval").tag(TimingMode.fixed)
                Text("Random timing").tag(TimingMode.random)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if c.timingMode == .fixed {
                HStack(spacing: 10) {
                    Slider(value: $c.interval, in: 1...120, step: 1)
                    Text("\(Int(c.interval))s")
                        .font(.system(size: 13, weight: .medium).monospacedDigit())
                        .frame(width: 42, alignment: .trailing)
                    Stepper("", value: $c.interval, in: 1...3600, step: 1).labelsHidden()
                }
                HStack(spacing: 6) {
                    ForEach(intervalPresets, id: \.self) { v in
                        Button("\(Int(v))s") { c.interval = v }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .tint(c.interval == v ? .accentColor : nil)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text("Min").font(.system(size: 11)).foregroundColor(.secondary)
                            .frame(width: 28, alignment: .leading)
                        Slider(value: $c.randomMin,
                               in: CaptureController.rangeFloor...CaptureController.rangeCeiling,
                               step: 1) { editing in
                            if !editing { c.normalizeRange(movedMin: true) }
                        }
                        Text("\(Int(c.randomMin))s")
                            .font(.system(size: 12).monospacedDigit())
                            .frame(width: 40, alignment: .trailing)
                    }
                    HStack(spacing: 10) {
                        Text("Max").font(.system(size: 11)).foregroundColor(.secondary)
                            .frame(width: 28, alignment: .leading)
                        Slider(value: $c.randomMax,
                               in: CaptureController.rangeFloor...CaptureController.rangeCeiling,
                               step: 1) { editing in
                            if !editing { c.normalizeRange(movedMin: false) }
                        }
                        Text("\(Int(c.randomMax))s")
                            .font(.system(size: 12).monospacedDigit())
                            .frame(width: 40, alignment: .trailing)
                    }
                    HStack(spacing: 6) {
                        Image(systemName: "dice").foregroundColor(.secondary)
                        Text("Each gap is drawn from \(Int(c.randomMin))–\(Int(c.randomMax))s, averaging \(String(format: "%.1f", c.averageGap))s.")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                }
            }

            Text(String(format: "About %.1f GB per hour at this setting", c.estimatedGBPerHour))
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
    }

    // Global start/stop shortcut

    private var shortcutSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Shortcut")
            Toggle(isOn: $c.hotKeyEnabled) {
                Text("Start / stop from anywhere").font(.system(size: 12))
            }
            .toggleStyle(.checkbox)
            .onChange(of: c.hotKeyEnabled) { _ in c.applyHotKey() }

            Picker("", selection: $c.hotKeyChoice) {
                ForEach(HotKeyChoice.allCases, id: \.self) { k in
                    Text(k.label).tag(k)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 230)
            .disabled(!c.hotKeyEnabled)
            .onChange(of: c.hotKeyChoice) { _ in c.applyHotKey() }
            if c.hotKeyFailed {
                Text("That combination is already taken by another app — pick a different one.")
                    .font(.system(size: 11))
                    .foregroundColor(.orange)
            } else {
                Text("Works while other apps are in front, including while recording.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
        }
    }

    // Auto-click, fired a set time before each shot

    private var clickSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Click")

            Toggle(isOn: $c.clickEnabled) {
                Text("Click before each screenshot").font(.system(size: 12))
            }
            .toggleStyle(.checkbox)
            .onChange(of: c.clickEnabled) { on in
                // Surface the system Accessibility prompt as soon as clicking is
                // switched on, rather than silently failing at the first click.
                if on && !c.hasAccessibility {
                    c.requestAccessibility()
                    c.accessibilityMissing = true
                } else if !on {
                    c.accessibilityMissing = false
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("X").font(.system(size: 11)).foregroundColor(.secondary)
                    TextField("", value: $c.clickX, formatter: Self.intFormatter)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 70)
                    Text("Y").font(.system(size: 11)).foregroundColor(.secondary)
                    TextField("", value: $c.clickY, formatter: Self.intFormatter)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 70)

                    if c.pickCountdown > 0 {
                        Text("Move the cursor… \(c.pickCountdown)")
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundColor(.accentColor)
                    } else {
                        Button("Pick position") { c.pickPosition() }
                            .controlSize(.small)
                    }
                }

                HStack(spacing: 10) {
                    Picker("", selection: $c.clickType) {
                        ForEach(ClickType.allCases, id: \.self) { t in
                            Text(t.label).tag(t)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 190)
                }

                HStack(spacing: 10) {
                    Slider(value: $c.clickLead, in: 0.1...5.0, step: 0.1)
                    Text(String(format: "%.1fs", c.clickLead))
                        .font(.system(size: 12).monospacedDigit())
                        .frame(width: 40, alignment: .trailing)
                }
                Text("Clicks \(String(format: "%.1f", c.clickLead))s before each shot, so the screen can settle.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)

                Text("While running this moves your cursor and clicks on its own.")
                    .font(.system(size: 11))
                    .foregroundColor(.orange.opacity(0.9))
            }
            .disabled(!c.clickEnabled)
            .opacity(c.clickEnabled ? 1 : 0.45)
        }
    }

    private static let intFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .none
        f.maximumFractionDigits = 0
        return f
    }()

    // Folder

    private var folderSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Save to")
            HStack(spacing: 8) {
                Text(c.outputURL.path)
                    .font(.system(size: 11).monospaced())
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.secondary.opacity(0.12)))
                Button("Choose…") { c.chooseFolder() }
                    .controlSize(.small)
            }
        }
    }

    // Format

    private var formatSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Format")
            Picker("", selection: $c.format) {
                Text("PNG").tag("png")
                Text("JPEG").tag("jpg")
                Text("TIFF").tag("tiff")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    // Retention

    private var retentionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $c.keepLimitEnabled) {
                Text("Keep only the newest").font(.system(size: 12))
            }
            .toggleStyle(.checkbox)

            HStack(spacing: 10) {
                Slider(value: $c.keepLimit, in: 10...2000, step: 10)
                Text("\(Int(c.keepLimit))")
                    .font(.system(size: 12).monospacedDigit())
                    .frame(width: 46, alignment: .trailing)
            }
            .disabled(!c.keepLimitEnabled)
            .opacity(c.keepLimitEnabled ? 1 : 0.45)
        }
    }

    private var permissionBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Screen Recording permission needed")
                    .font(.system(size: 12, weight: .semibold))
                Text("Enable Screenshot Timer, then quit and reopen the app.")
                    .font(.system(size: 11)).foregroundColor(.secondary)
            }
            Spacer()
            Button("Open") { c.openScreenRecordingSettings() }
                .controlSize(.small)
        }
        .padding(12)
        .background(Color.orange.opacity(0.12))
    }

    private var accessibilityBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "hand.tap.fill").foregroundColor(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Accessibility permission needed to click")
                    .font(.system(size: 12, weight: .semibold))
                Text("Enable Screenshot Timer under Privacy & Security > Accessibility.")
                    .font(.system(size: 11)).foregroundColor(.secondary)
            }
            Spacer()
            Button("Open") { c.openAccessibilitySettings() }
                .controlSize(.small)
        }
        .padding(12)
        .background(Color.orange.opacity(0.12))
    }

    private var footer: some View {
        HStack {
            Button("Reveal in Finder") { c.revealFolder() }
                .buttonStyle(.link)
            Spacer()
            Button("Reset count") { c.resetCount() }
                .buttonStyle(.link)
                .disabled(c.count == 0)
        }
        .font(.system(size: 11))
        .padding(.horizontal, 20).padding(.vertical, 10)
    }

    private func sectionLabel(_ s: String) -> some View {
        Text(s.uppercased())
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(.secondary)
            .tracking(0.6)
    }
}

// MARK: - App

@main
struct ScreenshotTimerApp: App {
    @StateObject private var controller = CaptureController()

    var body: some Scene {
        Window("Screenshot Timer", id: "main") {
            ContentView(c: controller)
                .onAppear { controller.applyHotKey() }
                .onDisappear { controller.stop() }
        }
        .windowResizability(.contentSize)
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}
