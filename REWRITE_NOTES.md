# iOS Rewrite Notes

- Home overview replaces the welcome page on iOS: account switcher,
  Purchased / TestFlight segmented control, searchable app list,
  Demo Mode redaction.
- Settings gains an Anisette Servers page (SideStore-style remote
  `servers.json`, tap to switch, no latency probing, Reset adi.pb).
- TestFlight detail page follows the native grouped-card layout.
- Purchased and the modern device-proof pipeline are protocol join
  points (`StorePipeline.swift`); implementations land separately.
  Placeholder services error instead of fabricating data.

## TestFlightKit port (iPadn, GPL-2.0)

- `Asspp/Backend/TestFlightKit/` is ported from iPadn's
  TestFlightKit (https://github.com/mengangs/ipadn by mengangs,
  GPL-2.0), replacing the clean-room `TestFlightClientService`
  (whose authenticate call Apple answered 401) as the default
  `TestFlightService` in `HomeStore` / `DownloadCoordinator`.
  The old client remains in the tree unwired, for reference.
  Because the ported code is GPL-2.0, the combined work is
  distributed under GPL-2.0: `LICENSE` holds the full GPL-2.0
  text and `NOTICE.md` retains the original Asspp MIT notice.
- Ported: TFLogin, TFAPI, TFProducts, TFDownload, TFProtocol,
  TFNetwork, TFGSA, TFSINF, TFTransfer, TFZipReader, TFIcon,
  TFBundleName, TFInvariants, TFStoreCapture, AccountScope,
  StoreContextBuilder. Not ported: SigningCapability (FairPlay
  App Group staging; Asspp has no such group, so AccountScope
  always uses Application Support) and iPadn's SAPSigner wasm.
- AppleAuth dependency: TFLogin/TFAPI/TFDownload imported
  `AppleAuth`, a native module that is not part of the reference
  repository. Its surfaces were adapted, not copied:
  - GSA `Device` login / PET / Mac store exchange: replaced by
    Asspp's Rust store core session export
    (`StoreCoreService.restoreSession` + `storeSession`), seeded
    into `TFStoreCapture` / `StoreContextBuilder` exactly where
    iPadn seeded its wire capture. The strict ten-cookie
    whitelist (incl. `mz_at_ssl-<dsid>`) and AMD-M requirement
    are kept, so a partial exported jar fails naming the missing
    cookies instead of 401ing opaquely.
  - `StoreSupport.generateKBSync`: no equivalent is exported by
    the Rust core yet, so install requests go without kbSync
    (`TFKBSync` in TFStoreSupport.swift) and Apple's response is
    surfaced verbatim. Exporting kbSync from the core is the
    follow-up that closes this.
  - `StoreSupport.unwrapTestFlight` (dpInfo transport decipher)
    and the `tf_*` C zip shims: SINF splice is reimplemented in
    pure Swift (`TFZipAppender`, ZIP64 refused loudly); a build
    whose metadata carries `dpInfo` throws naming the missing
    native unwrap, while the plain-zip variant downloads end to
    end through TFTransfer + TFSINF.
- Downloads return `Documents/TestFlight/<bundle>/<buildId>/<bundle>.ipa`
  with SINF injected, handed to `DownloadCoordinator` like store
  downloads. UI strings stay zh-Hans where the kit surfaces them.
