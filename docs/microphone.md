# microphones on macOS: what goes wrong and what wstt does
(authored by agents unless marked 🧑)

Found on macOS 26 (GitHub's Macs, virtual BlackHole microphones), December 2026. The code is in `Recorder.swift` (`MicrophoneCapture`), `MicrophoneHub.swift`, `InputDevice.swift`.

- Default input changes while an engine is made (above all with `--device NAME`): `AVAudioEngine.inputNode` asks for the device's format for about 60 s with the engine locked. 6 of 48 starts, default switched 6 times in 2 s. So every engine call runs on its own thread with a limit (open 4 s, 8 s with echo cancellation, others 3 s); a late engine is left behind, its sound dropped, and closed when it returns.
- Echo cancellation can block itself for good (a lock in AudioDSP): 2 times in about 220 switches, once at a take's start. No engine with echo cancellation opens in that process again. After two blocked openings in a row the take ends with its text and `serve` exits when free (`audioIsStuck`, log "macOS audio is stuck in this process"). `WSTT_TEST_STUCK_AFTER=N` imitates it.
- Freeing an engine with voice processing near a device change crashes (`IOUnitPropertyListener`, SIGSEGV). Closed engines are shut down but kept until no device changed for 10 s, after the take. Freeing after 3 s crashed; keeping all of them blocked macOS for 5 to 15 s.
- Removing the tap while closing crashes: macOS may still deliver sound though the engine says it is not running (`isSink || tap != nullptr`, SIGABRT). The tap stays; its sound is ignored.
- Choosing a device that is not the default posts "settings changed" and stops the engine. A fresh engine gets the same notice, so the same one is started again, at most 3 times.
- `AVAudioFormat.streamDescription` of a temporary object is a dead pointer (error -10868); `InputDevice.select` fills in the format by hand.
- Some devices deliver nothing or exact zeros after a change: wstt opens again after 5 s of exact zeros, then with growing pauses. Real AirPods gave no exact zeros in 207 segments.
- Switching every 3.5 s can lose a few seconds of sound; every 8 s lost none.
- Not used: `AUAudioUnit.setDeviceID` (silence with voice processing). Fallback if the faults return: an own AUVoiceProcessingIO unit instead of AVAudioEngine.

Without echo cancellation the Mac's own reading voice counts as speech (23 of 23 prompts; with it 0 of 24), so standby then prints no `speech:` lines.

`--audio-to` is as long as the clock at 96, 48 and 44.1 kHz (0.9989 to 1.0007, 57 s takes).

## testing on GitHub's Macs

- The `end-to-end` workflow takes any script and the ID of a `build` run. It runs under `bash -e` and appends arguments to the last line, so end a script with a line `true`; never use a bare `wait`.
- Only a server started by the job itself may use the microphone.
- `sox` playing into BlackHole sometimes hangs, and a machine can lack the BlackHole device: repeat, do not blame wstt. BlackHole 16ch is not understood with echo cancellation, in any version.
- The first model run is the warm-up: wait for `models ready` in serve.log before counting runs.
- At most 5 Macs run at once. The API limit (5,000 calls an hour) is shared: poll all runs with one call.

## on a real Mac

Releases up to v0.12.18 are signed ad hoc, so macOS asks for the microphone again after every install. Bundle changes. Later ones are signed with a fixed self-signed certificate (`scripts/sign`; the key is in the repository's GitHub secrets, valid until 2046), so that macOS can recognise a new version as the same program. Not yet seen: whether the question stops, from the second such install on.
