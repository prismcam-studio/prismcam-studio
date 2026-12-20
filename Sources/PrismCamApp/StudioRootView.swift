import SwiftUI
import AppKit
import PrismCamCore

/// Root native macOS PrismCam Studio workspace view combining the top toolbar,
/// live Preview/Program viewport, bottom preset dock, collapsible inspector sidebar,
/// appearance sync, and bottom-left notification toast banner.
public struct StudioRootView: View {
    @ObservedObject var engine: StudioEngine
    @State private var isInspectorVisible: Bool = true

    public init(engine: StudioEngine) {
        self.engine = engine
    }

    public var body: some View {
        ZStack(alignment: .bottomLeading) {
            VStack(spacing: 0) {
                TopToolbarView(engine: engine)

                HSplitView {
                    // Left Stage: Live Viewport + Bottom Preset Dock
                    VStack(spacing: 0) {
                        LiveViewportView(engine: engine)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                        Divider()

                        PresetDockView(engine: engine)
                            .frame(height: 176)
                    }
                    .frame(minWidth: 560, maxWidth: .infinity, maxHeight: .infinity)

                    // Right Collapsible Inspector Panel
                    if isInspectorVisible {
                        expandedInspectorPanel
                            .frame(minWidth: 360, idealWidth: 392, maxWidth: 420, maxHeight: .infinity)
                    } else {
                        collapsedInspectorRail
                            .frame(width: 46)
                            .frame(maxHeight: .infinity)
                    }
                }
            }

            // Bottom-left Toast Notification Banner
            if let message = engine.lastNotification {
                notificationToast(message)
                    .padding(.leading, 14)
                    .padding(.bottom, 14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .zIndex(50)
            }
        }
        .frame(minWidth: 1120, minHeight: 680)
        .preferredColorScheme(preferredColorScheme)
        .animation(.easeInOut(duration: 0.2), value: engine.lastNotification)
        .animation(.easeInOut(duration: 0.18), value: isInspectorVisible)
        .onAppear {
            applyAppKitAppearance(engine.project.appearance)
        }
        .onChange(of: engine.project.appearance) { _, newAppearance in
            applyAppKitAppearance(newAppearance)
        }
    }

    // MARK: - Expanded Inspector Panel

    private var expandedInspectorPanel: some View {
        VStack(spacing: 0) {
            // Top Simple / Pro Mode Bar + Collapse Toggle
            HStack(spacing: 8) {
                Picker("Interface Mode", selection: $engine.project.interfaceMode) {
                    ForEach(StudioInterfaceMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .help("Switch between Simple essentials and full Pro broadcast controls")

                if engine.isCanvasDrawModeActive {
                    Text("DRAW ON")
                        .font(.system(size: 8.5, weight: .heavy, design: .rounded))
                        .tracking(0.5)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor))
                }

                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isInspectorVisible = false
                    }
                } label: {
                    Image(systemName: "sidebar.trailing")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Collapse Inspector Sidebar")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(.ultraThinMaterial)

            Divider()

            if engine.project.interfaceMode == .simple {
                SimpleStudioInspectorView(engine: engine)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // Pro Mode: Horizontal InspectorTab Icon + Micro-Label Strip
                HStack(spacing: 2) {
                    ForEach(InspectorTab.allCases) { tab in
                        let isSelected = engine.selectedTab == tab
                        Button {
                            engine.selectedTab = tab
                        } label: {
                            VStack(spacing: 2) {
                                Image(systemName: tab.icon)
                                    .font(.system(size: 12.5, weight: isSelected ? .bold : .medium))
                                Text(tab.shortLabel)
                                    .font(.system(size: 8.5, weight: isSelected ? .bold : .medium, design: .rounded))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                            }
                            .foregroundStyle(isSelected ? Color.white : Color.secondary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 38)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isSelected ? Color.accentColor : Color.clear)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help(tab.rawValue)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial)

                Divider()

                // Active Pro Tab Header
                HStack(spacing: 7) {
                    Image(systemName: engine.selectedTab.icon)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.accentColor)

                    Text(engine.selectedTab.rawValue)
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(.primary)

                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.03))

                Divider()

                // Active Inspector Content
                activeInspectorContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(.ultraThinMaterial)
    }

    @ViewBuilder
    private var activeInspectorContent: some View {
        switch engine.selectedTab {
        case .sources:
            SourcesInspectorView(engine: engine)
        case .layers:
            LayersAndEffectsView(engine: engine)
        case .background:
            BackgroundAndChromaView(engine: engine)
        case .overlays, .whiteboard:
            OverlaysAndWhiteboardView(engine: engine)
        case .audio, .broadcast:
            AudioAndBroadcastView(engine: engine)
        case .automation:
            AutomationAndSettingsView(engine: engine)
        }
    }

    // MARK: - Collapsed Vertical Inspector Rail

    private var collapsedInspectorRail: some View {
        VStack(spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isInspectorVisible = true
                }
            } label: {
                Image(systemName: "sidebar.trailing")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 32, height: 30)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                    )
            }
            .buttonStyle(.plain)
            .help("Expand Inspector Sidebar")
            .padding(.top, 6)

            Divider()
                .padding(.horizontal, 6)

            ForEach(InspectorTab.allCases) { tab in
                let isSelected = engine.selectedTab == tab
                Button {
                    engine.openProTab(tab)
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isInspectorVisible = true
                    }
                } label: {
                    Image(systemName: tab.icon)
                        .font(.system(size: 14, weight: isSelected ? .bold : .medium))
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                        .frame(width: 34, height: 32)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Open \(tab.rawValue)")
            }

            Spacer()
        }
        .background(.ultraThinMaterial)
    }

    // MARK: - Bottom-Left Notification Toast Banner

    private func notificationToast(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.accentColor)

            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(2)

            Button {
                engine.lastNotification = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.ultraThinMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.28), radius: 10, y: 4)
        .frame(maxWidth: 420, alignment: .leading)
    }

    // MARK: - Appearance Helpers

    private var preferredColorScheme: ColorScheme? {
        switch engine.project.appearance {
        case .dark: return .dark
        case .light: return .light
        case .system: return nil
        }
    }

    private func applyAppKitAppearance(_ mode: AppAppearanceMode) {
        switch mode {
        case .dark:
            NSApp.appearance = NSAppearance(named: .darkAqua)
        case .light:
            NSApp.appearance = NSAppearance(named: .aqua)
        case .system:
            NSApp.appearance = nil
        }
    }
}
