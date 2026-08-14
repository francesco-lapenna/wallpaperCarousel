--!nonstrict
-- Wallpaper Carousel — floating wallpaper picker for Noctalia v5.
--
-- The strip is a single ui.row, centred by an enclosing row with align="center"
-- and justify="center": the host centres it within the panel's real content area,
-- so nothing here has to know where that area starts (an earlier version tried to
-- position the strip from a guessed pixel constant, which lined up only when the
-- guess happened to be right, in either axis). Out-of-range positions near the ends of a
-- non-wrapping list render as an invisible placeholder the width of a real tile
-- (see gapNode/tileNode below), so the row's total width - and so the position
-- of the centred, selected tile within it - stays the same at the edges as in
-- the middle of the list. Distances from the centre are continuous in the
-- animated `animPos`, so tile sizes never jump even though which position
-- occupies which slot only flips at the halfway point between two indices; as
-- sizes shift, the host's centring keeps recentring the whole block, which is
-- what produces the slide.

local EXTENSIONS = {
  jpg = true, jpeg = true, png = true, webp = true,
  bmp = true, gif = true, jxl = true, avif = true, heif = true,
}

local MAX_DEPTH = 6
local MAX_FILES = 5000
local THUMB_CONCURRENCY = 3
local THUMB_TIMEOUT_MS = 20000
local GAP = 16 -- between rectangular cards; skewed ones overlap, see gapPx()
local SKEW_OVERLAP = 0.7 -- of a skewed card's slant, tucked under its neighbour
-- Baked into every skewed card as its outline (see thumbCommand): ui.* borders
-- are rectangles, which would frame the parallelogram instead of tracing it, and
-- the shell's theme colours aren't readable from a plugin - so this is a fixed
-- light hairline, which is what the shape is meant to look like against a dark
-- panel. card_skew = 0 goes back to real, theme-coloured ui.* borders.
local CARD_BORDER = "#ffffffb8"
local REPEAT_DELAY_MS = 320
local REPEAT_INTERVAL_MS = 55
local NEIGHBOUR_DIM = 0.55 -- opacity of the furthest tile; the centre one is opaque

-- Panel size is host-owned and fixed at open time (see plugin.toml), and the
-- panel's background is drawn by the host across that whole surface - a plugin
-- cannot make it transparent (no manifest key, and the only real control,
-- [shell.panel] transparency_mode, is shell-wide and unreadable from here). So
-- the next best thing is to leave as little of it showing as possible: the panel
-- is sized to the pixels the cards actually occupy, and the tiles are scaled down
-- to fit rather than allowed to overflow it.
--
-- All three numbers below were measured on 5.0.0-beta.7 by rendering a single
-- oversized ui.box and reading its bounds off a screenshot, not guessed:
-- the host reserves exactly HOST_INSET px of padding on all four sides, and a
-- negative padding of that size on the root node reclaims it exactly (verified:
-- an 1800x450 box then covers an 1800x450 panel edge to edge). CHROME_SLACK is
-- the only margin left on purpose, so that if a future host changes its padding
-- the content ends up a hair inside the surface instead of clipped.
local PANEL_WIDTH = 1122
local PANEL_HEIGHT = 378
local HOST_INSET = 14
local CHROME_SLACK = 2
-- The search band is reserved whether or not the field is showing, so toggling
-- it never moves or resizes the thumbnails - it just fills a slot that was
-- already there. Two px taller than a "sm" ui.input on purpose: the slot must
-- not be the shorter of the two, or the strip would shift down on open.
local SEARCH_ROW_HEIGHT = 34
local SEARCH_ROW_GAP = 4

-- ── Settings ────────────────────────────────────────────────────────────────

local cfg = {}

local function cfgNumber(key: string, fallback: number): number
  return tonumber(noctalia.getConfig(key)) or fallback
end

local function cfgBool(key: string, fallback: boolean): boolean
  local value = noctalia.getConfig(key)
  if type(value) == "boolean" then return value end
  if type(value) == "string" then return value == "true" end
  return fallback
end

local function cfgString(key: string, fallback: string): string
  local value = noctalia.getConfig(key)
  if type(value) == "string" and value ~= "" then return value end
  return fallback
end

local function loadConfig()
  cfg = {
    directory = cfgString("wallpaper_directory", ""),
    recursive = cfgBool("recursive", true),
    perOutput = cfgBool("per_output", false),
    mode = cfgString("carousel_mode", "wrap"),
    visibleItems = cfgNumber("visible_items", 7),
    animate = cfgBool("animate", true),
    animationMs = cfgNumber("animation_ms", 220),
    itemWidth = cfgNumber("item_width", 300),
    itemHeight = cfgNumber("item_height", 260),
    selectedScale = cfgNumber("selected_scale", 118),
    falloff = cfgNumber("neighbor_falloff", 78),
    radius = cfgNumber("corner_radius", 12),
    borderWidth = cfgNumber("border_width", 2),
    skew = cfgNumber("card_skew", 18),
    shadow = cfgNumber("card_shadow", 0),
    showFilename = cfgBool("show_filename", true),
    thumbWidth = cfgNumber("thumbnail_width", 640),
    cacheMb = cfgNumber("thumbnail_cache_mb", 300),
  }
end

-- ── State ───────────────────────────────────────────────────────────────────

local items = {} -- every image found: { path, name }
local view = {} -- the items currently browsable (== items, or the search subset)
local selected = 1 -- 1-based index into `view`
local animPos = 1.0 -- continuous animated position, converges on `selected`

local outputName = ""

local searchOpen = false
local searchText = ""

local thumbs = {} -- source path -> ready thumbnail path
local thumbPending = {}
local thumbQueue = {}
local thumbActive = 0
local thumbDir = nil
local magickAvailable = false

local heldChord = nil
local heldSinceMs = 0
local lastStepMs = 0
local ticking = false

local statusMessage = ""

local render, updateTicking, queueVisibleThumbs, applySelection

-- A fixed-width invisible filler. ui.spacer is a *flexible* filler, so it would
-- stretch and wreck the geometry; an unfilled box occupies exactly what we ask for.
local function gapNode(width: number)
  return ui.box({ width = math.max(0, width), height = 1 })
end

-- ── Helpers ─────────────────────────────────────────────────────────────────

local function shellQuote(value: string): string
  return "'" .. value:gsub("'", "'\\''") .. "'"
end

local function hashString(value: string): string
  local h = 5381
  for i = 1, #value do
    h = (h * 33 + value:byte(i)) % 4294967296
  end
  return string.format("%x", h)
end

local function clamp(value: number, low: number, high: number): number
  if value < low then return low end
  if value > high then return high end
  return value
end

local function outputByName(name: string?)
  if name == nil or name == "" then return nil end
  for _, output in ipairs(noctalia.outputs() or {}) do
    if output.name == name then return output end
  end
  return nil
end

-- Best guess available synchronously, used until the compositor answers.
local function detectOutput(): string
  local named = outputByName(noctalia.focusedOutputName())
  if named ~= nil then return named.name end
  for _, output in ipairs(noctalia.outputs() or {}) do
    if output.focused then return output.name end
  end
  local first = (noctalia.outputs() or {})[1]
  return first ~= nil and first.name or ""
end

-- On Noctalia 5.0.0-beta.7 neither route reports the output that actually has focus:
-- focusedOutputName() returns nil, and outputs() marks the primary as `focused` even
-- when the panel itself opened on the other monitor. Verified with a two-monitor
-- diagnostic. The panel does follow the focused output, so ask the compositor, which
-- is the only source that agrees with where the panel appeared. Only the output's
-- name matters here (for per-monitor apply) - the panel's own size is fixed in the
-- manifest and does not depend on the output's resolution.
local function detectFocusedOutput(done: () -> ())
  local function adopt(name: string?)
    local output = outputByName(name)
    if output ~= nil then outputName = output.name end
    done()
  end

  if noctalia.getenv("NIRI_SOCKET") ~= nil and noctalia.commandExists("niri") then
    noctalia.runAsync("niri msg --json focused-output", function(result)
      if result == nil or result.exitCode ~= 0 then return adopt(nil) end
      local data = noctalia.json.decode(result.stdout or "")
      adopt(type(data) == "table" and data.name or nil)
    end, 3000)
    return
  end

  if noctalia.getenv("HYPRLAND_INSTANCE_SIGNATURE") ~= nil and noctalia.commandExists("hyprctl") then
    noctalia.runAsync("hyprctl -j monitors", function(result)
      if result == nil or result.exitCode ~= 0 then return adopt(nil) end
      local data = noctalia.json.decode(result.stdout or "")
      if type(data) ~= "table" then return adopt(nil) end
      for _, monitor in ipairs(data) do
        if monitor.focused == true then return adopt(monitor.name) end
      end
      adopt(nil)
    end, 3000)
    return
  end

  done()
end

-- ── Image discovery ─────────────────────────────────────────────────────────

local function wallpaperDirectory(): string?
  if cfg.directory ~= "" then return noctalia.expandPath(cfg.directory) end
  return noctalia.wallpaperDirectory()
end

local function scanDirectory(dir: string, depth: number, out)
  if depth > MAX_DEPTH or #out >= MAX_FILES then return end
  local entries = noctalia.listDir(dir)
  if type(entries) ~= "table" then return end
  table.sort(entries)

  local subdirectories = {}
  for _, name in ipairs(entries) do
    if name:sub(1, 1) ~= "." then
      local full = `{dir}/{name}`
      local extension = name:match("%.([^.]+)$")
      if extension ~= nil and EXTENSIONS[extension:lower()] then
        table.insert(out, { path = full, name = name })
        if #out >= MAX_FILES then return end
      elseif cfg.recursive then
        local info = noctalia.fileInfo(full)
        if info ~= nil and info.isDir then table.insert(subdirectories, full) end
      end
    end
  end

  for _, subdirectory in ipairs(subdirectories) do
    scanDirectory(subdirectory, depth + 1, out)
  end
end

local function loadItems()
  items = {}
  statusMessage = ""

  local dir = wallpaperDirectory()
  if dir == nil or dir == "" then
    statusMessage = noctalia.tr("no_directory")
  elseif not noctalia.fileExists(dir) then
    statusMessage = noctalia.tr("missing_directory", { dir = dir })
  else
    scanDirectory(dir, 1, items)
    if #items == 0 then statusMessage = noctalia.tr("empty") end
  end

  view = items
  selected = 1
  animPos = 1
end

-- ── Card shape ──────────────────────────────────────────────────────────────

-- The slanted card is baked into the thumbnail by ImageMagick's -shear: ui.* has
-- no transforms, so the shape can only arrive as pixels. It costs the layout
-- nothing - the card keeps exactly the box the strip gave it, and the slant is
-- paid for out of the crop - so the shape can change without moving anything.
local function skewTan(): number
  if cfg.skew <= 0 then return 0 end
  local aspect = cfg.itemWidth / cfg.itemHeight
  -- Past this the slant would eat the whole crop: extreme settings stop getting
  -- more slanted instead of producing a sliver of wallpaper.
  return math.min(math.tan(math.rad(cfg.skew)), aspect * 0.7)
end

local function isSkewed(): boolean
  return skewTan() > 0
end

-- Skewed cards are tucked into each other rather than spaced apart, so their
-- slanted edges interleave the way the original carousel's perspective made them
-- (the host does honour a negative row gap - verified on beta.7). The overlap is
-- a fraction of the card's own slant, so it follows card_skew and the tile size
-- instead of being a magic pixel count. `scale` is the strip's own shrink factor,
-- so an overlap stays proportional even when tiles are clamped down to fit.
local function gapPx(scale: number): number
  local tan = skewTan()
  if tan <= 0 then return GAP end
  return -math.floor(cfg.itemHeight * scale * tan * SKEW_OVERLAP + 0.5)
end

-- Cached-pixel margin the drop shadow needs all around the card. Like the slant,
-- it is paid for out of the card and not out of the layout: the canvas stays the
-- size of the box the strip gave it, so switching the shadow on shrinks the
-- wallpaper slightly instead of moving anything. Skewed cards only - a
-- rectangular one keeps real ui.* borders and rounding, and rounding the canvas
-- would clip the shadow that lives in its corners.
local function shadowMargin(canvasW: number): number
  if cfg.shadow <= 0 or not isSkewed() then return 0 end
  local px = math.floor(cfg.shadow * canvasW / math.max(1, cfg.itemWidth) + 0.5)
  return clamp(px, 2, math.floor(canvasW / 10))
end

-- Pixel geometry of a cached card: the canvas is outW x outH, matching the aspect
-- of the box it will be drawn in, and the card itself is that inset by the shadow
-- margin. The shear widens the crop back out to the card's width
-- (cropW + cardH * tan = outW - 2 * margin).
local function thumbGeometry(): (number, number, number, number)
  local outW = math.max(16, math.floor(cfg.thumbWidth))
  local aspect = cfg.itemWidth / math.max(1, cfg.itemHeight)
  local outH = math.max(16, math.floor(outW / aspect + 0.5))
  local margin = shadowMargin(outW)
  local cardH = outH - margin * 2
  local cropW = math.max(16, math.floor(outW - margin * 2 - cardH * skewTan() + 0.5))
  return outW, outH, cropW, margin
end

-- Outline thickness in cached pixels, from the width the card is actually drawn
-- at, so the hairline stays a hairline whatever thumbnail_width is set to.
local function cardStrokePx(): number
  local outW = thumbGeometry()
  return math.max(1, math.floor(cfg.borderWidth * outW / math.max(1, cfg.itemWidth) + 0.5))
end

-- ── Thumbnails ──────────────────────────────────────────────────────────────

local function thumbnailFor(item): string?
  if thumbDir == nil then return nil end
  local info = noctalia.fileInfo(item.path)
  local mtime = info ~= nil and math.floor(info.mtime) or 0
  local outW, outH, _cropW, margin = thumbGeometry()
  -- Everything baked into the file is part of its name, so changing a setting
  -- just stops the old entry from being looked up (and the cache prune, which
  -- goes by age, clears it out later). Skewed cards need the transparent corners
  -- that only the alpha-capable format has; unskewed ones stay plain JPEG.
  local shape = if isSkewed()
    then `s{math.floor(cfg.skew)}b{cardStrokePx()}d{margin}.webp`
    else "r.jpg"
  return `{thumbDir}/{hashString(item.path)}-{mtime}-{outW}x{outH}-{shape}`
end

local function thumbCommand(source: string, dest: string): string
  local outW, outH, cropW, margin = thumbGeometry()
  local cardH = outH - margin * 2
  local command = `magick {shellQuote(source .. "[0]")} -auto-orient`
    .. ` -resize {cropW}x{cardH}^ -gravity center -extent {cropW}x{cardH}`

  if isSkewed() then
    local stroke = cardStrokePx()
    local inset = stroke / 2
    -- Stroked before the shear, so the rectangle becomes the parallelogram's own
    -- outline rather than a frame around it.
    local outline = `rectangle {inset},{inset} {cropW - 1 - inset},{cardH - 1 - inset}`
    local degrees = string.format("%.4f", math.deg(math.atan(skewTan())))
    command ..= ` -fill none -stroke {shellQuote(CARD_BORDER)} -strokewidth {stroke}`
      .. ` -draw {shellQuote(outline)}`
      .. ` -alpha set -background none -virtual-pixel transparent -shear {degrees}x0 +repage`
  end

  if margin > 0 then
    -- Centre the card on the full-size canvas, then lay a blurred black copy of
    -- its own silhouette underneath. The clone's page is forced back to the canvas
    -- so the spread cannot grow the result: the file stays exactly outW x outH,
    -- which is what keeps the layout box unchanged.
    local sigma = string.format("%.2f", margin / 2)
    command ..= ` -background none -gravity center -extent {outW}x{outH}`
      .. ` \\( +clone -background black -shadow 60x{sigma}+0+0 -repage {outW}x{outH}+0+0! \\)`
      .. ` +swap -background none -flatten`
  end

  return command .. ` -quality 82 -strip {shellQuote(dest)}`
end

local function pumpThumbQueue()
  while thumbActive < THUMB_CONCURRENCY and #thumbQueue > 0 do
    local item = table.remove(thumbQueue, 1)
    if thumbs[item.path] == nil and not thumbPending[item.path] then
      local dest = thumbnailFor(item)
      if dest == nil then
        thumbs[item.path] = item.path -- no data dir: use the original
      elseif noctalia.fileExists(dest) then
        thumbs[item.path] = dest
      else
        thumbPending[item.path] = true
        thumbActive += 1
        noctalia.runAsync(thumbCommand(item.path, dest), function(_result)
          thumbActive -= 1
          thumbPending[item.path] = nil
          if noctalia.fileExists(dest) then
            thumbs[item.path] = dest
          else
            -- Unreadable or unsupported by ImageMagick: fall back to the original.
            thumbs[item.path] = item.path
          end
          render()
          pumpThumbQueue()
        end, THUMB_TIMEOUT_MS)
      end
    end
  end
end

local function enqueueThumb(item)
  if item == nil then return end
  if not magickAvailable then
    thumbs[item.path] = item.path
    return
  end
  if thumbs[item.path] ~= nil or thumbPending[item.path] then return end
  for _, queued in ipairs(thumbQueue) do
    if queued.path == item.path then return end
  end
  table.insert(thumbQueue, item)
end

-- Keep the cache under the configured budget, oldest first.
local function pruneCache()
  if thumbDir == nil then return end
  local entries = noctalia.listDir(thumbDir)
  if type(entries) ~= "table" then return end

  local files = {}
  local total = 0
  for _, name in ipairs(entries) do
    local full = `{thumbDir}/{name}`
    local info = noctalia.fileInfo(full)
    if info ~= nil and not info.isDir then
      total += info.size
      table.insert(files, { path = full, mtime = info.mtime, size = info.size })
    end
  end

  local budget = cfg.cacheMb * 1024 * 1024
  if total <= budget then return end

  table.sort(files, function(a, b) return a.mtime < b.mtime end)
  local removed = {}
  for _, file in ipairs(files) do
    if total <= budget then break end
    noctalia.removeFile(file.path)
    removed[file.path] = true
    total -= file.size
  end

  -- The runtime outlives a single panel open, so drop any in-memory entry whose
  -- file we just deleted: otherwise ui.image would be handed a stale path.
  for source, thumb in pairs(thumbs) do
    if removed[thumb] then thumbs[source] = nil end
  end
end

-- ── Geometry ────────────────────────────────────────────────────────────────

-- Relative tile size as a function of the continuous distance from the centre.
-- Geometric falloff for neighbours, with a smoothstep bump for the selected tile,
-- so the whole curve stays continuous while animPos slides between indices.
local function scaleAt(distance: number): number
  local d = math.abs(distance)
  local base = (cfg.falloff / 100) ^ d
  local t = math.max(0, 1 - d)
  local bump = (cfg.selectedScale / 100 - 1) * (t * t * (3 - 2 * t))
  return base + bump
end

local function opacityAt(distance: number): number
  local d = math.abs(distance)
  local t = clamp(d / math.max(1, (cfg.visibleItems - 1) / 2), 0, 1)
  return 1 - (1 - NEIGHBOUR_DIM) * t
end

-- How many tiles sit on each side of the centre. Driven directly by the
-- visible_items setting: the row is centred by the host (justify="center"),
-- which clips symmetrically if the content is ever wider than the panel, so
-- there is no need to pre-guess how much horizontal space is available.
local function halfWindow(): number
  return math.max(1, math.floor((cfg.visibleItems - 1) / 2))
end

-- Map a virtual strip position to an index in `view`, honouring the navigation mode.
-- Returns nil for slots that hold nothing (past the ends in `standard` mode).
local function indexAt(position: number, wrapping: boolean): number?
  local count = #view
  if count == 0 then return nil end
  if position >= 1 and position <= count then return position end
  if not wrapping then return nil end
  return ((position - 1) % count) + 1
end

-- ── Rendering ───────────────────────────────────────────────────────────────

local function tileNode(item, index: number?, width: number, height: number, isSelected: boolean, opacity: number)
  if item == nil then
    return gapNode(width)
  end

  local thumb = thumbs[item.path]
  local onClick = function()
    if index ~= nil then
      if selected == index then
        applySelection()
      else
        selected = index
        if not cfg.animate then animPos = selected end
        queueVisibleThumbs()
        render()
        updateTicking()
      end
    end
  end

  -- A stable key lets the host retain the native control (and its texture) as the
  -- strip slides, instead of rebuilding whatever lands in each slot. Paths inside a
  -- window are always distinct: wrapping is only enabled when the list is longer
  -- than the window.
  -- A skewed card carries its own shape and outline in its pixels, so it gets
  -- neither a rounded clip nor a ui.* border: both are rectangles, and either
  -- would cut straight across the parallelogram. Its cached aspect matches the
  -- box exactly, so "contain" only places it - nothing is cropped or letterboxed.
  local skew = isSkewed()
  local radius = skew and 0 or cfg.radius
  local borderRole = if skew then nil elseif isSelected then "primary" else "outline"
  local borderWidth = (not skew and isSelected) and cfg.borderWidth or 0

  local frame
  if thumb ~= nil then
    frame = ui.image({
      key = item.path,
      path = thumb,
      width = width,
      height = height,
      fit = skew and "contain" or "cover",
      radius = radius,
      border = borderRole,
      borderWidth = borderWidth,
      opacity = opacity,
      onClick = onClick,
    })
  else
    frame = ui.box({
      key = item.path,
      width = width,
      height = height,
      fill = "surface_variant",
      radius = radius,
      border = borderRole,
      borderWidth = borderWidth,
      opacity = opacity,
      onClick = onClick,
    })
  end

  if not (isSelected and cfg.showFilename) then return frame end

  return ui.column({ gap = 8, align = "center" }, {
    frame,
    ui.label({
      text = item.name,
      maxLines = 1,
      maxWidth = width,
      textAlign = "center",
      color = "on_surface",
    }),
  })
end

-- Approximate height of the filename label + its gap, reserved only when shown.
local LABEL_RESERVE = 28

-- What the content actually has to play with. The host's padding is cancelled by
-- the negative padding on the root node in render(), so the whole surface is
-- ours bar the deliberate hairline of slack. Panel size can't change at runtime
-- (it's fixed in the manifest), so oversized tiles have to be scaled down rather
-- than overflow it - and now that the panel hugs the cards there is no spare
-- margin left to absorb an overflow.
local function widthBudget(): number
  return PANEL_WIDTH - CHROME_SLACK * 2
end

-- Deliberately independent of searchOpen: a budget that changed with the search
-- field would resize every tile the moment it appeared.
local function heightBudget(): number
  return math.max(60, PANEL_HEIGHT - CHROME_SLACK * 2 - SEARCH_ROW_HEIGHT - SEARCH_ROW_GAP)
end

local function labelReserve(): number
  return cfg.showFilename and LABEL_RESERVE or 0
end

-- Width the row of tiles really occupies at a given tile scale, negative gaps
-- included. Overlapping cards genuinely take up less room, and the host does
-- honour a negative gap (it is what tucks them into each other), so reserving as
-- if they did not would leave a slab of bare panel at each end - which is the one
-- thing this whole layout is trying to avoid.
--
-- Sampled across the range of centre offsets the animation passes through: the
-- window shifts by one slot at half an index, so 0..0.5 covers all of it.
local function stripSpan(scale: number): number
  local half = halfWindow()
  local widest = 0
  for step = 0, 5 do
    local fraction = step / 10
    local total = 0
    for offset = -half, half do
      total += cfg.itemWidth * scaleAt(offset - fraction) * scale
    end
    widest = math.max(widest, total)
  end
  -- A wide overlap with a steep falloff can in principle add up to less than the
  -- selected tile on its own; the row is never narrower than that.
  return math.max(widest + half * 2 * gapPx(scale), cfg.itemWidth * scaleAt(0) * scale)
end

-- Uniform shrink so the tallest tile the settings allow still fits the budget.
-- Its label is a fixed reserve, so it comes off the budget instead of being
-- scaled along with the tile. Scaling width by the same factor keeps tiles from
-- looking stretched or squashed.
local function heightScale(): number
  local room = heightBudget() - labelReserve()
  local tallest = cfg.itemHeight * scaleAt(0)
  if tallest <= room then return 1 end
  return room / tallest
end

-- stripSpan is not simply proportional to the scale - a rectangular gap is a
-- constant, and a skewed one rounds to whole pixels - so rather than invert it,
-- take the proportional guess and then close the gap. Converges geometrically,
-- and the common case (it already fits) costs one stripSpan call.
local function widthScale(): number
  local budget = widthBudget()
  local scale = 1
  for _ = 1, 20 do
    -- Rounded up, because that is the integer stripWidth() will pin the row to.
    local span = math.ceil(stripSpan(scale))
    if span <= budget then break end
    scale *= math.max(0.5, budget / span)
  end
  return scale
end

-- The one factor every tile is drawn at: whichever axis runs out of room first.
local function tileScale(): number
  return math.min(heightScale(), widthScale())
end

-- The strip is pinned to its worst case in both axes rather than left to size
-- itself to the current tiles: its natural width and height both dip while the
-- selected tile hands the centre over to its neighbour, and anything centred
-- against a block that breathed - the search field above it - would drift on
-- every arrow press. Tiles are still centred inside it, so they slide as before.
local function stripHeight(): number
  return cfg.itemHeight * scaleAt(0) * tileScale() + labelReserve()
end

local function stripWidth(): number
  return math.ceil(stripSpan(tileScale()))
end

local function stripNode()
  local count = #view
  if count == 0 then
    local text
    if #items > 0 then
      text = noctalia.tr("no_match")
    elseif statusMessage ~= "" then
      text = statusMessage
    else
      text = noctalia.tr("empty")
    end
    return ui.row({ height = stripHeight(), align = "center", justify = "center" }, {
      ui.label({ text = text, color = "on_surface_variant", textAlign = "center" }),
    })
  end

  -- Exactly visible_items are rendered - no extra buffer slot - so the count on
  -- screen always matches the setting and the row's content width stays inside
  -- the panel. A tile entering at the edge already renders at minimum size and
  -- opacity (opacityAt clamps at the same distance), so it doesn't visibly pop.
  local half = halfWindow()
  local span = half
  local wrapping = cfg.mode == "wrap" and count > (span * 2 + 1)
  local centre = math.floor(animPos + 0.5)
  local scale = tileScale()

  -- The row is centred by the host (justify="center" below), so all we need per
  -- slot is its size - no absolute offset math. Distances are continuous in
  -- `animPos` even though which position occupies which slot only changes at
  -- the halfway point between two indices, so sizes never jump: the tile
  -- leaving the centre and the one entering it cross paths smoothly, and the
  -- host's centring keeps the whole block centred as its total width and
  -- individual tile sizes shift, which is what actually produces the slide.
  local children = {}
  for offset = -span, span do
    local position = centre + offset
    local distance = position - animPos
    local width = cfg.itemWidth * scaleAt(distance) * scale
    local height = cfg.itemHeight * scaleAt(distance) * scale
    local index = indexAt(position, wrapping)
    table.insert(children, tileNode(
      index ~= nil and view[index] or nil,
      index,
      width,
      height,
      index == selected and index ~= nil,
      opacityAt(distance)
    ))
  end

  -- Fixed size, no flexGrow: exactly big enough for the largest tiles the
  -- settings allow and never any bigger, so the wrapper in render() centres a
  -- block of constant geometry - the tiles stay put and the search field above
  -- them can't drift in either direction while the carousel animates.
  return ui.row({
    width = stripWidth(),
    height = stripHeight(),
    align = "center",
    justify = "center",
    gap = gapPx(scale),
  }, children)
end

-- ui.* has no z-stacking, so the search field can't literally be drawn on top of
-- the thumbnails. The next best thing, and what this does, is make its presence
-- cost nothing: the band above the strip is always reserved at exactly
-- SEARCH_ROW_HEIGHT, empty when the field is hidden, so opening it fills a gap
-- that was already there rather than pushing anything. The invisible box is what
-- pins that height in both states - a row containing only the input would be as
-- tall as the input, and the strip would jump by the difference.
local function searchSlotNode()
  local children = { ui.box({ width = 1, height = SEARCH_ROW_HEIGHT }) }
  if searchOpen then
    table.insert(children, ui.input({
      key = "search",
      value = searchText,
      placeholder = noctalia.tr("search_placeholder"),
      focus = true,
      controlSize = "sm",
      width = 360,
      onChange = "onSearch",
      onSubmit = "onApply",
    }))
  end
  return ui.row({ height = SEARCH_ROW_HEIGHT, align = "center", justify = "center" }, children)
end

render = function()
  -- align="center" on a full-height row is the only vertical centring primitive
  -- confirmed to work in beta.7 (it is what centres the tiles within the strip),
  -- so the search band and the strip go into a column that this row centres as
  -- one block - keeping the field tight against the thumbnails.
  --
  -- The negative padding hands back the padding the host keeps for itself, so the
  -- content spans the whole surface and the panel can be cut down to the size of
  -- the cards rather than the size of the cards plus the host's margin. Negative
  -- values are honoured here the same way a negative gap is (measured: an
  -- 1800x450 child then covers an 1800x450 panel exactly, edge to edge).
  panel.render(ui.row({ flexGrow = 1, align = "center", justify = "center", padding = -HOST_INSET }, {
    ui.column({ gap = SEARCH_ROW_GAP, align = "stretch" }, {
      searchSlotNode(),
      stripNode(),
    }),
  }))
end

-- ── Thumbnail scheduling ────────────────────────────────────────────────────

queueVisibleThumbs = function()
  local count = #view
  if count == 0 then return end
  local span = halfWindow() + 2
  -- Nearest first, so what the user is looking at resolves soonest.
  for offset = 0, span do
    for _, direction in ipairs({ 1, -1 }) do
      local index = indexAt(selected + offset * direction, cfg.mode == "wrap")
      if index ~= nil then enqueueThumb(view[index]) end
      if offset == 0 then break end
    end
  end
  pumpThumbQueue()
end

-- ── Navigation ──────────────────────────────────────────────────────────────

local function goTo(index: number)
  local count = #view
  if count == 0 then return end
  index = clamp(index, 1, count)
  if index == selected then return end
  selected = index
  animPos = selected -- a jump, not a slide
  queueVisibleThumbs()
  render()
  updateTicking()
end

local function step(direction: number)
  local count = #view
  if count == 0 then return end

  local target = selected + direction
  local jumped = false
  if cfg.mode == "wrap" then
    if target < 1 then
      target = count
      jumped = true
    elseif target > count then
      target = 1
      jumped = true
    end
  else
    target = clamp(target, 1, count)
  end

  if target == selected then return end
  selected = target
  -- Wrapping across the whole list would slide the strip past everything.
  if jumped or not cfg.animate then animPos = selected end
  queueVisibleThumbs()
  render()
  updateTicking()
end

updateTicking = function()
  local animating = cfg.animate and math.abs(animPos - selected) > 0.001
  local needed = heldChord ~= nil or animating
  if needed ~= ticking then
    ticking = needed
    panel.setNeedsFrameTick(needed)
  end
end

-- ── Search ──────────────────────────────────────────────────────────────────

local function applySearch()
  local previous = view[selected]

  if searchText == "" then
    view = items
  else
    local needle = searchText:lower()
    local matches = {}
    for _, item in ipairs(items) do
      local score = noctalia.fuzzyScore(searchText, item.name)
      if score ~= nil or item.name:lower():find(needle, 1, true) ~= nil then
        table.insert(matches, item)
      end
    end
    view = matches
  end

  -- Keep the current wallpaper selected when it survives the filter.
  selected = 1
  if previous ~= nil then
    for index, item in ipairs(view) do
      if item.path == previous.path then
        selected = index
        break
      end
    end
  end
  animPos = selected
  queueVisibleThumbs()
end

-- ── Entry points ────────────────────────────────────────────────────────────

-- Preselect whatever is currently on screen, like the v4 plugin did.
local function selectCurrentWallpaper()
  local command = cfg.perOutput and outputName ~= ""
    and `noctalia msg wallpaper-get {shellQuote(outputName)}`
    or "noctalia msg wallpaper-get"

  noctalia.runAsync(command, function(result)
    if result == nil or result.exitCode ~= 0 then return end
    local current = noctalia.string.trim(result.stdout or "")
    if current == "" then return end
    for index, item in ipairs(view) do
      if item.path == current then
        selected = index
        animPos = index
        queueVisibleThumbs()
        render()
        break
      end
    end
  end, 3000)
end

function onOpen(_context)
  loadConfig()
  outputName = detectOutput()
  magickAvailable = noctalia.commandExists("magick")

  local dataDir = noctalia.pluginDataDir()
  if dataDir ~= nil then
    thumbDir = `{dataDir}/thumbs`
    noctalia.mkdirAll(thumbDir)
  end

  searchOpen = false
  searchText = ""
  heldChord = nil
  ticking = false
  panel.setNeedsFrameTick(false)

  loadItems()
  pruneCache()
  queueVisibleThumbs()
  render()
  -- Resolve the real output first: the preselection below is per-output too.
  detectFocusedOutput(selectCurrentWallpaper)
end

function onClose()
  heldChord = nil
  ticking = false
  panel.setNeedsFrameTick(false)
  thumbQueue = {}
end

function onConfigChanged()
  loadConfig()
  loadItems()
  queueVisibleThumbs()
  render()
end

applySelection = function()
  local item = view[selected]
  if item == nil then return end
  if cfg.perOutput and outputName ~= "" then
    noctalia.setWallpaper(outputName, item.path)
  else
    noctalia.setWallpaper(item.path)
  end
  panel.close()
end

function onApply()
  applySelection()
end

function onSearch(value)
  searchText = value or ""
  applySearch()
  render()
end

function onKey(chord, pressed)
  if not pressed then
    if heldChord == chord then heldChord = nil end
    updateTicking()
    return
  end

  if chord == "ctrl+f" then
    searchOpen = not searchOpen
    if not searchOpen and searchText ~= "" then
      searchText = ""
      applySearch()
    end
    render()
    return
  end

  if chord == "Return" or chord == "KP_Enter" then
    onApply()
    return
  end

  if chord == "Home" or chord == "KP_Home" then
    goTo(1)
    return
  end

  if chord == "End" or chord == "KP_End" then
    goTo(#view)
    return
  end

  local direction = 0
  if chord == "Left" or chord == "h" then
    direction = -1
  elseif chord == "Right" or chord == "l" then
    direction = 1
  end

  if direction ~= 0 then
    step(direction)
    local now = noctalia.nowMs()
    heldChord = chord
    heldSinceMs = now
    lastStepMs = now
    updateTicking()
  end
end

-- Key repeat is filtered by the host (one press, one release, however long the key is
-- held), so holding an arrow to scroll has to be driven from here.
function onFrameTick(deltaMs)
  local now = noctalia.nowMs()

  if heldChord ~= nil then
    if now - heldSinceMs >= REPEAT_DELAY_MS and now - lastStepMs >= REPEAT_INTERVAL_MS then
      step((heldChord == "Left" or heldChord == "h") and -1 or 1)
      lastStepMs = now
    end
  end

  if cfg.animate and math.abs(animPos - selected) > 0.001 then
    local tau = math.max(20, cfg.animationMs) / 3
    animPos += (selected - animPos) * (1 - math.exp(-deltaMs / tau))
    if math.abs(animPos - selected) <= 0.002 then animPos = selected end
    render()
  end

  updateTicking()
end
