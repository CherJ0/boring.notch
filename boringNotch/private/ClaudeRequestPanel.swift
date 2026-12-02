//
//  ClaudeRequestPanel.swift
//  boringNotch
//
//  Card that hangs under the notch for Claude Code permission requests and notices.
//  Kept minimal on purpose: one line saying what Claude wants, then Refuse / Accept.
//

import SwiftUI

struct ClaudeRequestPanel: View {
    @ObservedObject var bridge: ClaudeBridge
    let request: ClaudeRequest

    var body: some View {
        VStack(spacing: 10) {
            Text(summary)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(request.risk == .high ? Color.red : .white)
                .lineLimit(2)
                .truncationMode(.middle)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)

            if request.kind == .permission {
                HStack(spacing: 8) {
                    button("Refuser", fill: .white.opacity(0.12), text: .white) {
                        bridge.answer(request.id, .deny)
                    }
                    button("Accepter", fill: .white, text: .black) {
                        bridge.answer(request.id, .allow)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(width: 340)
        .background(.black)
        .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 20, bottomTrailingRadius: 20))
        .onTapGesture {
            if request.kind == .notice { bridge.answer(request.id, .passThrough) }
        }
    }

    /// One plain sentence: what Claude wants to do.
    private var summary: String {
        guard request.kind == .permission else { return request.detail }
        let detail = request.detail
        let file = (detail as NSString).lastPathComponent
        switch request.title {
        case "Bash":
            return detail.isEmpty ? "Lancer une commande" : detail
        case "Edit", "MultiEdit", "NotebookEdit":
            return "Modifier \(file)"
        case "Write":
            return "Créer \(file)"
        case "Read":
            return "Lire \(file)"
        case "WebFetch":
            return "Ouvrir \(URL(string: detail)?.host ?? detail)"
        case "WebSearch":
            return "Rechercher « \(detail) »"
        default:
            return "Utiliser \(request.title.replacingOccurrences(of: "mcp__", with: "").replacingOccurrences(of: "__", with: " · "))"
        }
    }

    private func button(_ title: String, fill: Color, text: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(text)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .background(fill, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}
