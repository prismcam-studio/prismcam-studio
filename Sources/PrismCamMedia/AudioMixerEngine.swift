import Foundation
import AVFoundation
import CoreAudio
import CoreMedia
import Accelerate
import os
import PrismCamCore

// MARK: - Lock-Free-Friendly Stereo Ring Buffer

/// Real-time safe stereo Float32 ring buffer for bridging microphone and external CMSampleBuffer audio
/// into AVAudioSourceNode render blocks without allocating on the audio thread.
private final class StereoAudioRingBuffer {
    private struct Storage {
        var leftStorage: [Float]
        var rightStorage: [Float]
        var readIndex: Int = 0
        var writeIndex: Int = 0
        var availableFrames: Int = 0
    }

    private let capacity: Int
    private let state: OSAllocatedUnfairLock<Storage>

    init(capacityFrames: Int = 48_000) {
        let cap = max(4096, capacityFrames)
        self.capacity = cap
        self.state = OSAllocatedUnfairLock(initialState: Storage(
            leftStorage: [Float](repeating: 0, count: cap),
            rightStorage: [Float](repeating: 0, count: cap)
        ))
    }

    func clear() {
        state.withLock { s in
            s.readIndex = 0
            s.writeIndex = 0
            s.availableFrames = 0
        }
    }

    func write(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        let cap = capacity
        state.withLockUnchecked { s in
            let framesToWrite = min(frameCount, cap)
            let sourceOffset = frameCount - framesToWrite

            // If writing would overflow, advance readIndex to drop oldest samples and keep latency bounded.
            if s.availableFrames + framesToWrite > cap {
                let overflow = (s.availableFrames + framesToWrite) - cap
                s.readIndex = (s.readIndex + overflow) % cap
                s.availableFrames -= overflow
            }

            let startWrite = s.writeIndex
            let firstChunk = min(framesToWrite, cap - startWrite)
            let secondChunk = framesToWrite - firstChunk

            s.leftStorage.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress!.advanced(by: startWrite)
                    .update(from: left.advanced(by: sourceOffset), count: firstChunk)
                if secondChunk > 0 {
                    dst.baseAddress!
                        .update(from: left.advanced(by: sourceOffset + firstChunk), count: secondChunk)
                }
            }
            s.rightStorage.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress!.advanced(by: startWrite)
                    .update(from: right.advanced(by: sourceOffset), count: firstChunk)
                if secondChunk > 0 {
                    dst.baseAddress!
                        .update(from: right.advanced(by: sourceOffset + firstChunk), count: secondChunk)
                }
            }

            s.writeIndex = (s.writeIndex + framesToWrite) % cap
            s.availableFrames += framesToWrite
        }
    }

    func write(buffer: AVAudioPCMBuffer) {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0, let channelData = buffer.floatChannelData else { return }
        let channels = Int(buffer.format.channelCount)
        if channels >= 2 {
            write(left: channelData[0], right: channelData[1], frameCount: frameCount)
        } else if channels == 1 {
            write(left: channelData[0], right: channelData[0], frameCount: frameCount)
        }
    }

    @discardableResult
    func read(into abl: UnsafeMutableAudioBufferListPointer, frameCount: Int) -> Int {
        guard frameCount > 0 else { return 0 }
        let cap = capacity

        let toRead = state.withLockUnchecked { s -> Int in
            let count = min(frameCount, s.availableFrames)
            let currentRead = s.readIndex
            if count > 0 {
                let firstChunk = min(count, cap - currentRead)
                let secondChunk = count - firstChunk

                if abl.count >= 2,
                   let dstL = abl[0].mData?.assumingMemoryBound(to: Float.self),
                   let dstR = abl[1].mData?.assumingMemoryBound(to: Float.self) {
                    s.leftStorage.withUnsafeBufferPointer { src in
                        dstL.update(from: src.baseAddress!.advanced(by: currentRead), count: firstChunk)
                        if secondChunk > 0 {
                            dstL.advanced(by: firstChunk).update(from: src.baseAddress!, count: secondChunk)
                        }
                    }
                    s.rightStorage.withUnsafeBufferPointer { src in
                        dstR.update(from: src.baseAddress!.advanced(by: currentRead), count: firstChunk)
                        if secondChunk > 0 {
                            dstR.advanced(by: firstChunk).update(from: src.baseAddress!, count: secondChunk)
                        }
                    }
                } else if abl.count == 1,
                          let dst = abl[0].mData?.assumingMemoryBound(to: Float.self) {
                    let channels = max(1, Int(abl[0].mNumberChannels))
                    if channels == 1 {
                        s.leftStorage.withUnsafeBufferPointer { srcL in
                            s.rightStorage.withUnsafeBufferPointer { srcR in
                                for i in 0..<count {
                                    let idx = (currentRead + i) % cap
                                    dst[i] = 0.5 * (srcL[idx] + srcR[idx])
                                }
                            }
                        }
                    } else {
                        s.leftStorage.withUnsafeBufferPointer { srcL in
                            s.rightStorage.withUnsafeBufferPointer { srcR in
                                for i in 0..<count {
                                    let idx = (currentRead + i) % cap
                                    dst[i * channels] = srcL[idx]
                                    dst[i * channels + 1] = srcR[idx]
                                }
                            }
                        }
                    }
                }

                s.readIndex = (s.readIndex + count) % cap
                s.availableFrames -= count
            }
            return count
        }

        if toRead < frameCount {
            if abl.count >= 2,
               let dstL = abl[0].mData?.assumingMemoryBound(to: Float.self),
               let dstR = abl[1].mData?.assumingMemoryBound(to: Float.self) {
                let remaining = frameCount - toRead
                memset(dstL.advanced(by: toRead), 0, remaining * MemoryLayout<Float>.size)
                memset(dstR.advanced(by: toRead), 0, remaining * MemoryLayout<Float>.size)
            } else if abl.count == 1,
                      let dst = abl[0].mData?.assumingMemoryBound(to: Float.self) {
                let channels = max(1, Int(abl[0].mNumberChannels))
                memset(dst.advanced(by: toRead * channels), 0, (frameCount - toRead) * channels * MemoryLayout<Float>.size)
            }
        }

        return toRead
    }
}

// MARK: - Audio Mixer Engine

/// Real-time broadcast audio mixer powered by AVAudioEngine with per-channel DSP
/// (gain, pan, mute/solo, noise gate, 3-band Voice Clarity EQ, lip-sync delay),
/// master peak limiting, VU metering, external audio ingestion, and polyphonic soundboard playback.
public final class AudioMixerEngine: @unchecked Sendable {

    /// Fixed identifier used for the master bus meter.
    public static let masterChannelID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    /// Standard internal broadcast processing format (48 kHz stereo Float32 non-interleaved).
    public static let processingSampleRate: Double = 48_000
    public static let processingFormat = AVAudioFormat(
        standardFormatWithSampleRate: 48_000,
        channels: 2
    )!

    // MARK: - Internal Channel Strip

    private final class ChannelStrip {
        let id: UUID
        let kind: AudioChannelKind
        let ringBuffer: StereoAudioRingBuffer
        let sourceNode: AVAudioSourceNode
        let eqNode: AVAudioUnitEQ
        let delayNode: AVAudioUnitDelay
        let programGainMixer: AVAudioMixerNode
        let virtualGainMixer: AVAudioMixerNode
        let monitorGainMixer: AVAudioMixerNode

        private struct DSPState {
            var noiseGateDB: Double = -80.0
            var effectiveGain: Float = 1.0
            var gateEnvelope: Float = 1.0
            var meter: AudioLevelMeter
        }

        // Accessed on real-time render thread via OSAllocatedUnfairLock
        private let dspState: OSAllocatedUnfairLock<DSPState>

        init(config: AudioChannelConfig, format: AVAudioFormat) {
            self.id = config.id
            self.kind = config.kind
            self.ringBuffer = StereoAudioRingBuffer(capacityFrames: 48_000)
            self.eqNode = AudioMixerEngine.makeVoiceClarityEQ()
            self.delayNode = AVAudioUnitDelay()
            self.programGainMixer = AVAudioMixerNode()
            self.virtualGainMixer = AVAudioMixerNode()
            self.monitorGainMixer = AVAudioMixerNode()
            self.dspState = OSAllocatedUnfairLock(initialState: DSPState(meter: AudioLevelMeter(channelID: config.id)))

            self.delayNode.feedback = 0
            self.delayNode.lowPassCutoff = 22_000
            self.delayNode.wetDryMix = 0
            self.delayNode.bypass = true

            // Weakly capture self in render closure so ChannelStrip never creates a retain cycle.
            final class WeakStripBox {
                weak var strip: ChannelStrip?
            }
            let weakBox = WeakStripBox()
            let ring = self.ringBuffer
            self.sourceNode = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
                let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
                let count = Int(frameCount)
                let readCount = ring.read(into: abl, frameCount: count)
                weakBox.strip?.processRenderBlock(abl: abl, frameCount: count, hadSignal: readCount > 0)
                return noErr
            }
            weakBox.strip = self
        }

        func updateDSPParameters(noiseGateDB: Double, effectiveGain: Float) {
            dspState.withLock { s in
                s.noiseGateDB = noiseGateDB
                s.effectiveGain = effectiveGain
            }
        }

        func currentMeter() -> AudioLevelMeter {
            dspState.withLock { $0.meter }
        }

        func updateMeterFromExternal(_ newMeter: AudioLevelMeter) {
            dspState.withLock { s in
                s.meter = AudioMixerEngine.smoothMeter(previous: s.meter, incoming: newMeter)
            }
        }

        private func processRenderBlock(
            abl: UnsafeMutableAudioBufferListPointer,
            frameCount: Int,
            hadSignal: Bool
        ) {
            let (gateThreshold, gain, initialEnv) = dspState.withLock {
                ($0.noiseGateDB, $0.effectiveGain, $0.gateEnvelope)
            }
            var env = initialEnv

            guard frameCount > 0, abl.count >= 2,
                  let left = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
                return
            }

            if !hadSignal {
                let silent = AudioLevelMeter(channelID: id, peakDB: -60, rmsDB: -60, normalized: 0)
                dspState.withLock { s in
                    s.meter = AudioMixerEngine.smoothMeter(previous: s.meter, incoming: silent)
                }
                return
            }

            // Compute pre-gate RMS to drive smooth noise gate envelope
            var sumSqL: Float = 0
            var sumSqR: Float = 0
            vDSP_svesq(left, 1, &sumSqL, vDSP_Length(frameCount))
            vDSP_svesq(right, 1, &sumSqR, vDSP_Length(frameCount))
            let preRMS = sqrt((sumSqL + sumSqR) / Float(max(1, frameCount * 2)))
            let preDB: Double = preRMS > 1e-7 ? Double(20.0 * log10f(preRMS)) : -120.0

            if gateThreshold > -79.5 {
                let target: Float = preDB >= gateThreshold ? 1.0 : 0.0
                let coeff: Float = target > env ? 0.45 : 0.12
                env = env + (target - env) * coeff
                if env < 0.001 && target == 0 { env = 0 }
                if env < 0.999 {
                    var envScalar = env
                    vDSP_vsmul(left, 1, &envScalar, left, 1, vDSP_Length(frameCount))
                    vDSP_vsmul(right, 1, &envScalar, right, 1, vDSP_Length(frameCount))
                }
            } else {
                env = 1.0
            }

            // Measure post-gate, scaled by effective gain so UI VU meters respond to fader/mute/solo
            var peakL: Float = 0
            var peakR: Float = 0
            vDSP_maxmgv(left, 1, &peakL, vDSP_Length(frameCount))
            vDSP_maxmgv(right, 1, &peakR, vDSP_Length(frameCount))

            var postSumSqL: Float = 0
            var postSumSqR: Float = 0
            vDSP_svesq(left, 1, &postSumSqL, vDSP_Length(frameCount))
            vDSP_svesq(right, 1, &postSumSqR, vDSP_Length(frameCount))

            let scaledPeak = max(peakL, peakR) * gain
            let scaledRMS = sqrt((postSumSqL + postSumSqR) / Float(max(1, frameCount * 2))) * gain
            let incoming = AudioMixerEngine.meterFromLinear(channelID: id, peak: scaledPeak, rms: scaledRMS)

            let finalEnv = env
            dspState.withLock { s in
                s.gateEnvelope = finalEnv
                s.meter = AudioMixerEngine.smoothMeter(previous: s.meter, incoming: incoming)
            }
        }
    }

    // MARK: - Public Callbacks & Properties

    /// Optional callback delivering the final mixed, peak-limited stereo 48 kHz PCM audio buffer
    /// for recording (`VideoRecorder`) or live streaming.
    public var onMixedAudioBuffer: ((AVAudioPCMBuffer, AVAudioTime) -> Void)? {
        get { stateLock.withLock { _onMixedAudioBuffer } }
        set { stateLock.withLock { _onMixedAudioBuffer = newValue } }
    }

    /// Real-time Peak/RMS meter for the master program output bus.
    public var masterMeter: AudioLevelMeter {
        stateLock.withLock { _masterMeter }
    }

    /// Whether the underlying AVAudioEngine is currently running.
    public var isRunning: Bool {
        stateLock.withLock { _isRunning }
    }

    /// Whether master output is currently muted.
    public var isMasterMuted: Bool {
        stateLock.withLock { _isMasterMuted }
    }

    /// Current master output volume (0.0 ... 2.0).
    public var masterVolume: Double {
        stateLock.withLock { _masterVolume }
    }

    /// Last non-fatal audio engine warning/error message (e.g., headless audio environment).
    public var lastError: String? {
        stateLock.withLock { _lastError }
    }

    /// Currently configured CoreAudio output device UID for virtual audio bus routing
    /// (e.g., BlackHole, Loopback, or any macOS audio output driver).
    public private(set) var virtualOutputDeviceUID: String? {
        get { stateLock.withLock { _virtualOutputDeviceUID } }
        set { stateLock.withLock { _virtualOutputDeviceUID = newValue } }
    }

    /// Whether PrismCam's mixed audio bus is actively routed into the configured virtual audio output device.
    public private(set) var isVirtualAudioRoutingEnabled: Bool {
        get { stateLock.withLock { _isVirtualAudioRoutingEnabled } }
        set { stateLock.withLock { _isVirtualAudioRoutingEnabled = newValue } }
    }

    /// When enabled (default), system/desktop audio is excluded from the Virtual Audio output bus
    /// (preventing call-participant echo in Zoom/Meet) while still remaining in local Recording and RTMP (`FIX-09`).
    public var isVirtualAudioMixMinusEnabled: Bool {
        stateLock.withLock { _virtualAudioMixMinusEnabled }
    }

    /// Explicit single active microphone device UID (`nil` = macOS system default microphone) (`FIX-09`).
    public var selectedMicrophoneDeviceUniqueID: String? {
        stateLock.withLock { _selectedMicDeviceUniqueID }
    }

    /// Pure Mix-Minus routing policy (`FIX-09`): determines whether `channel` feeds the virtual audio output bus.
    public static func shouldRouteChannelToVirtualOutput(
        _ channel: AudioChannelConfig,
        mixMinusEnabled: Bool
    ) -> Bool {
        if channel.excludeFromVirtualOutput { return false }
        if mixMinusEnabled && channel.kind == .systemAudio { return false }
        return true
    }

    public var isSoundboardPlaying: Bool {
        stateLock.withLock { CFAbsoluteTimeGetCurrent() < _soundboardActiveUntil }
    }

    // MARK: - Private State

    private let engine = AVAudioEngine()
    private let programBusMixer = AVAudioMixerNode()
    private let programTapMixer = AVAudioMixerNode()
    private let silentProgramSink = AVAudioMixerNode()
    private let virtualBusMixer = AVAudioMixerNode()
    private let virtualTapMixer = AVAudioMixerNode()
    private let silentVirtualSink = AVAudioMixerNode()
    private let monitorBusMixer = AVAudioMixerNode()

    // Soundboard polyphonic pool
    private let soundboardPlayerCount = 4
    private var soundboardPlayers: [AVAudioPlayerNode] = []
    private var soundboardNextPlayerIndex: Int = 0
    private let soundboardEQ: AVAudioUnitEQ
    private let soundboardDelay = AVAudioUnitDelay()
    private let soundboardProgramMixer = AVAudioMixerNode()
    private let soundboardVirtualMixer = AVAudioMixerNode()
    private let soundboardMonitorMixer = AVAudioMixerNode()

    private let stateLock = NSLock()
    private let graphQueue = DispatchQueue(label: "com.prismcam.audiomixer.graph", qos: .userInitiated)
    private let soundboardQueue = DispatchQueue(label: "com.prismcam.audiomixer.soundboard", qos: .userInitiated)
    private let virtualOutputQueue = DispatchQueue(label: "com.prismcam.audiomixer.virtualoutput", qos: .userInitiated)

    private var channels: [AudioChannelConfig] = []
    private var strips: [UUID: ChannelStrip] = [:]
    private var externalMeters: [UUID: AudioLevelMeter] = [:]
    private var _masterMeter = AudioLevelMeter(channelID: AudioMixerEngine.masterChannelID)
    private var _isRunning = false
    private var _isMasterMuted = false
    private var _masterVolume: Double = 1.0
    private var _lastError: String?
    private var _onMixedAudioBuffer: ((AVAudioPCMBuffer, AVAudioTime) -> Void)?

    // Virtual audio bus output routing state (secondary lightweight AVAudioEngine)
    private var _virtualOutputDeviceUID: String?
    private var _isVirtualAudioRoutingEnabled = false
    private var _virtualAudioMixMinusEnabled = true
    private var _selectedMicDeviceUniqueID: String?
    private var _soundboardActiveUntil: CFAbsoluteTime = 0
    private var virtualOutputEngine: AVAudioEngine?
    private var virtualPlayerNode: AVAudioPlayerNode?
    private var virtualPendingBuffers: Int = 0
    private let maxVirtualPendingBuffers: Int = 8

    private var isGraphConfigured = false
    private var isMicTapInstalled = false
    private var isMasterTapInstalled = false
    private var isVirtualTapInstalled = false
    private var micConverter: AVAudioConverter?
    private var activeMicDeviceUniqueID: String?

    // MARK: - Lifecycle

    public init() {
        self.soundboardEQ = Self.makeVoiceClarityEQ()
        self.soundboardDelay.feedback = 0
        self.soundboardDelay.lowPassCutoff = 22_000
        self.soundboardDelay.wetDryMix = 0
        self.soundboardDelay.bypass = true

        for _ in 0..<soundboardPlayerCount {
            soundboardPlayers.append(AVAudioPlayerNode())
        }
    }

    deinit {
        stop()
    }

    // MARK: - Device Discovery & Permissions

    /// Discovers available macOS audio input devices (built-in and external microphones).
    public static func discoverMicrophones() -> [DiscoveredAudioDevice] {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        return session.devices.map {
            DiscoveredAudioDevice(uniqueID: $0.uniqueID, name: $0.localizedName)
        }
    }

    /// Discovers available macOS CoreAudio output devices (filtering to devices with output channels > 0)
    /// and flags virtual/loopback audio drivers (BlackHole, Loopback, ManyCam, Teams, Zoom, Aggregate, etc.).
    public static func discoverOutputDevices() -> [DiscoveredAudioOutputDevice] {
        var devicesAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddress,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddress,
            0,
            nil,
            &dataSize,
            &deviceIDs
        ) == noErr else {
            return []
        }

        let virtualDriverKeywords = [
            "blackhole",
            "loopback",
            "manycam",
            "teams",
            "zoom",
            "aggregate",
            "soundflower",
            "vb-cable",
            "vbcable",
            "virtual",
            "multi-output",
            "rogue amoeba",
            "existential",
            "prismcam"
        ]

        var discovered: [DiscoveredAudioOutputDevice] = []
        discovered.reserveCapacity(deviceIDs.count)

        for deviceID in deviceIDs {
            guard outputChannelCount(for: deviceID) > 0 else { continue }
            guard let uid = readCoreAudioStringProperty(
                deviceID: deviceID,
                selector: kAudioDevicePropertyDeviceUID
            ), !uid.isEmpty else { continue }

            let name = readCoreAudioStringProperty(
                deviceID: deviceID,
                selector: kAudioObjectPropertyName
            ) ?? uid

            var transportType: UInt32 = 0
            var transportSize = UInt32(MemoryLayout<UInt32>.size)
            var transportAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyTransportType,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let hasTransport = AudioObjectGetPropertyData(
                deviceID,
                &transportAddress,
                0,
                nil,
                &transportSize,
                &transportType
            ) == noErr

            let isVirtualTransport = hasTransport && (
                transportType == kAudioDeviceTransportTypeVirtual ||
                transportType == kAudioDeviceTransportTypeAggregate
            )
            let searchable = "\(name) \(uid)".lowercased()
            let isVirtualByName = virtualDriverKeywords.contains { searchable.contains($0) }

            discovered.append(
                DiscoveredAudioOutputDevice(
                    uid: uid,
                    name: name,
                    coreAudioDeviceID: UInt32(deviceID),
                    isVirtual: isVirtualTransport || isVirtualByName
                )
            )
        }

        return discovered.sorted { lhs, rhs in
            if lhs.isVirtual != rhs.isVirtual {
                return lhs.isVirtual && !rhs.isVirtual
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    /// Configures real-time Virtual Audio Bus Output Routing, forwarding PrismCam's mixed audio bus
    /// (mic + desktop audio + media + soundboard) directly to a secondary lightweight `AVAudioEngine`
    /// bound to the target CoreAudio `AudioDeviceID` (e.g., BlackHole or Loopback).
    /// Safely handles missing or invalid device UIDs without crashing.
    public func configureVirtualAudioOutput(uid: String?, enabled: Bool) {
        virtualOutputQueue.sync {
            self.teardownVirtualOutputOnQueue()

            let trimmedUID = uid?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedUID: String? = (trimmedUID?.isEmpty == false) ? trimmedUID : nil
            self.virtualOutputDeviceUID = normalizedUID

            guard enabled, let targetUID = normalizedUID else {
                self.isVirtualAudioRoutingEnabled = false
                return
            }

            guard let deviceID = Self.coreAudioDeviceID(forUniqueID: targetUID),
                  Self.outputChannelCount(for: deviceID) > 0 else {
                self.isVirtualAudioRoutingEnabled = false
                self.stateLock.withLock {
                    self._lastError = "Virtual audio output device '\(targetUID)' was not found or has no output channels."
                }
                return
            }

            let vEngine = AVAudioEngine()
            let vPlayer = AVAudioPlayerNode()

            guard let outputUnit = vEngine.outputNode.audioUnit else {
                self.isVirtualAudioRoutingEnabled = false
                self.stateLock.withLock {
                    self._lastError = "Virtual audio output AudioUnit is unavailable."
                }
                return
            }

            var targetDeviceID = deviceID
            let bindStatus = AudioUnitSetProperty(
                outputUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &targetDeviceID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            guard bindStatus == noErr else {
                self.isVirtualAudioRoutingEnabled = false
                self.stateLock.withLock {
                    self._lastError = "Failed to route virtual audio output to '\(targetUID)' (OSStatus \(bindStatus))."
                }
                return
            }

            vEngine.attach(vPlayer)
            vEngine.connect(vPlayer, to: vEngine.mainMixerNode, format: Self.processingFormat)

            let hardwareOutputFormat = vEngine.outputNode.outputFormat(forBus: 0)
            guard hardwareOutputFormat.sampleRate > 0 && hardwareOutputFormat.channelCount > 0 else {
                self.isVirtualAudioRoutingEnabled = false
                self.stateLock.withLock {
                    self._lastError = "Virtual audio output device '\(targetUID)' reported an invalid output format."
                }
                return
            }

            vEngine.connect(vEngine.mainMixerNode, to: vEngine.outputNode, format: nil)

            do {
                vEngine.prepare()
                try vEngine.start()
                vPlayer.play()
                self.virtualOutputEngine = vEngine
                self.virtualPlayerNode = vPlayer
                self.virtualPendingBuffers = 0
                self.isVirtualAudioRoutingEnabled = true
                self.stateLock.withLock {
                    self._lastError = nil
                }
            } catch {
                vPlayer.stop()
                if vEngine.isRunning {
                    vEngine.stop()
                }
                self.virtualOutputEngine = nil
                self.virtualPlayerNode = nil
                self.virtualPendingBuffers = 0
                self.isVirtualAudioRoutingEnabled = false
                self.stateLock.withLock {
                    self._lastError = "Virtual audio output engine failed to start: \(error.localizedDescription)"
                }
            }
        }
        // Install or remove virtual-bus tap on graphQueue so Mix-Minus incurs zero CPU when disabled.
        graphQueue.async { [weak self] in
            guard let self, self.isGraphConfigured else { return }
            if self.isVirtualAudioRoutingEnabled && self.engine.isRunning {
                self.installVirtualTapIfNeeded()
            } else {
                self.removeVirtualTapIfNeeded()
            }
        }
    }

    /// Sets Mix-Minus on the Virtual Audio output bus (`FIX-09`).
    public func setVirtualAudioMixMinus(_ enabled: Bool) {
        stateLock.withLock {
            _virtualAudioMixMinusEnabled = enabled
        }
        graphQueue.async { [weak self] in
            guard let self, self.isGraphConfigured else { return }
            self.reconcileStripsLocked()
        }
    }

    /// Sets the single truthful active microphone device UID (`nil` = System Default) (`FIX-09`).
    public func setActiveMicrophoneDevice(uniqueID: String?) {
        let trimmed = uniqueID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (trimmed?.isEmpty == false) ? trimmed : nil
        stateLock.withLock {
            _selectedMicDeviceUniqueID = normalized
        }
        graphQueue.async { [weak self] in
            guard let self, self.isGraphConfigured else { return }
            self.refreshMicrophoneDeviceSelectionIfNeeded()
        }
    }

    /// Explicitly requests macOS microphone permission from the user.
    public static func requestMicrophonePermission() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private static func canAccessMicrophoneHardware() -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            // Avoid TCC SIGABRT in headless CLI / test processes lacking NSMicrophoneUsageDescription.
            return Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    // MARK: - Start / Stop

    /// Starts the audio mixer graph and live microphone capture (when available and permitted).
    /// Gracefully handles headless or no-microphone environments without crashing.
    public func start() {
        graphQueue.sync {
            if self.stateLock.withLock({ self._isRunning }) { return }
            self.configureBaseGraphIfNeeded()
            self.reconcileStripsLocked()
            self.configureMicrophoneInputIfAvailable()
            self.installMasterTapIfNeeded()
            if self.isVirtualAudioRoutingEnabled {
                self.installVirtualTapIfNeeded()
            }

            do {
                self.engine.prepare()
                try self.engine.start()
                self.stateLock.withLock {
                    self._isRunning = true
                    self._lastError = nil
                }
            } catch {
                // Gracefully remain operational for pure DSP/metering even if no output device exists.
                self.removeMasterTapIfNeeded()
                self.removeVirtualTapIfNeeded()
                self.removeMicrophoneTapIfNeeded()
                self.stateLock.withLock {
                    self._isRunning = false
                    self._lastError = "Audio engine could not start hardware output: \(error.localizedDescription)"
                }
            }
        }
    }

    /// Stops audio capture, playback, virtual audio bus output, and the underlying AVAudioEngine.
    public func stop() {
        graphQueue.sync {
            for player in self.soundboardPlayers {
                player.stop()
            }
            self.removeMasterTapIfNeeded()
            self.removeVirtualTapIfNeeded()
            self.removeMicrophoneTapIfNeeded()
            if self.engine.isRunning {
                self.engine.stop()
            }
            for strip in self.strips.values {
                strip.ringBuffer.clear()
            }
            self.stateLock.withLock {
                self._isRunning = false
            }
        }
        virtualOutputQueue.sync {
            self.teardownVirtualOutputOnQueue()
            self.isVirtualAudioRoutingEnabled = false
        }
    }

    // MARK: - Channel & Master Configuration

    /// Updates all mixer channels, applying gain, pan, mute/solo resolution, noise gate,
    /// 3-band Voice Clarity EQ, lip-sync delay, and monitor routing in real time.
    public func updateChannels(_ channels: [AudioChannelConfig]) {
        stateLock.withLock {
            self.channels = channels
            let validIDs = Set(channels.map(\.id))
            self.externalMeters = self.externalMeters.filter { validIDs.contains($0.key) }
            for ch in channels where self.externalMeters[ch.id] == nil {
                self.externalMeters[ch.id] = AudioLevelMeter(channelID: ch.id)
            }
        }

        graphQueue.async { [weak self] in
            guard let self else { return }
            if self.isGraphConfigured {
                self.reconcileStripsLocked()
                self.refreshMicrophoneDeviceSelectionIfNeeded()
            }
        }
    }

    /// Mutes or unmutes the master output bus.
    public func setMasterMuted(_ muted: Bool) {
        stateLock.withLock {
            _isMasterMuted = muted
        }
        graphQueue.async { [weak self] in
            self?.applyMasterOutputGainLocked()
        }
    }

    /// Sets master output volume (clamped to 0.0 ... 2.0).
    public func setMasterVolume(_ volume: Double) {
        let clamped = max(0.0, min(2.0, volume))
        stateLock.withLock {
            _masterVolume = clamped
        }
        graphQueue.async { [weak self] in
            self?.applyMasterOutputGainLocked()
        }
    }

    // MARK: - Metering

    /// Returns the latest Peak & RMS dB meters keyed by channel ID.
    public func currentMeters() -> [UUID: AudioLevelMeter] {
        var result: [UUID: AudioLevelMeter] = [:]
        let snapshotChannels: [AudioChannelConfig] = stateLock.withLock {
            // Smoothly decay transient external meters (e.g. Soundboard chimes) back to -60 dB
            for (chID, m) in externalMeters where strips[chID] == nil {
                if m.normalized > 0.005 {
                    let decayedNorm = m.normalized * 0.72
                    let decayedDB = -60.0 + decayedNorm * 60.0
                    externalMeters[chID] = AudioLevelMeter(
                        channelID: chID,
                        peakDB: decayedDB,
                        rmsDB: max(-60.0, decayedDB - 3.0),
                        normalized: decayedNorm < 0.008 ? 0 : decayedNorm
                    )
                }
            }
            result = externalMeters
            return channels
        }
        let stripSnapshot: [UUID: ChannelStrip] = stateLock.withLock { strips }

        for ch in snapshotChannels {
            if let strip = stripSnapshot[ch.id] {
                let stripMeter = strip.currentMeter()
                if let ext = result[ch.id], !isRunning {
                    result[ch.id] = ext
                } else {
                    result[ch.id] = stripMeter
                }
            } else if result[ch.id] == nil {
                result[ch.id] = AudioLevelMeter(channelID: ch.id)
            }
        }
        return result
    }

    // MARK: - External Audio Ingestion (ScreenCaptureKit / Media Players)

    /// Ingests an external `CMSampleBuffer` (e.g., from ScreenCaptureKit desktop audio or a video player)
    /// into the specified mixer channel.
    public func ingestExternalAudio(channelID: UUID, sampleBuffer: CMSampleBuffer) {
        guard let pcmBuffer = Self.convertSampleBufferToProcessingPCM(sampleBuffer) else { return }
        ingestExternalPCMBuffer(channelID: channelID, buffer: pcmBuffer)
    }

    /// Ingests an external `AVAudioPCMBuffer` directly into the specified mixer channel.
    public func ingestExternalPCMBuffer(channelID: UUID, buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }

        let convertedBuffer: AVAudioPCMBuffer
        if buffer.format.sampleRate == Self.processingSampleRate &&
            buffer.format.channelCount == 2 &&
            buffer.format.commonFormat == .pcmFormatFloat32 &&
            !buffer.format.isInterleaved {
            convertedBuffer = buffer
        } else if let converted = Self.convertPCMBuffer(buffer, to: Self.processingFormat) {
            convertedBuffer = converted
        } else {
            return
        }

        let (strip, channelConfig, allChannels, engineRunning, masterVol, masterMuted) = stateLock.withLock {
            (
                strips[channelID],
                channels.first(where: { $0.id == channelID }),
                channels,
                _isRunning,
                _masterVolume,
                _isMasterMuted
            )
        }

        if engineRunning, let strip {
            strip.ringBuffer.write(buffer: convertedBuffer)
            return
        }

        // Fallback path when engine hardware isn't active: still process DSP, meters & mixed callback cleanly.
        guard let workingCopy = Self.copyPCMBuffer(convertedBuffer) else { return }
        if let cfg = channelConfig {
            Self.applyNoiseGate(workingCopy, thresholdDB: cfg.noiseGateDB)
            let gain = Self.effectiveGain(for: cfg, in: allChannels)
            Self.scalePCMBuffer(workingCopy, gain: gain)
        }

        let chMeter = Self.computeMeters(channelID: channelID, buffer: workingCopy)
        strip?.updateMeterFromExternal(chMeter)

        let masterGain: Float = masterMuted ? 0 : Float(masterVol)
        Self.scalePCMBuffer(workingCopy, gain: masterGain)
        Self.applyPeakLimiter(workingCopy, ceiling: 0.98)
        let mMeter = Self.computeMeters(channelID: Self.masterChannelID, buffer: workingCopy)

        let callback: ((AVAudioPCMBuffer, AVAudioTime) -> Void)? = stateLock.withLock {
            let prev = externalMeters[channelID] ?? AudioLevelMeter(channelID: channelID)
            externalMeters[channelID] = Self.smoothMeter(previous: prev, incoming: chMeter)
            _masterMeter = Self.smoothMeter(previous: _masterMeter, incoming: mMeter)
            return _onMixedAudioBuffer
        }

        let mixMinus = stateLock.withLock { _virtualAudioMixMinusEnabled }
        let routeToVirtual = channelConfig.map { Self.shouldRouteChannelToVirtualOutput($0, mixMinusEnabled: mixMinus) } ?? true
        if routeToVirtual {
            feedVirtualAudioOutput(workingCopy)
        }

        if let callback {
            let nowTime = AVAudioTime(hostTime: mach_absolute_time())
            callback(workingCopy, nowTime)
        }
    }

    // MARK: - Soundboard

    /// Triggers a soundboard pad, playing the audio file at `pad.filePath` if present
    /// or synthesizing a smooth musical chime/chord at `pad.builtInToneFreq` with an ADSR envelope.
    public func triggerSoundboardPad(_ pad: SoundboardPad) {
        soundboardQueue.async { [weak self] in
            guard let self else { return }

            let pcmBuffer: AVAudioPCMBuffer?
            if let path = pad.filePath, !path.isEmpty, FileManager.default.fileExists(atPath: path) {
                pcmBuffer = Self.loadAudioFileAsProcessingPCM(url: URL(fileURLWithPath: path))
                    ?? Self.synthesizeChimeBuffer(frequency: pad.builtInToneFreq ?? 523.25)
            } else {
                pcmBuffer = Self.synthesizeChimeBuffer(frequency: pad.builtInToneFreq ?? 523.25)
            }

            guard let buffer = pcmBuffer else { return }

            // Update soundboard channel meter if present
            let sbMeter = Self.computeMeters(channelID: pad.id, buffer: buffer)
            self.stateLock.withLock {
                if let sbChannel = self.channels.first(where: { $0.kind == .soundboard }) {
                    let prev = self.externalMeters[sbChannel.id] ?? AudioLevelMeter(channelID: sbChannel.id)
                    let mapped = AudioLevelMeter(
                        channelID: sbChannel.id,
                        peakDB: sbMeter.peakDB,
                        rmsDB: sbMeter.rmsDB,
                        normalized: sbMeter.normalized
                    )
                    self.externalMeters[sbChannel.id] = Self.smoothMeter(previous: prev, incoming: mapped)
                }
            }

            let durationSec = Double(buffer.frameLength) / max(8_000.0, buffer.format.sampleRate)
            self.stateLock.withLock {
                self._soundboardActiveUntil = max(self._soundboardActiveUntil, CFAbsoluteTimeGetCurrent() + durationSec + 0.6)
            }

            // Lazily ensure graph & engine are running if possible
            if !self.isRunning {
                self.start()
            }

            self.graphQueue.async { [weak self] in
                guard let self else { return }
                guard self.engine.isRunning, !self.soundboardPlayers.isEmpty else {
                    // Headless fallback: feed buffer to mixed callback so soundboard works even without speakers
                    if let copy = Self.copyPCMBuffer(buffer) {
                        let (muted, vol, callback) = self.stateLock.withLock {
                            (self._isMasterMuted, self._masterVolume, self._onMixedAudioBuffer)
                        }
                        Self.scalePCMBuffer(copy, gain: muted ? 0 : Float(vol))
                        Self.applyPeakLimiter(copy, ceiling: 0.98)
                        let mMeter = Self.computeMeters(channelID: Self.masterChannelID, buffer: copy)
                        self.stateLock.withLock {
                            self._masterMeter = Self.smoothMeter(previous: self._masterMeter, incoming: mMeter)
                        }
                        self.feedVirtualAudioOutput(copy)
                        callback?(copy, AVAudioTime(hostTime: mach_absolute_time()))
                    }
                    return
                }

                let player = self.soundboardPlayers[self.soundboardNextPlayerIndex % self.soundboardPlayers.count]
                self.soundboardNextPlayerIndex = (self.soundboardNextPlayerIndex + 1) % self.soundboardPlayers.count

                if player.isPlaying {
                    player.stop()
                }
                player.scheduleBuffer(buffer, at: nil, options: [])
                player.play()
            }
        }
    }

    // MARK: - Pure, Unit-Testable DSP Helpers

    /// Instance convenience forwarding to `AudioMixerEngine.effectiveGain(for:in:)`.
    public func effectiveGain(for channel: AudioChannelConfig, in channels: [AudioChannelConfig]) -> Float {
        Self.effectiveGain(for: channel, in: channels)
    }

    /// Instance convenience forwarding to `AudioMixerEngine.applyNoiseGate(_:thresholdDB:)`.
    public func applyNoiseGate(_ buffer: AVAudioPCMBuffer, thresholdDB: Double) {
        Self.applyNoiseGate(buffer, thresholdDB: thresholdDB)
    }

    /// Resolves effective linear channel gain (`0.0 ... 2.0`) taking into account mute and solo state
    /// across all channels in the mixer.
    public static func effectiveGain(for channel: AudioChannelConfig, in channels: [AudioChannelConfig]) -> Float {
        if channel.isMuted {
            return 0.0
        }
        let anySolo = channels.contains(where: { $0.isSolo })
        if anySolo && !channel.isSolo {
            return 0.0
        }
        return Float(max(0.0, min(2.0, channel.volume)))
    }

    /// Resolves effective linear channel gain including master volume and master mute.
    public static func effectiveGain(
        for channel: AudioChannelConfig,
        in channels: [AudioChannelConfig],
        masterVolume: Double,
        masterMuted: Bool
    ) -> Float {
        if masterMuted {
            return 0.0
        }
        let chGain = effectiveGain(for: channel, in: channels)
        let mGain = Float(max(0.0, min(2.0, masterVolume)))
        return chGain * mGain
    }

    /// Applies a noise gate in-place to an `AVAudioPCMBuffer`.
    /// A threshold at or below `-79.5 dB` (`-80 dB`) bypasses the gate.
    public static func applyNoiseGate(_ buffer: AVAudioPCMBuffer, thresholdDB: Double) {
        guard thresholdDB > -79.5,
              buffer.frameLength > 0,
              let channelData = buffer.floatChannelData else { return }

        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard channelCount > 0 else { return }

        var totalSumSq: Float = 0
        for ch in 0..<channelCount {
            var chSumSq: Float = 0
            vDSP_svesq(channelData[ch], 1, &chSumSq, vDSP_Length(frameCount))
            totalSumSq += chSumSq
        }
        let rms = sqrt(totalSumSq / Float(max(1, frameCount * channelCount)))
        let rmsDB: Double = rms > 1e-7 ? Double(20.0 * log10f(rms)) : -120.0

        if rmsDB < thresholdDB {
            // Soft knee within 6 dB below threshold; full attenuation below threshold - 6 dB
            let deficit = thresholdDB - rmsDB
            let attenuation: Float = deficit >= 6.0 ? 0.0 : Float(pow(10.0, -(deficit * 3.0) / 20.0))
            if attenuation == 0 {
                for ch in 0..<channelCount {
                    memset(channelData[ch], 0, frameCount * MemoryLayout<Float>.size)
                }
            } else {
                var gain = attenuation
                for ch in 0..<channelCount {
                    vDSP_vsmul(channelData[ch], 1, &gain, channelData[ch], 1, vDSP_Length(frameCount))
                }
            }
        }
    }

    /// Applies a noise gate in-place to a raw Float sample array.
    public static func applyNoiseGate(samples: inout [Float], thresholdDB: Double) {
        guard thresholdDB > -79.5, !samples.isEmpty else { return }
        var sumSq: Float = 0
        vDSP_svesq(samples, 1, &sumSq, vDSP_Length(samples.count))
        let rms = sqrt(sumSq / Float(samples.count))
        let rmsDB: Double = rms > 1e-7 ? Double(20.0 * log10f(rms)) : -120.0
        if rmsDB < thresholdDB {
            let deficit = thresholdDB - rmsDB
            let attenuation: Float = deficit >= 6.0 ? 0.0 : Float(pow(10.0, -(deficit * 3.0) / 20.0))
            if attenuation == 0 {
                for i in samples.indices { samples[i] = 0 }
            } else {
                var gain = attenuation
                vDSP_vsmul(samples, 1, &gain, &samples, 1, vDSP_Length(samples.count))
            }
        }
    }

    /// Applies a smooth soft-knee master peak limiter in-place so output never clips beyond `±ceiling`.
    public static func applyPeakLimiter(_ buffer: AVAudioPCMBuffer, ceiling: Float = 0.98) {
        guard buffer.frameLength > 0, let channelData = buffer.floatChannelData else { return }
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        let safeCeiling = max(0.1, min(1.0, ceiling))
        let kneeStart = safeCeiling * 0.85
        let kneeRange = safeCeiling - kneeStart

        for ch in 0..<channelCount {
            let ptr = channelData[ch]
            for i in 0..<frameCount {
                let x = ptr[i]
                let ax = abs(x)
                if ax > kneeStart {
                    let excess = (ax - kneeStart) / max(1e-5, kneeRange)
                    let compressed = kneeStart + kneeRange * tanhf(excess)
                    let limited = min(safeCeiling, compressed)
                    ptr[i] = x >= 0 ? limited : -limited
                }
            }
        }
    }

    /// Computes instantaneous Peak dB, RMS dB, and normalized VU level (`0...1`) for an `AVAudioPCMBuffer`.
    public static func computeMeters(channelID: UUID, buffer: AVAudioPCMBuffer) -> AudioLevelMeter {
        guard buffer.frameLength > 0, let channelData = buffer.floatChannelData else {
            return AudioLevelMeter(channelID: channelID, peakDB: -60, rmsDB: -60, normalized: 0)
        }
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard channelCount > 0 else {
            return AudioLevelMeter(channelID: channelID, peakDB: -60, rmsDB: -60, normalized: 0)
        }

        var maxPeak: Float = 0
        var totalSumSq: Float = 0
        for ch in 0..<channelCount {
            var chPeak: Float = 0
            var chSumSq: Float = 0
            vDSP_maxmgv(channelData[ch], 1, &chPeak, vDSP_Length(frameCount))
            vDSP_svesq(channelData[ch], 1, &chSumSq, vDSP_Length(frameCount))
            maxPeak = max(maxPeak, chPeak)
            totalSumSq += chSumSq
        }

        let rms = sqrt(totalSumSq / Float(max(1, frameCount * channelCount)))
        return meterFromLinear(channelID: channelID, peak: maxPeak, rms: rms)
    }

    /// Synthesizes a rich, studio-grade stereo musical chime/chord PCM buffer at `frequency`
    /// with harmonic overtones and a click-free ADSR envelope.
    public static func synthesizeChimeBuffer(
        frequency: Double,
        duration: Double = 0.78,
        sampleRate: Double = 48_000
    ) -> AVAudioPCMBuffer? {
        let clampedFreq = max(80.0, min(4_000.0, frequency))
        let clampedDuration = max(0.1, min(5.0, duration))
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        let frameCount = AVAudioFrameCount(clampedDuration * sampleRate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let channelData = buffer.floatChannelData else {
            return nil
        }
        buffer.frameLength = frameCount

        let left = channelData[0]
        let right = channelData[1]

        // ADSR envelope timings (in seconds)
        let attackTime = 0.012
        let decayTime = 0.11
        let sustainLevel = 0.52
        let releaseStart = max(attackTime + decayTime, clampedDuration * 0.42)
        let releaseDuration = max(0.05, clampedDuration - releaseStart)

        // Subtle major-chord bell partials with slight stereo detuning for broadcast warmth
        let partials: [(ratio: Double, amp: Double, detuneHz: Double)] = [
            (1.0,   0.52,  0.35), // fundamental
            (1.25,  0.22, -0.40), // major third
            (1.5,   0.26,  0.50), // perfect fifth
            (2.0,   0.18, -0.55), // octave shimmer
            (3.0,   0.06,  0.30)  // gentle bell overtone
        ]

        let twoPi = 2.0 * Double.pi
        let totalFrames = Int(frameCount)

        for i in 0..<totalFrames {
            let t = Double(i) / sampleRate

            // Smooth ADSR envelope
            let env: Double
            if t < attackTime {
                // Raised-cosine attack (zero click)
                let p = t / attackTime
                env = 0.5 * (1.0 - cos(Double.pi * p))
            } else if t < attackTime + decayTime {
                let p = (t - attackTime) / decayTime
                env = 1.0 - (1.0 - sustainLevel) * p
            } else if t < releaseStart {
                env = sustainLevel
            } else {
                let p = min(1.0, (t - releaseStart) / releaseDuration)
                // Smooth exponential-cosine release tail
                let smoothEnd = 0.5 * (1.0 + cos(Double.pi * p))
                env = sustainLevel * exp(-3.2 * p) * smoothEnd
            }

            var sampleL: Double = 0
            var sampleR: Double = 0
            for partial in partials {
                // Higher harmonics decay slightly faster like a real studio chime
                let harmonicDecay = exp(-(partial.ratio - 1.0) * 2.2 * t)
                let fL = clampedFreq * partial.ratio + partial.detuneHz
                let fR = clampedFreq * partial.ratio - partial.detuneHz
                sampleL += sin(twoPi * fL * t) * partial.amp * harmonicDecay
                sampleR += sin(twoPi * fR * t) * partial.amp * harmonicDecay
            }

            left[i] = Float(sampleL * env * 0.65)
            right[i] = Float(sampleR * env * 0.65)
        }

        return buffer
    }

    // MARK: - Graph Setup & Management (graphQueue only)

    private func configureBaseGraphIfNeeded() {
        guard !isGraphConfigured else { return }
        let format = Self.processingFormat

        engine.attach(programBusMixer)
        engine.attach(programTapMixer)
        engine.attach(silentProgramSink)
        engine.attach(virtualBusMixer)
        engine.attach(virtualTapMixer)
        engine.attach(silentVirtualSink)
        engine.attach(monitorBusMixer)

        engine.attach(soundboardEQ)
        engine.attach(soundboardDelay)
        engine.attach(soundboardProgramMixer)
        engine.attach(soundboardVirtualMixer)
        engine.attach(soundboardMonitorMixer)
        for player in soundboardPlayers {
            engine.attach(player)
        }

        // Program bus -> programTapMixer -> silentProgramSink (vol=0) -> mainMixerNode
        engine.connect(programBusMixer, to: programTapMixer, format: format)
        engine.connect(programTapMixer, to: silentProgramSink, format: format)
        silentProgramSink.outputVolume = 0.0
        engine.connect(silentProgramSink, to: engine.mainMixerNode, format: format)

        // Mix-Minus Virtual bus -> virtualTapMixer -> silentVirtualSink (vol=0) -> mainMixerNode
        engine.connect(virtualBusMixer, to: virtualTapMixer, format: format)
        engine.connect(virtualTapMixer, to: silentVirtualSink, format: format)
        silentVirtualSink.outputVolume = 0.0
        engine.connect(silentVirtualSink, to: engine.mainMixerNode, format: format)

        // Monitor bus -> mainMixerNode -> outputNode (speakers / headphones)
        engine.connect(monitorBusMixer, to: engine.mainMixerNode, format: format)

        // Soundboard chain -> split into programBusMixer, virtualBusMixer, and monitorBusMixer
        for player in soundboardPlayers {
            engine.connect(player, to: soundboardEQ, format: format)
        }
        engine.connect(soundboardEQ, to: soundboardDelay, format: format)
        engine.connect(
            soundboardDelay,
            to: [
                AVAudioConnectionPoint(node: soundboardProgramMixer, bus: 0),
                AVAudioConnectionPoint(node: soundboardVirtualMixer, bus: 0),
                AVAudioConnectionPoint(node: soundboardMonitorMixer, bus: 0)
            ],
            fromBus: 0,
            format: format
        )
        engine.connect(soundboardProgramMixer, to: programBusMixer, format: format)
        engine.connect(soundboardVirtualMixer, to: virtualBusMixer, format: format)
        engine.connect(soundboardMonitorMixer, to: monitorBusMixer, format: format)

        isGraphConfigured = true
        applyMasterOutputGainLocked()
    }

    private func reconcileStripsLocked() {
        let currentChannels = stateLock.withLock { channels }
        let desiredStreamIDs = Set(currentChannels.filter { $0.kind != .soundboard }.map(\.id))

        // Remove deleted channel strips
        let existingIDs = Array(stateLock.withLock { strips.keys })
        for id in existingIDs where !desiredStreamIDs.contains(id) {
            if let strip = stateLock.withLock({ strips.removeValue(forKey: id) }) {
                detachStripLocked(strip)
            }
        }

        // Attach missing channel strips & update DSP on all strips
        let mixMinusEnabled = stateLock.withLock { _virtualAudioMixMinusEnabled }
        for ch in currentChannels {
            let effGain = Self.effectiveGain(for: ch, in: currentChannels)
            let routeToVirtual = Self.shouldRouteChannelToVirtualOutput(ch, mixMinusEnabled: mixMinusEnabled)
            if ch.kind == .soundboard {
                applyChannelParams(
                    config: ch,
                    effectiveGain: effGain,
                    routeToVirtualOutput: routeToVirtual,
                    eqNode: soundboardEQ,
                    delayNode: soundboardDelay,
                    programMixer: soundboardProgramMixer,
                    virtualMixer: soundboardVirtualMixer,
                    monitorMixer: soundboardMonitorMixer,
                    alwaysMonitor: true
                )
                continue
            }

            let strip: ChannelStrip
            if let existing = stateLock.withLock({ strips[ch.id] }) {
                strip = existing
            } else {
                let newStrip = ChannelStrip(config: ch, format: Self.processingFormat)
                attachStripLocked(newStrip)
                stateLock.withLock { strips[ch.id] = newStrip }
                strip = newStrip
            }

            strip.updateDSPParameters(noiseGateDB: ch.noiseGateDB, effectiveGain: effGain)
            applyChannelParams(
                config: ch,
                effectiveGain: effGain,
                routeToVirtualOutput: routeToVirtual,
                eqNode: strip.eqNode,
                delayNode: strip.delayNode,
                programMixer: strip.programGainMixer,
                virtualMixer: strip.virtualGainMixer,
                monitorMixer: strip.monitorGainMixer,
                alwaysMonitor: false
            )
        }

        // If no explicit soundboard channel config is present, keep default unity gain on soundboard
        if !currentChannels.contains(where: { $0.kind == .soundboard }) {
            let anySolo = currentChannels.contains(where: { $0.isSolo })
            soundboardProgramMixer.outputVolume = anySolo ? 0.0 : 1.0
            soundboardVirtualMixer.outputVolume = anySolo ? 0.0 : 1.0
            soundboardMonitorMixer.outputVolume = anySolo ? 0.0 : 1.0
        }
    }

    private func attachStripLocked(_ strip: ChannelStrip) {
        let format = Self.processingFormat
        engine.attach(strip.sourceNode)
        engine.attach(strip.eqNode)
        engine.attach(strip.delayNode)
        engine.attach(strip.programGainMixer)
        engine.attach(strip.virtualGainMixer)
        engine.attach(strip.monitorGainMixer)

        engine.connect(strip.sourceNode, to: strip.eqNode, format: format)
        engine.connect(strip.eqNode, to: strip.delayNode, format: format)
        engine.connect(
            strip.delayNode,
            to: [
                AVAudioConnectionPoint(node: strip.programGainMixer, bus: 0),
                AVAudioConnectionPoint(node: strip.virtualGainMixer, bus: 0),
                AVAudioConnectionPoint(node: strip.monitorGainMixer, bus: 0)
            ],
            fromBus: 0,
            format: format
        )
        engine.connect(strip.programGainMixer, to: programBusMixer, format: format)
        engine.connect(strip.virtualGainMixer, to: virtualBusMixer, format: format)
        engine.connect(strip.monitorGainMixer, to: monitorBusMixer, format: format)
    }

    private func detachStripLocked(_ strip: ChannelStrip) {
        engine.disconnectNodeOutput(strip.sourceNode)
        engine.disconnectNodeOutput(strip.eqNode)
        engine.disconnectNodeOutput(strip.delayNode)
        engine.disconnectNodeOutput(strip.programGainMixer)
        engine.disconnectNodeOutput(strip.virtualGainMixer)
        engine.disconnectNodeOutput(strip.monitorGainMixer)

        engine.detach(strip.sourceNode)
        engine.detach(strip.eqNode)
        engine.detach(strip.delayNode)
        engine.detach(strip.programGainMixer)
        engine.detach(strip.virtualGainMixer)
        engine.detach(strip.monitorGainMixer)
    }

    private func applyChannelParams(
        config: AudioChannelConfig,
        effectiveGain: Float,
        routeToVirtualOutput: Bool,
        eqNode: AVAudioUnitEQ,
        delayNode: AVAudioUnitDelay,
        programMixer: AVAudioMixerNode,
        virtualMixer: AVAudioMixerNode,
        monitorMixer: AVAudioMixerNode,
        alwaysMonitor: Bool
    ) {
        // Voice Clarity 3-band EQ bands toggle
        for band in eqNode.bands {
            band.bypass = !config.voiceClarityEQ
        }
        // Use EQ globalGain for clean >1.0 boost (up to +6.02 dB at 2.0x) so mixer outputVolume stays 0...1
        if effectiveGain > 1.0 {
            eqNode.globalGain = 20.0 * log10f(effectiveGain)
            eqNode.bypass = false
            programMixer.outputVolume = 1.0
        } else {
            eqNode.globalGain = 0.0
            eqNode.bypass = !config.voiceClarityEQ
            programMixer.outputVolume = max(0.0, effectiveGain)
        }

        // Stereo pan (-1.0 ... 1.0)
        let clampedPan = Float(max(-1.0, min(1.0, config.pan)))
        programMixer.pan = clampedPan
        virtualMixer.pan = clampedPan
        monitorMixer.pan = clampedPan

        // Mix-Minus Virtual Audio bus routing (FIX-09)
        virtualMixer.outputVolume = routeToVirtualOutput ? programMixer.outputVolume : 0.0

        // Monitor routing (prevents microphone acoustic feedback unless explicitly enabled)
        let shouldMonitor = alwaysMonitor || config.monitorOutput
        monitorMixer.outputVolume = shouldMonitor ? min(1.0, max(0.0, effectiveGain)) : 0.0

        // Lip-sync delay (0 ... 500 ms)
        let clampedDelaySec = max(0.0, min(0.5, config.syncDelayMs / 1000.0))
        if clampedDelaySec > 0.0005 {
            delayNode.delayTime = clampedDelaySec
            delayNode.wetDryMix = 100
            delayNode.feedback = 0
            delayNode.bypass = false
        } else {
            delayNode.delayTime = 0
            delayNode.wetDryMix = 0
            delayNode.bypass = true
        }
    }

    private func applyMasterOutputGainLocked() {
        let (muted, vol) = stateLock.withLock { (_isMasterMuted, _masterVolume) }
        monitorBusMixer.outputVolume = muted ? 0.0 : Float(min(1.0, max(0.0, vol)))
    }

    // MARK: - Live Microphone Capture (graphQueue only)

    private func configureMicrophoneInputIfAvailable() {
        guard !isMicTapInstalled else { return }
        guard Self.canAccessMicrophoneHardware() else { return }

        // Single truthful microphone hardware device selection (FIX-09):
        // Explicit project-level `selectedMicrophoneDeviceUniqueID` wins; fall back to legacy first mic strip UID.
        let preferredUID = stateLock.withLock {
            _selectedMicDeviceUniqueID ?? channels.first(where: { $0.kind == .microphone })?.deviceUniqueID
        }
        if let uid = preferredUID, !uid.isEmpty {
            setInputHardwareDevice(uniqueID: uid)
            activeMicDeviceUniqueID = uid
        }

        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0 && inputFormat.channelCount > 0 else {
            return
        }

        // Ensure converter matches inputFormat -> 48kHz stereo Float32
        micConverter = AVAudioConverter(from: inputFormat, to: Self.processingFormat)

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            guard let self, buffer.frameLength > 0 else { return }
            self.handleIncomingMicrophoneBuffer(buffer)
        }
        isMicTapInstalled = true
    }

    private func refreshMicrophoneDeviceSelectionIfNeeded() {
        guard isMicTapInstalled, engine.isRunning else { return }
        let desiredUID = stateLock.withLock {
            _selectedMicDeviceUniqueID ?? channels.first(where: { $0.kind == .microphone })?.deviceUniqueID
        }
        guard desiredUID != activeMicDeviceUniqueID else { return }

        removeMicrophoneTapIfNeeded()
        if let uid = desiredUID, !uid.isEmpty {
            setInputHardwareDevice(uniqueID: uid)
        }
        activeMicDeviceUniqueID = desiredUID
        configureMicrophoneInputIfAvailable()
    }

    private func removeMicrophoneTapIfNeeded() {
        guard isMicTapInstalled else { return }
        engine.inputNode.removeTap(onBus: 0)
        isMicTapInstalled = false
        micConverter = nil
    }

    private func handleIncomingMicrophoneBuffer(_ inputBuffer: AVAudioPCMBuffer) {
        let converted: AVAudioPCMBuffer
        if inputBuffer.format.sampleRate == Self.processingSampleRate &&
            inputBuffer.format.channelCount == 2 &&
            inputBuffer.format.commonFormat == .pcmFormatFloat32 &&
            !inputBuffer.format.isInterleaved {
            converted = inputBuffer
        } else if let converter = micConverter,
                  let out = Self.convertPCMBuffer(inputBuffer, using: converter, targetFormat: Self.processingFormat) {
            converted = out
        } else if let out = Self.convertPCMBuffer(inputBuffer, to: Self.processingFormat) {
            converted = out
        } else {
            return
        }

        let micStrips: [ChannelStrip] = stateLock.withLock {
            strips.values.filter { $0.kind == .microphone }
        }
        for strip in micStrips {
            strip.ringBuffer.write(buffer: converted)
        }
    }

    private func setInputHardwareDevice(uniqueID: String) {
        guard let audioDeviceID = Self.coreAudioDeviceID(forUniqueID: uniqueID) else { return }
        var devID = audioDeviceID
        if let audioUnit = engine.inputNode.audioUnit {
            AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
        }
    }

    private static func coreAudioDeviceID(forUniqueID targetUID: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else { return nil }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceIDs
        ) == noErr else { return nil }

        for deviceID in deviceIDs {
            if let uid = readCoreAudioStringProperty(
                deviceID: deviceID,
                selector: kAudioDevicePropertyDeviceUID
            ), uid == targetUID {
                return deviceID
            }
        }
        return nil
    }

    private static func readCoreAudioStringProperty(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector
    ) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var unmanaged: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &unmanaged) { ptr in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, ptr)
        }
        guard status == noErr, let cfString = unmanaged?.takeRetainedValue() else {
            return nil
        }
        return cfString as String
    }

    private static func outputChannelCount(for deviceID: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr,
              dataSize >= UInt32(MemoryLayout<AudioBufferList>.size) else {
            return 0
        }

        let rawBuffer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawBuffer.deallocate() }
        let ablPtr = rawBuffer.bindMemory(to: AudioBufferList.self, capacity: 1)

        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, ablPtr) == noErr else {
            return 0
        }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        var totalChannels = 0
        for buffer in buffers {
            totalChannels += Int(buffer.mNumberChannels)
        }
        return totalChannels
    }

    // MARK: - Virtual Audio Output Bus Helpers (virtualOutputQueue)

    private func teardownVirtualOutputOnQueue() {
        if let player = virtualPlayerNode {
            player.stop()
        }
        if let vEngine = virtualOutputEngine {
            if vEngine.isRunning {
                vEngine.stop()
            }
            vEngine.reset()
        }
        virtualPlayerNode = nil
        virtualOutputEngine = nil
        virtualPendingBuffers = 0
    }

    private func feedVirtualAudioOutput(_ buffer: AVAudioPCMBuffer) {
        guard stateLock.withLock({ _isVirtualAudioRoutingEnabled }) else { return }
        guard buffer.frameLength > 0, let copy = Self.copyPCMBuffer(buffer) else { return }

        virtualOutputQueue.async { [weak self] in
            guard let self else { return }
            guard let vEngine = self.virtualOutputEngine,
                  let vPlayer = self.virtualPlayerNode,
                  vEngine.isRunning else {
                return
            }
            // Bound queued latency in case the virtual output clock runs slightly slower
            guard self.virtualPendingBuffers < self.maxVirtualPendingBuffers else {
                return
            }
            if !vPlayer.isPlaying {
                vPlayer.play()
            }
            self.virtualPendingBuffers += 1
            vPlayer.scheduleBuffer(copy, completionCallbackType: .dataConsumed) { [weak self] _ in
                self?.virtualOutputQueue.async { [weak self] in
                    guard let self else { return }
                    self.virtualPendingBuffers = max(0, self.virtualPendingBuffers - 1)
                }
            }
        }
    }

    // MARK: - Master Tap (graphQueue only)

    private func installMasterTapIfNeeded() {
        guard !isMasterTapInstalled else { return }
        programTapMixer.installTap(
            onBus: 0,
            bufferSize: 1024,
            format: Self.processingFormat
        ) { [weak self] buffer, time in
            guard let self, buffer.frameLength > 0 else { return }
            self.processMasterTapBuffer(buffer, time: time)
        }
        isMasterTapInstalled = true
    }

    private func removeMasterTapIfNeeded() {
        guard isMasterTapInstalled else { return }
        programTapMixer.removeTap(onBus: 0)
        isMasterTapInstalled = false
    }

    private func installVirtualTapIfNeeded() {
        guard !isVirtualTapInstalled else { return }
        virtualTapMixer.installTap(
            onBus: 0,
            bufferSize: 1024,
            format: Self.processingFormat
        ) { [weak self] buffer, _ in
            guard let self, buffer.frameLength > 0 else { return }
            self.processVirtualTapBuffer(buffer)
        }
        isVirtualTapInstalled = true
    }

    private func removeVirtualTapIfNeeded() {
        guard isVirtualTapInstalled else { return }
        virtualTapMixer.removeTap(onBus: 0)
        isVirtualTapInstalled = false
    }

    private func processVirtualTapBuffer(_ buffer: AVAudioPCMBuffer) {
        let (muted, vol, routingOn) = stateLock.withLock {
            (_isMasterMuted, _masterVolume, _isVirtualAudioRoutingEnabled)
        }
        guard routingOn, let outputBuffer = Self.copyPCMBuffer(buffer) else { return }
        let masterGain: Float = muted ? 0.0 : Float(max(0.0, min(2.0, vol)))
        if masterGain != 1.0 {
            Self.scalePCMBuffer(outputBuffer, gain: masterGain)
        }
        Self.applyPeakLimiter(outputBuffer, ceiling: 0.98)
        feedVirtualAudioOutput(outputBuffer)
    }

    private func processMasterTapBuffer(_ buffer: AVAudioPCMBuffer, time: AVAudioTime) {
        let (muted, vol, callback) = stateLock.withLock {
            (_isMasterMuted, _masterVolume, _onMixedAudioBuffer)
        }

        // Work on a copy so downstream tap observers & AVAudioEngine stay cleanly isolated
        guard let outputBuffer = Self.copyPCMBuffer(buffer) else { return }

        let masterGain: Float = muted ? 0.0 : Float(max(0.0, min(2.0, vol)))
        if masterGain != 1.0 {
            Self.scalePCMBuffer(outputBuffer, gain: masterGain)
        }

        // Master peak limiting
        Self.applyPeakLimiter(outputBuffer, ceiling: 0.98)

        let incoming = Self.computeMeters(channelID: Self.masterChannelID, buffer: outputBuffer)
        stateLock.withLock {
            _masterMeter = Self.smoothMeter(previous: _masterMeter, incoming: incoming)
        }

        callback?(outputBuffer, time)
    }

    // MARK: - Voice Clarity EQ Factory

    private static func makeVoiceClarityEQ() -> AVAudioUnitEQ {
        let eq = AVAudioUnitEQ(numberOfBands: 3)

        // Band 0: High-pass filter @ 80 Hz (removes low rumble, desk thumps, AC hum)
        let hp = eq.bands[0]
        hp.filterType = .highPass
        hp.frequency = 80.0
        hp.bandwidth = 0.7
        hp.bypass = true

        // Band 1: Mud-cut @ 300 Hz (-2.5 dB)
        let mud = eq.bands[1]
        mud.filterType = .parametric
        mud.frequency = 300.0
        mud.bandwidth = 1.2
        mud.gain = -2.5
        mud.bypass = true

        // Band 2: Vocal presence high-shelf @ 3.5 kHz (+4.0 dB)
        let presence = eq.bands[2]
        presence.filterType = .highShelf
        presence.frequency = 3500.0
        presence.gain = 4.0
        presence.bypass = true

        eq.bypass = true
        return eq
    }

    // MARK: - Audio Buffer & Metering Utilities

    private static func meterFromLinear(channelID: UUID, peak: Float, rms: Float) -> AudioLevelMeter {
        let peakDB: Float = peak > 1e-6 ? max(-60.0, min(0.0, 20.0 * log10f(peak))) : -60.0
        let rmsDB: Float = rms > 1e-6 ? max(-60.0, min(0.0, 20.0 * log10f(rms))) : -60.0
        let normalized: Float = max(0.0, min(1.0, (peakDB + 60.0) / 60.0))
        return AudioLevelMeter(
            channelID: channelID,
            peakDB: peakDB,
            rmsDB: rmsDB,
            normalized: normalized
        )
    }

    private static func smoothMeter(previous: AudioLevelMeter, incoming: AudioLevelMeter) -> AudioLevelMeter {
        // Fast attack for transients, smooth broadcast-style decay
        let attack: Float = 0.85
        let release: Float = 0.25
        let peakCoeff = incoming.peakDB >= previous.peakDB ? attack : release
        let rmsCoeff = incoming.rmsDB >= previous.rmsDB ? attack : release

        let smoothPeak = previous.peakDB + (incoming.peakDB - previous.peakDB) * peakCoeff
        let smoothRMS = previous.rmsDB + (incoming.rmsDB - previous.rmsDB) * rmsCoeff
        let normalized = max(0.0, min(1.0, (smoothPeak + 60.0) / 60.0))

        return AudioLevelMeter(
            channelID: incoming.channelID,
            peakDB: smoothPeak,
            rmsDB: smoothRMS,
            normalized: normalized
        )
    }

    private static func scalePCMBuffer(_ buffer: AVAudioPCMBuffer, gain: Float) {
        guard buffer.frameLength > 0, let channelData = buffer.floatChannelData else { return }
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        if gain == 0 {
            for ch in 0..<channelCount {
                memset(channelData[ch], 0, frameCount * MemoryLayout<Float>.size)
            }
            return
        }
        var g = gain
        for ch in 0..<channelCount {
            vDSP_vsmul(channelData[ch], 1, &g, channelData[ch], 1, vDSP_Length(frameCount))
        }
    }

    private static func copyPCMBuffer(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: source.frameLength),
              let srcData = source.floatChannelData,
              let dstData = copy.floatChannelData else {
            return nil
        }
        copy.frameLength = source.frameLength
        let byteCount = Int(source.frameLength) * MemoryLayout<Float>.size
        for ch in 0..<Int(source.format.channelCount) {
            memcpy(dstData[ch], srcData[ch], byteCount)
        }
        return copy
    }

    private static func convertPCMBuffer(
        _ source: AVAudioPCMBuffer,
        to targetFormat: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        guard let converter = AVAudioConverter(from: source.format, to: targetFormat) else { return nil }
        return convertPCMBuffer(source, using: converter, targetFormat: targetFormat)
    }

    private static func convertPCMBuffer(
        _ source: AVAudioPCMBuffer,
        using converter: AVAudioConverter,
        targetFormat: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let ratio = targetFormat.sampleRate / max(1.0, source.format.sampleRate)
        let estimatedFrames = AVAudioFrameCount(ceil(Double(source.frameLength) * ratio)) + 16
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: max(64, estimatedFrames)) else {
            return nil
        }

        var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return source
        }

        if status == .error || error != nil || output.frameLength == 0 {
            return nil
        }
        return output
    }

    private static func loadAudioFileAsProcessingPCM(url: URL) -> AVAudioPCMBuffer? {
        do {
            let file = try AVAudioFile(forReading: url)
            let frameCount = AVAudioFrameCount(min(file.length, Int64(file.processingFormat.sampleRate * 30.0)))
            guard frameCount > 0,
                  let readBuffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frameCount) else {
                return nil
            }
            try file.read(into: readBuffer, frameCount: frameCount)
            if readBuffer.format.sampleRate == processingSampleRate &&
                readBuffer.format.channelCount == 2 &&
                readBuffer.format.commonFormat == .pcmFormatFloat32 &&
                !readBuffer.format.isInterleaved {
                return readBuffer
            }
            return convertPCMBuffer(readBuffer, to: processingFormat)
        } catch {
            return nil
        }
    }

    private static func convertSampleBufferToProcessingPCM(_ sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }

        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numFrames > 0 else { return nil }

        var asbd = asbdPtr.pointee
        guard let sourceFormat = AVAudioFormat(streamDescription: &asbd),
              let pcmBuffer = AVAudioPCMBuffer(
                pcmFormat: sourceFormat,
                frameCapacity: AVAudioFrameCount(numFrames)
              ) else {
            return nil
        }
        pcmBuffer.frameLength = AVAudioFrameCount(numFrames)

        var blockBuffer: CMBlockBuffer?
        let bufferListSize = MemoryLayout<AudioBufferList>.size +
            max(0, Int(sourceFormat.channelCount) - 1) * MemoryLayout<AudioBuffer>.size
        let rawABL = UnsafeMutableRawPointer.allocate(
            byteCount: bufferListSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawABL.deallocate() }
        let ablPtr = rawABL.bindMemory(to: AudioBufferList.self, capacity: 1)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: bufferListSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }

        let srcList = UnsafeMutableAudioBufferListPointer(ablPtr)
        let dstList = UnsafeMutableAudioBufferListPointer(pcmBuffer.mutableAudioBufferList)
        let count = min(srcList.count, dstList.count)
        for i in 0..<count {
            guard let srcData = srcList[i].mData, let dstData = dstList[i].mData else { continue }
            let bytesToCopy = min(Int(srcList[i].mDataByteSize), Int(dstList[i].mDataByteSize))
            memcpy(dstData, srcData, bytesToCopy)
            dstList[i].mDataByteSize = UInt32(bytesToCopy)
        }

        if sourceFormat.sampleRate == processingSampleRate &&
            sourceFormat.channelCount == 2 &&
            sourceFormat.commonFormat == .pcmFormatFloat32 &&
            !sourceFormat.isInterleaved {
            return pcmBuffer
        }
        return convertPCMBuffer(pcmBuffer, to: processingFormat)
    }
}
