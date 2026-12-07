//
//  ClaudeBridge.swift
//  boringNotch
//
//  Receives Claude Code hook events over a loopback HTTP server and shows them in the notch.
//  - POST /permission : PermissionRequest hook. The connection stays open until the user answers.
//  - POST /event      : Notification / Stop hooks. Fire and forget.
//

import AppKit
import Defaults
import Foundation
import KeyboardShortcuts
import Network

// MARK: - Model

enum ClaudeDecision {
    case allow
    case allowAlways
    case deny
    /// Let Claude Code show its normal prompt in the terminal.
    case passThrough
}

/// One question of Claude's AskUserQuestion tool (multiple choice).
struct ClaudeQuestion: Equatable {
    struct Option: Equatable {
        let label: String
        let description: String
    }
    let question: String
    let header: String
    let options: [Option]
    let multiSelect: Bool
}

struct ClaudeRequest: Identifiable, Equatable {
    /// permission: allow / deny. question: Claude asks a multiple-choice question (AskUserQuestion).
    /// plan: Claude's plan is ready (ExitPlanMode). notice: information only.
    enum Kind { case permission, question, plan, notice }
    enum Risk { case normal, high }

    let id = UUID()
    let kind: Kind
    let sessionID: String
    let title: String
    let detail: String
    let project: String
    let risk: Risk
    let canAlwaysAllow: Bool
    let symbol: String
    /// false for activities that are not from Claude (Bluetooth...): the island shows `symbol` instead of the spark.
    var isClaude: Bool = true
    /// Bluetooth island: battery level when the device reports one, and whether it just connected.
    var battery: Int?
    var connected: Bool = true
    /// Questions of an AskUserQuestion call, shown one after the other.
    var questions: [ClaudeQuestion] = []

    /// Bundle id of the app running this Claude session (Claude desktop, Terminal, iTerm…), empty if unknown.
    var host = ""

    /// Cards that hold a hook open and wait for an answer.
    var waitsForAnswer: Bool { kind != .notice }

    static func == (lhs: ClaudeRequest, rhs: ClaudeRequest) -> Bool { lhs.id == rhs.id }
}

// MARK: - Bridge

@MainActor
final class ClaudeBridge: ObservableObject {
    static let shared = ClaudeBridge()
    static let port: UInt16 = 47890

    @Published private(set) var queue: [ClaudeRequest] = []
    /// The app in front. A card whose session runs in that app stays out of the notch:
    /// Claude already shows it there. It comes back if you switch to another app while it still waits.
    @Published private(set) var frontmostApp = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
    var current: ClaudeRequest? { queue.first { !isHidden($0) } }
    private var activationObserver: NSObjectProtocol?

    private func isHidden(_ request: ClaudeRequest) -> Bool {
        !request.host.isEmpty && request.host == frontmostApp
    }

    private var listener: NWListener?
    private var connections: [UUID: ClaudeConnection] = [:]
    private var pendingSuggestions: [UUID: [Any]] = [:]
    /// Original tool input of an AskUserQuestion call: the answer sends it back with the answers added.
    private var pendingInputs: [UUID: [String: Any]] = [:]
    private var noticeTimers: [UUID: Task<Void, Never>] = [:]
    /// Tool name and input of each waiting card, to spot the same call answered in Claude itself.
    private var pendingCalls: [UUID: (tool: String, input: [String: Any])] = [:]

    private init() {}

    func start() {
        guard listener == nil else { return }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let id = app?.bundleIdentifier ?? ""
            Task { @MainActor in self?.frontmostChanged(to: id) }
        }
        do {
            let params = NWParameters.tcp
            let port = NWEndpoint.Port(rawValue: Self.port)!
            // Loopback only: nothing outside this Mac can reach the server.
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
            let listener = try NWListener(using: params)
            listener.newConnectionHandler = { [weak self] nw in
                Task { @MainActor in self?.accept(nw) }
            }
            listener.start(queue: .main)
            self.listener = listener
        } catch {
            NSLog("ClaudeBridge: cannot start listener: \(error)")
        }

        KeyboardShortcuts.onKeyDown(for: .claudeAllow) { [weak self] in
            Task { @MainActor in self?.answerCurrent(.allow) }
        }
        KeyboardShortcuts.onKeyDown(for: .claudeDeny) { [weak self] in
            Task { @MainActor in self?.answerCurrent(.deny) }
        }
        updateShortcuts()
    }

    // MARK: Other activities

    /// Shows a short compact island that is not from Claude (Bluetooth device, ...).
    func showActivity(symbol: String, text: String, seconds: Double = 4) {
        var request = ClaudeRequest(kind: .notice, sessionID: "", title: "", detail: text, project: "",
                                    risk: .normal, canAlwaysAllow: false, symbol: symbol)
        request.isClaude = false
        present(request, autoDismiss: seconds)
    }

    /// Compact Bluetooth island: device icon on the left, battery ring on the right, no name.
    func showBluetooth(symbol: String, battery: Int?, connected: Bool) {
        var request = ClaudeRequest(kind: .notice, sessionID: "", title: "", detail: "", project: "",
                                    risk: .normal, canAlwaysAllow: false, symbol: symbol)
        request.isClaude = false
        request.battery = battery
        request.connected = connected
        present(request, autoDismiss: connected ? 3.5 : 2.5)
    }

    /// Fake permission request from the settings, to preview the island. Answers go nowhere.
    func showDemo() {
        present(ClaudeRequest(kind: .permission, sessionID: "demo", title: "Edit", detail: "ContentView.swift",
                              project: "", risk: .normal, canAlwaysAllow: false, symbol: "pencil.line"))
    }

    // MARK: Answering

    func answerCurrent(_ decision: ClaudeDecision) {
        guard let current else { return }
        answer(current.id, decision)
    }

    func answer(_ id: UUID, _ decision: ClaudeDecision) {
        guard let request = queue.first(where: { $0.id == id }) else { return }
        if request.waitsForAnswer, let conn = connections[id] {
            let refusal = request.kind == .plan
                ? "Plan pas encore validé depuis le notch : continue à le travailler avec moi."
                : "Refusé depuis le notch."
            conn.respond(json: Self.permissionBody(decision, suggestions: pendingSuggestions[id], refusal: refusal))
        }
        remove(id)
    }

    /// Answers an AskUserQuestion card. `answers` maps each question text to the chosen label(s).
    func answerQuestions(_ id: UUID, answers: [String: String]) {
        guard queue.contains(where: { $0.id == id }) else { return }
        if let conn = connections[id] {
            var input = pendingInputs[id] ?? [:]
            input["answers"] = answers
            let verdict: [String: Any] = ["behavior": "allow", "updatedInput": input]
            conn.respond(json: ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": verdict]])
        }
        remove(id)
    }

    /// Fake question from the settings, to preview the island. Answers go nowhere.
    func showQuestionDemo() {
        var request = ClaudeRequest(kind: .question, sessionID: "demo", title: "AskUserQuestion", detail: "",
                                    project: "boring.notch", risk: .normal, canAlwaysAllow: false,
                                    symbol: "questionmark.bubble.fill")
        request.questions = [ClaudeQuestion(
            question: "Quelle source musicale veux-tu par défaut ?", header: "Musique",
            options: [.init(label: "Spotify", description: "L'app Spotify"),
                      .init(label: "DigKit", description: "Le lecteur DigKit"),
                      .init(label: "Les deux", description: "Celle qui joue")],
            multiSelect: false)]
        present(request)
    }

    private static func permissionBody(_ decision: ClaudeDecision, suggestions: [Any]?,
                                       refusal: String) -> [String: Any] {
        var verdict: [String: Any]
        switch decision {
        case .passThrough:
            return [:]
        case .allow:
            verdict = ["behavior": "allow"]
        case .allowAlways:
            verdict = ["behavior": "allow"]
            if let suggestions, !suggestions.isEmpty { verdict["updatedPermissions"] = suggestions }
        case .deny:
            verdict = ["behavior": "deny", "message": refusal]
        }
        return ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": verdict]]
    }

    private func remove(_ id: UUID) {
        queue.removeAll { $0.id == id }
        pendingSuggestions[id] = nil
        pendingInputs[id] = nil
        pendingCalls[id] = nil
        noticeTimers[id]?.cancel()
        noticeTimers[id] = nil
        // The connection is already answered or already closed by the time we get here.
        connections[id] = nil
        updateShortcuts()
    }

    private func frontmostChanged(to id: String) {
        guard id != frontmostApp else { return }
        frontmostApp = id
        // Back in the session's app: its notices are old news there.
        for request in queue where request.kind == .notice && isHidden(request) { remove(request.id) }
        updateShortcuts()
    }

    private func updateShortcuts() {
        // Accept / deny shortcuts only make sense for a yes-or-no card.
        if current?.kind == .permission || current?.kind == .plan {
            KeyboardShortcuts.enable(.claudeAllow, .claudeDeny)
        } else {
            KeyboardShortcuts.disable(.claudeAllow, .claudeDeny)
        }
    }

    // MARK: Connections

    private func accept(_ nw: NWConnection) {
        let key = UUID()
        let conn = ClaudeConnection(connection: nw)
        conn.key = key
        conn.onRequest = { [weak self] path, body in
            self?.handle(path: path, body: body, connectionKey: key)
        }
        conn.onClosed = { [weak self, weak conn] in
            // Hook process went away (answered in the terminal, Ctrl-C, timeout): drop the card.
            // The key changes to the request id once the request is parsed.
            guard let self, let conn, self.connections[conn.key] != nil else { return }
            self.remove(conn.key)
        }
        connections[key] = conn
        conn.start()
    }

    private func handle(path: String, body: Data, connectionKey key: UUID) {
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        // The hook adds `?host=<bundle id>` of the app the session runs in.
        let parts = path.split(separator: "?", maxSplits: 1)
        let route = parts.first.map(String.init) ?? path
        let host = parts.count > 1
            ? URLComponents(string: "?" + parts[1])?.queryItems?.first { $0.name == "host" }?.value ?? ""
            : ""
        switch route {
        case "/permission":
            handlePermission(json, key: key, host: host)
        case "/event":
            connections[key]?.respond(json: [:])
            connections[key] = nil
            handleEvent(json, host: host)
        default:
            connections[key]?.respond(json: [:])
            connections[key] = nil
        }
    }

    private func handlePermission(_ json: [String: Any], key: UUID, host: String) {
        guard Defaults[.claudeIslandEnabled], Defaults[.claudeShowPermissions] else {
            // Turned off: answer nothing so Claude Code shows its usual prompt.
            connections[key]?.respond(json: [:])
            connections[key] = nil
            return
        }
        let tool = json["tool_name"] as? String ?? "Tool"
        let input = json["tool_input"] as? [String: Any] ?? [:]
        let suggestions = json["permission_suggestions"] as? [Any] ?? []
        let (detail, risk) = Self.describe(tool: tool, input: input)
        let questions = tool == "AskUserQuestion" ? Self.questions(from: input) : []
        let kind: ClaudeRequest.Kind = !questions.isEmpty ? .question : (tool == "ExitPlanMode" ? .plan : .permission)

        var request = ClaudeRequest(
            kind: kind,
            sessionID: json["session_id"] as? String ?? "",
            title: tool,
            detail: detail,
            project: Self.project(from: json["cwd"] as? String),
            risk: risk,
            canAlwaysAllow: !suggestions.isEmpty,
            symbol: Self.symbol(for: tool)
        )
        request.questions = questions
        request.host = host
        if kind == .question { pendingInputs[request.id] = input }
        pendingCalls[request.id] = (tool, input)
        // Re-key so the connection is found by request id.
        if let conn = connections.removeValue(forKey: key) {
            conn.key = request.id
            connections[request.id] = conn
        }
        pendingSuggestions[request.id] = suggestions
        present(request)
    }

    private func handleEvent(_ json: [String: Any], host: String) {
        let event = json["hook_event_name"] as? String ?? ""
        let session = json["session_id"] as? String ?? ""
        let project = Self.project(from: json["cwd"] as? String)

        // Answered in Claude itself (app or terminal): Claude does not stop the hook, so close the card here.
        switch event {
        case "PostToolUse", "PostToolUseFailure":
            let tool = json["tool_name"] as? String ?? ""
            let input = json["tool_input"] as? [String: Any] ?? [:]
            dismissWaiting(in: session) { call in
                call.tool == tool && Self.matches(call.input, input)
            }
        case "UserPromptSubmit", "Stop":
            // A new prompt or the end of the turn: nothing in this session waits any more.
            dismissWaiting(in: session) { _ in true }
        default:
            break
        }

        guard Defaults[.claudeIslandEnabled] else { return }
        switch event {
        case "Notification":
            guard Defaults[.claudeShowNotifications] else { return }
            let type = json["notification_type"] as? String ?? ""
            // The permission card already covers this prompt.
            if type == "permission_prompt" || type.hasPrefix("elicitation"),
               queue.contains(where: { $0.waitsForAnswer && $0.sessionID == session }) { return }
            let message: String
            switch type {
            case "idle_prompt": message = "En attente"
            case "permission_prompt": message = "Autorisation"
            case "elicitation_dialog", "elicitation_url_dialog": message = "Question"
            default: message = "Notification"
            }
            present(ClaudeRequest(kind: .notice, sessionID: session, title: "Claude",
                                  detail: message, project: project, risk: .normal,
                                  canAlwaysAllow: false, symbol: "bell.fill"),
                    autoDismiss: 8, host: host)
        case "Stop":
            guard Defaults[.claudeShowDone] else { return }
            present(ClaudeRequest(kind: .notice, sessionID: session, title: "Done",
                                  detail: "Terminé", project: project, risk: .normal,
                                  canAlwaysAllow: false, symbol: "checkmark.circle.fill"),
                    autoDismiss: 5, host: host)
        default:
            break
        }
    }

    /// Closes the waiting cards of a session that were answered outside the notch.
    /// The hook gets an empty answer, which Claude ignores since it already moved on.
    private func dismissWaiting(in session: String, where test: ((tool: String, input: [String: Any])) -> Bool) {
        guard !session.isEmpty else { return }
        let ids = queue.filter { request in
            guard request.waitsForAnswer, request.sessionID == session,
                  let call = pendingCalls[request.id] else { return false }
            return test(call)
        }.map(\.id)
        for id in ids { answer(id, .passThrough) }
    }

    /// Same call: every key of the waiting input has the same value after the tool ran
    /// (AskUserQuestion adds its answers, so extra keys are fine).
    private static func matches(_ waiting: [String: Any], _ ran: [String: Any]) -> Bool {
        waiting.allSatisfy { key, value in
            guard let other = ran[key] else { return false }
            return (value as AnyObject).isEqual(other)
        }
    }

    private func present(_ request: ClaudeRequest, autoDismiss seconds: Double? = nil, host: String = "") {
        var request = request
        if !host.isEmpty { request.host = host }
        // A notice about a session you are looking at would only repeat what Claude shows.
        if request.kind == .notice && isHidden(request) { return }
        queue.append(request)
        // Cards waiting for an answer first, then notices, each in arrival order.
        queue.sort { ($0.waitsForAnswer ? 0 : 1) < ($1.waitsForAnswer ? 0 : 1) }
        updateShortcuts()
        if let seconds {
            noticeTimers[request.id] = Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled else { return }
                self?.remove(request.id)
            }
        }
    }

    // MARK: Describing a tool call

    private static func project(from cwd: String?) -> String {
        guard let cwd, !cwd.isEmpty else { return "" }
        return (cwd as NSString).lastPathComponent
    }

    private static func symbol(for tool: String) -> String {
        switch tool {
        case "Bash": return "terminal.fill"
        case "Edit", "Write", "MultiEdit", "NotebookEdit": return "pencil.line"
        case "Read", "Glob", "Grep": return "doc.text.magnifyingglass"
        case "WebFetch", "WebSearch": return "globe"
        case "AskUserQuestion": return "questionmark.bubble.fill"
        case "ExitPlanMode": return "list.bullet.clipboard.fill"
        default: return tool.hasPrefix("mcp__") ? "puzzlepiece.extension.fill" : "wrench.and.screwdriver.fill"
        }
    }

    private static func questions(from input: [String: Any]) -> [ClaudeQuestion] {
        let raw = input["questions"] as? [[String: Any]] ?? []
        return raw.compactMap { item in
            let options = (item["options"] as? [[String: Any]] ?? []).compactMap { option -> ClaudeQuestion.Option? in
                guard let label = option["label"] as? String, !label.isEmpty else { return nil }
                return .init(label: label, description: option["description"] as? String ?? "")
            }
            guard let question = item["question"] as? String, !options.isEmpty else { return nil }
            return ClaudeQuestion(question: question, header: item["header"] as? String ?? "",
                                  options: options, multiSelect: item["multiSelect"] as? Bool ?? false)
        }
    }

    private static func describe(tool: String, input: [String: Any]) -> (String, ClaudeRequest.Risk) {
        switch tool {
        case "Bash":
            let command = (input["command"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return (command, isRisky(command) ? .high : .normal)
        case "Edit", "Write", "MultiEdit", "NotebookEdit":
            let path = input["file_path"] as? String ?? input["notebook_path"] as? String ?? ""
            return (path, .normal)
        case "WebFetch":
            return (input["url"] as? String ?? "", .normal)
        case "WebSearch":
            return (input["query"] as? String ?? "", .normal)
        case "Read", "NotebookRead":
            return (input["file_path"] as? String ?? input["notebook_path"] as? String ?? "", .normal)
        case "Glob", "Grep":
            return (input["pattern"] as? String ?? "", .normal)
        case "ExitPlanMode":
            // First sentence of the plan: skip headings ("# Plan", "## Contexte"), strip markdown marks.
            let plan = input["plan"] as? String ?? ""
            let marks = CharacterSet(charactersIn: "#*->`_ ").union(.whitespaces)
            let lines = plan.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            let clean = { (line: String) in line.trimmingCharacters(in: marks).replacingOccurrences(of: "**", with: "") }
            let body = lines.first { !$0.hasPrefix("#") && !clean($0).isEmpty }
            let heading = lines.map(clean).first { !$0.isEmpty && $0.lowercased() != "plan" }
            return (body.map(clean) ?? heading ?? "", .normal)
        case "AskUserQuestion":
            return ("", .normal)
        default:
            if let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]),
               let text = String(data: data, encoding: .utf8) {
                return (String(text.prefix(300)), .normal)
            }
            return ("", .normal)
        }
    }

    /// Flags commands that are hard to undo or reach outside the project.
    private static func isRisky(_ command: String) -> Bool {
        let patterns = [
            #"\brm\s+(-[a-zA-Z]*[rf][a-zA-Z]*\s+)+"#,
            #"\bsudo\b"#,
            #"git\s+push\b.*(--force|-f\b)"#,
            #"git\s+reset\s+--hard"#,
            #"git\s+clean\s+-[a-zA-Z]*f"#,
            #"(curl|wget)\b.*\|\s*(sh|bash|zsh)"#,
            #"\bchmod\s+-R\b"#,
            #"\bmkfs\b|\bdd\s+if="#,
            #"(?i)\bdrop\s+(table|database)\b"#,
            #">\s*/dev/(sd|disk)"#,
        ]
        return patterns.contains { command.range(of: $0, options: .regularExpression) != nil }
    }
}

// MARK: - HTTP connection

/// One loopback HTTP/1.1 exchange.
final class ClaudeConnection {
    private let connection: NWConnection
    private var buffer = Data()
    private var handled = false
    private var finished = false
    var key = UUID()

    var onRequest: (@MainActor (String, Data) -> Void)?
    var onClosed: (@MainActor () -> Void)?

    init(connection: NWConnection) { self.connection = connection }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.notifyClosed()
            default:
                break
            }
        }
        connection.start(queue: .main)
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.buffer.append(data) }
            if !self.handled { self.parseIfComplete() }
            if isComplete || error != nil {
                self.notifyClosed()
            } else {
                self.receive()
            }
        }
    }

    private func parseIfComplete() {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerEnd = buffer.range(of: separator) else { return }
        let head = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.first?.split(separator: " ") ?? []
        guard requestLine.count >= 2 else { return }

        var length = 0
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].lowercased() == "content-length" {
                length = Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        let bodyStart = headerEnd.upperBound
        guard buffer.count - bodyStart >= length else { return }

        handled = true
        let body = buffer[bodyStart..<(bodyStart + length)]
        let path = String(requestLine[1])
        let handler = onRequest
        Task { @MainActor in handler?(path, Data(body)) }
    }

    func respond(json: [String: Any]) {
        let body = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
        let head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        finished = true
        // Hold the connection itself: the wrapper is usually released before the send completes,
        // and a socket that is never cancelled stays open (CLOSE_WAIT).
        let connection = connection
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    func close() {
        finished = true
        connection.cancel()
    }

    private func notifyClosed() {
        guard !finished else { return }
        finished = true
        // The peer is gone: release the socket, otherwise it lingers in CLOSED state.
        connection.cancel()
        let handler = onClosed
        Task { @MainActor in handler?() }
    }
}

// MARK: - Shortcuts

extension Defaults.Keys {
    static let claudeIslandEnabled = Key<Bool>("claudeIslandEnabled", default: true)
    static let claudeShowPermissions = Key<Bool>("claudeShowPermissions", default: true)
    static let claudeShowDone = Key<Bool>("claudeShowDone", default: true)
    static let claudeShowNotifications = Key<Bool>("claudeShowNotifications", default: true)
    static let claudeSparkFollowsMusic = Key<Bool>("claudeSparkFollowsMusic", default: true)
    static let bluetoothActivityEnabled = Key<Bool>("bluetoothActivityEnabled", default: true)
}

extension KeyboardShortcuts.Name {
    static let claudeAllow = Self("claudeAllow", default: .init(.y, modifiers: [.control, .option]))
    static let claudeDeny = Self("claudeDeny", default: .init(.n, modifiers: [.control, .option]))
}
