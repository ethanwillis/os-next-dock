# OS Next Dock (ZigDock)

A native macOS launcher, Cmd-Tab switcher and optional virtual desktop manager. Zig owns pins, running-app identity, switcher order and window assignments. No web view, process polling or animation loop.

## Install on a Mac

Download the **DMG** and its **.sha256** file from [Releases](https://github.com/ethanwillis/os-next-dock/releases/latest). The installer supports **macOS 14 and later**, on Apple silicon and Intel. No Zig, Xcode or administrator account is needed.

1. In the download folder, verify both files together with `shasum -a 256 -c OS-Next-Dock-1.0.0.dmg.sha256` (substitute the downloaded version). Do not use the image if the check fails. Release builds are ad-hoc signed, not Apple-notarized. If Gatekeeper blocks opening a verified download you trust, use **System Settings → Privacy & Security → Open Anyway** for this app. Don't disable Gatekeeper.
2. Open the image and double-click **Install OS Next Dock**. Exit fullscreen and quit any foreground ZigDock preview first. Review **Your Dock** and choose **Install**. The assistant copies `ZigDock.app` into `~/Applications` for your account. An update restores Apple’s Dock before stopping the old services, so you can pause after the copy.
3. **Copy my Apple Dock settings** is on by default. It reads Finder and pinned apps in order, the screen edge and auto-hide. It skips stacks, documents, spacers, recent apps and web links. Existing ZigDock files win individually, even an intentionally empty pin list. No Apple pin is changed. Uncheck the option for a fresh configuration when there are no saved settings.
4. In **Activation**, open **Accessibility** to allow the selected `~/Applications/ZigDock.app` if you want window fitting, workspaces or a shortcut that is already taken. Remove a stale ZigDock entry with **−** before adding the new copy. Setup cannot grant this permission for you.
5. **Make Default** runs ZigDock now and at login. It checks Command-Tab before and after stopping Apple’s Dock. This disables Mission Control, Spaces, hot corners and Launchpad. The replacement fullscreen helper supports **macOS 14 only**. To keep Apple’s features, choose **Keep Apple’s Dock hidden** instead. That leaves Apple’s process running. If macOS refuses the switch, review the error, grant access if needed and retry or use hidden mode. Setup never silently switches modes.

After setup you can eject the image. Right-click the menu bar icon for settings. **Not Now** leaves the app installed without switching; reopen the assistant to finish.

**Restore or uninstall:** exit fullscreen, reopen the DMG and choose **Restore Apple’s Dock…** on the welcome screen. This restores Apple’s service and any saved hide preferences, then removes ZigDock’s login items. Only then move `~/Applications/ZigDock.app` to the Trash. Saved pins and settings remain. Without the DMG, run these installed commands in Terminal:

```sh
~/Applications/ZigDock.app/Contents/Resources/scripts/zig-dock status
~/Applications/ZigDock.app/Contents/Resources/scripts/use-dock apple
```

## Build and try it without switching Docks

Requires macOS, Xcode Command Line Tools (`xcode-select --install`) and **Zig 0.16.x**. Build on the Mac that will run it:

```sh
make
make run      # foreground preview; Ctrl-C to close
make test     # settings, pins, strip, switcher, workspaces and video cropping
```

If Zig isn’t on PATH, `make` also checks Homebrew’s standard locations. To select a compiler explicitly, use `make ZIG=/absolute/path/to/zig`. The release bundle is `build/ZigDock.app`. Close the foreground preview before enabling the login service.

## Using the bar

- **Click the ZigDock icon in the macOS menu bar to show the Dock.** Without imported or saved settings it starts hidden. There is no edge hotspot: moving to an edge, pausing there, or resizing a window will not open the bar or intercept an app’s clicks. In full screen, reveal the macOS menu bar first.
- Click the menu bar icon again to dismiss. Selecting an app or clicking back into another window also hides the Dock. You have six seconds to reach the strip after summoning it; once there, it stays open under your pointer, during a drag, or while using an icon’s menu. Moving away hides it after a short grace period.
- **Right-click or Control-click the ZigDock menu bar icon for settings.** Uncheck **Automatically Hide Dock** to keep the bar visible. Choose **Bottom**, **Top**, **Left**, or **Right** to set its position. Both settings persist across restarts. When auto-hide is off, a normal click opens settings.
- Drag a local `.app` from Finder onto the strip. The blue marker shows where it will be pinned. Drag along the strip to reorder: sideways on Top/Bottom, up or down on Left/Right.
- Click an icon to open or reactivate the app. A dot means it is running. Pinned apps come first (from the left on a row, from the top on a column); unpinned running apps follow the divider. To pin a running app, drag it before the divider or right-click and choose **Keep in Dock**.
- Drag a pin away from the strip and release, or right-click and choose **Remove from Dock**, to unpin it. This never deletes or quits the app. A running app moves across the divider and disappears only when its last instance exits.
- Right-click a running app and choose **Force Quit…** to stop it without saving. Confirm **Force Quit** or choose **Cancel**. If several instances share an icon, this targets the most recently active live instance when you opened the menu. Pinned apps stay pinned.
- The bar centers on the chosen edge of the primary display’s usable area. Top sits below the menu bar. Icons stay upright and shrink or scroll to fit.

### Fitting windows around a persistent Dock

Uncheck **Automatically Hide Dock** and choose **Allow Window Fitting…** in Dock settings. Enable the installed ZigDock in **System Settings → Privacy & Security → Accessibility**. Reopen the Dock menu and look for **Window Fitting: On**, or check `./scripts/zig-dock status`. Cmd-Tab readiness does not imply window access. Run only one ZigDock instance. Workspaces can stay off.

After an ad-hoc update, macOS can show an enabled entry for the old build while denying access to the new one. Remove the outdated ZigDock entry with **−**, then drag `~/Applications/ZigDock.app` (or `build/ZigDock.app` for a source build) from Finder into the list and enable it. If you have a code signing identity, use the same one across builds with `make SIGN_IDENTITY="Apple Development: …"` to keep a stable identity.

ZigDock moves overlapping windows just far enough to clear the bar. If moving isn’t enough, it reduces the height for Top/Bottom or the width for Left/Right. It checks existing windows, new windows and the final frame after moving, resizing or maximizing. Windows beside the strip, windows centered on other displays, dialogs and fullscreen video are left alone. Apps that restrict positioning or enforce minimum sizes may still overlap.

Changing edges, turning auto-hide back on or quitting normally releases the space. ZigDock restores a window only if it still has the frame ZigDock gave it. With auto-hide on, even a visible, temporarily summoned Dock leaves windows alone. Without Accessibility access the persistent bar still works, but it can cover windows. This does not change macOS’s system-wide usable screen area.

The bar follows regular GUI apps, not background processes or menu-bar helpers. It identifies an app by its resolved bundle path: two copies in different directories are distinct. Pins survive restarts and disconnected volumes. If you move a pinned app, remove the old pin and drop the new one.

## Fullscreen without Apple’s Dock (macOS 14)

`./scripts/use-dock zig` starts the fullscreen service now and at login on compatible macOS 14 builds. Use the normal green button, Control-Command-F or the player’s own fullscreen button. Reopen an app if it cached the missing service. No Accessibility or screen recording permission is required for this feature.

To test fullscreen for one session without installing it, first make sure Apple’s Dock is already disabled and unloaded. From the project directory after `make`:

```sh
./scripts/fullscreen start
./scripts/fullscreen status
# Exit fullscreen before stopping the service.
./scripts/fullscreen stop
```

`fullscreen status` shows whether the service starts at login. `fullscreen stop` also removes the fullscreen login item if installed. Switching to Apple’s Dock or `zig-hidden` releases the endpoint first. If a presentation is active, exit it and let the animation finish before retrying.

The persistent ZigDock bar steps aside while the frontmost app presents on the primary display and returns after the exit animation. Auto-hide still allows you to summon the bar deliberately. If the helper is unresponsive or you deleted the build, exit fullscreen in all apps first. Rebuild and retry `./scripts/fullscreen stop`, or unload the job with `launchctl bootout "gui/$(id -u)/local.zigdock.fullscreen"` and run `./scripts/fullscreen stop` to remove its login item before restoring Apple’s Dock.

The separate `local.zigdock.fullscreen` helper answers `com.apple.dock.fullscreen` requests in your GUI session using private Sonoma interfaces. It gives AppKit a temporary, unmanaged overlay instead of treating your desktop as a writable fullscreen tile. The application renders its own window on the same desktop. Other windows can still appear over it. This is not native Spaces, Split View or Mission Control. Unsupported apps or macOS releases may refuse fullscreen. Use `zig-hidden` if you need Apple’s full implementation.

## Fullscreen video without Apple’s Dock

If the browser’s button flickers or returns to the page, the following viewer is independent of the experimental service. Apple’s fullscreen and Spaces services normally live in the same Dock process.

To leave Apple’s Dock stopped on **macOS 14+**, with the macOS 14+ SDK at build time, use **Control-Option-Command-F** instead. This works independently of virtual desktops.

1. Start playback in the browser. Press the shortcut or choose **Fullscreen Video…** from ZigDock’s settings.
2. In the macOS sharing picker, select just the browser window. On the live preview, drag a rectangle around the video.
3. The selected area fills the display without stretching. **Escape**, a click in the fullscreen view, or the same shortcut exits. Switching desktops or choosing another app in ZigDock also closes the view.

This is a local live view, not a fix to the website’s button. Audio and playback stay in the browser. Use the browser’s keyboard controls or exit to interact with the page. Enlarge the original player first for a sharper picture; the whole source window is sampled at up to 1920×1080. Protected streams may appear black. The bundled viewer runs only while requested, uses the single-window picker each time, and doesn’t request blanket screen access, record to disk or intercept network traffic.

## Virtual workspaces

Right-click the menu bar icon and choose **Workspaces → Enable Workspaces**. Allow ZigDock in **System Settings → Privacy & Security → Accessibility**, then choose Enable again. Only one ZigDock instance should run. If a shortcut is taken, use its menu command.

- **Control-Option-1…9** switches all displays together. Empty workspaces are available immediately.
- **Control-Option-Shift-1…9** sends the focused window and leaves you on the current workspace. Two windows of the same app can live on different workspaces. New windows join the current one.
- The launcher and Cmd-Tab remain global. Selecting an app prefers a window here, otherwise switches to its last-used window’s workspace. Hovering or cancelling does not switch.

These aren’t native Spaces. ZigDock moves inactive standard windows to an outside screen corner and restores their positions without minimizing them into Apple’s Dock. Parking does not resize windows. A persistent bar fits them when they return. A narrow sliver may remain visible. Dialogs and windows that do not support positioning can stay visible. This isn’t a privacy boundary.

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
| `./scripts/use-dock zig` | Start ZigDock at login, require its managed process to report a ready Cmd-Tab hook, then persistently disable and unload Apple’s Dock. Verify the **same** ZigDock PID is still ready. On compatible macOS 14 builds, install and verify the fullscreen companion at login. |
| `./scripts/use-dock zig-hidden` | Run ZigDock at login; keep Apple’s service running but autohide its bar. The reveal delay defaults to 2 seconds; e.g. `./scripts/use-dock zig-hidden 5`. **This does not release Apple Dock memory.** |
| `./scripts/use-dock apple` | Restore Apple’s service and any saved autohide settings first, then stop ZigDock and remove its login item. |
| `./scripts/zig-dock enable` / `disable` / `status` | Start the launcher alone, stop ZigDock and its installed fullscreen companion, or inspect both services and Cmd-Tab readiness. Does not change Apple’s Dock. |
| `./scripts/apple-dock enable` / `disable` / `status` | Start, attempt to stop persistently, or inspect Apple’s Dock independently. Does not install or remove ZigDock. |

**What stops:** Mission Control, native Spaces switching, Launchpad, hot corners and Apple’s app switcher are hosted by Apple’s Dock. Stopping that process removes its implementation of those features and can prevent native fullscreen. ZigDock’s workspaces and fullscreen video are separate alternatives, not a system Spaces service. The scripts leave Finder, WindowServer, other applications and their windows alone.

Keep Terminal open for the first switch. If macOS protects `com.apple.Dock.agent`, it may refuse the disable or boot-out. Strict mode reports failure and attempts to restore the prior usable setup. If the replacement hook fails the second check, the script brings back an Apple Dock it just stopped before rolling back ZigDock. No `sudo`, SIP changes, system-file edits or kill loops. **If Apple’s Dock stays running, its process memory has not been freed.**

**Recovery:** exit fullscreen and run `./scripts/use-dock apple` from Terminal. If the helper can’t respond, follow the fullscreen recovery steps above. If the scripts are unavailable, move `~/Library/LaunchAgents/local.zigdock.fullscreen.plist` out of `LaunchAgents` if installed, run `launchctl enable "gui/$(id -u)/com.apple.Dock.agent"` as that user and log out and back in. That restores service startup, not preferences left by `zig-hidden`: use the restore script for those.

`~/Library/LaunchAgents/local.zigdock.agent.plist` and the fullscreen companion `local.zigdock.fullscreen.plist` point to the bundle that enabled them. The installer uses `~/Applications/ZigDock.app`; the source commands use `build/ZigDock.app` **in this project**. Keep the active bundle available at login. Restore Apple’s Dock before moving the bundle, cleaning an active source build or upgrading macOS beyond Sonoma. `~/Library/Logs/ZigDock/agent.log` holds startup errors. Hidden mode saves the original `autohide` and `autohide-delay` values (including absent keys) under `~/Library/Application Support/local.zigdock.scripts/` and restarts Apple’s Dock to apply them; leave this directory in place until restored. The CLI switch commands do not import pins.

## Saved pins and settings

`~/Library/Application Support/ZigDock/pins.json` stores the ordered paths. `session.lock` prevents two instances from overwriting each other’s changes. `switcher.status` records the process ID and hook state for the control scripts; a missing marker, wrong PID, or ready marker older than the current process does not authorize a cutover. Edits to pins use an atomic rename; if a save fails, the UI keeps the previous order. With ZigDock stopped, move a malformed pin file aside to start fresh. `ZIG_DOCK_DATA_DIR=/absolute/path make run` uses a separate preview store.

`position` stores the edge; `autohide` stores `on` or `off`. Both live beside the pins but are saved independently. A missing or invalid setting defaults to Bottom or auto-hide on. Each change is saved atomically before it is applied, so a failed save does not move the bar or change its mode.

## Memory and verification

The strip draws into one nonactivating panel and rasterizes icons at display size. The switcher creates a second panel only while visible. One release run on Apple Silicon/macOS 14.5 with nine running apps at 2× measured **12.5 MiB physical footprint** with just the bar and **16.0 MiB** with the switcher displayed (30.0 and 34.5 MiB resident respectively). These are samples, not memory ceilings or net system savings.

Native GUI checks exercised all four real menu choices, screen-edge anchoring, upright icon artwork, vertical pin dragging and restoration of the checked edge in a fresh process. Launcher and Cmd-Tab checks exercised file-URL dragging, clicks, hover highlighting without stealing focus, immediate hover-and-release activation, keyboard cycling from the hovered icon, unhide, quick MRU toggle and Escape cancellation. `make test` covers the model, storage, strip layout and switch sessions. `./scripts/test/selftest` exercises cutover, refusal and rollback against isolated service fixtures and a disposable preference domain; it never disables the real Apple Dock.

## Build and publish an installer

On macOS with Zig 0.16.x and the macOS 14+ SDK, run `make test-installer` for migration and isolated install, upgrade and recovery checks. `make release VERSION=1.0.0` builds a universal, compressed disk image and matching SHA-256 file under `dist/`. It builds in temporary directories without touching the active source bundle. To sign and notarize locally, set `SIGN_IDENTITY` to a Developer ID Application identity and `NOTARY_PROFILE` to an existing `notarytool` keychain profile. Keep certificates and credentials outside this repository.

The [Release workflow](https://github.com/ethanwillis/os-next-dock/actions/workflows/release.yml) tests and packages a `vX.Y.Z` tag on the default branch. Push the tag to create a release with both assets, or publish a GitHub release against an existing tag. A manual run for an existing tag can regenerate the assets. A manual run on a branch with no tag only produces an Actions artifact. GitHub builds use ad-hoc signing.

## License

ZigDock is licensed under the [GNU Affero General Public License v3.0](LICENSE) (`AGPL-3.0-only`).
