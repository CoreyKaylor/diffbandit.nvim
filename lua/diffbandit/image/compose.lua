-- Viewport compositor for Visual Image Diffing (all 5 comparison modes).
--
-- Renders Side-by-Side, Swipe Curtain (vertical/horizontal), Onion Skin &
-- Blink Comparator, Perceptual Pixel Diff (Semantic Mask / Heatmap), and
-- Difference |A - B| with Gain Boost into a single viewport RGBA8 buffer
-- ready for Kitty Unicode-placeholder transmission.
--
-- Delegates to Rust FFI (`db_image_compose_rgba` / `db_image_compose_kitty`)
-- when ABI v3 native handles are present; otherwise runs in tight LuaJIT FFI
-- loops (with a pure-Lua fallback when FFI is unavailable).
local color = require("diffbandit.kitty.color")
local diff_mod = require("diffbandit.image.diff")
local native = require("diffbandit.native")

local M = {}

local ok_ffi, ffi = pcall(require, "ffi")
local floor, min, max, abs = math.floor, math.min, math.max, math.abs

local scratch_buf = nil
local scratch_cap = 0

local function alloc_buf(n)
  if ok_ffi then
    if not scratch_buf or scratch_cap < n then
      scratch_buf = ffi.new("uint8_t[?]", n)
      scratch_cap = n
    end
    return scratch_buf, true
  end
  local t = {}
  for i = 0, n - 1 do
    t[i] = 0
  end
  return t, false
end

local function buf_to_string(buf, is_ffi, n)
  if is_ffi then
    return ffi.string(buf, n)
  end
  local chunks = {}
  local i = 0
  while i < n do
    local stop = min(n - 1, i + 4095)
    local bytes = {}
    for k = i, stop do
      bytes[#bytes + 1] = string.char(buf[k] or 0)
    end
    chunks[#chunks + 1] = table.concat(bytes)
    i = stop + 1
  end
  return table.concat(chunks)
end

local function fit_rect(box_x, box_y, box_w, box_h, cw, ch, zoom, pan_x, pan_y)
  local pad = max(4, min(20, floor(min(box_w, box_h) * 0.04)))
  local aw = max(1, box_w - pad * 2)
  local ah = max(1, box_h - pad * 2)
  local fit_scale = min(aw / max(1, cw), ah / max(1, ch))
  if fit_scale > 2.0 then
    fit_scale = 2.0
  end
  local scale = (zoom and zoom > 0) and zoom or fit_scale
  local dw = max(1, floor(cw * scale + 0.5))
  local dh = max(1, floor(ch * scale + 0.5))
  local cx = box_x + box_w * 0.5 - ((pan_x or 0.5) - 0.5) * dw
  local cy = box_y + box_h * 0.5 - ((pan_y or 0.5) - 0.5) * dh
  return {
    x = floor(cx - dw * 0.5 + 0.5),
    y = floor(cy - dh * 0.5 + 0.5),
    w = dw,
    h = dh,
    scale = scale,
    box_x = box_x,
    box_y = box_y,
    box_w = box_w,
    box_h = box_h,
  }
end

--- Compute viewport placement rectangles (useful for mouse hit-testing).
function M.compute_rects(width_px, height_px, cw, ch, spec)
  spec = spec or {}
  local zoom = tonumber(spec.zoom) or 0
  local pan_x = tonumber(spec.pan_x) or 0.5
  local pan_y = tonumber(spec.pan_y) or 0.5
  local mode = spec.mode or "side-by-side"
  if mode == "side-by-side" or mode == "side" then
    local half = floor(width_px / 2)
    return {
      mode = "side-by-side",
      cw = cw,
      ch = ch,
      divider_x = half,
      left = fit_rect(0, 0, half - 1, height_px, cw, ch, zoom, pan_x, pan_y),
      right = fit_rect(half + 1, 0, width_px - half - 1, height_px, cw, ch, zoom, pan_x, pan_y),
    }
  end
  return {
    mode = mode,
    cw = cw,
    ch = ch,
    single = fit_rect(0, 0, width_px, height_px, cw, ch, zoom, pan_x, pan_y),
  }
end

local function backdrop_rgb(backdrop, px, py, theme_bg)
  if backdrop == "black" then
    return 0, 0, 0
  elseif backdrop == "white" then
    return 255, 255, 255
  elseif backdrop == "theme" then
    return theme_bg[1], theme_bg[2], theme_bg[3]
  elseif backdrop == "checker-light" then
    local even = (floor(px / 10) + floor(py / 10)) % 2 == 0
    if even then
      return 226, 232, 240
    end
    return 203, 213, 225
  end
  -- checker-dark
  local even = (floor(px / 10) + floor(py / 10)) % 2 == 0
  if even then
    return 36, 38, 54
  end
  return 46, 48, 68
end

local function blend_over(r, g, b, a, br, bg, bb)
  if a >= 255 then
    return r, g, b
  elseif a <= 0 then
    return br, bg, bb
  end
  local k = a / 255
  local inv = 1 - k
  return floor(r * k + br * inv + 0.5), floor(g * k + bg * inv + 0.5), floor(b * k + bb * inv + 0.5)
end

local function sample_img_bilinear(img, fx, fy, cw, ch, anchor, nearest)
  if not img then
    return 0, 0, 0, 0, false
  end
  local iw, ih = img.width, img.height
  local sx, sy = fx, fy
  if anchor == "center" then
    sx = fx - floor((cw - iw) / 2)
    sy = fy - floor((ch - ih) / 2)
  elseif anchor == "scale" then
    sx = (fx / cw) * iw
    sy = (fy / ch) * ih
  end
  if sx < 0 or sy < 0 or sx >= iw or sy >= ih then
    return 0, 0, 0, 0, false
  end
  if nearest then
    local ix = min(iw - 1, max(0, floor(sx)))
    local iy = min(ih - 1, max(0, floor(sy)))
    if img.data then
      local o = (iy * iw + ix) * 4
      local d = img.data
      return d[o], d[o + 1], d[o + 2], d[o + 3], true
    end
    local r, g, b, a = img:pixel_at(ix, iy)
    return r, g, b, a, true
  end
  local x0 = max(0, min(iw - 1, floor(sx)))
  local y0 = max(0, min(ih - 1, floor(sy)))
  local x1 = min(iw - 1, x0 + 1)
  local y1 = min(ih - 1, y0 + 1)
  local wx = sx - x0
  local wy = sy - y0
  if wx < 0 then wx = 0 elseif wx > 1 then wx = 1 end
  if wy < 0 then wy = 0 elseif wy > 1 then wy = 1 end
  local iwx, iwy = 1 - wx, 1 - wy
  local w00, w10, w01, w11 = iwx * iwy, wx * iwy, iwx * wy, wx * wy
  if img.data then
    local d = img.data
    local o00 = (y0 * iw + x0) * 4
    local o10 = (y0 * iw + x1) * 4
    local o01 = (y1 * iw + x0) * 4
    local o11 = (y1 * iw + x1) * 4
    return floor(d[o00] * w00 + d[o10] * w10 + d[o01] * w01 + d[o11] * w11 + 0.5),
      floor(d[o00 + 1] * w00 + d[o10 + 1] * w10 + d[o01 + 1] * w01 + d[o11 + 1] * w11 + 0.5),
      floor(d[o00 + 2] * w00 + d[o10 + 2] * w10 + d[o01 + 2] * w01 + d[o11 + 2] * w11 + 0.5),
      floor(d[o00 + 3] * w00 + d[o10 + 3] * w10 + d[o01 + 3] * w01 + d[o11 + 3] * w11 + 0.5),
      true
  end
  local r00, g00, b00, a00 = img:pixel_at(x0, y0)
  local r10, g10, b10, a10 = img:pixel_at(x1, y0)
  local r01, g01, b01, a01 = img:pixel_at(x0, y1)
  local r11, g11, b11, a11 = img:pixel_at(x1, y1)
  return floor(r00 * w00 + r10 * w10 + r01 * w01 + r11 * w11 + 0.5),
    floor(g00 * w00 + g10 * w10 + g01 * w01 + g11 * w11 + 0.5),
    floor(b00 * w00 + b10 * w10 + b01 * w01 + b11 * w11 + 0.5),
    floor(a00 * w00 + a10 * w10 + a01 * w01 + a11 * w11 + 0.5),
    true
end

local function set_px(buf, width, height, x, y, r, g, b, a)
  if x < 0 or y < 0 or x >= width or y >= height then
    return
  end
  local o = (y * width + x) * 4
  buf[o] = r
  buf[o + 1] = g
  buf[o + 2] = b
  buf[o + 3] = a or 255
end

local function fill_rect(buf, width, height, x0, y0, w, h, r, g, b, a)
  local xs = max(0, x0)
  local ys = max(0, y0)
  local xe = min(width - 1, x0 + w - 1)
  local ye = min(height - 1, y0 + h - 1)
  a = a or 255
  for y = ys, ye do
    local ro = y * width
    for x = xs, xe do
      local o = (ro + x) * 4
      buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = r, g, b, a
    end
  end
end

local function stroke_rect(buf, width, height, x0, y0, w, h, thickness, rgb, dashed, clip)
  if w < 1 or h < 1 then
    return
  end
  local cx0 = clip and clip.box_x or 0
  local cy0 = clip and clip.box_y or 0
  local cx1 = clip and (clip.box_x + clip.box_w - 1) or (width - 1)
  local cy1 = clip and (clip.box_y + clip.box_h - 1) or (height - 1)
  local r, g, b = rgb[1], rgb[2], rgb[3]
  local t = max(1, thickness or 1)
  local x1, y1 = x0 + w - 1, y0 + h - 1

  for k = 0, t - 1 do
    -- Top & bottom edges
    local yt, yb = y0 + k, y1 - k
    for x = max(cx0, x0), min(cx1, x1) do
      if not dashed or (floor(x / 5) % 2 == 0) then
        if yt >= cy0 and yt <= cy1 then set_px(buf, width, height, x, yt, r, g, b, 255) end
        if yb >= cy0 and yb <= cy1 then set_px(buf, width, height, x, yb, r, g, b, 255) end
      end
    end
    -- Left & right edges
    local xl, xr = x0 + k, x1 - k
    for y = max(cy0, y0), min(cy1, y1) do
      if not dashed or (floor(y / 5) % 2 == 0) then
        if xl >= cx0 and xl <= cx1 then set_px(buf, width, height, xl, y, r, g, b, 255) end
        if xr >= cx0 and xr <= cx1 then set_px(buf, width, height, xr, y, r, g, b, 255) end
      end
    end
  end
end

local function draw_boxes(buf, width, height, diff, rect, spec, pal)
  if not (spec.show_boxes and diff and #(diff.regions or {}) > 0) then
    return
  end
  local active = spec.active_region
  for idx, rg in ipairs(diff.regions) do
    local is_act = active == idx
    local bx = floor(rect.x + rg.x * rect.scale) - 2
    local by = floor(rect.y + rg.y * rect.scale) - 2
    local bw = max(4, floor(rg.w * rect.scale + 0.5) + 4)
    local bh = max(4, floor(rg.h * rect.scale + 0.5) + 4)
    stroke_rect(
      buf, width, height, bx, by, bw, bh,
      is_act and 3 or 1,
      is_act and pal.active_box_color or pal.inactive_box_color,
      not is_act,
      rect
    )
  end
end

local function draw_loupe(buf, width, height, rect, spec, pal)
  if not spec.show_loupe then
    return
  end
  local lx = floor(rect.x + ((spec.loupe_x or 0) + 0.5) * rect.scale)
  local ly = floor(rect.y + ((spec.loupe_y or 0) + 0.5) * rect.scale)
  local cx0 = max(rect.box_x, rect.x)
  local cy0 = max(rect.box_y, rect.y)
  local cx1 = min(rect.box_x + rect.box_w - 1, rect.x + rect.w - 1)
  local cy1 = min(rect.box_y + rect.box_h - 1, rect.y + rect.h - 1)
  if lx < cx0 or lx > cx1 or ly < cy0 or ly > cy1 then
    return
  end
  local c = pal.loupe_color
  for x = cx0, cx1 do
    if abs(x - lx) > 6 then
      set_px(buf, width, height, x, ly, c[1], c[2], c[3], 255)
    end
  end
  for y = cy0, cy1 do
    if abs(y - ly) > 6 then
      set_px(buf, width, height, lx, y, c[1], c[2], c[3], 255)
    end
  end
  stroke_rect(buf, width, height, lx - 6, ly - 6, 13, 13, 2, c, false, rect)
end

-- Fast sRGB -> Display P3 LUT conversion for the entire RGBA viewport buffer
local srgb_lin_lut = nil
local function convert_buf_to_p3(buf, n)
  if not srgb_lin_lut then
    srgb_lin_lut = {}
    for v = 0, 255 do
      local u = v / 255
      srgb_lin_lut[v] = u <= 0.04045 and (u / 12.92) or (((u + 0.055) / 1.055) ^ 2.4)
    end
  end
  local lut = srgb_lin_lut
  local function encode(v)
    if v <= 0 then return 0 end
    if v >= 1 then return 255 end
    if v <= 0.0031308 then
      return floor(v * 12.92 * 255 + 0.5)
    end
    return floor((1.055 * (v ^ (1 / 2.4)) - 0.055) * 255 + 0.5)
  end
  for o = 0, n - 4, 4 do
    local lr, lg, lb = lut[buf[o]], lut[buf[o + 1]], lut[buf[o + 2]]
    buf[o] = encode(0.8224621 * lr + 0.1775380 * lg)
    buf[o + 1] = encode(0.0331941 * lr + 0.9668058 * lg)
    buf[o + 2] = encode(0.0170827 * lr + 0.0723974 * lg + 0.9105199 * lb)
  end
end

local function normalize_palette(pal)
  pal = pal or {}
  return {
    theme_bg = pal.theme_bg or { 30, 30, 46 },
    divider_color = pal.divider_color or { 69, 71, 90 },
    curtain_color = pal.curtain_color or { 249, 226, 175 },
    add_color = pal.add_color or { 166, 227, 161 },
    delete_color = pal.delete_color or { 137, 180, 250 },
    change_color = pal.change_color or { 244, 63, 148 },
    active_box_color = pal.active_box_color or { 249, 226, 175 },
    inactive_box_color = pal.inactive_box_color or { 243, 139, 168 },
    loupe_color = pal.loupe_color or { 249, 226, 175 },
  }
end

local function heatmap_rgb(t)
  t = min(1, max(0, t * 2.2))
  if t < 0.5 then
    local u = t * 2
    return floor(56 + u * 193 + 0.5), floor(189 + u * 37 + 0.5), floor(248 - u * 148 + 0.5)
  end
  local u = (t - 0.5) * 2
  return floor(249 - u * 6 + 0.5), floor(226 - u * 162 + 0.5), floor(100 + u * 12 + 0.5)
end

local function paint_side_pane(buf, width, height, img, rect, cw, ch, anchor, backdrop, theme_bg, pal)
  local x0 = max(rect.box_x, rect.x)
  local y0 = max(rect.box_y, rect.y)
  local x1 = min(rect.box_x + rect.box_w - 1, rect.x + rect.w - 1)
  local y1 = min(rect.box_y + rect.box_h - 1, rect.y + rect.h - 1)
  local inv_scale = 1 / rect.scale
  local nearest = rect.scale >= 2.0

  for py = y0, y1 do
    local fy = (py - rect.y + 0.5) * inv_scale - 0.5
    local ro = py * width
    for px = x0, x1 do
      local br, bg, bb = backdrop_rgb(backdrop, px - rect.x, py - rect.y, theme_bg)
      local o = (ro + px) * 4
      if not img then
        -- Absent side card: subtle diagonal hatch over dark card
        if ((px - rect.x + py - rect.y) % 12) < 2 then
          buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = 56, 58, 78, 255
        else
          buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = 24, 24, 37, 255
        end
      else
        local fx = (px - rect.x + 0.5) * inv_scale - 0.5
        local r, g, b, a, ok = sample_img_bilinear(img, fx, fy, cw, ch, anchor, nearest)
        if not ok then
          -- Dimension mismatch out-of-bounds subtle red hatch
          if ((px - rect.x + py - rect.y) % 10) < 2 then
            buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = 92, 46, 66, 255
          else
            buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = br, bg, bb, 255
          end
        else
          local cr, cg, cb = blend_over(r, g, b, a, br, bg, bb)
          buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = cr, cg, cb, 255
        end
      end
    end
  end
  stroke_rect(buf, width, height, rect.x, rect.y, rect.w, rect.h, 1, pal.divider_color, false, rect)
end

--- Render viewport RGBA8 bytes for all 5 modes.
--- Returns bytes (string), width_px, height_px, rects.
function M.render_rgba(left, right, diff, spec)
  spec = spec or {}
  local cols = max(1, tonumber(spec.cols) or 1)
  local rows = max(1, tonumber(spec.rows) or 1)
  local cell_w = max(1, tonumber(spec.cell_w) or 10)
  local cell_h = max(1, tonumber(spec.cell_h) or 20)
  local width = cols * cell_w
  local height = rows * cell_h

  local lw, lh = left and left.width or 0, left and left.height or 0
  local rw, rh = right and right.width or 0, right and right.height or 0
  local cw = (diff and diff.canvas_w) or max(1, lw, rw)
  local ch = (diff and diff.canvas_h) or max(1, lh, rh)
  local rects = M.compute_rects(width, height, cw, ch, spec)

  -- Fast native Rust path when native handles are available.
  local api = native.get()
  if api and api.image_compose_rgba
      and (not left or left._native_ptr)
      and (not right or right._native_ptr)
      and (not diff or diff._native_ptr) then
    local bytes, w, h = api.image_compose_rgba(left, right, diff, spec)
    if w > 0 and h > 0 and #bytes > 0 then
      return bytes, w, h, rects
    end
  end

  local pal = normalize_palette(spec.palette)
  local tbg = pal.theme_bg
  local nbytes = width * height * 4
  local buf, is_ffi = alloc_buf(nbytes)

  -- Fill viewport background with theme_bg
  for o = 0, nbytes - 4, 4 do
    buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = tbg[1], tbg[2], tbg[3], 255
  end

  local mode = spec.mode or "side-by-side"
  local anchor = spec.anchor or "top-left"
  local backdrop = spec.backdrop or "checker-dark"

  if mode == "side-by-side" or mode == "side" then
    paint_side_pane(buf, width, height, left, rects.left, cw, ch, anchor, backdrop, tbg, pal)
    paint_side_pane(buf, width, height, right, rects.right, cw, ch, anchor, backdrop, tbg, pal)
    fill_rect(buf, width, height, rects.divider_x - 1, 0, 2, height,
      pal.divider_color[1], pal.divider_color[2], pal.divider_color[3], 255)
    if left then
      draw_boxes(buf, width, height, diff, rects.left, spec, pal)
      draw_loupe(buf, width, height, rects.left, spec, pal)
    end
    if right then
      draw_boxes(buf, width, height, diff, rects.right, spec, pal)
      draw_loupe(buf, width, height, rects.right, spec, pal)
    end
  else
    local rect = rects.single
    local x0 = max(0, rect.x)
    local y0 = max(0, rect.y)
    local x1 = min(width - 1, rect.x + rect.w - 1)
    local y1 = min(height - 1, rect.y + rect.h - 1)
    local inv_scale = 1 / rect.scale
    local nearest = rect.scale >= 2.0

    local split_pos = min(1, max(0, tonumber(spec.split_pos) or 0.5))
    local swipe_vert = spec.swipe_vertical == true
    local split_x = floor(rect.x + rect.w * split_pos + 0.5)
    local split_y = floor(rect.y + rect.h * split_pos + 0.5)
    local onion_alpha = min(1, max(0, tonumber(spec.onion_alpha) or 0.5))
    local flicker = tonumber(spec.flicker_side) or 0
    local diff_style = spec.diff_style or "mask"
    local gain = max(1, tonumber(spec.subtract_gain) or 4)
    local mask = diff and diff.mask or nil
    local dmap = diff and diff.delta_map or nil
    local add_c, del_c, chg_c = pal.add_color, pal.delete_color, pal.change_color

    for py = y0, y1 do
      local fy = (py - rect.y + 0.5) * inv_scale - 0.5
      local iy = max(0, min(ch - 1, floor(fy)))
      local ro = py * width
      local iro = iy * cw
      for px = x0, x1 do
        local fx = (px - rect.x + 0.5) * inv_scale - 0.5
        local ix = max(0, min(cw - 1, floor(fx)))
        local br, bg, bb = backdrop_rgb(backdrop, px - rect.x, py - rect.y, tbg)
        local o = (ro + px) * 4

        if mode == "swipe" then
          local use_left = swipe_vert and (py < split_y) or (not swipe_vert and px < split_x)
          local src = use_left and left or right
          if not src then
            if ((px - rect.x + py - rect.y) % 12) < 2 then
              buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = 56, 58, 78, 255
            else
              buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = 24, 24, 37, 255
            end
          else
            local r, g, b, a, ok = sample_img_bilinear(src, fx, fy, cw, ch, anchor, nearest)
            if not ok then
              if ((px - rect.x + py - rect.y) % 10) < 2 then
                buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = 92, 46, 66, 255
              else
                buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = br, bg, bb, 255
              end
            else
              local cr, cg, cb = blend_over(r, g, b, a, br, bg, bb)
              buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = cr, cg, cb, 255
            end
          end
        elseif mode == "onion" then
          if flicker == 1 then
            local r, g, b, a, ok = sample_img_bilinear(left, fx, fy, cw, ch, anchor, nearest)
            if ok then
              local cr, cg, cb = blend_over(r, g, b, a, br, bg, bb)
              buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = cr, cg, cb, 255
            else
              buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = br, bg, bb, 255
            end
          elseif flicker == 2 then
            local r, g, b, a, ok = sample_img_bilinear(right, fx, fy, cw, ch, anchor, nearest)
            if ok then
              local cr, cg, cb = blend_over(r, g, b, a, br, bg, bb)
              buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = cr, cg, cb, 255
            else
              buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = br, bg, bb, 255
            end
          else
            local r1, g1, b1, a1, ok1 = sample_img_bilinear(left, fx, fy, cw, ch, anchor, nearest)
            local r2, g2, b2, a2, ok2 = sample_img_bilinear(right, fx, fy, cw, ch, anchor, nearest)
            local lr, lg, lb = br, bg, bb
            if ok1 then
              lr, lg, lb = blend_over(r1, g1, b1, a1, br, bg, bb)
            end
            local rr, rg, rb = br, bg, bb
            if ok2 then
              rr, rg, rb = blend_over(r2, g2, b2, a2, br, bg, bb)
            end
            local inv = 1 - onion_alpha
            buf[o] = floor(lr * inv + rr * onion_alpha + 0.5)
            buf[o + 1] = floor(lg * inv + rg * onion_alpha + 0.5)
            buf[o + 2] = floor(lb * inv + rb * onion_alpha + 0.5)
            buf[o + 3] = 255
          end
        elseif mode == "diff" then
          local p = iro + ix
          local m = mask and mask[p] or 0
          if m == 0 or m == 4 then
            local r1, g1, b1, a1, ok1 = sample_img_bilinear(left or right, fx, fy, cw, ch, anchor, nearest)
            if ok1 then
              local lum = floor((0.299 * r1 + 0.587 * g1 + 0.114 * b1) * 0.38 + 0.5)
              local cr, cg, cb = blend_over(lum, lum, lum, floor(a1 * 0.72), br, bg, bb)
              buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = cr, cg, cb, 255
            else
              buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = br, bg, bb, 255
            end
          elseif diff_style == "heatmap" then
            local hr, hg, hb = heatmap_rgb(dmap and dmap[p] or 0.5)
            buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = hr, hg, hb, 255
          elseif m == 2 then
            buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = add_c[1], add_c[2], add_c[3], 255
          elseif m == 3 then
            buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = del_c[1], del_c[2], del_c[3], 255
          else
            buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = chg_c[1], chg_c[2], chg_c[3], 255
          end
        elseif mode == "subtract" then
          local r1, g1, b1, a1, ok1 = sample_img_bilinear(left, fx, fy, cw, ch, anchor, nearest)
          local r2, g2, b2, a2, ok2 = sample_img_bilinear(right, fx, fy, cw, ch, anchor, nearest)
          if not ok1 and not ok2 then
            buf[o], buf[o + 1], buf[o + 2], buf[o + 3] = br, bg, bb, 255
          else
            local dr = min(255, floor(abs(r1 - r2) * gain + 0.5))
            local dg = min(255, floor(abs(g1 - g2) * gain + 0.5))
            local db = min(255, floor(abs(b1 - b2) * gain + 0.5))
            local da = min(255, floor(abs(a1 - a2) * gain + 0.5))
            buf[o] = max(dr, floor(da * 0.6))
            buf[o + 1] = dg
            buf[o + 2] = max(db, da)
            buf[o + 3] = 255
          end
        end
      end
    end

    -- Swipe curtain divider bar & pill handle
    if mode == "swipe" then
      local cc = pal.curtain_color
      if swipe_vert then
        fill_rect(buf, width, height, x0, split_y - 1, x1 - x0 + 1, 2, cc[1], cc[2], cc[3], 255)
        local hx = floor((x0 + x1) / 2)
        fill_rect(buf, width, height, hx - 12, split_y - 6, 25, 13, cc[1], cc[2], cc[3], 255)
      else
        fill_rect(buf, width, height, split_x - 1, y0, 2, y1 - y0 + 1, cc[1], cc[2], cc[3], 255)
        local hy = floor((y0 + y1) / 2)
        fill_rect(buf, width, height, split_x - 6, hy - 12, 13, 25, cc[1], cc[2], cc[3], 255)
      end
    end

    draw_boxes(buf, width, height, diff, rect, spec, pal)
    draw_loupe(buf, width, height, rect, spec, pal)
    stroke_rect(buf, width, height, rect.x, rect.y, rect.w, rect.h, 1, pal.divider_color, false, rect)
  end

  if spec.display_p3 then
    convert_buf_to_p3(buf, nbytes)
  end

  return buf_to_string(buf, is_ffi, nbytes), width, height, rects
end

--- Fused native Kitty wire path when Rust ABI v3 handles are active; returns
--- nil when callers should fall back to `render_rgba` + `protocol.transmit`.
function M.render_kitty_native(left, right, diff, spec, image_id, compress, tmux_wrap)
  local api = native.get()
  if not (api and api.image_compose_kitty) then
    return nil
  end
  if (left and not left._native_ptr) or (right and not right._native_ptr) or (diff and not diff._native_ptr) then
    return nil
  end
  local wire, w, h = api.image_compose_kitty(left, right, diff, spec, image_id, compress, tmux_wrap)
  if w > 0 and h > 0 and #wire > 0 then
    return wire, w, h
  end
  return nil
end

M.sample_aligned = diff_mod.sample_aligned
M.srgb_to_display_p3 = color.srgb_to_display_p3

return M
