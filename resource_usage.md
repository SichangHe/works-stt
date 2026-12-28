# resource usage
(authored by agents unless marked 🧑)

🧑 "Cache this check in `resource_usage.md` in each repo with a check date/commit."

Checked 2026-12-23 at commit `b09088b` by reading `Sources`, `Tests`, `scripts`, and `install.sh`. Nothing was built, run, or measured. Figures below are sizes computed from the code or claims found in it. Third-party libraries were not read.

## CPU, GPU, Neural Engine

- recognition
  - Core ML (`CoreMLEngine`), default `--compute ane`: encoder on CPU and Neural Engine, decoder on CPU and GPU
  - MLX (`MLXEngine`): GPU; `WSTT_MLX_DEVICE=cpu` forces CPU
  - mel features on CPU (`Qwen3Mel`)
- main repeated load while recording: partial text re-decodes the whole unfinished segment (up to 20 s for `record`, 30 s for `toggle`), at most every 0.75 s (`Qwen3Session.startPartial`)
- keyword spotter (`record` only): one thread; the code comment says about 2% of a core, `KeywordDetectorTests` requires under 10%
- newer measured costs (v0.12.17, v0.12.18): end of `wstt help`, docs/evidence.md
- idle `serve`: a 30 s timer; exits after 600 s with no take, job, or command (`DictationService.exitIfIdle`); a take left recording keeps it alive

## RAM

- `serve` keeps the recognition model loaded until it exits; Core ML maps the embedding table from disk; no resident size is recorded here
- bounded queues: 64 capture buffers (`MicrophoneCapture`), 64 chunks per take (`MicrophoneHub`)
- `--diarize` takes keep all audio, about 230 MB per hour (`Qwen3Session.keepAudio`); the diarizer queue holds up to 360 chunks of 10 s, about 230 MB (`DictationTake`)
- segments waiting for the model keep their audio; `toggle` takes never drop them, so a slow model grows this without limit
- `transcribe FILE...` loads all files at once, each as 16 kHz floats plus a copy of each segment not yet decoded, about 450 MB per hour of audio at worst (`transcribeFile`)

## disk writes

- models, once
  - recognition model in the Hugging Face hub cache, about 2.7 GB by the README (`Qwen3Assets`)
  - keyword model, 18 MB download, unpacked in `~/.cache/wstt/kws` (`KeywordAssets`)
  - diarizer models where FluidAudio puts them
- `serve.log`, in `~/.config/wstt` or next to `WSTT_SOCKET`
  - emptied each time a `wstt` command starts the server (`ControlClient.launchServer`)
  - every partial of a `toggle` take logs the whole transcript so far, so it grows with the square of take length; the final transcript is logged too
- two indicator sounds, once, in the user cache directory (`Earcon`)
- the `-o` file when asked
- `install.sh`: a temporary directory that it removes, then `wstt` and `mlx.metallib` in `~/.local/bin`
- no code in `Sources` writes recorded audio
- development: `scripts/fetch-sherpa` fills `.sherpa`; `scripts/build` writes `.xcbuild` and `dist`; `swift test` writes `.build` and downloads the keyword model

## network

- Hugging Face: a file listing and up to 4 parallel downloads, only while the cached model is not verified (`Qwen3Assets.ensure`)
- GitHub: keyword model, on `setup` or in the background when a `record` take finds it missing
- FluidAudio downloads diarizer models on `setup` and for `--diarize`
- `install.sh`, `scripts/fetch-sherpa`, and Swift package resolution download from GitHub
- the control socket is a local Unix socket; no code in `Sources` sends audio or text off the machine
