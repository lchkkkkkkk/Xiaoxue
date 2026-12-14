import AppKit
import AVFoundation
import CoreServices
import Darwin
import ImageIO
import QuartzCore
import UserNotifications

let petSupportDirectory = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Codex Video Pet", isDirectory: true)

final class PetView: NSView {
    var settingsMenu: (() -> NSMenu)?
    var movePet: ((NSPoint, NSPoint) -> Void)?
    var finishedDragging: (() -> Void)?
    var openCodex: (() -> Void)?
    var openVoiceChat: (() -> Void)?
    private var dragOffset: NSPoint?
    private var didDrag = false
    private var clickTimer: Timer?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        dragOffset = event.locationInWindow
        didDrag = false
        if event.clickCount > 1 {
            cancelPendingClick()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let dragOffset else { return }
        let location = event.locationInWindow
        guard didDrag || hypot(location.x - dragOffset.x, location.y - dragOffset.y) >= 3 else { return }
        didDrag = true
        cancelPendingClick()
        let pointer = window.convertPoint(toScreen: location)
        let origin = NSPoint(x: pointer.x - dragOffset.x, y: pointer.y - dragOffset.y)
        movePet?(origin, pointer)
    }

    override func mouseUp(with event: NSEvent) {
        defer { dragOffset = nil }
        guard dragOffset != nil else { return }
        if didDrag {
            finishedDragging?()
            return
        }
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        cancelPendingClick()
        if event.clickCount >= 2 {
            openVoiceChat?()
        } else {
            clickTimer = Timer.scheduledTimer(withTimeInterval: NSEvent.doubleClickInterval, repeats: false) {
                [weak self] _ in
                self?.openCodex?()
            }
        }
    }

    private func cancelPendingClick() {
        clickTimer?.invalidate()
        clickTimer = nil
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = settingsMenu?() else {
            super.rightMouseDown(with: event)
            return
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
}

private final class PetVolumeControl: NSView {
    private let valueLabel = NSTextField(labelWithString: "")
    private let slider = NSSlider(value: 0, minValue: 0, maxValue: 100, target: nil, action: nil)
    var didChange: ((Int) -> Void)?

    init(percent: Int) {
        super.init(frame: NSRect(x: 0, y: 0, width: 212, height: 52))
        let label = NSTextField(labelWithString: "手动音量")
        label.frame = NSRect(x: 15, y: 29, width: 104, height: 17)
        addSubview(label)

        valueLabel.alignment = .right
        valueLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        valueLabel.frame = NSRect(x: 142, y: 29, width: 55, height: 17)
        valueLabel.autoresizingMask = [.minXMargin]
        addSubview(valueLabel)

        slider.frame = NSRect(x: 14, y: 4, width: 184, height: 20)
        slider.autoresizingMask = [.width]
        slider.target = self
        slider.action = #selector(sliderChanged(_:))
        slider.isContinuous = true
        slider.setAccessibilityLabel("小雪音量")
        addSubview(slider)
        update(percent: percent)
    }

    required init?(coder: NSCoder) { nil }

    func update(percent: Int) {
        slider.doubleValue = Double(percent)
        valueLabel.stringValue = "\(percent)%"
    }

    @objc private func sliderChanged(_ sender: NSSlider) {
        didChange?(Int(sender.doubleValue.rounded()))
    }
}

private final class PetPanel: NSPanel {
    var allowsVerticalEdgePlacement = false

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        if allowsVerticalEdgePlacement {
            return frameRect
        }
        return super.constrainFrameRect(frameRect, to: screen)
    }
}

private enum ScreenEdge: String, CaseIterable, Codable {
    case left, right, bottom, top

    var isHorizontal: Bool { self == .top || self == .bottom }
}

private struct DockPosition: Codable {
    let edge: ScreenEdge
    let fraction: CGFloat
}

private struct TurnTranscript: Decodable {
    let path: String
    let offset: UInt64
}

private enum TaskPortrait: String, CaseIterable {
    case waiting, failed
}

private enum PetAppearance: String, CaseIterable {
    case xiaoxue, tingting

    var bubbleTheme: PetBubbleTheme { self == .tingting ? .paper : .crystal }

    func panelSize(for frame: CGImage) -> NSSize {
        let longestSide: CGFloat = self == .tingting ? 84 : 80
        let scale = longestSide / CGFloat(max(frame.width, frame.height))
        return NSSize(width: CGFloat(frame.width) * scale, height: CGFloat(frame.height) * scale)
    }

    var title: String {
        switch self {
        case .xiaoxue: return "小雪"
        case .tingting: return "婷婷"
        }
    }

    func imageURL(named name: String) -> URL? {
        Bundle.main.url(forResource: name, withExtension: "png",
                        subdirectory: self == .tingting ? "Tingting" : nil)
    }
}

@MainActor
private final class LiveApprovalStream {
    struct Status: Decodable {
        var monitored: Set<String> = []
        var waiting: Set<String> = []
        var requests: [String: [String]]?
    }

    private var status = Status()
    private var process: Process?
    private var input: Pipe?
    private var output: Pipe?
    private var buffer = Data()
    private var generation = UUID()
    private var retryAt = Date.distantPast
    private var lastUpdate: TimeInterval?

    var healthSummary: String {
        if process?.isRunning == true {
            let connection = status.monitored.isEmpty ? "等待会话接入" : "\(status.monitored.count) 个会话已接入"
            return "监控运行中 · " + connection + "\n最近收到状态 " + remoteCheckTime(lastUpdate)
        }
        return "当前未运行 · 有活跃任务时启动" + "\n最近收到状态 " + remoteCheckTime(lastUpdate)
    }

    func watch(active: Bool) -> Status {
        guard active else {
            if process != nil { stop() }
            return status
        }
        if process?.isRunning != true {
            if process != nil { stop() }
            if Date() >= retryAt { start() }
        }
        return status
    }

    private func start() {
        retryAt = Date().addingTimeInterval(5)
        let script = petSupportDirectory.appendingPathComponent("approval-stream.py")
        guard FileManager.default.isReadableFile(atPath: script.path) else { return }
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        let generation = generation
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        output.fileHandleForReading.readabilityHandler = { [weak self] reader in
            let data = reader.availableData
            DispatchQueue.main.async {
                self?.receive(data, generation: generation)
            }
        }
        do {
            try process.run()
            self.process = process
            self.input = input
            self.output = output
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
        }
    }

    private func stop() {
        generation = UUID()
        output?.fileHandleForReading.readabilityHandler = nil
        try? input?.fileHandleForWriting.close()
        input = nil
        output = nil
        process = nil
        status = Status()
        buffer.removeAll(keepingCapacity: true)
    }

    private func receive(_ data: Data, generation: UUID) {
        guard self.generation == generation else { return }
        guard !data.isEmpty else {
            stop()
            return
        }
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 10) {
            if let status = try? JSONDecoder().decode(Status.self, from: buffer[..<newline]) {
                self.status = status
                lastUpdate = Date().timeIntervalSince1970
            }
            buffer.removeSubrange(...newline)
        }
    }
}

@MainActor
private final class DesktopApprovals {
    private let logs = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/com.openai.codex")
    private let directoryDate: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "yyyy/MM/dd"
        return format
    }()
    private let eventDate: ISO8601DateFormatter = {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return format
    }()
    private let readLimit: UInt64 = 256 * 1024
    private var offsets: [URL: UInt64] = [:]
    private var requests: [String: (thread: String, date: Date)] = [:]
    private var resolvedAt: [String: Date] = [:]
    private var knownActive = Set<String>()
    private var processID: pid_t?
    private var nextRead = Date.distantPast
    private(set) var desktopRunning = false

    func waitingSessions(active: Set<String>, now: Date = Date()) -> Set<String> {
        if now >= nextRead {
            nextRead = now.addingTimeInterval(1)
            let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex")
                .first?.processIdentifier
            desktopRunning = pid != nil
            if pid != processID {
                processID = pid
                offsets.removeAll()
                requests.removeAll()
                resolvedAt.removeAll()
                knownActive.removeAll()
            }
            if let pid { readLogs(pid: pid, now: now) }
        }
        let ended = knownActive.subtracting(active)
        requests = requests.filter { _, request in
            !ended.contains(request.thread) &&
                (active.contains(request.thread) || now.timeIntervalSince(request.date) < 300)
        }
        knownActive = active
        return Set(requests.values.map(\.thread))
    }

    func resolved(session: String, since pausedAt: TimeInterval?) -> Bool {
        guard let date = resolvedAt[session], let pausedAt else { return false }
        return date.timeIntervalSince1970 >= pausedAt && !requests.values.contains { $0.thread == session }
    }

    private func readLogs(pid: pid_t, now: Date) {
        let directories = Set([now, now.addingTimeInterval(-86400)].map { logs.appendingPathComponent(directoryDate.string(from: $0)) })
        let files = directories.flatMap {
            (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? []
        }.filter { $0.lastPathComponent.hasPrefix("codex-desktop-") && $0.lastPathComponent.contains("-\(pid)-t") && $0.pathExtension == "log" }
        let lines = files.flatMap { readLines($0) }.sorted()
        for line in lines { record(line, now: now) }
        let retained = Set(files)
        offsets = offsets.filter { retained.contains($0.key) }
    }

    private func readLines(_ file: URL) -> [Substring] {
        guard let reader = try? FileHandle(forReadingFrom: file) else { return [] }
        defer { try? reader.close() }
        do {
            let end = try reader.seekToEnd()
            let floor = end > readLimit ? end - readLimit : 0
            let offset = max(floor, min(offsets[file] ?? floor, end))
            guard offset < end else { return [] }
            try reader.seek(toOffset: offset)
            guard let data = try reader.read(upToCount: Int(readLimit)),
                  let lastLine = data.lastIndex(of: 10) else { return [] }
            offsets[file] = offset + UInt64(lastLine + 1)
            return String(decoding: data[..<lastLine], as: UTF8.self).split(separator: "\n").filter {
                $0.contains("[desktop-notifications] received approval ") ||
                    $0.contains("[desktop-notifications] suppressed approval ") ||
                    ($0.contains("Sending server response id=") &&
                        ($0.contains("/requestApproval") || $0.contains("method=mcpServer/elicitation/request")))
            }
        } catch {
            return []
        }
    }

    private func field(_ prefix: String, in line: Substring) -> String? {
        guard let range = line.range(of: " " + prefix + "=") else { return nil }
        return line[range.upperBound...].split(separator: " ").first.map(String.init)
    }

    private func record(_ line: Substring, now: Date) {
        guard let stamp = line.split(separator: " ", maxSplits: 1).first,
              let date = eventDate.date(from: String(stamp)) else { return }
        if line.contains("[desktop-notifications] received approval ") ||
            line.contains("[desktop-notifications] suppressed approval "),
           let thread = field("conversationId", in: line), UUID(uuidString: thread) != nil,
           let id = field("requestId", in: line), date >= now.addingTimeInterval(-300) {
            requests[id] = (thread, date)
        } else if let id = field("id", in: line), let request = requests.removeValue(forKey: id) {
            resolvedAt[request.thread] = date
        }
    }
}

private struct CompletionReceipt: Decodable {
    let sequence: Int
    let stoppedAt: TimeInterval
    let session: String?
    let transcript: TurnTranscript
}

private enum TurnOutcome {
    case completed, failed, interrupted
}

private struct Activity: Decodable {
    let activeTurns: [String: Set<String>]
    let completedTurns: Int
    let transcripts: [String: TurnTranscript]?
    let latestSession: String?
    let waitingTurns: [String: Set<String>]?
    let timers: [String: PetTimerClock]?
    let completionReceipts: [String: CompletionReceipt]?
    let hookEvents: [String: TimeInterval]?
}

private struct TranscriptEvent: Decodable {
    struct Payload: Decodable {
        let type: String
        let turnID: String?
        let failed: Bool
        let completedAt: Double?

        enum CodingKeys: String, CodingKey {
            case type, error
            case turnID = "turn_id"
            case completedAt = "completed_at"
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            type = try fields.decode(String.self, forKey: .type)
            turnID = try fields.decodeIfPresent(String.self, forKey: .turnID)
            completedAt = try? fields.decode(Double.self, forKey: .completedAt)
            failed = fields.contains(.error) && (try? fields.decodeNil(forKey: .error)) == false
        }
    }

    let type: String
    let payload: Payload
}

private struct Clip {
    let firstFrame: CGImage
    let animation: CAKeyframeAnimation
}

private struct PetVisuals {
    let work: Clip
    let idle: CGImage
    let completion: Clip?
    let peeks: [ScreenEdge: CGImage]
    let portraits: [TaskPortrait: CGImage]
    let listening: CGImage?
}

@MainActor
private final class PetNotifications: NSObject, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()
    private let defaults = UserDefaults.standard
    private let preference = "macOSNotificationsEnabled"
    private let deliveryHistory = "macOSNotificationHistory"
    private lazy var recentDeliveries = defaults.stringArray(forKey: deliveryHistory) ?? []
    private lazy var delivered = Set(recentDeliveries)
    private var pending = Set<String>()
    private var retryAfter = Date.distantPast
    private var requesting = false
    private(set) var settings: UNNotificationSettings?
    var onOpen: ((String?, String?, Bool) -> Void)?
    var theme: PetBubbleTheme = .crystal

    var enabled: Bool { defaults.object(forKey: preference) as? Bool ?? true }
    var canSendTest: Bool { authorized || settings?.authorizationStatus == .notDetermined }
    private var authorized: Bool {
        guard let settings else { return false }
        return [.authorized, .provisional].contains(settings.authorizationStatus)
    }

    var healthSummary: String {
        guard enabled else { return "已关闭" }
        guard let settings else { return "正在读取系统设置" }
        switch settings.authorizationStatus {
        case .notDetermined: return "等待 macOS 授权"
        case .denied: return "系统已禁用 · 可在系统设置的通知中开启小雪"
        case .authorized, .provisional:
            let lock = settings.lockScreenSetting == .enabled ? "锁屏显示已开启" : "锁屏显示未开启"
            let alert = settings.alertSetting == .enabled ? "横幅已开启" : "横幅未开启"
            return "已启用 · " + lock + " · " + alert
        default: return "macOS 通知状态未知"
        }
    }

    func start() {
        center.delegate = self
        refreshSettings(request: enabled)
    }

    func toggle() {
        defaults.set(!enabled, forKey: preference)
        refreshSettings(request: enabled)
    }

    func refreshSettings(request: Bool = false, completion: (() -> Void)? = nil) {
        Task { [weak self] in
            guard let self else { return }
            settings = await center.notificationSettings()
            if request, settings?.authorizationStatus == .notDetermined, !requesting {
                requesting = true
                _ = try? await center.requestAuthorization(options: [.alert])
                requesting = false
                settings = await center.notificationSettings()
            }
            completion?()
        }
    }

    func publish(id: String, title: String, session: String? = nil, remoteJob: String? = nil,
                 test: Bool = false) {
        guard enabled, authorized, (test || Date() >= retryAfter),
              !delivered.contains(id), pending.insert(id).inserted else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = test ? "点击返回提醒自检" : "点击\(theme.characterName)通知查看任务"
        if let session { content.userInfo["session"] = session }
        if let remoteJob { content.userInfo["remoteJob"] = remoteJob }
        if test { content.userInfo["test"] = true }
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        Task { [weak self] in
            guard let self else { return }
            defer { pending.remove(id) }
            do {
                try await center.add(request)
                if !test {
                    delivered.insert(id)
                    recentDeliveries = Array((recentDeliveries + [id]).suffix(128))
                    defaults.set(recentDeliveries, forKey: deliveryHistory)
                }
            } catch {
                retryAfter = Date().addingTimeInterval(60)
                refreshSettings()
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                             willPresent notification: UNNotification,
                                             withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                             didReceive response: UNNotificationResponse,
                                             withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let session = info["session"] as? String
        let job = info["remoteJob"] as? String
        let test = info["test"] as? Bool ?? false
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            Task { @MainActor [weak self] in self?.onOpen?(session, job, test) }
        }
        completionHandler()
    }
}

@MainActor
final class VideoPet: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let app = NSApplication.shared
    private(set) var manuallyOpened = !CommandLine.arguments.contains("--automatic")
    private var applicationSettingsMenu: NSMenu?
    private let animationLayer = CALayer()
    private let peekLayer = CALayer()
    private var openingVoiceChat = false
    private let remoteJobs = RemoteJobs()
    private let timerBar = PetTimerBar()
    private let notifications = PetNotifications()
    private var notificationObserver: NSObjectProtocol?
    private let desktopApprovals = DesktopApprovals()
    private let liveApprovals = LiveApprovalStream()
    private let approvalBubble = ApprovalBubble()
    private var displayedRemoteReminder: RemoteReminderKind?
    private var levelBeforeRemoteReminder: NSWindow.Level?
    private let listeningLayer = CALayer()
    private let taskPortraitLayer = CALayer()
    private var taskPortraits: [TaskPortrait: CGImage] = [:]
    private var taskPortrait: TaskPortrait?
    private var failureNotice: (turn: String, until: CFTimeInterval)?
    private var voiceAlertVisible = false
    private var explainedVoiceAccessibility = false
    private let quietPreference = "doNotDisturb"
    private lazy var doNotDisturb = UserDefaults.standard.bool(forKey: quietPreference)
    private var quietMenu: NSStatusItem?
    private let appearancePreference = "desktopPetAppearance"
    private var appearance: PetAppearance = .xiaoxue
    private var switchingAppearance = false
    private let dockPreference = "dockPositionByDisplay"
    private let displayPreference = "lastDockDisplay"
    private lazy var dockPositions: [String: DockPosition] = {
        guard let data = UserDefaults.standard.data(forKey: dockPreference) else { return [:] }
        return (try? JSONDecoder().decode([String: DockPosition].self, from: data)) ?? [:]
    }()
    private var peekSprites: [ScreenEdge: CGImage] = [:]
    private var snappedEdge: ScreenEdge?
    private var edgeBeforeDance: (edge: ScreenEdge, frame: NSRect)?
    private var workClip: Clip?
    private var idlePortrait: CGImage?
    private var showingIdlePortrait = false
    private var completionClip: Clip?
    private var workAudio: AVAudioPlayer?
    private var completionAudio: AVAudioPlayer?
    private var workIntroPlayed = false
    private let volumePreference = "desktopPetVolumePercent"
    private lazy var volumePercent = min(100, max(0, UserDefaults.standard.object(forKey: volumePreference) as? Int ?? 50))
    private var completionEndsAt: CFTimeInterval?
    private let completionPreference = "playedCompletionAnimations"
    private lazy var playedCompletions = UserDefaults.standard.integer(forKey: completionPreference)
    private var panel: PetPanel?
    private var restoreItem: NSStatusItem?
    private var timer: Timer?
    private var hiddenSince = Date()
    private var checkedTranscriptOffsets: [String: UInt64] = [:]
    private var transcriptOutcomes: [String: TurnOutcome] = [:]
    private var nextTranscriptCheck: CFTimeInterval = 0
    private var watchedTurns: Set<String> = []
    private var codexSession: String?
    private let activity = petSupportDirectory
        .appendingPathComponent("activity.json")
    private let preview = CommandLine.arguments.contains("--preview")

    func applicationWillFinishLaunching(_ notification: Notification) {
        if manuallyOpened { applyDockIcon() }
        let root = NSMenu()
        let applicationItem = NSMenuItem()
        let applicationMenu = NSMenu(title: "小雪")
        let settings = NSMenu(title: "桌宠设置")
        settings.delegate = self
        applicationSettingsMenu = settings
        let settingsItem = NSMenuItem(title: settings.title, action: nil, keyEquivalent: "")
        settingsItem.submenu = settings
        applicationMenu.addItem(settingsItem)
        applicationMenu.addItem(.separator())
        applicationMenu.addItem(withTitle: "退出小雪", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        applicationItem.submenu = applicationMenu
        root.addItem(applicationItem)
        app.mainMenu = root
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        manuallyOpened ? makeSettingsMenu() : nil
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !manuallyOpened {
            manuallyOpened = true
            sender.setActivationPolicy(.regular)
            applyDockIcon()
            sender.activate()
        }
        return false
    }

    private func applyDockIcon() {
        app.applicationIconImage = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let screen = NSScreen.main, let visuals = restorePetVisuals() else {
            if !manuallyOpened { app.terminate(nil) }
            return
        }
        applyPetVisuals(visuals)
        workAudio = loadAudio(named: "pet-work")
        completionAudio = loadAudio(named: "pet-completion")

        let firstFrame = visuals.work.firstFrame
        let size = appearance.panelSize(for: firstFrame)
        let window = PetPanel(
            contentRect: NSRect(origin: defaultOrigin(on: screen), size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.hidesOnDeactivate = false
        window.isMovable = true
        window.isMovableByWindowBackground = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false

        let view = PetView(frame: NSRect(origin: .zero, size: size))
        view.settingsMenu = { [weak self] in
            self?.makeSettingsMenu() ?? NSMenu()
        }
        view.movePet = { [weak self] origin, pointer in
            self?.movePet(to: origin, pointer: pointer)
        }
        view.finishedDragging = { [weak self] in self?.rememberDockPosition() }
        view.openCodex = { [weak self] in self?.showCodex() }
        view.openVoiceChat = { [weak self] in self?.openVoiceChat() }
        view.toolTip = "单击返回 Codex，双击打开语音新聊天"
        let backingLayer = CALayer()
        view.wantsLayer = true
        view.layer = backingLayer
        animationLayer.frame = view.bounds
        animationLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        animationLayer.contents = firstFrame
        animationLayer.contentsGravity = .resizeAspect
        backingLayer.addSublayer(animationLayer)
        peekLayer.contentsGravity = .resizeAspect
        peekLayer.isHidden = true
        backingLayer.addSublayer(peekLayer)
        taskPortraitLayer.frame = view.bounds
        taskPortraitLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        taskPortraitLayer.contentsGravity = .resizeAspect
        taskPortraitLayer.isHidden = true
        backingLayer.addSublayer(taskPortraitLayer)
        listeningLayer.frame = view.bounds
        listeningLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        listeningLayer.contentsGravity = .resizeAspect
        listeningLayer.isHidden = true
        backingLayer.addSublayer(listeningLayer)
        window.contentView = view
        panel = window
        remoteJobs.anchor = { [weak self] in self?.panel }
        remoteJobs.onSystemNotice = { [weak self] id, title, session, job in
            self?.notifications.publish(id: id, title: title, session: session, remoteJob: job)
        }
        remoteJobs.openConversation = { [weak self] session in self?.showCodex(session: session) }
        timerBar.remoteMenu = { [weak self] in self?.remoteJobs.settingsItem() }
        timerBar.healthMenu = { [weak self] in self?.healthMenuItem() }
        timerBar.appearanceMenu = { [weak self] in self?.appearanceMenuItem() }
        notifications.onOpen = { [weak self] session, job, test in
            guard let self else { return }
            if test { showHealth() }
            else if let session, UUID(uuidString: session) != nil { showCodex(session: session) }
            else if let job { remoteJobs.openDetails(for: job) }
            else { showCodex() }
        }
        notifications.start()
        notificationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.notifications.refreshSettings() }
        }
        approvalBubble.openConversation = { [weak self] session in self?.showCodex(session: session) }
        restoreDockPosition(in: window)
        updateQuietMenu()
        if CommandLine.arguments.contains("--avatar-test") { sendTestNotification() }

        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    @objc private func openVoiceChat() {
        guard !openingVoiceChat else { return }
        openingVoiceChat = true
        workAudio?.stop()
        completionAudio?.stop()
        updatePetAppearance()
        Task { [weak self] in
            let outcome = await VoiceChat.open()
            guard let self else { return }
            openingVoiceChat = false
            updatePetAppearance()
            switch outcome {
            case .started:
                break
            case .needsAccessibility:
                guard !explainedVoiceAccessibility else { return }
                explainedVoiceAccessibility = true
                showVoiceError("新聊天已打开。请点击 Codex 输入框的麦克风。若要双击小雪后自动开始听写，请在系统设置的「辅助功能」中允许小雪。", offerAccessibility: true)
            case .needsMicrophoneClick:
                showVoiceError("新聊天已打开，请点击 Codex 输入框的麦克风开始听写。")
            case .failed:
                showVoiceError("无法打开 Codex 新聊天，请检查桌面版是否已打开。")
            }
        }
    }

    private func voiceChatMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: "打开 Codex 语音新聊天", action: #selector(openVoiceChat), keyEquivalent: "")
        item.target = self
        return item
    }

    private func showVoiceError(_ message: String, offerAccessibility: Bool = false) {
        let alert = NSAlert()
        alert.messageText = "小雪语音"
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        if offerAccessibility { alert.addButton(withTitle: "打开辅助功能设置") }
        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            if offerAccessibility, response == .alertSecondButtonReturn {
                VoiceChat.requestAccessibility()
            }
        }
        if let panel {
            guard !voiceAlertVisible else { return }
            voiceAlertVisible = true
            alert.beginSheetModal(for: panel) { [weak self] response in
                self?.voiceAlertVisible = false
                handleResponse(response)
            }
        } else {
            handleResponse(alert.runModal())
        }
    }

    private func showCodex(session: String? = nil) {
        let workspace = NSWorkspace.shared
        if let session = session ?? codexSession, UUID(uuidString: session) != nil,
           let url = URL(string: "codex://threads/\(session)"), workspace.open(url) {
            return
        }

        if let appURL = workspace.urlForApplication(withBundleIdentifier: "com.openai.codex") {
            workspace.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    private func defaultOrigin(on screen: NSScreen) -> NSPoint {
        let bounds = screen.visibleFrame
        return NSPoint(x: bounds.minX + 24, y: bounds.minY + 24)
    }

    private func displayKey(_ screen: NSScreen) -> String? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let identifier = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue()
        else { return nil }
        return CFUUIDCreateString(nil, identifier) as String
    }

    private func rememberDockPosition() {
        guard let panel, completionEndsAt == nil,
              let screen = panel.screen, let key = displayKey(screen) else { return }
        let defaults = UserDefaults.standard
        defaults.set(key, forKey: displayPreference)
        if let edge = snappedEdge {
            let frame = screen.visibleFrame
            let offset = edge.isHorizontal ? panel.frame.minX - frame.minX : panel.frame.minY - frame.minY
            let travel = edge.isHorizontal ? frame.width - panel.frame.width : frame.height - panel.frame.height
            dockPositions[key] = DockPosition(edge: edge, fraction: min(1, max(0, offset / max(1, travel))))
        } else {
            dockPositions.removeValue(forKey: key)
        }
        if let data = try? JSONEncoder().encode(dockPositions) {
            defaults.set(data, forKey: dockPreference)
        }
    }

    private func restoreDockPosition(in panel: PetPanel) {
        guard let main = NSScreen.main else { return }
        let previous = UserDefaults.standard.string(forKey: displayPreference)
        let screen = NSScreen.screens.first { displayKey($0) == previous } ?? main
        let saved = displayKey(screen).flatMap { dockPositions[$0] }
        snappedEdge = saved?.edge
        panel.allowsVerticalEdgePlacement = saved?.edge.isHorizontal == true
        updatePetAppearance()
        var origin = defaultOrigin(on: screen)
        if let saved {
            let area = screen.visibleFrame
            let size = panel.frame.size
            let x = area.minX + max(0, area.width - size.width) * saved.fraction
            let y = area.minY + max(0, area.height - size.height) * saved.fraction
            switch saved.edge {
            case .left: origin = NSPoint(x: area.minX, y: y)
            case .right: origin = NSPoint(x: area.maxX - size.width, y: y)
            case .top: origin = NSPoint(x: x, y: screen.frame.maxY - size.height)
            case .bottom: origin = NSPoint(x: x, y: screen.frame.minY)
            }
        }
        panel.setFrameOrigin(origin)
    }

    private func movePet(to proposedOrigin: NSPoint, pointer: NSPoint) {
        guard let panel,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? panel.screen
        else { return }

        let bounds = screen.visibleFrame
        let displayBounds = screen.frame
        let proposed = NSRect(origin: proposedOrigin, size: panel.frame.size)
        let gaps: [(edge: ScreenEdge, distance: CGFloat)] = [
            (.left, proposed.minX - bounds.minX),
            (.right, bounds.maxX - proposed.maxX),
            (.bottom, proposed.minY - bounds.minY),
            (.top, bounds.maxY - proposed.maxY)
        ]
        let nearest = gaps.min { $0.distance < $1.distance }
        let threshold: CGFloat = nearest?.edge == snappedEdge ? 22 : 14
        let edge = completionEndsAt == nil
            ? nearest.flatMap { $0.distance <= threshold ? $0.edge : nil } : nil
        if completionEndsAt != nil {
            edgeBeforeDance = nil
        }

        let right = bounds.maxX - proposed.width
        let top = bounds.maxY - proposed.height
        var x = min(max(proposed.minX, bounds.minX), right)
        var y = min(max(proposed.minY, bounds.minY), top)
        switch edge {
        case .left: x = bounds.minX
        case .right: x = right
        case .bottom: y = displayBounds.minY
        case .top: y = displayBounds.maxY - proposed.height
        case nil: break
        }
        panel.allowsVerticalEdgePlacement = edge == .top || edge == .bottom
        if snappedEdge != edge {
            snappedEdge = edge
            updatePetAppearance()
        }
        panel.setFrameOrigin(NSPoint(x: x, y: y))
        remoteJobs.repositionReminder()
        approvalBubble.reposition(beside: panel, avoiding: remoteJobs.reminderFrame)
    }

    private func leaveEdgeForDance(in panel: PetPanel) {
        guard let edge = snappedEdge, let screen = panel.screen ?? NSScreen.main else { return }
        edgeBeforeDance = (edge, panel.frame)
        snappedEdge = nil
        panel.allowsVerticalEdgePlacement = false

        let safeArea = screen.visibleFrame.insetBy(dx: 18, dy: 18)
        let window = panel.frame
        panel.setFrameOrigin(NSPoint(
            x: min(max(window.minX, safeArea.minX), safeArea.maxX - window.width),
            y: min(max(window.minY, safeArea.minY), safeArea.maxY - window.height)
        ))
    }

    private func resumePreviousEdge(in panel: PetPanel) {
        guard let parked = edgeBeforeDance else { return }
        edgeBeforeDance = nil
        snappedEdge = parked.edge
        panel.allowsVerticalEdgePlacement = parked.edge == .top || parked.edge == .bottom
        updatePetAppearance()
        var origin = parked.frame.origin
        if parked.edge == .right { origin.x = parked.frame.maxX - panel.frame.width }
        if parked.edge == .top { origin.y = parked.frame.maxY - panel.frame.height }
        panel.setFrameOrigin(origin)
    }

    private func resizePetPanel(forIdlePortrait: Bool) {
        guard appearance == .xiaoxue, let panel, let workClip else { return }
        let workSize = appearance.panelSize(for: workClip.firstFrame)
        let scale: CGFloat = forIdlePortrait ? 1.2 : 1
        let oldFrame = panel.frame
        let size = NSSize(width: workSize.width * scale, height: workSize.height * scale)
        guard oldFrame.size != size else { return }

        var origin = oldFrame.origin
        if snappedEdge == .right { origin.x = oldFrame.maxX - size.width }
        if snappedEdge == .top { origin.y = oldFrame.maxY - size.height }
        if let screen = panel.screen {
            let area = screen.visibleFrame
            origin.x = max(area.minX, min(origin.x, area.maxX - size.width))
            if snappedEdge?.isHorizontal != true {
                origin.y = max(area.minY, min(origin.y, area.maxY - size.height))
            }
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        remoteJobs.repositionReminder()
        approvalBubble.reposition(beside: panel, avoiding: remoteJobs.reminderFrame)
    }

    private func updatePetAppearance() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let showingVoice = openingVoiceChat && listeningLayer.contents != nil
        listeningLayer.isHidden = !showingVoice
        let reaction: CGImage?
        if !showingVoice, taskPortrait == .waiting, let portrait = taskPortraits[.waiting] {
            reaction = portrait
        } else if !showingVoice, let reminder = remoteJobs.reminderKind {
            switch reminder {
            case .completed: reaction = completionClip?.firstFrame
            case .issue: reaction = taskPortraits[.failed]
            case .disconnected, .stalled: reaction = taskPortraits[.waiting]
            }
        } else {
            reaction = completionEndsAt == nil && !showingVoice
                ? taskPortrait.flatMap { taskPortraits[$0] } : nil
        }
        resizePetPanel(forIdlePortrait: showingIdlePortrait && !showingVoice && reaction == nil)
        taskPortraitLayer.contents = reaction
        taskPortraitLayer.isHidden = reaction == nil
        if showingVoice || reaction != nil {
            peekLayer.isHidden = true
            animationLayer.isHidden = true
            updatePetWindowLevel(peekingAt: snappedEdge)
            return
        }

        guard completionEndsAt == nil,
              let edge = snappedEdge, let sprite = peekSprites[edge] else {
            peekLayer.isHidden = true
            animationLayer.isHidden = false
            updatePetWindowLevel(peekingAt: nil)
            return
        }

        let viewport = animationLayer.bounds
        let scale = min(viewport.width / CGFloat(sprite.width), viewport.height / CGFloat(sprite.height))
        let width = CGFloat(sprite.width) * scale
        let height = CGFloat(sprite.height) * scale
        let x = edge == .left ? 0 : edge == .right ? viewport.width - width : (viewport.width - width) / 2
        let y = edge == .bottom ? 0 : edge == .top ? viewport.height - height : (viewport.height - height) / 2
        peekLayer.frame = NSRect(x: x, y: y, width: width, height: height)
        peekLayer.contents = sprite
        peekLayer.isHidden = false
        animationLayer.isHidden = true
        updatePetWindowLevel(peekingAt: edge)
    }

    private func updatePetWindowLevel(peekingAt edge: ScreenEdge?) {
        guard let panel, restoreItem == nil, remoteJobs.reminderKind == nil else { return }
        // On a physical top or bottom edge, keep the hands visible over the menu bar or Dock.
        let level: NSWindow.Level = edge == .top || edge == .bottom ? .statusBar : .floating
        if panel.level != level {
            panel.level = level
        }
    }

    private func makeSettingsMenu() -> NSMenu {
        let title = "\(appearance.title)设置"
        let menu = NSMenu(title: title)
        populateSettingsMenu(menu)
        return menu
    }

    private func populateSettingsMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let heading = NSMenuItem(title: "\(appearance.title)设置", action: nil, keyEquivalent: "")
        menu.addItem(heading)
        menu.addItem(.separator())

        let lower = menu.addItem(
            withTitle: "放到当前窗口下方",
            action: #selector(moveBehindCurrentWindow(_:)),
            keyEquivalent: ""
        )
        lower.target = self
        lower.representedObject = frontWindowNumber()
        lower.state = restoreItem == nil ? .off : .on
        menu.addItem(restoreMenuItem())
        menu.addItem(.separator())
        menu.addItem(appearanceMenuItem())
        menu.addItem(volumeMenuItem())
        menu.addItem(voiceChatMenuItem())
        menu.addItem(timerBar.displayMenuItem())
        menu.addItem(quietMenuItem())
        menu.addItem(remoteJobs.settingsItem())
        menu.addItem(healthMenuItem())
    }

    private func healthMenuItem() -> NSMenuItem {
        let submenu = NSMenu(title: "提醒与自检")
        let check = submenu.addItem(withTitle: "检查提醒状态…", action: #selector(showHealth), keyEquivalent: "")
        check.target = self
        let toggle = submenu.addItem(withTitle: "macOS 通知", action: #selector(toggleSystemNotifications(_:)), keyEquivalent: "")
        toggle.target = self
        toggle.state = notifications.enabled ? .on : .off
        let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    @objc private func toggleSystemNotifications(_ sender: NSMenuItem) {
        notifications.toggle()
        sender.state = notifications.enabled ? .on : .off
    }

    @objc private func showHealth() {
        notifications.refreshSettings { [weak self] in self?.showHealthReport() }
    }

    private func showHealthReport() {
        guard !healthReportVisible else { return }
        healthReportVisible = true
        defer { healthReportVisible = false }
        let state = (try? Data(contentsOf: activity)).flatMap { try? JSONDecoder().decode(Activity.self, from: $0) }
        let hookURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/hooks.json")
        let config = (try? Data(contentsOf: hookURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) }
            as? [String: Any]
        let configured = config?["hooks"] as? [String: [[String: Any]]] ?? [:]
        let hookFile = activity.deletingLastPathComponent().appendingPathComponent("activity.py")
        let events = [("UserPromptSubmit", "任务开始"), ("PreToolUse", "工具执行"),
                      ("PermissionRequest", "权限审批"), ("PostToolUse", "工具返回"),
                      ("Stop", "任务结束"), ("Interrupt", "任务中断"), ("SessionEnd", "会话关闭")]
        let hooks = events.map { name, label in
            let commands = configured[name]?.flatMap { $0["hooks"] as? [[String: Any]] ?? [] } ?? []
            let found = commands.contains { ($0["command"] as? String)?.contains(hookFile.path) == true }
            return "  " + label + " · " + (found ? remoteCheckTime(state?.hookEvents?[name]) : "配置缺失")
        }
        let alert = NSAlert()
        alert.messageText = "小雪提醒自检"
        var approvals = liveApprovals.healthSummary
        let approvalScript = activity.deletingLastPathComponent().appendingPathComponent("approval-stream.py")
        if !FileManager.default.isReadableFile(atPath: approvalScript.path) { approvals = "监控脚本缺失" }
        if desktopApprovals.desktopRunning { approvals += "\nCodex 桌面日志来源已启动" }
        alert.informativeText = (["Codex 钩子 · 最近触发时间"] + hooks + [
            "", "审批监控 · " + approvals,
            "", "远端检查 · " + remoteJobs.healthSummary,
            "", "macOS 通知 · " + notifications.healthSummary,
        ]).joined(separator: "\n")
        alert.addButton(withTitle: "关闭")
        let test = alert.addButton(withTitle: "发送测试通知")
        test.isEnabled = notifications.enabled && notifications.canSendTest && !doNotDisturb
        app.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn {
            sendTestNotification()
        }
    }

    private func sendTestNotification() {
        guard !doNotDisturb else { return }
        notifications.refreshSettings(request: true) { [weak self] in
            guard let self else { return }
            notifications.publish(id: "test:" + UUID().uuidString, title: "\(appearance.title)测试通知", test: true)
        }
    }

    private var healthReportVisible = false

    private func volumeMenuItem() -> NSMenuItem {
        let submenu = NSMenu(title: "音量")
        submenu.delegate = self
        submenu.autoenablesItems = false
        let control = PetVolumeControl(percent: volumePercent)
        control.didChange = { [weak self, weak submenu] percent in
            guard let self, let submenu else { return }
            setVolumePercent(percent)
            menuNeedsUpdate(submenu)
        }
        let manual = NSMenuItem(title: "手动音量", action: nil, keyEquivalent: "")
        manual.view = control
        submenu.addItem(manual)
        submenu.addItem(.separator())
        for percent in [0, 25, 50, 75, 100] {
            let title = percent == 0 ? "静音" : "\(percent)%"
            let choice = submenu.addItem(withTitle: title, action: #selector(setVolume(_:)), keyEquivalent: "")
            choice.target = self
            choice.tag = percent
            choice.state = percent == volumePercent ? .on : .off
        }
        let item = NSMenuItem(title: "音量", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    private func appearanceMenuItem() -> NSMenuItem {
        let submenu = NSMenu(title: "形象")
        submenu.delegate = self
        for option in PetAppearance.allCases {
            let choice = submenu.addItem(withTitle: option.title,
                                         action: #selector(setAppearance(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = option.rawValue
            choice.state = option == appearance ? .on : .off
            choice.isEnabled = !switchingAppearance
        }
        let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    @objc private func setAppearance(_ sender: NSMenuItem) {
        guard !switchingAppearance, let value = sender.representedObject as? String,
              let option = PetAppearance(rawValue: value), option != appearance else { return }
        if Bundle.main.object(forInfoDictionaryKey: "PetIconBuild") != nil {
            switchInstalledAppearance(to: option)
            return
        }
        guard let visuals = loadPetVisuals(option) else { return }

        let now = CACurrentMediaTime()
        let elapsed = completionEndsAt.flatMap { end in
            completionClip.map { max(0, $0.animation.duration - (end - now)) }
        }
        let workWasPlaying = completionEndsAt == nil && animationLayer.animation(forKey: "video") != nil
        appearance = option
        applyPetVisuals(visuals)
        UserDefaults.standard.set(option.rawValue, forKey: appearancePreference)
        if let panel {
            let origin = panel.frame.origin
            panel.setContentSize(appearance.panelSize(for: visuals.work.firstFrame))
            if snappedEdge != nil, completionEndsAt == nil {
                restoreDockPosition(in: panel)
            } else {
                panel.setFrameOrigin(origin)
            }
            remoteJobs.repositionReminder()
            approvalBubble.reposition(beside: panel, avoiding: remoteJobs.reminderFrame)
        }

        if let elapsed, let clip = visuals.completion, elapsed < clip.animation.duration {
            playAnimation(clip, elapsed: elapsed)
            completionEndsAt = now + clip.animation.duration - elapsed
        } else if completionEndsAt != nil, let panel {
            stopCompletionPlayback(in: panel)
        } else if workWasPlaying {
            playAnimation(visuals.work)
        }
        updatePetAppearance()
    }

    private func switchInstalledAppearance(to option: PetAppearance) {
        let installed = Bundle.main.bundleURL
        let standby = petSupportDirectory.appendingPathComponent(".native-avatar-standby", isDirectory: true)
        let infoURL = standby.appendingPathComponent("Contents/Info.plist")
        let backupInfo = (try? Data(contentsOf: infoURL)).flatMap {
            (try? PropertyListSerialization.propertyList(from: $0, format: nil)) as? [String: Any]
        }
        guard installed.resolvingSymlinksInPath().path == "/Applications/小雪.app",
              backupInfo?["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
              backupInfo?["PetIconBuild"] as? String == Bundle.main.object(forInfoDictionaryKey: "PetIconBuild") as? String,
              backupInfo?["PetNativeAppearance"] as? String == option.rawValue else {
            showAppearanceError("找不到与当前版本配套的\(option.title)通知头像。")
            return
        }
        func swapBundles() -> Bool {
            renameatx_np(AT_FDCWD, installed.path, AT_FDCWD, standby.path, UInt32(RENAME_SWAP)) == 0
        }
        guard swapBundles() else {
            showAppearanceError("macOS 未允许更新桌宠的应用图标。")
            return
        }

        switchingAppearance = true
        let workspace = NSWorkspace.shared
        guard refreshInstalledIcon(at: installed) else {
            let restored = swapBundles()
            if restored { _ = refreshInstalledIcon(at: installed) }
            switchingAppearance = false
            showAppearanceError(restored ? "macOS 未能刷新通知头像，已恢复原来的形象。"
                                : "桌宠未能恢复原来的形象，请从「应用程序」重新打开小雪。")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = manuallyOpened && app.isActive
        if !manuallyOpened { configuration.arguments = ["--automatic"] }
        configuration.createsNewApplicationInstance = true
        workspace.openApplication(at: installed, configuration: configuration) { [weak self] running, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let running, running.processIdentifier != ProcessInfo.processInfo.processIdentifier, error == nil {
                    app.terminate(nil)
                } else {
                    let restored = swapBundles()
                    _ = refreshInstalledIcon(at: installed)
                    switchingAppearance = false
                    showAppearanceError(restored ? "原生通知头像已恢复，请再试一次。"
                                        : "桌宠未能重新启动，请从「应用程序」打开小雪。")
                }
            }
        }
    }

    private func refreshInstalledIcon(at url: URL) -> Bool {
        // The app path stays the same when the signed icon variant is exchanged.
        NSWorkspace.shared.noteFileSystemChanged(url.path)
        LSRegisterURL(url as CFURL, true)
        let refresh = Process()
        refresh.executableURL = url.appendingPathComponent("Contents/Helpers/RefreshNotificationIcon")
        do {
            try refresh.run()
            refresh.waitUntilExit()
            return refresh.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func showAppearanceError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "形象切换未完成"
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        app.activate()
        alert.runModal()
    }

    private func quietMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: "勿扰模式", action: #selector(toggleDoNotDisturb), keyEquivalent: "")
        item.target = self
        item.state = doNotDisturb ? .on : .off
        return item
    }

    @objc private func toggleDoNotDisturb() {
        doNotDisturb.toggle()
        UserDefaults.standard.set(doNotDisturb, forKey: quietPreference)
        if doNotDisturb {
            workAudio?.stop()
            completionAudio?.stop()
            completionEndsAt = nil
            edgeBeforeDance = nil
            animationLayer.removeAnimation(forKey: "video")
            panel?.orderOut(nil)
            removeRestoreItem()
        } else if let panel {
            restoreDockPosition(in: panel)
        }
        updateQuietMenu()
        refresh()
    }

    private func updateQuietMenu() {
        if doNotDisturb && quietMenu == nil {
            let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            let menu = NSMenu(title: "\(appearance.title)设置")
            menu.addItem(quietMenuItem())
            menu.addItem(appearanceMenuItem())
            menu.addItem(voiceChatMenuItem())
            menu.addItem(volumeMenuItem())
            menu.addItem(healthMenuItem())
            status.menu = menu
            quietMenu = status
        } else if !doNotDisturb, let quietMenu {
            NSStatusBar.system.removeStatusItem(quietMenu)
            self.quietMenu = nil
        }
        updateCompanionStatusItems()
    }

    private func updateCompanionStatusItems() {
        let name = appearance.title
        let theme = appearance.bubbleTheme
        quietMenu?.button?.image = theme.statusIcon(symbol: "moon.fill", label: "\(name)勿扰模式")
        quietMenu?.button?.toolTip = "\(name)处于勿扰模式"
        quietMenu?.menu?.title = "\(name)设置"
        restoreItem?.button?.image = theme.statusIcon(symbol: "rectangle.on.rectangle", label: "\(name)设置")
        restoreItem?.button?.toolTip = "\(name)设置"
        restoreItem?.menu?.title = "\(name)设置"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === applicationSettingsMenu {
            populateSettingsMenu(menu)
            return
        }
        for item in menu.items {
            if let control = item.view as? PetVolumeControl {
                control.update(percent: volumePercent)
            } else if item.action == #selector(setVolume(_:)) {
                item.state = item.tag == volumePercent ? .on : .off
            } else if item.action == #selector(setAppearance(_:)) {
                item.state = (item.representedObject as? String) == appearance.rawValue ? .on : .off
            }
        }
    }

    @objc private func setVolume(_ sender: NSMenuItem) {
        setVolumePercent(sender.tag)
    }

    private func setVolumePercent(_ percent: Int) {
        let value = min(100, max(0, percent))
        guard value != volumePercent else { return }
        volumePercent = value
        UserDefaults.standard.set(volumePercent, forKey: volumePreference)
        let volume = Float(volumePercent) / 100
        workAudio?.volume = volume
        completionAudio?.volume = volume
        remoteJobs.setVolume(volume)
    }

    private func loadAudio(named name: String) -> AVAudioPlayer? {
        guard let file = Bundle.main.url(forResource: name, withExtension: "wav"),
              let audio = try? AVAudioPlayer(contentsOf: file) else { return nil }
        audio.numberOfLoops = 0
        audio.volume = Float(volumePercent) / 100
        return audio
    }

    private func frontWindowNumber() -> Int? {
        let owner = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] ?? []
        let normalWindows = windows.filter { info in
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  pid != ProcessInfo.processInfo.processIdentifier,
                  let layer = info[kCGWindowLayer as String] as? Int else { return false }
            return layer == NSWindow.Level.normal.rawValue
        }
        let target = normalWindows.first {
            ($0[kCGWindowOwnerPID as String] as? pid_t) == owner
        } ?? normalWindows.first
        return target?[kCGWindowNumber as String] as? Int
    }

    @objc private func moveBehindCurrentWindow(_ sender: NSMenuItem) {
        guard let panel, panel.isVisible else { return }
        panel.level = .normal
        if let number = sender.representedObject as? Int {
            panel.order(.below, relativeTo: number)
        } else {
            panel.orderBack(nil)
        }

        if restoreItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            let menu = NSMenu(title: "\(appearance.title)设置")
            menu.addItem(restoreMenuItem())
            menu.addItem(appearanceMenuItem())
            menu.addItem(volumeMenuItem())
            menu.addItem(voiceChatMenuItem())
            menu.addItem(quietMenuItem())
            menu.addItem(healthMenuItem())
            item.menu = menu
            restoreItem = item
            updateCompanionStatusItems()
        }
    }

    private func restoreMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: "恢复置顶", action: #selector(restorePetToFront), keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func restorePetToFront() {
        guard let panel else { return }
        removeRestoreItem()
        updatePetAppearance()
        if panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    private func removeRestoreItem() {
        guard let restoreItem else { return }
        NSStatusBar.system.removeStatusItem(restoreItem)
        self.restoreItem = nil
    }

    private func restorePetVisuals() -> PetVisuals? {
        let installed = Bundle.main.object(forInfoDictionaryKey: "PetNativeAppearance") as? String
        if let saved = installed ?? UserDefaults.standard.string(forKey: appearancePreference),
           let option = PetAppearance(rawValue: saved), let visuals = loadPetVisuals(option) {
            appearance = option
            if installed != nil { UserDefaults.standard.set(saved, forKey: appearancePreference) }
            return visuals
        }
        return loadPetVisuals(.xiaoxue)
    }

    private func loadPetVisuals(_ option: PetAppearance) -> PetVisuals? {
        guard let work = loadAnimation(named: "pet-transparent", appearance: option,
                                       still: option == .tingting) else { return nil }
        let completion = loadAnimation(named: "pet-completion", appearance: option, passes: 1)
        func image(named name: String) -> CGImage? {
            guard let file = option.imageURL(named: name),
                  let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        let peeks = Dictionary(uniqueKeysWithValues: ScreenEdge.allCases.compactMap { edge in
            image(named: "pet-peek-\(edge.rawValue)").map { (edge, $0) }
        })
        let portraits = Dictionary(uniqueKeysWithValues: TaskPortrait.allCases.compactMap { portrait in
            image(named: "pet-\(portrait.rawValue)").map { (portrait, $0) }
        })
        let listening = image(named: "pet-listening")
        if option == .tingting {
            guard completion != nil, listening != nil, peeks.count == ScreenEdge.allCases.count,
                  portraits.count == TaskPortrait.allCases.count else { return nil }
        }
        return PetVisuals(work: work, idle: image(named: "pet-idle") ?? work.firstFrame,
                          completion: completion, peeks: peeks,
                          portraits: portraits, listening: listening)
    }

    private func applyPetVisuals(_ visuals: PetVisuals) {
        let bubbleTheme = appearance.bubbleTheme
        approvalBubble.bubbleTheme = bubbleTheme
        remoteJobs.bubbleTheme = bubbleTheme
        timerBar.theme = bubbleTheme
        notifications.theme = bubbleTheme
        updateCompanionStatusItems()
        workClip = visuals.work
        idlePortrait = visuals.idle
        completionClip = visuals.completion
        peekSprites = visuals.peeks
        taskPortraits = visuals.portraits
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        animationLayer.contents = showingIdlePortrait ? visuals.idle : visuals.work.firstFrame
        listeningLayer.contents = visuals.listening
        CATransaction.commit()
    }

    private func loadAnimation(named name: String, appearance: PetAppearance,
                               passes: Int? = nil, still: Bool = false) -> Clip? {
        guard let file = appearance.imageURL(named: name),
              let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        var frames: [CGImage] = []
        var frameStartTimes: [Double] = []
        var duration: Double = 0

        let frameCount = CGImageSourceGetCount(source)
        for index in 0..<(still ? min(frameCount, 1) : frameCount) {
            guard let frame = CGImageSourceCreateImageAtIndex(source, index, nil) else {
                return nil
            }
            frames.append(frame)
            frameStartTimes.append(duration)
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as NSDictionary?
            let png = properties?[kCGImagePropertyPNGDictionary] as? NSDictionary
            let delay = png?[kCGImagePropertyAPNGUnclampedDelayTime] as? Double
            duration += still ? 1 : max(delay ?? 1.0 / 24, 0.001)
        }

        guard let firstFrame = frames.first else { return nil }
        let playback = CAKeyframeAnimation(keyPath: "contents")
        let passCount = passes ?? 1
        let playbackDuration = duration * Double(passCount)
        let repeatedFrames: [CGImage] = (0..<passCount).flatMap { _ in frames }
        let endFrame = passes == nil ? firstFrame : frames[frames.count - 1]
        playback.values = repeatedFrames + [endFrame]
        let startTimes = (0..<passCount).flatMap { pass in
            frameStartTimes.map { $0 + Double(pass) * duration }
        }
        playback.keyTimes = (startTimes + [playbackDuration]).map {
            NSNumber(value: $0 / playbackDuration)
        }
        playback.calculationMode = .discrete
        playback.duration = playbackDuration
        playback.repeatCount = passes == nil ? .infinity : 0
        if passes != nil {
            playback.fillMode = .forwards
            playback.isRemovedOnCompletion = false
        }
        return Clip(firstFrame: firstFrame, animation: playback)
    }

    private func playAnimation(_ clip: Clip, elapsed: CFTimeInterval = 0) {
        animationLayer.removeAnimation(forKey: "video")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        animationLayer.contents = clip.firstFrame
        if elapsed > 0, let playback = clip.animation.copy() as? CAKeyframeAnimation {
            playback.beginTime = animationLayer.convertTime(CACurrentMediaTime(), from: nil) - elapsed
            animationLayer.add(playback, forKey: "video")
        } else {
            animationLayer.add(clip.animation, forKey: "video")
        }
        CATransaction.commit()
    }

    private func show(_ clip: Clip, in panel: NSPanel) {
        if showingIdlePortrait {
            showingIdlePortrait = false
            updatePetAppearance()
        }
        playAnimation(clip)
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    private func showIdlePortrait(in panel: NSPanel) {
        if !showingIdlePortrait {
            showingIdlePortrait = true
            workAudio?.stop()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            animationLayer.removeAnimation(forKey: "video")
            animationLayer.contents = idlePortrait
            CATransaction.commit()
            updatePetAppearance()
        }
        if !panel.isVisible && !app.isHidden {
            panel.orderFrontRegardless()
        }
    }

    // Stop can run before Codex records whether the turn actually completed.
    private func reconcileTranscripts(_ transcripts: [String: TurnTranscript], activeTurns: Set<String>) {
        let now = CACurrentMediaTime()
        guard now >= nextTranscriptCheck || activeTurns != watchedTurns else { return }
        nextTranscriptCheck = now + 1
        watchedTurns = activeTurns
        checkedTranscriptOffsets = checkedTranscriptOffsets.filter { activeTurns.contains($0.key) }
        transcriptOutcomes = transcriptOutcomes.filter { activeTurns.contains($0.key) }

        for turn in activeTurns where transcriptOutcomes[turn] == nil {
            guard let transcript = transcripts[turn],
                  let file = FileHandle(forReadingAtPath: transcript.path) else { continue }
            defer { try? file.close() }

            do {
                let end = try file.seekToEnd()
                let saved = max(checkedTranscriptOffsets[turn] ?? 0, transcript.offset)
                let start = saved <= end ? saved : 0
                guard start < end else { continue }
                try file.seek(toOffset: start)
                let readLimit = 256 * 1024
                guard let bytes = try file.read(upToCount: readLimit), !bytes.isEmpty else { continue }
                guard let newline = bytes.lastIndex(of: 10) else {
                    if bytes.count == readLimit {
                        checkedTranscriptOffsets[turn] = start + UInt64(bytes.count)
                    }
                    continue
                }

                let turnBytes = Data(turn.utf8)
                let complete = Data("task_complete".utf8)
                let aborted = Data("turn_aborted".utf8)
                for line in bytes[...newline].split(separator: 10) {
                    guard line.range(of: turnBytes) != nil,
                          line.range(of: complete) != nil || line.range(of: aborted) != nil,
                          let event = try? JSONDecoder().decode(TranscriptEvent.self, from: line),
                          event.type == "event_msg", event.payload.turnID == turn,
                          event.payload.type == "task_complete" || event.payload.type == "turn_aborted" else {
                        continue
                    }
                    let outcome: TurnOutcome = event.payload.type == "turn_aborted"
                        ? .interrupted : event.payload.failed ? .failed : .completed
                    transcriptOutcomes[turn] = outcome
                    let justFailed = event.payload.completedAt.map {
                        abs(Date().timeIntervalSince1970 - $0) < 4
                    } ?? false
                    if outcome == .failed,
                       panel?.isVisible == true || justFailed {
                        failureNotice = (turn, CACurrentMediaTime() + 5)
                    }
                    break
                }
                checkedTranscriptOffsets[turn] = start + UInt64(newline + 1)
            } catch {
                continue
            }
        }
    }

    private func advanceCompletionWatermark(to sequence: Int) {
        guard sequence > playedCompletions else { return }
        playedCompletions = sequence
        UserDefaults.standard.set(sequence, forKey: completionPreference)
    }

    private func stopCompletionPlayback(in panel: PetPanel) {
        guard completionEndsAt != nil else { return }
        completionEndsAt = nil
        completionAudio?.stop()
        animationLayer.removeAnimation(forKey: "video")
        resumePreviousEdge(in: panel)
        updatePetAppearance()
    }

    private func availableCompletion(_ state: Activity?, now: TimeInterval, workInProgress: Bool)
        -> (waiting: Bool, successful: Bool) {
        guard let state, state.completedTurns > playedCompletions else { return (false, false) }
        let recent = (state.completionReceipts ?? [:]).filter { _, receipt in
            receipt.sequence > playedCompletions && now - receipt.stoppedAt < 20
        }
        let waiting = recent.keys.contains { transcriptOutcomes[$0] == nil }
        let successful = !workInProgress && !waiting && recent.contains { turn, receipt in
            receipt.sequence == state.completedTurns && transcriptOutcomes[turn] == .completed
        }
        return (waiting, successful)
    }

    private func pendingApprovals(_ state: Activity?, tasks: [String: Set<String>],
                                  live: LiveApprovalStream.Status, desktop: Set<String>) -> [ApprovalBubble.Entry] {
        let sessions = Set(tasks.keys).union(desktop).sorted()
        return sessions.flatMap { session -> [ApprovalBubble.Entry] in
            let turns = (tasks[session] ?? []).sorted()
            let title = turns.compactMap { state?.timers?[$0]?.name }.last ?? timerBar.sessionName(session)
            let methods: [String]
            if live.monitored.contains(session) {
                guard live.waiting.contains(session) else { return [] }
                methods = live.requests?[session] ?? ["approval"]
            } else {
                let hooked = turns.flatMap { turn in
                    (state?.waitingTurns?[turn] ?? []).sorted().filter {
                        $0.hasSuffix("request_user_input") ||
                            !desktopApprovals.resolved(session: session, since: state?.timers?[turn]?.pausedAt)
                    }
                }
                methods = hooked.isEmpty && desktop.contains(session) ? ["approval"] : hooked
            }
            return methods.map { ApprovalBubble.Entry(session: session, title: title, method: $0) }
        }
    }

    private func refresh() {
        remoteJobs.refresh(muted: doNotDisturb || openingVoiceChat || voiceAlertVisible,
                           volume: Float(volumePercent) / 100)
        guard let panel, let workClip else { return }
        let remoteReminder = remoteJobs.reminderKind
        if remoteReminder != displayedRemoteReminder {
            displayedRemoteReminder = remoteReminder
            if remoteReminder != nil {
                if levelBeforeRemoteReminder == nil {
                    levelBeforeRemoteReminder = panel.level
                }
                panel.level = .statusBar
                panel.orderFrontRegardless()
            } else if let oldLevel = levelBeforeRemoteReminder {
                levelBeforeRemoteReminder = nil
                panel.level = oldLevel
                if restoreItem != nil && panel.isVisible {
                    panel.orderBack(nil)
                }
            }
            updatePetAppearance()
        }
        let data = try? Data(contentsOf: activity)
        let state = data.flatMap { try? JSONDecoder().decode(Activity.self, from: $0) }
        let activeTurns = state?.activeTurns ?? data.flatMap {
            try? JSONDecoder().decode([String: Set<String>].self, from: $0)
        }
        let listedTurns = Set(activeTurns?.values.flatMap { $0 } ?? [])
        let nowWall = Date().timeIntervalSince1970
        let receipts = (state?.completionReceipts ?? [:]).filter { _, receipt in
            receipt.sequence > playedCompletions && nowWall - receipt.stoppedAt < 20
        }
        let watchedTranscripts = (state?.transcripts ?? [:]).merging(receipts.mapValues(\.transcript)) { $1 }
        reconcileTranscripts(watchedTranscripts, activeTurns: listedTurns.union(receipts.keys))
        let running = listedTurns.subtracting(transcriptOutcomes.keys)
        let workInProgress = preview || !running.isEmpty
        let completion = availableCompletion(state, now: nowWall, workInProgress: workInProgress)
        let timedTasks = (activeTurns ?? [:]).mapValues { $0.intersection(running) }.filter { !$0.value.isEmpty }
        timerBar.update(active: timedTasks, clocks: state?.timers ?? [:], instances: remoteJobs.activeTimers)
        remoteJobs.setCombinedStatus(timerBar.hasVisibleTimers)
        let activeSessions = Set(timedTasks.keys)
        let live = liveApprovals.watch(active: !activeSessions.isEmpty)
        let desktopWaiting = desktopApprovals.waitingSessions(active: activeSessions).subtracting(live.monitored)
        let runningSessions = activeTurns?.keys.filter {
            activeTurns?[$0]?.isDisjoint(with: running) == false
        } ?? []
        if let latest = state?.latestSession, runningSessions.isEmpty || runningSessions.contains(latest) {
            codexSession = latest
        } else if let session = runningSessions.sorted().first {
            codexSession = session
        }
        if doNotDisturb {
            approvalBubble.hide()
            if let completed = state?.completedTurns { advanceCompletionWatermark(to: completed) }
            failureNotice = nil
            taskPortrait = nil
            workIntroPlayed = !running.isEmpty
            return
        }
        for (turn, receipt) in receipts where transcriptOutcomes[turn] == .completed {
            notifications.publish(id: "codex:" + turn, title: "Codex 任务已完成", session: receipt.session)
        }
        // Keep the listener on screen even if the previous turn finishes while the user is speaking.
        if openingVoiceChat || voiceAlertVisible {
            approvalBubble.hide()
            stopCompletionPlayback(in: panel)
            hiddenSince = Date()
            return
        }
        let active = workInProgress || completion.waiting
        if active { stopCompletionPlayback(in: panel) }
        if !active {
            workIntroPlayed = false
        }
        let now = CACurrentMediaTime()
        if let failureNotice, now >= failureNotice.until {
            self.failureNotice = nil
        }
        let approvals = pendingApprovals(state, tasks: timedTasks, live: live, desktop: desktopWaiting)
        let portrait: TaskPortrait? = !approvals.isEmpty ? .waiting : failureNotice != nil ? .failed : nil
        if portrait != taskPortrait {
            taskPortrait = portrait
            updatePetAppearance()
        }
        if let approval = approvals.first {
            codexSession = approval.session
            stopCompletionPlayback(in: panel)
            hiddenSince = Date()
            if !panel.isVisible { panel.orderFrontRegardless() }
            approvalBubble.show(approvals, beside: panel, avoiding: remoteJobs.reminderFrame)
            return
        }
        approvalBubble.hide()
        if remoteReminder != nil {
            hiddenSince = Date()
            return
        }
        if let failureNotice, let session = activeTurns?.first(where: { $0.value.contains(failureNotice.turn) })?.key {
            codexSession = session
        }

        if let endsAt = completionEndsAt {
            guard now >= endsAt else { return }
            stopCompletionPlayback(in: panel)
        }

        if !active, let state, state.completedTurns > playedCompletions {
            advanceCompletionWatermark(to: state.completedTurns)
            if completion.successful, failureNotice == nil, let completionClip {
                workAudio?.stop()
                leaveEdgeForDance(in: panel)
                show(completionClip, in: panel)
                completionAudio?.currentTime = 0
                completionAudio?.play()
                completionEndsAt = CACurrentMediaTime() + completionClip.animation.duration
                updatePetAppearance()
                return
            }
        }

        if !active && failureNotice != nil && taskPortraits[.failed] != nil {
            workAudio?.stop()
            hiddenSince = Date()
            if !panel.isVisible {
                panel.orderFrontRegardless()
            }
            return
        }

        if active {
            hiddenSince = Date()
            if animationLayer.animation(forKey: "video") == nil {
                resumePreviousEdge(in: panel)
                show(workClip, in: panel)
                if !workIntroPlayed {
                    workIntroPlayed = true
                    workAudio?.currentTime = 0
                    workAudio?.play()
                }
            }
        } else if manuallyOpened {
            showIdlePortrait(in: panel)
        } else {
            if panel.isVisible {
                workAudio?.stop()
                panel.orderOut(nil)
                restorePetToFront()
                edgeBeforeDance = nil
                restoreDockPosition(in: panel)
                animationLayer.removeAnimation(forKey: "video")
                hiddenSince = Date()
            }
            if Date().timeIntervalSince(hiddenSince) >= 2 && !remoteJobs.keepAlive &&
                !desktopApprovals.desktopRunning {
                app.terminate(nil)
            }
        }
    }
}

@main
struct VideoPetEntryPoint {
    @MainActor
    static func main() {
        if CommandLine.arguments.contains("--launch-for-task") {
            launchForTask()
            return
        }
        let application = NSApplication.shared
        let delegate = VideoPet()
        application.delegate = delegate
        application.setActivationPolicy(delegate.manuallyOpened ? .regular : .accessory)
        withExtendedLifetime(delegate) {
            application.run()
        }
    }

    @MainActor
    private static func launchForTask() {
        guard let identifier = Bundle.main.bundleIdentifier else { return }
        let pid = ProcessInfo.processInfo.processIdentifier
        let alreadyRunning = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .contains { $0.processIdentifier != pid && !$0.isTerminated }
        guard !alreadyRunning else { return }

        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        launcher.arguments = ["-g", Bundle.main.bundleURL.path, "--args", "--automatic"]
        do {
            try launcher.run()
            launcher.waitUntilExit()
        } catch {
            // Failure to show the desktop pet must not affect the task.
        }
    }
}
