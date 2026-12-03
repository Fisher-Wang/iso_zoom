import AVFoundation
import CoreAudio
import Foundation

struct AudioDeviceInfo: Identifiable, Equatable, Hashable {
    let id: AudioObjectID
    let uid: String
    let name: String
    let transportType: UInt32
    let inputChannels: Int
    let outputChannels: Int

    var isBuiltIn: Bool {
        transportType == kAudioDeviceTransportTypeBuiltIn
    }

    var isBluetooth: Bool {
        transportType == kAudioDeviceTransportTypeBluetooth ||
        transportType == kAudioDeviceTransportTypeBluetoothLE
    }

    var isVirtual: Bool {
        transportType == kAudioDeviceTransportTypeVirtual ||
        transportType == kAudioDeviceTransportTypeAggregate
    }
}

/// Thread-safe bounded interleaved Stereo Float32 ring buffer (2 floats per frame).
final class StereoFloatRingBuffer {
    private var storage: [Float]
    private let capacityFrames: Int
    private var readIndex: Int = 0
    private var writeIndex: Int = 0
    private var availableFrames: Int = 0
    private let lock = NSLock()

    init(capacityFrames: Int) {
        self.capacityFrames = max(512, capacityFrames)
        self.storage = [Float](repeating: 0, count: self.capacityFrames * 2)
    }

    func reset() {
        lock.lock()
        readIndex = 0
        writeIndex = 0
        availableFrames = 0
        lock.unlock()
    }

    func writeInterleaved(frames: UnsafePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        lock.lock()
        defer { lock.unlock() }

        // If incoming write exceeds capacity, keep only the newest frames to bound latency
        var srcOffset = 0
        var count = frameCount
        if count > capacityFrames {
            srcOffset = count - capacityFrames
            count = capacityFrames
            readIndex = 0
            writeIndex = 0
            availableFrames = 0
        }

        // Drop oldest frames if buffer would overflow (caps bridge latency cleanly)
        let overflow = (availableFrames + count) - capacityFrames
        if overflow > 0 {
            readIndex = (readIndex + overflow) % capacityFrames
            availableFrames -= overflow
        }

        let firstPart = min(count, capacityFrames - writeIndex)
        let secondPart = count - firstPart

        storage.withUnsafeMutableBufferPointer { dst in
            let dstBase = dst.baseAddress!
            let srcBase = frames.advanced(by: srcOffset * 2)
            memcpy(dstBase.advanced(by: writeIndex * 2), srcBase, firstPart * 2 * MemoryLayout<Float>.size)
            if secondPart > 0 {
                memcpy(dstBase, srcBase.advanced(by: firstPart * 2), secondPart * 2 * MemoryLayout<Float>.size)
            }
        }

        writeIndex = (writeIndex + count) % capacityFrames
        availableFrames += count
    }

    /// Reads up to `frameCount` stereo frames as interleaved floats. Returns actual frames read.
    @discardableResult
    func readInterleaved(into dest: UnsafeMutablePointer<Float>, frameCount: Int) -> Int {
        guard frameCount > 0 else { return 0 }
        lock.lock()
        defer { lock.unlock() }

        let toRead = min(frameCount, availableFrames)
        guard toRead > 0 else { return 0 }

        let firstPart = min(toRead, capacityFrames - readIndex)
        let secondPart = toRead - firstPart

        storage.withUnsafeBufferPointer { src in
            let srcBase = src.baseAddress!
            memcpy(dest, srcBase.advanced(by: readIndex * 2), firstPart * 2 * MemoryLayout<Float>.size)
            if secondPart > 0 {
                memcpy(dest.advanced(by: firstPart * 2), srcBase, secondPart * 2 * MemoryLayout<Float>.size)
            }
        }

        readIndex = (readIndex + toRead) % capacityFrames
        availableFrames -= toRead
        return toRead
    }

    var countFrames: Int {
        lock.lock()
        let c = availableFrames
        lock.unlock()
        return c
    }
}

/// CoreAudio device enumeration helpers (BlackHole detection + safe real microphone listing).
enum AudioDeviceDiscovery {
    static let blackHoleDriverPath = "/Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver"

    private static let excludedVirtualMicKeywords = [
        "blackhole", "msteams", "todesk", "ishot", "parrot", "shift", "isozoom", "soundflower", "loopback"
    ]

    static func allDevices() -> [AudioDeviceInfo] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }

        return ids.compactMap { inspectDevice($0) }
    }

    static func inspectDevice(_ id: AudioObjectID) -> AudioDeviceInfo? {
        guard let name = readStringProperty(id, selector: kAudioObjectPropertyName),
              let uid = readStringProperty(id, selector: kAudioDevicePropertyDeviceUID) else {
            return nil
        }
        var transport: UInt32 = 0
        var tSize = UInt32(MemoryLayout<UInt32>.size)
        var tAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectGetPropertyData(id, &tAddr, 0, nil, &tSize, &transport)

        let inCh = channelCount(id, scope: kAudioObjectPropertyScopeInput)
        let outCh = channelCount(id, scope: kAudioObjectPropertyScopeOutput)
        return AudioDeviceInfo(
            id: id,
            uid: uid,
            name: name,
            transportType: transport,
            inputChannels: inCh,
            outputChannels: outCh
        )
    }

    static func findBlackHole2ch() -> AudioDeviceInfo? {
        allDevices().first { dev in
            let lower = dev.name.lowercased()
            return lower.contains("blackhole 2ch") && dev.inputChannels >= 2 && dev.outputChannels >= 2
        }
    }

    static var isBlackHoleInstalledOnDisk: Bool {
        FileManager.default.fileExists(atPath: blackHoleDriverPath)
    }

    static var isBlackHoleAvailable: Bool {
        findBlackHole2ch() != nil
    }

    /// Lists real physical microphones (strictly excluding BlackHole and other virtual drivers to prevent feedback loops).
    static func realInputMicrophones() -> [AudioDeviceInfo] {
        allDevices().filter { dev in
            guard dev.inputChannels > 0 else { return false }
            let lower = dev.name.lowercased()
            if excludedVirtualMicKeywords.contains(where: { lower.contains($0) }) {
                return false
            }
            if dev.isVirtual {
                return false
            }
            return true
        }
    }

    /// Picks the best real microphone for speaking:
    /// - If `preferredUID` is specified and available, use it.
    /// - Otherwise prefer Built-in MacBook Mic first (keeps AirPods in high-quality stereo A2DP even while speaking!),
    ///   then USB/external non-Bluetooth mic, then system default real input, then any real input.
    static func resolveRealMicrophone(preferredUID: String?) -> AudioDeviceInfo? {
        let mics = realInputMicrophones()
        if let preferredUID, !preferredUID.isEmpty, preferredUID != "auto",
           let exact = mics.first(where: { $0.uid == preferredUID }) {
            return exact
        }
        if let builtIn = mics.first(where: { $0.isBuiltIn }) {
            return builtIn
        }
        if let nonBT = mics.first(where: { !$0.isBluetooth }) {
            return nonBT
        }
        if let defID = defaultInputDeviceID(), let defMic = mics.first(where: { $0.id == defID }) {
            return defMic
        }
        return mics.first
    }

    static func defaultInputDeviceID() -> AudioObjectID? {
        var devID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID) == noErr,
              devID != AudioObjectID(kAudioObjectUnknown) else {
            return nil
        }
        return devID
    }

    static func deviceName(for id: AudioObjectID) -> String? {
        readStringProperty(id, selector: kAudioObjectPropertyName)
    }

    static func readStreamFormat(_ deviceID: AudioObjectID, scope: AudioObjectPropertyScope) -> AudioStreamBasicDescription? {
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &asbd) == noErr else {
            return nil
        }
        return asbd
    }

    private static func readStringProperty(_ id: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &cfStr) == noErr else {
            return nil
        }
        return cfStr?.takeRetainedValue() as String?
    }

    private static func channelCount(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else {
            return 0
        }
        let ablPtr = raw.assumingMemoryBound(to: AudioBufferList.self)
        let list = UnsafeMutableAudioBufferListPointer(ablPtr)
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

/// Low-latency CoreAudio HAL bridge: Real Microphone -> BlackHole 2ch Output.
///
/// - When stopped (AFK mode), BOTH HAL IOProcs are completely destroyed:
///   zero real microphone handle held, zero AirPods HFP downgrade, zero conflict with voice dictation.
/// - When started (Speak mode), bridges real mic -> BlackHole 2ch and optionally emits 48kHz stereo
///   frames so the user's own spoken voice can also be mixed into the `.m4a` recording.
final class MicBridgeEngine {
    private let controlQueue = DispatchQueue(label: "com.isozoom.micbridge.control", qos: .userInitiated)
    private let inIOQueue = DispatchQueue(label: "com.isozoom.micbridge.in", qos: .userInteractive)
    private let outIOQueue = DispatchQueue(label: "com.isozoom.micbridge.out", qos: .userInteractive)

    private let lock = NSLock()
    private var _isRunning = false
    private var _micLevel: Float = 0
    private var _activeMicName: String?
    private var _lastError: String?

    private var inputDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var inputIOProcID: AudioDeviceIOProcID?
    private var outputDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var outputIOProcID: AudioDeviceIOProcID?

    /// Small bounded ring buffer (~80ms at 48kHz) keeping speech latency low & drift-free.
    private let bridgeRing = StereoFloatRingBuffer(capacityFrames: 4096)
    private var outScratch: [Float] = []

    private var toBridgeConverter: AVAudioConverter?
    private var toRecordConverter: AVAudioConverter?
    private var recordCanonicalFormat: AVAudioFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 48_000.0,
        channels: 2,
        interleaved: true
    )!

    /// Optional callback receiving 48kHz stereo interleaved Float32 samples of user's voice for mixing into recording.
    var onVoiceSamples48kStereo: ((UnsafePointer<Float>, Int) -> Void)?
    var onStateChanged: (() -> Void)?

    var isRunning: Bool {
        lock.lock()
        let v = _isRunning
        lock.unlock()
        return v
    }

    var micLevel: Float {
        lock.lock()
        let v = _micLevel
        lock.unlock()
        return v
    }

    var activeMicName: String? {
        lock.lock()
        let v = _activeMicName
        lock.unlock()
        return v
    }

    var lastError: String? {
        lock.lock()
        let v = _lastError
        lock.unlock()
        return v
    }

    deinit {
        stop()
    }

    func start(preferredMicUID: String?, completion: @escaping (Result<String, Error>) -> Void) {
        // Request macOS Microphone permission first if needed
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            startBridgeInternal(preferredMicUID: preferredMicUID, completion: completion)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                if granted {
                    self?.startBridgeInternal(preferredMicUID: preferredMicUID, completion: completion)
                } else {
                    let err = NSError(domain: "IsoZoom", code: 101, userInfo: [
                        NSLocalizedDescriptionKey: "未获得麦克风权限，请在 系统设置 → 隐私与安全性 → 麦克风 中允许 IsoZoom。"
                    ])
                    self?.setError(err.localizedDescription)
                    DispatchQueue.main.async { completion(.failure(err)) }
                }
            }
        case .denied, .restricted:
            let err = NSError(domain: "IsoZoom", code: 102, userInfo: [
                NSLocalizedDescriptionKey: "麦克风权限被拒绝，请在 系统设置 → 隐私与安全性 → 麦克风 中允许 IsoZoom。"
            ])
            setError(err.localizedDescription)
            DispatchQueue.main.async { completion(.failure(err)) }
        @unknown default:
            startBridgeInternal(preferredMicUID: preferredMicUID, completion: completion)
        }
    }

    func stop() {
        let sem = DispatchSemaphore(value: 0)
        controlQueue.async { [weak self] in
            self?.teardownLocked()
            sem.signal()
        }
        sem.wait()
        DispatchQueue.main.async { [weak self] in
            self?.onStateChanged?()
        }
    }

    private func startBridgeInternal(preferredMicUID: String?, completion: @escaping (Result<String, Error>) -> Void) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.teardownLocked()

            guard let blackHole = AudioDeviceDiscovery.findBlackHole2ch() else {
                let err = NSError(domain: "IsoZoom", code: 201, userInfo: [
                    NSLocalizedDescriptionKey: "未检测到 BlackHole 2ch 虚拟声卡，请先安装 BlackHole 2ch。"
                ])
                self.setError(err.localizedDescription)
                DispatchQueue.main.async { completion(.failure(err)) }
                return
            }

            guard let realMic = AudioDeviceDiscovery.resolveRealMicrophone(preferredUID: preferredMicUID) else {
                let err = NSError(domain: "IsoZoom", code: 202, userInfo: [
                    NSLocalizedDescriptionKey: "未找到可用的真实麦克风设备。"
                ])
                self.setError(err.localizedDescription)
                DispatchQueue.main.async { completion(.failure(err)) }
                return
            }

            guard var micASBD = AudioDeviceDiscovery.readStreamFormat(realMic.id, scope: kAudioObjectPropertyScopeInput),
                  let micFormat = AVAudioFormat(streamDescription: &micASBD) else {
                let err = NSError(domain: "IsoZoom", code: 203, userInfo: [
                    NSLocalizedDescriptionKey: "无法读取麦克风音频格式（\(realMic.name)）。"
                ])
                self.setError(err.localizedDescription)
                DispatchQueue.main.async { completion(.failure(err)) }
                return
            }

            guard var bhASBD = AudioDeviceDiscovery.readStreamFormat(blackHole.id, scope: kAudioObjectPropertyScopeOutput),
                  let bhOutFormat = AVAudioFormat(streamDescription: &bhASBD) else {
                let err = NSError(domain: "IsoZoom", code: 204, userInfo: [
                    NSLocalizedDescriptionKey: "无法读取 BlackHole 2ch 输出格式。"
                ])
                self.setError(err.localizedDescription)
                DispatchQueue.main.async { completion(.failure(err)) }
                return
            }

            let bridgeFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: bhOutFormat.sampleRate,
                channels: 2,
                interleaved: true
            )!

            self.toBridgeConverter = AVAudioConverter(from: micFormat, to: bridgeFormat)
            self.toRecordConverter = (bridgeFormat == self.recordCanonicalFormat)
                ? nil
                : AVAudioConverter(from: bridgeFormat, to: self.recordCanonicalFormat)
            self.bridgeRing.reset()

            // 1. Setup BlackHole 2ch output IOProc
            var outProc: AudioDeviceIOProcID?
            let outStatus = AudioDeviceCreateIOProcIDWithBlock(&outProc, blackHole.id, self.outIOQueue) { [weak self] _, _, _, outOutputData, _ in
                self?.handleBlackHoleOutput(outOutputData, format: bhOutFormat)
            }
            guard outStatus == noErr, let createdOutProc = outProc else {
                let err = NSError(domain: "IsoZoom", code: 205, userInfo: [
                    NSLocalizedDescriptionKey: "无法打开 BlackHole 2ch 输出通道 (OSStatus \(outStatus))。"
                ])
                self.setError(err.localizedDescription)
                DispatchQueue.main.async { completion(.failure(err)) }
                return
            }

            let outStartStatus = AudioDeviceStart(blackHole.id, createdOutProc)
            guard outStartStatus == noErr else {
                AudioDeviceDestroyIOProcID(blackHole.id, createdOutProc)
                let err = NSError(domain: "IsoZoom", code: 206, userInfo: [
                    NSLocalizedDescriptionKey: "启动 BlackHole 2ch 输出失败 (OSStatus \(outStartStatus))。"
                ])
                self.setError(err.localizedDescription)
                DispatchQueue.main.async { completion(.failure(err)) }
                return
            }

            // 2. Setup real microphone input IOProc
            var inProc: AudioDeviceIOProcID?
            let inStatus = AudioDeviceCreateIOProcIDWithBlock(&inProc, realMic.id, self.inIOQueue) { [weak self] _, inInputData, _, _, _ in
                self?.handleMicInput(inInputData, micFormat: micFormat, bridgeFormat: bridgeFormat)
            }
            guard inStatus == noErr, let createdInProc = inProc else {
                AudioDeviceStop(blackHole.id, createdOutProc)
                AudioDeviceDestroyIOProcID(blackHole.id, createdOutProc)
                let err = NSError(domain: "IsoZoom", code: 207, userInfo: [
                    NSLocalizedDescriptionKey: "无法打开麦克风输入通道 (OSStatus \(inStatus))。"
                ])
                self.setError(err.localizedDescription)
                DispatchQueue.main.async { completion(.failure(err)) }
                return
            }

            let inStartStatus = AudioDeviceStart(realMic.id, createdInProc)
            guard inStartStatus == noErr else {
                AudioDeviceDestroyIOProcID(realMic.id, createdInProc)
                AudioDeviceStop(blackHole.id, createdOutProc)
                AudioDeviceDestroyIOProcID(blackHole.id, createdOutProc)
                let err = NSError(domain: "IsoZoom", code: 208, userInfo: [
                    NSLocalizedDescriptionKey: "启动麦克风采集失败 (OSStatus \(inStartStatus))。"
                ])
                self.setError(err.localizedDescription)
                DispatchQueue.main.async { completion(.failure(err)) }
                return
            }

            self.inputDeviceID = realMic.id
            self.inputIOProcID = createdInProc
            self.outputDeviceID = blackHole.id
            self.outputIOProcID = createdOutProc

            self.lock.lock()
            self._isRunning = true
            self._activeMicName = realMic.name
            self._lastError = nil
            self.lock.unlock()

            DispatchQueue.main.async {
                self.onStateChanged?()
                completion(.success(realMic.name))
            }
        }
    }

    private func teardownLocked() {
        if inputDeviceID != AudioObjectID(kAudioObjectUnknown), let proc = inputIOProcID {
            AudioDeviceStop(inputDeviceID, proc)
            AudioDeviceDestroyIOProcID(inputDeviceID, proc)
        }
        if outputDeviceID != AudioObjectID(kAudioObjectUnknown), let proc = outputIOProcID {
            AudioDeviceStop(outputDeviceID, proc)
            AudioDeviceDestroyIOProcID(outputDeviceID, proc)
        }
        inputDeviceID = AudioObjectID(kAudioObjectUnknown)
        inputIOProcID = nil
        outputDeviceID = AudioObjectID(kAudioObjectUnknown)
        outputIOProcID = nil
        toBridgeConverter = nil
        toRecordConverter = nil
        bridgeRing.reset()

        lock.lock()
        _isRunning = false
        _micLevel = 0
        _activeMicName = nil
        lock.unlock()
    }

    // MARK: - Audio IO Callbacks

    private func handleMicInput(
        _ inInputData: UnsafePointer<AudioBufferList>,
        micFormat: AVAudioFormat,
        bridgeFormat: AVAudioFormat
    ) {
        let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
        guard let first = inList.first, first.mDataByteSize > 0 else { return }
        let bytesPerFrame = micFormat.streamDescription.pointee.mBytesPerFrame
        guard bytesPerFrame > 0 else { return }
        let frameCount = first.mDataByteSize / bytesPerFrame
        guard frameCount > 0 else { return }

        guard let inBuf = AVAudioPCMBuffer(pcmFormat: micFormat, frameCapacity: frameCount) else { return }
        inBuf.frameLength = frameCount

        let dstList = UnsafeMutableAudioBufferListPointer(inBuf.mutableAudioBufferList)
        let copyCount = min(inList.count, dstList.count)
        for i in 0..<copyCount {
            guard let src = inList[i].mData, let dst = dstList[i].mData else { continue }
            let n = Int(min(inList[i].mDataByteSize, dstList[i].mDataByteSize))
            memcpy(dst, src, n)
            dstList[i].mDataByteSize = UInt32(n)
        }

        // Convert to bridgeFormat (stereo interleaved Float32 at BlackHole sample rate)
        let bridgedBuf: AVAudioPCMBuffer
        if micFormat == bridgeFormat {
            bridgedBuf = inBuf
        } else if let converter = toBridgeConverter {
            let ratio = bridgeFormat.sampleRate / micFormat.sampleRate
            let outCap = AVAudioFrameCount(ceil(Double(frameCount) * ratio)) + 64
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: bridgeFormat, frameCapacity: outCap) else { return }
            var consumed = false
            var err: NSError?
            let status = converter.convert(to: outBuf, error: &err) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return inBuf
            }
            guard status != .error, outBuf.frameLength > 0 else { return }
            bridgedBuf = outBuf
        } else {
            return
        }

        guard let rawPtr = bridgedBuf.mutableAudioBufferList.pointee.mBuffers.mData else { return }
        let floats = rawPtr.assumingMemoryBound(to: Float.self)
        let outFrames = Int(bridgedBuf.frameLength)

        // Compute mic peak level
        var peak: Float = 0
        var idx = 0
        let totalSamples = outFrames * 2
        while idx < totalSamples {
            let v = abs(floats[idx])
            if v > peak { peak = v }
            idx += 4
        }
        lock.lock()
        _micLevel = max(peak, _micLevel * 0.72)
        lock.unlock()

        // 1. Push into BlackHole output ring buffer
        bridgeRing.writeInterleaved(frames: floats, frameCount: outFrames)

        // 2. Optionally emit 48kHz stereo samples for mixing into .m4a recording
        if let voiceCallback = onVoiceSamples48kStereo {
            if bridgeFormat == recordCanonicalFormat {
                voiceCallback(floats, outFrames)
            } else if let recConv = toRecordConverter {
                let ratio = recordCanonicalFormat.sampleRate / bridgeFormat.sampleRate
                let cap = AVAudioFrameCount(ceil(Double(outFrames) * ratio)) + 64
                if let recBuf = AVAudioPCMBuffer(pcmFormat: recordCanonicalFormat, frameCapacity: cap) {
                    var consumed = false
                    var err: NSError?
                    let st = recConv.convert(to: recBuf, error: &err) { _, outStatus in
                        if consumed { outStatus.pointee = .noDataNow; return nil }
                        consumed = true
                        outStatus.pointee = .haveData
                        return bridgedBuf
                    }
                    if st != .error, recBuf.frameLength > 0,
                       let rPtr = recBuf.mutableAudioBufferList.pointee.mBuffers.mData {
                        voiceCallback(rPtr.assumingMemoryBound(to: Float.self), Int(recBuf.frameLength))
                    }
                }
            }
        }
    }

    private func handleBlackHoleOutput(
        _ outOutputData: UnsafeMutablePointer<AudioBufferList>,
        format: AVAudioFormat
    ) {
        let outList = UnsafeMutableAudioBufferListPointer(outOutputData)
        guard let first = outList.first, first.mDataByteSize > 0 else { return }
        let bytesPerFrame = format.streamDescription.pointee.mBytesPerFrame
        guard bytesPerFrame > 0 else { return }
        let frameCount = Int(first.mDataByteSize / bytesPerFrame)
        guard frameCount > 0 else { return }

        // Read stereo interleaved floats from ring buffer using pre-allocated scratch buffer
        let needed = frameCount * 2
        if outScratch.count < needed {
            outScratch = [Float](repeating: 0, count: needed)
        }
        outScratch.withUnsafeMutableBufferPointer { buf in
            let read = bridgeRing.readInterleaved(into: buf.baseAddress!, frameCount: frameCount)
            if read < frameCount {
                memset(buf.baseAddress!.advanced(by: read * 2), 0, (frameCount - read) * 2 * MemoryLayout<Float>.size)
            }
        }

        if outList.count == 1, let dstRaw = outList[0].mData {
            // Interleaved output
            let channels = Int(format.channelCount)
            let dst = dstRaw.assumingMemoryBound(to: Float.self)
            if channels == 2 {
                outScratch.withUnsafeBufferPointer { src in
                    _ = memcpy(dst, src.baseAddress!, needed * MemoryLayout<Float>.size)
                }
            } else {
                for f in 0..<frameCount {
                    for c in 0..<channels {
                        dst[f * channels + c] = outScratch[f * 2 + min(c, 1)]
                    }
                }
            }
        } else if outList.count >= 2 {
            // Non-interleaved output
            let dstL = outList[0].mData?.assumingMemoryBound(to: Float.self)
            let dstR = outList[1].mData?.assumingMemoryBound(to: Float.self)
            for f in 0..<frameCount {
                dstL?[f] = outScratch[f * 2]
                dstR?[f] = outScratch[f * 2 + 1]
            }
        }
    }

    private func setError(_ msg: String?) {
        lock.lock()
        _lastError = msg
        lock.unlock()
    }
}
