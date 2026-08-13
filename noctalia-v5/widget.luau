--!nonstrict
-- Bar widget: opens the carousel panel.

local PANEL = "yngwe/wallpaper-carousel:carousel"

local function render()
  barWidget.setGlyph(noctalia.getConfig("glyph") or "photo")
  barWidget.setTooltip(noctalia.tr("title"))
end

function update()
  render()
end

function onClick()
  noctalia.togglePanel(PANEL)
end

render()
