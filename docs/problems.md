# problems we had, and what keeps them away
(authored by agents unless marked 🧑)

Read the part you are about to work on. Problems that a test already catches are left out; run the tests: [testing.md](testing.md)

- microphone, device changes, echo cancellation: [microphone.md](microphone.md)
- tests that lied, GitHub's Macs: [testing.md](testing.md)
- build, release, signing, install: [release.md](release.md)

## recognised text

- words nobody said, from noise or silence
  - cause: the model invents text when `--language` is forced; with detection it gave none
    - so the web app and Neovim, which force `en`, saw what our tests did not
  - now: speech detector and loudness limits before the model, second decode without the forced language
  - when you change the gate or the checks: `scripts/e2e-vocabulary` with `PARTS=noise SPOKEN=en`
- the vocabulary list itself comes out as text, on unclear sound
  - now: such text is decoded again without the list; no list under 2.5 s of audio
  - a new kind of hint needs the same check (`SpeechCheckTests`)
- jargon still wrong (Tokyo for Tokio)
  - a sentence about the topic in `vocabulary.txt` helps, as the LAST line: 16 of 24 right, as the first line 6 of 24
  - sound-alikes remain; no replacement rule: the human does not want one
- clips of about 1 s: unreliable, even in another language; unsolved
- people talking nearby are transcribed; unsolved
- full stop where the speaker only paused
  - cause: each segment is decoded alone, and the model ends each with a full stop
  - `record --join` hears neighbours again as one; costs up to about 0.4 s at the end
  - not for hotkey takes: tried, no gain, slower end
- a steady room noise above 0.006 after digital silence never counts as a pause: cuts come only at 20 s; known, left

## clients that read `wstt record`

- a partial is a guess: its last full stop is temporary, its words still change
  - a client that kept a partial as final put full stops into sentences and split off later words
  - only `seg:`, `join:` and the final output stay
- with `--input FILE`, Control-C (SIGINT) ends the take only after the whole file is read; unsolved
- with `--input FILE --standby`, the last live text and `done:` were missing in 3 of 6 runs; unsolved

## the server

- all MLX work stays on the one thread in `MLXEngine.swift`; from several threads Metal aborted on macOS 15
- leave the program with `leaveProcess`, never `exit`: a normal exit while the model works crashed in 20 of 34 quits, with it 0 of 34 (`scripts/e2e-live quit`); `scripts/check` refuses `exit`
- model loading makes no network request once the files are verified; one stalled request held it for over 60 s
- another program's test must not share the human's server: set `WSTT_SOCKET` and a private `HOME`
