local M = {}

local base_defaults = {
  DiffBanditContext = {},  -- Will be set dynamically with sp color
  DiffBanditLineNumberLeft = { link = "LineNr" }, -- overridden dynamically (fg only)
  DiffBanditLineNumberRight = { link = "LineNr" }, -- overridden dynamically (fg only)
  DiffBanditSignColumn = { link = "Normal" },
  DiffBanditActiveChunk = {},
  DiffBanditConnectorText = { link = "Normal" },
  DiffBanditSplit = { link = "WinSeparator" },
  DiffBanditHiddenSplit = {},
  DiffBanditStatus = { link = "StatusLine" },
  DiffBanditStatusLine = { link = "StatusLine" },
  DiffBanditStatusAccent = { link = "StatusLine" },
  DiffBanditStatusMuted = { link = "StatusLineNC" },
  DiffBanditMutedText = { link = "Comment" },
  DiffBanditAccentText = { link = "Identifier" },
  DiffBanditOverviewContext = { link = "Normal" },
  DiffBanditOverviewCursor = { link = "CursorLineNr" },
  -- Git log browser columns (fg only, so the log's tinted background shows).
  DiffBanditLogHash = { link = "Constant", default = true },
  DiffBanditLogRef = { link = "Label", default = true },
  DiffBanditLogHead = { link = "Title", default = true },
  DiffBanditLogTag = { link = "Special", default = true },
  DiffBanditLogAdded = { link = "Added", default = true },
  DiffBanditLogRemoved = { link = "Removed", default = true },
  DiffBanditLogChanged = { link = "Changed", default = true },
  -- The commit panel's bar beside the file open in the diff (the row's
  -- background, DiffBanditPanelCurrent, is derived in apply_panel_current).
  DiffBanditPanelCurrentMarker = { link = "Special", default = true },
  -- Neutral cursorline so it doesn't wash out range backgrounds
  DiffBanditCursorLine = { bg = "NONE" },
}

local function apply_group(group, opts)
  vim.api.nvim_set_hl(0, group, opts)
end

local function adopt_diff_colors(base_name)
  local ok, base = pcall(vim.api.nvim_get_hl, 0, { name = base_name, link = false })
  if not ok then
    return {}
  end
  return base
end

local function get_foreground_color(hl_group, fallback)
  local colors = adopt_diff_colors(hl_group)
  return colors.fg or fallback
end

local function color_to_rgb(color)
  if type(color) == "number" then
    return math.floor(color / 65536) % 256, math.floor(color / 256) % 256, color % 256
  end
  if type(color) == "string" and color:match("^#%x%x%x%x%x%x$") then
    return tonumber(color:sub(2, 3), 16), tonumber(color:sub(4, 5), 16), tonumber(color:sub(6, 7), 16)
  end
  return nil
end

local function color_to_number(color)
  if type(color) == "number" then
    return color
  end
  local r, g, b = color_to_rgb(color)
  if not r then
    return nil
  end
  return (r * 65536) + (g * 256) + b
end

local function blend_color(base, target, amount)
  amount = math.max(0, math.min(1, tonumber(amount) or 0))
  local br, bg, bb = color_to_rgb(base)
  local tr, tg, tb = color_to_rgb(target)
  if not br or not tr then
    return target
  end
  local function mix(a, b)
    return math.floor(a + ((b - a) * amount) + 0.5)
  end
  return (mix(br, tr) * 65536) + (mix(bg, tg) * 256) + mix(bb, tb)
end

local function luminance(color)
  local r, g, b = color_to_rgb(color)
  if not r then
    return 0
  end
  return ((0.2126 * r) + (0.7152 * g) + (0.0722 * b)) / 255
end

local function color_delta(a, b)
  local ar, ag, ab = color_to_rgb(a)
  local br, bg, bb = color_to_rgb(b)
  if not ar or not br then
    return 1
  end
  local dr = (ar - br) / 255
  local dg = (ag - bg) / 255
  local db = (ab - bb) / 255
  return math.sqrt((dr * dr) + (dg * dg) + (db * db)) / math.sqrt(3)
end

local function readable_background(bg, normal_bg, min_delta)
  if not bg then
    return nil
  end
  bg = color_to_number(bg)
  if not bg then
    return nil
  end
  if normal_bg and color_delta(bg, normal_bg) < min_delta then
    return nil
  end
  return bg
end

local function default_background(kind, normal_bg)
  local dark = luminance(normal_bg) < 0.5
  if kind == "add" then
    return dark and 0x123D2B or 0xDDF4E6
  elseif kind == "delete" then
    return dark and 0x4A2426 or 0xF8D7DA
  elseif kind == "move" then
    return dark and 0x2F2646 or 0xEDE7FB
  end
  return dark and 0x253344 or 0xDDEBFF
end

local function semantic_background(kind, hl_group, normal_bg, theme)
  local overrides = (theme.colors or {})
  local override = readable_background(overrides[kind], normal_bg, 0)
  if override then
    return override
  end

  local min_delta = tonumber(theme.min_background_delta) or 0.08
  local colors = adopt_diff_colors(hl_group)
  local bg = readable_background(colors.bg, normal_bg, min_delta)
  if bg then
    return bg
  end

  local fg = color_to_number(colors.fg)
  if fg then
    local blended = blend_color(normal_bg, fg, theme.semantic_blend or 0.3)
    bg = readable_background(blended, normal_bg, min_delta)
    if bg then
      return bg
    end
  end

  return default_background(kind, normal_bg)
end

local function change_emphasis_background(change_bg, normal_bg, normal_fg, theme)
  local overrides = theme.colors or {}
  local override = color_to_number(overrides.change_emphasis)
  if override then
    return override
  end

  local dark = luminance(normal_bg) < 0.5
  local target = dark and normal_fg or 0x000000
  local amount = tonumber(theme.change_emphasis_strength) or 0.16
  local emphasis = blend_color(change_bg, target, amount)
  local min_delta = (tonumber(theme.min_background_delta) or 0.08) * 0.45
  if color_delta(emphasis, change_bg) < min_delta then
    emphasis = blend_color(change_bg, target, math.min(1, amount + 0.06))
  end
  return emphasis
end

-- The panel paints StatusLine and maps CursorLine away in its window, so
-- the open file's row takes CursorLine's colour by value, or a step off the
-- panel background when CursorLine would not show against it.
local function apply_panel_current(normal_bg, normal_fg)
  local panel_bg = color_to_number(adopt_diff_colors("StatusLine").bg) or normal_bg
  local bg = color_to_number(adopt_diff_colors("CursorLine").bg)
  if not bg or color_delta(bg, panel_bg) < 0.03 then
    bg = blend_color(panel_bg, normal_fg, 0.12)
  end
  apply_group("DiffBanditPanelCurrent", { bg = bg })
end

local function apply_theme_overrides(theme)
  for group, opts in pairs(theme.highlights or {}) do
    if type(group) == "string" and type(opts) == "table" then
      apply_group(group, opts)
    end
  end
end

-- Fallback reference backgrounds for a transparent Normal with no
-- ui.theme.background: a typical dark/light terminal background, chosen by
-- 'background' so light terminals don't blend against black.
local FALLBACK_DARK_BG = 0x1E1E1E
local FALLBACK_LIGHT_BG = 0xFFFFFF

--- Resolve the two backgrounds the theme derivation needs.
--- `ref_bg` is the colour everything is blended against (always a number):
--- ui.theme.background, then Normal.bg, then a 'background'-based fallback.
--- `paint_bg` is what "page" groups (context rows, gutters, splits) paint:
--- "NONE" when the colorscheme is transparent so the terminal shows through,
--- otherwise ref_bg. ui.theme.transparent forces either mode; nil detects it
--- from Normal having no background (the usual transparent-theme setup).
local function resolve_backgrounds(normal_base, theme)
  local normal_bg = color_to_number(normal_base.bg)
  local ref_bg = color_to_number(theme.background)
  if not ref_bg and type(theme.background) == "string" then
    -- Colour names ("Black", "DarkSlateGray"); -1 when unknown.
    local named = vim.api.nvim_get_color_by_name(theme.background)
    ref_bg = named >= 0 and named or nil
  end
  ref_bg = ref_bg or normal_bg
  if not ref_bg then
    ref_bg = vim.o.background == "light" and FALLBACK_LIGHT_BG or FALLBACK_DARK_BG
  end
  local transparent = theme.transparent
  if transparent == nil then
    transparent = normal_bg == nil
  end
  return ref_bg, transparent and "NONE" or ref_bg
end

local function apply_diff_variants(config)
  local normal_base = adopt_diff_colors("Normal")
  local ui = (config and config.ui) or {}
  local theme = ui.theme or {}

  local normal_bg, paint_bg = resolve_backgrounds(normal_base, theme)
  local normal_fg = color_to_number(normal_base.fg)
    or (luminance(normal_bg) < 0.5 and 0xFFFFFF or 0x000000)
  local add_bg = semantic_background("add", "DiffAdd", normal_bg, theme)
  local delete_bg = semantic_background("delete", "DiffDelete", normal_bg, theme)
  local change_bg = semantic_background("change", "DiffChange", normal_bg, theme)
  local text_bg = change_emphasis_background(change_bg, normal_bg, normal_fg, theme)
  local dark_theme = luminance(normal_bg) < 0.5
  local move_bg = readable_background((theme.colors or {}).move, normal_bg, 0)
    or default_background("move", normal_bg)
  local move_emph = readable_background((theme.colors or {}).move_emphasis, normal_bg, 0)
    or blend_color(move_bg, dark_theme and 0xA78BFA or 0x5B21B6, dark_theme and 0.34 or 0.22)
  local move_badge_fg = dark_theme and 0xCBA6F7 or 0x6D28D9

  -- Get foreground colors - connector uses normal text
  local connector_fg = normal_fg

  apply_group("DiffBanditMove", {
    bg = move_bg,
    fg = "NONE",
  })
  apply_group("DiffBanditMoveEmphasis", {
    bg = move_emph,
    fg = "NONE",
  })
  apply_group("DiffBanditMoveBadge", {
    fg = move_badge_fg,
    bg = blend_color(move_bg, move_emph, 0.35),
    italic = true,
  })
  apply_group("DiffBanditConnectorMove", {
    bg = move_bg,
    fg = connector_fg,
  })
  apply_group("DiffBanditConnectorMoveLine", {
    fg = move_badge_fg,
    bg = paint_bg,
  })

  -- Add background only; keep foreground as NONE so default text color is preserved
  apply_group("DiffBanditAdd", {
    bg = add_bg,
    fg = "NONE",
  })

  -- Delete background with normal text color (not red)
  apply_group("DiffBanditDelete", {
    bg = delete_bg,
    fg = "NONE",
  })

  apply_group("DiffBanditChangeLeft", {
    bg = change_bg,
    fg = "NONE",
    underline = false,
  })

  apply_group("DiffBanditChangeRight", {
    bg = change_bg,
    fg = "NONE",
    underline = false,
  })

  -- Emphasis for intra-line changed tokens (slightly stronger than change_bg)
  apply_group("DiffBanditChangeEmphasis", {
    bg = text_bg,
    fg = "NONE",
    underline = false,
  })

  -- Special highlight for left side of additions (shows underline with normal text color)
  apply_group("DiffBanditAddLeft", {
    bg = add_bg,
    fg = "NONE",
    underline = true,
    sp = add_bg,
  })

  -- Context highlight - no sp set to avoid conflicts with separator underlines
  apply_group("DiffBanditContext", {
    bg = paint_bg,
    fg = "NONE",
  })

  local soft_split_fg = blend_color(normal_bg, get_foreground_color("LineNr", "#808080"), ui.split_blend or 0.3)
  apply_group("DiffBanditSplit", {
    fg = soft_split_fg,
    bg = paint_bg,
  })

  -- Hidden separators draw the glyph in the background colour. Transparent:
  -- the glyph takes the reference background (invisible when
  -- ui.theme.background matches the terminal) over a see-through cell.
  apply_group("DiffBanditHiddenSplit", {
    fg = normal_bg,
    bg = paint_bg,
  })

  -- Status strips and panels (nav/commit panel, log view) get a faint tint on
  -- opaque themes; transparent themes keep them see-through like the panes.
  local status_bg = paint_bg == "NONE" and "NONE"
    or blend_color(normal_bg, get_foreground_color("LineNr", "#808080"), 0.08)
  local status_muted = get_foreground_color("Comment", "#808080")
  local status_accent = get_foreground_color("Identifier", normal_fg)
  apply_group("DiffBanditStatus", {
    bg = status_bg,
    fg = normal_fg,
  })
  apply_group("DiffBanditStatusLine", {
    bg = status_bg,
    fg = status_muted,
  })
  apply_group("DiffBanditStatusAccent", {
    bg = status_bg,
    fg = status_accent,
    bold = true,
  })
  apply_group("DiffBanditStatusMuted", {
    bg = status_bg,
    fg = status_muted,
  })
  apply_group("DiffBanditMutedText", {
    bg = "NONE",
    fg = status_muted,
  })
  apply_group("DiffBanditAccentText", {
    bg = "NONE",
    fg = status_accent,
    bold = true,
  })

  -- Separator line highlights for text buffers (use underline attribute)
  apply_group("DiffBanditAddLeftSeparator", {
    underline = true,
    sp = add_bg,
  })

  apply_group("DiffBanditDeleteRightSeparator", {
    underline = true,
    sp = delete_bg,
  })

  -- Separator line highlights for connector buffer (use fg for overlay)
  for name, color in pairs({ AddLeft = add_bg, DeleteRight = delete_bg, Change = change_bg }) do
    apply_group("DiffBandit" .. name .. "SeparatorConnector", {
      fg = color,
      underline = true,
      sp = color,
    })
  end

  -- Filler/placeholder highlights
  apply_group("DiffBanditGap", {
    bg = paint_bg,
    fg = get_foreground_color("Comment", "#808080"),
  })

  apply_group("DiffBanditPlaceholder", {
    bg = paint_bg,
    fg = get_foreground_color("Comment", "#808080"),
  })

  apply_group("DiffBanditEmptyNotice", {
    bg = paint_bg,
    fg = get_foreground_color("Comment", "#808080"),
    italic = true,
  })

  apply_group("DiffBanditEofNotice", {
    fg = get_foreground_color("Comment", "#808080"),
    italic = true,
  })

  local fold_bg = paint_bg == "NONE" and "NONE"
    or blend_color(normal_bg, get_foreground_color("LineNr", "#808080"), 0.12)
  local fold_fg = get_foreground_color("Comment", "#808080")
  apply_group("DiffBanditFold", {
    bg = fold_bg,
    fg = fold_fg,
    italic = true,
  })
  apply_group("DiffBanditFoldLineNumber", {
    bg = fold_bg,
    fg = fold_fg,
  })

  -- Per-diff-kind connector and overview groups:
  -- full-line connector backgrounds, stroke colors for connector routing
  -- (background colors reused as fg for visual continuity), expansion
  -- glyphs (◥/◤ triangles bridging underline to colored region), and
  -- overview marks (fg matches bg so the minimap reads as solid blocks)
  for kind, color in pairs({ Add = add_bg, Delete = delete_bg, Change = change_bg }) do
    apply_group("DiffBanditConnector" .. kind, { bg = color, fg = connector_fg })
    apply_group("DiffBanditConnector" .. kind .. "Line", { fg = color, bold = true })
    apply_group("DiffBanditConnectorExpansion" .. kind, { fg = color, bg = paint_bg, bold = true })
    apply_group("DiffBanditOverview" .. kind, { bg = color, fg = color })
  end

  apply_group("DiffBanditConnectorExpansionAddUnderline", {
    fg = add_bg,
    bg = paint_bg,
    underline = true,
    sp = add_bg,
    bold = true,
  })

  apply_group("DiffBanditConnectorContext", {
    bg = paint_bg,
    fg = get_foreground_color("Comment", "#808080"),
  })

  apply_group("DiffBanditOverviewContext", {
    bg = paint_bg,
    fg = normal_bg,
  })
  apply_group("DiffBanditOverviewCursor", {
    fg = normal_fg,
    underline = true,
    sp = normal_fg,
    bold = true,
  })

  -- Variants for line numbers with diff backgrounds (for visual text overlay)
  local line_number_fg = get_foreground_color("LineNr", "#808080")

  -- Base number colors take only LineNr's FOREGROUND: many colorschemes give
  -- LineNr its own background, which painted a lighter strip over the number
  -- cells on context rows. With no bg the pane background shows through, so
  -- non-hunk rows match the document panes exactly (band fills still paint
  -- over these rows).
  apply_group("DiffBanditLineNumberLeft", { fg = line_number_fg })
  apply_group("DiffBanditLineNumberRight", { fg = line_number_fg })
  -- The editable right pane's sign column must share the pane background
  -- instead of the colorscheme's SignColumn bg.
  apply_group("DiffBanditSignColumn", { bg = paint_bg })
  -- Band continuation into the sign column: line_hl_group does not cover the
  -- sign column, so band rows place a low-priority blank sign carrying the
  -- band background (real signs outrank it and still display).
  apply_group("DiffBanditSignAdd", { bg = add_bg })
  apply_group("DiffBanditSignChange", { bg = change_bg })
  -- Diagnostic glyphs on band rows: the diagnostic sign highlights are
  -- foreground-only, so the glyph cell showed the plain sign-column
  -- background inside a band. Band rows mirror the glyph with these
  -- combined groups (diagnostic fg over band bg).
  for severity, diag_group in pairs({
    Error = "DiagnosticSignError",
    Warn = "DiagnosticSignWarn",
    Info = "DiagnosticSignInfo",
    Hint = "DiagnosticSignHint",
  }) do
    local diag_fg = get_foreground_color(diag_group, "#808080")
    apply_group("DiffBanditSignAdd" .. severity, { fg = diag_fg, bg = add_bg })
    apply_group("DiffBanditSignChange" .. severity, { fg = diag_fg, bg = change_bg })
  end
  for name, color in pairs({ RightAdd = add_bg, LeftDelete = delete_bg, LeftChange = change_bg, RightChange = change_bg }) do
    apply_group("DiffBanditLineNumber" .. name, { fg = line_number_fg, bg = color })
  end

  -- Underlined variants for origin rows (Left: additions, Right: deletions)
  for name, color in pairs({ LeftUnderline = add_bg, RightUnderline = delete_bg }) do
    apply_group("DiffBanditLineNumber" .. name, { fg = line_number_fg, underline = true, sp = color })
  end

  apply_panel_current(normal_bg, normal_fg)
  apply_theme_overrides(theme)
end

function M.apply(config)
  for group, opts in pairs(base_defaults) do
    apply_group(group, opts)
  end
  apply_diff_variants(config)
  -- Keep the headless Lazygit/CLI pager palette synced with the live colorscheme.
  local ok_t, pager_theme = pcall(require, "diffbandit.pager.theme")
  if ok_t and pager_theme.export_current then
    pcall(pager_theme.export_current)
  end
end

return M
