# MX Forward

A small native macOS app that remaps the MX Master 3S via **Bluetooth or a Logi Bolt USB receiver**, with no Logitech runtime dependency.

Pair your mice in macOS Bluetooth settings, or plug in their paired Bolt receivers. MX Forward discovers all connected MX Master 3S mice, including multiple mice on one receiver. They share mappings, but each mouse tracks its own gestures and restores its own native settings. Pause applies to all mice.

A lightweight agent owns the mouse and menu bar; the settings UI is a separate process. Everything is also editable as JSON at `~/.config/mx-forward/config.json`.

Completely LLM generated, no code is read.

## Build

Requires macOS 14+ and Swift 6 CLI tools. No third-party dependencies.

```sh
./scripts/build-app.sh
./scripts/install-app.sh
open '/Applications/MX Forward.app'
```

Close the settings UI and stop any running agent before packaging. Builds use a stable code-signing certificate (not ad-hoc, not notarized); set `MX_FORWARD_SIGN_IDENTITY` to choose one.

## Button actions

Each extra button supports click, double click, hold, and drag actions. Double click follows macOS’s double-click speed. Assigning it delays the single-click action while waiting for a second press. Left and right clicks retain their native behavior.

## Open App

Choose **Open App** and select an application to launch it or bring it to the front. When a button also has a hold action, drag far enough to trigger a direction before the hold delay expires. Only the first action fires.

On buttons with an app assigned to a drag direction, start dragging to show the four-way overlay and cancel the hold timer. Keep the button pressed to change the highlighted direction. Release to run the highlighted action, or move back to the center and release to cancel. Holding still triggers the usual hold action without showing the overlay.

JSON accepts an app name in /Applications (`{"app": "Slack"}`) or a full path (`{"app": "/Applications/Heron.app"}`).

## Button scripts

Choose **Run script** for any button action, then choose a script or enter its absolute path (`~` is supported). Scripts must be executable (`chmod +x /path/to/script`) and start with an interpreter line such as `#!/bin/zsh` or `#!/usr/bin/env python3`.

Scripts run without opening Terminal, with their own folder as the working directory. They inherit the agent’s environment, so use absolute paths for tools outside the system PATH. Input and output go to `/dev/null`. Repeated triggers for the same script are ignored until it exits. Test mode logs the action without running it.

The equivalent JSON action is `{"script": "~/Scripts/action.sh"}`.
