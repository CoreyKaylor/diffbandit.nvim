-- Fast image format detection and header metadata parsing (pure Lua).
--
-- Classifies image files by extension and/or magic bytes and extracts
-- dimensions and format metadata in < 0.05 ms without decoding pixels.
local config_mod = require("diffbandit.config")

local M = {}

local RASTER_EXTS = {
  png = "png",
  jpg = "jpeg",
  jpeg = "jpeg",
  jpe = "jpeg",
  webp = "webp",
  gif = "gif",
  bmp = "bmp",
  ico = "ico",
  tif = "tiff",
  tiff = "tiff",
  qoi = "qoi",
  tga = "tga",
  avif = "avif",
  heic = "heic",
  heif = "heif",
}

local DEFAULT_MAX_FILE_BYTES = 25 * 1024 * 1024

function M.image_config(config)
  return config_mod.section(config, "ui", "image")
end

function M.enabled(config)
  return M.image_config(config).enabled ~= false
end

function M.svg_mode(config)
  local mode = M.image_config(config).svg
  if mode == "toggle" or mode == "off" then
    return mode
  end
  return "auto"
end

function M.max_file_bytes(config)
  local n = tonumber(M.image_config(config).max_file_bytes)
  if n and n > 0 then
    return math.floor(n)
  end
  return DEFAULT_MAX_FILE_BYTES
end

function M.extension(path)
  if type(path) ~= "string" or path == "" then
    return nil
  end
  local ext = path:match("%.([^./\\]+)$")
  return ext and ext:lower() or nil
end

function M.is_svg_path(path)
  return M.extension(path) == "svg"
end

function M.is_raster_path(path)
  local ext = M.extension(path)
  return ext ~= nil and RASTER_EXTS[ext] ~= nil
end

function M.format_from_path(path)
  local ext = M.extension(path)
  if not ext then
    return nil
  end
  if ext == "svg" then
    return "svg"
  end
  return RASTER_EXTS[ext]
end

function M.is_image_path(path, config)
  if M.is_raster_path(path) then
    return true
  end
  if M.is_svg_path(path) then
    return M.svg_mode(config) ~= "off"
  end
  return false
end

local function u16_be(s, i)
  local a, b = s:byte(i, i + 1)
  if not b then
    return nil
  end
  return a * 256 + b
end

local function u16_le(s, i)
  local a, b = s:byte(i, i + 1)
  if not b then
    return nil
  end
  return a + b * 256
end

local function u24_le(s, i)
  local a, b, c = s:byte(i, i + 2)
  if not c then
    return nil
  end
  return a + b * 256 + c * 65536
end

local function u32_be(s, i)
  local a, b, c, d = s:byte(i, i + 3)
  if not d then
    return nil
  end
  return ((a * 256 + b) * 256 + c) * 256 + d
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
  if v >= 2147483648 then
    return v - 4294967296
  end
  return v
end

--- Detect image format from magic bytes (first ~512 bytes suffice).
function M.detect_bytes(bytes)
  if type(bytes) ~= "string" or #bytes < 4 then
    return nil
  end
  if #bytes >= 8 and bytes:sub(1, 8) == "\137PNG\r\n\26\n" then
    return "png"
  end
  if bytes:byte(1) == 0xFF and bytes:byte(2) == 0xD8 and bytes:byte(3) == 0xFF then
    return "jpeg"
  end
  if #bytes >= 12 and bytes:sub(1, 4) == "RIFF" and bytes:sub(9, 12) == "WEBP" then
    return "webp"
  end
  if #bytes >= 6 and (bytes:sub(1, 6) == "GIF87a" or bytes:sub(1, 6) == "GIF89a") then
    return "gif"
  end
  if bytes:sub(1, 2) == "BM" and #bytes >= 18 then
    return "bmp"
  end
  if bytes:sub(1, 4) == "qoif" then
    return "qoi"
  end
  if bytes:sub(1, 4) == "\0\0\1\0" and #bytes >= 22 then
    return "ico"
  end
  if (bytes:sub(1, 4) == "II*\0" or bytes:sub(1, 4) == "MM\0*") and #bytes >= 8 then
    return "tiff"
  end
  if #bytes >= 12 and bytes:sub(5, 8) == "ftyp" then
    local brand = bytes:sub(9, 12)
    if brand == "avif" or brand == "avis" then
      return "avif"
    elseif brand == "heic" or brand == "heix" or brand == "mif1" or brand == "msf1" then
      return "heic"
    end
  end
  -- Check SVG snippet in first 1024 bytes (ignoring BOM/whitespace/XML prolog).
  local head = bytes:sub(1, 1024)
  if not head:find("%z") and head:match("<svg[%s>]") then
    return "svg"
  end
  return nil
end

local function parse_png_header(bytes)
  if #bytes < 26 or bytes:sub(13, 16) ~= "IHDR" then
    return nil
  end
  local w = u32_be(bytes, 17)
  local h = u32_be(bytes, 21)
  local bit_depth = bytes:byte(25)
  local color_type = bytes:byte(26)
  local has_alpha = color_type == 4 or color_type == 6 or (color_type == 3 and bytes:find("tRNS", 33, true) ~= nil)
  return {
    format = "png",
    width = w,
    height = h,
    bit_depth = bit_depth,
    color_type = color_type,
    has_alpha = has_alpha,
  }
end

local function parse_jpeg_header(bytes)
  local pos = 3
  local len = #bytes
  while pos + 3 <= len do
    while pos <= len and bytes:byte(pos) == 0xFF do
      pos = pos + 1
    end
    if pos > len then
      break
    end
    local marker = bytes:byte(pos)
    pos = pos + 1
    -- Standalone markers (SOI, EOI, RST0..7, TEM)
    if marker == 0xD8 or marker == 0xD9 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7) then
      -- no length
    else
      local seg_len = u16_be(bytes, pos)
      if not seg_len or seg_len < 2 then
        break
      end
      -- SOF0..SOF3, SOF5..SOF7, SOF9..SOF11, SOF13..SOF15
      local is_sof = (marker >= 0xC0 and marker <= 0xCF)
        and marker ~= 0xC4 and marker ~= 0xC8 and marker ~= 0xCC
      if is_sof and pos + 7 <= len then
        local h = u16_be(bytes, pos + 3)
        local w = u16_be(bytes, pos + 5)
        return {
          format = "jpeg",
          width = w,
          height = h,
          has_alpha = false,
        }
      end
      pos = pos + seg_len
    end
  end
  return { format = "jpeg", has_alpha = false }
end

local function parse_webp_header(bytes)
  if #bytes < 30 then
    return { format = "webp", has_alpha = true }
  end
  local chunk = bytes:sub(13, 16)
  if chunk == "VP8 " and #bytes >= 30 then
    local w = bit.band(u16_le(bytes, 27) or 0, 0x3FFF)
    local h = bit.band(u16_le(bytes, 29) or 0, 0x3FFF)
    return { format = "webp", width = w, height = h, has_alpha = false }
  elseif chunk == "VP8L" and #bytes >= 25 then
    local b = u32_le(bytes, 22) or 0
    local w = bit.band(b, 0x3FFF) + 1
    local h = bit.band(bit.rshift(b, 14), 0x3FFF) + 1
    local alpha = bit.band(bit.rshift(b, 28), 1) == 1
    return { format = "webp", width = w, height = h, has_alpha = alpha }
  elseif chunk == "VP8X" and #bytes >= 30 then
    local flags = bytes:byte(21) or 0
    local w = (u24_le(bytes, 25) or 0) + 1
    local h = (u24_le(bytes, 28) or 0) + 1
    return { format = "webp", width = w, height = h, has_alpha = bit.band(flags, 0x10) ~= 0 }
  end
  return { format = "webp", has_alpha = true }
end

local function parse_gif_header(bytes)
  if #bytes < 10 then
    return { format = "gif", has_alpha = true }
  end
  return {
    format = "gif",
    width = u16_le(bytes, 7),
    height = u16_le(bytes, 9),
    has_alpha = true,
  }
end

local function parse_bmp_header(bytes)
  if #bytes < 26 then
    return { format = "bmp", has_alpha = false }
  end
  local w = i32_le(bytes, 19)
  local h = i32_le(bytes, 23)
  local bpp = #bytes >= 30 and u16_le(bytes, 29) or 24
  return {
    format = "bmp",
    width = w and math.abs(w) or nil,
    height = h and math.abs(h) or nil,
    has_alpha = bpp == 32,
  }
end

local function parse_ico_header(bytes)
  if #bytes < 8 then
    return { format = "ico", has_alpha = true }
  end
  local w = bytes:byte(7)
  local h = bytes:byte(8)
  return {
    format = "ico",
    width = w == 0 and 256 or w,
    height = h == 0 and 256 or h,
    has_alpha = true,
  }
end

local function parse_qoi_header(bytes)
  if #bytes < 14 then
    return { format = "qoi", has_alpha = true }
  end
  return {
    format = "qoi",
    width = u32_be(bytes, 5),
    height = u32_be(bytes, 9),
    has_alpha = bytes:byte(13) == 4,
  }
end

local function parse_svg_header(bytes)
  local head = bytes:sub(1, 2048)
  local tag = head:match("<svg[^>]*>") or ""
  local w = tonumber(tag:match('width%s*=%s*["\']%s*(%d+%.?%d*)'))
  local h = tonumber(tag:match('height%s*=%s*["\']%s*(%d+%.?%d*)'))
  if not (w and h) then
    local vb = tag:match('viewBox%s*=%s*["\']([^"\']+)["\']')
    if vb then
      local nums = {}
      for n in vb:gmatch("[-+]?%d*%.?%d+") do
        nums[#nums + 1] = tonumber(n)
      end
      if #nums >= 4 then
        w = w or nums[3]
        h = h or nums[4]
      end
    end
  end
  return {
    format = "svg",
    width = w and math.max(1, math.floor(w + 0.5)) or nil,
    height = h and math.max(1, math.floor(h + 0.5)) or nil,
    has_alpha = true,
    is_svg = true,
  }
end

--- Parse fast metadata from raw bytes (and optional path hint).
--- Returns nil when not a recognized image.
function M.parse_header(bytes, path, total_bytes)
  local fmt = M.detect_bytes(bytes)
  if not fmt and path then
    fmt = M.format_from_path(path)
  end
  if not fmt then
    return nil
  end
  local meta
  if fmt == "png" and bytes then
    meta = parse_png_header(bytes)
  elseif fmt == "jpeg" and bytes then
    meta = parse_jpeg_header(bytes)
  elseif fmt == "webp" and bytes then
    meta = parse_webp_header(bytes)
  elseif fmt == "gif" and bytes then
    meta = parse_gif_header(bytes)
  elseif fmt == "bmp" and bytes then
    meta = parse_bmp_header(bytes)
  elseif fmt == "ico" and bytes then
    meta = parse_ico_header(bytes)
  elseif fmt == "qoi" and bytes then
    meta = parse_qoi_header(bytes)
  elseif fmt == "svg" and bytes then
    meta = parse_svg_header(bytes)
  end
  meta = meta or { format = fmt, has_alpha = fmt ~= "jpeg" and fmt ~= "bmp", is_svg = fmt == "svg" }
  meta.is_svg = meta.is_svg == true or fmt == "svg"
  meta.bytes_size = total_bytes or (bytes and #bytes) or 0
  return meta
end

function M.format_size(bytes)
  local n = tonumber(bytes) or 0
  if n <= 0 then
    return "0 B"
  elseif n < 1024 then
    return string.format("%d B", n)
  elseif n < 1024 * 1024 then
    return string.format("%.1f KB", n / 1024)
  end
  return string.format("%.2f MB", n / (1024 * 1024))
end

function M.format_dims(meta)
  if not meta then
    return ""
  end
  local fmt = (meta.format or "IMG"):upper()
  if meta.width and meta.height then
    return string.format("%dx%d %s", meta.width, meta.height, fmt)
  end
  return fmt
end

return M
