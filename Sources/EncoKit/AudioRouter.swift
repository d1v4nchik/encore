import CoreAudio
import Foundation
import Observation

/// One audio device as Core Audio reports it.
public struct AudioDevice: Identifiable, Hashable, Sendable {
    public let id: AudioObjectID
    public let uid: String
    public let name: String
    public let hasInput: Bool
    public let hasOutput: Bool
    public let transport: UInt32

    public var isBluetooth: Bool {
        transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }
    public var isBuiltIn: Bool { transport == kAudioDeviceTransportTypeBuiltIn }

    public var symbol: String {
        if isBluetooth { return "earbuds" }
        if isBuiltIn { return "laptopcomputer" }
        if transport == kAudioDeviceTransportTypeUSB { return hasInput ? "mic" : "hifispeaker" }
        if transport == kAudioDeviceTransportTypeHDMI || transport == kAudioDeviceTransportTypeDisplayPort { return "display" }
        if transport == kAudioDeviceTransportTypeAirPlay { return "airplayaudio" }
        return hasInput ? "mic" : "speaker.wave.2"
    }
}

/// Lists audio devices, switches the Mac's default input/output, and (optionally) keeps the
/// microphone off the earbuds.
///
/// When Bluetooth earbuds connect, macOS also makes their microphone the default input. Any
/// app that then listens (Siri, a call app, a browser tab…) flips the earbuds into the
/// hands-free profile, and music drops to mono "phone call" quality. With
/// `keepMacMicrophone` on, Encore moves the input straight back to the Mac's microphone.
@MainActor
@Observable
public final class AudioRouter {
    public private(set) var outputs: [AudioDevice] = []
    public private(set) var inputs: [AudioDevice] = []
    public private(set) var defaultOutput: AudioObjectID = 0
    public private(set) var defaultInput: AudioObjectID = 0

    public var keepMacMicrophone: Bool {
        didSet {
            UserDefaults.standard.set(keepMacMicrophone, forKey: Self.keepKey)
            if keepMacMicrophone { allowEarbudsMic = false; enforce() }
        }
    }

    /// Bluetooth addresses (any case, "-" or ":" separated) and names of the earbuds whose
    /// microphone should not become the default input.
    @ObservationIgnored public var earbuds: () -> [(address: String, name: String)] = { [] }

    @ObservationIgnored private var allowEarbudsMic = false   // user picked the earbuds' mic on purpose
    @ObservationIgnored private var listening = false
    @ObservationIgnored private let log = EncoreLog.shared

    private static let keepKey = "keepMacMicrophone"
    private static let preferredInputKey = "preferredInputUID"

    public init() {
        UserDefaults.standard.register(defaults: [Self.keepKey: true])
        keepMacMicrophone = UserDefaults.standard.bool(forKey: Self.keepKey)
    }

    // MARK: Public

    public func start() {
        refresh()
        enforce()
        guard !listening else { return }
        listening = true
        for selector in [kAudioHardwarePropertyDevices,
                         kAudioHardwarePropertyDefaultInputDevice,
                         kAudioHardwarePropertyDefaultOutputDevice] {
            var address = Self.address(selector)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.refresh()
                    self.enforce()
                }
            }
        }
    }

    public var currentOutput: AudioDevice? { outputs.first { $0.id == defaultOutput } }
    public var currentInput: AudioDevice? { inputs.first { $0.id == defaultInput } }

    public func selectOutput(_ id: AudioObjectID) {
        guard id != defaultOutput else { return }
        setDefault(kAudioHardwarePropertyDefaultOutputDevice, id)
        // Alerts and UI sounds follow, like picking an output in Control Center.
        setDefault(kAudioHardwarePropertyDefaultSystemOutputDevice, id)
    }

    public func selectInput(_ id: AudioObjectID) {
        guard let device = inputs.first(where: { $0.id == id }) else { return }
        if isEarbudsMic(device) {
            // An explicit choice: respect it until the earbuds disconnect.
            allowEarbudsMic = true
        } else {
            allowEarbudsMic = false
            UserDefaults.standard.set(device.uid, forKey: Self.preferredInputKey)
        }
        if id != defaultInput { setDefault(kAudioHardwarePropertyDefaultInputDevice, id) }
    }

    public func isEarbudsMic(_ device: AudioDevice) -> Bool {
        guard device.hasInput, device.isBluetooth else { return false }
        let uid = Self.normalized(device.uid)
        return earbuds().contains { buds in
            uid.hasPrefix(Self.normalized(buds.address)) || device.name == buds.name
        }
    }

    // MARK: Core Audio

    private func refresh() {
        let all = Self.deviceIDs().compactMap(Self.device)
        let outs = all.filter(\.hasOutput)
        let ins = all.filter(\.hasInput)
        if outs != outputs { outputs = outs }
        if ins != inputs { inputs = ins }
        let dOut = Self.defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
        let dIn = Self.defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
        if dOut != defaultOutput { defaultOutput = dOut }
        if dIn != defaultInput { defaultInput = dIn }

        // Earbuds gone → the next connection gets the Mac-mic treatment again.
        if !inputs.contains(where: isEarbudsMic) { allowEarbudsMic = false }
        // Remember the user's own non-earbuds microphone choice (e.g. a USB mic).
        if let current = currentInput, !isEarbudsMic(current), !current.isBluetooth {
            UserDefaults.standard.set(current.uid, forKey: Self.preferredInputKey)
        }
    }

    /// If the default input just became the earbuds' microphone, move it back.
    private func enforce() {
        guard keepMacMicrophone, !allowEarbudsMic,
              let current = currentInput, isEarbudsMic(current),
              let target = preferredInput else { return }
        log("Microphone moved from \(current.name) back to \(target.name)")
        setDefault(kAudioHardwarePropertyDefaultInputDevice, target.id)
    }

    private var preferredInput: AudioDevice? {
        let saved = UserDefaults.standard.string(forKey: Self.preferredInputKey)
        return inputs.first { $0.uid == saved && !isEarbudsMic($0) }
            ?? inputs.first { $0.isBuiltIn }
            ?? inputs.first { !$0.isBluetooth }
    }

    private func setDefault(_ selector: AudioObjectPropertySelector, _ id: AudioObjectID) {
        var address = Self.address(selector)
        var device = id
        let status = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                                UInt32(MemoryLayout<AudioObjectID>.size), &device)
        if status != noErr { log("Couldn't switch audio device (\(status))") }
        refresh()
    }

    // MARK: Helpers

    private static func normalized(_ s: String) -> String {
        s.uppercased().replacingOccurrences(of: ":", with: "-")
    }

    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func deviceIDs() -> [AudioObjectID] {
        var address = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func defaultDevice(_ selector: AudioObjectPropertySelector) -> AudioObjectID {
        var address = address(selector)
        var id: AudioObjectID = 0
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        return id
    }

    private static func device(_ id: AudioObjectID) -> AudioDevice? {
        if uint32(id, kAudioDevicePropertyIsHidden) == 1 { return nil }
        let uid = string(id, kAudioDevicePropertyDeviceUID) ?? ""
        if uid.hasPrefix("CADefaultDeviceAggregate") { return nil }   // Core Audio's private helpers
        let hasIn = streamCount(id, kAudioObjectPropertyScopeInput) > 0
        let hasOut = streamCount(id, kAudioObjectPropertyScopeOutput) > 0
        guard hasIn || hasOut else { return nil }
        return AudioDevice(id: id, uid: uid, name: string(id, kAudioObjectPropertyName) ?? "Audio Device",
                           hasInput: hasIn, hasOutput: hasOut,
                           transport: uint32(id, kAudioDevicePropertyTransportType) ?? 0)
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard withUnsafeMutablePointer(to: &value, { ptr in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, ptr)
        }) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private static func uint32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func streamCount(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
        var address = address(kAudioDevicePropertyStreams, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr else { return 0 }
        return Int(size) / MemoryLayout<AudioStreamID>.size
    }
}
