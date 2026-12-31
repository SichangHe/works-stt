# microphones on macOS: what goes wrong and what wstt does
(authored by agents unless marked 🧑)

Found on macOS 26 (GitHub's Macs, virtual BlackHole microphones), December 2026. The code is in `Recorder.swift` (`MicrophoneCapture`), `MicrophoneHub.swift`, `InputDevice.swift`.

- Default input changes while an engine is made (above all with `--device NAME`): `AVAudioEngine.inputNode` asks for the device's format for about 60 s with the engine locked. 6 of 48 starts, default switched 6 times in 2 s. So every engine call runs on its own thread with a limit (open 4 s, 8 s with echo cancellation, others 3 s); a late engine is left behind, its sound dropped, and closed when it returns.
- Echo cancellation can block itself for good (a lock in AudioDSP): 2 times in about 220 switches, once at a take's start. No engine with echo cancellation opens in that process again. After two blocked openings in a row the take ends with its text and `serve` exits when free (`audioIsStuck`, log "macOS audio is stuck in this process"). `WSTT_TEST_STUCK_AFTER=N` imitates it.
- Freeing an engine with voice processing near a device change crashes (`IOUnitPropertyListener`, SIGSEGV). Closed engines are shut down but kept until no device changed for 10 s, after the take. It crashed without voice processing too (`objc_release` under `_dispatch_call_block_and_release`, part `named`, December 30): each take kept its own clock, so an engine of an ended take was freed while the next take's devices changed; now all takes share one clock, and the system's default device counts also for a take with a named device. Freeing after 3 s crashed; keeping all of them blocked macOS for 5 to 15 s.
- Removing the tap while closing crashes: macOS may still deliver sound though the engine says it is not running (`isSink || tap != nullptr`, SIGABRT). The tap stays; its sound is ignored.
- Choosing a device that is not the default posts "settings changed" and stops the engine. A fresh engine gets the same notice, so the same one is started again, at most 3 times.
- A device can change its format between wstt's check and `installTap`, which then raises an Objective-C exception ("format mismatch", SIGABRT); seen once, in 2 full test runs on December 29. Swift cannot catch these: wrap every AVAudioEngine call that can raise in `catchingExceptions`; the microphone is then opened again.
- `AVAudioFormat.streamDescription` of a temporary object is a dead pointer (error -10868); `InputDevice.select` fills in the format by hand.
- macOS's sound system can answer nobody for a while: on December 31 a Mac went to AirPods whose microphone link took 10 s, and every start of sound failed (error 35). wstt sent nothing meanwhile, so its client took it for dead. Now a timer of its own sends silence and prints `mic-wait:` while no sound comes (in standby, silence prints nothing until there is a text to repeat), and questions about the devices wait at most 2 s (`askDevices`). Test: part `blocked`.
- Some devices deliver nothing or exact zeros after a change: wstt opens again after 5 s of exact zeros, then with growing pauses. AirPods gave no exact zeros.
- Switching every 3.5 s can lose a few seconds of sound; every 8 s lost none.
- Not used: `AUAudioUnit.setDeviceID` (silence with voice processing). Fallback if the faults return: an own AUVoiceProcessingIO unit instead of AVAudioEngine.

Without echo cancellation the Mac's own reading voice counts as speech (23 of 23 prompts; with it 0 of 24), so standby then prints no `speech:` lines.

`--audio-to` is as long as the clock at 96, 48 and 44.1 kHz (0.9989 to 1.0007, 57 s takes).

Tests: `scripts/e2e-live`, see [testing.md](testing.md).
