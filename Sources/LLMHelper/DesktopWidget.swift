import AppKit
import SwiftUI

/// Fenêtre flottante minimaliste façon widget bureau macOS (déplaçable librement, sans barre de titre).
@MainActor
final class DesktopWidgetController {
    private var panel: NSPanel?

    func setVisible(_ visible: Bool, store: UsageStore, settings: AppSettings, onOpenMain: @escaping () -> Void) {
        if visible {
            if panel == nil {
                let p = NSPanel(
                    contentRect: NSRect(x: 40, y: 80, width: 230, height: 150),
                    styleMask: [.nonactivatingPanel, .borderless],
                    backing: .buffered,
                    defer: false
                )
                p.isFloatingPanel = false
                p.level = .normal
                p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
                p.isOpaque = false
                p.backgroundColor = .clear
                p.hasShadow = true
                p.isMovableByWindowBackground = true
                p.setFrameAutosaveName("LLMHelperDesktopWidget")
                let view = DesktopWidgetView(onOpenMain: onOpenMain)
                    .environmentObject(store)
                    .environmentObject(settings)
                let host = NSHostingController(rootView: view)
                host.sizingOptions = .preferredContentSize
                p.contentViewController = host
                panel = p
            }
            panel?.orderFront(nil)
        } else {
            panel?.orderOut(nil)
        }
    }
}

struct DesktopWidgetView: View {
    @EnvironmentObject var store: UsageStore
    @EnvironmentObject var settings: AppSettings
    var onOpenMain: () -> Void

    var body: some View {
        let today = store.snapshot.summaries[.today] ?? Summary()
        let accounts = store.allAccountSnapshots().prefix(3)
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: "gauge.with.dots.needle.67percent")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.secondary)
                Text("LLM Helper").font(.system(size: 11, weight: .bold, design: .rounded))
                Spacer()
                Text(settings.maskCost(Fmt.cost(today.total)))
                    .font(.system(size: 13, weight: .heavy, design: .rounded))
                    .monospacedDigit()
            }

            if accounts.isEmpty {
                Text("Aucun quota actif").font(.caption2).foregroundStyle(.secondary)
            } else {
                ForEach(Array(accounts)) { acc in
                    let p = acc.provider ?? .claude
                    let relevant: [LimitWindow] = {
                        if p == .gemini, acc.limits.windows.contains(where: { $0.group == "Gemini" }) {
                            return acc.limits.windows.filter { $0.group == "Gemini" }
                        }
                        return acc.limits.windows
                    }()
                    let w = relevant.first
                    if let w {
                        let used = w.effectivePercent()
                        let display = settings.showRemainingPercent ? w.remainingPercent() : used
                        VStack(spacing: 3) {
                            HStack(spacing: 5) {
                                Circle().fill(p.color).frame(width: 6, height: 6)
                                Text(settings.maskLabel(acc.label))
                                    .font(.system(size: 10.5, weight: .semibold)).lineLimit(1)
                                Spacer()
                                Text("\(Int(display.rounded())) %")
                                    .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                            }
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.primary.opacity(0.1))
                                    Capsule()
                                        .fill((used >= 90 ? Color.red : (used >= 75 ? .orange : p.color)).gradient)
                                        .frame(width: max(geo.size.width * display / 100, display > 0 ? 4 : 0))
                                }
                            }
                            .frame(height: 5)
                        }
                    }
                }
            }

            if let rec = store.recommendedAccount() {
                HStack(spacing: 4) {
                    Image(systemName: "sparkles").font(.system(size: 8.5)).foregroundStyle(rec.provider.color)
                    Text("Idéal : \(settings.maskLabel(rec.label)) (\(Int(rec.freePercent.rounded())) %)")
                        .font(.system(size: 9.5)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .padding(12)
        .frame(width: 224)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.primary.opacity(0.12)))
        )
        .onTapGesture(count: 2) { onOpenMain() }
        .help("Glisser pour déplacer · Double-clic pour ouvrir LLM Helper · Désactivable dans Paramètres")
    }
}
