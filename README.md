# Asspp Remastered Version

**The Ultimate Multi-Region App Store Manager.**

Asspp is a powerful client designed for users who need to manage **multiple Apple IDs** across **different countries and regions**. Switch stores instantly, download apps from anywhere, and manage your IPA library—all without logging out of your device.

[简体中文 🇨🇳](./Resources/i18n/zh-Hans/README.md)

![Preview](./Resources/Screenshots/Apptisan_Asspp.png)

## ✨ Why Asspp?

- **🌍 Multi-Region Access**: Browse and search the US, Japan, China, or any other App Store region seamlessly. No more switching system accounts just to check an app.
- **👥 Multi-Account Support**: Add unlimited Apple IDs. Asspp automatically uses the correct account for the store you are browsing.
- **📦 IPA Management**: Download official, signed IPAs directly from Apple's servers for backup or sideloading.
- **⏪ History Versions**: Need an older version of an app? Asspp makes it easy to find and download previous releases.
- **📱 Cross-Platform**: Native experience on both **iOS** and **macOS**.

## 📥 Installation

### iOS

#### Option 1: Auto-Build & Sign (Recommended)

Fork this repository to automatically build and sign the app with your own developer certificate. This gives you a permanent **OTA installation link** that stays up-to-date with the latest changes.

👉 **[Setup Guide](./Resources/Document/FORK_AUTOBUILD_GUIDE.md)**

#### Option 2: Manual Install

1.  Download the latest `.ipa` from [Releases](https://github.com/nova-studio172/Asspp/releases).
2.  Sign and install using your preferred tool (e.g., SideStore, AltStore, TrollStore, or other signing service).

### macOS

1.  Download the latest `.zip` from [Releases]([https://github.com/Lakr233/Asspp/releases](https://github.com/nova-studio172/Asspp/releases)).
2.  Unzip and move `Asspp.app` to your Applications folder.
3.  **First Run and Trusting the App (Recommended)**:
    1.  Try double-clicking to open the app. If you see "App can’t be opened because the developer cannot be verified" or a similar message:
        - In Finder, locate `Asspp.app`, **Control-click** (or right-click) the app and choose **Open**, then click **Open** again in the dialog. This will create a one-time trust exception for the app.
    2.  If Control-clicking does not work or the app is still blocked:
        - Open **System Settings** -> **Privacy & Security** (or System Preferences -> Security & Privacy on older macOS). In the General/Security section, look for the blocked app and click **Open Anyway** or **Allow**. You may need to enter an administrator password.
    3.  Recommendation: Download from this repository's Releases and verify the release details to ensure the source is trusted before trusting and opening the app.

    > These steps follow macOS Gatekeeper practices and help minimize security risks while allowing you to run unsigned or self-signed apps.

## 🛠 Requirements

- **iOS**: iOS 17.0 or later.
- **macOS**: macOS 15.0 or later.
- **Apple ID**: Required to communicate with App Store APIs.

## 🚨 Special Notice

Asspp utilizes the same underlying communication protocol as `ipatool`. According to community speculation (unverified), previous outages of this protocol were likely caused by:
1. Widespread usage triggering Apple's risk control mechanisms.
2. Protocol modifications following the patching of an iCloud security vulnerability.
3. Adjustments to Apple's front-end gateways, which now enforce stricter traffic allocation and request validation.

Given the increasingly strict management of these APIs, **if the protocol becomes invalid again in the future, this project may not be able to provide further fixes.**

**⚠️ Important Security Warnings:**
1. **Protect your GUID:** Please treat your device GUID as a highly sensitive password. Never share or leak it to anyone.
2. **Do NOT use your primary Apple ID:** We strongly advise using a secondary or burner account with this tool. If your account is banned by Apple, it could potentially result in an unremovable Activation Lock on your device (while there are no confirmed cases of this happening yet, we cannot make any guarantees).

## ⚠️ Disclaimer

This project is for educational and research purposes only. It is not affiliated with Apple Inc. Use at your own risk.

## 🥰 Acknowledgments

- [Asspp](https://github.com/Lakr233/Asspp) by Lakr233 — the original upstream project this fork builds on.
- [ipatool](https://github.com/majd/ipatool) by majd — reference for the modern App Store authentication and store flow (v2.8.x).
- [ipatool-rs](https://github.com/Kosthi/ipatool-rs) by Kosthi — MIT-licensed Rust core integrated via UniFFI for modern store sign-in (SAP + Store ADI device proof), purchased-library sync, and IPA download. Thank you for making this possible on iOS.
- [SideStore](https://github.com/SideStore/SideStore) and the [Anisette server list](https://github.com/SideStore/anisette-servers) — reference for the remote `servers.json` format and `adi.pb` provisioning behaviour.
- [iPadn](https://github.com/mengangs/ipadn) by mengangs — the TestFlightKit module under `Asspp/Backend/TestFlightKit/` is ported from iPadn's TestFlightKit (GPL-2.0) with adaptations for Asspp's store-session bridge; iPadn is also the reference for Purchased-library sync. Thank you for the working TestFlight implementation.
- [ipatool-ios](https://github.com/dlevi309/ipatool-ios)
- [localhost.direct](https://get.localhost.direct/)

Thank you to all of the above authors and contributors for their open-source work.

_`ipatool-ios` and `localhost.direct` are no longer used in the project._

## 📄 License

GNU General Public License v2.0. This combined work includes TestFlightKit code ported from [iPadn](https://github.com/mengangs/ipadn) (GPL-2.0), so the combined work is distributed under GPL-2.0. See [LICENSE](./LICENSE) for the full text and [NOTICE.md](./NOTICE.md) for the original Asspp MIT notice and other third-party notices.
## Sponsor

[LookInside](https://lookinside-app.com/) helps you inspect a running iOS or macOS app UI from your Mac.

---

Copyright © 2025 Lakr Aream. All Rights Reserved.

<img src="./Artworks/fable5.jpg" alt="Fable 5 Verified" width="240">
