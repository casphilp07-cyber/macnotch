import AppKit
import SwiftUI

/// One Claude Code session or one long-running terminal command.
/// Written as JSON by scripts/claude-hook.sh and scripts/notch.zsh.
struct CodingSession: Identifiable, Equatable, Decodable {
    enum Status: String, Decodable { case running, waiting, done, failed, idle }
    let id: String
    let kind: String
    var status: Status
    var prompt: String?
    var activity: String?
    var cwd: String?
    var tty: String?
    var pid: Int32?
    var bundle: String?
    var transcript: String?
    var code: Int?
    var inNotch: Bool?
    /// Subagents only: the session they belong to and their type, e.g. "Explore".
    var parent: String?
    var agentType: String?
    var started: Double?
    var updated: Double

    // Filled in from the transcript.
    var title: String?
    var model: String?
    var lastReply: String?
    /// Percent of the context window in use, from the status line script.
    var context: Double?
    var agents: [CodingSession]? = nil

    var isClaude: Bool { kind == "claude" }
    var project: String { cwd.map { ($0 as NSString).lastPathComponent } ?? "Terminal" }
    var isActive: Bool { status == .running || status == .waiting }
    /// The session or one of its subagents needs an answer / is working.
    var anyWaiting: Bool { status == .waiting || (agents ?? []).contains { $0.status == .waiting } }
    var anyRunning: Bool { status == .running || (agents ?? []).contains { $0.status == .running } }
}

/// A tool call Claude wants approved. Written by scripts/permission-hook.sh, which waits for the answer.
struct PermissionRequest: Identifiable, Equatable, Decodable {
    let id: String
    let session: String
    var agent: String?
    var agentType: String?
    let tool: String
    var title: String?
    let detail: String
    var cwd: String?
    let pid: Int32
    let created: Double
    var project: String { cwd.map { ($0 as NSString).lastPathComponent } ?? "Claude" }
    /// Id of the row the request belongs to: the subagent if one asked, otherwise the session.
    var owner: String { agent.map { "agent-" + session.dropFirst("claude-".count) + "-" + $0 } ?? session }
    var toolName: String {
        switch tool {
        case "Bash", "Monitor": "Befehl ausführen"
        case "Edit", "NotebookEdit": "Datei bearbeiten"
        case "Write": "Datei schreiben"
        case "WebFetch": "Webseite laden"
        default: tool.replacingOccurrences(of: "mcp__", with: "").replacingOccurrences(of: "__", with: " · ")
        }
    }
}

/// Subscription limits as Claude Code reports them.
struct UsageLimits: Equatable, Decodable {
    struct Window: Equatable, Decodable {
        let used_percentage: Double
        let resets_at: Double
        /// A window that has run out starts again at zero.
        var used: Double { resets_at < Date().timeIntervalSince1970 ? 0 : used_percentage }
        var expired: Bool { resets_at < Date().timeIntervalSince1970 }
    }
    var five_hour: Window?
    var seven_day: Window?
}

@MainActor
final class CodingModel: ObservableObject {
    @Published private(set) var sessions: [CodingSession] = []
    @Published private(set) var permissions: [PermissionRequest] = []
    @Published private(set) var limits: UsageLimits?
    /// Called with newly arrived requests whenever the list of open requests changes.
    var onPermissionsChanged: (([PermissionRequest]) -> Void)?

    var runningCount: Int { sessions.count { $0.anyRunning && !$0.anyWaiting } }
    var waitingCount: Int { sessions.count { $0.anyWaiting } }

    nonisolated private static let base = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/MacNotch")
    nonisolated private static let dir = base.appendingPathComponent("sessions")
    nonisolated private static let permissionDir = base.appendingPathComponent("permissions")
    private let queue = DispatchQueue(label: "macnotch.coding", qos: .utility)
    private var watchers: [DispatchSourceFileSystemObject] = []
    private var timer: Timer?
    private var loading = false
    private var reloadAgain = false

    func start() {
        for d in [Self.dir, Self.permissionDir] {
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            let fd = Darwin.open(d.path, O_EVTONLY)
            guard fd >= 0 else { continue }
            // Files are replaced by rename, which counts as a write to the directory.
            let w = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
            w.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.reload() } }
            w.setCancelHandler { Darwin.close(fd) }
            w.resume()
            watchers.append(w)
        }
        // Catches what no hook reports: closed terminals, interrupted turns, new titles.
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
        reload()
    }

    // MARK: Finished but not looked at yet

    /// Sessions that finished, until the user has seen it: on the Coding page, in their terminal tab,
    /// or because the session continued or closed.
    @Published private var unseen: [String: Date] = [:]
    /// nil: nothing new. true: at least one of them failed.
    var unseenFailed: Bool? {
        unseen.isEmpty ? nil : sessions.contains { unseen[$0.id] != nil && $0.status == .failed }
    }

    var unseenCount: Int { unseen.count }
    func isUnseen(_ id: String) -> Bool { unseen[id] != nil }

    func markSeen(_ id: String) {
        if unseen[id] != nil { withAnimation(.snappy(duration: 0.25)) { unseen[id] = nil } }
    }

    private var pageShown: Date?
    func pageAppeared() { pageShown = Date() }
    /// Everything that was on screen for a moment counts as read; a quick pass over the page doesn't.
    func pageDisappeared() {
        defer { pageShown = nil }
        guard let shown = pageShown, Date().timeIntervalSince(shown) > 1 else { return }
        let left = unseen.filter { Date().timeIntervalSince($0.value) < 1 }
        if left != unseen { withAnimation(.snappy(duration: 0.25)) { unseen = left } }
    }

    private var checkingTab = false
    /// Read in the terminal itself: its tab is in front and the user did something since it finished.
    private func checkFrontTab() {
        guard !unseen.isEmpty, !checkingTab, let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return }
        let script: String
        switch front {
        case "com.apple.Terminal": script = "tell application \"Terminal\" to tty of selected tab of front window"
        case "com.googlecode.iterm2": script = "tell application \"iTerm2\" to tty of current session of current window"
        default: return
        }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        let candidates = sessions.filter { s in
            s.tty != nil && (s.bundle ?? "com.apple.Terminal") == front
                && unseen[s.id].map { Date().timeIntervalSince($0) > idle + 1 } == true
        }
        guard !candidates.isEmpty else { return }
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { _ in
            let tty = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            DispatchQueue.main.async {
                self.checkingTab = false
                for s in candidates where tty == "/dev/" + (s.tty ?? "?") { self.markSeen(s.id) }
            }
        }
        checkingTab = true
        do { try p.run() } catch { checkingTab = false }
    }

    private func updateUnseen(old: [CodingSession], new: [CodingSession]) {
        var u = unseen
        for s in new where s.status == .done || s.status == .failed {
            if old.first(where: { $0.id == s.id })?.isActive == true { u[s.id] = Date() }
        }
        u = u.filter { id, _ in new.contains { $0.id == id && !$0.isActive } }
        if u != unseen { withAnimation(.snappy(duration: 0.25)) { unseen = u } }
    }

    func reload() {
        guard !loading else { reloadAgain = true; return }
        loading = true
        queue.async {
            let requests = Self.readPermissions()
            let result = Self.read(requests)
            let limits = (try? Data(contentsOf: Self.base.appendingPathComponent("limits.json")))
                .flatMap { try? JSONDecoder().decode(UsageLimits.self, from: $0) }
            DispatchQueue.main.async {
                self.loading = false
                self.updateUnseen(old: self.sessions, new: result)
                if result != self.sessions { withAnimation(.snappy(duration: 0.25)) { self.sessions = result } }
                self.checkFrontTab()
                if limits != self.limits { self.limits = limits }
                // Answered requests stay hidden until their hook has picked the answer up.
                let open = requests.filter { !self.answered.contains($0.id) }
                self.answered.formIntersection(requests.map(\.id))
                if open != self.permissions {
                    let added = open.filter { !self.permissions.contains($0) }
                    withAnimation(.snappy(duration: 0.25)) { self.permissions = open }
                    self.onPermissionsChanged?(added)
                }
                if self.reloadAgain { self.reloadAgain = false; self.reload() }
            }
        }
    }

    // MARK: Permissions

    private var answered: Set<String> = []

    func answer(_ r: PermissionRequest, allow: Bool) {
        guard permissions.contains(r) else { return }
        do {
            try Data((allow ? "allow" : "deny").utf8)
                .write(to: Self.permissionDir.appendingPathComponent(r.id + ".decision"), options: .atomic)
        } catch { dlog("coding: answer failed: \(error.localizedDescription)"); return }
        answered.insert(r.id)
        withAnimation(.snappy(duration: 0.25)) { permissions.removeAll { $0.id == r.id } }
        onPermissionsChanged?([])
    }

    nonisolated private static func readPermissions() -> [PermissionRequest] {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: permissionDir, includingPropertiesForKeys: nil)) ?? []
        // Answers whose request vanished in the same moment.
        for f in files where f.pathExtension == "decision"
            && !fm.fileExists(atPath: f.deletingPathExtension().appendingPathExtension("json").path) { try? fm.removeItem(at: f) }
        return files.filter { $0.pathExtension == "json" }.compactMap { f in
            guard let data = try? Data(contentsOf: f),
                  let r = try? JSONDecoder().decode(PermissionRequest.self, from: data) else { return nil }
            // The waiting hook is gone (answered in the terminal, session closed): nobody reads our answer.
            guard kill(r.pid, 0) == 0 else {
                try? fm.removeItem(at: f)
                try? fm.removeItem(at: f.deletingPathExtension().appendingPathExtension("decision"))
                return nil
            }
            return r
        }
        .sorted { $0.created < $1.created }
    }

    // MARK: Reading (background queue)

    nonisolated private static func read(_ requests: [PermissionRequest]) -> [CodingSession] {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        let now = Date().timeIntervalSince1970
        var out: [CodingSession] = []
        for f in files where f.pathExtension == "json" {
            guard let data = try? Data(contentsOf: f),
                  var s = try? JSONDecoder().decode(CodingSession.self, from: data) else { continue }
            // Terminal closed or process gone: forget the session.
            let alive = s.pid.map { kill($0, 0) == 0 || errno == EPERM } ?? (now - s.updated < 3600)
            guard alive else { try? fm.removeItem(at: f); continue }
            // Quick commands (ls, cd) never show up.
            if s.kind == "terminal", s.status == .running, now - (s.started ?? now) < 3 { continue }
            if s.status == .waiting, s.inNotch == true, !requests.contains(where: { $0.owner == s.id }) { s.status = .running }
            if s.kind == "agent" { addAgentInfo(to: &s) }
            if s.isClaude {
                addTranscript(to: &s)
                struct Status: Decodable { let context: Double? }
                s.context = (try? Data(contentsOf: base.appendingPathComponent("status/\(s.id).json")))
                    .flatMap { try? JSONDecoder().decode(Status.self, from: $0) }?.context
            }
            out.append(s)
        }
        // Subagents hang below their session, in the order they were started.
        let agents = Dictionary(grouping: out.filter { $0.kind == "agent" }, by: { $0.parent ?? "" })
        out = out.filter { $0.kind != "agent" }.map { s in
            var s = s
            s.agents = agents[s.id]?.sorted { ($0.started ?? 0, $0.id) < ($1.started ?? 0, $1.id) }
            return s
        }
        func rank(_ s: CodingSession) -> Int { s.anyWaiting ? 0 : s.anyRunning ? 1 : 2 }
        return out.sorted { (rank($0), -($0.started ?? 0), $0.id) < (rank($1), -($1.started ?? 0), $1.id) }
    }

    /// Claude Code keeps the task description next to the subagent's transcript.
    nonisolated private static func addAgentInfo(to s: inout CodingSession) {
        struct Meta: Decodable { let description: String?; let finished: Bool? }
        guard let t = s.transcript,
              let data = try? Data(contentsOf: URL(fileURLWithPath: (t as NSString).deletingPathExtension + ".meta.json")),
              let m = try? JSONDecoder().decode(Meta.self, from: data) else { return }
        s.title = m.description
        // A cancelled subagent sends no stop event.
        if m.finished == true { s.status = .done; s.activity = nil }
    }

    /// Reads only the end of the transcript, which can be many MB.
    nonisolated private static func addTranscript(to s: inout CodingSession) {
        guard let path = s.transcript, let h = FileHandle(forReadingAtPath: path) else { return }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > 262_144 ? size - 262_144 : 0)
        guard let data = try? h.readToEnd() else { return }
        var sawTurn = false
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() {
            if s.title != nil, s.model != nil, s.lastReply != nil { break }
            guard let o = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  o["isSidechain"] as? Bool != true else { continue }
            let type = o["type"] as? String
            if type == "ai-title" { s.title = s.title ?? o["aiTitle"] as? String; continue }
            guard type == "user" || type == "assistant", let msg = o["message"] as? [String: Any] else { continue }
            let blocks = msg["content"] as? [[String: Any]] ?? []
            let text = (msg["content"] as? String) ?? blocks.compactMap { $0["text"] as? String }.joined(separator: " ")
            if type == "user" {
                // Esc fires no hook; the transcript is the only trace of it.
                if !sawTurn, s.isActive, text.hasPrefix("[Request interrupted by user") { s.status = .idle; s.activity = "Unterbrochen" }
            } else {
                if s.model == nil, let m = msg["model"] as? String, m.hasPrefix("claude-") { s.model = modelName(m) }
                if s.lastReply == nil, !text.isEmpty {
                    s.lastReply = String(text.prefix(300)).replacingOccurrences(of: "\n", with: " ")
                        .replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
                }
            }
            sawTurn = true
        }
    }

    /// "claude-opus-5-6" → "Opus 5.6"
    nonisolated private static func modelName(_ id: String) -> String {
        let parts = id.split(separator: "-").dropFirst()
        guard let family = parts.first else { return id }
        let version = parts.dropFirst().filter { $0.count < 3 && Int($0) != nil }.joined(separator: ".")
        return family.capitalized + (version.isEmpty ? "" : " " + version)
    }

    // MARK: Opening the terminal

    /// Brings the tab the session runs in to the front. Terminal and iTerm can be addressed by tty;
    /// any other app is just activated.
    func focus(_ s: CodingSession) {
        markSeen(s.id)
        let bundle = s.bundle ?? "com.apple.Terminal"
        let script: String?
        switch bundle {
        case "com.apple.Terminal":
            script = """
            on run argv
              tell application "Terminal"
                repeat with w in windows
                  repeat with t in tabs of w
                    if tty of t is item 1 of argv then
                      if miniaturized of w then set miniaturized of w to false
                      set selected of t to true
                      set index of w to 1
                      activate
                      return "ok"
                    end if
                  end repeat
                end repeat
              end tell
              error "not found"
            end run
            """
        case "com.googlecode.iterm2":
            script = """
            on run argv
              tell application "iTerm2"
                repeat with w in windows
                  repeat with t in tabs of w
                    repeat with x in sessions of t
                      if tty of x is item 1 of argv then
                        select w
                        select t
                        select x
                        activate
                        return "ok"
                      end if
                    end repeat
                  end repeat
                end repeat
              end tell
              error "not found"
            end run
            """
        default: script = nil
        }
        guard let script, let tty = s.tty else { return Self.activate(bundle) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script, "/dev/" + tty]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { p in
            let ok = p.terminationStatus == 0
            DispatchQueue.main.async {
                dlog("coding: focus \(tty) \(ok ? "ok" : "failed, activating app")")
                if !ok { Self.activate(bundle) }
            }
        }
        do { try p.run() } catch { Self.activate(bundle) }
    }

    private static func activate(_ bundle: String) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
    }
}

extension CodingSession.Status {
    var color: Color {
        switch self {
        case .running: .green
        case .waiting: .orange
        case .done: .blue
        case .failed: .red
        case .idle: .gray
        }
    }
}

// MARK: - Page

struct CodingPage: View {
    @ObservedObject var model: CodingModel
    let open: (CodingSession) -> Void

    var body: some View {
        VStack(spacing: 8) {
            list.frame(maxHeight: .infinity)
            if let l = model.limits, l.five_hour != nil || l.seven_day != nil { LimitsBar(limits: l) }
        }
        .onAppear { model.pageAppeared() }
        .onDisappear { model.pageDisappeared() }
    }

    @ViewBuilder
    private var list: some View {
        if model.sessions.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "terminal").font(.system(size: 26, weight: .medium)).foregroundStyle(.white.opacity(Style.dim))
                Text("Gerade läuft nichts").font(.system(size: 13, weight: .semibold))
                Text("Claude-Sitzungen und längere Terminal-Befehle erscheinen hier.")
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(Style.dim))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 6) {
                    ForEach(model.sessions) { s in
                        VStack(spacing: 0) {
                            CodingRow(session: s, isNew: model.isUnseen(s.id)) { open(s) }
                            // Also catches requests of subagents that have no row of their own.
                            requests { $0.session == s.id && !(s.agents ?? []).map(\.id).contains($0.owner) }
                                .padding(.horizontal, 10)
                            ForEach(s.agents ?? []) { a in
                                VStack(spacing: 0) {
                                    AgentRow(agent: a)
                                    requests { $0.owner == a.id }
                                }
                                .padding(.leading, 48).padding(.trailing, 10)
                            }
                            if !(s.agents ?? []).isEmpty { Color.clear.frame(height: 6) }
                        }
                        .background(.white.opacity(Style.fill), in: RoundedRectangle(cornerRadius: Style.radiusL, style: .continuous))
                        .transition(.opacity)
                    }
                }
            }
        }
    }
}

extension CodingPage {
    fileprivate func requests(_ match: @escaping (PermissionRequest) -> Bool) -> some View {
        ForEach(model.permissions.filter(match)) { r in
            PermissionBox(request: r) { model.answer(r, allow: $0) }
                .padding(.bottom, 10)
                .id(r.id)
        }
    }
}

/// One subagent, indented below the session that started it.
private struct AgentRow: View {
    let agent: CodingSession

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.turn.down.right").font(.system(size: 10, weight: .bold)).foregroundStyle(.white.opacity(Style.dim))
            Circle().fill(agent.status.color).frame(width: 6, height: 6)
            Text(agent.title ?? agent.agentType ?? "Subagent").font(.system(size: 11, weight: .medium)).layoutPriority(1)
            if agent.title != nil, let t = agent.agentType {
                Text(t).font(.system(size: 10)).foregroundStyle(.white.opacity(Style.dim))
            }
            Spacer(minLength: 6)
            Text(state).font(.system(size: 10, design: .monospaced))
                .foregroundStyle(agent.status == .waiting ? .orange : .white.opacity(Style.dim))
        }
        .lineLimit(1)
        .opacity(agent.isActive ? 1 : 0.55)
        .frame(height: 22)
    }

    private var state: String {
        switch agent.status {
        case .waiting: "Wartet auf dich"
        case .running: agent.activity ?? "Denkt nach …"
        default: "Fertig"
        }
    }
}

// MARK: - Limits

private struct LimitsBar: View {
    let limits: UsageLimits

    var body: some View {
        HStack(spacing: 20) {
            if let w = limits.five_hour { meter("5 Stunden", w, .dateTime.hour().minute()) }
            if let w = limits.seven_day { meter("Woche", w, .dateTime.weekday(.abbreviated).hour().minute()) }
        }
        .frame(height: 24)
    }

    private func meter(_ title: String, _ w: UsageLimits.Window, _ format: Date.FormatStyle) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 5) {
                Text(title).foregroundStyle(.white.opacity(Style.dim))
                Text("\(Int(w.used.rounded())) %").foregroundStyle(usageColor(w.used)).monospacedDigit()
                Spacer(minLength: 4)
                Text(w.expired ? "zurückgesetzt" : "neu \(Date(timeIntervalSince1970: w.resets_at).formatted(format))")
                    .foregroundStyle(.white.opacity(Style.dim)).lineLimit(1)
            }
            .font(.system(size: 10, weight: .semibold))
            ProgressBar(value: min(1, w.used / 100), tint: usageColor(w.used))
        }
        .frame(maxWidth: .infinity)
        .help("Verbrauchtes Nutzungslimit deines Claude-Abos")
    }
}

private func usageColor(_ p: Double) -> Color { p >= 90 ? .red : p >= 75 ? .orange : .white }

// MARK: - Permission

/// Full command or change plus the two buttons. Used in the pop-up card and on the Coding page.
struct PermissionBox: View {
    let request: PermissionRequest
    let answer: (Bool) -> Void
    /// Briefly locked so a click meant for something else can't approve a request that just popped up.
    @State private var armed = false

    var body: some View {
        VStack(spacing: 8) {
            ScrollView(.vertical) {
                Text(request.detail)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.white.opacity(Style.strong))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(height: 58)
            .background(.white.opacity(Style.fill), in: RoundedRectangle(cornerRadius: Style.radiusM, style: .continuous))
            HStack(spacing: 8) {
                button("Ablehnen", "xmark", .white.opacity(Style.raised), .white) { answer(false) }
                button("Erlauben", "checkmark", .green, .black) { answer(true) }
            }
            .disabled(!armed)
            .opacity(armed ? 1 : 0.5)
        }
        .task {
            try? await Task.sleep(for: .milliseconds(700))
            withAnimation(.easeOut(duration: 0.15)) { armed = true }
        }
    }

    private func button(_ title: String, _ symbol: String, _ fill: Color, _ text: Color, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            HStack(spacing: 5) { Image(systemName: symbol).imageScale(.small); Text(title) }
                .font(.system(size: 12, weight: .semibold))
                .frame(maxWidth: .infinity).frame(height: 26)
                .background(fill, in: Capsule())
                .foregroundStyle(text)
                .contentShape(Capsule())
        }
        .buttonStyle(PressStyle())
    }
}

struct PermissionCard: View {
    let request: PermissionRequest
    @ObservedObject var state: AppState

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                Text(request.project).layoutPriority(1)
                if let a = request.agentType {
                    Label(a, systemImage: "arrow.turn.down.right").foregroundStyle(.white.opacity(Style.strong)).layoutPriority(1)
                }
                Text(request.title ?? request.toolName).foregroundStyle(.white.opacity(Style.dim))
                Spacer(minLength: 8)
                Button {
                    if let s = state.coding.sessions.first(where: { $0.id == request.session }) { state.coding.focus(s) }
                    state.dismissAlert()
                } label: { Image(systemName: "arrow.up.forward.app").foregroundStyle(.white.opacity(Style.dim)) }
                    .buttonStyle(PressStyle()).help("Im Terminal ansehen")
            }
            .font(.system(size: 12, weight: .semibold))
            .lineLimit(1)
            PermissionBox(request: request) { state.coding.answer(request, allow: $0) }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 20)
        .padding(.top, state.notchSize.height + 10)
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

private struct CodingRow: View {
    let session: CodingSession
    var isNew = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: session.isClaude ? "sparkles" : "terminal.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(session.isClaude ? .orange : .cyan)
                    .frame(width: 28, height: 28)
                    .background(.white.opacity(Style.fill), in: RoundedRectangle(cornerRadius: Style.radiusM, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(session.project).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                        if isNew {
                            let c: Color = session.status == .failed ? .red : .green
                            Label("Neu", systemImage: session.status == .failed ? "xmark" : "checkmark")
                                .labelStyle(.titleAndIcon)
                                .font(.system(size: 10, weight: .bold)).foregroundStyle(.black)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(c, in: Capsule())
                                .lineLimit(1).fixedSize()
                        }
                        pill(statusText, session.status.color)
                        if let m = session.model { pill(m, .white.opacity(Style.dim)) }
                        if let c = session.context {
                            pill("Kontext \(Int(c.rounded())) %", c >= 75 ? usageColor(c) : .white.opacity(Style.dim))
                        }
                    }
                    if let t = session.title ?? session.prompt {
                        Text(t).font(.system(size: 11)).foregroundStyle(.white.opacity(Style.strong)).lineLimit(1)
                    }
                    if let d = detail {
                        Text(d).font(.system(size: 10, design: .monospaced)).foregroundStyle(.white.opacity(Style.dim)).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 6) {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text(time(ctx.date)).font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(.white.opacity(Style.dim))
                    }
                    Image(systemName: "arrow.up.forward.app").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(hover ? Style.strong : Style.dim))
                }
            }
            .padding(10)
            .background(.white.opacity(hover ? Style.fill : 0), in: RoundedRectangle(cornerRadius: Style.radiusL, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .help("Terminal öffnen")
        .onHover { h in withAnimation(.easeOut(duration: 0.1)) { hover = h } }
    }

    private func pill(_ text: String, _ color: Color) -> some View {
        Text(text).font(.system(size: 10, weight: .semibold)).foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.16), in: Capsule())
            .lineLimit(1).fixedSize()
    }

    private var statusText: String {
        switch session.status {
        case .running: "Läuft"
        case .waiting: "Wartet auf dich"
        case .done: "Fertig"
        case .failed: "Fehler \(session.code ?? 1)"
        case .idle: "Bereit"
        }
    }

    private var detail: String? {
        guard session.isClaude else { return nil }
        if session.status == .running { return session.activity ?? "Denkt nach …" }
        return session.activity ?? session.lastReply
    }

    /// Running: how long the current turn takes. Finished: how long ago.
    private func time(_ now: Date) -> String {
        if session.isActive, let start = session.started {
            let s = max(0, Int(now.timeIntervalSince1970 - start))
            return s < 3600 ? String(format: "%d:%02d", s / 60, s % 60) : "\(s / 3600) h \(s % 3600 / 60) min"
        }
        let m = max(0, Int(now.timeIntervalSince1970 - session.updated)) / 60
        return m < 1 ? "gerade eben" : m < 60 ? "vor \(m) min" : "vor \(m / 60) h"
    }
}
