# CI workflow update for Haas-ja (2026-12-16)

`.github/workflows/build.yml` in this repository has been updated
locally with the two steps below. If pushing the workflow file itself
is blocked by connector permissions, the repository owner applies
this change manually: insert the two steps after "Render app icon"
and before "Install XcodeGen" (any point before the xcodebuild step
works), or replace the whole file with the full updated workflow at
the bottom of this document.

## What changed and why

RingApp now links `libhaas_ffi.a`, the Rust static library wrapping
the vendored haas-core engine (see `Rust/README.md`). The `.a` is not
committed to the repository; CI builds it for `aarch64-apple-ios`
and copies it to the known path `Rust/lib/libhaas_ffi.a`, which
`project.yml` references via `LIBRARY_SEARCH_PATHS` /
`OTHER_LDFLAGS: -lhaas_ffi`. Without these steps the Xcode link
fails with `library 'haas_ffi' not found`.

```yaml
      - name: Install Rust (iOS target)
        uses: dtolnay/rust-toolchain@stable
        with:
          targets: aarch64-apple-ios

      - name: Build Haas FFI staticlib
        env:
          IPHONEOS_DEPLOYMENT_TARGET: "18.0"
        run: |
          cargo build --release --locked \
            --target aarch64-apple-ios -p haas-ffi \
            --manifest-path Rust/Cargo.toml
          mkdir -p Rust/lib
          cp Rust/target/aarch64-apple-ios/release/libhaas_ffi.a Rust/lib/
          ls -lh Rust/lib/libhaas_ffi.a
```

Notes:

- `--locked` builds exactly the dependency versions in
  `Rust/Cargo.lock` (pruned from the upstream Haas-Voice lockfile;
  shared dependency versions unchanged).
- `IPHONEOS_DEPLOYMENT_TARGET=18.0` matches the app deployment
  target in `project.yml`.
- No cargo cache: a clean release build of haas-core + haas-ffi is
  expected to take a few minutes on the macOS runner (measured
  25-47 s on the Linux dev VM for check/build of the same crates).
  Add a cache later only if CI time becomes a problem.
- First CI run is also the first real iOS link test: the Linux dev
  VM can `cargo check --target aarch64-apple-ios` but cannot link
  against the iOS SDK. If the link fails with undefined symbols from
  Rust std, add the named system framework to `project.yml`
  dependencies (Security / CoreFoundation / SystemConfiguration are
  already linked preemptively).

## Full updated workflow

```yaml
name: Build unsigned IPA

# Builds the app on a macOS runner WITHOUT any signing identity and packages
# the .app into an unsigned .ipa (Payload layout). Install via SideStore /
# AltStore (free Apple ID, 7-day resign) like the other home apps.
# NOTE: this workflow only becomes active once this folder lives in its own
# repository (GitHub Actions does not run workflows from subfolders).

on:
  workflow_dispatch:
  push:
    branches: [main]

jobs:
  build:
    runs-on: macos-15
    steps:
      - uses: actions/checkout@v4

      - name: Select newest Xcode
        run: |
          ls /Applications | grep -i xcode || true
          NEWEST=$(ls -d /Applications/Xcode*.app 2>/dev/null | sort -V | tail -1)
          echo "Selecting $NEWEST"
          sudo xcode-select -s "$NEWEST/Contents/Developer"
          xcodebuild -version
          swift --version

      - name: Render app icon
        run: swift Tools/render_icon.swift

      # Haas-ja on-device transcription: build the Rust FFI staticlib
      # for the device target and place it where project.yml links
      # against (Rust/lib/libhaas_ffi.a). Must run before xcodebuild.
      - name: Install Rust (iOS target)
        uses: dtolnay/rust-toolchain@stable
        with:
          targets: aarch64-apple-ios

      - name: Build Haas FFI staticlib
        env:
          IPHONEOS_DEPLOYMENT_TARGET: "18.0"
        run: |
          cargo build --release --locked \
            --target aarch64-apple-ios -p haas-ffi \
            --manifest-path Rust/Cargo.toml
          mkdir -p Rust/lib
          cp Rust/target/aarch64-apple-ios/release/libhaas_ffi.a Rust/lib/
          ls -lh Rust/lib/libhaas_ffi.a

      - name: Install XcodeGen
        run: brew install xcodegen

      - name: Generate project
        run: xcodegen generate

      - name: Build (unsigned, generic iOS device)
        run: |
          xcodebuild \
            -project RingApp.xcodeproj \
            -scheme RingApp \
            -configuration Release \
            -sdk iphoneos \
            -destination 'generic/platform=iOS' \
            -derivedDataPath build \
            CODE_SIGNING_ALLOWED=NO \
            CODE_SIGN_IDENTITY="" \
            CODE_SIGNING_REQUIRED=NO \
            clean build

      - name: Package unsigned IPA
        run: |
          APP=$(find build -name 'RingApp.app' -type d | head -1)
          echo "Packaging $APP"
          rm -rf Payload && mkdir Payload
          cp -R "$APP" Payload/
          zip -r RingApp-unsigned.ipa Payload
          ls -lh RingApp-unsigned.ipa

      - uses: actions/upload-artifact@v4
        with:
          name: RingApp-unsigned-ipa
          path: RingApp-unsigned.ipa
```
