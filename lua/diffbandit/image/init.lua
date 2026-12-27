-- Visual Image Diff Controller attached to a DiffBandit Session (or Merge
-- binary conflict picker).
--
-- Manages comparison modes (Side-by-Side, Swipe Curtain, Onion/Flicker,
-- Perceptual Pixel Diff, Difference |A - B|), Image Hunk navigation (]c/[c),
-- synchronized zoom/pan, transparency backdrops, dimension-mismatch anchors,
-- Pixel Inspector loupe, async decoding with cancellation, and instant toggle
-- to Hex / SVG XML diff.
local cache = require("diffbandit.image.cache")
local canvas = require("diffbandit.image.canvas")
local decoder = require("diffbandit.image.decoder")
local diff_mod = require("diffbandit.image.diff")
local format = require("diffbandit.image.format")
local keyhelp = require("diffbandit.util.keyhelp")
local kitty = require("diffbandit.kitty")
local nvim = require("diffbandit.util.nvim")

local M = {}

local MODES = { "side-by-side", "swipe", "onion", "diff", "subtract" }
local MODE_LABELS = {
  ["side-by-side"] = "Side",
  swipe = "Swipe",
  onion = "Onion",
  diff = "Diff",
  subtract = "|A-B|",
}
local BACKDROPS = { "checker-dark", "checker-light", "black", "white", "theme" }
local ANCHORS = { "top-left", "center", "scale" }
local GAINS = { 1, 2, 4, 8, 16 }
local ZOOMS = { 0, 1.0, 1.5, 2.0, 3.0, 4.0, 6.0, 8.0 }

local function normalize_mode(mode)
  if mode == "side" or mode == "side-by-side" then
    return "side-by-side"
  elseif mode == "swipe" or mode == "curtain" then
    return "swipe"
  elseif mode == "onion" or mode == "blend" or mode == "flicker" then
    return "onion"
  elseif mode == "diff" or mode == "pixel" or mode == "heatmap" then
    return "diff"
  elseif mode == "subtract" or mode == "difference" then
    return "subtract"
  end
  return nil
end

local function default_backdrop(config)
  local bd = format.image_config(config).backdrop or "auto"
  if bd == "auto" then
    return vim.o.background == "light" and "checker-light" or "checker-dark"
  end
  for _, v in ipairs(BACKDROPS) do
    if v == bd then
      return v
    end
  end
  return "checker-dark"
end

local function index_of(list, value, fallback)
  for i, v in ipairs(list) do
    if v == value then
      return i
    end
  end
  return fallback or 1
end

--- True when the left/right sources contain an image that can be rendered
--- visually (respecting ui.image.enabled, Kitty capability, and SVG settings).
function M.is_eligible(left, right, config, kitty_enabled, opts)
  opts = opts or {}
  if not kitty_enabled then
    return false
  end
  if not format.enabled(config) then
    return false
  end
  local lmeta = left and left.image_meta or nil
  local rmeta = right and right.image_meta or nil
  if not (lmeta or rmeta) then
    return false
  end
  local is_svg = (lmeta and lmeta.is_svg) or (rmeta and rmeta.is_svg)
  if is_svg then
    local svg_mode = format.svg_mode(config)
    if svg_mode == "off" then
      return false
    end
    if svg_mode == "toggle" and not opts.force_visual then
      return false
    end
    if not opts.skip_svg_check and not decoder.can_decode_svg(config) then
      return false
    end
  end
  return true
end

function M.has_image_source(left, right)
  return (left and left.image_meta ~= nil) or (right and right.image_meta ~= nil)
end

local Controller = {}
Controller.__index = Controller

function M.new(host, config, opts)
  opts = opts or {}
  local img_cfg = format.image_config(config)
  local self = setmetatable({
    host = host,
    config = config,
    active = false,
    user_disabled = false,
    force_visual = false,
    conflict_mode = opts.conflict_mode == true,
    conflict_picked = nil,
    conflict_on_pick = opts.on_pick,
    mode = normalize_mode(img_cfg.default_mode) or "side-by-side",
    split_pos = 0.5,
    swipe_vertical = false,
    onion_alpha = 0.5,
    flicker_side = 0, -- 0 = blend, 1 = left, 2 = right
    auto_blink = false,
    blink_timer = nil,
    threshold = tonumber(img_cfg.diff_threshold) or 0.05,
    ignore_antialiasing = img_cfg.ignore_antialiasing ~= false,
    diff_style = img_cfg.diff_style == "heatmap" and "heatmap" or "mask",
    gain_idx = 3, -- 4x
    show_boxes = img_cfg.show_boxes ~= false,
    backdrop_idx = index_of(BACKDROPS, default_backdrop(config), 1),
    anchor_idx = index_of(ANCHORS, img_cfg.anchor or "top-left", 1),
    zoom_idx = 1, -- 0 = Fit
    pan_x = 0.5,
    pan_y = 0.5,
    active_region = 0,
    show_loupe = false,
    loupe_x = 0,
    loupe_y = 0,
    left_source = nil,
    right_source = nil,
    left_img = nil,
    right_img = nil,
    diff_result = nil,
    decode_gen = 0,
    decode_handles = {},
    decode_error = nil,
    decoding = false,
  }, Controller)
  return self
end

function Controller:stop_blink()
  self.auto_blink = false
  if self.blink_timer then
    pcall(function()
      self.blink_timer:stop()
      self.blink_timer:close()
    end)
    self.blink_timer = nil
  end
  self.flicker_side = 0
end

function Controller:cancel_decodes()
  self.decode_gen = self.decode_gen + 1
  for _, h in ipairs(self.decode_handles or {}) do
    if h and h.cancel then
      pcall(h.cancel)
    end
  end
  self.decode_handles = {}
  self.decoding = false
end

function Controller:is_svg()
  local lm = self.left_source and self.left_source.image_meta
  local rm = self.right_source and self.right_source.image_meta
  return (lm and lm.is_svg == true) or (rm and rm.is_svg == true)
end

function Controller:set_sources(left, right, opts)
  opts = opts or {}
  self:cancel_decodes()
  self:stop_blink()
  self.left_source = left
  self.right_source = right
  self.left_img = nil
  self.right_img = nil
  self.diff_result = nil
  self.decode_error = nil
  self.active_region = 0
  self.zoom_idx = 1
  self.pan_x = 0.5
  self.pan_y = 0.5
  self.show_loupe = false
  self.user_disabled = false
  self.force_visual = opts.force_visual == true
  canvas.invalidate(self)

  local eligible = M.is_eligible(left, right, self.config, kitty.enabled(self.host), {
    force_visual = self.force_visual,
    skip_svg_check = opts.skip_svg_check,
  })
  if eligible then
    self.active = true
    self:start_decode()
  else
    self.active = false
    canvas.hide(self)
  end
  return self.active
end

function Controller:recompute_diff()
  if not (self.left_img or self.right_img) then
    self.diff_result = nil
    return
  end
  local anchor = ANCHORS[self.anchor_idx]
  local max_dim = tonumber(format.image_config(self.config).max_decode_dim) or 4096
  local lk = cache.image_key(self.left_source, max_dim) or "nil"
  local rk = cache.image_key(self.right_source, max_dim) or "nil"
  local dkey = table.concat({
    lk, rk, anchor,
    string.format("%.3f", self.threshold),
    self.ignore_antialiasing and "aa1" or "aa0",
  }, "|")
  local cached = cache.get_diff(dkey)
  if cached then
    self.diff_result = cached
  else
    local res = diff_mod.analyze(self.left_img, self.right_img, {
      threshold = self.threshold,
      ignore_antialiasing = self.ignore_antialiasing,
      anchor = anchor,
    })
    cache.put_diff(dkey, res)
    self.diff_result = res
  end
  if self.active_region > #(self.diff_result.regions or {}) then
    self.active_region = 0
  end
end

function Controller:start_decode()
  self:cancel_decodes()
  local gen = self.decode_gen
  local need_left = self.left_source and self.left_source.image_meta ~= nil
  local need_right = self.right_source and self.right_source.image_meta ~= nil
  local pending = (need_left and 1 or 0) + (need_right and 1 or 0)
  if pending == 0 then
    self.active = false
    canvas.hide(self)
    return
  end

  self.decoding = true
  self.decode_error = nil
  local errs = {}

  local function finish_one()
    if gen ~= self.decode_gen or self.host.disposed or not self.active then
      return
    end
    pending = pending - 1
    if pending > 0 then
      return
    end
    self.decoding = false
    if not (self.left_img or self.right_img) then
      self.decode_error = table.concat(errs, "; ")
      -- For SVGs without a rasterizer, silently drop back to XML text diff!
      if self:is_svg() and not self.force_visual then
        self.active = false
        canvas.hide(self)
        if self.host.render then
          pcall(self.host.render, self.host)
        end
        return
      end
      canvas.paint_message(self, {
        "Unable to decode image for visual diff",
        self.decode_error ~= "" and self.decode_error or "(press x to view hex diff)",
      })
      return
    end
    -- Update header metadata with decoded native dimensions when absent
    if self.left_img and self.left_source and self.left_source.image_meta then
      self.left_source.image_meta.width = self.left_img.orig_width or self.left_img.width
      self.left_source.image_meta.height = self.left_img.orig_height or self.left_img.height
    end
    if self.right_img and self.right_source and self.right_source.image_meta then
      self.right_source.image_meta.width = self.right_img.orig_width or self.right_img.width
      self.right_source.image_meta.height = self.right_img.orig_height or self.right_img.height
    end
    self:recompute_diff()
    self.loupe_x = math.floor((self.diff_result and self.diff_result.canvas_w or 1) / 2)
    self.loupe_y = math.floor((self.diff_result and self.diff_result.canvas_h or 1) / 2)
    self:render()
    if self.host.render_status_headers then
      pcall(self.host.render_status_headers, self.host)
    end
  end

  if need_left then
    local h = decoder.decode_async(self.left_source, self.config, function(img, err)
      if gen ~= self.decode_gen then
        return
      end
      self.left_img = img
      if err then
        errs[#errs + 1] = "left: " .. tostring(err)
      end
      finish_one()
    end)
    self.decode_handles[#self.decode_handles + 1] = h
  end
  if need_right then
    local h = decoder.decode_async(self.right_source, self.config, function(img, err)
      if gen ~= self.decode_gen then
        return
      end
      self.right_img = img
      if err then
        errs[#errs + 1] = "right: " .. tostring(err)
      end
      finish_one()
    end)
    self.decode_handles[#self.decode_handles + 1] = h
  end

  if self.decoding and pending > 0 then
    canvas.paint_message(self, { "Decoding image..." })
  end
end

function Controller:compose_spec(cols, rows, cell_w, cell_h, palette, display_p3)
  return {
    cols = cols,
    rows = rows,
    cell_w = cell_w,
    cell_h = cell_h,
    mode = self.mode,
    split_pos = self.split_pos,
    swipe_vertical = self.swipe_vertical,
    flicker_side = self.flicker_side,
    diff_style = self.diff_style,
    backdrop = BACKDROPS[self.backdrop_idx],
    onion_alpha = self.onion_alpha,
    subtract_gain = GAINS[self.gain_idx],
    anchor = ANCHORS[self.anchor_idx],
    show_boxes = self.show_boxes,
    show_loupe = self.show_loupe,
    display_p3 = display_p3,
    zoom = ZOOMS[self.zoom_idx],
    pan_x = self.pan_x,
    pan_y = self.pan_y,
    active_region = self.active_region > 0 and self.active_region or nil,
    loupe_x = self.loupe_x,
    loupe_y = self.loupe_y,
    palette = palette,
  }
end

function Controller:render_key(cols, rows, cell_w, cell_h, space, pal)
  return table.concat({
    tostring(self.decode_gen),
    cols, rows, cell_w, cell_h, space,
    self.mode,
    string.format("%.3f", self.split_pos),
    self.swipe_vertical and "v1" or "v0",
    tostring(self.flicker_side),
    self.diff_style,
    tostring(self.backdrop_idx),
    string.format("%.2f", self.onion_alpha),
    tostring(self.gain_idx),
    tostring(self.anchor_idx),
    self.show_boxes and "b1" or "b0",
    self.show_loupe and ("l" .. self.loupe_x .. "," .. self.loupe_y) or "l0",
    tostring(self.zoom_idx),
    string.format("%.3f,%.3f", self.pan_x, self.pan_y),
    tostring(self.active_region),
    string.format("%.3f", self.threshold),
    self.ignore_antialiasing and "aa1" or "aa0",
    table.concat(pal.theme_bg or {}, ","),
  }, "|")
end

local function hex_rgba(r, g, b, a)
  return string.format("#%02X%02X%02X%02X", r or 0, g or 0, b or 0, a or 0)
end

function Controller:build_hud_lines(width, hud_rows)
  local marks = {}
  local function build_line()
    local parts, col = {}, 0
    local row = 0
    return {
      set_row = function(r)
        row = r
        parts, col = {}, 0
      end,
      add = function(txt, hl)
        if not txt or txt == "" then
          return
        end
        if hl then
          marks[#marks + 1] = { row = row, col = col, end_col = col + #txt, hl = hl }
        end
        parts[#parts + 1] = txt
        col = col + #txt
      end,
      text = function()
        return table.concat(parts)
      end,
    }
  end

  local b = build_line()
  b.set_row(0)
  b.add(" ")
  for i, m in ipairs(MODES) do
    local label = tostring(i) .. ":" .. MODE_LABELS[m]
    if m == self.mode then
      b.add("[" .. label .. "]", "DiffBanditStatusAccent")
    else
      b.add(" " .. label .. " ", "DiffBanditMutedText")
    end
  end
  b.add(" | ", "DiffBanditMutedText")
  if self.diff_result then
    local d = self.diff_result
    local pct = string.format("%.2f%%", (d.changed_ratio or 0) * 100)
    local psnr = (not self.left_img or not self.right_img) and "--"
      or ((d.psnr == math.huge or d.psnr < 0) and "inf" or string.format("%.1fdB", d.psnr))
    b.add(string.format("%dpx (%s) PSNR %s", d.changed_pixels or 0, pct, psnr),
      d.identical and "DiffBanditAdd" or "DiffBanditAccentText")
    if d.size_mismatch then
      b.add(" [dim!]", "DiffBanditDelete")
    end
  elseif self.decoding then
    b.add("decoding...", "DiffBanditMutedText")
  end
  local z = ZOOMS[self.zoom_idx]
  b.add(string.format(" | %s | K:%s | x:%s",
    z == 0 and "Fit" or string.format("%d%%", math.floor(z * 100 + 0.5)),
    BACKDROPS[self.backdrop_idx],
    self:is_svg() and "xml" or "hex"), "DiffBanditMutedText")
  local line1 = b.text()

  if hud_rows < 2 then
    return { line1 }, marks
  end

  b.set_row(1)
  b.add(" ")
  if self.conflict_mode then
    local picked_txt = self.conflict_picked and ("PICKED " .. self.conflict_picked:upper() .. " (:w resolve)") or "CONFLICT: >> Local | << Remote"
    b.add(picked_txt, self.conflict_picked and "DiffBanditAdd" or "DiffBanditDelete")
    b.add(" | ", "DiffBanditMutedText")
  end
  if self.mode == "swipe" then
    b.add(string.format("Curtain %d%% (%s)  h/l move  v flip  c 50%%",
      math.floor(self.split_pos * 100 + 0.5),
      self.swipe_vertical and "horiz" or "vert"), "DiffBanditStatus")
  elseif self.mode == "onion" then
    local lbl = self.flicker_side == 1 and "BLINK:BEFORE"
      or (self.flicker_side == 2 and "BLINK:AFTER"
        or string.format("Blend %d%%", math.floor(self.onion_alpha * 100 + 0.5)))
    b.add(string.format("Onion %s  h/l blend  b flip  B auto-blink:%s",
      lbl, self.auto_blink and "ON" or "off"), "DiffBanditStatus")
  elseif self.mode == "diff" then
    local nreg = #(self.diff_result and self.diff_result.regions or {})
    b.add(string.format("Thresh %d%% ({/})  d:%s  A:aa-%s  ]c/[c regions(%d)",
      math.floor(self.threshold * 100 + 0.5),
      self.diff_style,
      self.ignore_antialiasing and "on" or "off",
      nreg), "DiffBanditStatus")
  elseif self.mode == "subtract" then
    b.add(string.format("|A-B| Gain %dx (G cycle)  a:%s  o:boxes-%s",
      GAINS[self.gain_idx], ANCHORS[self.anchor_idx], self.show_boxes and "on" or "off"), "DiffBanditStatus")
  else
    local nreg = #(self.diff_result and self.diff_result.regions or {})
    b.add(string.format("Side-by-Side  a:%s  o:boxes-%s  ]c/[c regions(%d)  g? help",
      ANCHORS[self.anchor_idx], self.show_boxes and "on" or "off", nreg), "DiffBanditStatus")
  end

  if self.show_loupe and self.diff_result then
    local d = self.diff_result
    local anchor = ANCHORS[self.anchor_idx]
    local r1, g1, b1, a1 = diff_mod.sample_aligned(self.left_img, self.loupe_x, self.loupe_y, d.canvas_w, d.canvas_h, anchor)
    local r2, g2, b2, a2 = diff_mod.sample_aligned(self.right_img, self.loupe_x, self.loupe_y, d.canvas_w, d.canvas_h, anchor)
    b.add(string.format(" | (%d,%d) %s->%s",
      self.loupe_x, self.loupe_y, hex_rgba(r1, g1, b1, a1), hex_rgba(r2, g2, b2, a2)), "DiffBanditAccentText")
  end

  local line2 = b.text()
  -- Clamp display lines gently so Neovim never wraps inside the float.
  return { line1, line2 }, marks
end

function Controller:render()
  if not self.active or self.host.disposed then
    return false
  end
  if not kitty.enabled(self.host) then
    self.active = false
    canvas.hide(self)
    return false
  end
  if self.decoding then
    return canvas.paint_message(self, { "Decoding image..." })
  end
  if not (self.left_img or self.right_img) then
    if self.decode_error then
      return canvas.paint_message(self, { "Unable to decode image", self.decode_error })
    end
    return false
  end
  return canvas.paint(self)
end

function Controller:invalidate()
  canvas.invalidate(self)
end

function Controller:hide()
  self:stop_blink()
  canvas.hide(self)
end

function Controller:dispose()
  self:cancel_decodes()
  self:stop_blink()
  self:clear_panel_keymaps()
  self.active = false
  canvas.destroy(self)
end

-- --- Interactive Controls -------------------------------------------------

function Controller:set_mode(mode)
  local norm = normalize_mode(mode)
  if not norm then
    return false
  end
  if not self.active and M.has_image_source(self.left_source, self.right_source) then
    self:toggle_visual(true)
  end
  if norm ~= "onion" then
    self:stop_blink()
  end
  self.mode = norm
  self:render()
  if self.host.render_status_headers then
    pcall(self.host.render_status_headers, self.host)
  end
  return true
end

function Controller:cycle_mode(delta)
  local idx = index_of(MODES, self.mode, 1)
  local next_idx = ((idx - 1 + delta) % #MODES) + 1
  return self:set_mode(MODES[next_idx])
end

function Controller:step_region(delta)
  local regions = self.diff_result and self.diff_result.regions or {}
  if #regions == 0 then
    nvim.notify_info("No visual diff regions found")
    return false
  end
  self.show_boxes = true
  if self.active_region < 1 then
    self.active_region = delta > 0 and 1 or #regions
  else
    self.active_region = ((self.active_region - 1 + delta) % #regions) + 1
  end
  local rg = regions[self.active_region]
  if ZOOMS[self.zoom_idx] > 0 and self.diff_result then
    self.pan_x = (rg.x + rg.w / 2) / math.max(1, self.diff_result.canvas_w)
    self.pan_y = (rg.y + rg.h / 2) / math.max(1, self.diff_result.canvas_h)
  end
  self:render()
  if self.host.render_status_headers then
    pcall(self.host.render_status_headers, self.host)
  end
  return true
end

function Controller:move_horizontal(delta, coarse)
  local step = coarse and 0.15 or 0.05
  if self.show_loupe and self.diff_result then
    local px_step = coarse and 16 or 1
    self.loupe_x = math.max(0, math.min(self.diff_result.canvas_w - 1, self.loupe_x + delta * px_step))
    self:render()
    return
  end
  if self.mode == "swipe" then
    self.split_pos = math.max(0, math.min(1, self.split_pos + delta * step))
    self:render()
  elseif self.mode == "onion" then
    self.flicker_side = 0
    self.onion_alpha = math.max(0, math.min(1, self.onion_alpha + delta * step))
    self:render()
  elseif ZOOMS[self.zoom_idx] > 0 then
    self.pan_x = math.max(0, math.min(1, self.pan_x + delta * step))
    self:render()
  end
end

function Controller:move_vertical(delta, coarse)
  local step = coarse and 0.15 or 0.05
  if self.show_loupe and self.diff_result then
    local px_step = coarse and 16 or 1
    self.loupe_y = math.max(0, math.min(self.diff_result.canvas_h - 1, self.loupe_y + delta * px_step))
    self:render()
    return
  end
  if self.mode == "swipe" and self.swipe_vertical then
    self.split_pos = math.max(0, math.min(1, self.split_pos + delta * step))
    self:render()
  elseif ZOOMS[self.zoom_idx] > 0 then
    self.pan_y = math.max(0, math.min(1, self.pan_y + delta * step))
    self:render()
  end
end

function Controller:toggle_flicker()
  if self.mode ~= "onion" then
    self.mode = "onion"
  end
  self.flicker_side = self.flicker_side == 1 and 2 or 1
  self:render()
end

function Controller:toggle_auto_blink()
  if self.auto_blink then
    self:stop_blink()
    self:render()
    return
  end
  if self.mode ~= "onion" then
    self.mode = "onion"
  end
  self.auto_blink = true
  self.flicker_side = 1
  local interval = math.max(100, tonumber(format.image_config(self.config).blink_interval_ms) or 500)
  local uv = vim.uv or vim.loop
  local timer = uv.new_timer()
  self.blink_timer = timer
  timer:start(interval, interval, vim.schedule_wrap(function()
    if self.host.disposed or not self.active or not self.auto_blink then
      self:stop_blink()
      return
    end
    self.flicker_side = self.flicker_side == 1 and 2 or 1
    self:render()
  end))
  self:render()
end

function Controller:adjust_threshold(delta)
  self.threshold = math.max(0, math.min(0.50, math.floor((self.threshold + delta) * 100 + 0.5) / 100))
  self.active_region = 0
  self:recompute_diff()
  self:render()
  if self.host.render_status_headers then
    pcall(self.host.render_status_headers, self.host)
  end
end

function Controller:toggle_visual(force_on)
  if not M.has_image_source(self.left_source, self.right_source) then
    nvim.notify_info("Current file is not a recognized image")
    return false
  end
  if not kitty.enabled(self.host) then
    nvim.notify_warn("Visual image diff requires a Kitty graphics terminal")
    return false
  end
  local want = force_on ~= nil and force_on or (not self.active)
  if want == self.active then
    return self.active
  end
  if want then
    self.user_disabled = false
    self.force_visual = true
    self.active = true
    if self.host.kitty_state then
      require("diffbandit.kitty.canvas").destroy(self.host)
    end
    if not (self.left_img or self.right_img) then
      self:start_decode()
    else
      self:render()
    end
  else
    self.user_disabled = true
    self.active = false
    self:hide()
    -- Ensure lazy hex dump is populated if switching to Hex view for a raster image
    if self.host.ensure_hex_sources then
      self.host:ensure_hex_sources()
    end
    if self.host.render then
      self.host.last_viewport_render_key = nil
      self.host:render()
    end
  end
  if self.host.setup_keymaps then
    self.host:clear_keymaps()
    self.host:setup_keymaps()
  end
  if self.host.render_status_headers then
    pcall(self.host.render_status_headers, self.host)
  end
  return self.active
end

function Controller:handle_mouse_click()
  if not (self.active and self._last_rect and self._last_compose_rects and self._last_cell_px) then
    return
  end
  local ok, pos = pcall(vim.fn.getmousepos)
  if not (ok and type(pos) == "table" and pos.screenrow and pos.screencol) then
    return
  end
  local r = self._last_rect
  local sr = pos.screenrow - 1
  local sc = pos.screencol - 1
  if sr < r.row or sr >= r.row + r.rows or sc < r.col or sc >= r.col + r.cols then
    return
  end
  local px = (sc - r.col + 0.5) * self._last_cell_px.w
  local py = (sr - r.row + 0.5) * self._last_cell_px.h
  local rects = self._last_compose_rects
  local function hit(box)
    if box and px >= box.x and px <= box.x + box.w and py >= box.y and py <= box.y + box.h then
      return {
        ix = math.max(0, math.min(rects.cw - 1, math.floor((px - box.x) / box.scale))),
        iy = math.max(0, math.min(rects.ch - 1, math.floor((py - box.y) / box.scale))),
        nx = (px - box.x) / math.max(1, box.w),
        ny = (py - box.y) / math.max(1, box.h),
      }
    end
    return nil
  end
  local p = rects.single and hit(rects.single) or hit(rects.left) or hit(rects.right)
  if not p then
    return
  end
  if self.show_loupe then
    self.loupe_x = p.ix
    self.loupe_y = p.iy
    self:render()
  elseif self.mode == "swipe" then
    self.split_pos = math.max(0, math.min(1, self.swipe_vertical and p.ny or p.nx))
    self:render()
  end
end

--- Install visual image diff keymaps on `buffers` via host's keymap setter.
function Controller:bind_keymaps(buffers, set_map)
  local keys = format.image_config(self.config).keys or {}
  local opts = { nowait = true, noremap = true, silent = true }
  local function map(buf, lhs, rhs, desc)
    if lhs and lhs ~= "" then
      set_map("n", buf, lhs, rhs, keyhelp.opts(buf, "Visual Image Diff", desc, opts))
    end
  end

  local is_pr = self.host.pr_review ~= nil
  local toggle_hex = keys.toggle_hex ~= nil and keys.toggle_hex or "x"
  local toggle_svg = keys.toggle_svg ~= nil and keys.toggle_svg or "gI"

  -- Even when inactive (e.g. user pressed x to inspect Hex/XML), keep the
  -- toggle key active if this file is an image.
  if not self.active then
    if M.has_image_source(self.left_source, self.right_source) and kitty.enabled(self.host) then
      for _, buf in ipairs(buffers) do
        map(buf, toggle_svg, function() self:toggle_visual(true) end, "Switch to Visual Image Diff")
        if self.user_disabled then
          map(buf, toggle_hex, function() self:toggle_visual(true) end, "Return to Visual Image Diff")
        end
      end
    end
    return
  end

  for _, buf in ipairs(buffers) do
    map(buf, "1", function() self:set_mode("side-by-side") end, "Image mode: Side-by-Side")
    map(buf, "2", function() self:set_mode("swipe") end, "Image mode: Swipe Curtain")
    map(buf, "3", function() self:set_mode("onion") end, "Image mode: Onion Skin / Flicker")
    map(buf, "4", function() self:set_mode("diff") end, "Image mode: Perceptual Pixel Diff")
    map(buf, "5", function() self:set_mode("subtract") end, "Image mode: Difference |A - B|")
    map(buf, keys.next_mode or "m", function() self:cycle_mode(1) end, "Next image comparison mode")
    map(buf, keys.prev_mode or "M", function() self:cycle_mode(-1) end, "Previous image comparison mode")

    map(buf, "h", function() self:move_horizontal(-1, false) end, "Swipe/Onion/Pan/Loupe left")
    map(buf, "l", function() self:move_horizontal(1, false) end, "Swipe/Onion/Pan/Loupe right")
    map(buf, "<Left>", function() self:move_horizontal(-1, false) end, "Swipe/Onion/Pan/Loupe left")
    map(buf, "<Right>", function() self:move_horizontal(1, false) end, "Swipe/Onion/Pan/Loupe right")
    map(buf, "H", function() self:move_horizontal(-1, true) end, "Swipe/Onion/Pan/Loupe left (coarse)")
    map(buf, "L", function() self:move_horizontal(1, true) end, "Swipe/Onion/Pan/Loupe right (coarse)")
    map(buf, "j", function() self:move_vertical(1, false) end, "Swipe/Pan/Loupe down")
    map(buf, "k", function() self:move_vertical(-1, false) end, "Swipe/Pan/Loupe up")
    map(buf, "<Down>", function() self:move_vertical(1, false) end, "Swipe/Pan/Loupe down")
    map(buf, "<Up>", function() self:move_vertical(-1, false) end, "Swipe/Pan/Loupe up")

    map(buf, "c", function()
      self.split_pos = 0.5
      self.onion_alpha = 0.5
      self.flicker_side = 0
      self:render()
    end, "Reset Swipe/Onion slider to 50%")

    -- Preserve `v` for PR Review "Toggle Viewed" when inside :DiffBandit pr.
    map(buf, is_pr and "gv" or "v", function()
      if self.mode ~= "swipe" then
        self.mode = "swipe"
      end
      self.swipe_vertical = not self.swipe_vertical
      self:render()
    end, "Swipe mode: flip Vertical / Horizontal curtain")

    map(buf, keys.flicker or "b", function() self:toggle_flicker() end, "Flicker A <-> B (Blink Comparator)")
    map(buf, keys.auto_blink or "B", function() self:toggle_auto_blink() end, "Toggle Auto-Blink comparator")

    map(buf, "+", function()
      self.zoom_idx = math.min(#ZOOMS, self.zoom_idx + 1)
      self:render()
    end, "Zoom in (synchronized)")
    map(buf, "=", function()
      self.zoom_idx = math.min(#ZOOMS, self.zoom_idx + 1)
      self:render()
    end, "Zoom in (synchronized)")
    map(buf, "-", function()
      self.zoom_idx = math.max(1, self.zoom_idx - 1)
      if self.zoom_idx == 1 then
        self.pan_x, self.pan_y = 0.5, 0.5
      end
      self:render()
    end, "Zoom out (synchronized)")
    map(buf, "0", function()
      self.zoom_idx = 1
      self.pan_x, self.pan_y = 0.5, 0.5
      self:render()
    end, "Reset zoom to Fit")
    map(buf, "z1", function()
      self.zoom_idx = 2
      self:render()
    end, "Zoom to 100% (1:1 native pixels)")

    map(buf, "{", function() self:adjust_threshold(-0.02) end, "Decrease perceptual diff threshold")
    map(buf, "}", function() self:adjust_threshold(0.02) end, "Increase perceptual diff threshold")
    map(buf, "d", function()
      if self.mode ~= "diff" then
        self.mode = "diff"
      end
      self.diff_style = self.diff_style == "mask" and "heatmap" or "mask"
      self:render()
    end, "Pixel Diff: toggle Semantic Mask / Heatmap")
    map(buf, "A", function()
      self.ignore_antialiasing = not self.ignore_antialiasing
      self.active_region = 0
      self:recompute_diff()
      self:render()
    end, "Pixel Diff: toggle anti-aliasing suppression")
    map(buf, keys.gain or "G", function()
      if self.mode ~= "subtract" then
        self.mode = "subtract"
      end
      self.gain_idx = (self.gain_idx % #GAINS) + 1
      self:render()
    end, "Difference mode: cycle Gain boost (1x..16x)")
    map(buf, keys.boxes or "o", function()
      self.show_boxes = not self.show_boxes
      self:render()
    end, "Toggle diff region bounding boxes")
    map(buf, keys.backdrop or "K", function()
      self.backdrop_idx = (self.backdrop_idx % #BACKDROPS) + 1
      self:render()
    end, "Cycle transparency backdrop")
    map(buf, keys.anchor or "a", function()
      self.anchor_idx = (self.anchor_idx % #ANCHORS) + 1
      self.active_region = 0
      self:recompute_diff()
      self:render()
    end, "Cycle dimension-mismatch anchor")
    map(buf, keys.loupe or "i", function()
      self.show_loupe = not self.show_loupe
      self:render()
    end, "Toggle Pixel Inspector / Color Loupe")
    map(buf, toggle_hex, function() self:toggle_visual(false) end,
      self:is_svg() and "Toggle Visual SVG <-> XML text diff" or "Toggle Visual Image <-> Hex diff")
    map(buf, toggle_svg, function() self:toggle_visual(false) end,
      self:is_svg() and "Toggle Visual SVG <-> XML text diff" or "Toggle Visual Image <-> Hex diff")
    map(buf, "<LeftMouse>", function()
      self:handle_mouse_click()
    end, "Move Swipe curtain or Loupe to click position")

    if self.conflict_mode and self.conflict_on_pick then
      map(buf, ">>", function()
        self.conflict_picked = "local"
        self.conflict_on_pick("local")
        self:render()
      end, "Conflict: choose Local (ours) image")
      map(buf, "<<", function()
        self.conflict_picked = "remote"
        self.conflict_on_pick("remote")
        self:render()
      end, "Conflict: choose Remote (theirs) image")
    end
  end
end

function Controller:clear_panel_keymaps()
  local nav_buf = self._panel_nav_buf
  if nav_buf and vim.api.nvim_buf_is_valid(nav_buf) then
    for _, lhs in ipairs(self._panel_keymaps or {}) do
      pcall(vim.keymap.del, "n", lhs, { buffer = nav_buf })
    end
  end
  self._panel_nav_buf = nil
  self._panel_keymaps = {}
end

--- Install non-conflicting visual image preview keymaps on the Commit Panel's
--- file-list buffer (`panel.nav_buf`), so pressing 1-5, h/l, v, c, b, o, d, A,
--- G, {/}, +/-/0, i, x works immediately while stepping through images with j/k.
function Controller:sync_panel_keymaps(nav_buf)
  self:clear_panel_keymaps()
  if not (nav_buf and vim.api.nvim_buf_is_valid(nav_buf)) then
    return
  end
  local keys = format.image_config(self.config).keys or {}
  local opts = { nowait = true, noremap = true, silent = true, buffer = nav_buf }
  local bound = {}
  local function map(lhs, rhs, desc)
    if lhs and lhs ~= "" then
      vim.keymap.set("n", lhs, rhs, keyhelp.opts(nav_buf, "Visual Image Diff", desc, opts))
      bound[#bound + 1] = lhs
    end
  end

  local toggle_hex = keys.toggle_hex ~= nil and keys.toggle_hex or "x"
  local toggle_svg = keys.toggle_svg ~= nil and keys.toggle_svg or "gI"

  if not self.active then
    if M.has_image_source(self.left_source, self.right_source) and kitty.enabled(self.host) then
      map(toggle_svg, function() self:toggle_visual(true) end, "Switch to Visual Image Diff")
      if self.user_disabled then
        map(toggle_hex, function() self:toggle_visual(true) end, "Return to Visual Image Diff")
      end
    end
    self._panel_nav_buf = nav_buf
    self._panel_keymaps = bound
    return
  end

  map("1", function() self:set_mode("side-by-side") end, "Image mode: Side-by-Side")
  map("2", function() self:set_mode("swipe") end, "Image mode: Swipe Curtain")
  map("3", function() self:set_mode("onion") end, "Image mode: Onion Skin / Flicker")
  map("4", function() self:set_mode("diff") end, "Image mode: Perceptual Pixel Diff")
  map("5", function() self:set_mode("subtract") end, "Image mode: Difference |A - B|")
  map(keys.next_mode or "m", function() self:cycle_mode(1) end, "Next image comparison mode")
  map(keys.prev_mode or "M", function() self:cycle_mode(-1) end, "Previous image comparison mode")
  map("h", function() self:move_horizontal(-1, false) end, "Swipe/Onion/Pan left")
  map("l", function() self:move_horizontal(1, false) end, "Swipe/Onion/Pan right")
  map("<Left>", function() self:move_horizontal(-1, false) end, "Swipe/Onion/Pan left")
  map("<Right>", function() self:move_horizontal(1, false) end, "Swipe/Onion/Pan right")
  map("c", function()
    self.split_pos = 0.5
    self.onion_alpha = 0.5
    self.flicker_side = 0
    self:render()
  end, "Reset Swipe/Onion slider to 50%")
  map("v", function()
    if self.mode ~= "swipe" then
      self.mode = "swipe"
    end
    self.swipe_vertical = not self.swipe_vertical
    self:render()
  end, "Swipe mode: flip Vertical / Horizontal curtain")
  map(keys.flicker or "b", function() self:toggle_flicker() end, "Flicker A <-> B (Blink Comparator)")
  map("+", function()
    self.zoom_idx = math.min(#ZOOMS, self.zoom_idx + 1)
    self:render()
  end, "Zoom in (synchronized)")
  map("=", function()
    self.zoom_idx = math.min(#ZOOMS, self.zoom_idx + 1)
    self:render()
  end, "Zoom in (synchronized)")
  map("-", function()
    self.zoom_idx = math.max(1, self.zoom_idx - 1)
    if self.zoom_idx == 1 then
      self.pan_x, self.pan_y = 0.5, 0.5
    end
    self:render()
  end, "Zoom out (synchronized)")
  map("0", function()
    self.zoom_idx = 1
    self.pan_x, self.pan_y = 0.5, 0.5
    self:render()
  end, "Reset zoom to Fit")
  map("{", function() self:adjust_threshold(-0.02) end, "Decrease perceptual diff threshold")
  map("}", function() self:adjust_threshold(0.02) end, "Increase perceptual diff threshold")
  map("d", function()
    if self.mode ~= "diff" then
      self.mode = "diff"
    end
    self.diff_style = self.diff_style == "mask" and "heatmap" or "mask"
    self:render()
  end, "Pixel Diff: toggle Semantic Mask / Heatmap")
  map("A", function()
    self.ignore_antialiasing = not self.ignore_antialiasing
    self.active_region = 0
    self:recompute_diff()
    self:render()
  end, "Pixel Diff: toggle anti-aliasing suppression")
  map(keys.gain or "G", function()
    if self.mode ~= "subtract" then
      self.mode = "subtract"
    end
    self.gain_idx = (self.gain_idx % #GAINS) + 1
    self:render()
  end, "Difference mode: cycle Gain boost (1x..16x)")
  map(keys.boxes or "o", function()
    self.show_boxes = not self.show_boxes
    self:render()
  end, "Toggle diff region bounding boxes")
  map(keys.loupe or "i", function()
    self.show_loupe = not self.show_loupe
    self:render()
  end, "Toggle Pixel Inspector / Color Loupe")
  map(toggle_hex, function() self:toggle_visual(false) end,
    self:is_svg() and "Toggle Visual SVG <-> XML text diff" or "Toggle Visual Image <-> Hex diff")
  map(toggle_svg, function() self:toggle_visual(false) end,
    self:is_svg() and "Toggle Visual SVG <-> XML text diff" or "Toggle Visual Image <-> Hex diff")

  self._panel_nav_buf = nav_buf
  self._panel_keymaps = bound
end

function Controller:region_status()
  local regions = self.diff_result and self.diff_result.regions or {}
  if #regions == 0 then
    return "0/0"
  end
  if self.active_region < 1 or self.active_region > #regions then
    return "-/" .. tostring(#regions)
  end
  return tostring(self.active_region) .. "/" .. tostring(#regions)
end

M.MODES = MODES
M.BACKDROPS = BACKDROPS
M.ANCHORS = ANCHORS
M.GAINS = GAINS
M.ZOOMS = ZOOMS
M.normalize_mode = normalize_mode

return M
