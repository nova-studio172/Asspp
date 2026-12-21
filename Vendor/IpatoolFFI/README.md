# ipatool-rs integration

Asspp's modern store pipeline (sign-in, purchased library, IPA
download) is powered by [ipatool-rs](https://github.com/Kosthi/ipatool-rs)
by Kosthi, MIT-licensed (see `LICENSE-ipatool-rs`), integrated via
UniFFI. Thank you to its author and contributors.

- Pinned upstream: tag `v0.5.1`.
- `Vendor/ipatool-session-export.patch` adds one FFI method,
  `export_store_session`, exposing the active account's store
  session (dsid, store front, cookies, password token, AMD proof)
  to the host app for TestFlight and account bridging. It is not
  upstream; keep it minimal and rebase on version bumps.
- Swift bindings live in `Asspp/Backend/IpatoolFFI/` and are
  regenerated in CI from the patched core, so the vendored copy may
  lag the patch. CI (Codemagic, see `codemagic.yaml`) clones
  ipatool-rs, applies the patch, builds Unicorn-TCI + the FFI
  static lib for `aarch64-apple-ios`, copies `libipatool_ffi.a` and
  `libunicorn.a` into `Vendor/IpatoolFFI/lib/` (not in git), and
  overwrites the bindings before `xcodebuild`.
- Linker settings are in `Configuration/Base.xcconfig`
  (`iphoneos` SDK only; macOS/simulator builds exclude the
  bindings and use a stub that throws a clear error).
- No Apple binaries are bundled. On first sign-in the core
  downloads Apple signing components from Apple's public servers
  into the app cache and verifies them by pinned SHA-256.
