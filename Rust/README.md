# Rust: Haas-ja on-device transcription

On-device Japanese speech recognition for RingApp, used as offline
insurance when both iOS Speech and Kanaria (K70) hear nothing, or as
the Haas-only transcription route. Swift side:
`Sources/RingApp/HaasTranscriber.swift`.

## Layout

- `haas-core/` — inference engine, **vendored verbatim** from
  Haas-Voice (`github.com/yebisu0529-ship-it/Haas-Voice`, commit
  `da19dd1`, path `source/crates/haas-core`, Apache-2.0). No local
  modifications; `diff -r` against upstream at that commit is empty.
  API used: `HaasModel::load(path)` and
  `transcribe_pcm16k(&[f32]) -> TranscribeResult { text, .. }`.
- `haas-ffi/` — RingApp's own thin C FFI wrapper (`staticlib`,
  `libhaas_ffi.a`): `haas_load` / `haas_transcribe` /
  `haas_free_string` / `haas_free`, declared in
  `haas-ffi/include/haas.h`, exposed to Swift as module `HaasFFI`
  via `haas-ffi/include/module.modulemap`. Every entry point is
  null-safe and guarded by `catch_unwind`.
- `Cargo.toml` / `Cargo.lock` — workspace. The lockfile was copied
  from upstream and pruned by cargo to this workspace's members
  (haas-cli/haas-jni and their deps dropped; shared dependency
  versions unchanged). Release profile matches upstream
  (`panic = "unwind"` is required by the FFI guard).
- `lib/` — build output location for `libhaas_ffi.a` (gitignored).
  CI builds it and copies it here before `xcodebuild`;
  `project.yml` links against this path. See `CI-UPDATE.md`.
- `LICENSE-Apache-2.0.txt`, `MODEL-NOTICE.txt`,
  `RUST-DEPENDENCIES-NOTICE.txt` — upstream license/attribution
  files, copied from `licenses/` in the Haas-Voice repository.

## Model

Not in the repository. The app downloads
`haas-ja-ternary.safetensors` (174,627,045 bytes) from Hugging Face
(`StudioYebisu-ship-it/Haas-ja-v1.0-Ternary`, resolve/main — the same
URL as the Android app) in Settings, verifies SHA-256
`d213d05ce39b86a345ed165eec036d3620b040c0945ca66508297b98d3b5d84f`,
and stores it in Application Support excluded from backup.
Attribution: original Haas-ja-v1.0 by Third Intelligence; ternary
quantized derivative by Studio Yebisu; both Apache-2.0 (see
`MODEL-NOTICE.txt`). The Settings screen carries the same
attribution in its footer.

## Build

```sh
# Host check / tests (any platform)
cargo check --workspace
cargo test -p haas-ffi

# iOS device staticlib (CI does this; see CI-UPDATE.md)
rustup target add aarch64-apple-ios
IPHONEOS_DEPLOYMENT_TARGET=18.0 cargo build --release --locked \
  --target aarch64-apple-ios -p haas-ffi
mkdir -p lib
cp target/aarch64-apple-ios/release/libhaas_ffi.a lib/
```

A local Xcode build without `lib/libhaas_ffi.a` fails at link time;
build it first (macOS) as above.

## Updating haas-core

1. Take the new upstream `source/crates/haas-core` and replace
   `haas-core/` wholesale (keep it unmodified; put RingApp changes
   in `haas-ffi/` instead).
2. Copy the new upstream `source/Cargo.lock` over `Cargo.lock` and
   run `cargo check --workspace` to prune it to this workspace.
3. Refresh the license/notice copies if upstream changed them.
4. Update the commit hash in this file, `haas-ffi/include/haas.h`,
   `haas-ffi/src/lib.rs` (module docs) and the repository `NOTICE`.
5. If the model file changed, update URL/size/SHA-256 in
   `HaasTranscriber.swift` together — never one without the others.
