# provenance

- Qwen3-ASR (Alibaba Qwen team): Apache-2.0. https://huggingface.co/Qwen/Qwen3-ASR-1.7B, https://arxiv.org/abs/2601.21337
- Core ML conversion `raymondchins/qwen3-asr-1.7b-coreml`, pinned at commit `09e2ce5602d570e9ffc97e45fb0d9c6dad33bafa` (0.6B: `d77134842e78a651cc01ab50bd8b39c2549f1737`). Apache-2.0; weights are Qwen's, not retrained; converted by Raymond Chin for Speakey. The downloader checks the SHA-256 of each LFS file it downloads against the Hugging Face digest; other files are not hashed, and cached files are matched by size. The runtime pipeline in `Sources/WSTTCore/Qwen3` was written from that model card's description; no Speakey code was used.
- FluidAudio v0.15.6 (Apache-2.0), Swift package dependency, used for speaker diarization and audio resampling. Its diarizer models download at runtime.
- Test audio: LibriSpeech (CC BY 4.0), see `tests/data/README.md`; AMI Meeting Corpus ES2004a (CC BY 4.0, Carletta 2006), downloaded by the diarization check and not stored in this repository.
- MLX conversion `mlx-community/Qwen3-ASR-1.7B-8bit`, used below macOS 26, pinned at commit `a8379a2e2f9e313c9292cdf1af4055ab56d50d55` (0.6B: `89e96d92ba34aca20b3e29fb10cc284097d1219f`). The license of the conversion was not checked; the original weights are Apache-2.0.
- mlx-audio-swift (pinned revision) and mlx-swift (pinned version), Swift package dependencies that run the MLX engine; see `Package.swift`.
- sherpa-onnx static libraries, the keyword spotter's runtime, downloaded at a pinned version and checksum by `scripts/fetch-sherpa`; their C header is vendored in `Sources/CSherpaOnnx/include`.
- Keyword model: sherpa-onnx's streaming Zipformer (GigaSpeech, 3.3M parameters, Apache-2.0), downloaded from the sherpa-onnx GitHub releases and SHA-256 checked.
