# build, release, install: problems and rules
(authored by agents unless marked 🧑)

## release

- order
  - push a branch, `gh workflow run build.yml --ref BRANCH`: builds and runs every test
  - fast-forward `main` to the tested commit; a merge commit is a new, untested one
  - tag `vX`, push the tag; `release.yml` refuses a commit without green `test` and `build` runs
- every failed run mails the human: run `scripts/check` on a Mac first if you have one, push rarely
- each install makes macOS ask for the microphone again, so bundle changes

## build

- build with `scripts/build`; SwiftPM alone cannot compile MLX's Metal shaders
- `mlx-swift` stays pinned with `exact:`; 0.33.1 changed the source that `scripts/build` patches for macOS 14, and the v0.12.5 release failed
- "does not contain a scheme named wstt": Xcode's own hiccup, seen twice in December 2026; `gh run rerun RUN --failed`
- unit tests need Swift 6.2, so macos-26; macos-15 has 6.1
- compiler crash or "unable to type-check" in a closure: write out its parameter and result types, or make it a function
- a type used in a public initializer must be public
- there is no Swift on Linux here: GitHub's Macs are the compiler

## signing

- up to v0.12.18: ad hoc, so each version was a new program to macOS
- after it: `scripts/sign`, one self-signed certificate, valid until 2046
  - key: GitHub secrets `SIGNING_P12_BASE64` and `SIGNING_P12_PASSWORD`; never make a new one while they exist, or macOS asks again
  - it fails instead of falling back to ad hoc
  - not yet seen: that macOS stops asking, from the second such install on
- `security import` needs a key file made with `openssl pkcs12 -legacy`

## install and permission

- "needs Apple Silicon" on Apple Silicon: `uname -m` lies in a Rosetta shell; ask `/usr/sbin/sysctl`, with its full path
- after the human allows the microphone in System Settings: `wstt quit`, so that a fresh server sees it
  - inference: seen in an earlier design, not tested since
- a take that seems to hang may wait for the permission dialog: `serve.log` says so
- `serve.log` holds dictated text: keep it 0600, its folder 0700; never paste it anywhere public
