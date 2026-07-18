# Conductor

![Conductor overview](assets/conductor-overview.png)

A simple menu bar icon manager for macOS — a lightweight, free take on Bartender.

Conductor lives in your menu bar, lists every status bar icon, and lets you
show/hide and reorder them from a single popover.

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-blue) ![Swift](https://img.shields.io/badge/Swift-5.10-orange)

## Download

Download the latest `Conductor-*-macOS.zip` from
[GitHub Releases](https://github.com/jojonki/Conductor/releases), unzip it, and
move `Conductor.app` to Applications.

Release builds are currently ad-hoc signed rather than Apple-notarized. On the
first launch, Control-click the app, choose **Open**, then confirm **Open**.

## Features

- **Icon list** — enumerates all menu bar status items (via the Accessibility
  API) with real app names and icons, split into *Visible* and *Hidden*
  sections.
- **Show / Hide** — click the eye button on a row to move that icon into or
  out of the hidden zone.
- **Reorder** — drag rows in the list to rearrange the actual menu bar icons.
- **Collapse** — the `❘` separator marks the hidden zone. Collapsing (switch in
  the popover, click on the separator, or right-click menu) pushes everything
  left of it off screen. The state persists across relaunches.
- **Icon previews** *(optional)* — with Screen Recording permission, rows show
  live thumbnails of the real menu bar icons instead of app icons.

## How it works

Conductor places two status items: a main button and a `❘` separator. Icons
left of the separator form the *hidden zone*; collapsing stretches the
separator so that zone slides off screen (the Hidden Bar / Dozer trick, adapted
for macOS 26 where the menu bar is laid out by Control Center). Moving icons is
done by synthesizing `⌘`-drags, which is why Accessibility permission is
required. Icons are enumerated through each app's `AXExtrasMenuBar`
accessibility element, so names and positions are accurate even on macOS 26,
where the CG window list attributes every status item to Control Center.

## Build & run

```bash
./scripts/build-app.sh     # builds dist/Conductor.app (release)
open dist/Conductor.app
```

To publish a release, push a semantic-version tag. GitHub Actions builds a
universal macOS app (Apple Silicon + Intel), adds the version from the tag, and
publishes the ZIP and its SHA-256 checksum:

```bash
git tag v1.0.0
git push origin v1.0.0
```

Or during development: `swift run`.

On first launch, grant **Accessibility** access when prompted
(System Settings → Privacy & Security → Accessibility). Without it Conductor
can list nothing and move nothing. **Screen Recording** is optional and only
used for live icon previews; relaunch Conductor after granting it.

## Usage

- **Left-click** the Conductor icon → popover with the icon list.
- **Eye button** on a row → hide (move left of the separator) or show.
- **Drag rows** → reorder icons within a section.
- **Collapse switch** (or clicking the `❘` separator, or the right-click
  menu) → hide/reveal the hidden zone.
- You can also `⌘`-drag icons directly in the menu bar, exactly as macOS
  normally allows — Conductor picks up the new arrangement on refresh.

### Scripting

Conductor exposes a small control channel over distributed notifications
(name `com.jonki.conductor.command`, command as the notification object):

| Command | Effect |
| --- | --- |
| `collapse` / `expand` | toggle the hidden zone |
| `hide:<name>` / `show:<name>` | hide/show the icon with that name |
| `reorder:<name>,<index>` | move an icon to an index within its section |
| `dump` | log the current icon list |

`kill -USR1 <pid>` also toggles collapse.

## Limitations

- Some system items (Clock, the Control Center toggle) refuse to be moved by
  macOS; hiding them silently does nothing.
- Single display: icons are managed on the main display's menu bar.
- Moving an icon takes ~1 second because it replays a real `⌘`-drag; the
  popover shows a progress overlay meanwhile.
- If macOS's own "hide overflow items" (notch) behavior kicks in, positions
  can be approximate until a refresh.

## Project layout

```
Sources/Conductor/
  main.swift               entry point
  AppDelegate.swift        app lifecycle, signal handler, command channel
  StatusBarController.swift status items, collapse trick, popover
  BarModel.swift           observable state + operations
  MenuBarScanner.swift     AX-based menu bar enumeration
  IconMover.swift          synthetic ⌘-drag
  ManagerView.swift        SwiftUI popover UI
  Permissions.swift        Accessibility / Screen Recording helpers
scripts/build-app.sh       builds dist/Conductor.app
```
