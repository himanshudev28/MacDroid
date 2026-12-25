# Changelog

Release notes are pulled from this file by
[`.github/workflows/release.yml`](.github/workflows/release.yml): the section
whose heading matches the pushed tag becomes the GitHub Release body. **Add a
`## vX.Y.Z` section before tagging** — a tag with no matching section falls back
to a generic body.

---

## v4.2.0

A new Liquid Glass look on the phone, a cleaner Mac window, and more that works between the two. Update both apps.

**Android: Liquid Glass, rebuilt**
- The tab bar is now clear glass that blurs and bends what scrolls behind it. Hold or drag it and a droplet follows your finger to the tab you want.
- Glass no longer turns into plain blur when you switch tabs.
- Scrolling and tab switches are smoother.
- A calmer background in your phone's own accent colours, and clearer cards and buttons.

**Mac: a cleaner window**
- The collapsed sidebar is grouped like the full one, with consistent icons, tooltips and room for the window buttons.
- The window can be made narrower: columns fold away one at a time instead of being cut off.
- In the Minimal layout, the dock no longer covers the last rows of Calls and Messages.

**New between Mac and phone**
- **Calls and sound:** what's playing on the Mac pauses or gets quieter during a phone call, and comes back afterwards.
- **Call history** from the phone, in Calls.
- **Links:** share a link from the phone to open it on the Mac, or send the page in your front Safari or Chrome window to the phone.
- **Phone status** at a glance: signal, network, storage, ringer, and whether the phone is locked.
- **Mirroring:** drop files on the mirror to send them, drag a still out into another app, and use shortcuts for Back, Home and Recents.
- **Quick Share** can accept files from your own phone automatically, on your home network (off by default).
- **Automation:** pause and resume the link from Tasker, MacroDroid or adb (off by default). See [docs/AUTOMATION.md](https://github.com/himanshudev28/MacDroid/blob/main/droiddock-android/docs/AUTOMATION.md).

**Privacy and safety**
- Notification text and caller names are hidden while your Mac's screen is locked, mirrored, shared or recorded.
- Copied passwords stay marked as sensitive on both sides, and are not sent to an older app that can't protect them.
- Links that try to look like another site show their real address before you open them.

**Fixes**
- The link finds its way back faster after a network change or a dead connection.
- A phone call during a WhatsApp or other internet call now reaches the Mac.
- Out-of-range values from a phone or a nearby device can no longer crash the Mac app.

## v4.1.2

DroidDock now runs on Intel Macs.

- The Mac app is now a universal app: the same `DroidDock.dmg` runs natively on Apple Silicon and on Intel Macs with macOS 14 Sonoma or later ([#2](https://github.com/himanshudev28/MacDroid/issues/2)). Nothing changes on Apple Silicon, and in-app updates keep working on both.

## v4.1.1

Update the phone app.

- After the phone app updates, it now reconnects to your Mac on its own. Before, the link stayed down until you opened DroidDock on the phone. Updating to this version still needs one open; every update after it reconnects by itself.

## v4.1.0

Calls you control from the Mac, a real camera window, and Bluetooth that works without Wi-Fi. Update both apps.

**Calls**
- Calls you dial from the Mac now show the floating call pop-up (Calling…, then Mute, Speaker and End), also on dual-SIM phones and when the Mac dialled over USB.
- **Speaker** and **Mute** now work on normal phone calls. DroidDock presses the button in your phone's own call screen for you and checks that it took effect.
- New **Answer on speaker**: a button in the ringing pop-up, and a setting in Settings › Notifications › Call alerts, so the phone goes straight to speaker when you answer from the Mac.

**Camera**
- Lens buttons match your phone: DroidDock finds the lenses your phone lets apps use (ultra-wide, main, telephoto, front) instead of a fixed list. Some phones, such as the Galaxy S21 FE, keep the telephoto for Samsung's own camera app.
- Zoom with pinch, scroll, ⌘+ / ⌘− or the slider.
- Photo and Video modes: full-resolution photos from the phone over Wi-Fi, and recordings saved to Movies › DroidDock.
- The picture turns with the phone, upright in portrait and level in landscape, and there's a rotate button when you want to override it.
- Over USB, the camera opens inside DroidDock's own window.

**Works without Wi-Fi**
- The Bluetooth link now connects and reconnects reliably, and hands back to Wi-Fi when Wi-Fi returns.
- If the Mac and phone's Bluetooth pairing goes out of date, DroidDock says so instead of waiting forever.
- Features that need Wi-Fi say "Needs Wi-Fi" while you're on Bluetooth only, on both the Mac and the phone.

**Desktop mode**
- Desktop mode and apps opened on their own display no longer open blank when the phone is asleep or locked.

**Notifications and Quick Share**
- **Open** on a notification always does something you can see: it opens the app in a window or on the phone, or tells you why it can't.
- **Clear All** in the menu bar's notification list.
- Quick Share requests appear as a Mac notification with Accept, Decline and the PIN, even with DroidDock's window closed. Sending is faster.
- Android 15: verification codes in notifications are no longer hidden when the phone is connected over USB.

**Under the hood**
- Fixed spots where DroidDock could spin the CPU or wake up needlessly in the background.

## v4.0.0

DroidDock 4.0: the redesigned Mac and phone apps from 3.7, now stable. Update both apps.

**Fixed: the Mac app could crash or freeze**
- Clicking items in the Phone tabs pill, the Minimal dock or Grouped's tiles could crash DroidDock (sometimes on every launch). Fixed at the cause, and the app now survives this kind of layout problem instead of quitting.
- Opening Messages while texts were still loading could crash it. Loading placeholders are now still.
- Switching window layouts no longer hides the phone in Phone tabs or collapses Classic's sidebar on its own. If your phone vanished from Phone tabs, press ⌥⌘S once.

**Phone tabs, reworked**
- **Home** is now the first tab.
- Contacts, Devices, Now playing and Settings sit in a pill at the bottom of the phone sidebar, in easy reach.
- The ⋯ menu only appears while the phone is hidden.
- The tab bar no longer jumps in width when you switch tabs.

**Notification banners**
- DroidDock's banners slide in from the right edge and slide back out, like macOS notifications.
- Two-finger swipe right on a banner to dismiss it.
- With Reduce Motion on, banners just fade.

Everything from 3.7.0 is included: the four Mac layouts, the new mirror window, link health, SMS search, Send to Phone, and the phone's "Docking" redesign.

## v3.7.0

A redesign of both apps. Update both: link health, SMS search and the new phone styles need 3.7.0 on the Mac and on the phone.

**Mac: four layouts that each feel different** (Settings › Appearance › Window layout)
- **Phone tabs** (default) now has live tabs: Files shows a progress ring while transfers run, and Screen shows a live dot while mirroring.
- **Classic** is a Finder-style sidebar with your phone at the top and sections you can fold. The phone card opens in a side panel.
- **Grouped** has a compact phone header, live tiles for notifications, messages, calls and transfers, and folding groups.
- **Minimal** has no sidebar. Your phone sits in the toolbar and a floating dock takes you anywhere.

**Mac: a new mirror window**
- The window is the phone: a thin frame, and controls that float below it and hide when you're not using them.
- ⌘+ and ⌘− resize in steps, ⌘0 returns to natural size, and ⌘W closes.
- Rotating the phone no longer freezes the Mac for a moment.

**Mac: new features**
- **Link health:** see why the link is slow or offline, and copy a diagnostics report (no pairing code, notifications or numbers).
- **Messages:** load older texts and search conversations.
- **Send to Phone** in the Services menu of any app.
- Notifications that Android hides show "Content hidden by Android" instead of an empty row.
- **Settings › Privacy › Scripts:** choose which AppleScript, Shortcuts and Raycast actions run without asking.

**Phone: a redesign called "Docking"**
- Each style has its own look and motion:
  - Liquid Glass floats over a slowly moving aurora.
  - Material You uses bold colour blocks.
  - Minimal Mono is ink on paper with dot-matrix numbers.
  - Reach stacks everything within thumb reach.
- A live line between your phone and Mac shows the connection on Home, during pairing, during transfers and while mirroring.
- New first-run setup, plus a guide for the "Allow restricted settings" step that sideloaded installs need.
- Files, Clipboard, Mac Remote, Mirror and Settings are redesigned, with animation that follows your phone's "Remove animations" setting.

**Fixes**
- `get battery` in AppleScript no longer crashes DroidDock.
- A link from a web page can no longer start screen mirroring without asking.
- The D-pad on the phone's Mac remote now shows a press.
- Mirror uptime no longer resets when you come back to the tab.
- Several screens that showed English in other languages are now translated.

## v3.6.2

Update both apps: the new trackpad gestures need 3.6.2 on the Mac and on the phone.

**Your Mac, on your phone: a better remote**
- **Hold the arrow keys.** Holding an arrow on the D-pad now keeps moving, like a real keyboard,
  until you let go. Before, a hold moved only once.
- **Two-finger scroll.** Drag with two fingers on the trackpad to scroll on the Mac, smoothly.
- **Two-finger tap** right-clicks.
- **Three-finger swipes.** Up opens Mission Control, down shows the app's windows, left and
  right switch desktops. They use the Mac's standard Control-arrow shortcuts.
- **Pinch** to zoom in and out.
- A hint under the trackpad lists the gestures. Older Macs get scrolling and right-click only.

## v3.6.1

Update both apps: the USB link needs 3.6.1 on the Mac and on the phone.

**New**
- **USB link.** With the phone plugged into the Mac and USB debugging on, DroidDock connects
  over the cable, even when the phone is on another network or has Wi-Fi off. The Mac sets the
  cable route up by itself, the phone uses it first, and both apps show **USB** as the
  connection. It is always encrypted: the phone only uses the cable for a Mac it has already
  paired with securely. Turn it off in Settings › Connection › Connection mode.

**Bluetooth fallback**
- **Failed Bluetooth connections now back off.** A connection that dropped straight away was
  retried every few seconds; retries now wait 3 s, then longer, up to a minute.
- **The phone accepts a reconnecting Mac.** A Mac that reconnected while the phone still held
  its old Bluetooth session was turned away, and the old session could then close the new one.
- **Lighter searching.** After 10 minutes without finding the phone, the Mac scans for 10 seconds
  each minute instead of 15. It searches continuously again as soon as the phone or a link
  appears, the Mac wakes, the network changes, or you change the connection mode.
- **Clear logs.** Both apps now record why a Bluetooth connection ended (Mac: Console,
  subsystem `com.droiddock.mac`, category `ble`; Android: `adb logcat -s DDBle`).

## v3.6.0

Update both apps: a 3.6 phone finds its Mac on a new network only through a 3.6 Mac.

**Security**
- **Pairing links now ask first.** Opening a `droiddock://pair` link, including from the camera's
  "Open DroidDock" banner, shows the Mac's name and address with Pair / Cancel. Before, any web
  page or app could pair the phone silently. Links without the Mac's security key are refused.
- **The pairing token no longer crosses the Wi-Fi in the clear.** When the phone searches for
  the Mac, it now sends a short-lived signed code instead of the token.
- **No unencrypted fallback.** Once a phone has connected with encryption, the Mac refuses
  unencrypted connections for that pairing, however the request is dressed up.
- **Reset pairing.** Settings › Privacy › Reset pairing… issues a new token and disconnects the
  phone at once. The phone scans the new QR code to pair again.
- **Passwords stay on the Mac.** Copies from password managers (marked concealed or transient)
  are no longer synced to the phone.
- **Safer file names.** Names sent by the phone can no longer write outside the photo-sync
  folder or Downloads, and the phone's file pushes stay inside shared storage.
- **Hardened link.** Limits on unauthenticated connections (per address and overall) and message
  size, constant-time token checks, validated app names in every ADB command, and Android
  backups no longer include the pairing token.

**New**
- **Verification codes.** A one-time code in a text or notification gets a **Copy code** button
  on the Mac banner, the macOS notification and the Notifications list. Settings ›
  Notifications › Verification codes can copy codes automatically (off by default) and clear
  them after 30 s, 1 min or 2 min. Apps whose previews you hide are skipped, and a copied code is
  never synced back to the phone.
- **Shortcuts and Raycast.** New AppleScript commands: `ring phone`, `send clipboard`,
  `send file`, `get battery`, `start mirroring`, `show command bar` and `send sms`. Use them from
  Shortcuts' *Run AppleScript* action or Raycast (samples in `droiddock-native/docs/raycast/`).
  Commands that send data or ring ask first; file sends always ask.
- **`droiddock://` links ask before acting.** Links that send the clipboard or start mirroring
  show a confirmation. `droiddock://commandbar` opens the command bar.

**Fixed: Mac**
- Saving a file through the Finder mount wrote a copy with a long hex name instead of updating
  the file. A failed save no longer shows as saved, and the mount re-downloads files that
  changed on the phone.
- Downloads from the phone could arrive cut short but marked complete. Every transfer is now
  size-checked and stops if it stalls.
- A file shared from the phone no longer replaces a file of the same name in Downloads.
- A damaged settings file no longer unpairs the phone: the Mac keeps a backup and restores it.
- The banner's Reply no longer says "Reply sent" when it failed.
- An incoming-call card and banner no longer stay on screen after the phone disconnects mid-ring.
- After switching phones, the command bar and menus no longer show the previous phone's apps.
- Shortcut conflicts are reported once, and a combo used twice inside DroidDock says so.
- Notification toggles keep your change when you flip two apps quickly.
- Second-screen windows: a double-click no longer opens two windows; the Back / Home / Recent
  bar survives minimising and goes away when the phone disconnects.
- Mirroring: Stop always ends the session, and Reset also resets the codec.
- Now Playing on the phone card shows its album-art backdrop without a wallpaper.
- Quick Share receives are size-checked, and the Dock's "Assign To" settings are no longer
  wiped on an unreadable preferences file.

**Fixed: Android**
- "Send file to Mac" now confirms when it finishes, and no longer crashes when it fails.
- Rotating the screen no longer re-applies a pairing link.
- Big contact, message and file lists no longer stall the link or remote touch.
- The phone reconnects after a reboot. While the Mac stays unreachable it retries less often
  (at most once a minute) to save battery, and it reconnects right away when you open the app or
  the network changes.
- Pairing by IP checks the address and port before saving them.
- Arabic: menus open on the correct side. More messages are translated.

**Under the hood**
- About 1,000 lines of dead or duplicated code removed or reorganised (`adb.rs`, the Android
  message dispatcher, `MainActivity`, onboarding).

## v3.5.2

- **Fixed: the phone couldn't find the Mac after a network change.** This happened most
  often when the Mac joined the phone's own hotspot. Three things combined:
  - The Mac's pairing QR kept the address from when the app was opened. Re-scanning it saved a
    dead address again. The QR now updates when the network changes.
  - When the Mac still held an old address from the previous Wi-Fi, the phone only tried that
    one. The phone now tries every address the Mac announces, starting with the ones on its own
    network. The Mac also lists its current address first.
  - The phone's search didn't reach a Mac on the phone's hotspot, and stopped completely when
    the phone had no mobile data. Both now work.
- **Android: faster reconnects.** The phone retries quickly as soon as the network changes, and
  remembers a working address as soon as it connects, not when the link ends.
- **Android: Pause and Disconnect clean up properly.** A Mac-files browse or transfer that was
  running no longer hangs, and the Home card no longer shows stale Mac battery or lock status.
- **Android: safer Mac matching.** With two Macs on the network, or two with the same name, the
  phone no longer picks the wrong one. Forgetting the active Mac now fully unpairs it.
- **Mac: discovery recovers after a relaunch.** If the old app was still closing, the Mac used
  to stop answering the phone's search until the next launch. It now keeps retrying.
- **Mac: Second screen keeps working with the phone locked.** While a second screen or app
  window is open, the phone stays awake with its own screen off and still locked, so the
  window doesn't go black. There's a new Apps button, and Recents opens right away.

## v3.5.1

- **Mac: turn an app off everywhere.** In Settings › Notifications, switching an app off now
  hides it completely: no banner and nothing in the Notifications list. To keep an app in the
  list without banners, open its gear and pick "Off – keep in list".
- **Mac: the "All apps" control is clearer.** It shows how many apps are off ("All on", "2 off")
  and a menu turns every app on, or off everywhere. Before, one app being off made it look as if
  all were off.
- **Android: stop searching for your Mac.** While the app looks for your Mac, Home now has a
  "Stop searching" button. It stops Wi-Fi and Bluetooth reconnects until you tap Resume.

## v3.5.0

Encrypted Wi-Fi link, a command bar, updates that install themselves, and an app identity
that keeps macOS permissions across updates.

> **Coming from 3.0.0 on the Mac?** Download `DroidDock-3.5.0.dmg` below once (3.0.0 can only
> open this page), replace the app, then re-grant Accessibility one last time
> (Settings › Remote & Privacy › Reset permission). From 3.5.0 on, updates install from inside the app
> and the permission stays. On Android, the app updates itself as usual.

- **Mac: a livelier first-run welcome.** A short animation shows a notification, a file and a
  clipboard item flying from your phone to your Mac. Steps slide in, the QR turns into a check
  when your phone connects, each permission pops a check as you allow it, and the last step
  celebrates. With Reduce Motion on, it all becomes simple fades.
- **Mac: updates install themselves.** "Update" now downloads the new version, checks its
  signature, replaces the app and restarts it. If anything is off it opens the release page as
  before.
- **Mac: Accessibility stays granted across updates.** The app is now signed with DroidDock's own
  certificate instead of ad-hoc, so macOS recognises each new version as the same app. Coming from
  3.0.0 or earlier, re-grant Accessibility once (Settings › Remote & Privacy › Reset permission). The
  updater only installs an update signed with that same certificate. First launch of a download
  still needs Privacy & Security › Open Anyway, as this isn't Apple's paid Developer ID.
- **Mac: ⌘1–⌘7 mean the same thing in every layout.** Classic's old ⌘2 (Apps) and ⌘4 (Mirror)
  changed to match the other layouts.
- **Mac: "Weak connection" shows up sooner** (about 12 s after the phone goes quiet) and now also
  catches a link that only works from the phone to the Mac.
- **Mac: less background work.** Clipboard, setup, permission and health checks stop while the
  window is hidden.
- **Mac: the screenshot hotkey uses Wi-Fi** when the phone supports it, like the toolbar button.
- **Android: Wi-Fi screenshots of large screens no longer fail silently.** Oversized images are
  scaled down, and the Mac gets an error instead of a 20-second timeout.
- **Android: a first-run welcome.** A short walkthrough of what DroidDock does, the permissions it
  uses (every one optional, changeable later in Settings) and pairing with your Mac.
- **Android: remove old Macs.** Macs you no longer use can be removed from the paired list, with a
  confirmation first.
- **Android: the Mac Remote works in landscape.** Sideways, the trackpad fills the left half and the
  drag button, keys and typing field sit on the right. Before, the trackpad had no height at all.
- **Android: rotating the phone keeps your place.** The open tab, open dialogs, the Files source and
  what you typed into manual pairing all survive a rotation, and the manual-pair dialog's Pair button
  stays on screen in landscape.
- **Mac: a command bar.** Press ⌥Space anywhere to text, call or ring your phone, mirror it, take
  a screenshot, play or pause, send the clipboard, open a phone app or check the battery. Type
  `text Rahul running late` and press Return. Messages and calls go only to a clear name match.
  When two contacts could match, the first Return shows who it will go to and the second sends.
  The shortcut can be changed in Settings › Shortcuts.
- **The Wi-Fi link is now encrypted (TLS)**, including files, photos and the mirror video, with
  nothing to switch on. Already-paired phones switch over by themselves after one quick
  reconnect, with no new QR scan. Once a phone has connected securely it never falls back to an
  unencrypted link. If the Mac's identity ever changes, the phone asks you to scan the QR again.
  Settings › Connection shows whether the link is encrypted, and older phone versions keep
  working unencrypted until they update. Bluetooth fallback was already encrypted.
- **Mac: switching window layout is instant and lands cleanly.** It no longer freezes the window
  for a few seconds or leaves uneven columns or a stray toolbar line. All four layouts share the
  same phone card, sidebar widths and a "More" menu, and the layout picker describes each one.
- **Mac: a cleaner Mirror screen.** One Start Mirroring button, a short list of modes that says
  why one is unavailable, and quality settings grouped in one place. Camera works the same way.
- **Mac: no leftover `adb` processes after a crash.** The device watcher DroidDock starts now
  ends with the app, even after a crash or Force Quit.

---

## v3.0.0

A new Mac app. DroidDock for macOS is rebuilt as a native SwiftUI app on a
Rust core, replacing the Tauri app, and the Android app is redesigned to
match.

> **Coming from v2.x on the Mac?** The old app's updater can't install the new
> one. Download `DroidDock-3.0.0.dmg` below once, drag it to Applications and
> replace the old copy. Your phone pairing is kept. The Android app updates
> itself as usual.

### Added

- **A native Mac app.** Built with SwiftUI and Apple's design guidelines:
  system materials, SF Symbols, light and dark mode, a dashboard or classic
  sidebar layout, and a menu bar panel. It starts fast and stays light,
  around 100 MB of memory with the window open and almost no CPU when idle.
- **Bluetooth fallback.** When Wi-Fi drops, the phone and Mac switch to a
  Bluetooth LE link, so notifications, calls and messages keep arriving, and
  switch back when Wi-Fi returns (about 30 s and 25 s on a Galaxy S21 FE).
  Settings › Connection offers Wi-Fi only, automatic fallback, or Bluetooth
  now.
- **Second screen.** Mirror › Second screen opens a separate, phone-shaped
  Android screen with its own home screen and apps in a Mac window. Your
  phone's own screen is never touched.
- **Notifications open as Mac windows.** Clicking a notification, or its Open
  button, opens that app in its own Mac window on a virtual display, with a
  Back · Home · Recent bar under it. Closing the window closes the app; it no
  longer jumps onto the phone. Needs ADB and scrcpy 3.0 or newer.
- **Keep in Notification Center.** Banners can also be filed in macOS
  Notification Center, quietly, without a second popup. Banner duration is
  adjustable (5 seconds by default).
- **WhatsApp and internet calls.** The call pop-up shows the caller's name and
  the app instead of a nameless ring. Decline and Hang up work from the Mac,
  and Answer taps the real button on the phone through the accessibility
  service.
- **Transfers page.** Drop files on Send to Phone, send to a nearby Android
  device with Quick Share, and clear the list with Clear History.
- **A redesigned Android app,** with switchable visual styles, themed and
  adaptive icons, and a splash screen.

### Fixed

- The call pop-up's close button is no longer cut off, and an answered call
  no longer leaves a stale "Incoming call" card behind.
- "Use Bluetooth now" now connects straight away and keeps Bluetooth until
  you switch back.
- The Android app no longer polls permissions or searches for Macs while it
  is in the background, which saves battery.

### Known limits

- Talking and listening on phone calls through the Mac is not available yet.
  macOS blocks Bluetooth hands-free audio for apps; another route is being
  explored.
- The Mac app is ad-hoc signed: right-click › Open the first time.

---

## v2.4.0

### Added

- **A Transfers page.** Every file moving between the phone and the Mac now
  shows up in one place, under Library in the sidebar, with a badge counting
  the ones in flight. While a file moves you see its progress, how much is
  done, the speed and the time left, with Cancel where cancelling is possible.
  Once it ends you see how long it took, its average speed, and either a tick
  or the reason it failed, plus Show in Finder and Open for received files.

  It covers the Files and Photos pages, the phone's Share menu, the phone
  opening files on the Mac, Quick Share, photo sync (one entry per run,
  counted in photos) and copies through the "DroidDock Phone" volume in
  Finder. The list is kept until DroidDock quits. Two limits are worth
  knowing. Small files Finder reads only to draw previews show while they
  load but aren't kept in the list. And Open refuses received files that can
  run code (scripts, apps, installers), because they arrive without macOS's
  download warning; Show in Finder still works for them.

### Fixed

- **Quitting DroidDock now stops everything it started.** Before, several
  things kept running after Quit: Mirror, Camera, Desktop and app windows
  (each one is a separate scrcpy program), the adb background server, and the
  "DroidDock Phone" volume in Finder. That last one was the worst, because a
  volume left mounted on a server that no longer exists makes Finder hang.
  Quit now closes the scrcpy windows, unmounts the volume, withdraws the
  network announcements so phones stop listing the Mac straight away, and
  stops the adb server. DroidDock starts adb again on the next launch.

  Stopping adb also disconnects any other tool that shares the same adb
  server, such as Android Studio. Force Quit and crashes can't run any
  cleanup, so the next launch unmounts a Finder volume left behind by one.

## v2.3.0

### Added

- **Answer, decline and hang up calls from the Mac.** The incoming-call alert
  used to be a caller-ID card you could do nothing with — in-call control was
  ADB-only, so over Wi-Fi you got told who was ringing and had to reach for the
  phone anyway. Answer, decline, hang up, mute and speaker now work over the
  plain app link, and an answered call keeps a Mac overlay with a call timer
  instead of the alert simply vanishing.

  Three things are worth knowing. The buttons appear only once the phone
  actually holds the Calls permission — a dead Answer button on a ringing phone
  is worse than none, so it is hidden rather than greyed. Mute and speaker show
  the state the phone **read back** after the change, not the state asked for,
  because the dialer that owns the call can put the audio route back and
  sometimes does. And the keypad stays ADB-only: playing DTMF into a live call
  is reachable only from the device's default dialer, which a bridge app has no
  business claiming.

- **A setup check that says what is missing before you find out the hard way.**
  Nearly everything DroidDock needs and hasn't got fails *silently*: the mirror
  streams video while every tap is discarded, the Notifications tab looks
  exactly like a quiet phone, remote control no-ops. **Settings → System →
  Setup check** lists every grant on both devices, what breaks without each, and
  a Fix button that opens the exact settings screen. Missing permissions also
  raise a strip under the title bar when a phone connects.

  Two honest notes. macOS gives no readable answer for whether it will let
  DroidDock post banners — the API available to a desktop app returns "granted"
  unconditionally — so notifications are an *informational* row that says so
  rather than a green tick that means nothing. And because Android restricts
  starting activities from the background, a Fix on a phone without "Display
  over other apps" leaves you a tappable notification instead; the Mac says
  which of the two happened rather than claiming success.

- **Ring my phone**, from the phone card. It plays on the **alarm** stream,
  which is the only route that survives silent mode, raises the alarm volume for
  the duration and puts it back afterwards. It stops from the Mac, from a Stop
  button on its own notification, or on its own after a minute — a remote
  control that can start an unstoppable noise on a device in someone else's bag
  is a worse thing to own than the feature is a good one.

- **Save a still or a recording of the mirror.** Two buttons in the mirror
  window; stills land in `~/Pictures/DroidDock`, recordings in
  `~/Movies/DroidDock`, named the way macOS names screenshots. Recordings are
  video-only and the button says so: phone audio is played by the main window so
  it outlives the pop-out, which means the mirror's canvas has no audio track to
  record.

- **Images on the clipboard.** Copy a picture on the Mac and it is on the
  phone's clipboard, ready to paste. The phone can send one back through the
  Quick Settings tile, the widget or "Send to Mac".

  That asymmetry is Android's, not a shortcut: it refuses background clipboard
  reads outright, and the accessibility trick that rescues *text* works because
  the accessibility event carries the copied string — there is no equivalent
  carrying pixels. On the Mac, images that are only on the pasteboard as TIFF
  (Preview and Safari copies) are re-encoded to PNG first, because Android
  cannot decode TIFF at all. Text still wins whenever both are present: a Finder
  file copy carries a filename *and* an icon, so an image being present is not
  evidence you copied a picture.

- **The Finder mount can now be writable.** **Settings → Mac files → Allow
  writing to the phone** turns the phone volume read-write, so ⌘S in any Mac app
  saves straight onto a file on the phone — the one thing a file browser inside
  our own window can never do.

  It is **off by default and stays that way**, for the reason it was read-only
  to begin with: a bug on the write path damages files on your phone, where a
  bug on the read path shows a wrong listing.

  Two behaviours worth knowing. Finder's own droppings — `.DS_Store` in every
  folder it merely *looks at*, `._name` sidecars beside files it saves — are
  accepted and thrown away rather than written to the phone, so browsing a
  writable volume no longer dirties it. And moving a file *between* folders is
  refused rather than emulated: the emulation is copy-then-delete, which on a
  failure halfway leaves you with two copies or none. Renaming in place works.

### Changed

- **Both apps now speak sixteen languages.** **Settings → Appearance →
  Language** switches between them or follows the system: English, العربية,
  বাংলা, Deutsch, Español, Français, हिन्दी, Bahasa Indonesia, Italiano, 日本語,
  한국어, Português, Русский, Türkçe, Tiếng Việt, 简体中文 and 繁體中文.

  Every user-facing string goes through a lookup rather than being baked into
  the code — 438 on the Mac, 120 on the phone, 543 unique across both. Strings
  are keyed on the **English text itself**, so a gap in a catalog shows correct
  English rather than a resource id, and adding a language stays one file plus
  one line with no code changes at all — see
  `droiddock-tauri/app/src/locales/README.md` and `I18n.kt`.

  `npm run i18n:check` guards the two things a coverage count cannot see: a
  translation that dropped a `{n}` placeholder (which would print the braces on
  screen), or one that rephrased `Mac → phone` into prose and lost the
  direction. It also reports orphans — translations the UI no longer asks for,
  which is what edited English copy leaves behind.

  **Arabic mirrors the layout.** The Mac's directional styling was converted to
  logical properties, so the whole interface flips from one `dir` attribute
  rather than a second stylesheet; Android provides `LocalLayoutDirection` from
  the app's own language, because DroidDock's language is its own setting and
  Compose would otherwise only follow the system's.

  These translations have not been reviewed by native speakers. They are
  checked for completeness, placeholders and terminology, not for tone.

  Strings are keyed on the English text itself, so a missing translation shows
  correct English rather than a resource id. The cost of that choice is that
  editing English copy orphans its translations — `npm run i18n:check` lists
  orphans and gaps so it shows up as a diff instead of a silent gap.

- **A Mac-placed call now resolves itself.** Dialling a contact from the Mac
  left the overlay on "Calling…" until it was dismissed by hand, because the
  phone only reported call state for calls it had announced itself. It now
  reports the ones the Mac started too, so the overlay follows the call and
  clears when it ends.

### Fixed

- **The phone's Home screen no longer has two dead buttons.** Mirror and Camera
  sat under the Mac controls and did nothing when tapped: both asked for a
  "mirror" tab that had been folded into Control when the bottom bar was
  regrouped to five destinations, so a tap matched no screen and drew an empty
  one. Rather than repair a shortcut to somewhere the nav bar already goes in
  one tap, the pair is replaced by **Pair Mac**, which opens the same Connect
  screen as Settings' "Pair or change Mac" — the one screen the nav bar
  deliberately does not carry, and the one you want when the Mac you are paired
  to is the wrong one.

- **"App isn't compatible with your phone" on an in-app update now says what it
  actually is.** Downloading the update and tapping Install could hand you that
  system dialog on a phone that was plainly running the app already, which
  sends you looking for an Android-version or CPU problem that does not exist.
  The real cause is a signing key: a copy installed over USB from a computer
  carries that machine's debug certificate, releases carry the CI keystore, and
  Android will only let an APK replace one signed by the **same** key —
  `INSTALL_FAILED_UPDATE_INCOMPATIBLE`, rendered as "incompatible".

  The update row now compares the downloaded APK's certificate against the
  running app's as soon as the download lands, and where they differ it stops
  offering an Install button that cannot work: it explains that this copy came
  from a computer, that uninstalling and reinstalling by hand is the way
  through, and that pairing will have to be set up again. Certificates are
  compared rather than assumed against a hardcoded fingerprint, so rotating the
  release keystore does not silently turn this into a false alarm.

---

## v2.2.0

### Added

- **Phone audio now streams to the Mac over Wi-Fi**, not just over the ADB
  mirror. It rides the MediaProjection the screen mirror already holds, so it
  costs no extra consent tap, and it starts with the mirror when **Settings →
  Phone audio** is on. Two things are worth knowing up front: it needs the
  microphone permission, because Android routes captured playback through the
  same API even though no microphone is opened; and apps that opt out of
  playback capture — most paid music and video apps do — come through silent.
  That is a platform restriction, not a bug in the link.
- **H.265 on the Wi-Fi mirror.** Previously only the ADB path could use it.
  Roughly half the bandwidth at the same quality, and it degrades on its own
  from both ends: the phone falls back to H.264 if it has no HEVC encoder, and
  the Mac never asks for H.265 unless its own decoder says it can play it. So
  turning it on cannot produce a stream that fails to start.
- **Quick Share: receive files from any nearby device.** Turn on **Settings →
  Mac files → Quick Share** and this Mac appears in the Quick Share sheet on
  any nearby Android, ChromeOS or Windows device — with nothing installed on
  the sender. Files land in Downloads. Every transfer has to be accepted here,
  and the four-digit code shown must match the sender's; that code comes out of
  the key exchange, so it only matches if the connection really is with the
  device in front of you.

  It is **off by default, deliberately**. Quick Share's "contacts only"
  visibility depends on Google account access a third-party app cannot have, so
  the only mode available makes this Mac visible to everyone on the network for
  as long as it is on. That is your call to make, not a default to inherit.

- **Clicking an app can now open it on the Mac instead of the phone.** The Apps
  grid could always do both, but opening an app in its own Mac window was hidden
  behind a double-click nothing announced. There is now a **Phone / Mac** switch
  in the Apps header — mirrored by **Settings → Mirroring → Open apps on this
  Mac** — that decides what a plain click does, and holding **⌥ Option** always
  does the other one. With no ADB device connected the Mac route is unreachable,
  so a click falls back to launching on the phone and says so, rather than
  leaving the tile inert because a setting is on.

  Sending *from* the Mac is not included, and is not an oversight: Android only
  becomes discoverable after it hears a Bluetooth advertisement whose contents
  macOS provides no way to set.

### Performance

- **An unpaired Mac is now genuinely idle.** Four background loops — clipboard,
  link quality, now-playing and Mac info — each woke on their own timer and
  immediately did nothing whenever no phone was linked, together a couple of CPU
  wake-ups a second, forever. They now sleep on the link itself and wake when a
  phone actually arrives, which also means the first clipboard poll and status
  push after connecting happen immediately instead of up to a tick later.

- **The phone stops sweeping the radio when there is nothing to reach.** The
  Android connect loop ran a full probe round — up to four TCP dials, a UDP
  broadcast and a live mDNS browse — on a fixed backoff around the clock, with
  no connectivity check at all: it did that in airplane mode and on cellular.
  It now parks until Android reports a network.

- **Reconnecting after the Mac comes back is close to immediate.** Two things
  made it take up to ~35 seconds: the backoff could not be interrupted, so Wi-Fi
  returning did nothing until it elapsed; and stored addresses were dialled one
  at a time at four seconds each, most of them stale. The backoff now wakes on
  the network becoming available, and all stored addresses are probed in
  parallel so the whole round costs about one timeout.

- **The mirror is lower-latency and much cheaper to encode.** The encoder was
  forcing a full keyframe every second — even on a completely static screen —
  which dominated both the bitrate and the encode cost and arrived as a visible
  hitch once a second. Keyframes are now three seconds apart, safe because this
  is a TCP link where frames are not lost and both cases that genuinely need a
  fresh one ask for it explicitly. Added realtime encoder priority and
  low-latency hints, and dropped several whole-frame memory copies per frame on
  both sides.

- **A weak Wi-Fi link no longer puts the mirror seconds behind.** Video was
  queued for sending unconditionally, so a dip meant frames piling up in memory
  with the picture falling further behind reality the whole time. Past a
  backlog threshold, predicted frames are now dropped and one keyframe
  requested, so the mirror catches up to the present instead of replaying the
  past.

- **Playing music with no Mac linked costs nothing again.** The phone was doing
  a package-manager lookup, two audio-system calls and a JSON build on the main
  thread every second to produce a message that was then discarded because
  nothing was connected. Same for the battery broadcast handler, and for a
  preference the accessibility service re-read on every cursor movement while
  typing in any app.

- **The Mac app's UI no longer redraws on every now-playing tick.** The phone
  pushes now-playing once a second while music plays, and each push re-rendered
  the whole window — rail, phone card and whichever list was open. It now
  reaches only the two components that display it. File-transfer progress was
  likewise emitted per 256 KiB chunk (~80 times a second, each redrawing the
  entire file list) and is now rate-limited; opening the Apps tab fired one
  simultaneous request per installed app and is now capped.

### Fixed

- **Notifications no longer lose a reply you are part-way through typing.** Each
  row was keyed by its position in the list, and new notifications arrive at the
  top — so a single arrival changed every key and made the whole list unmount
  and rebuild, taking any in-progress inline reply with it.

- **A locally built APK no longer needs an uninstall.** Installing one was
  believed to mean losing pairing and every granted permission. It doesn't —
  the debug key already matches, so `adb install -r` is an ordinary in-place
  upgrade. Only the accessibility service has to be re-enabled afterwards,
  which Android drops on any app update.

## v2.0.1

### Fixed

- **The Mac window no longer appears on every desktop.** The cause was never a
  window property: macOS keeps per-app Space assignments in your Dock
  preferences (Dock icon → Options → Assign To), and the Dock stamps that answer
  onto every window the app opens, after the app has positioned them. Once
  DroidDock picked up an `All Desktops` assignment, nothing the app did to its
  own windows could override it, and it survived reinstalls because it isn't
  stored in the app. **Settings → System** now detects the assignment and offers
  **Keep on one desktop**, which clears it.
- **"Open DroidDock" no longer drags the window to whichever desktop you're
  on.** `show()` on a window that is already open somewhere else does not mean
  "make visible" — AppKit reads it as "put this window in front *here*" and
  relocates it. Click the tray icon from a few different desktops and the app
  has, from where you're sitting, appeared on all of them. It now only shows a
  window that isn't already up; if one is open elsewhere, activating takes you
  to it, the way every other Mac app behaves.
- **The glass slider now reaches the cards.** Cards were the one surface it
  never touched: the rail and the content surface thinned out around them while
  every card stayed a flat opaque slab, so at 100% the app read as translucent
  chrome wrapped around solid blocks — white ones in light mode, espresso ones
  in dark — and the two halves looked like different products. Cards now thin
  and pick up the desktop with everything else, down to a higher floor than the
  surface (they carry the text you actually read). A card nested in another card
  steps back rather than compounding the two alphas, and modals stay solid:
  what's behind a dialog is app UI, not a blurred desktop, and showing it
  through is noise rather than depth. At slider 0 every card is fully opaque, as
  before.
- **Light-mode cards are cream, not white.** `--dd-panel` was brighter than the
  page *and* less saturated than it, which is the recipe for a card that reads
  as a white patch dropped onto a warm surface rather than as the same material
  lifted one step. It keeps its elevation and now carries the page's own chroma
  up with it.
- **The phone-card volume slider dismisses itself.** It opens *inside* the
  phone card, over the battery and lock buttons, and previously stayed there
  until you happened to click elsewhere — a transient control you have to
  dismiss by hand isn't transient. It now closes 2.6s after you stop using it
  (the timer restarts on every drag and while the pointer is over it), and on
  Escape as well as click-away.
- **Popovers stopped rendering in the wrong place.** A `position: relative`
  added for the new glass rim was overriding Tailwind's `absolute` on every
  popover that uses `.glass-heavy`, dropping them out of their float and into
  the document flow on top of their neighbours. Plain rules in `index.css` are
  unlayered and unlayered beats layered, so it silently outranked the utility;
  it now lives in `@layer components`, below the utilities.
- **A Spaces probe, for the next time this class of bug shows up.** Run the
  binary with `DROIDDOCK_DEBUG_SPACES=1` and it logs every change in the main
  window's `collectionBehavior` and `isOnActiveSpace`, with a heartbeat so a
  dead sampler can't be mistaken for a quiet one. "The window follows me" has
  several causes that look identical in a screen recording; this tells them
  apart in one pass. Off unless the variable is set.
- **A dark app on a light Mac is dark all the way down.** The window's vibrancy
  material is an `NSVisualEffectView` behind the webview, and it rendered
  according to *macOS's* appearance rather than the app's. Run the Mac in light
  mode, set DroidDock to dark, push the glass slider up, and the two disagreed
  visibly: translucent surfaces washed out to grey-white against a light
  material while opaque cards stayed espresso, so one window showed two
  unrelated palettes. The window now takes the app's theme (`system` still
  follows macOS).
- **Glass at full strength no longer washes the UI out white, and light mode
  has a visible material at last.** Two bugs with one root: the material had no
  luminance anchoring, so a bright desktop behind a thinned surface came
  straight through and turned espresso into grey haze, and the highlight was a
  full-height white gradient — a film, not an edge. The backdrop now carries a
  theme-aware `brightness()` that scales with the slider, and the specular is a
  layered inset rim (tight edge, inner glow, three soft depth shadows) confined
  to where light actually lands. Light mode's glass tint went from 5% ink —
  invisible on cream — to a real tint with its own rim and hairline.
- **"Let the phone control this Mac" stopped working after updating.** DroidDock
  is ad-hoc signed, so macOS records the Accessibility permission against a hash
  of the exact app binary — which changes with every release. After an update
  the app still appears ticked in Privacy & Security → Accessibility while the
  system silently discards its input. The warning now says so, and **Reset
  permission** clears the dead entry and re-asks for the copy you're running.

## v2.0.0

The release where the link stops being one-way. Until now the Mac watched the
phone; now the phone can see and drive the Mac, both apps have real light and
dark themes, and both can update themselves.

### The phone can now see and control your Mac

- **Mac status on the phone's Home screen** — name, battery level and charging
  state, pushed on connect and every 60s. Read-only, on by default, cleared the
  moment the link drops so a stale reading can't linger.
- **Now Playing from the Mac** — title, artist and app, with real transport
  controls. Because the play/pause/skip keys are posted as genuine macOS media
  keys, they drive *any* app that owns the now-playing session, including
  YouTube in a browser tab.
- **Mac volume, brightness, screensaver and lock**, from the phone. Volume is a
  true absolute slider; brightness steps (an absolute level needs a private
  framework).
- All of it stays behind the existing gates: off unless you enable remote
  control, capability-negotiated per connection, muted by the global pause, and
  subject to macOS Accessibility permission.

> Metadata is read from Music and Spotify, plus the active browser tab **only
> when its host is on a media allow-list** — a bank or mail tab is never read,
> and there are tests asserting exactly that.

### Both apps update themselves

- **Mac** — in-app updater. Update artifacts are signed with minisign, and the
  app checks a manifest published with each release.
- **Android** — the APK is now built with `assembleRelease` and signed with a
  **stable release key**. This is what makes in-place updates possible at all:
  Android only lets an APK replace one signed by the same certificate, and
  earlier releases shipped a debug key that changed every build.

> ⚠️ **Upgrading from v1.0.0 or earlier requires one manual uninstall + install.**
> The old APKs were debug-signed, so Android will refuse to update over them.
> This is a one-time break; every release after v2.0.0 updates in place.

### Themes

- **Light and dark on both apps**, following the system or pinned manually, with
  a warm palette and adjustable glass on the Mac.
- The Android light palette was **measured, not eyeballed** — retuned until the
  worst text/background contrast pair reached 4.58:1.

### Android

- **Device management** — remembered Macs, Quick Connect, Disconnect, and
  switching between Macs. Available Macs are discovered over mDNS.
- **Clipboard history** for the session, both directions. Deliberately
  memory-only and capped: everything you copy crosses this link, so persisting
  it would turn a convenience into a plaintext log of passwords and one-time
  codes.
- **Quick Settings tiles** for the connection and the accessibility service.
- **Lock your phone from the Mac**, via accessibility or device admin. There is
  deliberately **no unlock** — Android offers no such API at any privilege a
  sideloaded app can reach, and a Mac that could unlock your phone would defeat
  the lock screen.
- Crash fixes, and the app's first unit-test suite — now run in CI before any
  APK is published.

### Mac

- **Window-wide drag & drop** for sending files, not just the Files tab.
- **Configurable mirror quality** on both transports.
- Screen control and auto-clipboard are now **separate grants** — you can let
  the Mac see your clipboard without letting it drive your screen.
- `control-unavailable` now carries a reason, so the Mac can say *why* a tap
  did nothing instead of failing silently.
- Fixes: the tray's "Paused until" rendered UTC while claiming local time;
  photo-sync dropped `photos-changed` events that arrived mid-pass; the phone's
  player card was blank for the first three seconds after connecting.

### Known limitations

- The macOS app is **ad-hoc signed and not notarized** — notarization needs a paid
  Apple Developer account. First launch is right-click → **Open**, or clear the
  quarantine flag with
  `xattr -dr com.apple.quarantine /Applications/DroidDock.app`.
- Optional AES-256-GCM covers **JSON control messages only**. Binary frames —
  file chunks, thumbnails, mirror video — remain in the clear. This is not
  end-to-end encryption of everything, and nothing in the UI claims it is.
- Only one copy of DroidDock can run at a time; they compete for port 48484.
- On Android 13+, sideloaded apps need *Settings → Apps → DroidDock → ⋮ → Allow
  restricted settings* before the accessibility service can be enabled — and
  **reinstalling turns it off again**. Without it, Mac-side taps and swipes do
  nothing.

**Full commit log:** https://github.com/himanshudev28/MacDroid/compare/v1.0.0...v2.0.0

---

## v1.0.0

First release of the Tauri macOS client alongside the Android app, replacing the
retired Electron client. Covers the AirSync parity work (Tiers B–D) and the
runtime fixes found while verifying it on hardware — including a startup
deadlock that made the app appear dead, and several failures that were silent
before they were made visible.
