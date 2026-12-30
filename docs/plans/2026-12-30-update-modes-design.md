# Update Modes — Design

## Purpose

Countdown runs for weeks at a time, and Sparkle only installs a downloaded
update when the app quits. Let people choose how updates reach them, and make
sure a downloaded one gets installed or offered.

## Behaviour

Settings → General → Updates offers three modes:

- **Install automatically** — checks daily, downloads, then installs and
  relaunches once there is no meeting counting down or in progress and the Mac
  has had no input for five minutes.
- **Download and ask** — checks daily, downloads, then shows a small window
  offering **Install and Relaunch** or **Later**. It waits for any meeting to
  finish and does not take keyboard focus. This is the default.
- **Don't check** — only the **Check now** button looks for updates.

While an update is waiting, the menu bar pop-up shows a banner with an
**Install** button, whichever mode is on. The window is shown once per
download. Sparkle always installs a waiting update when the app quits, so
the window says so.

## Existing users

The mode is read from Sparkle's own settings. Checks off means Don't check.
Anyone who had ticked Sparkle's "automatically download and install" gets
Install automatically; everyone else gets Download and ask.

## Implementation

- Both checking modes turn on Sparkle's automatic downloads. The app keeps one
  extra setting, `asksBeforeInstallingUpdates`, to tell them apart.
- `UpdateManager` is Sparkle's delegate. It keeps the install handler Sparkle
  supplies and re-evaluates every minute while an update waits.
- Tests and preview builds never start the updater or touch its settings: they
  share the installed app's bundle identifier, so would change its settings.
