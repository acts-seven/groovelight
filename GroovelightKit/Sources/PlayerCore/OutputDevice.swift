#if os(macOS)
import AudioToolbox
import CoreAudio
import Foundation

/// An output device through Core Audio: its sample rates, stream format, volume and exclusive (hog) access. Used for
/// bit-perfect playback, where the device follows each song's sample rate so nothing is resampled.
public struct OutputDevice: Sendable, Equatable {
    public let id: AudioObjectID

    public init(id: AudioObjectID) {
        self.id = id
    }

    /// Stable across launches: the Core Audio device UID, with the numeric object ID as a fallback.
    public var identity: String {
        var uid: Unmanaged<CFString>?
        guard Self.getProperty(id, kAudioDevicePropertyDeviceUID, &uid), let uid else { return String(id) }
        let value = uid.takeRetainedValue() as String
        return value.isEmpty ? String(id) : value
    }

    /// The device macOS plays sounds through by default.
    public static var systemDefault: OutputDevice? {
        var id = AudioObjectID(kAudioObjectUnknown)
        guard getProperty(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, &id),
              id != kAudioObjectUnknown else { return nil }
        return OutputDevice(id: id)
    }

    /// Every Core Audio output, including software outputs such as BlackHole, in a stable name order.
    public static var outputs: [OutputDevice] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var devicesAddress = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &devicesAddress, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: kAudioObjectUnknown, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &devicesAddress, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.filter { id in
            var streamsAddress = address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
            var streamsSize: UInt32 = 0
            return AudioObjectGetPropertyDataSize(id, &streamsAddress, 0, nil, &streamsSize) == noErr && streamsSize > 0
        }
        .map(OutputDevice.init)
        .sorted {
            let left = $0.name ?? "", right = $1.name ?? ""
            if left == right { return $0.id < $1.id }
            return left.localizedStandardCompare(right) == .orderedAscending
        }
    }

    /// The exact named output when it is connected; otherwise the system default.
    public static func resolve(named name: String?) -> OutputDevice? {
        guard let name, !name.isEmpty else { return systemDefault }
        return outputs.first(where: { $0.name == name }) ?? systemDefault
    }

    /// The exact stable identity when it is connected; otherwise the system default. Matching is case-sensitive.
    public static func resolve(identity: String?) -> OutputDevice? {
        guard let identity, !identity.isEmpty else { return systemDefault }
        return outputs.first(where: { $0.identity == identity }) ?? systemDefault
    }

    /// A non-empty label, disambiguated by identity when multiple outputs share the same name (including no name).
    public static func label(name: String?, identity: String, occurrenceCount: Int) -> String {
        let base: String
        if let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            base = trimmed
        } else {
            base = "Unnamed Output"
        }
        guard occurrenceCount > 1 else { return base }
        return "\(base) (\(identity))"
    }

    public var name: String? {
        var name: Unmanaged<CFString>?
        guard Self.getProperty(id, kAudioObjectPropertyName, &name), let name else { return nil }
        return name.takeRetainedValue() as String
    }

    // MARK: - Sample rate

    public var sampleRate: Double {
        var rate: Float64 = 0
        _ = Self.getProperty(id, kAudioDevicePropertyNominalSampleRate, &rate)
        return rate
    }

    /// Rates the device can run at (ranges; most devices list single values).
    public var availableSampleRates: [ClosedRange<Double>] {
        var address = Self.address(kAudioDevicePropertyAvailableNominalSampleRates)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ranges = [AudioValueRange](repeating: AudioValueRange(), count: Int(size) / MemoryLayout<AudioValueRange>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &ranges) == noErr else { return [] }
        return ranges.map { $0.mMinimum...$0.mMaximum }
    }

    public func supports(sampleRate rate: Double) -> Bool {
        availableSampleRates.contains { $0.contains(rate) || abs($0.lowerBound - rate) < 1 }
    }

    /// Switches the device to `rate`, with the deepest integer stream format it offers at that rate, and waits for it
    /// to settle: a Core Audio property listener wakes the wait as soon as the device reports the new rate (usually
    /// milliseconds), with a bounded timeout so a wedged device cannot block the caller for long.
    /// Returns whether the device now runs at that rate.
    @discardableResult
    public func switchTo(sampleRate rate: Double) -> Bool {
        requestSampleRate(rate) && waitForSampleRate(rate, timeout: 0.75)
    }

    /// Submit the change separately so starting a song can suspend while the device settles.
    func requestSampleRate(_ rate: Double) -> Bool {
        if abs(sampleRate - rate) < 1 { selectBestPhysicalFormat(at: rate); return true }
        guard supports(sampleRate: rate) else { return false }
        if !selectBestPhysicalFormat(at: rate) {
            var value = Float64(rate)
            return Self.setProperty(id, kAudioDevicePropertyNominalSampleRate, &value)
        }
        return true
    }

    func settled(at rate: Double) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: waitForSampleRate(rate, timeout: 0.75))
            }
        }
    }

    /// Waits for the device to report `rate`, woken by a nominal-sample-rate property listener instead of polling.
    /// Bounded to `timeout`. Falls back to a short bounded poll when the
    /// listener cannot be installed.
    private func waitForSampleRate(_ rate: Double, timeout: TimeInterval) -> Bool {
        guard abs(sampleRate - rate) >= 1 else { return true }
        var address = Self.address(kAudioDevicePropertyNominalSampleRate)
        let settled = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "com.groovelight.OutputDevice.sampleRate")
        let listener: AudioObjectPropertyListenerBlock = { _, _ in settled.signal() }
        guard AudioObjectAddPropertyListenerBlock(id, &address, queue, listener) == noErr else {
            // No listener: a short bounded poll (200 ms at most), never the old full second.
            for _ in 0..<10 where abs(sampleRate - rate) >= 1 { usleep(20_000) }
            return abs(sampleRate - rate) < 1
        }
        defer { AudioObjectRemovePropertyListenerBlock(id, &address, queue, listener) }
        // The notification may have landed between the first check and listener registration.
        if abs(sampleRate - rate) < 1 { return true }
        let deadline = DispatchTime.now() + timeout
        while true {
            if settled.wait(timeout: deadline) == .timedOut { break }
            if abs(sampleRate - rate) < 1 { return true }
        }
        return abs(sampleRate - rate) < 1
    }

    // MARK: - Stream format

    /// The first output stream of the device.
    private var outputStream: AudioStreamID? {
        var address = Self.address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        var streams = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &streams) == noErr else { return nil }
        return streams.first
    }

    /// Bits per sample the device's converter receives (its physical format), e.g. 24 or 32.
    public var bitDepth: Int? {
        guard let stream = outputStream else { return nil }
        var format = AudioStreamBasicDescription()
        guard Self.getProperty(stream, kAudioStreamPropertyPhysicalFormat, &format), format.mBitsPerChannel > 0 else { return nil }
        return Int(format.mBitsPerChannel)
    }

    /// Picks the physical format with the most bits (integer PCM) at `rate`, so 24-bit files reach the converter whole.
    @discardableResult
    private func selectBestPhysicalFormat(at rate: Double) -> Bool {
        guard let stream = outputStream else { return false }
        var address = Self.address(kAudioStreamPropertyAvailablePhysicalFormats)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(stream, &address, 0, nil, &size) == noErr, size > 0 else { return false }
        var formats = [AudioStreamRangedDescription](repeating: AudioStreamRangedDescription(),
                                                     count: Int(size) / MemoryLayout<AudioStreamRangedDescription>.size)
        guard AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &formats) == noErr else { return false }
        var current = AudioStreamBasicDescription()
        let channels = Self.getProperty(stream, kAudioStreamPropertyPhysicalFormat, &current) ? Int(current.mChannelsPerFrame) : 2
        guard var format = Self.bestPhysicalFormat(formats.map(\.mFormat), rate: rate, channels: channels) else { return false }
        if current.mSampleRate == format.mSampleRate, current.mFormatID == format.mFormatID,
           current.mFormatFlags == format.mFormatFlags, current.mChannelsPerFrame == format.mChannelsPerFrame,
           current.mBitsPerChannel == format.mBitsPerChannel, current.mBytesPerFrame == format.mBytesPerFrame,
           current.mFramesPerPacket == format.mFramesPerPacket, current.mBytesPerPacket == format.mBytesPerPacket {
            return true
        }
        return Self.setProperty(stream, kAudioStreamPropertyPhysicalFormat, &format)
    }

    /// The format to use at `rate` among `formats`: the channel count the device runs with (at least stereo, so a device
    /// left in a mono format is put back), then integer formats (what DACs take natively), then the most bits.
    static func bestPhysicalFormat(_ formats: [AudioStreamBasicDescription], rate: Double, channels: Int) -> AudioStreamBasicDescription? {
        let wanted = max(channels, 2)
        let candidates = formats.filter { $0.mFormatID == kAudioFormatLinearPCM && abs($0.mSampleRate - rate) < 1 }
        func rank(_ format: AudioStreamBasicDescription) -> (Int, Int, Int, Int) {
            let count = Int(format.mChannelsPerFrame)
            return (count == wanted ? 1 : 0,
                    // Otherwise the nearest above (a stereo device's 4 channel mode) before fewer (mono).
                    count >= wanted ? -count : count - 1000,
                    format.mFormatFlags & kAudioFormatFlagIsFloat == 0 ? 1 : 0,
                    Int(format.mBitsPerChannel))
        }
        return candidates.max { rank($0) < rank($1) }
    }

    // MARK: - Volume

    /// The device's own volume (0 to 1), nil when it has none (many DACs have a fixed output).
    public var volume: Float? {
        var value: Float32 = 0
        var address = Self.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioObjectPropertyScopeOutput)
        guard AudioObjectHasProperty(id, &address) else { return nil }
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    public func setVolume(_ volume: Float) {
        var value = Float32(min(max(volume, 0), 1))
        var address = Self.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioObjectPropertyScopeOutput)
        guard AudioObjectHasProperty(id, &address) else { return }
        _ = AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
    }

    // MARK: - Exclusive access

    /// The process holding the device exclusively (-1: nobody).
    public var hogOwner: pid_t {
        var owner: pid_t = -1
        _ = Self.getProperty(id, kAudioDevicePropertyHogMode, &owner)
        return owner
    }

    /// Takes the device for this app only (other apps cannot play through it meanwhile), or gives it back.
    @discardableResult
    public func setExclusive(_ exclusive: Bool) -> Bool {
        let me = ProcessInfo.processInfo.processIdentifier
        let owned = hogOwner == me
        guard exclusive != owned else { return true }
        // Setting the property toggles ownership: it takes a free device, or releases one this process holds.
        if exclusive, hogOwner != -1 { return false }
        var value = exclusive ? me : -1
        _ = Self.setProperty(id, kAudioDevicePropertyHogMode, &value)
        return (hogOwner == me) == exclusive
    }

    // MARK: - Core Audio plumbing

    private static func address(_ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    /// Values are plain C data (numbers, structs, an unmanaged CFString): passed through a typed pointer to Core Audio.
    private static func getProperty<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T) -> Bool {
        var address = address(selector)
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, UnsafeMutableRawPointer(pointer)) == noErr
        }
    }

    private static func setProperty<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T) -> Bool {
        var address = address(selector)
        return withUnsafePointer(to: &value) { pointer in
            AudioObjectSetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<T>.size), UnsafeRawPointer(pointer)) == noErr
        }
    }
}
#else
import AVFAudio
import Foundation

/// On iOS the audio session stands for the output device: it reports the route and its rate, and takes the song's
/// rate as its preferred one (USB DACs follow it; the built-in speaker and Bluetooth keep theirs). There is no device
/// volume an app may set and no exclusive access: those do nothing.
public struct OutputDevice: Sendable, Equatable {
    public init() {}

    /// The route playing now.
    public static var current: OutputDevice? { OutputDevice() }

    public var name: String? { AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName }

    public var sampleRate: Double { AVAudioSession.sharedInstance().sampleRate }

    /// The rates songs come in; the session asks for one, and the route decides what it gets.
    public var availableSampleRates: [ClosedRange<Double>] {
        [44_100, 48_000, 88_200, 96_000, 176_400, 192_000].map { $0...$0 }
    }

    public func supports(sampleRate rate: Double) -> Bool {
        availableSampleRates.contains { $0.contains(rate) }
    }

    /// Asks for `rate`; returns whether the route now runs at it.
    @discardableResult
    public func switchTo(sampleRate rate: Double) -> Bool {
        try? AVAudioSession.sharedInstance().setPreferredSampleRate(rate)
        return abs(sampleRate - rate) < 1
    }

    /// Not reported by iOS.
    public var bitDepth: Int? { nil }

    /// The system's volume is the user's (buttons, Control Center): not set by apps.
    public var volume: Float? { nil }

    public func setVolume(_ volume: Float) {}

    /// No exclusive access on iOS: always this app's, as far as the status goes.
    public var hogOwner: pid_t { ProcessInfo.processInfo.processIdentifier }

    @discardableResult
    public func setExclusive(_ exclusive: Bool) -> Bool { true }
}
#endif
