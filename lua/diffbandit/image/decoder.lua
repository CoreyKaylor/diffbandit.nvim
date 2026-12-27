-- 3-tier image decoder (Native Rust FFI ABI v3 -> Built-in PNG/BMP -> Async
-- CLI adapters: resvg / rsvg-convert / magick / convert / ffmpeg / sips).
--
-- Decodes compressed images once into a cached RGBA buffer (`RgbaImage`) so
-- every interactive operation (Swipe, Onion, Diff, Subtract, Zoom, Pan, Loupe)
-- executes in memory at sub-10ms speed with zero subprocesses.
local cache = require("diffbandit.image.cache")
local format = require("diffbandit.image.format")
local native = require("diffbandit.native")
local png = require("diffbandit.image.png")

local M = {}

local exe_cache = {}
local function has_exe(name)
  if exe_cache[name] == nil then
    exe_cache[name] = vim.fn.executable(name) == 1
  end
  return exe_cache[name]
end

local function max_decode_dim(config)
  local n = tonumber(format.image_config(config).max_decode_dim)
  if n and n > 0 then
    return math.floor(n)
  end
  return 4096
end

local function decoder_pref(config)
  return format.image_config(config).decoder or "auto"
end

local function read_source_bytes(source, config)
  if type(source.image_bytes) == "string" and #source.image_bytes > 0 then
    return source.image_bytes, nil
  end
  local path = source.image_path
  if type(path) ~= "string" or path == "" then
    return nil, "no image bytes or file path"
  end
  local uv = vim.uv or vim.loop
  local st = uv.fs_stat(path)
  if not st then
    return nil, "image file missing: " .. path
  end
  local limit = format.max_file_bytes(config)
  if st.size > limit then
    return nil, string.format("image exceeds max_file_bytes (%s > %s)",
      format.format_size(st.size), format.format_size(limit))
  end
  local fd, open_err = uv.fs_open(path, "r", 438)
  if not fd then
    return nil, tostring(open_err or ("unable to open image: " .. path))
  end
  local data, read_err = uv.fs_read(fd, st.size, 0)
  uv.fs_close(fd)
  if not data then
    return nil, tostring(read_err or ("unable to read image: " .. path))
  end
  return data, nil
end

local function try_rust_decode(source, config, max_dim)
  local pref = decoder_pref(config)
  if pref ~= "auto" and pref ~= "rust" then
    return nil
  end
  local api = native.get()
  if not (api and api.image_decode_bytes) then
    return nil
  end
  if type(source.image_path) == "string" and source.image_path ~= "" and not source.image_bytes and api.image_decode_file then
    local img = api.image_decode_file(source.image_path, max_dim)
    if img then
      return img
    end
  end
  local bytes = source.image_bytes
  if type(bytes) == "string" and #bytes > 0 then
    local fmt = source.image_meta and source.image_meta.format or format.detect_bytes(bytes)
    local img = api.image_decode_bytes(bytes, fmt, max_dim)
    if img then
      return img
    end
  end
  return nil
end

local function try_builtin_decode(bytes, fmt, max_dim, config)
  local pref = decoder_pref(config)
  if pref ~= "auto" and pref ~= "builtin" then
    return nil
  end
  if fmt == "png" then
    return png.decode_png(bytes, max_dim)
  elseif fmt == "bmp" then
    return png.decode_bmp(bytes, max_dim)
  end
  return nil
end

local function wrap_png_bytes(png_bytes, orig_meta, max_dim)
  local api = native.get()
  if api and api.image_decode_bytes then
    local img = api.image_decode_bytes(png_bytes, "png", max_dim)
    if img then
      if orig_meta then
        img.format = orig_meta.format or img.format
        if orig_meta.width and orig_meta.height then
          img.orig_width = orig_meta.width
          img.orig_height = orig_meta.height
        end
      end
      return img, nil
    end
  end
  local img, err = png.decode_png(png_bytes, max_dim)
  if img and orig_meta then
    img.format = orig_meta.format or img.format
    if orig_meta.width and orig_meta.height then
      img.orig_width = orig_meta.width
      img.orig_height = orig_meta.height
    end
  end
  return img, err
end

--- Build CLI command to convert an input file (or stdin) to PNG bytes.
--- Returns { cmd, stdin, out_file, tmp_files } or nil.
local function build_cli_plan(source, bytes, fmt, max_dim, config)
  local pref = decoder_pref(config)
  local tmp_files = {}

  local function ensure_input_file()
    if type(source.image_path) == "string" and source.image_path ~= "" and not source.image_bytes then
      return source.image_path
    end
    local ext = fmt or "img"
    local tmp = vim.fn.tempname() .. "." .. ext
    local fh = io.open(tmp, "wb")
    if not fh then
      return nil
    end
    fh:write(bytes or "")
    fh:close()
    tmp_files[#tmp_files + 1] = tmp
    return tmp
  end

  local function cleanup()
    for _, f in ipairs(tmp_files) do
      pcall(os.remove, f)
    end
  end

  -- SVG rasterizers (vector -> crisp PNG at good viewport resolution)
  if fmt == "svg" then
    local target = math.min(max_dim, 1600)
    if (pref == "auto" or pref == "resvg") and has_exe("resvg") then
      local inp = ensure_input_file()
      local out = vim.fn.tempname() .. ".png"
      tmp_files[#tmp_files + 1] = out
      if inp then
        return {
          cmd = { "resvg", "--width", tostring(target), inp, out },
          out_file = out,
          cleanup = cleanup,
        }
      end
    end
    if (pref == "auto" or pref == "rsvg") and has_exe("rsvg-convert") then
      local inp = ensure_input_file()
      if inp then
        return {
          cmd = { "rsvg-convert", "-f", "png", "-w", tostring(target), "--keep-aspect-ratio", inp },
          cleanup = cleanup,
        }
      end
    end
    if (pref == "auto" or pref == "magick") and (has_exe("magick") or has_exe("convert")) then
      local bin = has_exe("magick") and "magick" or "convert"
      local inp = ensure_input_file()
      if inp then
        return {
          cmd = { bin, "-background", "none", "-density", "192", inp,
            "-resize", string.format("%dx%d>", target, target), "png:-" },
          cleanup = cleanup,
        }
      end
    end
    cleanup()
    return nil, "no SVG rasterizer found (install resvg, librsvg/rsvg-convert, or ImageMagick)"
  end

  -- General raster formats (JPEG, WebP, GIF, TIFF, ICO, AVIF, HEIC, TGA, ...)
  if (pref == "auto" or pref == "magick") and (has_exe("magick") or has_exe("convert")) then
    local bin = has_exe("magick") and "magick" or "convert"
    local inp = ensure_input_file()
    if inp then
      local resize = string.format("%dx%d>", max_dim, max_dim)
      return {
        cmd = { bin, inp .. "[0]", "-auto-orient", "-resize", resize, "png:-" },
        cleanup = cleanup,
      }
    end
  end
  if (pref == "auto" or pref == "ffmpeg") and has_exe("ffmpeg") then
    local inp = ensure_input_file()
    if inp then
      local vf = string.format("scale='min(%d,iw)':'min(%d,ih)':force_original_aspect_ratio=decrease", max_dim, max_dim)
      return {
        cmd = { "ffmpeg", "-v", "error", "-y", "-i", inp, "-frames:v", "1", "-vf", vf, "-f", "image2pipe", "-vcodec", "png", "-" },
        cleanup = cleanup,
      }
    end
  end
  if (pref == "auto" or pref == "sips") and has_exe("sips") then
    local inp = ensure_input_file()
    local out = vim.fn.tempname() .. ".png"
    tmp_files[#tmp_files + 1] = out
    if inp then
      return {
        cmd = { "sips", "-s", "format", "png", "-Z", tostring(max_dim), inp, "--out", out },
        out_file = out,
        cleanup = cleanup,
      }
    end
  end
  cleanup()
  return nil, string.format("no decoder available for %s (install ImageMagick, ffmpeg, or libdiffbandit_ffi)", tostring(fmt))
end

local function finish_cli_result(plan, res, meta, max_dim)
  local png_bytes
  if res.code == 0 then
    if plan.out_file then
      local fh = io.open(plan.out_file, "rb")
      if fh then
        png_bytes = fh:read("*a")
        fh:close()
      end
    else
      png_bytes = res.stdout
    end
  end
  if plan.cleanup then
    plan.cleanup()
  end
  if not png_bytes or #png_bytes == 0 then
    local msg = vim.trim((res and res.stderr) or "")
    return nil, msg ~= "" and msg or "external image decoder failed"
  end
  return wrap_png_bytes(png_bytes, meta, max_dim)
end

--- Synchronous decode (hits LRU -> Rust FFI -> built-in PNG/BMP -> CLI wait).
function M.decode_sync(source, config)
  if not source then
    return nil, nil
  end
  local max_dim = max_decode_dim(config)
  local key = cache.image_key(source, max_dim)
  local cached = cache.get_image(key)
  if cached then
    return cached, nil
  end

  local rust_img = try_rust_decode(source, config, max_dim)
  if rust_img then
    cache.put_image(key, rust_img, config)
    return rust_img, nil
  end

  local bytes, read_err = read_source_bytes(source, config)
  if not bytes then
    return nil, read_err
  end
  local meta = source.image_meta or format.parse_header(bytes, source.path or source.image_path)
  local fmt = meta and meta.format or format.format_from_path(source.path or source.image_path)

  local builtin_img, builtin_err = try_builtin_decode(bytes, fmt, max_dim, config)
  if builtin_img then
    cache.put_image(key, builtin_img, config)
    return builtin_img, nil
  end
  if fmt == "png" and builtin_err and decoder_pref(config) == "builtin" then
    return nil, builtin_err
  end

  local plan, plan_err = build_cli_plan(source, bytes, fmt, max_dim, config)
  if not plan then
    return nil, plan_err or builtin_err or "unsupported image format"
  end
  if not vim.system then
    if plan.cleanup then
      plan.cleanup()
    end
    return nil, "vim.system unavailable"
  end
  local res = vim.system(plan.cmd, { text = false, timeout = 15000 }):wait()
  local img, err = finish_cli_result(plan, res, meta, max_dim)
  if img then
    cache.put_image(key, img, config)
  end
  return img, err
end

--- Asynchronous decode with cancellation token. Calls `cb(img, err)` on the
--- main loop. Fast paths (LRU, Rust FFI, built-in PNG/BMP) resolve immediately
--- without spawning a subprocess; CLI decoders run non-blocking via vim.system.
function M.decode_async(source, config, cb)
  if not source then
    cb(nil, nil)
    return { cancel = function() end }
  end
  local max_dim = max_decode_dim(config)
  local key = cache.image_key(source, max_dim)
  local cached = cache.get_image(key)
  if cached then
    cb(cached, nil)
    return { cancel = function() end }
  end

  local rust_img = try_rust_decode(source, config, max_dim)
  if rust_img then
    cache.put_image(key, rust_img, config)
    cb(rust_img, nil)
    return { cancel = function() end }
  end

  local bytes, read_err = read_source_bytes(source, config)
  if not bytes then
    cb(nil, read_err)
    return { cancel = function() end }
  end
  local meta = source.image_meta or format.parse_header(bytes, source.path or source.image_path)
  local fmt = meta and meta.format or format.format_from_path(source.path or source.image_path)

  local builtin_img, builtin_err = try_builtin_decode(bytes, fmt, max_dim, config)
  if builtin_img then
    cache.put_image(key, builtin_img, config)
    cb(builtin_img, nil)
    return { cancel = function() end }
  end

  local plan, plan_err = build_cli_plan(source, bytes, fmt, max_dim, config)
  if not plan then
    cb(nil, plan_err or builtin_err or "unsupported image format")
    return { cancel = function() end }
  end
  if not vim.system then
    if plan.cleanup then
      plan.cleanup()
    end
    cb(nil, "vim.system unavailable")
    return { cancel = function() end }
  end

  local cancelled = false
  local handle = vim.system(plan.cmd, { text = false, timeout = 15000 }, function(res)
    vim.schedule(function()
      if cancelled then
        if plan.cleanup then
          plan.cleanup()
        end
        return
      end
      local img, err = finish_cli_result(plan, res, meta, max_dim)
      if img then
        cache.put_image(key, img, config)
      end
      cb(img, err)
    end)
  end)

  return {
    cancel = function()
      cancelled = true
      if handle then
        pcall(function()
          handle:kill("sigterm")
        end)
      end
    end,
  }
end

function M.can_decode_svg(config)
  if format.svg_mode(config) == "off" then
    return false
  end
  local api = native.get()
  if api and api.image_decode_bytes then
    -- Rust library may have SVG enabled; CLI fallbacks also cover it.
    if has_exe("resvg") or has_exe("rsvg-convert") or has_exe("magick") or has_exe("convert") then
      return true
    end
  end
  return has_exe("resvg") or has_exe("rsvg-convert") or has_exe("magick") or has_exe("convert")
end

M._reset_exe_cache = function()
  exe_cache = {}
end

return M
