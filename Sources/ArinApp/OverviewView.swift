import AppKit
import ArinCore
import SwiftUI

struct OverviewView: View {
    @Environment(AppModel.self) private var model
    @State private var focus: Candidate.ID?
    @State private var keptOpen = false
    @State private var width: CGFloat = 1000

    var body: some View {
        let wide = width > 860
        let columns = wide
            ? AnyLayout(HStackLayout(alignment: .top, spacing: 28))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 26))
        ScrollViewReader { proxy in
            ScrollView {
                columns {
                    VStack(alignment: .leading, spacing: 30) {
                        OverviewHero()
                        ItemSections(focus: $focus, keptOpen: $keptOpen)
                        SpaceLanes(focus: focus) { open($0, proxy) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .leading, spacing: 18) {
                        AfterCleanCard()
                        DiskGrid()
                    }
                    .frame(width: wide ? 330 : nil)
                    .frame(maxWidth: wide ? nil : .infinity, alignment: .leading)
                }
                .padding(28)
                .frame(maxWidth: 1320, alignment: .leading)
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            }
        }
        .navigationTitle(model.target.displayName)
    }

    private func open(_ id: Candidate.ID, _ proxy: ScrollViewProxy) {
        guard let item = model.candidates.first(where: { $0.id == id }) else { return }
        withAnimation(.snappy(duration: 0.2)) {
            if model.bucket(of: item) == .kept { keptOpen = true }
            focus = id
        }
        DispatchQueue.main.async {
            withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo(id, anchor: .center) }
        }
    }
}

enum ItemState {
    case safe, review, blocked, kept

    init(_ candidate: Candidate, bucket: AppModel.Bucket) {
        if bucket == .kept {
            self = .kept
        } else if !candidate.blockers.isEmpty || !candidate.isActionable {
            self = .blocked
        } else {
            self = bucket == .safe ? .safe : .review
        }
    }
}

enum Volume {
    static let localName = (try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeLocalizedNameKey]))?.volumeLocalizedName ?? "Startup disk"

    static func name(for target: CleanupTarget) -> String {
        target.isRemote ? "Home volume" : localName
    }

    static func symbol(for target: CleanupTarget) -> String {
        target.isRemote ? "server.rack" : "internaldrive"
    }
}

private struct OverviewHero: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let safe = model.candidates(in: .safe)
        let review = model.candidates(in: .review)
        let look = review.filter { $0.blockers.isEmpty && $0.isActionable }
        let blocked = review.filter { !$0.blockers.isEmpty || !$0.isActionable }
        let total = (safe + look).dedupedBytes
        let everything = (safe + look + blocked).dedupedBytes
        HStack(alignment: .center, spacing: 26) {
            Donut(segments: [
                Segment(label: "Safe", bytes: safe.dedupedBytes, color: .green),
                Segment(label: "Needs a look", bytes: max(0, total - safe.dedupedBytes), color: .orange),
                Segment(label: "Blocked", bytes: max(0, everything - total), color: .gray.opacity(0.5)),
            ], lineWidth: 16)
            .frame(width: 112, height: 112)
            VStack(alignment: .leading, spacing: 6) {
                Text(total > 0 ? "You could free" : "Nothing to free at the \(model.level.label) level")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                if total > 0 {
                    SizeText(bytes: total, size: 54, weight: .bold)
                }
                HStack(spacing: 8) {
                    FigurePill(label: "Safe to clean", bytes: safe.dedupedBytes, color: .green)
                    FigurePill(label: "Needs a look", bytes: look.dedupedBytes, color: .orange)
                    if blocked.dedupedBytes > 0 {
                        FigurePill(label: "Blocked", bytes: blocked.dedupedBytes, color: .gray)
                    }
                }
                .padding(.top, 4)
                if model.phase.isBusy {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(model.phase.label).lineLimit(1).truncationMode(.middle)
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
        }
        .overlay(alignment: .topTrailing) {
            facts
        }
    }

    private var facts: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if let report = model.report {
                Label("Scanned \(report.finishedAt.formatted(.relative(presentation: .named)))", systemImage: "clock")
            }
            Text("\(model.candidates.count) items · \(model.candidates.dedupedBytes.formattedBytes) found")
            if let review = model.lastReview {
                Label("Checked by \(review.agent)", systemImage: "sparkles")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .monospacedDigit()
    }
}

private struct AfterCleanCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let disk = model.disk
        let items = model.candidates(in: .safe)
        let safe = items.filter { !goesToTrash($0) }.dedupedBytes
        let trashed = items.filter(goesToTrash).dedupedBytes
        let after = min(disk.totalBytes, disk.freeBytes + safe)
        let purgeable = max(0, disk.availableForImportantUsage - disk.freeBytes)
        VStack(alignment: .leading, spacing: 16) {
            Text("After cleaning the safe items").font(.headline)
            if disk.totalBytes > 0 {
                HStack(spacing: 18) {
                    Donut(segments: [
                        Segment(label: "Free now", bytes: disk.freeBytes, color: .secondary.opacity(0.45)),
                        Segment(label: "Safe", bytes: safe, color: .green),
                    ], total: disk.totalBytes, lineWidth: 10, gap: 0)
                    .overlay {
                        VStack(spacing: 0) {
                            Text("\(Int((Double(after) / Double(disk.totalBytes) * 100).rounded()))%")
                                .font(.title3.weight(.semibold))
                                .monospacedDigit()
                            Text("free").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 92, height: 92)
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                        GridRow {
                            LegendLabel(text: "Free now", color: .secondary.opacity(0.45))
                            SizeText(bytes: disk.freeBytes, size: 15).gridColumnAlignment(.trailing)
                        }
                        GridRow {
                            LegendLabel(text: "Safe items", color: .green)
                            SizeText(bytes: safe, size: 15, prefix: safe > 0 ? "+" : "")
                        }
                        Divider().gridCellColumns(2)
                        GridRow {
                            Text("Free after").fontWeight(.medium)
                            SizeText(bytes: after, size: 20, weight: .bold)
                        }
                    }
                    .font(.callout)
                }
                if trashed > 0 {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.target.isRemote ? "Not cleaned here" : "Moved to the Trash")
                            Text(model.target.isRemote ? "Trash isn't available on remote hosts" : "Frees space once you empty the Trash")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        SizeText(bytes: trashed, size: 15)
                    }
                    .font(.callout)
                }
                Text("An estimate. After cleaning, Arin reports the measured change in free space.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(model.target.isRemote ? "Waiting for the disk size from \(model.target.displayName)." : "The disk size isn't available.")
                    .foregroundStyle(.secondary)
            }
            if purgeable > 0 {
                Divider()
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Purgeable")
                        Text("macOS frees this by itself when it needs room")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    SizeText(bytes: purgeable, size: 15)
                }
            }
        }
        .card()
    }

    private func goesToTrash(_ candidate: Candidate) -> Bool {
        switch candidate.action {
        case .trash: true
        case .delete: !model.target.isRemote && model.trashInsteadOfDelete
        default: false
        }
    }
}

private struct Lane: Identifiable {
    var category: CleanupCategory
    var items: [Candidate]
    var bytes: Int64

    var id: CleanupCategory { category }

    static func build(_ candidates: [Candidate]) -> [Lane] {
        Dictionary(grouping: candidates.filter { $0.bytes > 0 }.outermost, by: \.category)
            .map { category, items in
                Lane(category: category, items: items.sorted { $0.bytes > $1.bytes }, bytes: items.reduce(0) { $0 + $1.bytes })
            }
            .sorted { $0.bytes > $1.bytes }
    }
}

private struct AxisScale {
    var step: Int64
    var max: Int64

    init(max bytes: Int64) {
        let steps: [Int64] = [100, 200, 500].map { $0 << 20 } + [1, 2, 5, 10, 20, 50, 100, 200, 500, 1000].map { $0 << 30 }
        step = steps.first { bytes <= $0 * 6 } ?? steps[steps.count - 1]
        max = Swift.max(step, ((bytes + step - 1) / step) * step)
    }

    var ticks: [Int64] { Array(stride(from: 0, through: max, by: Int(step))) }
}

private struct SpaceLanes: View {
    @Environment(AppModel.self) private var model
    var focus: Candidate.ID?
    var open: (Candidate.ID) -> Void

    private let labelWidth: CGFloat = 160

    var body: some View {
        let lanes = Lane.build(model.candidates)
        let scale = AxisScale(max: lanes.map(\.bytes).max() ?? 1)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 16) {
                Text("Where the space is").font(.headline)
                Spacer()
                ForEach([ItemState.review, .safe, .blocked, .kept], id: \.self) { state in
                    HStack(spacing: 6) {
                        StateSwatch(state: state, color: .secondary)
                            .frame(width: 18, height: 11)
                        Text(state.title)
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            if lanes.isEmpty {
                Text("Nothing found at the \(model.level.label) level.")
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(lanes) { lane in
                        HStack(spacing: 12) {
                            HStack(spacing: 8) {
                                RoundedRectangle(cornerRadius: 2).fill(lane.category.color).frame(width: 8, height: 8)
                                Text(lane.category.label).lineLimit(1)
                            }
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(width: labelWidth, alignment: .leading)
                            GeometryReader { geo in
                                LaneTrack(lane: lane, unit: geo.size.width / CGFloat(scale.max), focus: focus, open: open)
                            }
                            .frame(height: 26)
                        }
                        .padding(.vertical, 7)
                        .overlay(alignment: .top) {
                            if lane.id != lanes.first?.id { Divider() }
                        }
                    }
                    axis(scale)
                }
            }
        }
        .card()
    }

    private func axis(_ scale: AxisScale) -> some View {
        HStack(spacing: 12) {
            Color.clear.frame(width: labelWidth, height: 1)
            GeometryReader { geo in
                ForEach(scale.ticks, id: \.self) { tick in
                    Text(tick == 0 ? "0" : tick.formattedBytes)
                        .fixedSize()
                        .position(x: geo.size.width * CGFloat(tick) / CGFloat(scale.max), y: 8)
                }
            }
            .frame(height: 16)
        }
        .font(.caption)
        .foregroundStyle(.tertiary)
        .padding(.top, 6)
        .padding(.trailing, 14)
        .accessibilityHidden(true)
    }
}

private struct LaneTrack: View {
    @Environment(AppModel.self) private var model
    var lane: Lane
    var unit: CGFloat
    var focus: Candidate.ID?
    var open: (Candidate.ID) -> Void

    var body: some View {
        let big = lane.items.filter { CGFloat($0.bytes) * unit >= 8 }
        let rest = lane.items.filter { CGFloat($0.bytes) * unit < 8 }
        let restBytes = rest.reduce(0) { $0 + $1.bytes }
        HStack(spacing: 3) {
            ForEach(big) { item in
                Button {
                    open(item.id)
                } label: {
                    Bar(candidate: item, state: ItemState(item, bucket: model.bucket(of: item)), color: lane.category.color, width: CGFloat(item.bytes) * unit - 3, focused: focus == item.id)
                }
                .buttonStyle(.plain)
            }
            if !rest.isEmpty {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(lane.category.color.opacity(0.3))
                    .frame(width: max(3, CGFloat(restBytes) * unit - 3))
                    .help("\(rest.count) smaller \(rest.count == 1 ? "item" : "items"), \(restBytes.formattedBytes)")
            }
            Spacer(minLength: 0)
        }
    }
}

private struct Bar: View {
    var candidate: Candidate
    var state: ItemState
    var color: Color
    var width: CGFloat
    var focused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        StateSwatch(state: state, color: color)
            .overlay(alignment: .leading) {
                if width > 60 {
                    Text(candidate.title)
                        .font(.caption)
                        .lineLimit(1)
                        .padding(.horizontal, 7)
                        .foregroundStyle(state == .safe ? Color.black.opacity(0.8) : Color.primary)
                }
            }
            .overlay {
                if focused { shape.strokeBorder(Color.primary, lineWidth: 2) }
            }
            .frame(width: max(width, 3))
            .contentShape(shape)
            .help("\(candidate.title) · \(candidate.bytes.formattedBytes) · \(state.title)")
            .accessibilityElement()
            .accessibilityLabel("\(candidate.title), \(candidate.bytes.formattedBytes), \(state.title)")
    }
}

private struct StateSwatch: View {
    var state: ItemState
    var color: Color

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        switch state {
        case .safe:
            shape.fill(color)
        case .review:
            shape.fill(color.opacity(0.25)).overlay(shape.strokeBorder(color.opacity(0.6), lineWidth: 1))
        case .blocked:
            Hatch(color: Color.secondary.opacity(0.55)).clipShape(shape).overlay(shape.strokeBorder(.separator, lineWidth: 1))
        case .kept:
            shape.strokeBorder(color.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
        }
    }
}

extension ItemState {
    var title: String {
        switch self {
        case .safe: "Safe"
        case .review: "Needs a look"
        case .blocked: "Blocked"
        case .kept: "Kept"
        }
    }
}

private struct ItemSections: View {
    @Environment(AppModel.self) private var model
    @Binding var focus: Candidate.ID?
    @Binding var keptOpen: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            ItemSection(bucket: .safe, focus: $focus, open: .constant(true))
            ItemSection(bucket: .review, focus: $focus, open: .constant(true))
            if !model.candidates(in: .kept).isEmpty {
                ItemSection(bucket: .kept, focus: $focus, open: $keptOpen)
            }
        }
    }
}

private struct ItemSection: View {
    @Environment(AppModel.self) private var model
    var bucket: AppModel.Bucket
    @Binding var focus: Candidate.ID?
    @Binding var open: Bool
    @State private var showAll = false

    private let limit = 6

    var body: some View {
        let items = model.candidates(in: bucket)
        let expanded = bucket != .kept || open
        VStack(alignment: .leading, spacing: 12) {
            header(items, expanded: expanded)
            if expanded {
                VStack(spacing: 0) {
                    if items.isEmpty {
                        Text(emptyText)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(18)
                    }
                    ForEach(Array(shown(items).enumerated()), id: \.element.id) { index, item in
                        if index > 0 { Divider().padding(.leading, 62) }
                        ItemRow(candidate: item, expanded: focus == item.id) {
                            withAnimation(.snappy(duration: 0.2)) { focus = focus == item.id ? nil : item.id }
                        }
                        .id(item.id)
                    }
                    if items.count > limit {
                        Divider()
                        Button(showAll ? "Show fewer" : "Show all \(items.count)") { showAll.toggle() }
                            .buttonStyle(.link)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 12)
                    }
                }
                .card(padding: 0)
            }
        }
    }

    @ViewBuilder
    private func header(_ items: [Candidate], expanded: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if bucket == .kept {
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        open.toggle()
                        if !open, items.contains(where: { $0.id == focus }) { focus = nil }
                    }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "chevron.right")
                            .imageScale(.small)
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                        Text(title).font(.title3.weight(.semibold))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(expanded ? "Hides kept items" : "Shows kept items")
            } else {
                Text(title).font(.title3.weight(.semibold))
            }
            Text(caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 8)
            if !items.isEmpty {
                SizeText(bytes: items.dedupedBytes, size: 17)
            }
            if bucket == .safe, !items.isEmpty {
                Button {
                    model.confirmClean(items)
                } label: {
                    Text("Clean All…")
                }
                .buttonStyle(.solid)
                .disabled(model.phase.isBusy)
                .help("Review and confirm cleaning every safe item")
            }
        }
        .padding(.horizontal, 4)
    }

    private var title: String {
        switch bucket {
        case .safe: "Safe to clean"
        case .review: "Needs a look"
        case .kept: "Kept"
        }
    }

    private var caption: String {
        switch bucket {
        case .safe: "Comes back on its own"
        case .review: "You decide what goes"
        case .kept: "Never cleaned on its own"
        }
    }

    private var emptyText: String {
        switch bucket {
        case .safe: "Nothing is safe to clean at the \(model.level.label) level. Try a deeper level, or open the items that need a look."
        case .review: "Nothing needs a look. Everything found is either safe to clean or kept."
        case .kept: "Nothing kept."
        }
    }

    private func shown(_ items: [Candidate]) -> [Candidate] {
        guard !showAll else { return items }
        var result = Array(items.prefix(limit))
        if let focused = items.first(where: { $0.id == focus }), !result.contains(focused) {
            result.append(focused)
        }
        return result
    }
}

private struct ItemRow: View {
    @Environment(AppModel.self) private var model
    var candidate: Candidate
    var expanded: Bool
    var toggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(action: toggle) {
                HStack(spacing: 14) {
                    IconTile(symbol: candidate.category.symbol, color: candidate.category.color)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(candidate.title)
                            .fontWeight(.medium)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if !expanded {
                            subtitle
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    tag
                    Group {
                        if candidate.bytes > 0 {
                            SizeText(bytes: candidate.bytes, size: 16)
                        } else {
                            Text("Size unknown").font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    .frame(minWidth: 78, alignment: .trailing)
                    Image(systemName: "chevron.right")
                        .imageScale(.small)
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(expanded ? "Hides details" : "Shows details and actions")
            if expanded {
                ItemDetail(candidate: candidate)
                    .padding(.leading, 44)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var subtitle: some View {
        if let verdict = candidate.agentVerdict {
            Text("\(Image(systemName: "sparkles")) \(verdict.agent): \(verdict.reason)")
        } else if let blocker = candidate.blockers.first {
            Text(blocker)
        } else {
            Text(ruleText: candidate.detail)
        }
    }

    @ViewBuilder
    private var tag: some View {
        if ItemState(candidate, bucket: model.bucket(of: candidate)) == .blocked {
            let blocked = candidate.isActionable
            Text(blocked ? "Blocked" : "Report only")
                .font(.caption.weight(.medium))
                .foregroundStyle(blocked ? Color.red : Color.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background((blocked ? Color.red : Color.secondary).opacity(0.12), in: Capsule())
        }
    }
}

private struct ItemDetail: View {
    @Environment(AppModel.self) private var model
    var candidate: Candidate

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let verdict = candidate.agentVerdict {
                Label {
                    Text("\(verdict.agent): \(verdict.reason)").fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "sparkles").foregroundStyle(.orange)
                }
            }
            Text(ruleText: candidate.detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            ForEach(candidate.blockers, id: \.self) { blocker in
                Label {
                    Text(blocker).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                }
            }
            Text(facts)
                .font(.caption)
                .foregroundStyle(.secondary)
            if candidate.isActionable {
                Text(commandText)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.separator, lineWidth: 1))
            }
            if !candidate.paths.isEmpty {
                locations
            }
            actions
        }
    }

    private var commandText: String {
        guard case let .commands(commands) = candidate.action else { return candidate.action.summary }
        let shown = commands.prefix(8).map(\.display)
        let more = commands.count - shown.count
        return (shown + (more > 0 ? ["and \(more) more \(more == 1 ? "command" : "commands")"] : [])).joined(separator: "\n")
    }

    private var facts: String {
        var parts = [candidate.category.label, "\(candidate.level.label) level"]
        if let modified = candidate.lastModified {
            parts.append("modified \(modified.formatted(.relative(presentation: .named)))")
        }
        if model.target.isRemote { parts.append("on \(model.target.displayName)") }
        return parts.joined(separator: " · ")
    }

    private var locations: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(candidate.paths.prefix(3), id: \.self) { path in
                HStack(spacing: 6) {
                    Text(model.target.isRemote ? path : (path as NSString).abbreviatingWithTildeInPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(path)
                    if !model.target.isRemote {
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                        } label: {
                            Image(systemName: "arrow.forward.circle")
                        }
                        .buttonStyle(.borderless)
                        .help("Reveal in Finder")
                        .accessibilityLabel("Reveal \(path) in Finder")
                    }
                }
            }
            if candidate.paths.count > 3 {
                Text("and \(candidate.paths.count - 3) more")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            if candidate.kept {
                Text("On your keep list.")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Stop Keeping") { model.setKept(candidate.id, title: candidate.title, paths: candidate.paths, false) }
                    .buttonStyle(.outline)
            } else if !candidate.isActionable {
                Text("Arin reports this but has no command to clean it.")
                    .foregroundStyle(.secondary)
                Spacer()
            } else if candidate.effectiveRisk == .keep {
                Text("\(candidate.agentVerdict?.agent ?? "Your agent") says to keep this, so Arin won't select it.")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Always Keep") { model.setKept(candidate.id, title: candidate.title, paths: candidate.paths, true) }
                    .buttonStyle(.outline)
                    .help("Add it to your keep list so Arin never cleans it, even after a rescan")
                Button(candidate.bytes > 0 ? "Clean Anyway \(candidate.bytes.formattedBytes)…" : "Clean Anyway…") {
                    model.confirmClean([candidate])
                }
                .buttonStyle(.outline)
                .disabled(model.phase.isBusy)
                .help("Clean it even though your agent advised keeping it")
            } else {
                Spacer()
                Button("Always Keep") { model.setKept(candidate.id, title: candidate.title, paths: candidate.paths, true) }
                    .buttonStyle(.outline)
                    .help("Add it to your keep list so Arin never cleans it")
                Button {
                    model.confirmClean([candidate])
                } label: {
                    Label(candidate.bytes > 0 ? "Clean \(candidate.bytes.formattedBytes)…" : "Clean…", systemImage: "checkmark")
                        .monospacedDigit()
                }
                .buttonStyle(.solid)
                .disabled(model.phase.isBusy)
                .help("Review and confirm cleaning this item")
            }
        }
        .padding(.top, 2)
    }
}

private struct DiskGrid: View {
    @Environment(AppModel.self) private var model

    private static let columns = 20
    private static let rows = 10

    private struct Part: Identifiable {
        var label: String
        var bytes: Int64
        var color: Color
        var weight: Int64
        var id: String { label }

        init(label: String, bytes: Int64, color: Color) {
            self.label = label
            self.bytes = bytes
            self.color = color
            weight = bytes
        }
    }

    var body: some View {
        let disk = model.disk
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Disk").font(.headline)
                Spacer()
                if disk.totalBytes > 0 {
                    Text("\((disk.totalBytes - disk.freeBytes).formattedBytes) of \(disk.totalBytes.formattedBytes) used")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            if disk.totalBytes > 0 {
                let parts = parts(disk)
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 22) {
                        grid(parts, disk: disk)
                        legend(parts).frame(minWidth: 200)
                    }
                    VStack(alignment: .leading, spacing: 16) {
                        grid(parts, disk: disk)
                        legend(parts)
                    }
                }
            } else {
                Text(model.target.isRemote ? "Waiting for the disk size from \(model.target.displayName)." : "The disk size isn't available.")
                    .foregroundStyle(.secondary)
            }
            if !model.target.isRemote {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                    Text("Alerts below \(model.lowSpaceThresholdGB) GB free")
                    Spacer()
                    SettingsLink { Text("Change") }
                        .buttonStyle(.outline)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
        }
        .card()
    }

    private func legend(_ parts: [Part]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(parts) { part in
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(part.color)
                        .frame(width: 10, height: 10)
                    Text(part.label).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(part.bytes.formattedBytes)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .font(.callout)
            }
        }
    }

    private func parts(_ disk: DiskStatus) -> [Part] {
        let groups = Dictionary(grouping: model.candidates.filter { $0.bytes > 0 }.outermost, by: \.category)
            .map { ($0.key, $0.value.reduce(0) { $0 + $1.bytes }) }
            .sorted { $0.1 > $1.1 }
        var parts = groups.prefix(5).map { Part(label: $0.0.label, bytes: $0.1, color: $0.0.color) }
        let other = groups.dropFirst(5).reduce(0) { $0 + $1.1 }
        if other > 0 { parts.append(Part(label: "Other found", bytes: other, color: .gray)) }
        let used = max(0, disk.totalBytes - disk.freeBytes)
        let found = parts.reduce(0) { $0 + $1.bytes }
        if found > used, found > 0 {
            let scale = Double(used) / Double(found)
            for index in parts.indices {
                parts[index].weight = Int64(Double(parts[index].bytes) * scale)
            }
        }
        let fitted = parts.reduce(0) { $0 + $1.weight }
        parts.insert(Part(label: "Everything else", bytes: max(0, used - fitted), color: .gray.opacity(0.35)), at: 0)
        parts.append(Part(label: "Free", bytes: disk.freeBytes, color: .primary.opacity(0.08)))
        return parts
    }

    private func cells(_ parts: [Part], total: Int64) -> [Color] {
        let count = Self.columns * Self.rows
        let exact = parts.map { Double($0.weight) / Double(max(total, 1)) * Double(count) }
        var sizes = exact.map { Int($0.rounded(.down)) }
        let order = exact.indices.sorted { exact[$0] - Double(sizes[$0]) > exact[$1] - Double(sizes[$1]) }
        var missing = count - sizes.reduce(0, +)
        for index in order where missing > 0 {
            sizes[index] += 1
            missing -= 1
        }
        return zip(parts, sizes).flatMap { part, size in Array(repeating: part.color, count: max(0, size)) }
    }

    private func grid(_ parts: [Part], disk: DiskStatus) -> some View {
        let colors = cells(parts, total: parts.reduce(0) { $0 + $1.weight })
        let alertCells = Int((Double(model.lowSpaceThreshold) / Double(disk.totalBytes) * Double(colors.count)).rounded())
        let firstAlert = model.target.isRemote ? colors.count : colors.count - alertCells
        return VStack(spacing: 3) {
            ForEach(0 ..< Self.rows, id: \.self) { row in
                HStack(spacing: 3) {
                    ForEach(0 ..< Self.columns, id: \.self) { column in
                        let index = row * Self.columns + column
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(index < colors.count ? colors[index] : .clear)
                            .overlay {
                                if index >= firstAlert {
                                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                        .strokeBorder(Color.orange.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [2, 1.5]))
                                }
                            }
                            .frame(width: 11, height: 11)
                    }
                }
            }
        }
        .fixedSize()
        .accessibilityElement()
        .accessibilityLabel("Disk use by category")
    }
}

extension Text {
    init(ruleText: String) {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        self.init((try? AttributedString(markdown: ruleText, options: options)) ?? AttributedString(ruleText))
    }
}
