# iOS Rewrite Notes

- Home overview replaces the welcome page on iOS: account switcher,
  Purchased / TestFlight segmented control, searchable app list,
  Demo Mode redaction.
- Settings gains an Anisette Servers page (SideStore-style remote
  `servers.json`, tap to switch, no latency probing, Reset adi.pb).
- TestFlight detail page follows the native grouped-card layout.
- Purchased, TestFlight, and the modern device-proof pipeline are
  protocol join points (`StorePipeline.swift`); implementations land
  separately. Placeholder services error instead of fabricating data.
