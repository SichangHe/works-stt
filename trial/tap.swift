// Trial: can a command-line program hear what the Mac plays? Prints callbacks, frames and peak over 4 s.
import AVFoundation
import CoreAudio
import Foundation

func check(_ status: OSStatus, _ what: String) {
    print(what, status == noErr ? "ok" : "error \(status)")
    if status != noErr { exit(1) }
}
final class Tally: @unchecked Sendable { var callbacks = 0, frames = 0, peak: Float = 0 }

setvbuf(stdout, nil, _IONBF, 0)
let tally = Tally()
let description = CATapDescription(monoGlobalTapButExcludeProcesses: [])
description.name = "wstt trial"
description.isPrivate = true
description.muteBehavior = .unmuted
var tap = AudioObjectID(kAudioObjectUnknown)
check(AudioHardwareCreateProcessTap(description, &tap), "create tap")
var address = AudioObjectPropertyAddress(
    mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
var format = AudioStreamBasicDescription()
var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
check(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format), "tap format")
print("rate", format.mSampleRate, "channels", format.mChannelsPerFrame, "bytes per frame", format.mBytesPerFrame)
let aggregate: [String: Any] = [
    kAudioAggregateDeviceNameKey: "wstt trial",
    kAudioAggregateDeviceUIDKey: UUID().uuidString,
    kAudioAggregateDeviceIsPrivateKey: true,
    kAudioAggregateDeviceTapAutoStartKey: true,
    kAudioAggregateDeviceTapListKey: [
        [kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
    ],
]
var device = AudioObjectID(kAudioObjectUnknown)
check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device), "create device")
var proc: AudioDeviceIOProcID?
check(
    AudioDeviceCreateIOProcIDWithBlock(&proc, device, DispatchQueue(label: "tap")) { _, input, _, _, _ in
        tally.callbacks += 1
        for buffer in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)) {
            let samples = UnsafeBufferPointer<Float>(buffer)
            tally.frames += samples.count
            for sample in samples { tally.peak = max(tally.peak, abs(sample)) }
        }
    }, "create reader")
check(AudioDeviceStart(device, proc), "start")
Thread.sleep(forTimeInterval: 4)
AudioDeviceStop(device, proc)
AudioDeviceDestroyIOProcID(device, proc!)
AudioHardwareDestroyAggregateDevice(device)
AudioHardwareDestroyProcessTap(tap)
print("callbacks", tally.callbacks, "samples", tally.frames, "peak", tally.peak)
