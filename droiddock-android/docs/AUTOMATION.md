# Automating DroidDock (Tasker, MacroDroid, Automate, adb)

DroidDock on Android accepts two broadcasts that pause and resume the link to the Mac.
They do exactly what the Pause control in the app does, nothing more.

## Turn it on first

The feature is **off by default**. In the DroidDock app, enable
**Settings > Connection > Allow automation apps**. DroidDock then shows an
**automation key** (32 characters). Copy it: every broadcast must carry it.

- Without the right key a broadcast is ignored, silently.
- "New key" replaces the key; the old one stops working at once.
- Switching the feature off keeps the key, so your tasks work again when you switch it back on.
- The key never leaves the phone and is not part of Android backups.

## The broadcasts

| What | Action | Extras |
|---|---|---|
| Pause the link | `com.droiddock.app.action.PAUSE` | `key` (required), `minutes` (optional) |
| Resume the link | `com.droiddock.app.action.RESUME` | `key` (required) |

- `minutes`: resume automatically after this many minutes (1 to 10080, one week).
  Leave it out to pause until you resume. A value that is not a whole number in that
  range makes DroidDock ignore the broadcast.
- Always send the broadcast **to the DroidDock app explicitly** (package and class below).
  Android does not deliver a broadcast with no target to an app that is not running.

| Field | Value |
|---|---|
| Package | `com.droiddock.app` |
| Class | `com.droiddock.app.AutomationReceiver` |
| Target | Broadcast Receiver |

## Tasker

Task > `+` > System > **Send Intent**:

- Action: `com.droiddock.app.action.PAUSE`
- Extra: `key:YOUR_KEY`
- Extra: `minutes:30` (optional)
- Package: `com.droiddock.app`
- Class: `com.droiddock.app.AutomationReceiver`
- Target: `Broadcast Receiver`

Use `com.droiddock.app.action.RESUME` with only the `key` extra to resume.

Example profiles: pause when you leave home Wi-Fi and resume when you are back; pause
while a "Do not disturb" or "Sleep" profile is active; pause below 15 % battery.

## MacroDroid / Automate

Use the "Send Intent" action (MacroDroid) or the "Broadcast send" block (Automate) with the
same action, package, class and extras. Extras are strings.

## adb

```sh
adb shell am broadcast -n com.droiddock.app/.AutomationReceiver \
  -a com.droiddock.app.action.PAUSE --es key YOUR_KEY --ei minutes 30

adb shell am broadcast -n com.droiddock.app/.AutomationReceiver \
  -a com.droiddock.app.action.RESUME --es key YOUR_KEY
```

## Notes

- DroidDock shows the link as paused, exactly as if you had paused it in the app. It does not
  say that an automation did it.
- Resume also clears a manual Disconnect, like Quick Connect does.
- If DroidDock's background service is not running when RESUME arrives, Android may refuse
  to start it from the background. The pause is cleared either way, and DroidDock asks Android
  to try the service again in the background (first after about two minutes, then less often,
  a handful of times). Android can refuse those too; the link then comes back the next time you
  open DroidDock or use its tile or widget.
- While the feature is switched off, Android does not deliver these broadcasts to DroidDock at
  all, so they cannot start the app.
- Treat the key like a password. Any app you give it to can pause and resume your link.
