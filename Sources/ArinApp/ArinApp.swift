import AppKit
import ArinCore
import SwiftUI

@main
struct ArinApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("Arin", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 860, minHeight: 540)
        }
        .defaultSize(width: 1180, height: 720)
        .defaultLaunchBehavior(.presented)
        .commands { ArinCommands(model: model) }

        MenuBarExtra {
            MenuBarView()
                .environment(model)
        } label: {
            Label {
                Text(model.disk.freeBytes.compactBytes)
            } icon: {
                Image(nsImage: .diskUsage(model.disk.usedFraction))
            }
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environment(model)
        }
    }
}

private struct ArinCommands: Commands {
    var model: AppModel

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button(model.canStop ? "Stop" : "Scan") {
                model.canStop ? model.stop() : model.startScan()
            }
            .keyboardShortcut("r")
            .disabled(model.phase.isBusy && !model.canStop)
            Button("Review with Agent") { model.startReview() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!model.canReview)
            Divider()
            Button("Clean…") { model.showingConfirm = true }
                .disabled(!model.canClean)
        }

        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Select Safe Items") { model.selectSafe(in: model.visibleCandidates) }
                .disabled(model.report == nil || model.visibleCandidates.isEmpty)
            Button("Select None") { model.setAll(model.visibleCandidates, selected: false) }
                .keyboardShortcut("a", modifiers: [.command, .option])
                .disabled(model.report == nil || model.visibleCandidates.isEmpty)
        }

        CommandGroup(before: .sidebar) {
            Button("All Items") { model.sidebar = .all }
                .keyboardShortcut("1")
            Button("Space Map") { model.sidebar = .map }
                .keyboardShortcut("2")
                .disabled(model.report == nil)
            Button("Insights") { model.sidebar = .insights }
                .keyboardShortcut("3")
                .disabled(model.report.map { $0.insights.isEmpty && $0.ruleErrors.isEmpty } ?? true)
            Button("History") { model.sidebar = .history }
                .keyboardShortcut("4")
            Button("Applications") { model.sidebar = .apps }
                .keyboardShortcut("5")
            Divider()
            Button(model.showingInspector ? "Hide Inspector" : "Show Inspector") { model.showingInspector.toggle() }
                .keyboardShortcut("i", modifiers: [.command, .option])
            Divider()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool { false }
}

extension NSImage {
    static func diskUsage(_ fraction: Double) -> NSImage {
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 1.75, dy: 1.75))
            ring.lineWidth = 1.5
            NSColor.black.set()
            ring.stroke()
            let center = NSPoint(x: rect.midX, y: rect.midY)
            let wedge = NSBezierPath()
            wedge.move(to: center)
            wedge.appendArc(withCenter: center, radius: 4.5, startAngle: 90, endAngle: 90 - 360 * min(max(fraction, 0), 1), clockwise: true)
            wedge.close()
            wedge.fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "\(Int((fraction * 100).rounded()))% used"
        return image
    }
}

extension Int64 {
    var compactBytes: String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .decimal
        formatter.allowedUnits = [.useGB, .useTB]
        formatter.allowsNonnumericFormatting = false
        formatter.zeroPadsFractionDigits = false
        return formatter.string(fromByteCount: self)
    }
}
