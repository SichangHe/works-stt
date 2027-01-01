# wstt
(authored by agents unless marked 🧑)

Works STT: command `wstt`, config and runtime files in `~/.config/wstt/` (control socket, `serve.log`; closed to other accounts). Companion: [Works TTS](https://github.com/SichangHe/works-tts) (`wtts`). Formerly `mac-stt` (that command name is no longer installed): `wstt` moves the old `~/Library/Application Support/mac-stt` directory to `~/.config/wstt` on first run, and still reads `MAC_STT_*` environment variables when the `WSTT_*` one is unset. macOS asks for microphone access again after the rename (new app identity `io.github.sichanghe.wstt`).

On-device speech-to-text for Apple Silicon. Bind one command to a key: press once to record, press again to get the text on your clipboard.

## install

```sh
curl -fsSL https://raw.githubusercontent.com/SichangHe/works-stt/main/install.sh | sh
```

The script downloads the latest release, checks its SHA-256, installs `wstt` and `mlx.metallib` in `~/.local/bin`, then runs `wstt setup`, which downloads and verifies the models (about 2.7 GB) and runs one warm-up inference (on Core ML this fills its cache). It needs an Apple Silicon Mac on macOS 14 or newer and no `sudo`. See [requirements](#requirements).

## use

1. Bind `~/.local/bin/wstt toggle` to a key in any hotkey tool. Recipes for Shortcuts, AppleScript, Karabiner-Elements, Hammerspoon, skhd, Raycast, and BetterTouchTool: [docs/key-bindings.md](docs/key-bindings.md).
2. First press: starts recording (a background `wstt serve` starts on demand and keeps the models warm). macOS asks once for microphone access.
3. Second press: stops, transcribes the tail, copies the text to the clipboard, and prints it.

Other commands:

```sh
wstt record                 # one take in this terminal; Control-C finishes; partials on stderr
wstt record --input a.wav   # same pipeline fed from a file at real-time pace
wstt transcribe a.m4a b.wav # files, concurrently
wstt serve --no-clipboard            # server option: keep clipboard untouched
wstt status | stop | quit                # quit exits the server; it also exits by itself after 10 min idle
```

Live transcript: `wstt transcribe` with no files shows the microphone's transcript live in the terminal, one line per speaker. Keys: space pauses and resumes, `c` copies the text since the previous copy, `a` copies the whole transcript, `q` quits and prints the transcript.

Keywords: during `wstt record`, an on-device spotter prints `kws: WORD t=SECONDS` on stderr when it hears ATTENTION, POTATO, TOMATO, or TORNADO. `--no-kws` turns it off; `--keywords FILE` (default `~/.config/wstt/keywords.txt` when it exists) and `--kws-threshold` (default 0.25) change it. `setup` downloads its 18 MB model to `$XDG_CACHE_HOME/wstt/kws`, else `~/.cache/wstt/kws`.

One copy of the models: `toggle`, `record`, and `transcribe` all run inside the one background `wstt serve`, which starts on demand. A command asking for a different `--model` or `--compute` than the running server fails with a message; `wstt quit` first.

Second server: set `WSTT_SOCKET=/path/x.sock` for both the server and its clients to run an independent `wstt serve` on that socket (log `/path/x.log`), e.g. for a background service that must never share a server with your live `wstt record`. Unset, the default `~/.config/wstt/control.sock` is used.

Common options: `--diarize` (speaker labels; off by default), `--no-clipboard`, `-o FILE`, `--language en` (default: detect), `--model 1.7b|0.6b`.

## how it works

- Model: Qwen3-ASR 1.7B (Alibaba Qwen team, Apache-2.0), in a Core ML conversion by Raymond Chin pinned by commit. See [docs/model-choice.md](docs/model-choice.md) for the leaderboard evidence and the risks of that choice.
- Vocabulary: put names and jargon the model gets wrong (`Tokio`, `jemalloc`), one per line, in `~/.config/wstt/vocabulary.txt`. They are given to the model as a hint, up to 600 characters, for audio of 2.5 s or longer (Core ML also leaves them out when a segment leaves no room); edits apply at once.
- Echo cancellation: `wstt record` (what hands-free control uses) and the live `wstt transcribe` capture through Apple's voice-processing I/O, which subtracts what the Mac is playing (e.g. text-to-speech). Hotkey takes (`toggle`/`start`) skip it: turning it on takes about 2 s on a MacBook Pro, so they start in under 0.2 s instead. A hotkey take started while `record` runs shares its capture, echo cancellation included; the other way round, `record` or live `transcribe` started during a hotkey take goes without it. Set `WSTT_NO_AEC=1` in the environment of `wstt serve` (or of the command that starts it) to turn it off. Not exercised by CI (no speakers); the fake-microphone file input bypasses it.
- Capture never waits for inference. The capture callback copies buffers into a bounded queue; one consumer resamples to 16 kHz and appends to a session. If the queue ever fills, the take ends and keeps the audio up to there; `serve.log` says so.
- `wstt record --join` also prints `join: FIRST LAST TEXT`: neighbouring segments (numbers as in `seg:`) heard again as one recording of up to 20 s (two long neighbours: up to 28 s), because the model ends every segment with a full stop, also where you only paused to think. While you talk on, a later line covers more segments from the same FIRST (`join: 0 1`, then `join: 0 2`) and replaces the earlier one; a silent segment, a spotted word (`kws:`), two neighbours longer than 28 s together, or hearings that do not fit together begin a new FIRST. `wstt transcribe FILE --background` hears up to 30 s the same way. Both let all other work go first at every step, and need the MLX engine. A recording of only a filler or the name of a sound (`Okay.`, `Cough.`) gives no text there. While a join runs, live partial text is refreshed less often (a second between two decodes), or the join would never end.
- Streaming: the session cuts audio into segments at a pause (after 8 s) or at the quietest point before a length limit, and transcribes each segment in the background while you keep talking. `transcribe FILE` cuts at a pause only after 20 s. A pause is judged against the loudness of the speech around it, so quiet microphones work too; `serve.log` has one line of loudness numbers per live segment. In silence, and in sound that a small speech detector (Silero VAD) does not take for speech, the model does not run: `record` prints the last partial again, unchanged, about every 0.75 s, and a silent piece becomes an empty segment. The limit is 30 s for hotkey takes (`toggle`/`start`) and `transcribe FILE`, and 20 s for every `record` take, including `record --input` and the live `wstt transcribe`. In `record` takes, a segment that waited over 4 s for the model is dropped, so the text keeps up with the newest speech; the newest speech, and the segment cut when you stop, are always kept. When decoding keeps up, only the last segment remains when you stop, so without `--diarize` the wait does not grow with total speech length; `--diarize` transcribes segments with several speakers again after you stop.
- `wstt record --no-model` listens without the large model, for a client that has the speech transcribed elsewhere: only `kws:` lines, `speech: start SECONDS` / `speech: end SECONDS` (as in standby), `--audio-to PIPE` and `--device`. It prints no text and no `done:` lines, and works without the large model's download. If it starts `serve`, the large model is not loaded; a hotkey take loads it when it needs it, and it leaves memory again after 10 minutes without use. `wstt quit` first if a `serve` with the model is already running and you want its memory back at once.
- `wstt record --standby ATTENTION,TORNADO` rests the speech model until the keyword spotter hears one of the words. It prints `mode: live SECONDS` or `mode: standby SECONDS` at the start, at each change and after each command; `live` starts 1.5 to 3 s before the word, at the quietest moment. Commands are lines on stdin: `live` (from about 1 s before now) and `standby SECONDS`, where SECONDS is the `t=` of the newest `kws:` line the client has handled (0 for none): if a listed word came later, the model stays awake. wstt never goes back to standby by itself. In standby `speech: start SECONDS` and `speech: end SECONDS` follow a small speech detector (Silero VAD; loudness until its model is downloaded); live takes without echo cancellation print none, as the Mac's own voice would count. In standby the last partial is repeated every 5 s. `done: SECONDS` says that everything said before that second of the take is in the text printed so far, or had no words; it never goes back, and comes after each `mode: live`, each model run and each `seg:`, and in silence at least once a second while the model is awake. In such a take no speech is dropped for being late (other `record` takes drop a segment that waited over 4 s); a segment whose decoding failed twice is told as `lost: FROM TO` before the `done:` that passes it. Without the spotter's model it stays live.
- The microphone: a take follows the Mac's input device. When the default input changes, a device stops, or it delivers nothing, wstt opens the microphone again within the same take, and the time without it becomes silence. `record --device NAME` prefers the device of that name while it is connected; `--device default` follows the default. With either, `mic: NAME SECONDS` is printed at the start and at each change. While no sound comes, e.g. because the microphone is being opened again, `mic-wait: SECONDS` is printed every 2 to 3 s; after 60 s the take ends. `record --audio-to PIPE` also writes the sound (16 kHz mono, 16-bit little endian) to a named pipe; without a reader it is dropped.
- Partial text from the current unfinished segment is refreshed at most every 0.75 s (less often when decoding is slow).
- A new take can start while the previous one is still being transcribed.
- Speakers (`--diarize`, off by default): FluidAudio's diarizer runs in 10 s chunks during recording. A segment with one speaker is labeled directly; a segment with a speaker change is re-transcribed per speaker turn.
- Compute: the audio encoder is configured for CPU and Neural Engine, the int8 decoder for CPU and GPU (Core ML state holds the KV cache). This is a configuration. Neural Engine and GPU placement were not observed; see [docs/evidence.md](docs/evidence.md).

## requirements

- Apple Silicon Mac, macOS 14 or newer. The engine depends on the macOS version (`WSTT_BACKEND=coreml|mlx` overrides; `coreml` needs macOS 15):
  - macOS 26 or newer: Core ML (`raymondchins/qwen3-asr-*-coreml`). On macOS 26.7 it loaded in seconds.
  - macOS 14 and 15: MLX on the GPU (`mlx-community/Qwen3-ASR-*-8bit`). Core ML's stateful decoder needs macOS 15, and on a hosted macOS 15.8 runner its first compile did not finish in 7 minutes.
  - macOS 14 is untested on real hardware: GitHub has no hosted macOS 14 Apple Silicon runners. The MLX path was tested on hosted macOS 15 runners, and the binary's minimum OS is 14.0.
- Cost in memory, GPU and CPU: at the end of `wstt help`.
- About 3 GB of disk for models, stored in the standard Hugging Face hub cache so other apps can share them: `$HF_HUB_CACHE`, else `$HF_HOME/hub`, else `$XDG_CACHE_HOME/huggingface/hub`, else `~/.cache/huggingface/hub`, as `models--raymondchins--qwen3-asr-<size>-coreml` (Core ML) or `models--mlx-community--Qwen3-ASR-<SIZE>-8bit` (MLX), each with `{blobs,snapshots/<commit>,refs}`. An existing copy of the pinned commit is reused; files that are missing or of the wrong size are fetched, and each downloaded LFS file is SHA-256 checked. (FluidAudio stores its diarizer models itself; `setup` downloads them too, though only `--diarize` uses them.)

## measured results

Device changes and the macOS faults behind them: [docs/microphone.md](docs/microphone.md).

See [docs/evidence.md](docs/evidence.md). Except for the M3 numbers, everything there came from GitHub-hosted virtual Macs, which have no physical microphone and may not expose the Neural Engine or a real GPU; absolute speed there is not representative of a physical Mac.

## development

```sh
swift build -c release && swift test
scripts/e2e out-dir     # end-to-end run on Apple Silicon macOS (downloads models)
```

Code is in `Sources/WSTTCore` (`Qwen3/` holds the model pipeline). Third-party provenance: [docs/provenance.md](docs/provenance.md).

## license

[UPL-1.0](LICENSE). The models have their own licenses; see [docs/provenance.md](docs/provenance.md).
