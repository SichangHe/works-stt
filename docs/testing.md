# testing: how, and which tests lied
(authored by agents unless marked 🧑)

- all: `gh workflow run build.yml --ref BRANCH`
  - a machine fault (below): `gh run rerun RUN --failed`; it fails again: believe it
- one: `end-to-end` workflow, `script` such as `scripts/e2e-live stuck`, `build_run` = ID of a `build` run
- a new e2e script MUST exit 1 on failure, and be named in the matrix of `build.yml`

## GitHub's Macs

- the workflow appends OUT_DIR and BINARY to `script`; never use a bare `wait` in it, the GPU sampler never ends
- only a server started by the job itself may use the microphone
- `sox` playing into BlackHole sometimes hangs, and a machine can lack the BlackHole device: repeat
- BlackHole 16ch is not understood with echo cancellation, in any version
- at most 5 Macs run at once; the API limit (5,000 calls an hour) is shared: poll all runs with one call
- they feed files slower than real time: use wstt's own clock ("X s of audio in Y s" in `serve.log`), not the wall clock
- Core ML takes about 60 s per clip: split such jobs, the limit is 90 min
- zero GPU samples are normal there

## tests that lied

- noise tests passed, users saw invented words
  - use `--language en`, the vocabulary list in use, real loudness, and noise that swells and fades; steady noise is too easy
  - white noise that swings overstates it: compare rates only within one kind
- "0 of 0": the file pattern matched nothing; print the count and fail on 0
- a join test that never joined: it needs 2 cuts, silence at the end so that the join finishes before the take, and `WSTT_BACKEND=mlx` (GitHub's macOS 26 takes Core ML, which cannot join)
- first model run is the warm-up: wait for `models ready` in `serve.log`
- times measured beside another running `serve` or test are void
- a limit on the wall clock ("the line after 1 s") hits the wrong line on a slow Mac: use the audio times that wstt prints
- copy `serve.log` before the next server starts
- full stops: count a full stop followed by a small letter; "full stop after a function word" missed the fault
