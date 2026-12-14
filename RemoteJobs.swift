import AppKit
import Foundation
import Network

private struct RemoteProgress: Decodable {
    let kind: String
    let current: Int
    let total: Int?
}

private struct RemoteJob: Decodable {
    let id: String
    let name: String
    let host: String
    let session: String?
    let status: String
    let createdAt: TimeInterval
    let completedAt: TimeInterval?
    let exitCode: Int?
    let unread: Bool
    let offlineSince: TimeInterval?
    let disconnectNoticeAt: TimeInterval?

    let lastChecked: TimeInterval?
    let lastSuccessfulCheck: TimeInterval?
    let lastCheckError: String?
    let progress: RemoteProgress?
    let progressAt: TimeInterval?
    let progressRate: Double?
    let lastLogAt: TimeInterval?
    let logTail: [String]?
    let stallMinutes: Int?
    let stallNoticeAt: TimeInterval?
    let stalledSince: TimeInterval?

    var threshold: Int {
        stallMinutes ?? (name.range(of: "评测|评估|验证|eval|benchmark",
                                     options: [.regularExpression, .caseInsensitive]) == nil ? 30 : 15)
    }
    var stalled: Bool { status == "running" && !offline && stalledSince != nil }
    var pending: Bool { unread || stallNoticeAt != nil }

    var progressLabel: String? {
        guard let progress else {
            return lastLogAt.map { "日志 " + remoteCheckTime($0) }
        }
        let unit = progress.kind == "epoch" ? "轮" : "步"
        guard let total = progress.total else {
            let step = "第 \(progress.current) \(unit)"
            return progressAt.map { step + " · " + remoteCheckTime($0) } ?? step
        }
        let count = "\(progress.current)/\(total) \(unit)"
        guard status == "running", !offline, !stalled, let rate = progressRate,
              rate > 0, progress.current < total else { return count }
        let minutes = ceil(Double(total - progress.current) / rate / 60)
        guard minutes.isFinite, minutes <= 60 * 24 * 365 else { return count }
        let remaining = minutes < 60 ? "\(max(1, Int(minutes))) 分钟"
            : "\(Int(minutes) / 60) 小时 \(Int(minutes) % 60) 分钟"
        return count + " · 约剩 " + remaining
    }

    var checkErrorLabel: String? { remoteErrorLabel(lastCheckError) }

    var inProgress: Bool { status == "starting" || status == "running" }
    var offline: Bool { inProgress && offlineSince != nil }

    var label: String {
        if offline { return "连接中断" }
        if stalled { return "进度停滞" }
        switch status {
        case "starting": return "核对启动"
        case "running": return "运行中"
        case "succeeded": return "已完成"
        case "failed": return "失败（退出码 \(exitCode ?? -1)）"
        case "interrupted": return "已中断"
        case "unconfirmed": return "启动未确认"
        default: return "状态未知"
        }
    }
}

private struct RemoteInstance: Decodable {
    let host: String
    let trackedAt: TimeInterval
    var nextCheck: TimeInterval = 0
    var connectedSince: TimeInterval?
    var lastChecked: TimeInterval?
    var lastSuccessfulCheck: TimeInterval?
    var lastCheckError: String?
    var offlineSince: TimeInterval?
    var disconnectNoticeAt: TimeInterval?

    var connectionStart: TimeInterval? { connectedSince ?? lastSuccessfulCheck }
    var offline: Bool { offlineSince != nil }
    var label: String {
        if offline { return "连接中断" }
        return lastSuccessfulCheck == nil ? "核对连接" : "在线"
    }
}

private struct RemoteRegistry: Decodable {
    let jobs: [String: RemoteJob]
    let instances: [String: RemoteInstance]
}

private func remoteErrorLabel(_ error: String?) -> String? {
    switch error {
    case "timeout": return "SSH 检查超时"
    case "authentication": return "SSH 身份验证失败"
    case "hostKey": return "SSH 主机密钥验证失败"
    case "hostName": return "无法解析主机名"
    case "refused": return "实例拒绝 SSH 连接"
    case "network": return "SSH 连接中断"
    case "sshUnavailable": return "本机无法启动 SSH"
    case "invalidReply": return "实例返回了无法识别的状态"
    case "missingReceipt": return "远端任务回执缺失"
    case nil: return nil
    default: return "远端检查异常"
    }
}

func remoteCheckTime(_ timestamp: TimeInterval?) -> String {
    guard let timestamp else { return "暂无记录" }
    return Date(timeIntervalSince1970: timestamp).formatted(date: .numeric, time: .standard)
}

enum RemoteReminderKind: Equatable {
    case completed, issue, disconnected, stalled
}

enum PetBubbleTheme {
    case crystal, paper

    var characterName: String { self == .paper ? "婷婷" : "小雪" }

    func statusIcon(symbol: String, label: String) -> NSImage? {
        if self == .paper, symbol == "pencil", let stamp = PostOfficeArtwork.stamp {
            let icon = NSImage(size: NSSize(width: 22, height: 22), flipped: false) { _ in
                stamp.draw(in: NSRect(x: 1, y: 3, width: 20, height: 16))
                return true
            }
            icon.accessibilityDescription = label
            return icon
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        guard self == .paper else { return image }
        return image?.withSymbolConfiguration(.init(paletteColors: [
            NSColor(srgbRed: 0.72, green: 0.58, blue: 0.22, alpha: 1)
        ]))
    }

    var headline: NSColor {
        self == .paper ? NSColor(srgbRed: 0.25, green: 0.16, blue: 0.11, alpha: 1)
            : NSColor(srgbRed: 0.96, green: 0.98, blue: 1, alpha: 1)
    }

    var detail: NSColor {
        self == .paper ? NSColor(srgbRed: 0.42, green: 0.30, blue: 0.21, alpha: 1)
            : NSColor(srgbRed: 0.76, green: 0.87, blue: 1, alpha: 1)
    }

    var action: NSColor {
        self == .paper ? NSColor(srgbRed: 0.34, green: 0.25, blue: 0.16, alpha: 1)
            : NSColor(srgbRed: 0.86, green: 0.95, blue: 1, alpha: 1)
    }

    var confirm: (ink: NSColor, fill: NSColor, border: NSColor) {
        switch self {
        case .crystal:
            return (NSColor(srgbRed: 0.07, green: 0.18, blue: 0.34, alpha: 1),
                    NSColor(srgbRed: 0.72, green: 0.87, blue: 1, alpha: 1),
                    NSColor(srgbRed: 0.64, green: 0.88, blue: 1, alpha: 1))
        case .paper:
            return (headline,
                    NSColor(srgbRed: 0.91, green: 0.72, blue: 0.52, alpha: 1),
                    NSColor(srgbRed: 0.66, green: 0.37, blue: 0.22, alpha: 1))
        }
    }

    @MainActor func background(in frame: NSRect) -> NSView {
        switch self {
        case .crystal: return CrystalReminderFrame(frame: frame)
        case .paper: return PostOfficeReminderFrame(frame: frame)
        }
    }
}

@MainActor
final class RemoteJobs: NSObject {
    private struct Notice {
        let target: String
        let session: String?
        let kind: RemoteReminderKind
        let raisedAt: TimeInterval
        var soundKey: String { "\(target):\(kind):\(raisedAt)" }
    }

    private static let checkIntervalMinutes = 3
    private static let checkInterval = TimeInterval(checkIntervalMinutes * 60)
    private let home = petSupportDirectory
    private var sounded: Set<String> = []
    var anchor: (() -> NSPanel?)?
    private var reminder: Notice?
    var onSystemNotice: ((String, String, String?, String) -> Void)?
    var openConversation: ((String) -> Void)?
    private var reminderDetail = ""
    private var confirming = false
    private weak var confirmationButton: NSButton?
    var bubbleTheme: PetBubbleTheme = .crystal {
        didSet {
            if oldValue != bubbleTheme { updateStatusMenu() }
        }
    }
    private var displayedBubbleTheme: PetBubbleTheme?

    var reminderKind: RemoteReminderKind? { reminder?.kind }
    var reminderFrame: NSRect? { banner?.frame }
    private var records: [RemoteJob] = []
    private var instances: [RemoteInstance] = []
    private var registryError = false
    private var nextRefresh: TimeInterval = 0
    private var checking = false
    private var retryAfter: TimeInterval = 0
    private var statusItem: NSStatusItem?
    private var banner: NSPanel?
    private var sound: NSSound?
    private var muted = false
    private var volume: Float = 0
    private var menuSignature = ""
    private var combinedStatus = false
    private let network = NWPathMonitor()
    private var networkAvailable: Bool?

    override init() {
        super.init()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(checkAfterWake),
                                                          name: NSWorkspace.didWakeNotification, object: nil)
        network.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor in
                guard let self else { return }
                let reconnected = self.networkAvailable == false && available
                self.networkAvailable = available
                if reconnected {
                    self.reloadRecords()
                    if self.instances.contains(where: \.offline) { self.check(force: true) }
                }
            }
        }
        network.start(queue: DispatchQueue(label: "local.codex.video-pet.network"))
    }

    deinit {
        network.cancel()
    }

    var activeTimers: [PetTimerEntry] {
        let activeJobs = Dictionary(grouping: records.filter(\.inProgress), by: \.host)
        return instances.compactMap { instance in
            let jobs = activeJobs[instance.host] ?? []
            guard !instance.offline || !jobs.isEmpty || instance.disconnectNoticeAt != nil else { return nil }
            let job = jobs.first
            let note = if let job {
                (job.stalled ? "进度停滞" : job.progressLabel) ?? "\(jobs.count) 项任务运行中"
            } else {
                instance.offline ? "等待恢复" : instance.label == "在线" ? "在线 · 空闲" : instance.label
            }
            let title = job.map { "\($0.name) [\(instance.host)]" } ?? instance.host
            return PetTimerEntry(id: instance.host, title: title,
                                 clock: PetTimerClock(startedAt: instance.connectionStart ?? instance.trackedAt,
                                                      pausedSeconds: 0, pausedAt: instance.offlineSince),
                                 displayTitle: job?.name ?? instance.host, connectionInterrupted: instance.offline,
                                 waitingForConnection: instance.connectionStart == nil,
                                 monitorNote: note)
        }
    }

    var keepAlive: Bool {
        checking || !instances.isEmpty || records.contains(where: \.pending)
    }

    var healthSummary: String {
        reloadRecords()
        let checker = home.appendingPathComponent("remote-jobs.py")
        guard FileManager.default.isReadableFile(atPath: checker.path) else { return "检查脚本缺失" }
        guard !registryError else { return "无法读取本地任务登记记录" }
        guard !instances.isEmpty else { return "无已登记实例 · 每 \(Self.checkIntervalMinutes) 分钟按实例检查" }
        let active = records.filter(\.inProgress).count
        let failed = instances.filter(\.offline).count
        let lastSuccess = instances.compactMap(\.lastSuccessfulCheck).max()
        return "\(instances.count) 台实例监控中 · \(active) 项任务运行中 · \(failed) 台断线" +
            (checking ? " · 正在检查" : "") + "\n最近成功检查 " + remoteCheckTime(lastSuccess)
    }

    func setVolume(_ volume: Float) {
        guard self.volume != volume else { return }
        self.volume = volume
        sound?.volume = volume
    }

    func refresh(muted: Bool, volume: Float) {
        if muted && !self.muted {
            closeReminder()
            sound?.stop()
        }
        self.muted = muted
        setVolume(volume)

        let now = Date().timeIntervalSince1970
        guard now >= nextRefresh else { return }
        nextRefresh = now + 1
        reloadRecords()

        if !checking && now >= retryAfter && instances.contains(where: {
            $0.nextCheck <= now || $0.nextCheck > now + Self.checkInterval
        }) {
            check(force: false)
        }
        if !muted {
            let notices = pendingNotices()
            for notice in notices {
                onSystemNotice?("remote:" + notice.soundKey, notificationTitle(for: notice),
                                notice.session, notice.target)
            }
            updateReminder(with: notices)
        }
        updateStatusMenu()
    }

    func settingsItem() -> NSMenuItem {
        let item = NSMenuItem(title: "远程任务", action: nil, keyEquivalent: "")
        item.submenu = makeMenu()
        return item
    }

    private func reloadRecords() {
        let file = home.appendingPathComponent("remote-jobs.json")
        do {
            let data = try Data(contentsOf: file)
            let decoder = JSONDecoder()
            if let state = try? decoder.decode(RemoteRegistry.self, from: data) {
                records = state.jobs.values.sorted { $0.createdAt > $1.createdAt }
                instances = state.instances.values.sorted { $0.host < $1.host }
            } else {
                let jobs = try decoder.decode([String: RemoteJob].self, from: data)
                records = jobs.values.sorted { $0.createdAt > $1.createdAt }
                instances = Dictionary(grouping: records, by: \.host).map { host, jobs in
                    RemoteInstance(host: host, trackedAt: jobs.map(\.createdAt).min() ?? 0,
                                   connectedSince: jobs.compactMap(\.lastSuccessfulCheck).min(),
                                   lastSuccessfulCheck: jobs.compactMap(\.lastSuccessfulCheck).max(),
                                   offlineSince: jobs.filter(\.inProgress).compactMap(\.offlineSince).min(),
                                   disconnectNoticeAt: jobs.compactMap(\.disconnectNoticeAt).min())
                }.sorted { $0.host < $1.host }
            }
            registryError = false
        } catch {
            records = []
            instances = []
            registryError = (error as NSError).code != NSFileReadNoSuchFileError ||
                (error as NSError).domain != NSCocoaErrorDomain
        }
    }

    private func makeMenu() -> NSMenu {
        let title = "\(bubbleTheme.characterName)远程任务"
        let menu = NSMenu(title: title)
        let heading = NSMenuItem(title: "\(title) · 每 \(Self.checkIntervalMinutes) 分钟检查",
                                 action: nil, keyEquivalent: "")
        menu.addItem(heading)
        let check = menu.addItem(withTitle: checking ? "正在检查…" : "立即检查",
                                 action: #selector(checkNow), keyEquivalent: "")
        check.target = self
        menu.autoenablesItems = false
        check.isEnabled = !checking && !instances.isEmpty
        if !instances.isEmpty {
            menu.addItem(.separator())
            for instance in instances {
                let item = menu.addItem(withTitle: "\(instance.host) · \(instance.label)",
                                        action: #selector(selectJob(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = "instance:" + instance.host
                item.state = instance.disconnectNoticeAt == nil ? .off : .on
            }
        }
        if !records.isEmpty {
            menu.addItem(.separator())
        }
        let pinned = records.filter { $0.inProgress || $0.pending }
        let recent = records.filter { !$0.inProgress && !$0.pending }.prefix(5)
        for job in pinned + recent {
            let progress = job.progressLabel.map { " · " + $0 } ?? ""
            let item = menu.addItem(withTitle: "\(job.label) · \(job.name) [\(job.host)]\(progress)",
                                    action: #selector(selectJob(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = job.id
            item.state = job.pending ? .on : .off
        }
        return menu
    }

    private func updateStatusMenu() {
        let active = records.filter { $0.inProgress }.count
        let unread = pendingNotices().count
        let offlineHosts = instances.filter(\.offline).count
        if combinedStatus || (active == 0 && unread == 0) {
            if let statusItem {
                NSStatusBar.system.removeStatusItem(statusItem)
                self.statusItem = nil
            }
            menuSignature = ""
            return
        }

        let signature = records.map { "\($0.id):\($0.label):\($0.pending):\($0.progressLabel ?? "")" }.joined(separator: ",") +
            instances.map { "\($0.host):\($0.label):\($0.disconnectNoticeAt != nil)" }.joined(separator: ",") +
            ":\(checking):\(bubbleTheme)"
        guard statusItem == nil || signature != menuSignature else { return }
        menuSignature = signature
        let item = statusItem ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = bubbleTheme.statusIcon(
            symbol: bubbleTheme == .paper ? "pencil" : "snowflake",
            label: "\(bubbleTheme.characterName)远程任务")
        item.button?.imagePosition = .imageLeading
        item.button?.title = unread > 0 ? " \(unread)" : ""
        item.button?.toolTip = "\(active) 个远程任务监控中，\(offlineHosts) 台实例断线，\(unread) 条提醒未确认"
        item.menu = makeMenu()
        statusItem = item
    }

    func setCombinedStatus(_ combined: Bool) {
        guard combinedStatus != combined else { return }
        combinedStatus = combined
        updateStatusMenu()
    }

    @objc private func checkNow() {
        check(force: true)
    }

    @objc private func checkAfterWake(_ notification: Notification) {
        reloadRecords()
        check(force: true)
    }

    private func check(force: Bool) {
        guard !checking, !instances.isEmpty else { return }
        checking = true
        updateStatusMenu()
        let tool = home.appendingPathComponent("remote-jobs.py")
        let arguments = force ? ["poll", "--now"] : ["poll"]
        Task { [weak self] in
            let succeeded = await Task.detached { Self.run(tool, arguments) }.value
            guard let self else { return }
            retryAfter = succeeded ? 0 : Date().timeIntervalSince1970 + Self.checkInterval
            checking = false
            nextRefresh = 0
            refresh(muted: muted, volume: volume)
        }
    }

    @objc private func selectJob(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        openDetails(for: id)
    }

    @objc private func reminderDetails() {
        if let id = reminder?.target { openDetails(for: id) }
    }

    func openDetails(for id: String) {
        reloadRecords()
        if id.hasPrefix("instance:") {
            let host = String(id.dropFirst("instance:".count))
            if let instance = instances.first(where: { $0.host == host }) {
                showInstanceDetails(instance)
            }
            return
        }
        guard let job = records.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = job.name
        var rows = [
            "\(job.host) · \(job.label)",
            "最近检查 " + remoteCheckTime(job.lastChecked),
            "最近成功检查 " + remoteCheckTime(job.lastSuccessfulCheck),
            "最近日志 " + remoteCheckTime(job.lastLogAt),
        ]
        if let progress = job.progressLabel, job.progress != nil { rows.append("进度 " + progress) }
        if let reason = job.checkErrorLabel { rows.append("异常 " + reason) }
        if job.inProgress { rows.append(job.threshold == 0 ? "停滞提醒已关闭" : "停滞阈值 \(job.threshold) 分钟") }
        alert.informativeText = rows.joined(separator: "\n")
        alert.alertStyle = job.offline || job.stalled || job.checkErrorLabel != nil ? .warning : .informational
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 430, height: 120))
        let log = NSTextView(frame: scroll.bounds)
        log.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        log.isEditable = false
        log.isRichText = false
        log.textContainerInset = NSSize(width: 7, height: 7)
        let lines = job.logTail ?? []
        log.string = lines.isEmpty ? "暂无日志摘要" : lines.joined(separator: "\n")
        scroll.documentView = log
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        alert.accessoryView = scroll
        alert.addButton(withTitle: "关闭")
        let session = job.session.flatMap { UUID(uuidString: $0) == nil ? nil : $0 }
        let conversation = session.map { _ in alert.addButton(withTitle: "打开 Codex") }
        let threshold = job.inProgress ? alert.addButton(withTitle: "停滞阈值…") : nil
        alert.window.initialFirstResponder = alert.buttons.first
        NSApp.activate(ignoringOtherApps: true)
        let result = alert.runModal()
        let option = result.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        guard alert.buttons.indices.contains(option) else { return }
        if let session, alert.buttons[option] === conversation { openConversation?(session) }
        if alert.buttons[option] === threshold { configureThreshold(for: job) }
    }

    private func showInstanceDetails(_ instance: RemoteInstance) {
        let alert = NSAlert()
        alert.messageText = instance.host + " · " + instance.label
        let active = records.filter { $0.host == instance.host && $0.inProgress }
        var rows = [
            "\(active.count) 项任务运行中",
            "最近检查 " + remoteCheckTime(instance.lastChecked),
            "最近成功检查 " + remoteCheckTime(instance.lastSuccessfulCheck),
        ]
        rows.append("本机连接开始 " + remoteCheckTime(instance.connectionStart))
        if let reason = remoteErrorLabel(instance.lastCheckError) { rows.append("异常 " + reason) }
        alert.informativeText = rows.joined(separator: "\n")
        alert.alertStyle = instance.offline ? .warning : .informational
        alert.addButton(withTitle: "关闭")
        let canStop = active.isEmpty && instance.disconnectNoticeAt == nil
        if canStop { alert.addButton(withTitle: "停止监控此实例") }
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn, canStop else { return }
        let tool = home.appendingPathComponent("remote-jobs.py")
        let arguments = ["stop-monitoring", instance.host]
        Task { [weak self] in
            let saved = await Task.detached { Self.run(tool, arguments) }.value
            guard let self else { return }
            if saved {
                nextRefresh = 0
                refresh(muted: muted, volume: volume)
            } else {
                let error = NSAlert()
                error.messageText = "停止监控失败"
                error.informativeText = "此实例可能已有新任务运行，请重新查看实例详情。"
                error.runModal()
            }
        }
    }

    private func configureThreshold(for job: RemoteJob) {
        let alert = NSAlert()
        alert.messageText = "停滞提醒 · \(job.name)"
        alert.informativeText = "输入 0 到 1440 分钟。填 0 关闭这个任务的停滞提醒。"
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        input.integerValue = job.threshold
        alert.accessoryView = input
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = input
        while alert.runModal() == .alertFirstButtonReturn {
            guard let minutes = Int(input.stringValue.trimmingCharacters(in: .whitespaces)),
                  (0...1440).contains(minutes) else {
                NSSound.beep()
                continue
            }
            let tool = home.appendingPathComponent("remote-jobs.py")
            let arguments = ["stall", job.id, String(minutes)]
            Task { [weak self] in
                let saved = await Task.detached { Self.run(tool, arguments) }.value
                guard let self else { return }
                if saved {
                    nextRefresh = 0
                    refresh(muted: muted, volume: volume)
                } else {
                    let error = NSAlert()
                    error.messageText = "停滞阈值保存失败"
                    error.informativeText = "请重新打开远程任务详情再试。"
                    error.runModal()
                }
            }
            return
        }
    }

    nonisolated private static func run(_ tool: URL, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [tool.path] + arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func pendingNotices() -> [Notice] {
        let jobs = records.flatMap { job in
            var notices: [Notice] = []
            if let raisedAt = job.stallNoticeAt {
                notices.append(Notice(target: job.id, session: job.session, kind: .stalled, raisedAt: raisedAt))
            }
            if job.unread {
                let kind: RemoteReminderKind = job.status == "succeeded" ? .completed : .issue
                notices.append(Notice(target: job.id, session: job.session, kind: kind,
                                      raisedAt: job.completedAt ?? job.createdAt))
            }
            return notices
        }
        let connections = instances.compactMap { instance in
            instance.disconnectNoticeAt.map {
                Notice(target: "instance:" + instance.host, session: nil, kind: .disconnected, raisedAt: $0)
            }
        }
        return (jobs + connections).sorted { ($0.raisedAt, $0.soundKey) < ($1.raisedAt, $1.soundKey) }
    }

    private func notificationTitle(for notice: Notice) -> String {
        switch notice.kind {
        case .disconnected: return "实例连接中断"
        case .stalled: return "远程任务长时间无进展"
        case .completed: return "远程任务已完成"
        case .issue:
            switch records.first(where: { $0.id == notice.target })?.status {
            case "failed": return "远程任务运行失败"
            case "interrupted": return "远程任务已中断"
            default: return "远程任务启动未确认"
            }
        }
    }

    private func updateReminder(with notices: [Notice]) {
        guard !confirming, let pet = anchor?() else { return }
        let current = reminder.flatMap { shown in notices.first { $0.soundKey == shown.soundKey } }
        guard let notice = current ?? notices.first else {
            if reminder != nil { closeReminder() }
            return
        }
        let title: String
        let detail: String
        if notice.kind == .disconnected {
            let host = String(notice.target.dropFirst("instance:".count))
            guard let instance = instances.first(where: { $0.host == host }) else { return }
            title = "实例连接中断"
            let count = records.filter { $0.host == host && $0.inProgress }.count
            if instance.offline {
                let reason = count > 0 ? "\(count) 项任务状态待核对" :
                    remoteErrorLabel(instance.lastCheckError) ?? "暂时无法连接"
                detail = host + " · " + reason
            } else {
                detail = host + " · 连接已恢复"
            }
        } else if let first = records.first(where: { $0.id == notice.target }) {
            if notice.kind == .stalled {
                title = "远程任务长时间无进展"
                if first.offline {
                    detail = "\(first.name) · 实例连接中断"
                } else if first.stalled {
                    detail = "\(first.name) · 超过 \(first.threshold) 分钟"
                } else {
                    detail = "\(first.name) · \(first.inProgress ? "当前运行中" : first.label)"
                }
            } else {
                switch first.status {
                case "succeeded": title = "任务已完成"
                case "failed": title = "任务运行失败"
                case "interrupted": title = "任务已中断"
                default: title = "启动未确认"
                }
                detail = first.exitCode.flatMap { $0 == 0 ? nil : "\(first.name) · 退出码 \($0)" } ?? first.name
            }
        } else {
            return
        }
        guard reminder?.soundKey != notice.soundKey || reminderDetail != detail ||
              displayedBubbleTheme != bubbleTheme else { return }
        banner?.orderOut(nil)
        showReminder(title: title, detail: detail, anchor: pet)
        reminder = notice
        reminderDetail = detail
        if volume > 0, sounded.insert(notice.soundKey).inserted {
            sound = NSSound(named: NSSound.Name("Glass"))
            sound?.volume = volume
            sound?.play()
        }
    }

    private func closeReminder() {
        banner?.orderOut(nil)
        banner = nil
        displayedBubbleTheme = nil
        reminder = nil
        reminderDetail = ""
    }

    @objc private func confirmReminder() {
        guard let reminder, !confirming else { return }
        confirming = true
        confirmationButton?.isEnabled = false
        let tool = home.appendingPathComponent("remote-jobs.py")
        let target = reminder.kind == .disconnected ? String(reminder.target.dropFirst("instance:".count))
            : reminder.target
        var arguments = ["ack", target]
        if reminder.kind == .disconnected { arguments.append("--disconnect") }
        if reminder.kind == .stalled { arguments.append("--stall") }
        let command = arguments
        Task { [weak self] in
            let saved = await Task.detached { Self.run(tool, command) }.value
            guard let self else { return }
            confirming = false
            if saved {
                closeReminder()
                nextRefresh = 0
                refresh(muted: muted, volume: volume)
            } else {
                confirmationButton?.isEnabled = true
            }
        }
    }

    func repositionReminder() {
        guard let banner, let pet = anchor?() else { return }
        positionPetBubble(banner, beside: pet)
    }

    private func showReminder(title: String, detail: String, anchor: NSPanel) {
        let headline = NSTextField(labelWithString: title)
        headline.font = .boldSystemFont(ofSize: 14)
        headline.textColor = bubbleTheme.headline
        headline.lineBreakMode = .byTruncatingTail
        let subtitle = NSTextField(labelWithString: detail)
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = bubbleTheme.detail
        subtitle.lineBreakMode = .byTruncatingTail
        subtitle.toolTip = detail

        let postal = bubbleTheme == .paper
        let left: CGFloat = postal ? 71 : 43
        let right: CGFloat = postal ? 67 : 36
        let buttonWidth: CGFloat = 45
        let spacing: CGFloat = 9
        let actionsWidth = 2 * buttonWidth + 4
        let content = max(headline.fittingSize.width, subtitle.fittingSize.width)
        let available = (anchor.screen ?? NSScreen.main)?.visibleFrame.width ?? 440
        let limit = min(440, max(160, available - 12))
        let width = ceil(min(limit, max(postal ? 324 : 0, left + content + spacing + actionsWidth + right)))
        let size = NSSize(width: width, height: postal ? 103 : 82)

        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false

        let background = bubbleTheme.background(in: NSRect(origin: .zero, size: size))
        let textWidth = max(20, width - left - right - spacing - actionsWidth)
        headline.frame = NSRect(x: left, y: postal ? 56 : 42, width: textWidth, height: 18)
        subtitle.frame = NSRect(x: left, y: postal ? 38 : 25, width: textWidth, height: 16)
        background.addSubview(headline)
        background.addSubview(subtitle)

        let button = PetBubbleButton(title: "确认", target: self, action: #selector(confirmReminder))
        button.frame = NSRect(x: width - right - buttonWidth, y: postal ? 41 : 28, width: buttonWidth, height: 26)
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 6
        button.layer?.borderWidth = 1
        let confirmColors = bubbleTheme.confirm
        button.layer?.borderColor = confirmColors.border.cgColor
        button.layer?.backgroundColor = confirmColors.fill.cgColor
        button.attributedTitle = NSAttributedString(string: "确认", attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: confirmColors.ink
        ])
        background.addSubview(button)
        let details = PetBubbleButton(title: "详情", target: self, action: #selector(reminderDetails))
        details.frame = NSRect(x: button.frame.minX - buttonWidth - 4, y: button.frame.minY,
                               width: buttonWidth, height: 26)
        details.isBordered = false
        details.attributedTitle = NSAttributedString(string: "详情", attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: bubbleTheme.action
        ])
        background.addSubview(details)
        panel.contentView = background
        confirmationButton = button
        banner = panel
        displayedBubbleTheme = bubbleTheme
        repositionReminder()
        panel.orderFrontRegardless()
    }
}

@MainActor
func positionPetBubble(_ bubble: NSPanel, beside pet: NSPanel, avoiding other: NSRect? = nil) {
    guard let screen = pet.screen ?? NSScreen.main else { return }
    let bounds = screen.visibleFrame.insetBy(dx: 4, dy: 4)
    let gap: CGFloat = 7
    let anchor = pet.frame
    let size = bubble.frame.size
    let sideY = anchor.midY - size.height / 2
    let centerX = anchor.midX - size.width / 2
    var positions = [
        NSPoint(x: anchor.maxX + gap, y: sideY),
        NSPoint(x: anchor.minX - gap - size.width, y: sideY),
        NSPoint(x: centerX, y: anchor.maxY + gap),
        NSPoint(x: centerX, y: anchor.minY - gap - size.height),
    ]
    if let other {
        positions.append(NSPoint(x: other.minX, y: other.maxY + gap))
        positions.append(NSPoint(x: other.minX, y: other.minY - size.height - gap))
    }
    let clamped = positions.map {
        NSRect(origin: NSPoint(x: max(bounds.minX, min($0.x, bounds.maxX - size.width)),
                               y: max(bounds.minY, min($0.y, bounds.maxY - size.height))), size: size)
    }
    let frame = clamped.first { candidate in
        !candidate.intersects(anchor) && other.map { !candidate.intersects($0) } != false
    } ?? clamped[0]
    if bubble.frame.origin != frame.origin { bubble.setFrameOrigin(frame.origin) }
}

@MainActor
final class ApprovalBubble: NSObject {
    struct Entry: Equatable {
        let session: String
        let title: String
        let method: String

        var label: String {
            let kind: String
            switch method {
            case "item/permissions/requestApproval", "request_permissions": kind = "权限请求"
            case "item/commandExecution/requestApproval", "execCommandApproval", "Bash": kind = "命令执行"
            case "item/fileChange/requestApproval", "applyPatchApproval", "apply_patch": kind = "文件修改"
            case "mcpServer/elicitation/request": kind = "连接器确认"
            case "item/tool/requestUserInput", "item/tool/requestOptionPicker", "request_user_input": kind = "等待输入"
            default: kind = "待审批"
            }
            return "\(kind) · \(title)"
        }
    }

    private var panel: NSPanel?
    private var entries: [Entry] = []
    private var displayedBubbleTheme: PetBubbleTheme?
    var bubbleTheme: PetBubbleTheme = .crystal
    var openConversation: ((String) -> Void)?

    func show(_ entries: [Entry], beside pet: NSPanel, avoiding other: NSRect?) {
        guard !entries.isEmpty else { hide(); return }
        if self.entries != entries || panel == nil || displayedBubbleTheme != bubbleTheme {
            hide()
            self.entries = entries
            panel = makePanel(entries, beside: pet)
            displayedBubbleTheme = bubbleTheme
        }
        reposition(beside: pet, avoiding: other)
        if panel?.isVisible == false { panel?.orderFrontRegardless() }
    }

    func reposition(beside pet: NSPanel, avoiding other: NSRect?) {
        if let panel { positionPetBubble(panel, beside: pet, avoiding: other) }
    }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
        entries = []
        displayedBubbleTheme = nil
    }

    private func makePanel(_ entries: [Entry], beside pet: NSPanel) -> NSPanel {
        let rowHeight: CGFloat = 24
        let postal = bubbleTheme == .paper
        let left: CGFloat = postal ? 71 : 46
        let right: CGFloat = postal ? 67 : 46
        let rowFont = NSFont.systemFont(ofSize: 12, weight: .medium)
        let needed = entries.map { ($0.label as NSString).size(withAttributes: [.font: rowFont]).width }.max() ?? 0
        let screenWidth = (pet.screen ?? NSScreen.main)?.visibleFrame.width ?? 400
        let listHeight = rowHeight * CGFloat(min(entries.count, 4))
        let height = (postal ? 78 : 67) + listHeight
        let width = ceil(min(390, screenWidth - 8, max(postal ? 310 : 188, height * 2.1, needed + left + right + 25)))
        let size = NSSize(width: width, height: height)
        let frame = NSRect(origin: .zero, size: size)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false

        let artwork = bubbleTheme.background(in: frame)
        let header = NSTextField(labelWithString: "\(entries.count) 项待确认")
        header.font = .boldSystemFont(ofSize: 13)
        header.textColor = bubbleTheme == .paper ? bubbleTheme.headline : .white
        let rowWidth = width - left - right
        header.frame = NSRect(x: left, y: size.height - 42, width: rowWidth, height: 17)
        artwork.addSubview(header)

        let list = NSScrollView(frame: NSRect(x: left, y: postal ? 27 : 23, width: rowWidth, height: listHeight))
        list.drawsBackground = false
        list.hasVerticalScroller = entries.count > 4
        list.autohidesScrollers = true
        let content = NSView(frame: NSRect(x: 0, y: 0, width: rowWidth,
                                           height: rowHeight * CGFloat(entries.count)))
        for (index, entry) in entries.enumerated() {
            let button = PetBubbleButton(title: "", target: self, action: #selector(selectEntry(_:)))
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .left
            paragraph.lineBreakMode = .byTruncatingTail
            button.attributedTitle = NSAttributedString(string: "\(entry.label)  ›", attributes: [
                .font: rowFont, .foregroundColor: bubbleTheme.action,
                .paragraphStyle: paragraph,
            ])
            button.isBordered = false
            button.alignment = .left
            button.tag = index
            button.toolTip = entry.label
            button.setAccessibilityLabel(entry.label)
            button.frame = NSRect(x: 0, y: content.bounds.height - CGFloat(index + 1) * rowHeight,
                                  width: rowWidth, height: rowHeight)
            content.addSubview(button)
        }
        list.documentView = content
        list.contentView.scroll(to: NSPoint(x: 0, y: max(0, content.bounds.height - listHeight)))
        artwork.addSubview(list)
        panel.contentView = artwork
        return panel
    }

    @objc private func selectEntry(_ sender: NSButton) {
        guard entries.indices.contains(sender.tag) else { return }
        openConversation?(entries[sender.tag].session)
    }
}

private final class PetBubbleButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

enum PostOfficeArtwork {
    private static let bubble = image(named: "PostOfficeBubble")
    private static let timer = image(named: "PostOfficeTimer")
    static let stamp = image(named: "PostOfficeStamp")

    static func drawBubble(in bounds: NSRect) {
        draw(bubble, in: bounds, columns: [0, 0.23, 0.78, 1], rows: [0, 0.50, 0.73, 1],
             edges: NSEdgeInsets(top: 25, left: 68, bottom: 45, right: 61))
    }

    static func drawTimer(in bounds: NSRect) {
        draw(timer, in: bounds, columns: [0, 0.20, 0.85, 1], rows: [0, 1],
             edges: NSEdgeInsets(top: 0, left: 31, bottom: 0, right: 25))
    }

    private static func image(named name: String) -> NSImage? {
        Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "Tingting")
            .flatMap { NSImage(contentsOf: $0) }
    }

    private static func draw(_ image: NSImage?, in bounds: NSRect, columns: [CGFloat],
                             rows: [CGFloat], edges: NSEdgeInsets) {
        guard let image else {
            NSColor(srgbRed: 0.98, green: 0.91, blue: 0.78, alpha: 1).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 7, yRadius: 7).fill()
            return
        }
        let x = [bounds.minX, bounds.minX + min(edges.left, bounds.width / 3),
                 bounds.maxX - min(edges.right, bounds.width / 3), bounds.maxX]
        let y = rows.count == 2 ? [bounds.minY, bounds.maxY] :
            [bounds.minY, bounds.minY + min(edges.bottom, bounds.height * 0.46),
             bounds.maxY - min(edges.top, bounds.height / 3), bounds.maxY]
        // Stretch the plain paper through the center and keep the illustrated corners proportional.
        for column in 0..<(columns.count - 1) {
            for row in 0..<(rows.count - 1) {
                let source = NSRect(x: columns[column] * image.size.width, y: rows[row] * image.size.height,
                                    width: (columns[column + 1] - columns[column]) * image.size.width,
                                    height: (rows[row + 1] - rows[row]) * image.size.height)
                let target = NSRect(x: x[column], y: y[row], width: x[column + 1] - x[column],
                                    height: y[row + 1] - y[row])
                image.draw(in: target, from: source, operation: .sourceOver, fraction: 1)
            }
        }
    }
}

private final class PostOfficeReminderFrame: NSView {
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        PostOfficeArtwork.drawBubble(in: bounds)
    }
}

final class CrystalReminderFrame: NSView {
    private static let artwork = Bundle.main.url(forResource: "remote-crystal-frame", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) }

    override func draw(_ dirtyRect: NSRect) {
        Self.drawArtwork(in: bounds)
    }

    static func drawArtwork(in bounds: NSRect, borderScale: CGFloat = 1) {
        guard let image = artwork else {
            NSColor(srgbRed: 0.10, green: 0.20, blue: 0.38, alpha: 1).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 8, dy: 9), xRadius: 12, yRadius: 12).fill()
            return
        }
        // Stretch the areas between the crystal clusters and the center jewel.
        let stops: [CGFloat] = [0, 0.19, 0.41, 0.59, 0.76, 1]
        let widths = zip(stops, stops.dropFirst()).map { ($1 - $0) * image.size.width }
        let scale = bounds.height / image.size.height
        let leftEdge = widths[0] * scale * borderScale
        let rightEdge = widths[4] * scale * borderScale
        let jewel = widths[2] * scale
        let fixed = leftEdge + jewel + rightEdge
        let flexible = max(0, bounds.width - fixed)
        let leftFlex = flexible * widths[1] / (widths[1] + widths[3])
        let destinations = [leftEdge, leftFlex, jewel, flexible - leftFlex, rightEdge]
        let sourceRows: [CGFloat] = borderScale == 1 ? [0, 1] : [0, 0.22, 0.73, 1]
        let targetRows: [CGFloat] = borderScale == 1 ? [0, 1] : [0, 0.22 * borderScale, 1 - 0.27 * borderScale, 1]
        var x: CGFloat = 0
        for i in destinations.indices {
            for j in 0..<(sourceRows.count - 1) {
                image.draw(in: NSRect(x: x, y: targetRows[j] * bounds.height,
                                      width: destinations[i], height: (targetRows[j + 1] - targetRows[j]) * bounds.height),
                           from: NSRect(x: stops[i] * image.size.width, y: sourceRows[j] * image.size.height,
                                        width: widths[i], height: (sourceRows[j + 1] - sourceRows[j]) * image.size.height),
                           operation: .sourceOver, fraction: 1)
            }
            x += destinations[i]
        }
    }
}
