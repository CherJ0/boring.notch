//
//  ClaudeRequestPanel.swift
//  boringNotch
//
//  Dynamic-Island style card for Claude Code. The black shape morphs out of the notch
//  (its frame animates, nothing is stretched), the content blurs in once there is room,
//  and an answer collapses it back with a short confirmation before it tucks away.
//

import Defaults
import SwiftUI

struct ClaudeRequestPanel: View {
    /// Claude's brand orange (#D97757).
    static let claudeOrange = Color(red: 217 / 255, green: 119 / 255, blue: 87 / 255)

    @ObservedObject var bridge: ClaudeBridge
    let request: ClaudeRequest
    let notchSize: CGSize

    private enum Phase: Hashable {
        case collapsed, expanded
        case resolved(accepted: Bool)
    }

    @State private var phase: Phase = .collapsed
    /// Question cards: which question is shown, what is ticked (multiple choice), answers so far.
    @State private var step = 0
    @State private var picked: Set<Int> = []
    @State private var answers: [String: String] = [:]
    /// How far the option list is scrolled, for the fades at its edges (more than four options).
    @State private var listOffset: CGFloat = 0

    private let topRadius: CGFloat = 19
    private let morph = Animation.spring(response: 0.42, dampingFraction: 0.78)
    /// Every card that waits for an answer opens downward with a body.
    private var isPermission: Bool { request.kind != .notice }
    private var currentQuestion: ClaudeQuestion? {
        request.questions.indices.contains(step) ? request.questions[step] : nil
    }
    private var earHeight: CGFloat { max(notchSize.height, 26) }

    // MARK: Geometry

    private var islandWidth: CGFloat {
        switch phase {
        case .collapsed: return notchSize.width
        case .expanded: return isPermission ? 380 : notchSize.width + (request.isClaude ? 184 : 96)
        case .resolved: return notchSize.width + 110
        }
    }

    /// Measured height of the card's body: the island hugs its content instead of guessing.
    @State private var bodyHeight: CGFloat = 72
    /// Room under the last row so it clears the rounded bottom corners.
    private let bottomInset: CGFloat = 16

    private var islandHeight: CGFloat {
        guard phase == .expanded && isPermission else { return earHeight }
        if request.kind == .question, let question = currentQuestion {
            // The question body swaps per step (blur transition), so its measure can lag:
            // add up its fixed parts instead. Capped by the notch window (210 pt).
            return min(earHeight + questionBodyHeight(question) + questionInset(question), windowSize.height)
        }
        return min(earHeight + bodyHeight + bottomInset, windowSize.height)
    }

    private var showsBody: Bool { phase == .expanded && isPermission }

    // MARK: Body

    var body: some View {
        ZStack(alignment: .top) {
            Color.black

            VStack(spacing: 0) {
                ears
                if isPermission {
                    requestBody
                        .fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            withAnimation(morph) { bodyHeight = height }
                        }
                        .opacity(showsBody ? 1 : 0)
                        .blur(radius: showsBody ? 0 : 8)
                        .offset(y: showsBody ? 0 : -10)
                        .animation(showsBody ? morph.delay(0.08) : .easeOut(duration: 0.12), value: showsBody)
                }
            }
            .padding(.horizontal, request.isClaude ? topRadius + 8 : topRadius - 2)
        }
        .frame(width: islandWidth, height: islandHeight, alignment: .top)
        .clipShape(NotchShape(topCornerRadius: topRadius, bottomCornerRadius: showsBody ? 32 : 14))
        .shadow(color: Self.claudeOrange.opacity(showsBody ? 0.14 : 0), radius: 8, y: 5)
        .contentShape(Rectangle())
        .onTapGesture {
            if request.kind == .notice { bridge.answer(request.id, .passThrough) }
        }
        .onAppear(perform: expand)
        .onChange(of: request.id) {
            phase = .collapsed
            step = 0
            listOffset = 0
            picked = []
            answers = [:]
            expand()
        }
    }

    private func expand() {
        DispatchQueue.main.async {
            withAnimation(morph) { phase = .expanded }
        }
    }

    private func resolve(_ accepted: Bool) {
        guard phase == .expanded else { return }
        withAnimation(morph) { phase = .resolved(accepted: accepted) }
        // Let the confirmation read for a beat, then answer: the bridge removes the card.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
            bridge.answer(request.id, accepted ? .allow : .deny)
        }
    }

    /// Records the answer to the shown question, then shows the next one or sends everything.
    private func submit(_ labels: [String]) {
        guard phase == .expanded, let question = currentQuestion, !labels.isEmpty else { return }
        answers[question.question] = labels.joined(separator: ", ")
        picked = []
        listOffset = 0
        if step + 1 < request.questions.count {
            withAnimation(morph) { step += 1 }
            return
        }
        withAnimation(morph) { phase = .resolved(accepted: true) }
        let final = answers
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
            bridge.answerQuestions(request.id, answers: final)
        }
    }

    // MARK: Ears (strip beside the physical notch)

    private var ears: some View {
        HStack(spacing: 0) {
            if request.isClaude {
                ClaudeSpark(active: phase != .collapsed)
                    .frame(width: 17, height: 17)
            } else {
                Image(systemName: request.symbol)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white.opacity(request.connected ? 1 : 0.45))
                    .frame(width: 22, height: 22)
                    .scaleEffect(phase == .collapsed ? 0.2 : 1)
            }
            Spacer(minLength: notchSize.width + (request.isClaude ? 8 : 4))
            trailingEar
                .transition(.blurReplace)
                .id(phase)
        }
        .frame(height: earHeight)
        .opacity(phase == .collapsed ? 0 : 1)
    }

    @ViewBuilder
    private var trailingEar: some View {
        switch phase {
        case .resolved(let accepted):
            Image(systemName: accepted ? "checkmark" : "xmark")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(accepted ? Self.claudeOrange : .white.opacity(0.7))
        default:
            if request.kind == .question || request.kind == .plan {
                HStack(spacing: 6) {
                    Text(earLabel)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Self.claudeOrange)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .truncationMode(.tail)
                    PulsingDot()
                }
            } else if isPermission {
                PulsingDot()
            } else if !request.isClaude {
                BatteryRing(level: request.battery, connected: request.connected, active: phase == .expanded)
                    .frame(width: 22, height: 22)
            } else {
                Text(request.detail)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
        }
    }

    /// Short tag beside the notch: the question's own header, or what kind of card it is.
    private var earLabel: String {
        if request.kind == .plan { return "Plan" }
        let header = currentQuestion?.header ?? ""
        let count = request.questions.count
        let base = header.isEmpty ? "Question" : header
        return count > 1 ? "\(base) \(step + 1)/\(count)" : base
    }

    // MARK: Request body

    @ViewBuilder
    private var requestBody: some View {
        switch request.kind {
        case .question: questionBody
        case .plan: planBody
        default: permissionBody
        }
    }

    /// Multiple-choice question: one button per option, no allow / deny.
    /// Everything has a fixed height so the card fits in the notch window (210 pt high).
    private var questionBody: some View {
        VStack(spacing: currentQuestion.map(rowGap) ?? 4) {
            if let question = currentQuestion {
                Text(question.question)
                    .font(.system(size: Self.titleFontSize, weight: .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.9)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity)
                    .frame(height: titleHeight(question))
                    .padding(.bottom, 2)
                    .help(question.question)

                optionList(question)

                HStack {
                    Button {
                        bridge.answer(request.id, .passThrough)
                    } label: {
                        Label("Répondre dans le terminal", systemImage: "terminal")
                            .labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.45))
                    Spacer()
                    if question.multiSelect {
                        Button("Valider") {
                            submit(picked.sorted().map { question.options[$0].label })
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .frame(height: Self.footerHeight)
                        .background(Self.claudeOrange, in: Capsule())
                        .disabled(picked.isEmpty)
                        .opacity(picked.isEmpty ? 0.4 : 1)
                    }
                }
                .padding(.horizontal, 4)
                .frame(height: Self.footerHeight)
            }
        }
        .padding(.top, 4)
        .id(step)
        .transition(.blurReplace)
    }

    private static let titleFontSize: CGFloat = 13
    private static let footerHeight: CGFloat = 22

    /// Rows and gaps shrink a little with four options, so the card still fits.
    /// Up to four options are all shown; past four, the list scrolls inside a four-row window
    /// that fades at its edges while there is more to see.
    private static let maxVisibleRows = 4

    /// Width left for text inside the card.
    private var contentWidth: CGFloat { 380 - 2 * (topRadius + 8) }

    /// Whether the question needs a second line at full size.
    private func titleWraps(_ question: ClaudeQuestion) -> Bool {
        let font = NSFont.systemFont(ofSize: Self.titleFontSize, weight: .semibold)
        let width = (question.question as NSString).size(withAttributes: [.font: font]).width
        return width > contentWidth - 4
    }

    private func titleHeight(_ question: ClaudeQuestion) -> CGFloat {
        titleWraps(question) ? 32 : 20
    }

    /// A two-line question with many options gets a little less room under it, so four rows still fit.
    private func questionInset(_ question: ClaudeQuestion) -> CGFloat {
        titleWraps(question) && question.options.count >= Self.maxVisibleRows ? 12 : bottomInset
    }

    /// Compact rows once the card gets crowded (four options or more, or a two-line question).
    private func isCompact(_ question: ClaudeQuestion) -> Bool {
        question.options.count >= Self.maxVisibleRows || titleWraps(question)
    }

    /// How many rows fit in the notch window; past that the list scrolls.
    private func visibleRows(_ question: ClaudeQuestion) -> Int {
        let gap = rowGap(question), row = rowHeight(question)
        let fixed = earHeight + questionInset(question) + 4 + titleHeight(question) + 2 + 2 * gap + Self.footerHeight
        let room = windowSize.height - fixed
        let fit = Int(((room + gap) / (row + gap)).rounded(.down))
        return max(2, min(Self.maxVisibleRows, fit))
    }

    @ViewBuilder
    private func optionList(_ question: ClaudeQuestion) -> some View {
        let rows = VStack(spacing: rowGap(question)) {
            ForEach(Array(question.options.enumerated()), id: \.offset) { index, option in
                Button {
                    if question.multiSelect {
                        if picked.contains(index) { picked.remove(index) } else { picked.insert(index) }
                    } else {
                        submit([option.label])
                    }
                } label: {
                    OptionRow(number: index + 1, option: option,
                              checked: question.multiSelect ? picked.contains(index) : nil,
                              height: rowHeight(question))
                }
                .buttonStyle(OptionButtonStyle(selected: picked.contains(index)))
                .help(option.description.isEmpty ? option.label : "\(option.label) — \(option.description)")
            }
        }

        if question.options.count <= visibleRows(question) {
            rows
        } else {
            let viewport = listHeight(question)
            let content = CGFloat(question.options.count) * rowHeight(question)
                + CGFloat(question.options.count - 1) * rowGap(question)
            let atTop = listOffset <= 1
            let atEnd = listOffset >= content - viewport - 1
            ScrollViewReader { reader in
                ScrollView(.vertical, showsIndicators: false) {
                    rows
                        .id("top")
                        .onGeometryChange(for: CGFloat.self) { -$0.frame(in: .named("options")).minY } action: {
                            listOffset = $0
                        }
                }
                .defaultScrollAnchor(.top)
                .coordinateSpace(name: "options")
                // The island grows while the list appears, which leaves it scrolled down: start at the top.
                .onAppear {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { reader.scrollTo("top", anchor: .top) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { reader.scrollTo("top", anchor: .top) }
                }
            }
            .frame(height: viewport)
            .mask(
                VStack(spacing: 0) {
                    LinearGradient(colors: [.black.opacity(atTop ? 1 : 0), .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: 14)
                    Color.black
                    LinearGradient(colors: [.black, .black.opacity(atEnd ? 1 : 0)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 18)
                }
                .animation(.easeOut(duration: 0.15), value: atTop)
                .animation(.easeOut(duration: 0.15), value: atEnd)
            )
            .overlay(alignment: .bottom) {
                // Small hint while options are hidden below.
                Image(systemName: "chevron.compact.down")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.5))
                    .offset(y: 6)
                    .opacity(atEnd ? 0 : 1)
                    .animation(.easeOut(duration: 0.15), value: atEnd)
                    .allowsHitTesting(false)
            }
        }
    }

    /// Height taken by the options: all of them, or the four-row window.
    private func listHeight(_ question: ClaudeQuestion) -> CGFloat {
        let shown = CGFloat(min(question.options.count, visibleRows(question)))
        return shown * rowHeight(question) + max(shown - 1, 0) * rowGap(question)
    }

    private func rowHeight(_ question: ClaudeQuestion) -> CGFloat {
        guard isCompact(question) else { return 28 }
        return titleWraps(question) && question.options.count >= Self.maxVisibleRows ? 22 : 24
    }

    private func rowGap(_ question: ClaudeQuestion) -> CGFloat {
        isCompact(question) ? 3 : 5
    }

    /// Height of the question body, added up from its fixed parts.
    private func questionBodyHeight(_ question: ClaudeQuestion) -> CGFloat {
        // top 4 + title + 2, the options, the footer, with a gap on each side of the options.
        return 4 + titleHeight(question) + 2 + listHeight(question) + 2 * rowGap(question) + Self.footerHeight
    }

    /// Claude's plan is ready: approve it, or keep working on it.
    private var planBody: some View {
        VStack(spacing: 12) {
            Text(request.detail.isEmpty ? "Le plan est prêt" : request.detail)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .truncationMode(.tail)
                .help(request.detail)
                .frame(maxWidth: .infinity)

            HStack(spacing: 8) {
                Button("Pas encore") { resolve(false) }
                    .buttonStyle(IslandButtonStyle(fill: .white.opacity(0.12), text: .white))
                Button("Approuver le plan") { resolve(true) }
                    .buttonStyle(IslandButtonStyle(fill: Self.claudeOrange, text: .white))
            }
        }
        .padding(.top, 8)
    }

    private var permissionBody: some View {
        VStack(spacing: 12) {
            Text(summary)
                .font(request.title == "Bash"
                      ? .system(size: 12, weight: .medium, design: .monospaced)
                      : .system(size: 13.5, weight: .semibold))
                .foregroundStyle(request.risk == .high ? Color(red: 1, green: 0.45, blue: 0.4) : .white)
                .multilineTextAlignment(.center)
                .lineLimit(request.title == "Bash" ? 3 : 2)
                .truncationMode(.tail)
                .help(request.detail)
                .frame(maxWidth: .infinity)

            HStack(spacing: 8) {
                Button("Refuser") { resolve(false) }
                    .buttonStyle(IslandButtonStyle(fill: .white.opacity(0.12), text: .white))
                Button("Accepter") { resolve(true) }
                    .buttonStyle(IslandButtonStyle(fill: Self.claudeOrange, text: .white))
            }
        }
        .padding(.top, 8)
    }

    /// One plain sentence: what Claude wants to do.
    private var summary: String {
        let detail = request.detail
        let file = (detail as NSString).lastPathComponent
        let text: String
        switch request.title {
        case "Bash": text = detail.isEmpty ? "Lancer une commande" : Self.trimmedCommand(detail)
        case "Edit", "MultiEdit", "NotebookEdit": text = "Modifier \(file)"
        case "Write": text = "Créer \(file)"
        case "Read": text = "Lire \(file)"
        case "WebFetch": text = "Ouvrir \(URL(string: detail)?.host ?? detail)"
        case "WebSearch": text = "Rechercher « \(detail) »"
        case "Glob", "Grep": text = detail.isEmpty ? "Chercher dans le projet" : "Chercher « \(detail) »"
        default:
            text = "Utiliser \(Self.toolName(request.title))"
        }
        return request.risk == .high ? "⚠︎ " + text : text
    }

    /// Drops a leading `cd <dir> &&`: the project is already known, the command is what matters.
    static func trimmedCommand(_ command: String) -> String {
        let pattern = #"^cd\s+("[^"]*"|'[^']*'|\S+)\s*&&\s*"#
        guard let range = command.range(of: pattern, options: .regularExpression) else { return command }
        let rest = command[range.upperBound...].trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? command : rest
    }

    /// `mcp__server__do-thing` reads as "server · do thing"; servers named by an id are left out.
    static func toolName(_ raw: String) -> String {
        guard raw.hasPrefix("mcp__") else { return raw }
        let parts = raw.dropFirst(5).components(separatedBy: "__")
        let action = (parts.last ?? raw).replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        guard parts.count > 1 else { return action }
        let server = parts.dropLast().joined(separator: " ")
        let isID = server.range(of: #"^[0-9a-f]{8}-[0-9a-f-]+$"#, options: .regularExpression) != nil
        return isID ? action : "\(server) · \(action)"
    }
}

// MARK: - Buttons


/// One choice of a question: number, label, and the option's description if there is room.
private struct OptionRow: View {
    let number: Int
    let option: ClaudeQuestion.Option
    /// nil for a single-choice question, else whether the box is ticked.
    let checked: Bool?
    let height: CGFloat

    var body: some View {
        HStack(spacing: 8) {
            if let checked {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(checked ? ClaudeRequestPanel.claudeOrange : .white.opacity(0.5))
            } else {
                Text("\(number)")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(width: 16, height: 16)
                    .background(.white.opacity(0.12), in: Circle())
            }
            // Label and description when both fit; else the label alone, shrunk a little if needed.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    label
                    if !option.description.isEmpty {
                        Text(option.description)
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.45))
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                label
                label
                    .minimumScaleFactor(0.8)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(height: height)
    }

    private var label: some View {
        Text(option.label)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
    }
}

/// Rounded row that lights up on hover; orange edge once ticked.
private struct OptionButtonStyle: ButtonStyle {
    let selected: Bool
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(.white.opacity(hovering ? 0.14 : 0.07), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(ClaudeRequestPanel.claudeOrange.opacity(selected ? 0.9 : 0), lineWidth: 1))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(.white.opacity(selected ? 0 : 0.06), lineWidth: 0.5))
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.12), value: hovering)
            .onHover { hovering = $0 }
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
}

/// Capsule button: lifts on hover, sinks on press, all on springs.
private struct IslandButtonStyle: ButtonStyle {
    let fill: Color
    let text: Color
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(text)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(fill.opacity(hovering ? 1 : 0.88), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(hovering ? 0.18 : 0), lineWidth: 1))
            .scaleEffect(configuration.isPressed ? 0.94 : (hovering ? 1.03 : 1))
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: configuration.isPressed)
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: hovering)
            .onHover { hovering = $0 }
            .contentShape(Capsule())
    }
}

/// Battery of a Bluetooth device as a ring that fills in, like the iPhone AirPods card.
/// Green above 20 %, red below; a plain check when the level is unknown; a dim slash once disconnected.
private struct BatteryRing: View {
    let level: Int?
    let connected: Bool
    let active: Bool

    private var color: Color {
        guard let level else { return .green }
        return level <= 20 ? Color(red: 1, green: 0.27, blue: 0.23) : Color(red: 0.2, green: 0.84, blue: 0.29)
    }

    var body: some View {
        ZStack {
            if !connected {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(0.45))
            } else if let level {
                Circle().stroke(color.opacity(0.22), lineWidth: 2.5)
                Circle()
                    .trim(from: 0, to: active ? CGFloat(level) / 100 : 0)
                    .stroke(color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.spring(response: 0.7, dampingFraction: 0.85).delay(0.15), value: active)
                Text("\(level)")
                    .font(.system(size: 8.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
            } else {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(color)
            }
        }
        .padding(1.5)
    }
}

/// Small orange dot that pulses while Claude waits for an answer.
private struct PulsingDot: View {
    @State private var pulse = false

    var body: some View {
        Circle()
            .fill(ClaudeRequestPanel.claudeOrange)
            .frame(width: 7, height: 7)
            .background(
                Circle()
                    .fill(ClaudeRequestPanel.claudeOrange.opacity(0.5))
                    .scaleEffect(pulse ? 2.6 : 1)
                    .opacity(pulse ? 0 : 1)
            )
            .onAppear {
                withAnimation(.easeOut(duration: 1.2).repeatForever(autoreverses: false)) { pulse = true }
            }
    }
}

// MARK: - Claude spark

/// The Claude starburst: rounded rays of uneven length around a centre.
struct ClaudeSparkShape: Shape {
    private let rays: [CGFloat] = [1.0, 0.74, 0.92, 0.7, 0.97, 0.78, 0.88, 0.72, 1.0, 0.8, 0.9, 0.75]

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        let width = radius * 0.2
        var rays = Path()
        for (i, length) in self.rays.enumerated() {
            let angle = CGFloat(i) / CGFloat(self.rays.count) * 2 * .pi - .pi / 2
            let reach = radius * length - width / 2
            rays.move(to: center)
            rays.addLine(to: CGPoint(x: center.x + cos(angle) * reach, y: center.y + sin(angle) * reach))
        }
        return rays.strokedPath(StrokeStyle(lineWidth: width, lineCap: .round))
    }
}

/// Spark that spins in, then turns slowly with a soft glow, like Claude thinking.
/// While Spotify or DigKit plays, it bounces on a steady beat instead (simulated tempo:
/// the players do not expose the real one).
struct ClaudeSpark: View {
    var active: Bool
    @ObservedObject private var music = MusicManager.shared
    @Default(.claudeSparkFollowsMusic) private var followsMusic

    private static let bpm: Double = 122

    var body: some View {
        let dancing = followsMusic && music.isPlaying
        TimelineView(.animation(paused: !active)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let beatPhase = (t * Self.bpm / 60).truncatingRemainder(dividingBy: 1)
            let kick = dancing ? pow(1 - beatPhase, 4) : 0             // sharp hit, quick decay
            let glow = dancing ? kick : 0.5 + 0.5 * sin(t * 2.4)
            let turn = dancing ? 4.0 : 9.0                            // seconds per full turn
            ClaudeSparkShape()
                .fill(ClaudeRequestPanel.claudeOrange)
                .rotationEffect(.degrees(t.truncatingRemainder(dividingBy: turn) / turn * 360))
                .scaleEffect(1 + 0.22 * kick)
                .shadow(color: ClaudeRequestPanel.claudeOrange.opacity(0.35 + 0.45 * glow), radius: 3 + 5 * glow)
        }
        .scaleEffect(active ? 1 : 0.1)
        .opacity(active ? 1 : 0)
        .animation(.spring(response: 0.5, dampingFraction: 0.6).delay(0.05), value: active)
    }
}
