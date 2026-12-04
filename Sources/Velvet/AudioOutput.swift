import CoreAudio
import SwiftUI
import Observation

struct AudioDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let name: String
    let transport: UInt32

    var symbol: String {
        let n = name.lowercased()
        if n.contains("airpods max") { return "airpods.max" }
        if n.contains("airpods pro") { return "airpods.pro" }
        if n.contains("airpods") { return "airpods" }
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: return "laptopcomputer"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "headphones"
        case kAudioDeviceTransportTypeAirPlay: return "airplay.audio"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return "tv"
        case kAudioDeviceTransportTypeUSB: return "hifispeaker"
        default: return "speaker.wave.2"
        }
    }
}

@MainActor @Observable
final class AudioOutputs {
    static let shared = AudioOutputs()

    var devices: [AudioDevice] = []
    var current: AudioDeviceID = 0
    var volume: Float = 0.5

    var currentSymbol: String {
        devices.first { $0.id == current }?.symbol ?? "airplay.audio"
    }

    init() { reload() }

    func reload() {
        current = Self.defaultOutput()
        devices = Self.allDeviceIDs().compactMap { id in
            guard Self.hasOutput(id), let name = Self.name(id) else { return nil }
            return AudioDevice(id: id, name: name, transport: Self.transport(id))
        }
        volume = Self.volume(current) ?? volume
    }

    func select(_ d: AudioDevice) {
        var id = d.id
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &id)
        reload()
    }

    func setVolume(_ v: Float) {
        volume = v
        // main element if the device has one, otherwise left + right
        for element: UInt32 in [kAudioObjectPropertyElementMain, 1, 2] {
            var value = v
            var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
            guard AudioObjectHasProperty(current, &addr) else { continue }
            AudioObjectSetPropertyData(current, &addr, 0, nil, UInt32(MemoryLayout<Float>.size), &value)
            if element == kAudioObjectPropertyElementMain { break }
        }
    }

    // MARK: core audio plumbing

    private static func allDeviceIDs() -> [AudioDeviceID] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids)
        return ids
    }

    private static func defaultOutput() -> AudioDeviceID {
        var id: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return id
    }

    private static func hasOutput(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size)
        return size > 0
    }

    private static func name(_ id: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &name) == noErr else { return nil }
        return name?.takeRetainedValue() as String?
    }

    private static func transport(_ id: AudioDeviceID) -> UInt32 {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var t: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &t)
        return t
    }

    private static func volume(_ id: AudioDeviceID) -> Float? {
        for element: UInt32 in [kAudioObjectPropertyElementMain, 1] {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
            var v: Float = 0
            var size = UInt32(MemoryLayout<Float>.size)
            if AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &v) == noErr { return v }
        }
        return nil
    }
}

/// volume + output list, shown from the output control
struct AudioOutputPanel: View {
    let outputs = AudioOutputs.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "speaker.fill").font(.system(size: 12))
                Slider(value: Binding(get: { Double(outputs.volume) }, set: { outputs.setVolume(Float($0)) }))
                    .controlSize(.small)
                Image(systemName: "speaker.wave.2.fill").font(.system(size: 12))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider().padding(.horizontal, 10)

            VStack(alignment: .leading, spacing: 2) {
                ForEach(outputs.devices) { d in
                    Button { outputs.select(d) } label: {
                        HStack(spacing: 10) {
                            Image(systemName: d.symbol)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(d.id == outputs.current ? Color.white : Color.primary)
                                .frame(width: 28, height: 28)
                                .background(Circle().fill(d.id == outputs.current ? Color.accentColor : Color.primary.opacity(0.1)))
                            Text(d.name).font(.system(size: 13))
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 3)
                }
            }
            .padding(.vertical, 8)
        }
        .frame(width: 280)
    }
}
