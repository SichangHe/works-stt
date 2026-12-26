import CoreAudio
import Foundation

/// The Mac's sound input devices, straight from Core Audio.
enum InputDevice {
    /// The device to record from: the one called `name` while it is connected, else the system's default input.
    static func wanted(named name: String?) -> AudioDeviceID? {
        if let name, let found = all().first(where: { Self.name(of: $0) == name }) { return found }
        return systemDefault()
    }

    static func systemDefault() -> AudioDeviceID? {
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = self.address(kAudioHardwarePropertyDefaultInputDevice)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    static func name(of device: AudioDeviceID) -> String? {
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = self.address(kAudioObjectPropertyName)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr else { return nil }
        return name?.takeRetainedValue() as String?
    }

    /// Every device with an input.
    static func all() -> [AudioDeviceID] {
        var address = self.address(kAudioHardwarePropertyDevices)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &devices) == noErr else { return [] }
        return devices.filter { device in
            var streams = self.address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
            var bytes: UInt32 = 0
            return AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &bytes) == noErr && bytes > 0
        }
    }

    private static func address(
        _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
}

/// Decides when a capture that runs but delivers nothing is opened again. A muted microphone gives exact zeros too, so
/// the pauses grow: 5 s, 10 s, ... 80 s. After 5 minutes in which nothing was reopened they start again at 5 s.
struct DeadCaptureWatch {
    private(set) var pause = 5.0
    private var zerosSince: Double?
    private var reopened = -Double.infinity

    /// `now` in seconds; `zeros`: all samples since the last call were exactly 0. True: open the capture again.
    mutating func check(zeros: Bool, now: Double) -> Bool {
        guard zeros else {
            zerosSince = nil
            if now - reopened > 300 { pause = 5 }
            return false
        }
        let since = zerosSince ?? now
        zerosSince = since
        guard now - since >= pause else { return false }
        zerosSince = nil
        reopened = now
        pause = min(80, pause * 2)
        return true
    }
}
