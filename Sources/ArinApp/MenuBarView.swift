import ArinCore
import SwiftUI

struct MenuBarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DiskGauge(disk: model.disk, threshold: model.lowSpaceThreshold, compact: true)
            if model.isLowOnSpace {
                Label {
                    Text("Below your \(model.lowSpaceThresholdGB) GB alert threshold")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
                .font(.callout)
            }
            if model.phase.isBusy {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(model.phase.label).font(.caption).lineLimit(2)
                }
            } else if let report = model.report {
                let safe = model.candidates.filter { $0.isDefaultSelected(at: model.level) }
                Text("\(safe.dedupedBytes.formattedBytes) safe to clean at \(model.level.label) · scanned \(report.finishedAt.formatted(.relative(presentation: .named)))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Button("Open Arin") {
                    openWindow(id: "main")
                    NSApp.activate()
                }
                if model.canStop {
                    Button("Stop") { model.stop() }
                } else {
                    Button("Scan") {
                        openWindow(id: "main")
                        NSApp.activate()
                        model.startScan()
                    }
                    .disabled(model.phase.isBusy)
                }
                Spacer()
                Button {
                    openSettings()
                    NSApp.activate()
                } label: { Image(systemName: "gearshape") }
                    .help("Settings")
                Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }
                    .help("Quit Arin")
            }
        }
        .padding(14)
        .frame(width: 300)
        .onAppear { model.refreshDisk() }
    }
}

enum TankIcon {
    static func image(usedFraction: Double) -> NSImage {
        let fill = min(max(usedFraction, 0), 1)
        let image = NSImage(size: NSSize(width: 11, height: 16), flipped: false) { _ in
            let body = NSRect(x: 1, y: 0.75, width: 9, height: 14.5)
            let outline = NSBezierPath(roundedRect: body, xRadius: 2.6, yRadius: 2.6)
            outline.lineWidth = 1.3
            NSColor.black.set()
            outline.stroke()
            let inner = body.insetBy(dx: 1.9, dy: 1.9)
            let level = NSRect(x: inner.minX, y: inner.minY, width: inner.width, height: inner.height * fill)
            NSBezierPath(roundedRect: level, xRadius: 1, yRadius: 1).fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "\(Int((fill * 100).rounded()))% used"
        return image
    }
}
