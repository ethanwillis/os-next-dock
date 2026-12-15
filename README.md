# ZigDock

A native macOS launcher, Cmd-Tab switcher and optional virtual desktop manager. Zig owns pins, running-app identity, switcher order and window assignments. No web view, process polling or animation loop.

## Build and try it without switching Docks

Requires macOS, Xcode Command Line Tools (`xcode-select --install`) and **Zig 0.16.x**. Build on the Mac that will run it:

```sh
make
make run      # foreground preview; Ctrl-C to close
make test     # settings, pins, strip, switcher, workspaces and video cropping
```

If Zig isn’t on PATH, `make` also checks Homebrew’s standard locations. To select a compiler explicitly, use `make ZIG=/absolute/path/to/zig`. The release bundle is `build/ZigDock.app`. Close the foreground preview before enabling the login service.

## Using the bar

- **Click the ZigDock icon in the macOS menu bar to show the Dock.** It starts hidden. There is no edge hotspot: moving to an edge, pausing there, or resizing a window will not open the bar or intercept an app’s clicks. In full screen, reveal the macOS menu bar first.
- Click the menu bar icon again to dismiss. Selecting an app or clicking back into another window also hides the Dock. You have six seconds to reach the strip after summoning it; once there, it stays open under your pointer, during a drag, or while using an icon’s menu. Moving away hides it after a short grace period.
- **Right-click or Control-click the ZigDock menu bar icon for settings.** Uncheck **Automatically Hide Dock** to keep the bar visible. Choose **Bottom**, **Top**, **Left**, or **Right** to set its position. Both settings persist across restarts. When auto-hide is off, a normal click opens settings.
- Drag a local `.app` from Finder onto the strip. The blue marker shows where it will be pinned. Drag along the strip to reorder: sideways on Top/Bottom, up or down on Left/Right.
- Click an icon to open or reactivate the app. A dot means it is running. Pinned apps come first (from the left on a row, from the top on a column); unpinned running apps follow the divider. To pin a running app, drag it before the divider or right-click and choose **Keep in Dock**.
- Drag a pin away from the strip and release, or right-click and choose **Remove from Dock**, to unpin it. This never deletes or quits the app. A running app moves across the divider and disappears only when its last instance exits.
- The bar centers on the chosen edge of the primary display’s usable area. Top sits below the menu bar. Icons stay upright and shrink or scroll to fit. ZigDock does not reserve desktop space or resize any application windows.

The bar follows regular GUI apps, not background processes or menu-bar helpers. It identifies an app by its resolved bundle path: two copies in different directories are distinct. Pins survive restarts and disconnected volumes. If you move a pinned app, remove the old pin and drop the new one.

## Fullscreen video without Apple’s Dock

The browser’s fullscreen button can flicker and return to the page when macOS can’t create a fullscreen Space. On **macOS 14+**, with the macOS 14+ SDK at build time, use **Control-Option-Command-F** instead. This works independently of virtual desktops.

1. Start playback in the browser. Press the shortcut or choose **Fullscreen Video…** from ZigDock’s settings.
2. In the macOS sharing picker, select just the browser window. On the live preview, drag a rectangle around the video.
3. The selected area fills the display without stretching. **Escape**, a click in the fullscreen view, or the same shortcut exits. Switching desktops or choosing another app in ZigDock also closes the view.

This is a local live view, not a fix to the website’s button. Audio and playback stay in the browser. Use the browser’s keyboard controls or exit to interact with the page. Enlarge the original player first for a sharper picture; the whole source window is sampled at up to 1920×1080. Protected streams may appear black. The bundled viewer runs only while requested, uses the single-window picker each time, and doesn’t request blanket screen access, record to disk or intercept network traffic.

## Virtual workspaces

Right-click the menu bar icon and choose **Workspaces → Enable Workspaces**. Allow ZigDock in **System Settings → Privacy & Security → Accessibility**, then choose Enable again. Only one ZigDock instance should run. If a shortcut is taken, use its menu command.

- **Control-Option-1…9** switches all displays together. Empty workspaces are available immediately.
- **Control-Option-Shift-1…9** sends the focused window and leaves you on the current workspace. Two windows of the same app can live on different workspaces. New windows join the current one.
- The launcher and Cmd-Tab remain global. Selecting an app prefers a window here, otherwise switches to its last-used window’s workspace. Hovering or cancelling does not switch.

These aren’t native Spaces. ZigDock moves inactive standard windows to an outside screen corner and restores their positions, without changing their sizes or minimizing them into Apple’s Dock. A narrow sliver may remain visible. Dialogs and windows that do not support positioning can stay visible. This isn’t a privacy boundary.

**Gather Windows on 1**, disabling workspaces or an orderly quit restores the windows. A monitor layout change gathers them too. Only the on/off choice persists in `workspaces` beside `pins.json`; each session starts on 1. After a forced quit, re-enable workspaces and use **Recover Corner Windows…** to center stranded windows. Their original positions are lost. Restore Accessibility access before gathering if it was revoked.

## Cmd-Tab

Hold **Command** and press **Tab**. While still holding Command, hover over an app icon to highlight it without clicking or moving focus. **Tab** and **Shift-Tab** cycle forward and backward from the highlighted app; a stationary pointer does not override the keyboard. Release **Command** to activate the highlighted app, or press **Escape** to cancel. A quick Cmd-Tab still toggles between the two most recently active apps.

Hover tracking is limited to the visible switcher. Its list includes hidden apps, not stopped pins or background helpers. Activation history starts when ZigDock starts. The order stays fixed during a gesture; apps that quit are removed, never relaunched. The panel shares the bar’s icon cache and is released when dismissed.

**No Accessibility permission is required when the shortcuts are free.** ZigDock registers Cmd-Tab and Cmd-Shift-Tab with macOS. It listens for modifier changes to detect Command release, not for ordinary typing, and only registers Cmd-Escape and Cmd-Shift-Escape while the switcher is open. If another app owns a shortcut, macOS can refuse the registration. ZigDock does not change system shortcut settings.

To check the **login agent’s** shortcut registration without touching Apple’s Dock:

```sh
./scripts/zig-dock enable
./scripts/zig-dock status       # look for “Cmd-Tab switcher: ready”
```

If the agent reports **unavailable**, quit other switchers or ZigDock previews that own these shortcuts. Restart with `launchctl kickstart -k "gui/$(id -u)/local.zigdock.agent"` and check status again. For coexistence with Apple’s running Dock, an agent you explicitly allow in **System Settings → Privacy & Security → Accessibility** uses its session shortcut filter instead. A Terminal preview can inherit Terminal’s permission; only the managed process’s status proves the login agent is ready. Secure Input can prevent shortcut delivery.

## Switching Docks at login

Run these commands from the project directory as the logged-in GUI user, **without `sudo`**. Building and previewing do not install a login item or change Apple Dock settings. macOS does not offer a “default Dock” registration; these scripts manage per-user launchd services instead.

| Command | Result |
| --- | --- |
| `./scripts/use-dock zig` | Memory-saving mode: start ZigDock at login, require its managed process to report a ready Cmd-Tab hook, then persistently disable and unload Apple’s Dock. Check that the Apple service and process are gone and that the **same** ZigDock PID is still ready. Fail rather than silently hiding Apple’s Dock. |
| `./scripts/use-dock zig-hidden` | Run ZigDock at login; keep Apple’s service running but autohide its bar. The reveal delay defaults to 2 seconds; e.g. `./scripts/use-dock zig-hidden 5`. **This does not release Apple Dock memory.** |
| `./scripts/use-dock apple` | Restore Apple’s service and any saved autohide settings first, then stop ZigDock and remove its login item. |
| `./scripts/zig-dock enable` / `disable` / `status` | Start or stop ZigDock now and at login, or inspect its service and Cmd-Tab readiness. Does not change Apple’s Dock. |
| `./scripts/apple-dock enable` / `disable` / `status` | Start, attempt to stop persistently, or inspect Apple’s Dock independently. Does not install or remove ZigDock. |

**What stops:** Mission Control, native Spaces switching, Launchpad, hot corners and Apple’s app switcher are hosted by Apple’s Dock. Stopping that process removes its implementation of those features and can prevent native fullscreen. ZigDock’s workspaces and fullscreen video are separate alternatives, not a system Spaces service. The scripts leave Finder, WindowServer, other applications and their windows alone.

Keep Terminal open for the first switch. If macOS protects `com.apple.Dock.agent`, it may refuse the disable or boot-out. Strict mode reports failure and attempts to restore the prior usable setup. If the replacement hook fails the second check, the script brings back an Apple Dock it just stopped before rolling back ZigDock. No `sudo`, SIP changes, system-file edits or kill loops. **If Apple’s Dock stays running, its process memory has not been freed.**

**Recovery:** run `./scripts/use-dock apple` from Terminal. It works without rebuilding ZigDock. If Apple’s service is disabled and the scripts are unavailable, run `launchctl enable "gui/$(id -u)/com.apple.Dock.agent"` as that user and log out and back in. That restores service startup, not preferences left by `zig-hidden`: use the restore script for those.

The login plist is `~/Library/LaunchAgents/local.zigdock.agent.plist`; it points to the built bundle **in this project**. Keep the folder downloaded and available at login. Disable the agent before moving the folder or running `make clean`. `~/Library/Logs/ZigDock/agent.log` holds startup errors. Hidden mode saves the original `autohide` and `autohide-delay` values (including absent keys) under `~/Library/Application Support/local.zigdock.scripts/` and restarts Apple’s Dock to apply them; leave this directory in place until restored. No Apple Dock pin list is imported or modified.

## Saved pins and settings

`~/Library/Application Support/ZigDock/pins.json` stores the ordered paths. `session.lock` prevents two instances from overwriting each other’s changes. `switcher.status` records the process ID and hook state for the control scripts; a missing marker, wrong PID, or ready marker older than the current process does not authorize a cutover. Edits to pins use an atomic rename; if a save fails, the UI keeps the previous order. With ZigDock stopped, move a malformed pin file aside to start fresh. `ZIG_DOCK_DATA_DIR=/absolute/path make run` uses a separate preview store.

`position` stores the edge; `autohide` stores `on` or `off`. Both live beside the pins but are saved independently. A missing or invalid setting defaults to Bottom or auto-hide on. Each change is saved atomically before it is applied, so a failed save does not move the bar or change its mode.

## Memory and verification

The strip draws into one nonactivating panel and rasterizes icons at display size. The switcher creates a second panel only while visible. One release run on Apple Silicon/macOS 14.5 with nine running apps at 2× measured **12.5 MiB physical footprint** with just the bar and **16.0 MiB** with the switcher displayed (30.0 and 34.5 MiB resident respectively). These are samples, not memory ceilings or net system savings.

Native GUI checks exercised all four real menu choices, screen-edge anchoring, upright icon artwork, vertical pin dragging and restoration of the checked edge in a fresh process. Launcher and Cmd-Tab checks exercised file-URL dragging, clicks, hover highlighting without stealing focus, immediate hover-and-release activation, keyboard cycling from the hovered icon, unhide, quick MRU toggle and Escape cancellation. `make test` covers the model, storage, strip layout and switch sessions. `./scripts/test/selftest` exercises cutover, refusal and rollback against isolated service fixtures and a disposable preference domain; it never disables the real Apple Dock.

## License

ZigDock is licensed under the [GNU Affero General Public License v3.0](LICENSE) (`AGPL-3.0-only`).
