import AVFoundation
import AudioToolbox
import CoreAudio

/// Captures the microphone as 16 kHz mono Float32 — the format Whisper wants — and reports a
/// level for the waveform.
///
/// Uses a Core Audio input unit (AUHAL) bound to an explicit device, not AVAudioEngine:
/// AVAudioEngine always attaches to the system default input first, and merely attaching to a
/// Bluetooth headset switches it to its call profile (silencing the first ~0.5 s and dropping the
/// headphones to call quality), even when we then move to the built-in mic.
///
/// All unit calls run on a per-session serial queue, never the main thread: opening a Bluetooth
/// input can block inside Core Audio for minutes, which used to freeze Quill. A session that
/// doesn't start in time is abandoned and the next recording gets a new one.
final class AudioRecorder {
    static let sampleRate: Double = 16_000
    static let startTimeout: TimeInterval = 4

    /// Called on the main thread with a 0...1 loudness value, ~20×/s.
    var onLevel: ((Float) -> Void)?
    /// Called once per recording, on the main thread, when the first non-silent audio arrives.
    /// Inputs deliver silence while they warm up (a Bluetooth headset ~0.5 s), so this is when
    /// the user can actually be heard.
    var onLive: (() -> Void)?
    /// Record from the built-in mic when the default input is a Bluetooth headset. Main thread.
    var preferBuiltInOverBluetooth = true

    struct NotResponding: LocalizedError {
        var errorDescription: String? {
            "Microphone isn't responding. Try again, or pick another input in System Settings → Sound."
        }
    }

    struct StartFailed: LocalizedError {
        let step: String
        let status: OSStatus
        var errorDescription: String? { "Couldn't start the microphone (\(step), \(status))" }
    }

    /// One input unit, the device it records from, and the queue that owns it.
    fileprivate final class Session {
        let device: AudioDeviceID
        weak var recorder: AudioRecorder?  // the input callback reaches the recorder through this
        let queue = DispatchQueue(label: "com.local.quill.audio")
        var unit: AudioUnit?
        var buffer: AVAudioPCMBuffer?    // render target, sized for the largest slice
        var abandoned = false            // guarded by the recorder's lock
        var aliveListener: AudioObjectPropertyListenerBlock?
        init(device: AudioDeviceID) { self.device = device }
    }

    // Main thread only.
    private var session: Session?
    private(set) var isRecording = false
    private var defaultInputListener: AudioObjectPropertyListenerBlock?
    /// A device change can arrive in bursts; cap the restarts per recording so that can't loop.
    private var restarts = 0

    // Shared with the audio thread, under `lock`.
    private let lock = NSLock()
    private var samples: [Float] = []
    private var maxRMS: Float = 0
    private var heardSound = false
    /// The session whose audio is being kept; audio from any other session is dropped.
    private weak var capturing: Session?
    /// Audio thread only (reset before a unit starts).
    private var converter: AVAudioConverter?

    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: AudioRecorder.sampleRate,
                                          channels: 1, interleaved: false)!

    var peak: Float {
        lock.lock(); defer { lock.unlock() }
        return maxRMS
    }

    init() {
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            DispatchQueue.main.async { self?.inputDevicesChanged() }
        }
        var a = AudioDevices.address(kAudioHardwarePropertyDefaultInputDevice)
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, nil, listener) == noErr {
            defaultInputListener = listener
        }
    }

    deinit {
        if let defaultInputListener {
            var a = AudioDevices.address(kAudioHardwarePropertyDefaultInputDevice)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, nil, defaultInputListener)
        }
    }

    static func requestPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    /// Starts recording. Call on the main thread.
    func start() async throws {
        guard !isRecording else { return }
        lock.lock(); samples.removeAll(keepingCapacity: true); maxRMS = 0; heardSound = false; lock.unlock()
        restarts = 0
        do {
            try await startNewSession()
        } catch is NotResponding {
            throw NotResponding()
        } catch {
            // Bluetooth inputs sometimes refuse the first start while switching profiles.
            Log.dictation.notice("microphone start failed (\(error.localizedDescription, privacy: .public)); retrying once")
            try await startNewSession()
        }
        isRecording = true
    }

    /// Stops and returns everything captured since `start()`. Doesn't wait for the unit.
    @discardableResult
    func stop() -> [Float] {
        guard isRecording else { return [] }
        isRecording = false
        lock.lock()
        capturing = nil
        let out = samples
        lock.unlock()
        if let session { retire(session) }
        session = nil
        return out
    }

    var duration: Double {
        lock.lock(); defer { lock.unlock() }
        return Double(samples.count) / Self.sampleRate
    }

    // MARK: Sessions

    /// The device to record from right now.
    private func chooseDevice() -> AudioDeviceID? {
        if preferBuiltInOverBluetooth, let builtIn = AudioDevices.builtInInputIfDefaultIsBluetooth() { return builtIn }
        return AudioDevices.defaultInput
    }

    private func startNewSession() async throws {
        if let old = session { retire(old) }
        guard let device = chooseDevice() else {
            session = nil
            throw NSError(domain: "Quill", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone available"])
        }
        let s = Session(device: device)
        session = s
        do {
            try await startSession(s)
        } catch {
            retire(s)
            if session === s { session = nil }
            throw error
        }
    }

    /// Stops and disposes of a session's unit on its queue. `AudioOutputUnitStop` returns only
    /// after the I/O thread has finished its last callback, so nothing can call into freed state.
    private func retire(_ s: Session) {
        lock.lock(); s.abandoned = true; if capturing === s { capturing = nil }; lock.unlock()
        s.queue.async {
            if let listener = s.aliveListener {
                var a = AudioDevices.address(kAudioDevicePropertyDeviceIsAlive)
                AudioObjectRemovePropertyListenerBlock(s.device, &a, nil, listener)
                s.aliveListener = nil
            }
            guard let unit = s.unit else { return }
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            s.unit = nil
        }
    }

    /// Starts `s` on its queue, giving up after `startTimeout`.
    private func startSession(_ s: Session) async throws {
        let once = Once()
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            s.queue.async { [self] in
                do {
                    try startUnit(s)
                    once.run { c.resume() }
                } catch {
                    once.run { c.resume(throwing: error) }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.startTimeout) {
                once.run {
                    Log.dictation.error("microphone didn't start within \(Int(Self.startTimeout))s; abandoning it")
                    c.resume(throwing: NotResponding())
                }
            }
        }
    }

    /// Runs on `s.queue`.
    private func startUnit(_ s: Session) throws {
        func check(_ status: OSStatus, _ step: String) throws {
            if status != noErr { throw StartFailed(step: step, status: status) }
        }
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &desc) else { throw StartFailed(step: "find input unit", status: -1) }
        var newUnit: AudioUnit?
        try check(AudioComponentInstanceNew(component, &newUnit), "create input unit")
        guard let unit = newUnit else { throw StartFailed(step: "create input unit", status: -1) }
        s.unit = unit
        let u32 = UInt32(MemoryLayout<UInt32>.size)

        // Input on element 1, no output on element 0, then pick the device — before anything opens.
        var on: UInt32 = 1, off: UInt32 = 0
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, u32), "enable input")
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, u32), "disable output")
        var device = s.device
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &device, UInt32(MemoryLayout<AudioDeviceID>.size)), "select device")

        // Read in the device's own rate (the input unit can't resample); convert to 16 kHz ourselves.
        var hw = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hw, &size), "read device format")
        guard hw.mSampleRate > 0, hw.mChannelsPerFrame > 0,
              let client = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: hw.mSampleRate,
                                         channels: hw.mChannelsPerFrame, interleaved: false) else {
            throw NSError(domain: "Quill", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone available"])
        }
        var clientDesc = client.streamDescription.pointee
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                                       &clientDesc, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "set format")
        var maxFrames: UInt32 = 4096
        AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, u32)
        s.buffer = AVAudioPCMBuffer(pcmFormat: client, frameCapacity: maxFrames)

        var callback = AURenderCallbackStruct(inputProc: inputCallback,
                                              inputProcRefCon: Unmanaged.passUnretained(s).toOpaque())
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                       &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "set callback")
        converter = nil
        s.recorder = self
        try check(AudioUnitInitialize(unit), "initialize")

        // A device that disappears mid-recording (headset off) needs a new session.
        let alive: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            DispatchQueue.main.async { self?.inputDevicesChanged() }
        }
        var aliveAddress = AudioDevices.address(kAudioDevicePropertyDeviceIsAlive)
        if AudioObjectAddPropertyListenerBlock(s.device, &aliveAddress, nil, alive) == noErr { s.aliveListener = alive }

        lock.lock(); let abandoned = s.abandoned; if !abandoned { capturing = s }; lock.unlock()
        if abandoned { return }  // gave up on it while it was opening; retire() disposes of it
        try check(AudioOutputUnitStart(unit), "start")
    }

    /// The default input changed or the current device went away. Mid-recording, move to the
    /// right device (keeping what was captured so far) unless it's the one already in use.
    private func inputDevicesChanged() {
        guard isRecording else { return }
        let current = session?.device
        let wanted = chooseDevice()
        guard wanted != current || (current.map { !AudioDevices.isAlive($0) } ?? true), restarts < 3 else { return }
        restarts += 1
        Log.dictation.notice("input device changed while recording; switching microphone")
        Task { @MainActor [weak self] in
            do {
                try await self?.startNewSession()
            } catch {
                Log.dictation.error("couldn't resume recording after a device change: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Audio thread: pull the slice the input unit has ready and hand it on.
    fileprivate func render(_ s: Session, _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                            _ time: UnsafePointer<AudioTimeStamp>, _ frames: UInt32) {
        guard let unit = s.unit, let buffer = s.buffer, frames <= buffer.frameCapacity else { return }
        buffer.frameLength = frames
        let abl = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        for i in 0..<abl.count { abl[i].mDataByteSize = frames * UInt32(MemoryLayout<Float>.size) }
        guard AudioUnitRender(unit, flags, time, 1, frames, buffer.mutableAudioBufferList) == noErr else { return }
        process(buffer, from: s)
    }

    /// Audio thread.
    private func process(_ buffer: AVAudioPCMBuffer, from s: Session) {
        lock.lock(); let keep = capturing === s; lock.unlock()
        guard keep else { return }
        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: outFormat)
        }
        guard let converter else { return }
        let ratio = outFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let ch = out.floatChannelData?[0] else { return }
        let n = Int(out.frameLength)
        let chunk = Array(UnsafeBufferPointer(start: ch, count: n))
        var sum: Float = 0
        for s in chunk { sum += s * s }
        let rms = n > 0 ? sqrt(sum / Float(n)) : 0
        lock.lock()
        var becameLive = false
        if capturing === s {
            samples.append(contentsOf: chunk)
            maxRMS = max(maxRMS, rms)
            if !heardSound, chunk.contains(where: { abs($0) > 1e-4 }) { heardSound = true; becameLive = true }
        }
        lock.unlock()
        if becameLive { DispatchQueue.main.async { [weak self] in self?.onLive?() } }
        // Map typical speech RMS (~0.01–0.2) onto 0...1.
        let level = min(1, max(0, (20 * log10(max(rms, 1e-5)) + 55) / 40))
        DispatchQueue.main.async { [weak self] in self?.onLevel?(level) }
    }

    /// 16-bit PCM WAV bytes for the given samples.
    static func wav(_ samples: [Float]) -> Data {
        var d = Data()
        let rate = UInt32(sampleRate), byteRate = rate * 2, dataLen = UInt32(samples.count * 2)
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataLen)
        d.append(contentsOf: Array("WAVEfmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(byteRate); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(dataLen)
        var pcm = [Int16](repeating: 0, count: samples.count)
        for (i, s) in samples.enumerated() { pcm[i] = Int16(max(-1, min(1, s)) * 32767) }
        pcm.withUnsafeBytes { d.append(contentsOf: $0) }
        return d
    }
}

/// The input unit's callback: a plain C function, so it finds its session through the refCon.
private func inputCallback(_ refCon: UnsafeMutableRawPointer, _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                           _ time: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32,
                           _ data: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    // The session outlives its unit: retire() holds it until AudioOutputUnitStop has returned.
    let session = Unmanaged<AudioRecorder.Session>.fromOpaque(refCon).takeUnretainedValue()
    session.recorder?.render(session, flags, time, frames)
    return noErr
}

/// Lets exactly one of several racing callbacks run.
private final class Once {
    private let lock = NSLock()
    private var done = false
    func run(_ body: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { body() }
    }
}

/// The few Core Audio device queries the recorder needs.
enum AudioDevices {
    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static var defaultInput: AudioDeviceID? {
        var a = address(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id)
        return err == noErr && id != 0 ? id : nil
    }

    static func transport(_ id: AudioDeviceID) -> UInt32 {
        var a = address(kAudioDevicePropertyTransportType)
        var t: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &t) == noErr ? t : 0
    }

    static func isAlive(_ id: AudioDeviceID) -> Bool {
        var a = address(kAudioDevicePropertyDeviceIsAlive)
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &alive) == noErr && alive != 0
    }

    static func hasInput(_ id: AudioDeviceID) -> Bool {
        var a = address(kAudioDevicePropertyStreams, kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr && size > 0
    }

    static var builtInInput: AudioDeviceID? {
        var a = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids) == noErr else { return nil }
        return ids.first { transport($0) == kAudioDeviceTransportTypeBuiltIn && hasInput($0) }
    }

    static func builtInInputIfDefaultIsBluetooth() -> AudioDeviceID? {
        guard let d = defaultInput else { return nil }
        let t = transport(d)
        guard t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE else { return nil }
        return builtInInput
    }
}
