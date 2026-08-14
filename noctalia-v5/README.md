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

The panel itself is a fixed 1122×378 band, cut down to the pixels the cards actually
occupy — see [Leaving no panel to see](#leaving-no-panel-to-see). It cannot resize at
runtime, so raising `item_width`, `item_height`, `selected_scale` or `visible_items` past
what fits scales every tile down instead of making the panel bigger. `visible_items` is
exact, not a suggestion: the strip always renders that many tiles, so asking for 15 of them
in a 1122px panel gets you 15 small ones.

### Card shape

`card_skew` leans the cards into parallelograms like the original carousel's. `ui.*` has no
transforms, so the shape is baked into each cached thumbnail with ImageMagick's `-shear`,
along with its hairline outline (`border_width`) — a `ui.*` border is a rectangle, which
would frame the parallelogram instead of tracing it, and a plugin can't read the shell's
theme colours anyway, so that outline is a fixed light hairline meant for a dark panel.
Skewed cards are cached as WebP for the transparent corners, and neighbours overlap by a
fraction of their own slant so the slanted edges interleave.

The slant is paid for out of the crop, not out of the layout: a card occupies exactly the box
it would have as a rectangle, so `visible_items` and the panel width mean the same thing
either way — the wallpaper is just cropped to a narrower slice. `corner_radius` and the
accent border on the selected card only apply with `card_skew = 0`, which restores plain
rectangles.

`card_shadow` bakes a soft shadow under each skewed card the same way, paid for out of the
card so the layout box is untouched. It ships **off**, because the panel background is opaque
(below) and a dark shadow on a near-black panel is invisible — it only costs the thumbnail
the pixels the spread is drawn in. Turn it on if you run a translucent panel or a light theme.

The `Ctrl+F` filter field costs no layout: its band above the thumbnails is reserved whether
or not the field is showing, so toggling it never moves or resizes them. `ui.*` has no
z-stacking, so this is as close as a plugin can get to drawing the field over the strip.

### Leaving no panel to see

A plugin cannot make its panel transparent. The `[[panel]]` manifest has no key for it, and
the shell's only real control — `[shell.panel] transparency_mode` (`solid`, the default /
`soft` / `glass`) — is shell-wide, applying to the launcher and control center too, and is
neither readable nor writable from a plugin (`noctalia.getSetting` needs `plugin_api >= 26`;
there is no setter and no IPC command). Content cannot escape the surface either: a panel is
a fixed-size layer-shell surface, and anything outside it is clipped.

So the panel is instead shrunk until there is almost nothing left to see. Three things get it
there, all measured on 5.0.0-beta.7 rather than guessed:

- The host keeps **14px of padding** on all four sides. A **negative `padding` on the root
  node** hands it back — negative values are honoured here, the same way the negative row gap
  that overlaps the cards is.
- The strip reserves the width it **really** occupies. Overlapping cards take up less room
  than the sum of their widths, and an earlier version reserved as if the host might ignore
  the negative gap; it does not, and that safety margin was 354px of bare panel.
- Tiles are clamped in **both** axes now, not just vertically, so the panel can be narrow
  without large settings spilling out of it.

Together: 1800×450 → **1122×378**, less than half the area, with a 3px margin around the
cards instead of 164px. What is still visible is the background behind the shorter
neighbouring cards, the notches between the slants, and the filter/filename bands. To get
actual transparency on top of that, set `transparency_mode` yourself — the panel is on the
overlay layer, so `glass` shows the windows underneath.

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
  thumbnail is centred and enlarged, neighbours shrink and fade with distance. The cards do
  keep the original's slanted shape, but as pixels rather than as a transform — see below.
- **No overlay opacity setting.** The panel background is drawn by the host and a plugin
  cannot turn it off; the only control is the shell-wide `transparency_mode`. Instead of a
  full-screen overlay this is a small band sized to the cards, so there is barely any
  background left to be opaque — see [Leaving no panel to see](#leaving-no-panel-to-see).
- **No hold-to-expand.** Dropped for now; it is expressible via key press/release timing.

Two things are better than in v4: thumbnails are generated once and cached on disk rather
than decoded at full resolution into memory (the cause of upstream issue #11), and only a
window of tiles is ever rendered rather than the whole directory.
