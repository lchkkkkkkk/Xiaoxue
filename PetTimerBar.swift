import AppKit
import SQLite3

struct PetTimerClock: Decodable {
    let startedAt: TimeInterval
    let pausedSeconds: TimeInterval
    let pausedAt: TimeInterval?
    var name: String? = nil
}

struct PetTimerEntry {
    let id: String
    let title: String
    let clock: PetTimerClock
    var displayTitle: String? = nil
    var connectionInterrupted = false
    var waitingForConnection = false
    var monitorNote: String? = nil
    var startedAt: TimeInterval { clock.startedAt }

    func duration(at now: TimeInterval) -> String {
        if waitingForConnection { return "核对连接" }
        let elapsed = Int(max(0, (clock.pausedAt ?? now) - clock.startedAt - clock.pausedSeconds))
        if elapsed >= 3600 {
            return String(format: "%02d:%02d:%02d", elapsed / 3600, elapsed / 60 % 60, elapsed % 60)
        }
        return String(format: "%02d:%02d", elapsed / 60, elapsed % 60)
    }
}

@MainActor
final class PetTimerBar: NSObject, NSMenuDelegate {
    private enum DisplayMode: String, CaseIterable {
        case automatic, compact, expanded

        var title: String {
            switch self {
            case .automatic: return "自动"
            case .compact: return "紧凑"
            case .expanded: return "完整计时"
            }
        }
    }

    private nonisolated static let taskNameBudget = 15
    private var imagePadding: CGFloat { theme == .paper ? 34 : 22 }
    private let groupGap: CGFloat = 13
    private let displayPreference = "desktopPetTimerBarDisplay"
    private lazy var displayMode = UserDefaults.standard.string(forKey: displayPreference)
        .flatMap(DisplayMode.init(rawValue:)) ?? .automatic
    private var item: NSStatusItem?
    private var tasks: [PetTimerEntry] = []
    private var instances: [PetTimerEntry] = []
    private var selectedTask: String?
    private var selectedInstance: String?
    private var lastContent = ""
    private var fallbackStarts: [String: TimeInterval] = [:]
    private var names: [String: String] = [:]
    private var titleRetryAt: [String: TimeInterval] = [:]
    private var now: TimeInterval = 0
    private var compactIsVisible = false
    var hasVisibleTimers: Bool { !lastContent.isEmpty }
    var remoteMenu: (() -> NSMenuItem?)?
    var healthMenu: (() -> NSMenuItem?)?
    var appearanceMenu: (() -> NSMenuItem?)?
    var theme: PetBubbleTheme = .crystal {
        didSet { if oldValue != theme { redraw() } }
    }

    func sessionName(_ session: String) -> String {
        names[session] ?? "会话 \(session.suffix(4))"
    }

    func update(active: [String: Set<String>], clocks: [String: PetTimerClock],
                instances: [PetTimerEntry], now: TimeInterval = Date().timeIntervalSince1970) {
        self.now = now
        let activeIDs = Set(active.values.flatMap { $0 })
        fallbackStarts = fallbackStarts.filter { activeIDs.contains($0.key) }
        names = names.filter { active[$0.key] != nil }
        titleRetryAt = titleRetryAt.filter { active[$0.key] != nil }
        for (session, turns) in active where now >= (titleRetryAt[session] ?? 0)
            && turns.contains(where: { clocks[$0]?.name == nil }) {
            names[session] = titleForSession(session) ?? names[session]
            titleRetryAt[session] = now + 15
        }

        tasks = active.flatMap { session, turns in
            turns.map { turn in
                let clock: PetTimerClock
                if let tracked = clocks[turn] {
                    clock = tracked
                } else {
                    let start = fallbackStarts[turn] ?? Self.uuidStart(turn) ?? now
                    fallbackStarts[turn] = start
                    clock = PetTimerClock(startedAt: start, pausedSeconds: 0, pausedAt: nil)
                }
                let title = clock.name ?? names[session] ?? "任务 \(session.suffix(4))"
                return PetTimerEntry(id: turn, title: title, clock: clock)
            }
        }.sorted(by: Self.recency)
        self.instances = instances.sorted(by: Self.recency)
        if !tasks.contains(where: { $0.id == selectedTask }) { selectedTask = tasks.first?.id }
        if !self.instances.contains(where: { $0.id == selectedInstance }) {
            selectedInstance = self.instances.first?.id
        }
        redraw()
    }

    private static func recency(_ lhs: PetTimerEntry, _ rhs: PetTimerEntry) -> Bool {
        if lhs.startedAt == rhs.startedAt { return lhs.id < rhs.id }
        return lhs.startedAt > rhs.startedAt
    }

    private static func uuidStart(_ value: String) -> TimeInterval? {
        let raw = value.replacingOccurrences(of: "-", with: "")
        guard raw.count == 32, raw.dropFirst(12).first == "7",
              let stamp = UInt64(raw.prefix(12), radix: 16) else { return nil }
        return Double(stamp) / 1000
    }

    private func titleForSession(_ session: String) -> String? {
        guard UUID(uuidString: session) != nil else { return nil }
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/state_5.sqlite")
        var database: OpaquePointer?
        let status = sqlite3_open_v2(path.path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        defer { sqlite3_close(database) }
        guard status == SQLITE_OK else { return nil }
        var query: OpaquePointer?
        let sql = "SELECT COALESCE(NULLIF(trim(name),''), NULLIF(trim(title),'')) FROM threads WHERE id = ?"
        guard sqlite3_prepare_v2(database, sql, -1, &query, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(query) }
        let copyString = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(query, 1, session, -1, copyString)
        guard sqlite3_step(query) == SQLITE_ROW, let text = sqlite3_column_text(query, 0) else { return nil }
        let name = String(cString: text).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return name.isEmpty ? nil : name
    }

    static func shortTitle(_ title: String, limit: Int = 12) -> String {
        let clean = title.replacingOccurrences(of: #"^(请帮我|帮我|给我|麻烦|请)(\s+)?"#,
                                               with: "", options: .regularExpression)
        let name = clean.isEmpty ? title : clean
        let units = { (text: String) in
            text.reduce(0) { $0 + ($1.isASCII ? 1 : 2) }
        }
        guard units(name) > limit else { return name }
        var head = ""
        for character in name {
            let candidate = head + String(character)
            guard units(candidate) <= limit - 2 else { break }
            head = candidate
        }
        return head + "…"
    }

    private func shortName(for entry: PetTimerEntry, among entries: [PetTimerEntry]) -> String {
        let displayTitle = entry.displayTitle ?? entry.title
        let short = Self.shortTitle(displayTitle)
        let collisions = entries.filter { Self.shortTitle($0.displayTitle ?? $0.title) == short }
        guard collisions.count > 1 else { return short }
        // If similar titles diverge only at the end, expose that distinguishing suffix.
        let suffix = String(entry.title.suffix(3))
        if collisions.filter({ String($0.title.suffix(3)) == suffix }).count == 1 {
            return Self.shortTitle(displayTitle, limit: 7) + suffix
        }
        let place = entries.firstIndex { $0.id == entry.id }.map { $0 + 1 } ?? 1
        return "\(Self.shortTitle(displayTitle, limit: 10))·\(place)"
    }

    private static func taskName(_ title: String, budget: Int = taskNameBudget) -> String {
        let cleaned = title.replacingOccurrences(
            of: #"^(?:请帮我|帮我|给我|麻烦|请|能不能|能否)[\s，、：:]*"#, with: "", options: .regularExpression
        )
        let name = (cleaned.isEmpty ? title : cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        var remaining = budget
        var end = name.startIndex
        for character in name {
            let units = character.isASCII ? 1 : 3
            guard remaining >= units else { break }
            remaining -= units
            name.formIndex(after: &end)
        }
        return String(name[..<end]).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
    }

    private func shortTaskName(for entry: PetTimerEntry, among entries: [PetTimerEntry]) -> String {
        let short = Self.taskName(entry.title)
        let matches = entries.filter { Self.taskName($0.title) == short }
        guard matches.count > 1,
              let position = matches.firstIndex(where: { $0.id == entry.id }) else { return short }
        let number = String(position + 1)
        return Self.taskName(entry.title, budget: Self.taskNameBudget - number.count) + number
    }

    private struct Group {
        let label: String
        let name: String
        let time: String
        let index: String?
    }

    private func group(_ entries: [PetTimerEntry], selected id: String?, label: String,
                       visibleCount: Int = 1, isTask: Bool = false) -> Group? {
        guard let position = entries.firstIndex(where: { $0.id == id }) else { return nil }
        let entry = entries[position]
        let index = entries.count > visibleCount ? "\(position + 1)/\(entries.count)" : nil
        let name = isTask ? shortTaskName(for: entry, among: entries) : shortName(for: entry, among: entries)
        let time = entry.connectionInterrupted ? "断线" : entry.duration(at: now)
        return Group(label: label, name: name, time: time, index: index)
    }

    private func redraw() {
        let otherTask = tasks.first { $0.id != selectedTask }?.id
        let groups = [
            group(tasks, selected: selectedTask, label: "思考", visibleCount: 2, isTask: true),
            group(tasks, selected: otherTask, label: "", visibleCount: 2, isTask: true),
            group(instances, selected: selectedInstance, label: "实例")
        ].compactMap { $0 }
        if groups.isEmpty {
            if !lastContent.isEmpty { item?.isVisible = false }
            lastContent = ""
            compactIsVisible = false
            return
        }
        let wasEmpty = lastContent.isEmpty
        let status = item ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if item == nil {
            status.autosaveName = "XiaoxueTaskTimers"
            let menu = NSMenu(title: "小雪计时")
            menu.delegate = self
            menu.autoenablesItems = false
            status.menu = menu
            item = status
        }
        if wasEmpty { status.isVisible = true }
        let labels = makeLabels(groups)
        let expandedWidth = ceil(labels.reduce(2 * imagePadding, { $0 + $1.size().width }) + groupGap * CGFloat(labels.count - 1))
        let compact = useCompactMode(for: status, width: expandedWidth + 2)
        let disconnected = instances.contains(where: \.connectionInterrupted)
        let summary = groups.map { "\($0.label) \($0.name) \($0.time) \($0.index ?? "")" }.joined(separator: " | ")
        let signature = "\(theme)|\(compact)|\(disconnected)|\(summary)"
        guard signature != lastContent else { return }
        lastContent = signature
        compactIsVisible = compact
        if compact {
            status.length = NSStatusBar.system.thickness
            status.button?.image = compactImage(disconnected: disconnected)
        } else {
            status.length = expandedWidth + 2
            status.button?.image = makeImage(labels, width: expandedWidth)
        }
        status.button?.imagePosition = .imageOnly
        let name = theme.characterName
        status.menu?.title = "\(name)计时"
        status.button?.toolTip = disconnected ? "\(name) · 有实例断线" : "\(name)计时"
        status.button?.setAccessibilityLabel("\(name)计时 \(summary)")
    }

    private func compactImage(disconnected: Bool) -> NSImage? {
        let symbol = theme.statusIcon(symbol: theme == .paper ? "pencil" : "snowflake",
                                      label: "\(theme.characterName)计时")
        guard disconnected, let symbol else { return symbol }
        let tinted = theme == .paper ? symbol :
            symbol.withSymbolConfiguration(.init(paletteColors: [.systemBlue])) ?? symbol
        return NSImage(size: NSSize(width: 22, height: 22), flipped: false) { _ in
            tinted.draw(in: NSRect(x: 2, y: 3, width: 16, height: 16))
            NSColor.systemOrange.setFill()
            NSBezierPath(ovalIn: NSRect(x: 15, y: 13, width: 7, height: 7)).fill()
            return true
        }
    }

    private func useCompactMode(for status: NSStatusItem, width: CGFloat) -> Bool {
        switch displayMode {
        case .compact: return true
        case .expanded: return false
        case .automatic:
            guard let window = status.button?.window, let screen = window.screen,
                  window.frame.maxX > screen.frame.minX else { return compactIsVisible }
            let leftEdge = screen.auxiliaryTopRightArea?.minX ?? (screen.frame.minX + screen.frame.width / 3)
            let systemSpacing = max(0, window.frame.width - status.length)
            return window.frame.maxX - width - systemSpacing < leftEdge
        }
    }

    private func makeLabels(_ groups: [Group]) -> [NSAttributedString] {
        let foreground = theme.headline
        let accent = theme == .paper ? theme.detail : NSColor(srgbRed: 0.72, green: 0.88, blue: 1, alpha: 1)
        let label = NSFont.systemFont(ofSize: 10, weight: .medium)
        let name = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let time = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold)
        return groups.map { group -> NSAttributedString in
            let prefix = group.label.isEmpty ? "" : "\(group.label)·"
            let text = NSMutableAttributedString(string: prefix, attributes: [.font: label, .foregroundColor: accent])
            text.append(NSAttributedString(string: group.name + "  ", attributes: [.font: name, .foregroundColor: foreground]))
            let warning = theme == .paper ? NSColor(srgbRed: 0.56, green: 0.23, blue: 0.13, alpha: 1)
                : NSColor(srgbRed: 1, green: 0.80, blue: 0.51, alpha: 1)
            let timerColor = group.time == "断线" ? warning : foreground
            text.append(NSAttributedString(string: group.time, attributes: [.font: time, .foregroundColor: timerColor]))
            if let index = group.index {
                text.append(NSAttributedString(string: "  " + index, attributes: [.font: label, .foregroundColor: accent]))
            }
            return text
        }
    }

    private func makeImage(_ strings: [NSAttributedString], width: CGFloat) -> NSImage {
        let borderScale: CGFloat = 1.35
        let height: CGFloat = 22
        let image = NSImage(size: NSSize(width: width, height: height))
        image.lockFocus()
        let bounds = NSRect(x: 0, y: 0, width: width, height: height)
        if theme == .paper {
            PostOfficeArtwork.drawTimer(in: bounds)
        } else {
            NSGraphicsContext.saveGraphicsState()
            let verticalScale: CGFloat = 1.35
            if let context = NSGraphicsContext.current?.cgContext {
                context.translateBy(x: 0, y: (height - height * verticalScale) / 2)
                context.scaleBy(x: 1, y: verticalScale)
            }
            CrystalReminderFrame.drawArtwork(in: bounds, borderScale: borderScale)
            NSGraphicsContext.restoreGraphicsState()
        }
        let divider = theme == .paper ? theme.confirm.border :
            NSColor(srgbRed: 0.72, green: 0.88, blue: 1, alpha: 1)
        var x = imagePadding
        for (index, text) in strings.enumerated() {
            let size = text.size()
            text.draw(at: NSPoint(x: x, y: floor((height - size.height) / 2)))
            x += size.width
            if index + 1 < strings.count {
                divider.withAlphaComponent(0.58).setFill()
                NSBezierPath(rect: NSRect(x: floor(x + groupGap / 2), y: 7, width: 1, height: 8)).fill()
                x += groupGap
            }
        }
        image.unlockFocus()
        image.isTemplate = false
        return image
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let entries = [("任务", tasks, selectedTask, #selector(selectTask(_:))),
                       ("实例", instances, selectedInstance, #selector(selectInstance(_:)))]
        for (label, rows, selected, action) in entries where !rows.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            let heading = NSMenuItem(title: "\(label) · \(rows.count)", action: nil, keyEquivalent: "")
            heading.isEnabled = false
            menu.addItem(heading)
            for row in rows {
                let name = String(row.title.prefix(58)) + (row.title.count > 58 ? "…" : "")
                let details = [row.connectionInterrupted ? "断线" : nil, row.monitorNote].compactMap { $0 }
                let status = details.isEmpty ? "" : " · " + details.joined(separator: " · ")
                let option = menu.addItem(withTitle: "\(name)   \(row.duration(at: now))\(status)", action: action, keyEquivalent: "")
                option.target = self
                option.representedObject = row.id
                option.toolTip = row.title
                option.state = row.id == selected ? .on : .off
            }
        }
        menu.addItem(.separator())
        menu.addItem(displayMenuItem())
        if let item = appearanceMenu?() { menu.addItem(item) }
        if let item = remoteMenu?() { menu.addItem(item) }
        if let item = healthMenu?() { menu.addItem(item) }
    }

    func displayMenuItem() -> NSMenuItem {
        let menu = NSMenu(title: "顶栏显示")
        for mode in DisplayMode.allCases {
            let option = menu.addItem(withTitle: mode.title, action: #selector(selectDisplayMode(_:)), keyEquivalent: "")
            option.target = self
            option.representedObject = mode.rawValue
            option.state = displayMode == mode ? .on : .off
        }
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    @objc private func selectDisplayMode(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String, let mode = DisplayMode(rawValue: value) else { return }
        displayMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: displayPreference)
        redraw()
    }

    @objc private func selectTask(_ sender: NSMenuItem) {
        selectedTask = sender.representedObject as? String
        redraw()
    }

    @objc private func selectInstance(_ sender: NSMenuItem) {
        selectedInstance = sender.representedObject as? String
        redraw()
    }
}
