--!nonstrict
-- Wallpaper Carousel — fullscreen wallpaper picker for Noctalia v5.
--
-- The strip is a single ui.row whose leading spacer is animated: because every tile
-- width is computed here, we can work out the exact pixel offset that puts the
-- continuously-animated position `animPos` dead centre on screen. That gives real
-- horizontal sliding and exact centring at rest, including at the ends of the list,
-- which a justify="center" layout cannot do (ui.* has no transforms, no horizontal
-- scrolling and no absolute positioning).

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
local screenWidth = 1920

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
local function detectOutput()
  local outputs = noctalia.outputs() or {}
  local named = outputByName(noctalia.focusedOutputName())
  if named ~= nil then return named.name, named.width end
  for _, output in ipairs(outputs) do
    if output.focused then return output.name, output.width end
  end
  local first = outputs[1]
  if first ~= nil then return first.name, first.width end
  return "", 1920
end

-- On Noctalia 5.0.0-beta.7 neither route reports the output that actually has focus:
-- focusedOutputName() returns nil, and outputs() marks the primary as `focused` even
-- when the panel itself opened on the other monitor. Verified with a two-monitor
-- diagnostic. The panel does follow the focused output, so ask the compositor, which
-- is the only source that agrees with where the panel appeared.
local function detectFocusedOutput(done: () -> ())
  local function adopt(name: string?)
    local output = outputByName(name)
    if output ~= nil then
      outputName = output.name
      if output.width ~= screenWidth then
        screenWidth = output.width
        render()
      end
    end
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

-- How many tiles fit on each side of the centre before running past half the screen.
-- Makes `visible_items` an upper bound rather than something that can overflow.
local function halfWindow(): number
  local budget = screenWidth / 2 - (cfg.itemWidth * scaleAt(0)) / 2
  local limit = math.floor((cfg.visibleItems - 1) / 2)
  local used = 0
  local count = 0
  for d = 1, limit do
    local width = cfg.itemWidth * scaleAt(d) + GAP
    if used + width > budget then break end
    used += width
    count += 1
  end
  return math.max(1, count)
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
    return ui.row({ flexGrow = 1, align = "center", justify = "center" }, {
      ui.label({ text = text, color = "on_surface_variant", textAlign = "center" }),
    })
  end

  local half = halfWindow()
  -- One extra slot each side so tiles grow in and out instead of popping.
  local span = half + 1
  local wrapping = cfg.mode == "wrap" and count > (span * 2 + 1)
  local centre = math.floor(animPos + 0.5)

  local slots = {}
  local x = 0
  for offset = -span, span do
    local position = centre + offset
    local distance = position - animPos
    local width = cfg.itemWidth * scaleAt(distance)
    local height = cfg.itemHeight * scaleAt(distance)
    local index = indexAt(position, wrapping)
    table.insert(slots, {
      position = position,
      index = index,
      item = index ~= nil and view[index] or nil,
      width = width,
      height = height,
      x = x,
      opacity = opacityAt(distance),
    })
    x += width + GAP
  end

  -- Pixel offset that lands the point at `animPos` exactly on the screen centre.
  local function centreOfSlot(i: number): number
    local slot = slots[i]
    return slot.x + slot.width / 2
  end

  local base = math.floor(animPos)
  local fraction = animPos - base
  local lowIndex = base - (centre - span) + 1
  local target
  if slots[lowIndex] ~= nil and slots[lowIndex + 1] ~= nil then
    target = centreOfSlot(lowIndex) + (centreOfSlot(lowIndex + 1) - centreOfSlot(lowIndex)) * fraction
  elseif slots[lowIndex] ~= nil then
    target = centreOfSlot(lowIndex)
  else
    target = centreOfSlot(span + 1)
  end

  local children = { gapNode(screenWidth / 2 - target) }
  for _, slot in ipairs(slots) do
    table.insert(children, tileNode(
      slot.item,
      slot.index,
      slot.width,
      slot.height,
      slot.index == selected and slot.item ~= nil,
      slot.opacity
    ))
  end

  return ui.row({ flexGrow = 1, align = "center", justify = "start", gap = 0 }, children)
end

local function headerNode()
  local children = {}

  if searchOpen then
    table.insert(children, ui.input({
      key = "search",
      value = searchText,
      placeholder = noctalia.tr("search_placeholder"),
      focus = true,
      flexGrow = 1,
      onChange = "onSearch",
      onSubmit = "onApply",
    }))
  else
    table.insert(children, ui.label({
      text = noctalia.tr("title"),
      fontSize = 18,
      fontWeight = "bold",
      flexGrow = 1,
    }))
  end

  if #view > 0 then
    table.insert(children, ui.label({
      text = noctalia.tr("counter", { index = selected, total = #view }),
      color = "on_surface_variant",
    }))
  end

  return ui.row({ align = "center", gap = 12 }, children)
end

render = function()
  panel.render(ui.column({ flexGrow = 1, gap = 12, align = "stretch" }, {
    headerNode(),
    stripNode(),
    ui.label({
      text = noctalia.tr("hint"),
      color = "on_surface_variant",
      textAlign = "center",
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
  outputName, screenWidth = detectOutput()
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
