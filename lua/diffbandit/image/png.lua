-- Built-in zero-dependency PNG & BMP decoder (plus minimal PNG encoder for
-- tests/fixtures), powered by LuaJIT FFI + diffbandit.kitty.zlib (system libz).
--
-- Supports PNG bit depths 1/2/4/8/16, color types 0 (Gray), 2 (RGB), 3 (PLTE),
-- 4 (GrayA), 6 (RGBA), tRNS transparency, all 5 scanline filters (None, Sub,
-- Up, Average, Paeth), and both standard and Adam7 interlaced images.
local zlib = require("diffbandit.kitty.zlib")

local M = {}

local ok_ffi, ffi = pcall(require, "ffi")
local floor, min, max, abs = math.floor, math.min, math.max, math.abs
local band, rshift, lshift = bit.band, bit.rshift, bit.lshift

local function u32_be(s, i)
  local a, b, c, d = s:byte(i, i + 3)
  if not d then
    return nil
  end
  return ((a * 256 + b) * 256 + c) * 256 + d
end

local function u16_le(s, i)
  local a, b = s:byte(i, i + 1)
  if not b then
    return nil
  end
  return a + b * 256
end

local function u32_le(s, i)
  local a, b, c, d = s:byte(i, i + 3)
  if not d then
    return nil
  end
  return a + b * 256 + c * 65536 + d * 16777216
end

local function i32_le(s, i)
  local v = u32_le(s, i)
  if not v then
    return nil
  end
  return v >= 2147483648 and (v - 4294967296) or v
end

local function new_rgba_buf(n)
  if ok_ffi then
    return ffi.new("uint8_t[?]", n), true
  end
  local t = {}
  for i = 0, n - 1 do
    t[i] = 0
  end
  return t, false
end

--- Build a normalized RgbaImage table from an FFI uint8_t* or 0-indexed table.
function M.make_image(buf, is_ffi, width, height, opts)
  opts = opts or {}
  local img = {
    width = width,
    height = height,
    orig_width = opts.orig_width or width,
    orig_height = opts.orig_height or height,
    format = opts.format or "png",
    has_alpha = opts.has_alpha ~= false,
    byte_size = width * height * 4,
    data = buf,
    is_ffi = is_ffi == true,
  }
  function img:pixel_at(x, y)
    x = floor(x or 0)
    y = floor(y or 0)
    if x < 0 or y < 0 or x >= self.width or y >= self.height then
      return 0, 0, 0, 0
    end
    local o = (y * self.width + x) * 4
    local d = self.data
    return d[o], d[o + 1], d[o + 2], d[o + 3]
  end
  function img:free()
    self.data = nil
  end
  return img
end

--- Bilinear downsample an RgbaImage if either edge exceeds `max_dim`.
function M.downsample(img, max_dim)
  if not (img and max_dim and max_dim > 0) then
    return img
  end
  local sw, sh = img.width, img.height
  if sw <= max_dim and sh <= max_dim then
    return img
  end
  local scale = max_dim / max(sw, sh)
  local dw = max(1, floor(sw * scale + 0.5))
  local dh = max(1, floor(sh * scale + 0.5))
  local dst, is_ffi = new_rgba_buf(dw * dh * 4)
  local src = img.data
  for dy = 0, dh - 1 do
    local fy = (dy + 0.5) * sh / dh - 0.5
    local y0 = max(0, min(sh - 1, floor(fy)))
    local y1 = min(sh - 1, y0 + 1)
    local wy = max(0, min(1, fy - y0))
    local iwy = 1 - wy
    for dx = 0, dw - 1 do
      local fx = (dx + 0.5) * sw / dw - 0.5
      local x0 = max(0, min(sw - 1, floor(fx)))
      local x1 = min(sw - 1, x0 + 1)
      local wx = max(0, min(1, fx - x0))
      local iwx = 1 - wx

      local o00 = (y0 * sw + x0) * 4
      local o10 = (y0 * sw + x1) * 4
      local o01 = (y1 * sw + x0) * 4
      local o11 = (y1 * sw + x1) * 4
      local w00 = iwx * iwy
      local w10 = wx * iwy
      local w01 = iwx * wy
      local w11 = wx * wy

      local doff = (dy * dw + dx) * 4
      dst[doff] = floor(src[o00] * w00 + src[o10] * w10 + src[o01] * w01 + src[o11] * w11 + 0.5)
      dst[doff + 1] = floor(src[o00 + 1] * w00 + src[o10 + 1] * w10 + src[o01 + 1] * w01 + src[o11 + 1] * w11 + 0.5)
      dst[doff + 2] = floor(src[o00 + 2] * w00 + src[o10 + 2] * w10 + src[o01 + 2] * w01 + src[o11 + 2] * w11 + 0.5)
      dst[doff + 3] = floor(src[o00 + 3] * w00 + src[o10 + 3] * w10 + src[o01 + 3] * w01 + src[o11 + 3] * w11 + 0.5)
    end
  end
  return M.make_image(dst, is_ffi, dw, dh, {
    orig_width = img.orig_width,
    orig_height = img.orig_height,
    format = img.format,
    has_alpha = img.has_alpha,
  })
end

local function paeth(a, b, c)
  local p = a + b - c
  local pa = abs(p - a)
  local pb = abs(p - b)
  local pc = abs(p - c)
  if pa <= pb and pa <= pc then
    return a
  elseif pb <= pc then
    return b
  end
  return c
end

local CHANNELS_BY_TYPE = { [0] = 1, [2] = 3, [3] = 1, [4] = 2, [6] = 4 }

local ADAM7 = {
  { 0, 0, 8, 8 },
  { 4, 0, 8, 8 },
  { 0, 4, 4, 8 },
  { 2, 0, 4, 4 },
  { 0, 2, 2, 4 },
  { 1, 0, 2, 2 },
  { 0, 1, 1, 2 },
}

local function pass_dims(w, h, pass)
  local x0, y0, dx, dy = pass[1], pass[2], pass[3], pass[4]
  local pw = w > x0 and floor((w - x0 + dx - 1) / dx) or 0
  local ph = h > y0 and floor((h - y0 + dy - 1) / dy) or 0
  return pw, ph
end

local function scale_sample(val, depth)
  if depth == 8 then
    return val
  elseif depth == 1 then
    return val == 1 and 255 or 0
  elseif depth == 2 then
    return val * 85
  elseif depth == 4 then
    return val * 17
  end
  return val
end

local function decode_pass(raw, pos, pw, ph, depth, ctype, bpp, stride, palette, trns, dst, img_w, x0, y0, dx, dy)
  local prev = {}
  local cur = {}
  for i = 1, stride do
    prev[i] = 0
  end

  local trns_gray = (ctype == 0 and trns and #trns >= 2) and (trns:byte(1) * 256 + trns:byte(2)) or nil
  local trns_r, trns_g, trns_b
  if ctype == 2 and trns and #trns >= 6 then
    trns_r = trns:byte(1) * 256 + trns:byte(2)
    trns_g = trns:byte(3) * 256 + trns:byte(4)
    trns_b = trns:byte(5) * 256 + trns:byte(6)
  end

  for py = 0, ph - 1 do
    local filter = raw:byte(pos)
    if not filter then
      return nil, "truncated PNG scanline"
    end
    pos = pos + 1
    for i = 1, stride do
      local x = raw:byte(pos) or 0
      pos = pos + 1
      local a = i > bpp and cur[i - bpp] or 0
      local b = prev[i]
      local c = i > bpp and prev[i - bpp] or 0
      local v
      if filter == 0 then
        v = x
      elseif filter == 1 then
        v = (x + a) % 256
      elseif filter == 2 then
        v = (x + b) % 256
      elseif filter == 3 then
        v = (x + floor((a + b) / 2)) % 256
      elseif filter == 4 then
        v = (x + paeth(a, b, c)) % 256
      else
        return nil, "invalid PNG filter: " .. tostring(filter)
      end
      cur[i] = v
    end

    local out_y = y0 + py * dy
    local row_base = out_y * img_w
    if ctype == 6 and depth == 8 then
      for px = 0, pw - 1 do
        local s = px * 4 + 1
        local o = (row_base + x0 + px * dx) * 4
        dst[o] = cur[s]
        dst[o + 1] = cur[s + 1]
        dst[o + 2] = cur[s + 2]
        dst[o + 3] = cur[s + 3]
      end
    elseif ctype == 2 and depth == 8 then
      for px = 0, pw - 1 do
        local s = px * 3 + 1
        local r, g, b = cur[s], cur[s + 1], cur[s + 2]
        local a = (trns_r and r == trns_r and g == trns_g and b == trns_b) and 0 or 255
        local o = (row_base + x0 + px * dx) * 4
        dst[o], dst[o + 1], dst[o + 2], dst[o + 3] = r, g, b, a
      end
    elseif ctype == 3 then
      local mask = lshift(1, depth) - 1
      local ppb = floor(8 / depth)
      for px = 0, pw - 1 do
        local bi = floor(px / ppb) + 1
        local shift = (ppb - 1 - (px % ppb)) * depth
        local idx = band(rshift(cur[bi], shift), mask)
        local p = palette and palette[idx]
        local o = (row_base + x0 + px * dx) * 4
        if p then
          dst[o], dst[o + 1], dst[o + 2], dst[o + 3] = p[1], p[2], p[3], p[4]
        else
          dst[o], dst[o + 1], dst[o + 2], dst[o + 3] = 0, 0, 0, 255
        end
      end
    elseif ctype == 0 then
      if depth == 16 then
        for px = 0, pw - 1 do
          local s = px * 2 + 1
          local v16 = cur[s] * 256 + cur[s + 1]
          local g = cur[s]
          local a = (trns_gray and v16 == trns_gray) and 0 or 255
          local o = (row_base + x0 + px * dx) * 4
          dst[o], dst[o + 1], dst[o + 2], dst[o + 3] = g, g, g, a
        end
      else
        local mask = lshift(1, depth) - 1
        local ppb = floor(8 / depth)
        for px = 0, pw - 1 do
          local bi = floor(px / ppb) + 1
          local shift = (ppb - 1 - (px % ppb)) * depth
          local raw_v = band(rshift(cur[bi], shift), mask)
          local g = scale_sample(raw_v, depth)
          local a = (trns_gray and raw_v == trns_gray) and 0 or 255
          local o = (row_base + x0 + px * dx) * 4
          dst[o], dst[o + 1], dst[o + 2], dst[o + 3] = g, g, g, a
        end
      end
    elseif ctype == 4 then
      local step = depth == 16 and 4 or 2
      local a_off = depth == 16 and 2 or 1
      for px = 0, pw - 1 do
        local s = px * step + 1
        local g = cur[s]
        local a = cur[s + a_off]
        local o = (row_base + x0 + px * dx) * 4
        dst[o], dst[o + 1], dst[o + 2], dst[o + 3] = g, g, g, a
      end
    elseif ctype == 2 and depth == 16 then
      for px = 0, pw - 1 do
        local s = px * 6 + 1
        local r16 = cur[s] * 256 + cur[s + 1]
        local g16 = cur[s + 2] * 256 + cur[s + 3]
        local b16 = cur[s + 4] * 256 + cur[s + 5]
        local a = (trns_r and r16 == trns_r and g16 == trns_g and b16 == trns_b) and 0 or 255
        local o = (row_base + x0 + px * dx) * 4
        dst[o], dst[o + 1], dst[o + 2], dst[o + 3] = cur[s], cur[s + 2], cur[s + 4], a
      end
    elseif ctype == 6 and depth == 16 then
      for px = 0, pw - 1 do
        local s = px * 8 + 1
        local o = (row_base + x0 + px * dx) * 4
        dst[o], dst[o + 1], dst[o + 2], dst[o + 3] = cur[s], cur[s + 2], cur[s + 4], cur[s + 6]
      end
    end

    prev, cur = cur, prev
  end
  return pos, nil
end

--- Decode PNG bytes into an RgbaImage (or nil, err).
function M.decode_png(bytes, max_dim)
  if type(bytes) ~= "string" or #bytes < 33 or bytes:sub(1, 8) ~= "\137PNG\r\n\26\n" then
    return nil, "not a PNG image"
  end
  if not zlib.available() then
    return nil, "zlib unavailable for PNG decode"
  end

  local pos = 9
  local len = #bytes
  local w, h, depth, ctype, interlace
  local palette = nil
  local trns = nil
  local idat_parts = {}

  while pos + 11 <= len do
    local clen = u32_be(bytes, pos)
    local tag = bytes:sub(pos + 4, pos + 7)
    local data_start = pos + 8
    local data_end = data_start + clen - 1
    if data_end + 4 > len then
      break
    end
    if tag == "IHDR" and clen >= 13 then
      w = u32_be(bytes, data_start)
      h = u32_be(bytes, data_start + 4)
      depth = bytes:byte(data_start + 8)
      ctype = bytes:byte(data_start + 9)
      local comp = bytes:byte(data_start + 10)
      local filt = bytes:byte(data_start + 11)
      interlace = bytes:byte(data_start + 12)
      if comp ~= 0 or filt ~= 0 or (interlace ~= 0 and interlace ~= 1) then
        return nil, "unsupported PNG compression/filter/interlace"
      end
    elseif tag == "PLTE" then
      palette = {}
      local count = floor(clen / 3)
      for i = 0, count - 1 do
        local p = data_start + i * 3
        palette[i] = { bytes:byte(p), bytes:byte(p + 1), bytes:byte(p + 2), 255 }
      end
    elseif tag == "tRNS" then
      trns = bytes:sub(data_start, data_end)
    elseif tag == "IDAT" then
      idat_parts[#idat_parts + 1] = bytes:sub(data_start, data_end)
    elseif tag == "IEND" then
      break
    end
    pos = data_end + 5
  end

  if not (w and h and w > 0 and h > 0 and CHANNELS_BY_TYPE[ctype]) then
    return nil, "invalid or unsupported PNG IHDR"
  end
  if palette and trns and ctype == 3 then
    for i = 1, #trns do
      if palette[i - 1] then
        palette[i - 1][4] = trns:byte(i)
      end
    end
  end

  local channels = CHANNELS_BY_TYPE[ctype]
  local bpp = max(1, floor((channels * depth + 7) / 8))
  local expected = 0
  if interlace == 0 then
    local stride = floor((w * channels * depth + 7) / 8)
    expected = h * (1 + stride)
  else
    for _, pass in ipairs(ADAM7) do
      local pw, ph = pass_dims(w, h, pass)
      if pw > 0 and ph > 0 then
        local stride = floor((pw * channels * depth + 7) / 8)
        expected = expected + ph * (1 + stride)
      end
    end
  end

  local compressed = table.concat(idat_parts)
  local raw = zlib.uncompress(compressed, expected)
  if not raw then
    -- Some encoders append trailing bytes; retry with small headroom.
    raw = zlib.uncompress(compressed, expected + 4096)
  end
  if not raw or #raw < expected then
    return nil, "PNG zlib inflate failed"
  end

  local dst, is_ffi = new_rgba_buf(w * h * 4)
  local rpos = 1
  local err
  if interlace == 0 then
    local stride = floor((w * channels * depth + 7) / 8)
    rpos, err = decode_pass(raw, rpos, w, h, depth, ctype, bpp, stride, palette, trns, dst, w, 0, 0, 1, 1)
    if err then
      return nil, err
    end
  else
    for _, pass in ipairs(ADAM7) do
      local pw, ph = pass_dims(w, h, pass)
      if pw > 0 and ph > 0 then
        local stride = floor((pw * channels * depth + 7) / 8)
        rpos, err = decode_pass(raw, rpos, pw, ph, depth, ctype, bpp, stride, palette, trns, dst, w,
          pass[1], pass[2], pass[3], pass[4])
        if err then
          return nil, err
        end
      end
    end
  end

  local has_alpha = ctype == 4 or ctype == 6 or trns ~= nil
  local img = M.make_image(dst, is_ffi, w, h, {
    orig_width = w,
    orig_height = h,
    format = "png",
    has_alpha = has_alpha,
  })
  return M.downsample(img, max_dim), nil
end

--- Decode uncompressed 24-bit / 32-bit BMP into RgbaImage.
function M.decode_bmp(bytes, max_dim)
  if type(bytes) ~= "string" or #bytes < 54 or bytes:sub(1, 2) ~= "BM" then
    return nil, "not a BMP image"
  end
  local pixel_offset = u32_le(bytes, 11)
  local w = i32_le(bytes, 19)
  local h = i32_le(bytes, 23)
  local bpp = u16_le(bytes, 29)
  local comp = u32_le(bytes, 31)
  if not (pixel_offset and w and h and w > 0 and h ~= 0) then
    return nil, "invalid BMP header"
  end
  if (bpp ~= 24 and bpp ~= 32) or (comp ~= 0 and comp ~= 3) then
    return nil, "unsupported BMP format"
  end
  local top_down = h < 0
  local ah = abs(h)
  local row_bytes = floor((w * bpp + 31) / 32) * 4
  if pixel_offset + row_bytes * ah > #bytes then
    return nil, "truncated BMP pixel data"
  end

  local dst, is_ffi = new_rgba_buf(w * ah * 4)
  local step = floor(bpp / 8)
  for y = 0, ah - 1 do
    local src_y = top_down and y or (ah - 1 - y)
    local row_pos = pixel_offset + src_y * row_bytes + 1
    for x = 0, w - 1 do
      local p = row_pos + x * step
      local b, g, r = bytes:byte(p, p + 2)
      local a = step == 4 and (bytes:byte(p + 3) or 255) or 255
      local o = (y * w + x) * 4
      dst[o], dst[o + 1], dst[o + 2], dst[o + 3] = r or 0, g or 0, b or 0, a
    end
  end
  local img = M.make_image(dst, is_ffi, w, ah, {
    orig_width = w,
    orig_height = ah,
    format = "bmp",
    has_alpha = bpp == 32,
  })
  return M.downsample(img, max_dim), nil
end

--- Decode raw RGBA8 string into an RgbaImage.
function M.from_rgba_string(raw, width, height, opts)
  opts = opts or {}
  local expected = width * height * 4
  if type(raw) ~= "string" or #raw < expected then
    return nil, "truncated raw RGBA buffer"
  end
  local dst, is_ffi = new_rgba_buf(expected)
  if is_ffi then
    ffi.copy(dst, raw, expected)
  else
    for i = 0, expected - 1 do
      dst[i] = raw:byte(i + 1)
    end
  end
  return M.make_image(dst, is_ffi, width, height, opts), nil
end

--- Minimal PNG encoder (RGBA8, filter=0) used for tests and fixtures.
local crc_table = nil
local function crc32(str)
  if not crc_table then
    crc_table = {}
    for n = 0, 255 do
      local c = n
      for _ = 1, 8 do
        if band(c, 1) == 1 then
          c = bit.bxor(0xEDB88320, rshift(c, 1))
        else
          c = rshift(c, 1)
        end
      end
      crc_table[n] = c
    end
  end
  local c = 0xFFFFFFFF
  for i = 1, #str do
    c = bit.bxor(crc_table[band(bit.bxor(c, str:byte(i)), 0xFF)], rshift(c, 8))
  end
  local v = bit.bxor(c, 0xFFFFFFFF)
  if v < 0 then
    v = v + 4294967296
  end
  return v
end

local function be32(v)
  return string.char(
    floor(v / 16777216) % 256,
    floor(v / 65536) % 256,
    floor(v / 256) % 256,
    v % 256
  )
end

local function png_chunk(tag, data)
  return be32(#data) .. tag .. data .. be32(crc32(tag .. data))
end

function M.encode_rgba_png(rgba, width, height)
  if not zlib.available() then
    return nil, "zlib unavailable"
  end
  local rows = {}
  local stride = width * 4
  for y = 0, height - 1 do
    rows[#rows + 1] = "\0" .. rgba:sub(y * stride + 1, (y + 1) * stride)
  end
  local idat = zlib.compress(table.concat(rows), 1)
  if not idat then
    return nil, "zlib compress failed"
  end
  local ihdr = be32(width) .. be32(height) .. string.char(8, 6, 0, 0, 0)
  return "\137PNG\r\n\26\n"
    .. png_chunk("IHDR", ihdr)
    .. png_chunk("IDAT", idat)
    .. png_chunk("IEND", "")
end

return M
