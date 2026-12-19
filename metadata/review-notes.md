# App 審核資訊（App Review Information）

貼到 App Store Connect 的「App 審核資訊 › 備註」。示範影片（實機錄影加英文字幕，不放進版控）用 `asc review attachments-upload` 附在審核資訊。

---

Presence Remote is the companion app for Presence, a free, open-source Mac app distributed outside the Mac App Store with Developer ID signing and Apple notarization: https://github.com/chung223/Presence/releases

The app has no account or server. It talks to Presence on a paired Mac directly over Bluetooth LE, so it needs a Mac to do anything beyond showing the pairing screen.

How to test:
1. On a Mac with macOS 26 or later, download the latest Presence zip (0.5.0 or later) from the link above, move Presence to Applications, and open it. Allow Bluetooth when asked.
2. In Presence, open "iPhone Remote" (iPhone 遙控) and click "Pair New iPhone…". A QR code appears.
3. In Presence Remote on the iPhone, tap "Scan QR Code" and scan it. The Mac shows "Paired".
4. Tap "Lock Mac Now" to lock the Mac, or pause and resume automatic locking (pause and resume require the iPhone to be unlocked).
5. The Control Center control, Home Screen and Lock Screen widgets, and the Apple Watch app use the same pairing.

Presence Pro (in-app purchases):
- Presenter Remote and Trackpad & Keyboard are the paid features. Locking, pausing, notifications, and widgets stay free, and the Mac app is free and open source.
- Products: monthly subscription, yearly subscription (both in the "Presence Pro" group, each with a 7-day free trial), and a one-time lifetime purchase. All three have Family Sharing turned on.
- Tap the "Presenter Remote" card on the home screen, or Settings > Upgrade to Presence Pro, to open the purchase screen. It shows the price, period, and auto-renewal terms above the purchase button, with Restore Purchases, Terms of Use (Apple's standard EULA), and Privacy Policy links. Settings also has Restore Purchases and Manage Subscription.
- To try Presenter Remote after purchasing: in Presence on the Mac, turn on "Allow Presenter Remote" under iPhone Remote (and grant Accessibility, which Presence already uses for unlocking). Open a slideshow in Keynote or a PDF, then tap Presenter Remote in the app. The big orange button sends the Right Arrow key to the frontmost app on the Mac. The Lock Screen Live Activity and the Apple Watch app have the same buttons.
- The tabs at the top of the presenter screen switch between Slides, Laser, Spotlight, and Highlighter. Touch and drag in the pad, and Presence on the Mac draws at the same spot on the presentation screen in a transparent, click-through overlay. The volume bar changes the Mac's system volume.
- The presenter screen keeps the Mac from auto-locking while you present.

The app is localized in 8 languages.

New in 0.5.0: the Bluetooth link now reconnects by itself, the home screen shows the Mac's battery, desk time, and last lock time, and there are iPhone Duo layouts. No new purchases, permissions, or background modes.

New in 0.5.1: trackpad options only. In the trackpad's “…” menu, “Tap to Click” and “Double-Tap to Drag” (off by default) can be switched, and haptic strength can be set there or in Settings. It works with Presence 0.5.0 on the Mac. No new purchases, permissions, or background modes.

Trackpad & Keyboard (Presence Pro). iOS can't act as a Bluetooth keyboard or mouse, so the app sends encrypted input events over the same Bluetooth LE link, and Presence on the Mac posts them as mouse and keyboard events with the Accessibility permission it already uses for unlocking.
To test: in Presence on the Mac, turn on "Allow iPhone Control" under iPhone Remote, then tap the "Trackpad & Keyboard" card in the app. Move a finger to move the cursor, tap to click, and scroll with two fingers. The keyboard button at the top right opens a text field, and what you type appears in the frontmost app on the Mac. Input is refused while the Mac is locked, and typed text isn't stored.

Background mode "Uses Bluetooth LE accessories" is used to keep the connection to the Mac, so the app can receive lock notifications and answer the Mac's encrypted presence confirmation while in the background. It also lets the Lock Screen slide buttons reach the Mac while the iPhone is locked during a presentation.

Encryption: commands between the iPhone and the Mac are encrypted with AES-GCM using Apple's CryptoKit, only to protect communication between the user's own devices.
