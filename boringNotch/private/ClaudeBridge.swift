//
//  ClaudeBridge.swift
//  boringNotch
//
//  Receives Claude Code hook events over a loopback HTTP server and shows them in the notch.
//  - POST /permission : PermissionRequest hook. The connection stays open until the user answers.
//  - POST /event      : Notification / Stop hooks. Fire and forget.
//

import AppKit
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

struct ClaudeRequest: Identifiable, Equatable {
    enum Kind { case permission, notice }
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

    static func == (lhs: ClaudeRequest, rhs: ClaudeRequest) -> Bool { lhs.id == rhs.id }
}

// MARK: - Bridge

@MainActor
final class ClaudeBridge: ObservableObject {
    static let shared = ClaudeBridge()
    static let port: UInt16 = 47890

    @Published private(set) var queue: [ClaudeRequest] = []
    var current: ClaudeRequest? { queue.first }

    private var listener: NWListener?
    private var connections: [UUID: ClaudeConnection] = [:]
    private var pendingSuggestions: [UUID: [Any]] = [:]
    private var noticeTimers: [UUID: Task<Void, Never>] = [:]

    private init() {}

    func start() {
        guard listener == nil else { return }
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

    // MARK: Answering

    func answerCurrent(_ decision: ClaudeDecision) {
        guard let current else { return }
        answer(current.id, decision)
    }

    func answer(_ id: UUID, _ decision: ClaudeDecision) {
        guard let request = queue.first(where: { $0.id == id }) else { return }
        if request.kind == .permission, let conn = connections[id] {
            conn.respond(json: Self.permissionBody(decision, suggestions: pendingSuggestions[id]))
        }
        remove(id)
    }

    private static func permissionBody(_ decision: ClaudeDecision, suggestions: [Any]?) -> [String: Any] {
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
            verdict = ["behavior": "deny", "message": "Refusé depuis le notch."]
        }
        return ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": verdict]]
    }

    private func remove(_ id: UUID) {
        queue.removeAll { $0.id == id }
        pendingSuggestions[id] = nil
        noticeTimers[id]?.cancel()
        noticeTimers[id] = nil
        // The connection is already answered or already closed by the time we get here.
        connections[id] = nil
        updateShortcuts()
    }

    private func updateShortcuts() {
        if current?.kind == .permission {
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
        switch path {
        case "/permission":
            handlePermission(json, key: key)
        case "/event":
            connections[key]?.respond(json: [:])
            connections[key] = nil
            handleEvent(json)
        default:
            connections[key]?.respond(json: [:])
            connections[key] = nil
        }
    }

    private func handlePermission(_ json: [String: Any], key: UUID) {
        let tool = json["tool_name"] as? String ?? "Tool"
        let input = json["tool_input"] as? [String: Any] ?? [:]
        let suggestions = json["permission_suggestions"] as? [Any] ?? []
        let (detail, risk) = Self.describe(tool: tool, input: input)

        let request = ClaudeRequest(
            kind: .permission,
            sessionID: json["session_id"] as? String ?? "",
            title: tool,
            detail: detail,
            project: Self.project(from: json["cwd"] as? String),
            risk: risk,
            canAlwaysAllow: !suggestions.isEmpty,
            symbol: Self.symbol(for: tool)
        )
        // Re-key so the connection is found by request id.
        if let conn = connections.removeValue(forKey: key) {
            conn.key = request.id
            connections[request.id] = conn
        }
        pendingSuggestions[request.id] = suggestions
        present(request)
    }

    private func handleEvent(_ json: [String: Any]) {
        let event = json["hook_event_name"] as? String ?? ""
        let session = json["session_id"] as? String ?? ""
        let project = Self.project(from: json["cwd"] as? String)

        switch event {
        case "Notification":
            let type = json["notification_type"] as? String ?? ""
            // The permission card already covers this prompt.
            if type == "permission_prompt",
               queue.contains(where: { $0.kind == .permission && $0.sessionID == session }) { return }
            let message = json["message"] as? String ?? "Claude a besoin de toi"
            present(ClaudeRequest(kind: .notice, sessionID: session, title: "Claude",
                                  detail: message, project: project, risk: .normal,
                                  canAlwaysAllow: false, symbol: "bell.fill"),
                    autoDismiss: 8)
        case "Stop":
            present(ClaudeRequest(kind: .notice, sessionID: session, title: "Done",
                                  detail: "Claude a terminé", project: project, risk: .normal,
                                  canAlwaysAllow: false, symbol: "checkmark.circle.fill"),
                    autoDismiss: 5)
        default:
            break
        }
    }

    private func present(_ request: ClaudeRequest, autoDismiss seconds: Double? = nil) {
        queue.append(request)
        // Permission cards first, then notices, each in arrival order.
        queue.sort { ($0.kind == .permission ? 0 : 1) < ($1.kind == .permission ? 0 : 1) }
        NSSound(named: "Tink")?.play()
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
        default: return tool.hasPrefix("mcp__") ? "puzzlepiece.extension.fill" : "wrench.and.screwdriver.fill"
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
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { [weak self] _ in
            self?.connection.cancel()
        })
    }

    func close() {
        finished = true
        connection.cancel()
    }

    private func notifyClosed() {
        guard !finished else { return }
        finished = true
        let handler = onClosed
        Task { @MainActor in handler?() }
    }
}

// MARK: - Shortcuts

extension KeyboardShortcuts.Name {
    static let claudeAllow = Self("claudeAllow", default: .init(.y, modifiers: [.control, .option]))
    static let claudeDeny = Self("claudeDeny", default: .init(.n, modifiers: [.control, .option]))
}
