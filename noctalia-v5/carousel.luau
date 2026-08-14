--!nonstrict
-- Wallpaper Carousel — floating wallpaper picker for Noctalia v5.
--
-- The strip is a single ui.row, centred by an enclosing row with align="center"
-- and justify="center": the host centres it using whatever the panel's real
-- content area is (after the host's own padding, which isn't something a plugin
-- can read - an earlier version of this file tried to guess it as a pixel
-- constant, which centred correctly only when the guess happened to match, both
-- horizontally and vertically). Out-of-range positions near the ends of a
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
local GAP = 16
local REPEAT_DELAY_MS = 320
local REPEAT_INTERVAL_MS = 55
local NEIGHBOUR_DIM = 0.55 -- opacity of the furthest tile; the centre one is opaque

-- Panel height is host-owned and fixed at open time (see plugin.toml) - there is
-- no API to read back how much of it the host's own padding actually leaves for
-- our content, so HOST_INSET_MARGIN below is a deliberately generous guess:
-- better to shrink tiles a bit more than needed than to have them clipped.
local PANEL_HEIGHT = 450
local HOST_INSET_MARGIN = 56
-- The search band is reserved whether or not the field is showing, so toggling
-- it never moves or resizes the thumbnails - it just fills a slot that was
-- already there. Slightly taller than a default ui.input on purpose: the slot
-- must not be the shorter of the two, or the strip would shift down on open.
local SEARCH_ROW_HEIGHT = 48
local SEARCH_ROW_GAP = 6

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
    visibleItems = cfgNumber("visible_items", 9),
    animate = cfgBool("animate", true),
    animationMs = cfgNumber("animation_ms", 220),
    itemWidth = cfgNumber("item_width", 300),
    itemHeight = cfgNumber("item_height", 420),
    selectedScale = cfgNumber("selected_scale", 118),
    falloff = cfgNumber("neighbor_falloff", 78),
    radius = cfgNumber("corner_radius", 12),
    borderWidth = cfgNumber("border_width", 3),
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

-- ── Thumbnails ──────────────────────────────────────────────────────────────

local function thumbnailFor(item): string?
  if thumbDir == nil then return nil end
  local info = noctalia.fileInfo(item.path)
  local mtime = info ~= nil and math.floor(info.mtime) or 0
  return `{thumbDir}/{hashString(item.path)}-{mtime}-{math.floor(cfg.thumbWidth)}.jpg`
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
        local command = `magick {shellQuote(item.path .. "[0]")} -auto-orient`
          .. ` -thumbnail {math.floor(cfg.thumbWidth)}x -quality 82 -strip {shellQuote(dest)}`
        noctalia.runAsync(command, function(_result)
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
  local frame
  if thumb ~= nil then
    frame = ui.image({
      key = item.path,
      path = thumb,
      width = width,
      height = height,
      fit = "cover",
      radius = cfg.radius,
      border = isSelected and "primary" or "outline",
      borderWidth = isSelected and cfg.borderWidth or 0,
      opacity = opacity,
      onClick = onClick,
    })
  else
    frame = ui.box({
      key = item.path,
      width = width,
      height = height,
      fill = "surface_variant",
      radius = cfg.radius,
      border = isSelected and "primary" or "outline",
      borderWidth = isSelected and cfg.borderWidth or 0,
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

-- How tall the strip is allowed to be: the fixed panel height, minus an assumed
-- margin for the host's own content padding and the permanently reserved search
-- band. Panel size can't change at runtime (it's fixed in the manifest), so
-- oversized tiles have to be scaled down rather than overflow it. Deliberately
-- independent of searchOpen: a budget that changed with the search field would
-- resize every tile the moment it appeared.
local function stripHeightBudget(): number
  return math.max(60, PANEL_HEIGHT - HOST_INSET_MARGIN - SEARCH_ROW_HEIGHT - SEARCH_ROW_GAP)
end

-- Tallest a tile can ever get: the centred, fully enlarged one plus its label.
local function worstTileHeight(): number
  return cfg.itemHeight * scaleAt(0) + (cfg.showFilename and LABEL_RESERVE or 0)
end

-- Uniform shrink applied to every tile so the tallest one always fits the
-- budget. Scaling width by the same factor keeps tiles from looking stretched
-- or squashed.
local function heightScale(): number
  local worst = worstTileHeight()
  local budget = stripHeightBudget()
  if worst <= budget then return 1 end
  return budget / worst
end

-- The strip is pinned to the worst case rather than left to size itself to the
-- current tallest tile: that height dips while the selected tile hands the
-- centre over to its neighbour, and a strip that breathed with it would drag
-- the search field above it up and down on every arrow press.
local function stripHeight(): number
  return math.min(worstTileHeight(), stripHeightBudget())
end

-- Same reasoning horizontally. The strip's natural width breathes as the tiles
-- resize, and anything centred against it - the search field, which stretches to
-- the width of the tallest, widest child - would jitter sideways by a few pixels
-- on every step. So the row gets a constant width: the widest it can ever be,
-- sampled across the range of centre offsets the animation passes through (the
-- window shifts by one slot at half an index, so ±0.5 covers all of it). Tiles
-- are still centred inside it, so they slide exactly as before.
local function stripWidth(): number
  local half = halfWindow()
  local scale = heightScale()
  local widest = 0
  for step = 0, 5 do
    local fraction = step / 10
    local total = 0
    for offset = -half, half do
      total += cfg.itemWidth * scaleAt(offset - fraction) * scale
    end
    widest = math.max(widest, total)
  end
  return math.ceil(widest) + half * 2 * GAP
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
  local scale = heightScale()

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
    gap = GAP,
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
  panel.render(ui.row({ flexGrow = 1, align = "center", justify = "center" }, {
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
