import SwiftUI
import AppKit
import UniformTypeIdentifiers
import PrismCamCore
import PrismCamMedia
import PrismCamVirtualCam

public struct AudioAndBroadcastView: View {
    @ObservedObject var engine: StudioEngine

    private enum Section: String, CaseIterable, Identifiable {
        case audio = "Audio Mixer"
        case broadcast = "Camera, Rec & Stream"
        var id: String { rawValue }
    }

    @State private var selectedSection: Section = .audio
    @State private var flashedPadID: UUID?
    @State private var revealedKeyIDs: Set<UUID> = []
    @State private var exportingTakeURLs: Set<URL> = []

    public init(engine: StudioEngine) {
        self.engine = engine
    }

    public var body: some View {
        VStack(spacing: 0) {
            Picker("Section", selection: $selectedSection) {
                ForEach(Section.allCases) { section in
                    Text(section.rawValue).tag(section)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            ScrollView {
                VStack(spacing: 12) {
                    switch selectedSection {
                    case .audio:
                        audioMixerSection
                    case .broadcast:
                        broadcastSection
                    }
                }
                .padding(12)
            }
        }
        .onAppear {
            syncSection(from: engine.selectedTab)
        }
        .onChange(of: engine.selectedTab) { _, newTab in
            syncSection(from: newTab)
        }
        .onChange(of: selectedSection) { _, newSection in
            let targetTab: InspectorTab = (newSection == .audio) ? .audio : .broadcast
            if (engine.selectedTab == .audio || engine.selectedTab == .broadcast) && engine.selectedTab != targetTab {
                engine.selectedTab = targetTab
            }
        }
    }

    private func syncSection(from tab: InspectorTab) {
        switch tab {
        case .audio:
            if selectedSection != .audio { selectedSection = .audio }
        case .broadcast:
            if selectedSection != .broadcast { selectedSection = .broadcast }
        default:
            break
        }
    }

    // MARK: - Audio Mixer Section

    private var audioMixerSection: some View {
        VStack(spacing: 12) {
            masterOutputCard
            virtualAudioRoutingCard
            audioChannelsCard
            soundboardCard
        }
    }

    private var masterOutputCard: some View {
        InspectorCard(title: "Master Output", systemImage: "slider.vertical.3") {
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    Button {
                        engine.toggleMasterMute()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: engine.isMasterMuted ? "speaker.slash.fill" : "speaker.wave.3.fill")
                            Text(engine.isMasterMuted ? "Muted" : "Live")
                                .font(.caption.weight(.semibold))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(engine.isMasterMuted ? Color.red.opacity(0.85) : Color.green.opacity(0.22))
                        )
                        .foregroundStyle(engine.isMasterMuted ? .white : .green)
                    }
                    .buttonStyle(.plain)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text("Master Gain")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(Int((engine.masterVolume * 100).rounded()))%")
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(engine.masterVolume > 1.0 ? .orange : .primary)
                        }
                        Slider(
                            value: Binding(
                                get: { engine.masterVolume },
                                set: { newVal in
                                    engine.masterVolume = newVal
                                    engine.syncAudioChannels()
                                }
                            ),
                            in: 0.0...2.0,
                            step: 0.01
                        )
                        .controlSize(.small)
                    }
                }

                MasterVUMeterLiveView(
                    store: engine.audioMeterStore,
                    isMuted: engine.isMasterMuted
                )
            }
        }
    }

    private var virtualAudioRoutingCard: some View {
        InspectorCard(
            title: "Virtual Audio Bus Routing (Zoom / Teams Output)",
            systemImage: "airplayaudio",
            headerAccessory: {
                Button {
                    Task { await engine.refreshDevicesAndScreens() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Refresh audio output devices")
            }
        ) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                    Toggle(
                        "Route Mixed Audio Bus",
                        isOn: Binding(
                            get: { engine.project.virtualAudioRoutingEnabled },
                            set: { newVal in
                                engine.project.virtualAudioRoutingEnabled = newVal
                                engine.updateVirtualAudioRouting()
                            }
                        )
                    )
                    .font(.caption.weight(.semibold))

                    Spacer()

                    if engine.project.virtualAudioRoutingEnabled {
                        let isLive = engine.audioMixer.isVirtualAudioRoutingEnabled
                        HStack(spacing: 4) {
                            Circle()
                                .fill(isLive ? Color.green : Color.orange)
                                .frame(width: 6, height: 6)
                            Text(isLive ? "Live" : (engine.audioMixer.lastError != nil ? "Error" : "Select Device"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(isLive ? .green : .orange)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            Capsule()
                                .fill((isLive ? Color.green : Color.orange).opacity(0.14))
                        )
                    }
                }

                if engine.project.virtualAudioRoutingEnabled,
                   !engine.audioMixer.isVirtualAudioRoutingEnabled,
                   let err = engine.audioMixer.lastError, !err.isEmpty {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 6) {
                    Picker(
                        "Output Device",
                        selection: Binding<String>(
                            get: { engine.project.virtualAudioOutputUID ?? "" },
                            set: { newUID in
                                engine.project.virtualAudioOutputUID = newUID.isEmpty ? nil : newUID
                                engine.updateVirtualAudioRouting()
                            }
                        )
                    ) {
                        Text("Select Virtual Output Device…").tag("")
                        ForEach(engine.audioOutputDevices) { device in
                            Text(device.isVirtual ? "\(device.name) (Virtual)" : device.name)
                                .tag(device.uid)
                        }
                        if let savedUID = engine.project.virtualAudioOutputUID,
                           !savedUID.isEmpty,
                           !engine.audioOutputDevices.contains(where: { $0.uid == savedUID }) {
                            Text("Unavailable Device (\(savedUID))").tag(savedUID)
                        }
                    }
                    .controlSize(.small)
                    .font(.caption)
                }

                Toggle(
                    "Mix-Minus (Exclude Desktop / Call Audio)",
                    isOn: Binding(
                        get: { engine.project.virtualAudioMixMinusEnabled },
                        set: { engine.setVirtualAudioMixMinus($0) }
                    )
                )
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.caption)
                .help("Prevents call echo in Zoom/Meet by keeping desktop audio in Recordings/RTMP while excluding it from Virtual Audio output.")

                Text("Requires a virtual audio driver such as BlackHole 2ch or Loopback. Select that driver in Zoom, Meet, or Teams.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var audioChannelsCard: some View {
        InspectorCard(
            title: "Audio Channels (\(engine.project.audioChannels.count))",
            systemImage: "waveform.badge.mic",
            headerAccessory: {
                HStack(spacing: 6) {
                    Button {
                        Task { await engine.refreshDevicesAndScreens() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help("Refresh audio input devices")

                    Menu {
                        Button {
                            addAudioChannel(kind: .microphone)
                        } label: {
                            Label("Microphone", systemImage: "mic")
                        }
                        Button {
                            addAudioChannel(kind: .systemAudio)
                        } label: {
                            Label("Desktop / System Audio", systemImage: "speaker.wave.2")
                        }
                        Button {
                            addAudioChannel(kind: .mediaAudio)
                        } label: {
                            Label("Media Playback", systemImage: "film")
                        }
                        Button {
                            addAudioChannel(kind: .soundboard)
                        } label: {
                            Label("Soundboard Bus", systemImage: "music.note.list")
                        }
                    } label: {
                        Label("Add", systemImage: "plus")
                            .font(.caption.weight(.semibold))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }
        ) {
            VStack(alignment: .leading, spacing: 10) {
                // Single truthful Active Microphone selector (FIX-09)
                VStack(alignment: .leading, spacing: 5) {
                    Picker(
                        "Active Microphone",
                        selection: Binding<String>(
                            get: { engine.project.activeMicrophoneDeviceUniqueID ?? "" },
                            set: { newUID in
                                engine.setActiveMicrophone(uniqueID: newUID.isEmpty ? nil : newUID)
                            }
                        )
                    ) {
                        Text("System Default Microphone").tag("")
                        ForEach(engine.microphones) { mic in
                            Text(mic.name).tag(mic.uniqueID)
                        }
                    }
                    .controlSize(.small)
                    .font(.caption)

                    Text("Muting here affects Recording, RTMP, and Virtual Audio output — mute directly in Zoom/Meet unless routing Virtual Audio.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider()

                if engine.project.audioChannels.isEmpty {
                    Text("No audio channels configured. Click + Add to add a microphone or desktop audio strip.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 6)
                } else {
                    ForEach(engine.project.audioChannels) { channel in
                        channelStripView(for: channel)
                    }
                }
            }
        }
    }

    private func channelStripView(for channel: AudioChannelConfig) -> some View {
        let binding = audioChannelBinding(for: channel.id, fallback: channel)
        let anySoloActive = engine.project.audioChannels.contains(where: { $0.isSolo })
        let effectivelySilenced = channel.isMuted || (anySoloActive && !channel.isSolo)

        return VStack(alignment: .leading, spacing: 8) {
            // Channel Header Row
            HStack(spacing: 6) {
                Image(systemName: iconName(for: channel.kind))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)

                TextField("Channel Name", text: binding.name)
                    .textFieldStyle(.plain)
                    .font(.subheadline.weight(.semibold))

                Spacer(minLength: 4)

                // Mute Pill
                Button {
                    var updated = binding.wrappedValue
                    updated.isMuted.toggle()
                    binding.wrappedValue = updated
                } label: {
                    Text("M")
                        .font(.caption2.weight(.bold))
                        .frame(width: 22, height: 20)
                        .background(
                            RoundedRectangle(cornerRadius: 5)
                                .fill(channel.isMuted ? Color.red : Color.primary.opacity(0.08))
                        )
                        .foregroundStyle(channel.isMuted ? .white : .secondary)
                }
                .buttonStyle(.plain)
                .help("Mute channel")

                // Solo Pill
                Button {
                    var updated = binding.wrappedValue
                    updated.isSolo.toggle()
                    binding.wrappedValue = updated
                } label: {
                    Text("S")
                        .font(.caption2.weight(.bold))
                        .frame(width: 22, height: 20)
                        .background(
                            RoundedRectangle(cornerRadius: 5)
                                .fill(channel.isSolo ? Color.orange : Color.primary.opacity(0.08))
                        )
                        .foregroundStyle(channel.isSolo ? .white : .secondary)
                }
                .buttonStyle(.plain)
                .help("Solo channel")

                // Delete Channel Button
                Button(role: .destructive) {
                    deleteAudioChannel(id: channel.id)
                } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Remove channel")
            }

            // Live VU Meter Bar (isolated 15 Hz observer)
            ChannelVUMeterLiveView(
                store: engine.audioMeterStore,
                channelID: channel.id,
                isMuted: effectivelySilenced
            )

            // Volume Fader (0–200%)
            LabeledSliderRow(
                label: "Volume",
                valueText: "\(Int((channel.volume * 100).rounded()))%",
                value: binding.volume,
                range: 0.0...2.0,
                step: 0.01
            )

            // Stereo Pan (-1...1)
            LabeledSliderRow(
                label: "Pan",
                valueText: formatPan(channel.pan),
                value: binding.pan,
                range: -1.0...1.0,
                step: 0.02
            )

            // Lip-Sync Delay (0...500 ms)
            LabeledSliderRow(
                label: "Sync Delay",
                valueText: "\(Int(channel.syncDelayMs.rounded())) ms",
                value: binding.syncDelayMs,
                range: 0.0...500.0,
                step: 5.0
            )

            // Noise Gate (-80...-10 dB)
            LabeledSliderRow(
                label: "Noise Gate",
                valueText: channel.noiseGateDB <= -79.5 ? "Off" : "\(Int(channel.noiseGateDB.rounded())) dB",
                value: binding.noiseGateDB,
                range: -80.0...(-10.0),
                step: 1.0
            )

            // DSP, Monitoring & Mix-Minus Toggles
            HStack(spacing: 8) {
                Toggle(isOn: binding.voiceClarityEQ) {
                    Label("Voice Clarity EQ", systemImage: "waveform.path.ecg")
                        .font(.caption)
                }
                .toggleStyle(.checkbox)
                .controlSize(.small)

                Spacer()

                Toggle(isOn: binding.monitorOutput) {
                    Label("Monitor", systemImage: "headphones")
                        .font(.caption)
                }
                .toggleStyle(.checkbox)
                .controlSize(.small)
            }
            .padding(.top, 2)

            if channel.kind != .microphone {
                Toggle(
                    "Send to Virtual Audio output",
                    isOn: Binding(
                        get: { !binding.wrappedValue.excludeFromVirtualOutput },
                        set: { include in
                            var updated = binding.wrappedValue
                            updated.excludeFromVirtualOutput = !include
                            binding.wrappedValue = updated
                        }
                    )
                )
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                )
        )
    }

    private var soundboardCard: some View {
        InspectorCard(
            title: "Soundboard",
            systemImage: "square.grid.2x2.fill",
            headerAccessory: {
                Button {
                    addSoundboardPad()
                } label: {
                    Label("Add Pad", systemImage: "plus")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderless)
            }
        ) {
            let columns = [
                GridItem(.flexible(), spacing: 8),
                GridItem(.flexible(), spacing: 8)
            ]
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(engine.project.soundboardPads) { pad in
                    soundboardPadTile(for: pad)
                }
            }
        }
    }

    private func soundboardPadTile(for pad: SoundboardPad) -> some View {
        let accent = Color(rgba: pad.color)
        let isFlashing = (flashedPadID == pad.id)
        let subtitle: String = {
            if let path = pad.filePath, !path.isEmpty {
                return URL(fileURLWithPath: path).lastPathComponent
            }
            if let freq = pad.builtInToneFreq {
                return "Synth \(Int(freq.rounded())) Hz"
            }
            return "Chime"
        }()

        return ZStack(alignment: .topTrailing) {
            Button {
                engine.triggerSoundboardPad(pad)
                flashedPadID = pad.id
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                    if flashedPadID == pad.id {
                        flashedPadID = nil
                    }
                }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Image(systemName: pad.filePath == nil ? "waveform" : "music.note")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(accent)
                        Spacer()
                    }
                    Text(pad.label)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(accent.opacity(isFlashing ? 0.42 : 0.16))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(accent.opacity(isFlashing ? 0.95 : 0.45), lineWidth: isFlashing ? 2 : 1)
                        )
                )
            }
            .buttonStyle(.plain)

            HStack(spacing: 2) {
                Button {
                    pickAudioFile(for: pad.id)
                } label: {
                    Image(systemName: "folder.badge.plus")
                        .font(.caption2)
                        .padding(4)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .help("Attach custom audio file to pad")

                if pad.filePath != nil {
                    Button {
                        clearAudioFile(for: pad.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .padding(4)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Revert pad to built-in synthesized chime")
                }
            }
            .padding(5)
        }
    }

    // MARK: - Broadcast / Record / Virtual Cam / LAN Section

    private var broadcastSection: some View {
        VStack(spacing: 12) {
            virtualCameraCard
            recordingCard
            rtmpStreamingCard
            ndiOutputCard
            lanBroadcastCard
        }
    }

    private var recordingCard: some View {
        InspectorCard(title: "4K Recording & Snapshots", systemImage: "record.circle") {
            VStack(alignment: .leading, spacing: 10) {
                // Codec Picker
                Picker("Codec", selection: $engine.project.recording.codec) {
                    ForEach(RecordingCodec.allCases) { codec in
                        Text(codec.rawValue).tag(codec)
                    }
                }
                .controlSize(.small)
                .disabled(engine.isRecording)
                .onChange(of: engine.project.recording.codec) { _, newCodec in
                    if newCodec == .proRes422 {
                        engine.project.recording.fileFormat = "mov"
                    }
                }

                // File Format Picker
                HStack {
                    Text("Container")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Format", selection: $engine.project.recording.fileFormat) {
                        Text("MP4").tag("mp4")
                        Text("MOV").tag("mov")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 120)
                    .disabled(engine.isRecording || engine.project.recording.codec == .proRes422)
                }

                // Bitrate Slider (2 - 50 Mbps)
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text("Video Bitrate")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(
                            engine.project.recording.codec == .proRes422
                                ? "Auto (ProRes)"
                                : String(format: "%.1f Mbps", Double(engine.project.recording.videoBitrateKbps) / 1000.0)
                        )
                        .font(.caption.monospacedDigit().weight(.medium))
                    }
                    Slider(
                        value: Binding<Double>(
                            get: { Double(engine.project.recording.videoBitrateKbps) / 1000.0 },
                            set: { engine.project.recording.videoBitrateKbps = Int(($0 * 1000.0).rounded()) }
                        ),
                        in: 2.0...50.0,
                        step: 0.5
                    )
                    .controlSize(.small)
                    .disabled(engine.isRecording || engine.project.recording.codec == .proRes422)
                }

                Toggle("Include Audio Track", isOn: $engine.project.recording.includeAudio)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.caption)
                    .disabled(engine.isRecording)

                // Output Directory Row
                VStack(alignment: .leading, spacing: 4) {
                    Text("Output Folder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Text(abbreviatePath(engine.project.recording.outputDirectory))
                            .font(.caption2.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))

                        Button("Browse") {
                            browseRecordingFolder()
                        }
                        .controlSize(.small)
                        .disabled(engine.isRecording)

                        Button {
                            revealRecordingFolder()
                        } label: {
                            Image(systemName: "folder")
                        }
                        .controlSize(.small)
                        .help("Reveal output folder in Finder")
                    }
                }

                // Action Buttons Row
                HStack(spacing: 8) {
                    Button {
                        engine.toggleRecording()
                    } label: {
                        Label(
                            engine.isFinalizingRecording
                                ? "Finalizing…"
                                : (engine.isRecording ? "Stop Recording" : "Start Recording"),
                            systemImage: engine.isRecording ? "stop.fill" : "record.circle.fill"
                        )
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(engine.isRecording ? .red : .accentColor)
                    .disabled(engine.isFinalizingRecording)

                    Button {
                        engine.toggleRecordingPause()
                    } label: {
                        Label(
                            engine.isRecordingPaused ? "Resume" : "Pause",
                            systemImage: engine.isRecordingPaused ? "play.fill" : "pause.fill"
                        )
                        .font(.caption.weight(.semibold))
                        .padding(.vertical, 5)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!engine.isRecording || engine.isFinalizingRecording)

                    Button {
                        engine.takeSnapshot()
                    } label: {
                        Image(systemName: "camera.fill")
                            .font(.caption.weight(.semibold))
                            .padding(.vertical, 5)
                    }
                    .buttonStyle(.bordered)
                    .help("Save PNG Snapshot")
                }

                // Live Recording Readout
                HStack {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(engine.isRecording ? (engine.isRecordingPaused ? Color.orange : Color.red) : Color.secondary.opacity(0.35))
                            .frame(width: 7, height: 7)
                        Text(
                            engine.isFinalizingRecording
                                ? "FINALIZING"
                                : (engine.isRecording ? (engine.isRecordingPaused ? "PAUSED" : "REC") : "READY")
                        )
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(engine.isRecording ? (engine.isRecordingPaused ? .orange : .red) : .secondary)
                    }

                    Spacer()

                    RecordingTelemetryStatsView(store: engine.telemetryStore)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))

                // Recent Takes Review & Recovery List (NEW-04)
                if !engine.recentRecordings.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Recent Takes")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(engine.recentRecordings.prefix(3)) { take in
                            HStack(spacing: 6) {
                                Image(systemName: take.isPlayable ? (take.isRecoveredCandidate ? "clock.arrow.circlepath" : "checkmark.circle.fill") : "exclamationmark.triangle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(take.isPlayable ? (take.isRecoveredCandidate ? .orange : .green) : .red)
                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 4) {
                                        Text(take.url.lastPathComponent)
                                            .font(.caption2.weight(.medium))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        if take.isRecoveredCandidate && take.isPlayable {
                                            Text("Unverified")
                                                .font(.system(size: 8.5, weight: .semibold))
                                                .foregroundStyle(.orange)
                                                .padding(.horizontal, 4)
                                                .padding(.vertical, 1)
                                                .background(Color.orange.opacity(0.14), in: Capsule())
                                        }
                                    }
                                    Text(
                                        take.isPlayable
                                            ? "\(take.isRecoveredCandidate ? "Playable · " : "")\(formatDuration(take.durationSeconds)) · \(take.hasAudio ? "A+V" : "Video only") · \(formatByteSize(take.fileSizeBytes))"
                                            : (take.errorMessage ?? "Unverified file")
                                    )
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 4)
                                if take.isRecoveredCandidate && take.isPlayable {
                                    Button {
                                        guard !exportingTakeURLs.contains(take.url) else { return }
                                        exportingTakeURLs.insert(take.url)
                                        let sourceURL = take.url
                                        Task.detached(priority: .userInitiated) {
                                            let copyURL = VideoRecorder.nextAvailableVerifiedCopyURL(for: sourceURL)
                                            let ok = await VideoRecorder.exportVerifiedCopy(from: sourceURL, to: copyURL)
                                            await MainActor.run {
                                                exportingTakeURLs.remove(sourceURL)
                                                if ok {
                                                    engine.notify("Saved verified copy: \(copyURL.lastPathComponent)")
                                                    NSWorkspace.shared.activateFileViewerSelecting([copyURL])
                                                    Task { await engine.refreshRecentRecordings() }
                                                } else {
                                                    engine.notify("Could not save verified copy of \(sourceURL.lastPathComponent) — existing files left untouched.")
                                                }
                                            }
                                        }
                                    } label: {
                                        Image(systemName: exportingTakeURLs.contains(take.url) ? "hourglass" : "doc.on.doc")
                                            .font(.caption2)
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(exportingTakeURLs.contains(take.url))
                                    .help("Save a cleanly remuxed copy under a unique filename (keeps original and prior copies untouched)")
                                }
                                Button {
                                    NSWorkspace.shared.activateFileViewerSelecting([take.url])
                                } label: {
                                    Image(systemName: "folder")
                                        .font(.caption2)
                                }
                                .buttonStyle(.borderless)
                                .help("Reveal in Finder")
                            }
                        }
                    }
                }
            }
        }
    }

    private var rtmpStreamingCard: some View {
        InspectorCard(
            title: "Multi-RTMP Live Streaming",
            systemImage: "dot.radiowaves.left.and.right",
            headerAccessory: {
                Menu {
                    ForEach(StreamPlatformPreset.allCases) { preset in
                        Button(preset.rawValue) {
                            addRTMPDestination(platform: preset)
                        }
                    }
                } label: {
                    Label("Add Destination", systemImage: "plus")
                        .font(.caption.weight(.semibold))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(engine.isStreaming)
            }
        ) {
            VStack(spacing: 10) {
                if RTMPMultiStreamer.locateFFmpeg() == nil {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Text("FFmpeg not found. Install via Homebrew (brew install ffmpeg) to enable RTMP streaming.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
                }

                if engine.isStreaming {
                    HStack(spacing: 6) {
                        RTMPLiveAudioPillView(store: engine.telemetryStore)
                        Spacer()
                        Text("Shared H.264: \(engine.rtmpStreamer.effectiveSharedVideoBitrateKbps) kbps")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                if engine.project.rtmpDestinations.isEmpty {
                    Text("Add one or more RTMP servers (YouTube, Twitch, Kick, LinkedIn, or custom) to stream with isolated per-destination reconnect.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ForEach(engine.project.rtmpDestinations) { dest in
                        rtmpDestinationRow(for: dest)
                    }
                }

                let enabledCount = engine.project.rtmpDestinations.filter { $0.enabled && !$0.serverURL.trimmingCharacters(in: .whitespaces).isEmpty }.count

                Button {
                    engine.toggleStreaming()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: engine.isStreaming ? "stop.circle.fill" : "antenna.radiowaves.left.and.right")
                        RTMPGoLiveLabelView(
                            store: engine.telemetryStore,
                            isStreaming: engine.isStreaming,
                            enabledCount: enabledCount
                        )
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .tint(engine.isStreaming ? .red : .accentColor)
                .disabled(!engine.isStreaming && enabledCount == 0)
            }
        }
    }

    private func rtmpDestinationRow(for dest: RTMPDestination) -> some View {
        let binding = rtmpDestinationBinding(for: dest.id, fallback: dest)
        let isKeyRevealed = revealedKeyIDs.contains(dest.id)

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Toggle("", isOn: binding.enabled)
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .disabled(engine.isStreaming)

                TextField("Destination Name", text: binding.name)
                    .textFieldStyle(.plain)
                    .font(.subheadline.weight(.semibold))
                    .disabled(engine.isStreaming)

                Spacer()

                Picker(
                    "Platform",
                    selection: Binding<StreamPlatformPreset>(
                        get: { binding.wrappedValue.platform },
                        set: { newPlatform in
                            var updated = binding.wrappedValue
                            let prevDefault = updated.platform.defaultIngestURL
                            updated.platform = newPlatform
                            if updated.serverURL.isEmpty || updated.serverURL == prevDefault {
                                updated.serverURL = newPlatform.defaultIngestURL
                            }
                            binding.wrappedValue = updated
                        }
                    )
                ) {
                    ForEach(StreamPlatformPreset.allCases) { p in
                        Text(p.rawValue).tag(p)
                    }
                }
                .labelsHidden()
                .controlSize(.mini)
                .frame(maxWidth: 120)
                .disabled(engine.isStreaming)

                Button(role: .destructive) {
                    engine.removeRTMPDestination(dest.id)
                } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .disabled(engine.isStreaming)
            }

            VStack(alignment: .leading, spacing: 4) {
                TextField("Ingest Server URL (rtmp://...)", text: binding.serverURL)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .font(.caption.monospaced())
                    .disabled(engine.isStreaming)

                HStack(spacing: 4) {
                    Group {
                        if isKeyRevealed {
                            TextField("Stream Key", text: binding.streamKey)
                        } else {
                            SecureField("Stream Key", text: binding.streamKey)
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .font(.caption.monospaced())
                    .disabled(engine.isStreaming)

                    Button {
                        if isKeyRevealed {
                            revealedKeyIDs.remove(dest.id)
                        } else {
                            revealedKeyIDs.insert(dest.id)
                        }
                    } label: {
                        Image(systemName: isKeyRevealed ? "eye.slash" : "eye")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help(isKeyRevealed ? "Hide stream key" : "Reveal stream key")
                }
            }

            // Bitrate Slider
            HStack(spacing: 8) {
                Text("Bitrate")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Slider(
                    value: Binding<Double>(
                        get: { Double(binding.wrappedValue.videoBitrateKbps) },
                        set: {
                            var updated = binding.wrappedValue
                            updated.videoBitrateKbps = Int($0.rounded())
                            binding.wrappedValue = updated
                        }
                    ),
                    in: 1500...25000,
                    step: 500
                )
                .controlSize(.small)
                .disabled(engine.isStreaming)
                Text("\(dest.videoBitrateKbps) kbps")
                    .font(.caption2.monospacedDigit())
                    .frame(width: 66, alignment: .trailing)
            }

            // Live Status Row with per-destination phase + Restart action (FIX-05)
            RTMPDestinationLiveStatusView(
                store: engine.telemetryStore,
                destinationID: dest.id,
                isStreaming: engine.isStreaming,
                onRestart: {
                    engine.restartRTMPDestination(dest.id)
                }
            )
        }
        .padding(9)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(
                            (engine.isStreaming && dest.enabled) ? Color.green.opacity(0.5) : Color.primary.opacity(0.08),
                            lineWidth: 1
                        )
                )
        )
    }

    private var virtualCameraCard: some View {
        InspectorCard(title: "macOS Virtual Camera (CoreMediaIO)", systemImage: "web.camera.fill") {
            VStack(alignment: .leading, spacing: 9) {
                Toggle(
                    "Virtual Camera Frame Bridge",
                    isOn: Binding(
                        get: { engine.project.virtualCameraEnabled },
                        set: { newVal in
                            if newVal != engine.project.virtualCameraEnabled {
                                engine.toggleVirtualCameraBridge()
                            }
                        }
                    )
                )
                .font(.caption.weight(.semibold))

                // Non-blocking Camera Extension update banner (never auto-submits during a call)
                if engine.hasCameraExtensionUpdateAvailable {
                    let extVer = engine.virtualCamera.embeddedExtensionShortVersion ?? "new"
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Camera extension v\(extVer) update available")
                                .font(.caption.weight(.bold))
                            Text("Install when you're not in a call to apply the latest camera extension fixes.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        Button("Update") {
                            engine.installVirtualCameraExtension()
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                    }
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.orange.opacity(0.12))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(Color.orange.opacity(0.35), lineWidth: 1)
                            )
                    )
                }

                // State Badge (isolated telemetry observer)
                VirtualCameraLiveBadgeView(store: engine.telemetryStore)

                if !engine.virtualCamStatusMessage.isEmpty {
                    Text(engine.virtualCamStatusMessage)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    Button("Install / Update") {
                        engine.installVirtualCameraExtension()
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)

                    Button("Check Setup") {
                        Task { await engine.runSetupCheck() }
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .disabled(engine.isRunningSetupCheck)

                    Button("Deactivate") {
                        engine.uninstallVirtualCameraExtension()
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                }

                // 1-Click Direct Jump to macOS Camera Extensions Settings
                Button {
                    VirtualCameraController.openCameraExtensionsSettings()
                } label: {
                    Label("Open macOS Camera Extensions Settings…", systemImage: "gearshape.fill")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .help("Opens System Settings → General → Login Items & Extensions → Camera Extensions")

                VirtualCameraSetupHintView(store: engine.telemetryStore)

                if !engine.virtualCamera.isExtensionBundled {
                    Text("Unsigned dev build: open Extension/project.yml in Xcode with your Apple Developer Team ID to embed and sign the Camera Extension.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var ndiOutputCard: some View {
        let runtimeAvailable = NDIOutputBroadcaster.isRuntimeAvailable
        let isNDILive = runtimeAvailable && engine.project.ndiOutputEnabled && engine.ndiBroadcaster.isSending
        let badgeColor: Color = isNDILive ? .green : (runtimeAvailable ? .secondary : .orange)

        return InspectorCard(title: "NewTek NDI® Network Output", systemImage: "antenna.radiowaves.left.and.right") {
            VStack(alignment: .leading, spacing: 9) {
                Toggle(
                    "Broadcast Program via NDI®",
                    isOn: Binding(
                        get: { engine.project.ndiOutputEnabled },
                        set: { newVal in
                            if newVal != engine.project.ndiOutputEnabled {
                                engine.toggleNDIOutput()
                            }
                        }
                    )
                )
                .font(.caption.weight(.semibold))

                VStack(alignment: .leading, spacing: 4) {
                    Text("NDI Stream Name")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("FocalBay", text: $engine.project.ndiOutputName)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .font(.caption)
                        .onSubmit {
                            if engine.project.ndiOutputEnabled {
                                engine.ndiBroadcaster.start(
                                    name: engine.project.ndiOutputName,
                                    fps: engine.project.frameRate.rawValue
                                )
                                engine.telemetry.ndiStatusText = engine.ndiBroadcaster.statusText
                            }
                        }
                }

                NDIStatusLiveBadgeView(store: engine.telemetryStore, badgeColor: badgeColor)

                if !runtimeAvailable {
                    Text("Install the free NewTek NDI® Tools Runtime for macOS (libndi.dylib) to broadcast live NDI video to OBS, vMix, TriCaster, and Studio Monitor.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var lanBroadcastCard: some View {
        InspectorCard(title: "Local / LAN Video Feed (Token Protected)", systemImage: "network") {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Toggle(
                        "Enable Local HTTP Video Feed",
                        isOn: Binding(
                            get: { engine.project.lanBroadcastEnabled },
                            set: { newVal in
                                if newVal != engine.project.lanBroadcastEnabled {
                                    engine.toggleLANBroadcast()
                                }
                            }
                        )
                    )
                    .font(.caption.weight(.semibold))
                }

                Toggle(
                    "Allow Other Devices on Local Wi-Fi / LAN",
                    isOn: Binding(
                        get: { engine.project.lanBroadcastAllowRemoteNetwork },
                        set: { newVal in
                            engine.project.lanBroadcastAllowRemoteNetwork = newVal
                            if engine.project.lanBroadcastEnabled {
                                let persistedToken = KeychainSecretStore.loadOrCreateLANBroadcastToken()
                                engine.lanBroadcaster.start(
                                    port: engine.project.lanBroadcastPort,
                                    allowRemoteNetwork: newVal,
                                    accessToken: persistedToken
                                )
                                engine.telemetry.lanStreamURL = engine.lanBroadcaster.broadcastURL
                            }
                        }
                    )
                )
                .font(.caption2)
                .help("Off by default (127.0.0.1 loopback only). Turn on only on trusted private networks.")

                HStack(spacing: 8) {
                    Text("TCP Port")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(
                        "8900",
                        value: Binding<Int>(
                            get: { Int(engine.project.lanBroadcastPort) },
                            set: { newPort in
                                let clamped = UInt16(max(1024, min(65535, newPort)))
                                engine.project.lanBroadcastPort = clamped
                                if engine.project.lanBroadcastEnabled {
                                    let persistedToken = KeychainSecretStore.loadOrCreateLANBroadcastToken()
                                    engine.lanBroadcaster.start(
                                        port: clamped,
                                        allowRemoteNetwork: engine.project.lanBroadcastAllowRemoteNetwork,
                                        accessToken: persistedToken
                                    )
                                    engine.telemetry.lanStreamURL = engine.lanBroadcaster.broadcastURL
                                }
                            }
                        ),
                        format: .number.grouping(.never)
                    )
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 78)

                    Spacer()

                    LANViewerCountLiveBadge(store: engine.telemetryStore)
                }

                if engine.project.lanBroadcastEnabled {
                    HStack(spacing: 6) {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(engine.lanBroadcaster.accessToken, forType: .string)
                            engine.notify("Copied Access Token (paste into Browser Extension)")
                        } label: {
                            Label("Copy Access Token", systemImage: "key.fill")
                                .font(.caption2.weight(.semibold))
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)

                        Button {
                            _ = engine.rotateLANBroadcastToken()
                            engine.telemetry.lanStreamURL = engine.lanBroadcaster.broadcastURL
                            engine.notify("Rotated Local/LAN Access Token")
                        } label: {
                            Label("Rotate", systemImage: "arrow.clockwise")
                                .font(.caption2)
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                    }
                } else {
                    Text("Off by default for privacy. When enabled, binds to 127.0.0.1 only and requires a random per-session token.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                LANBroadcastLiveDetailsView(
                    store: engine.telemetryStore,
                    fallbackURL: engine.lanBroadcaster.broadcastURL,
                    onCopy: { url in
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(url, forType: .string)
                        engine.notify("Copied authenticated stream URL")
                    }
                )

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("Discovered LAN Feeds (\(engine.discoveredLANStreams.count))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    if engine.discoveredLANStreams.isEmpty {
                        Text("Scanning local network via Bonjour (_prismcam._tcp)...")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    } else {
                        ForEach(engine.discoveredLANStreams) { stream in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(stream.name)
                                        .font(.caption.weight(.semibold))
                                        .lineLimit(1)
                                    Text(stream.streamURL)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                                Button("+ Add Feed") {
                                    var src = engine.addSource(kind: .lanStream, name: stream.name)
                                    src.streamURL = stream.streamURL
                                    engine.updateSource(src)
                                    engine.notify("Added LAN feed: \(stream.name)")
                                }
                                .controlSize(.small)
                                .buttonStyle(.bordered)
                            }
                            .padding(7)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
            }
        }
    }

    // MARK: - Bindings & Helpers

    private func audioChannelBinding(for id: UUID, fallback: AudioChannelConfig) -> Binding<AudioChannelConfig> {
        Binding(
            get: {
                engine.project.audioChannels.first(where: { $0.id == id }) ?? fallback
            },
            set: { updated in
                if let idx = engine.project.audioChannels.firstIndex(where: { $0.id == id }) {
                    engine.project.audioChannels[idx] = updated
                    engine.syncAudioChannels()
                }
            }
        )
    }

    private func rtmpDestinationBinding(for id: UUID, fallback: RTMPDestination) -> Binding<RTMPDestination> {
        Binding(
            get: {
                engine.project.rtmpDestinations.first(where: { $0.id == id }) ?? fallback
            },
            set: { updated in
                if let idx = engine.project.rtmpDestinations.firstIndex(where: { $0.id == id }) {
                    engine.project.rtmpDestinations[idx] = updated
                }
            }
        )
    }

    private func addAudioChannel(kind: AudioChannelKind) {
        let count = engine.project.audioChannels.filter { $0.kind == kind }.count + 1
        let defaultName: String
        switch kind {
        case .microphone: defaultName = count == 1 ? "Microphone" : "Microphone \(count)"
        case .systemAudio: defaultName = count == 1 ? "Desktop Audio" : "Desktop Audio \(count)"
        case .mediaAudio: defaultName = count == 1 ? "Media Audio" : "Media Audio \(count)"
        case .soundboard: defaultName = "Soundboard"
        }
        let channel = AudioChannelConfig(
            name: defaultName,
            kind: kind,
            deviceUniqueID: kind == .microphone ? engine.microphones.first?.uniqueID : nil
        )
        engine.project.audioChannels.append(channel)
        engine.syncAudioChannels()
    }

    private func deleteAudioChannel(id: UUID) {
        engine.project.audioChannels.removeAll { $0.id == id }
        engine.syncAudioChannels()
    }

    private func addSoundboardPad() {
        let palette: [RGBA] = [.accent, .amber, .green, .red, .blue]
        let idx = engine.project.soundboardPads.count
        let freqs: [Double] = [440.0, 587.33, 783.99, 987.77, 1174.66]
        let pad = SoundboardPad(
            label: "Pad \(idx + 1)",
            color: palette[idx % palette.count],
            builtInToneFreq: freqs[idx % freqs.count]
        )
        engine.project.soundboardPads.append(pad)
    }

    private func pickAudioFile(for padID: UUID) {
        let panel = NSOpenPanel()
        panel.title = "Select Soundboard Audio File"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audio]
        if panel.runModal() == .OK, let url = panel.url,
           let idx = engine.project.soundboardPads.firstIndex(where: { $0.id == padID }) {
            engine.project.soundboardPads[idx].filePath = url.path
            if engine.project.soundboardPads[idx].label.hasPrefix("Pad ") {
                engine.project.soundboardPads[idx].label = url.deletingPathExtension().lastPathComponent
            }
            engine.notify("Assigned \(url.lastPathComponent) to \(engine.project.soundboardPads[idx].label)")
        }
    }

    private func clearAudioFile(for padID: UUID) {
        if let idx = engine.project.soundboardPads.firstIndex(where: { $0.id == padID }) {
            engine.project.soundboardPads[idx].filePath = nil
        }
    }

    private func addRTMPDestination(platform: StreamPlatformPreset) {
        let count = engine.project.rtmpDestinations.filter { $0.platform == platform }.count + 1
        let name = count == 1 ? platform.rawValue : "\(platform.rawValue) \(count)"
        let dest = RTMPDestination(name: name, platform: platform)
        engine.project.rtmpDestinations.append(dest)
    }

    private func browseRecordingFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose Recording Output Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        let expanded = (engine.project.recording.outputDirectory as NSString).expandingTildeInPath
        panel.directoryURL = URL(fileURLWithPath: expanded, isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url {
            engine.project.recording.outputDirectory = url.path
        }
    }

    private func revealRecordingFolder() {
        let expanded = (engine.project.recording.outputDirectory as NSString).expandingTildeInPath
        let dirURL = URL(fileURLWithPath: expanded, isDirectory: true)
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dirURL)
    }

    private func iconName(for kind: AudioChannelKind) -> String {
        switch kind {
        case .microphone: return "mic.fill"
        case .systemAudio: return "speaker.wave.2.fill"
        case .mediaAudio: return "film.fill"
        case .soundboard: return "music.note.list"
        }
    }

    private func formatPan(_ pan: Double) -> String {
        if abs(pan) < 0.04 { return "Center" }
        let pct = Int((abs(pan) * 100).rounded())
        return pan < 0 ? "L \(pct)%" : "R \(pct)%"
    }

    private func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }

    private func formatByteSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    private func abbreviatePath(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    private func virtualCamStateColor(_ state: VirtualCameraState) -> Color {
        switch state {
        case .active: return .green
        case .bridgeReady: return .blue
        case .activating, .needsApproval: return .orange
        case .error: return .red
        case .inactive: return .secondary
        }
    }
}

// MARK: - Private Reusable Components

private struct InspectorCard<HeaderAccessory: View, Content: View>: View {
    let title: String
    let systemImage: String
    let headerAccessory: () -> HeaderAccessory
    let content: () -> Content

    init(
        title: String,
        systemImage: String,
        @ViewBuilder headerAccessory: @escaping () -> HeaderAccessory = { EmptyView() },
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.systemImage = systemImage
        self.headerAccessory = headerAccessory
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tint)
                Text(title)
                    .font(.caption.weight(.bold))
                    .textCase(.uppercase)
                    .foregroundStyle(.secondary)
                Spacer()
                headerAccessory()
            }
            content()
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.primary.opacity(0.09), lineWidth: 1)
                )
        )
    }
}

private struct LabeledSliderRow: View {
    let label: String
    let valueText: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(valueText)
                    .font(.caption2.monospacedDigit().weight(.medium))
            }
            Slider(value: $value, in: range, step: step)
                .controlSize(.small)
        }
    }
}

private struct VUMeterBar: View {
    let meter: AudioLevelMeter
    let isMuted: Bool
    let barHeight: CGFloat

    var body: some View {
        let level = isMuted ? 0.0 : Double(min(max(meter.normalized, 0), 1))
        let dbText: String = {
            if isMuted || meter.peakDB <= -59.5 {
                return "-∞ dB"
            }
            return String(format: "%.1f dB", meter.peakDB)
        }()

        HStack(spacing: 8) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: barHeight * 0.45)
                        .fill(Color.black.opacity(0.32))

                    RoundedRectangle(cornerRadius: barHeight * 0.45)
                        .fill(
                            LinearGradient(
                                colors: [.green, .green, .yellow, .orange, .red],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(0, geo.size.width * level))
                        .animation(.linear(duration: 0.08), value: level)
                }
            }
            .frame(height: barHeight)

            Text(dbText)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(meter.peakDB > -3.0 && !isMuted ? .red : .secondary)
                .frame(width: 48, alignment: .trailing)
        }
    }
}

// MARK: - Isolated High-Frequency Meter & Telemetry Leaf Views

private struct MasterVUMeterLiveView: View {
    @ObservedObject var store: StudioAudioMeterStore
    let isMuted: Bool

    var body: some View {
        VUMeterBar(meter: store.masterAudioMeter, isMuted: isMuted, barHeight: 10)
    }
}

private struct ChannelVUMeterLiveView: View {
    @ObservedObject var store: StudioAudioMeterStore
    let channelID: UUID
    let isMuted: Bool

    var body: some View {
        let meter = store.audioMeters[channelID] ?? AudioLevelMeter(channelID: channelID)
        VUMeterBar(meter: meter, isMuted: isMuted, barHeight: 7)
    }
}

private struct RecordingTelemetryStatsView: View {
    @ObservedObject var store: StudioTelemetryStore

    var body: some View {
        let secs = max(0, Int(store.telemetry.recordingDurationSeconds))
        let h = secs / 3600
        let m = (secs % 3600) / 60
        let s = secs % 60
        let durText = h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
        let bytes = store.telemetry.recordingFileSizeBytes
        let sizeText = ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)

        HStack(spacing: 6) {
            Text(durText)
                .font(.caption.monospacedDigit().weight(.semibold))
            Text("·")
                .foregroundStyle(.secondary)
            Text(sizeText)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

private struct RTMPLiveAudioPillView: View {
    @ObservedObject var store: StudioTelemetryStore

    var body: some View {
        let live = store.telemetry.rtmpLiveAudioActive
        HStack(spacing: 5) {
            Circle()
                .fill(live ? Color.green : Color.green.opacity(0.7))
                .frame(width: 6, height: 6)
            Image(systemName: "waveform")
                .font(.caption2.weight(.semibold))
            Text(live ? "Live Mixed Audio" : "48 kHz Live Audio Ready")
                .font(.caption2.weight(.semibold))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            Capsule()
                .fill(Color.green.opacity(live ? 0.22 : 0.12))
                .overlay(
                    Capsule()
                        .stroke(Color.green.opacity(live ? 0.65 : 0.35), lineWidth: 0.75)
                )
        )
        .foregroundStyle(.green)
    }
}

private struct RTMPGoLiveLabelView: View {
    @ObservedObject var store: StudioTelemetryStore
    let isStreaming: Bool
    let enabledCount: Int

    var body: some View {
        let total = max(store.telemetry.enabledStreamCount, enabledCount)
        Text(
            isStreaming
                ? "Stop Streaming (\(store.telemetry.activeStreamCount)/\(total) Sending)"
                : "Go Live\(enabledCount > 0 ? " (\(enabledCount))" : "")"
        )
        .font(.caption.weight(.semibold))
    }
}

private struct RTMPDestinationLiveStatusView: View {
    @ObservedObject var store: StudioTelemetryStore
    let destinationID: UUID
    let isStreaming: Bool
    let onRestart: () -> Void

    private func phaseColor(_ phase: StreamDestinationPhase) -> Color {
        switch phase {
        case .sending: return .green
        case .connecting, .retrying: return .orange
        case .failed: return .red
        case .idle: return .secondary
        }
    }

    private func phaseText(_ status: StreamDestinationStatus) -> String {
        switch status.phase {
        case .sending: return "SENDING"
        case .connecting: return "CONNECTING"
        case .retrying:
            if let wait = status.nextRetrySeconds, wait > 0 {
                return "RETRYING \(status.reconnectAttempt)/\(status.maxReconnectAttempts) · \(wait)s"
            }
            return "RETRYING \(status.reconnectAttempt)/\(status.maxReconnectAttempts)"
        case .failed: return "FAILED"
        case .idle: return "IDLE"
        }
    }

    var body: some View {
        if let status = store.streamStatuses[destinationID] {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(phaseColor(status.phase))
                        .frame(width: 7, height: 7)
                    Text(phaseText(status))
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(phaseColor(status.phase))
                    if status.bitrateKbps > 0 {
                        Text(String(format: "%.0f kbps", status.bitrateKbps))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if status.uptimeSeconds > 0 {
                        let secs = max(0, Int(status.uptimeSeconds))
                        let h = secs / 3600
                        let m = (secs % 3600) / 60
                        let s = secs % 60
                        Text(h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if isStreaming && (status.phase == .failed || status.phase == .retrying) {
                        Button("Restart") {
                            onRestart()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
                if status.droppedAudioFrames > 0 {
                    Text("Audio ring dropped \(status.droppedAudioFrames) frames")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.orange)
                }
                if let err = status.lastError, !err.isEmpty {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
            }
        }
    }
}

private struct VirtualCameraLiveBadgeView: View {
    @ObservedObject var store: StudioTelemetryStore

    private var color: Color {
        switch store.telemetry.virtualCameraViewerStatus {
        case .inUse: return .green
        case .ready, .viewerStatusUnknown: return .blue
        case .stalled: return .orange
        case .disconnected: return .red
        case .off: return .secondary
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(store.telemetry.virtualCameraViewerStatus.shortLabel)
                .font(.caption.weight(.semibold))
                .foregroundStyle(color)
            if store.telemetry.virtualCameraNegotiatedWidth > 0 && store.telemetry.virtualCameraNegotiatedHeight > 0 {
                Text("· \(store.telemetry.virtualCameraNegotiatedWidth)×\(store.telemetry.virtualCameraNegotiatedHeight)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(color.opacity(0.12)))
    }
}

private struct VirtualCameraSetupHintView: View {
    @ObservedObject var store: StudioTelemetryStore

    var body: some View {
        if store.telemetry.virtualCameraState != .active {
            VStack(alignment: .leading, spacing: 3) {
                Text("Quick 2-Step Setup:")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("1. Click Activate above → Open Camera Extensions Settings.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Text("2. Scroll to Extensions → click (i) next to Camera Extensions → switch FocalBay Virtual Camera ON, then restart Zoom or your browser.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct NDIStatusLiveBadgeView: View {
    @ObservedObject var store: StudioTelemetryStore
    let badgeColor: Color

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(badgeColor)
                .frame(width: 8, height: 8)
            Text(store.telemetry.ndiStatusText)
                .font(.caption.weight(.semibold))
                .foregroundStyle(badgeColor)
                .lineLimit(2)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(badgeColor.opacity(0.14)))
    }
}

private struct LANViewerCountLiveBadge: View {
    @ObservedObject var store: StudioTelemetryStore

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "person.2.fill")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text("\(store.telemetry.lanConnectedClientCount) viewer(s)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

private struct LANBroadcastLiveDetailsView: View {
    @ObservedObject var store: StudioTelemetryStore
    let fallbackURL: String?
    let onCopy: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let lanErr = store.telemetry.lanLastError, !lanErr.isEmpty {
                Text(lanErr)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let url = store.telemetry.lanStreamURL ?? fallbackURL {
                HStack(spacing: 6) {
                    Text(url)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))

                    Button {
                        onCopy(url)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.caption)
                    }
                    .controlSize(.small)
                    .help("Copy LAN stream URL")
                }
            }
        }
    }
}
