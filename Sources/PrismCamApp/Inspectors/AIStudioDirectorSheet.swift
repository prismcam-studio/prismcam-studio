import SwiftUI
import AppKit
import PrismCamCore
import PrismCamMedia

/// Sleek, zero-friction AI Studio Director sheet offering:
/// 1. 1-Click Face-Aware On-Device Auto-Tune (Apple Silicon Vision — zero setup, offline)
/// 2. Seamless Local MCP Bridge for normal Claude Desktop / Cursor / Antigravity subscribers (zero API keys)
/// 3. Direct 1-Click Vision AI (auto-detected Ollama / LM Studio, optional Keychain API keys, + 2-pass Verify)
/// 4. Browser-Chat Fallback for web-only ChatGPT / Gemini / Claude subscribers
public struct AIStudioDirectorSheet: View {
    @ObservedObject var engine: StudioEngine
    @Environment(\.dismiss) private var dismiss

    private enum ModeTab: String, CaseIterable, Identifiable {
        case subscribers = "My AI App (No API Key)"
        case directVision = "Direct Vision AI / Local"
        var id: String { rawValue }
    }

    @State private var selectedTab: ModeTab = .subscribers
    @State private var selectedGoal: AIStudioGoal = .naturalStudio
    @State private var userNote: String = ""

    // Direct Vision AI state
    @State private var selectedProvider: AIProviderKind = .ollama
    @State private var modelName: String = AIProviderKind.ollama.defaultModel
    @State private var endpointURL: String = AIProviderKind.ollama.defaultEndpointURL
    @State private var apiKeyDraft: String = ""
    @State private var hasStoredKeychainKey: Bool = false
    @State private var discoveredLocalModels: [String] = []
    @State private var twoPassVerify: Bool = true
    @State private var isRunningVisionAI: Bool = false
    @State private var visionStatusText: String = ""
    @State private var visionErrorText: String?

    // Web Chat paste-back helper
    @State private var webChatResponseDraft: String = ""
    @State private var webChatStatus: String?

    public init(engine: StudioEngine) {
        self.engine = engine
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    instantAutoTuneCard

                    if let recipe = engine.lastAIRecipe {
                        activeRecipeFeedbackCard(recipe)
                    }

                    Picker("AI Mode", selection: $selectedTab) {
                        ForEach(ModeTab.allCases) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)

                    if selectedTab == .subscribers {
                        mcpSubscriberCard
                        webChatHelperCard
                    } else {
                        directVisionAICard
                    }
                }
                .padding(16)
            }
        }
        .frame(width: 580, height: 640)
        .onAppear {
            loadProviderDefaults(selectedProvider)
            if selectedProvider.isLocal {
                Task { await scanLocalModels() }
            }
        }
        .onChange(of: selectedProvider) { _, next in
            loadProviderDefaults(next)
            if next.isLocal {
                Task { await scanLocalModels() }
            }
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles.tv")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Color.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text("AI Studio Director")
                    .font(.system(size: 15, weight: .bold))
                Text("Face-aware Auto-Tune, Local MCP for Claude/Cursor, and Direct Vision AI — zero telemetry")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial)
    }

    // MARK: - 1. Instant Face-Aware On-Device Auto-Tune (Zero Setup)

    private var instantAutoTuneCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Instant On-Device Auto-Tune", systemImage: "wand.and.stars")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Text("100% Offline · Apple Vision")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Picker("Target Look", selection: $selectedGoal) {
                    ForEach(AIStudioGoal.allCases) { goal in
                        Text(goal.rawValue).tag(goal)
                    }
                }
                .pickerStyle(.menu)
                .controlSize(.small)

                Spacer()

                Button {
                    _ = engine.runOnDeviceFaceAwareAutoTune(goal: selectedGoal)
                } label: {
                    Label("Auto-Tune My Look", systemImage: "sparkles")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
            }

            Text("Meters exposure, backlighting, white balance, and framing directly on your face via Apple Silicon Neural Engine — works immediately with no account or API key.")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(cardBackground)
    }

    // MARK: - Active Recipe Feedback, Coaching Tips & Live Before/After

    @ViewBuilder
    private func activeRecipeFeedbackCard(_ recipe: AIStudioLookRecipe) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(.green)
                Text(recipe.summary)
                    .font(.system(size: 11.5, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
            }

            if !recipe.coachingTips.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(recipe.coachingTips, id: \.self) { tip in
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "lightbulb.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.orange)
                                .padding(.top, 2)
                            Text(tip)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }

            if engine.canRevertAILook {
                HStack(spacing: 8) {
                    Toggle("Preview Original (Before)", isOn: Binding(
                        get: { engine.isComparingOriginalLook },
                        set: { engine.setCompareOriginalLook($0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.system(size: 11))

                    Spacer()

                    Button(role: .destructive) {
                        engine.revertAILookRecipe()
                    } label: {
                        Label("Revert to Original", systemImage: "arrow.uturn.backward")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.top, 2)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.green.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.green.opacity(0.25), lineWidth: 1)
                )
        )
    }

    // MARK: - 2. Native Local MCP Bridge (Normal Claude Desktop / Cursor Subscribers — Zero API Keys)

    private var mcpSubscriberCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Claude Desktop / Cursor / Antigravity (MCP)", systemImage: "cpu")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Text(
                    engine.isMCPServerRunning
                        ? (engine.activeMCPClientName.map { "Connected: \($0)" } ?? "Live on 127.0.0.1:\(engine.project.mcpServerPort)")
                        : (engine.project.mcpServerEnabled ? "Port Bind Error" : "Off by Default")
                )
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(
                        engine.isMCPServerRunning
                            ? (engine.activeMCPClientName != nil ? Color.cyan : Color.green)
                            : (engine.project.mcpServerEnabled ? Color.orange : Color.secondary)
                    )
            }

            Text("Use your existing Claude Pro, Cursor, or Antigravity subscription with zero API keys. Each connecting app asks for your one-time session approval; connected AI tools can capture your active program output (including shared screens) and show an AI badge in the toolbar.")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)

            if let connectedName = engine.activeMCPClientName {
                HStack {
                    Label("Active session: \(connectedName)", systemImage: "sparkles")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.cyan)
                    Spacer()
                    Button("Disconnect") {
                        engine.disconnectActiveMCPSessions()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            Toggle("Enable Local AI Bridge (Loopback 127.0.0.1 · Keychain Auth)", isOn: Binding(
                get: { engine.project.mcpServerEnabled },
                set: { engine.setMCPServerEnabled($0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .font(.system(size: 11.5, weight: .medium))

            HStack(spacing: 8) {
                Button {
                    engine.installIntoClaudeDesktopConfig()
                } label: {
                    Label("1-Click Connect Claude Desktop", systemImage: "bolt.fill")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    let execPath = Bundle.main.executableURL?.path ?? "/Applications/PrismCam Studio.app/Contents/MacOS/PrismCam Studio"
                    let snippet = LocalMCPServer.claudeDesktopConfigSnippet(
                        executablePath: execPath,
                        port: engine.project.mcpServerPort
                    )
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(snippet, forType: .string)
                    engine.notify("Copied MCP config (zero secrets — Keychain-authenticated).")
                } label: {
                    Label("Copy MCP Config", systemImage: "doc.on.doc")
                        .font(.system(size: 11))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    let starter = "Use the PrismCam Studio Director skill to inspect my live camera right now, optimize my lighting, exposure, white balance, and focus for \(selectedGoal.rawValue), then capture another snapshot to verify the result."
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(starter, forType: .string)
                    engine.notify("Copied starter prompt — paste into Claude Desktop / Cursor.")
                } label: {
                    Label("Copy Prompt", systemImage: "text.quote")
                        .font(.system(size: 11))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(cardBackground)
    }

    // MARK: - 3. Browser Chat Subscriber Helper (ChatGPT / Gemini / Claude.ai Web)

    private var webChatHelperCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Using ChatGPT, Gemini, or Claude in a Browser?", systemImage: "globe")
                .font(.system(size: 12, weight: .semibold))

            HStack(spacing: 8) {
                Button {
                    copySnapshotAndPromptForWebChat()
                } label: {
                    Label("Copy Prompt & Save Frame", systemImage: "photo.on.rectangle")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if let webChatStatus {
                    Text(webChatStatus)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            HStack(spacing: 8) {
                TextField("Paste your AI's JSON reply here…", text: $webChatResponseDraft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))

                Button("Apply") {
                    if let recipe = AIStudioLookRecipe.parse(from: webChatResponseDraft) {
                        engine.applyAILookRecipe(recipe, sourceLabel: "Web AI Look")
                        webChatStatus = "Applied AI look!"
                        webChatResponseDraft = ""
                    } else {
                        webChatStatus = "No valid look JSON found in pasted text."
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(webChatResponseDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
        .background(cardBackground)
    }

    // MARK: - 4. Direct 1-Click Vision AI (Ollama / LM Studio / API Key)

    private var directVisionAICard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Direct 1-Click Vision AI", systemImage: "eye.circle")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                if selectedProvider.isLocal {
                    Button("Scan Local Models") {
                        Task { await scanLocalModels() }
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                }
            }

            Picker("Provider", selection: $selectedProvider) {
                ForEach(AIProviderKind.allCases) { p in
                    Text(p.rawValue).tag(p)
                }
            }
            .pickerStyle(.menu)
            .controlSize(.small)

            if selectedProvider.isLocal && !discoveredLocalModels.isEmpty {
                Picker("Installed Local Model", selection: $modelName) {
                    ForEach(discoveredLocalModels, id: \.self) { m in
                        Text(m).tag(m)
                    }
                }
                .pickerStyle(.menu)
                .controlSize(.small)
            } else {
                HStack(spacing: 8) {
                    Text("Model")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 62, alignment: .leading)
                    TextField("Model ID", text: $modelName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                }
            }

            HStack(spacing: 8) {
                Text("Endpoint")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 62, alignment: .leading)
                TextField("https:// or http://127.0.0.1", text: $endpointURL)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
            }

            if !selectedProvider.isLocal {
                HStack(spacing: 8) {
                    Text("API Key")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 62, alignment: .leading)
                    SecureField(hasStoredKeychainKey ? "Saved in macOS Keychain (paste to replace)" : "Stored strictly in macOS Keychain", text: $apiKeyDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11))

                    Button("Save") {
                        let cleaned = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleaned.isEmpty, KeychainSecretStore.saveAIProviderKey(cleaned, for: selectedProvider) {
                            hasStoredKeychainKey = true
                            apiKeyDraft = ""
                            engine.notify("Saved \(selectedProvider.rawValue) key in macOS Keychain.")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if hasStoredKeychainKey {
                        Button(role: .destructive) {
                            KeychainSecretStore.deleteAIProviderKey(for: selectedProvider)
                            hasStoredKeychainKey = false
                            engine.notify("Removed API key from macOS Keychain.")
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }

            TextField("Optional note (e.g. 'glare on glasses', 'warm yellow ceiling light')", text: $userNote)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))

            Toggle("2-Pass Closed-Loop Verify (AI inspects updated frame & refines)", isOn: $twoPassVerify)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))

            HStack(spacing: 10) {
                Button {
                    Task { await runDirectVisionOptimization() }
                } label: {
                    if isRunningVisionAI {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.trailing, 4)
                    }
                    Label(isRunningVisionAI ? visionStatusText : "Optimize & Verify with AI", systemImage: "sparkles")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .disabled(isRunningVisionAI)

                if let err = visionErrorText {
                    Text(err)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
            }
        }
        .padding(12)
        .background(cardBackground)
    }

    // MARK: - Actions

    private func loadProviderDefaults(_ provider: AIProviderKind) {
        modelName = provider.defaultModel
        endpointURL = provider.defaultEndpointURL
        apiKeyDraft = ""
        hasStoredKeychainKey = !provider.isLocal && (KeychainSecretStore.loadAIProviderKey(for: provider) != nil)
        discoveredLocalModels = []
        visionErrorText = nil
    }

    private func scanLocalModels() async {
        let models = await AIStudioDirectorClient.discoverLocalModels(for: selectedProvider, baseEndpoint: endpointURL)
        await MainActor.run {
            discoveredLocalModels = models
            if let preferred = models.first(where: {
                let low = $0.lowercased()
                return low.contains("vl") || low.contains("vision") || low.contains("llava") || low.contains("gemma") || low.contains("qwen") || low.contains("minicpm")
            }) ?? models.first {
                modelName = preferred
            }
        }
    }

    private func runDirectVisionOptimization() async {
        await MainActor.run {
            isRunningVisionAI = true
            visionErrorText = nil
            visionStatusText = "Pass 1: Analyzing live frame…"
        }
        defer {
            Task { @MainActor in
                isRunningVisionAI = false
                visionStatusText = ""
            }
        }

        guard let jpeg1 = engine.captureVisionSnapshotJPEG(maxWidth: 768) else {
            await MainActor.run { visionErrorText = "No live video frame available yet." }
            return
        }

        let resolvedKey: String? = {
            if selectedProvider.isLocal { return nil }
            let draft = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            if !draft.isEmpty { return draft }
            return KeychainSecretStore.loadAIProviderKey(for: selectedProvider)
        }()

        let (color1, hw1) = engine.currentAITargetColorAndHardware()
        do {
            let pass1 = try await AIStudioDirectorClient.optimizeFrame(
                jpegData: jpeg1,
                currentColor: color1,
                currentHardware: hw1,
                goal: selectedGoal,
                userNote: userNote,
                provider: selectedProvider,
                model: modelName,
                endpointURLString: endpointURL,
                apiKey: resolvedKey,
                passNumber: 1
            )
            await MainActor.run {
                engine.applyAILookRecipe(pass1, sourceLabel: selectedProvider.rawValue)
            }

            if twoPassVerify {
                await MainActor.run { visionStatusText = "Pass 2: Visually verifying…" }
                try? await Task.sleep(nanoseconds: 550_000_000)
                if let jpeg2 = engine.captureVisionSnapshotJPEG(maxWidth: 768) {
                    let (color2, hw2) = engine.currentAITargetColorAndHardware()
                    let pass2 = try await AIStudioDirectorClient.optimizeFrame(
                        jpegData: jpeg2,
                        currentColor: color2,
                        currentHardware: hw2,
                        goal: selectedGoal,
                        userNote: userNote,
                        provider: selectedProvider,
                        model: modelName,
                        endpointURLString: endpointURL,
                        apiKey: resolvedKey,
                        passNumber: 2
                    )
                    await MainActor.run {
                        engine.applyAILookRecipe(pass2, sourceLabel: "\(selectedProvider.rawValue) (Verified)")
                    }
                }
            }
        } catch {
            await MainActor.run {
                visionErrorText = error.localizedDescription
            }
        }
    }

    private func copySnapshotAndPromptForWebChat() {
        guard let jpeg = engine.captureVisionSnapshotJPEG(maxWidth: 1024) else {
            webChatStatus = "No live frame available yet."
            return
        }
        let (color, hw) = engine.currentAITargetColorAndHardware()
        let prompt = AIStudioDirectorClient.buildOptimizationPrompt(
            currentColor: color,
            currentHardware: hw,
            goal: selectedGoal,
            userNote: userNote
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)

        let cacheBase = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let snapDir = cacheBase.appendingPathComponent("PrismCamStudio/AISnapshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let snapURL = snapDir.appendingPathComponent("PrismCam_AI_Snapshot.jpg")
        try? jpeg.write(to: snapURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: snapURL.path)
        NSWorkspace.shared.activateFileViewerSelecting([snapURL])
        webChatStatus = "Prompt copied & snapshot revealed in Finder — drop into your AI chat!"
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.primary.opacity(0.045))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
            )
    }
}
