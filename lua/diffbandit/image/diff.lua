-- Pixel-level image comparison, YIQ perceptual diffing (pixelmatch-style),
-- anti-aliasing detection, PSNR/MAE telemetry, and connected-component
-- "Image Hunk" bounding-box clustering.
--
-- Automatically delegates to native Rust FFI (`db_image_analyze_diff`) when
-- ABI v3 native image handles are present; otherwise runs in LuaJIT FFI
-- (with a pure-Lua fallback when FFI is absent).
local native = require("diffbandit.native")

local M = {}

local ok_ffi, ffi = pcall(require, "ffi")
local floor, ceil, min, max, abs, sqrt, log10 =
  math.floor, math.ceil, math.min, math.max, math.abs, math.sqrt, math.log10

if not log10 then
  local ln10 = math.log(10)
  log10 = function(x)
    return math.log(x) / ln10
  end
end

--- Sample an RgbaImage at union-canvas coordinate (x, y) under `anchor`.
--- Returns r, g, b, a, in_bounds.
function M.sample_aligned(img, x, y, cw, ch, anchor)
  if not img then
    return 0, 0, 0, 0, false
  end
  local iw, ih = img.width, img.height
  local sx, sy = x, y
  if anchor == "center" then
    sx = x - floor((cw - iw) / 2)
    sy = y - floor((ch - ih) / 2)
  elseif anchor == "scale" then
    sx = floor((x * iw) / cw)
    sy = floor((y * ih) / ch)
  end
  if sx < 0 or sy < 0 or sx >= iw or sy >= ih then
    return 0, 0, 0, 0, false
  end
  if img.data then
    local o = (sy * iw + sx) * 4
    local d = img.data
    return d[o], d[o + 1], d[o + 2], d[o + 3], true
  end
  local r, g, b, a = img:pixel_at(sx, sy)
  return r, g, b, a, true
end

--- Perceptual color delta in YIQ space (0.0 .. 1.0), blending alpha over mid-gray.
--- Matches pixelmatch's NTSC YIQ squared distance normalized by 35215.
function M.yiq_delta_sq(r1, g1, b1, a1, r2, g2, b2, a2)
  if r1 == r2 and g1 == g2 and b1 == b2 and a1 == a2 then
    return 0
  end
  if a1 < 255 then
    local k = a1 / 255
    local inv = 128 * (1 - k)
    r1, g1, b1 = r1 * k + inv, g1 * k + inv, b1 * k + inv
  end
  if a2 < 255 then
    local k = a2 / 255
    local inv = 128 * (1 - k)
    r2, g2, b2 = r2 * k + inv, g2 * k + inv, b2 * k + inv
  end
  local dr = r1 - r2
  local dg = g1 - g2
  local db = b1 - b2
  local y = dr * 0.29889531 + dg * 0.58662247 + db * 0.11448223
  local i = dr * 0.59597799 - dg * 0.27417610 - db * 0.32180189
  local q = dr * 0.21147017 - dg * 0.52261711 + db * 0.31114694
  local d = (0.5053 * y * y + 0.299 * i * i + 0.1957 * q * q) / 35215
  if d > 1 then
    return 1
  end
  return d
end

local function luma_at(img, x, y, cw, ch, anchor)
  local r, g, b, a, ok = M.sample_aligned(img, x, y, cw, ch, anchor)
  if not ok then
    return nil
  end
  if a < 255 then
    local k = a / 255
    local inv = 128 * (1 - k)
    r, g, b = r * k + inv, g * k + inv, b * k + inv
  end
  return r * 0.29889531 + g * 0.58662247 + b * 0.11448223
end

local function has_many_siblings(img, x, y, cw, ch, anchor)
  local r0, g0, b0, a0, ok0 = M.sample_aligned(img, x, y, cw, ch, anchor)
  if not ok0 then
    return false
  end
  local x0, x1 = max(0, x - 1), min(cw - 1, x + 1)
  local y0, y1 = max(0, y - 1), min(ch - 1, y + 1)
  local zeroes = (x == x0 or x == x1 or y == y0 or y == y1) and 1 or 0
  for ny = y0, y1 do
    for nx = x0, x1 do
      if nx ~= x or ny ~= y then
        local r, g, b, a = M.sample_aligned(img, nx, ny, cw, ch, anchor)
        if r == r0 and g == g0 and b == b0 and a == a0 then
          zeroes = zeroes + 1
          if zeroes > 2 then
            return true
          end
        end
      end
    end
  end
  return false
end

-- Anti-aliasing edge heuristic (Vysniauskas 2009 / pixelmatch): true when the
-- pixel sits on a steep luminance gradient with >= 1 flat extreme neighbor.
local function is_antialiased(img1, img2, x, y, cw, ch, anchor)
  local y_center = luma_at(img1, x, y, cw, ch, anchor)
  if not y_center then
    return false
  end
  local x0, x1 = max(0, x - 1), min(cw - 1, x + 1)
  local y0, y1 = max(0, y - 1), min(ch - 1, y + 1)
  local zeroes = (x == x0 or x == x1 or y == y0 or y == y1) and 1 or 0
  local min_d, max_d = 0, 0
  local min_x, min_y, max_x, max_y = x, y, x, y

  for ny = y0, y1 do
    for nx = x0, x1 do
      if nx ~= x or ny ~= y then
        local yn = luma_at(img1, nx, ny, cw, ch, anchor)
        if yn then
          local delta = yn - y_center
          if delta == 0 then
            zeroes = zeroes + 1
            if zeroes > 2 then
              return false
            end
          elseif delta < min_d then
            min_d = delta
            min_x, min_y = nx, ny
          elseif delta > max_d then
            max_d = delta
            max_x, max_y = nx, ny
          end
        end
      end
    end
  end
  if min_d == 0 or max_d == 0 then
    return false
  end
  return (has_many_siblings(img1, min_x, min_y, cw, ch, anchor) and has_many_siblings(img2, min_x, min_y, cw, ch, anchor))
    or (has_many_siblings(img1, max_x, max_y, cw, ch, anchor) and has_many_siblings(img2, max_x, max_y, cw, ch, anchor))
end

local function new_u8(n)
  if ok_ffi then
    return ffi.new("uint8_t[?]", n)
  end
  local t = {}
  for i = 0, n - 1 do
    t[i] = 0
  end
  return t
end

local function new_f32(n)
  if ok_ffi then
    return ffi.new("float[?]", n)
  end
  local t = {}
  for i = 0, n - 1 do
    t[i] = 0
  end
  return t
end

--- Analyze pixel differences between `left` and `right` (either may be nil).
--- spec: { threshold = 0.05, ignore_antialiasing = true, anchor = "top-left",
---         cluster_radius_px = 12, max_regions = 64 }
function M.analyze(left, right, spec)
  spec = spec or {}
  local api = native.get()
  if api and api.image_analyze_diff
      and (not left or left._native_ptr)
      and (not right or right._native_ptr) then
    local res = api.image_analyze_diff(left, right, spec)
    if res then
      return res
    end
  end

  local anchor = spec.anchor or "top-left"
  local threshold = tonumber(spec.threshold)
  if threshold == nil then
    threshold = 0.05
  end
  local thresh_sq = threshold * threshold
  local ignore_aa = spec.ignore_antialiasing ~= false
  local cell = max(4, tonumber(spec.cluster_radius_px) or 12)
  local max_regions = max(1, tonumber(spec.max_regions) or 64)

  local lw, lh = left and left.width or 0, left and left.height or 0
  local rw, rh = right and right.width or 0, right and right.height or 0
  local cw = max(1, lw, rw)
  local ch = max(1, lh, rh)
  local total = cw * ch

  local mask = new_u8(total)
  local delta_map = new_f32(total)

  local changed = 0
  local abs_sum = 0.0
  local sq_sum = 0.0
  local sample = M.sample_aligned
  local yiq_sq = M.yiq_delta_sq

  for y = 0, ch - 1 do
    local row_off = y * cw
    for x = 0, cw - 1 do
      local p = row_off + x
      local r1, g1, b1, a1, in_l = sample(left, x, y, cw, ch, anchor)
      local r2, g2, b2, a2, in_r = sample(right, x, y, cw, ch, anchor)
      if not in_l and not in_r then
        mask[p] = 0
      elseif not in_l and in_r then
        mask[p] = 2
        delta_map[p] = 0.75
        changed = changed + 1
      elseif in_l and not in_r then
        mask[p] = 3
        delta_map[p] = 0.75
        changed = changed + 1
      else
        local dr = abs(r1 - r2)
        local dg = abs(g1 - g2)
        local db = abs(b1 - b2)
        local da = abs(a1 - a2)
        if dr ~= 0 or dg ~= 0 or db ~= 0 or da ~= 0 then
          abs_sum = abs_sum + (dr + dg + db) / 3
          sq_sum = sq_sum + (dr * dr + dg * dg + db * db) / 3
          local dsq = yiq_sq(r1, g1, b1, a1, r2, g2, b2, a2)
          local dnorm = sqrt(dsq)
          delta_map[p] = dnorm
          if dsq > thresh_sq or (da / 255) > threshold then
            if ignore_aa and left and right
                and (is_antialiased(left, right, x, y, cw, ch, anchor)
                  or is_antialiased(right, left, x, y, cw, ch, anchor)) then
              mask[p] = 4
            else
              mask[p] = 1
              changed = changed + 1
            end
          end
        end
      end
    end
  end

  -- Coarse-grid 8-connected component clustering into Image Hunks
  local gw = ceil(cw / cell)
  local gh = ceil(ch / cell)
  local grid = new_u8(gw * gh)
  for y = 0, ch - 1 do
    local gy_off = floor(y / cell) * gw
    local row_off = y * cw
    for x = 0, cw - 1 do
      local m = mask[row_off + x]
      if m == 1 or m == 2 or m == 3 then
        grid[gy_off + floor(x / cell)] = 1
      end
    end
  end

  local vis = new_u8(gw * gh)
  local regions = {}
  local qx, qy = {}, {}
  for gy = 0, gh - 1 do
    for gx = 0, gw - 1 do
      local gi = gy * gw + gx
      if grid[gi] == 1 and vis[gi] == 0 then
        vis[gi] = 1
        local head, tail = 1, 1
        qx[1], qy[1] = gx, gy
        local min_x, min_y = cw, ch
        local max_x, max_y = 0, 0
        local count = 0
        local max_d = 0.0
        while head <= tail do
          local cx, cy = qx[head], qy[head]
          head = head + 1
          local x0 = cx * cell
          local y0 = cy * cell
          local x1 = min(cw - 1, x0 + cell - 1)
          local y1 = min(ch - 1, y0 + cell - 1)
          for py = y0, y1 do
            local ro = py * cw
            for px = x0, x1 do
              local m = mask[ro + px]
              if m == 1 or m == 2 or m == 3 then
                if px < min_x then min_x = px end
                if py < min_y then min_y = py end
                if px > max_x then max_x = px end
                if py > max_y then max_y = py end
                count = count + 1
                local d = delta_map[ro + px]
                if d > max_d then max_d = d end
              end
            end
          end
          for dy = -1, 1 do
            local ny = cy + dy
            if ny >= 0 and ny < gh then
              local nyo = ny * gw
              for dx = -1, 1 do
                local nx = cx + dx
                if nx >= 0 and nx < gw then
                  local ni = nyo + nx
                  if grid[ni] == 1 and vis[ni] == 0 then
                    vis[ni] = 1
                    tail = tail + 1
                    qx[tail], qy[tail] = nx, ny
                  end
                end
              end
            end
          end
        end
        if count >= 1 then
          regions[#regions + 1] = {
            x = min_x,
            y = min_y,
            w = max_x - min_x + 1,
            h = max_y - min_y + 1,
            changed_pixels = count,
            max_delta = max_d,
          }
        end
      end
    end
  end

  table.sort(regions, function(a, b)
    if a.y ~= b.y then
      return a.y < b.y
    end
    return a.x < b.x
  end)
  if #regions > max_regions then
    -- Keep largest changed regions when capped, then re-sort spatially.
    table.sort(regions, function(a, b)
      return a.changed_pixels > b.changed_pixels
    end)
    local kept = {}
    for i = 1, max_regions do
      kept[i] = regions[i]
    end
    table.sort(kept, function(a, b)
      if a.y ~= b.y then
        return a.y < b.y
      end
      return a.x < b.x
    end)
    regions = kept
  end

  local mse = sq_sum / max(1, total)
  local psnr = mse == 0 and math.huge or (10 * log10((255 * 255) / mse))
  local result = {
    changed_pixels = changed,
    total_pixels = total,
    changed_ratio = changed / max(1, total),
    mae = abs_sum / max(1, total),
    psnr = psnr,
    canvas_w = cw,
    canvas_h = ch,
    size_mismatch = (left ~= nil and right ~= nil) and (lw ~= rw or lh ~= rh) or false,
    identical = changed == 0,
    regions = regions,
    mask = mask,
    delta_map = delta_map,
  }
  function result:free()
    self.mask = nil
    self.delta_map = nil
  end
  return result
end

return M
