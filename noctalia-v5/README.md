# Wallpaper Carousel — Noctalia v5

A rewrite of Wallpaper Carousel for **Noctalia v5**, which dropped QuickShell for a native
C++ core and a Luau plugin runtime. The v4/DankMaterialShell QML plugin in the parent
directory cannot run on v5 at all (see
[issue #14](https://github.com/motor-dev/wallpaperCarousel/issues/14)), so this is a port,
not a patch — nothing is shared between the two.

Browse your wallpapers in a floating carousel band, navigate from the keyboard, press Enter
to apply.

## Requirements

- Noctalia **v5.0.0-beta.7** or newer (`plugin_api = 18`, for panel frame ticks)
- **ImageMagick** (`magick`) — optional but recommended: thumbnails are pre-generated so
  full-resolution wallpapers are never handed to the renderer. Without it the plugin still
  works, using the original files.

## Install

Copy this directory into your Noctalia plugins directory and enable it:

```sh
mkdir -p "${XDG_DATA_HOME:-$HOME/.local/share}/noctalia/plugins"
cp -r noctalia-v5 "${XDG_DATA_HOME:-$HOME/.local/share}/noctalia/plugins/wallpaper-carousel"
noctalia msg plugins enable yngwe/wallpaper-carousel
```

For development, symlink instead of copying — `.luau` edits then hot-reload:

```sh
ln -s "$PWD/noctalia-v5" "${XDG_DATA_HOME:-$HOME/.local/share}/noctalia/plugins/wallpaper-carousel"
noctalia plugins lint noctalia-v5     # validates the manifest and its settings
```

## Opening it

```sh
noctalia msg panel-toggle yngwe/wallpaper-carousel:carousel
```

Bind that to a key in your compositor. niri:

```kdl
binds {
    Mod+W hotkey-overlay-title="Wallpaper Carousel" {
        spawn-sh "noctalia msg panel-toggle yngwe/wallpaper-carousel:carousel";
    }
}
```

Hyprland:

```
bind = SUPER, W, exec, noctalia msg panel-toggle yngwe/wallpaper-carousel:carousel
```

There is also a bar widget (**Wallpaper Carousel → toggle**) that opens the same panel; add
it from Settings → Bar.

## Keys

| Key | Action |
|---|---|
| `←` / `→`, `h` / `l` | Previous / next wallpaper (hold to keep scrolling) |
| `Home` / `End` | First / last |
| `Enter` | Apply the selected wallpaper and close |
| `Ctrl+F` | Toggle the filter field |
| `Esc` | Close |

Clicking a thumbnail selects it; clicking the selected one applies it.

## Cycling without opening the carousel

The v4 plugin exposed `cycleNext` / `cyclePrevious` over IPC. Noctalia v5 has these built
in, so use them directly:

```sh
noctalia msg wallpaper-next [connector]
noctalia msg wallpaper-previous [connector]
noctalia msg wallpaper-random [connector]
```

## Settings

Configured in Noctalia's own settings UI (Settings → Plugins → Wallpaper Carousel); the
manifest declares them, so there is no separate settings page.

The source directory follows the shell's wallpaper directory unless you override it.
**Subdirectories are scanned by default** (up to 6 levels, 5000 files) — most wallpaper
collections keep images in nested folders, where a flat scan would find nothing.

`Apply to focused monitor only` targets just the monitor the carousel was opened on;
otherwise the wallpaper is applied to every output, like Noctalia's own picker.

The panel itself is a fixed 1800×450 band (clamped down automatically on smaller screens),
sized to the default tile height plus the search field's band — raising `item_height` or
`selected_scale` past what fits scales the tiles back down rather than making the band
taller. `visible_items` is exact, not a suggestion — the strip always renders that many
tiles, and the panel is wide enough to fit the default 7 without letting any of them run
past its edge.

The `Ctrl+F` filter field costs no layout: its band above the thumbnails is reserved whether
or not the field is showing, so toggling it never moves or resizes them. `ui.*` has no
z-stacking, so this is as close as a plugin can get to drawing the field over the strip.

> **Note on focused-monitor detection.** On Noctalia 5.0.0-beta.7 the plugin API cannot
> report which output has focus: `noctalia.focusedOutputName()` returns `nil`, and
> `noctalia.outputs()` marks the *primary* output as `focused` even when the panel itself
> opened on the other monitor. Verified on a two-monitor setup. The panel does follow the
> focused output, so this plugin asks the compositor instead — `niri msg focused-output` or
> `hyprctl -j monitors`. On other compositors, per-monitor mode falls back to the API's
> answer, which may be the primary output. Once the API is fixed this workaround can go.

## Differences from the v4 plugin

Noctalia v5's declarative `ui.*` API has no transforms, no z-stacking and no absolute
positioning, so a few things could not be carried over:

- **No 3D-skewed perspective.** The carousel is a centred filmstrip instead: the selected
  thumbnail is centred and enlarged, neighbours shrink and fade with distance.
- **No overlay opacity setting.** The panel background is drawn by the host; there is no
  per-panel manifest key to make it translucent, only a shell-wide
  `Settings → Appearance → Panels` transparency toggle that applies to every panel, not
  just this one. The panel is a fixed-height floating band rather than a full-height
  overlay so it visually reads as one even with an opaque background.
- **No hold-to-expand.** Dropped for now; it is expressible via key press/release timing.

Two things are better than in v4: thumbnails are generated once and cached on disk rather
than decoded at full resolution into memory (the cause of upstream issue #11), and only a
window of tiles is ever rendered rather than the whole directory.
