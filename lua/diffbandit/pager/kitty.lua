-- Thin Kitty graphics transport adapter for DiffBandit's Lazygit / CLI pager.
--
-- Reuses `diffbandit.kitty.{canvas,detect,protocol,tmux,zlib}`,
-- `diffbandit.connector.{curves,width}`, and `diffbandit.image.*` directly so
-- there is zero duplicated rasterization, palette encoding, or TTY cell sizing.
--
-- The only pager-specific logic here is:
--   1. Locating the outer host terminal TTY when running under Lazygit's child
--      sub-PTY or pipe (while strictly refusing to leak APC sequences to an
--      ancestor terminal during ordinary piped/headless invocations).
--   2. Chunking static diffs into `protocol.MAX_INDEX + 1` vertical bands and
--      flushing APC transmissions out-of-band before writing `U+10EEEE` cells.

local connector_width = require("diffbandit.connector.width")
local curves = require("diffbandit.connector.curves")
local detect = require("diffbandit.kitty.detect")
local image_compose = require("diffbandit.image.compose")
local image_diff = require("diffbandit.image.diff")
local image_format = require("diffbandit.image.format")
local image_png = require("diffbandit.image.png")
local kitty_canvas = require("diffbandit.kitty.canvas")
local native = require("diffbandit.native")
local protocol = require("diffbandit.kitty.protocol")
local tmux = require("diffbandit.kitty.tmux")
local zlib = require("diffbandit.kitty.zlib")

local M = {}

M.SLOT_BASE = 0xDB4000
M.MAX_SLOTS = 250

local KITTY_TERM_PROGRAMS = {
  rex = true,
  ghostty = true,
  kitty = true,
}

local function is_tty_path(p)
  if type(p) ~= "string" then
    return false
  end
  return p:sub(1, 9) == "/dev/pts/" or p:sub(1, 9) == "/dev/ttys" or p:match("^/dev/tty%w+$") ~= nil
end

local function readlink(path)
  local uv = vim and (vim.uv or vim.loop)
  if uv and uv.fs_readlink then
    local ok, target = pcall(uv.fs_readlink, path)
    if ok and type(target) == "string" and target ~= "" then
      return target
    end
  end
  return nil
end

--- Walk ancestor PIDs on Linux (`/proc`) to locate the host terminal TTY and
--- detect whether an ancestor process is `lazygit`.
local function inspect_ancestors_linux(own_stdout)
  local pid = vim and vim.fn and vim.fn.getpid and vim.fn.getpid()
  if not pid then
    return own_stdout, false
  end
  local seen = {}
  local cur = pid
  local outer_tty = nil
  local under_lazygit = false
  while cur and cur > 1 and not seen[cur] do
    seen[cur] = true
    local stat_fh = io.open("/proc/" .. cur .. "/stat", "r")
    if not stat_fh then
      break
    end
    local stat = stat_fh:read("*a") or ""
    stat_fh:close()
    local lparen = stat:find("(", 1, true)
    local rparen = stat:match(".*()%)")
    if not lparen or not rparen then
      break
    end
    local comm = stat:sub(lparen + 1, rparen - 1):lower()
    if comm == "lazygit" then
      under_lazygit = true
    end
    local ppid = tonumber(stat:sub(rparen + 2):match("^%S+%s+(%d+)"))
    if not outer_tty then
      for _, fd in ipairs({ 1, 0, 2 }) do
        local target = readlink("/proc/" .. cur .. "/fd/" .. fd)
        if is_tty_path(target) and (not own_stdout or target ~= own_stdout) then
          outer_tty = target
          break
        end
      end
    end
    cur = ppid
  end
  return outer_tty or own_stdout, under_lazygit
end

--- Walk ancestor PIDs on macOS using `ps` to locate the host terminal TTY and
--- detect whether an ancestor process is `lazygit`.
local function inspect_ancestors_darwin(own_stdout)
  if not (vim and vim.system) then
    return own_stdout, false
  end
  local pid = vim.fn and vim.fn.getpid and vim.fn.getpid()
  if not pid then
    return own_stdout, false
  end
  local seen = {}
  local cur = pid
  local outer_tty = nil
  local under_lazygit = false
  while cur and cur > 1 and not seen[cur] do
    seen[cur] = true
    local res = vim.system({ "ps", "-o", "ppid=,tty=,comm=", "-p", tostring(cur) }, { text = true, timeout = 300 }):wait()
    if not res or res.code ~= 0 then
      break
    end
    local ppid_s, tty_s, comm = (res.stdout or ""):match("^%s*(%d+)%s+(%S+)%s*(.*)$")
    if comm and comm:lower():find("lazygit", 1, true) then
      under_lazygit = true
    end
    if not outer_tty and tty_s and tty_s ~= "??" and tty_s ~= "?" then
      local full = tty_s:sub(1, 5) == "/dev/" and tty_s or ("/dev/" .. tty_s)
      if is_tty_path(full) and (not own_stdout or full ~= own_stdout) then
        outer_tty = full
      end
    end
    cur = tonumber(ppid_s)
  end
  return outer_tty or own_stdout, under_lazygit
end

--- Return the writable host terminal TTY path, or `nil` when output should stay
--- pure cells. In `auto` mode (`allow_non_tty == false`), requires EITHER stdout
--- (fd 1) to be a TTY (interactive shell or Lazygit sub-PTY) OR an ancestor
--- `lazygit` process (Lazygit piped `stdinFilter`), so ordinary piped/headless
--- runs never leak APC commands to an unrelated ancestor terminal.
function M.find_host_tty(allow_non_tty)
  local own_stdout = detect.tty_for_fd(1)
  local is_mac = (vim and vim.fn and vim.fn.has and vim.fn.has("mac") == 1)
  local candidate, under_lazygit = is_mac
    and inspect_ancestors_darwin(own_stdout)
    or inspect_ancestors_linux(own_stdout)

  if not own_stdout and not under_lazygit and not allow_non_tty then
    return nil
  end
  if candidate then
    local fh = io.open(candidate, "wb")
    if fh then
      fh:close()
      return candidate
    end
  end
  if allow_non_tty then
    local fh = io.open("/dev/tty", "wb")
    if fh then
      fh:close()
      return "/dev/tty"
    end
  end
  return nil
end

--- Detect whether the terminal environment supports Kitty Unicode placeholders.
function M.env_supports_kitty(env)
  env = env or (vim and vim.env) or {}
  local tp = (env.TERM_PROGRAM or ""):lower()
  if KITTY_TERM_PROGRAMS[tp] == true then
    return true
  end
  if (env.REX_BLOCK or "") ~= "" or (env.KITTY_WINDOW_ID or "") ~= "" or (env.GHOSTTY_RESOURCES_DIR or "") ~= "" then
    return true
  end
  local term = (env.TERM or ""):lower()
  return term:find("kitty", 1, true) ~= nil or term:find("ghostty", 1, true) ~= nil
end

--- Create a Kitty graphics session for one pager / ext-diff invocation, or
--- return `nil` when cell rendering should be used.
function M.create_session(mode, opts)
  opts = opts or {}
  local env = opts.env or (vim and vim.env) or {}
  if mode == "cells" then
    return nil
  end
  if mode == "auto" and not M.env_supports_kitty(env) then
    return nil
  end
  local sink = opts.sink
  local tty_path = opts.tty_path
  local cell = opts.cell
  if not sink then
    tty_path = tty_path or M.find_host_tty(mode == "kitty")
    if not tty_path then
      return nil
    end
    cell = cell or detect.measure_cell_at(tty_path) or { w = 20, h = 40, estimated = true }
  else
    cell = cell or { w = 20, h = 40 }
  end

  local divider_px = connector_width.kitty_divider_px({}, cell)
  local curve_cols = math.max(1, math.ceil(divider_px / cell.w - 1e-9))
  local use_tmux = (env.TMUX or "") ~= "" and opts.tmux ~= false

  return {
    tty_path = tty_path,
    sink = sink,
    cell = cell,
    core_w = curve_cols,
    cols = curve_cols + 2,
    use_tmux = use_tmux,
    slot = 0,
    wire_parts = {},
  }
end

local function next_image_id(session)
  session.slot = (session.slot % M.MAX_SLOTS) + 1
  return M.SLOT_BASE + session.slot
end

local function placeholder_rows_for_id(id, cols, rows)
  local r_id = math.floor(id / 65536) % 256
  local g_id = math.floor(id / 256) % 256
  local b_id = id % 256
  local fg = string.format("\27[0;38;2;%d;%d;%dm", r_id, g_id, b_id)
  local blank = string.rep(" ", cols)
  local out = {}
  for r = 0, rows - 1 do
    local run = protocol.placeholder_run(r, 0, cols) or blank
    out[r + 1] = fg .. run .. "\27[0m"
  end
  return out
end

--- Build placeholder strings (`per_row[1..total_rows]`) for a diff section
--- using DiffBandit's shared Bezier ribbon pipeline (`curves` + `kitty.canvas`).
function M.render_placeholders(session, paths, total_rows, theme, moves)
  local per_row = {}
  local cols = session.cols
  local max_rows = protocol.MAX_INDEX + 1
  local blank = string.rep(" ", cols)

  local palette, _, is_p3 = kitty_canvas.encode_palette({
    add = { fill = theme.add_bg, border = theme.add_stroke or theme.add_bg },
    delete = { fill = theme.delete_bg, border = theme.delete_stroke or theme.delete_bg },
    change = { fill = theme.change_bg, border = theme.change_stroke or theme.change_bg },
    move = { fill = theme.move_bg, border = theme.move_stroke or theme.move_bg },
  }, {})

  local cell = session.cell
  if cell.w < 14 and cell.h < 28 then
    cell = { w = cell.w * 2, h = cell.h * 2 }
  end

  local band_start = 1
  while band_start <= total_rows do
    local band_rows = math.min(max_rows, total_rows - band_start + 1)
    local ribbons = curves.ribbons(paths, {
      left_topline = band_start,
      right_topline = band_start,
      rows = band_rows,
      active_chunk = nil,
      mirror = false,
      moves = moves or {},
      inactive_move_alpha = 0.55,
    })
    if #ribbons == 0 then
      for r = 0, band_rows - 1 do
        per_row[band_start + r] = blank
      end
    else
      local id = next_image_id(session)
      session.wire_parts[#session.wire_parts + 1] = kitty_canvas.render_ribbons_wire(ribbons, {
        cols = cols,
        rows = band_rows,
        cell = cell,
        id = id,
        palette = palette,
        insertion_line = { thickness = 1 / 11, offset = 1 / 14 },
        display_p3 = is_p3,
        delete_before = true,
        quiet = 2,
        use_tmux = session.use_tmux,
      })
      local rows_out = placeholder_rows_for_id(id, cols, band_rows)
      for r = 1, band_rows do
        per_row[band_start + r - 1] = rows_out[r]
      end
    end
    band_start = band_start + band_rows
  end

  return per_row
end

local function decode_image_sync(bytes, path)
  if not bytes or #bytes == 0 then
    return nil
  end
  local fmt = image_format.detect_bytes(bytes) or image_format.format_from_path(path)
  local api = native.get()
  if api and api.image_decode_bytes then
    local img = api.image_decode_bytes(bytes, fmt, 2048)
    if img then
      return img
    end
  end
  if fmt == "png" then
    return image_png.decode_png(bytes, 2048)
  elseif fmt == "bmp" then
    return image_png.decode_bmp(bytes, 2048)
  end
  return nil
end

--- Render a side-by-side Kitty visual image diff for `ext-diff` when both/either
--- file is a supported raster image. Returns `{ rows = {...}, summary = "..." }`
--- or `nil` if decoding fails.
function M.render_image_diff(session, left_bytes, right_bytes, path, width, theme_name, theme)
  local left_img = decode_image_sync(left_bytes, path)
  local right_img = decode_image_sync(right_bytes, path)
  if not left_img and not right_img then
    return nil
  end

  local analysis = image_diff.analyze(left_img, right_img, { anchor = "center", threshold = 0.1 })
  local cols = math.max(20, math.min(width, protocol.MAX_INDEX + 1))
  local cw, ch = session.cell.w, session.cell.h
  local img_w = math.max(left_img and left_img.width or 1, right_img and right_img.width or 1)
  local img_h = math.max(left_img and left_img.height or 1, right_img and right_img.height or 1)
  local aspect_rows = math.ceil(((cols * cw * 0.48) * (img_h / math.max(1, img_w))) / math.max(1, ch))
  local rows = math.max(6, math.min(22, aspect_rows))

  local _, _, is_p3 = kitty_canvas.encode_palette({}, {})
  local spec = {
    mode = "side-by-side",
    cols = cols,
    rows = rows,
    cell_w = cw,
    cell_h = ch,
    backdrop = theme_name == "light" and "checker-light" or "checker-dark",
    anchor = "center",
    palette = {
      theme_bg = theme.normal_bg,
      divider_color = theme.border_fg,
    },
    show_boxes = true,
    display_p3 = is_p3,
  }
  local id = next_image_id(session)
  local del_cmd = protocol.delete(id)
  if session.use_tmux then
    del_cmd = tmux.wrap(del_cmd)
  end

  local wire = image_compose.render_kitty_native(left_img, right_img, analysis, spec, id, true, session.use_tmux)
  if wire then
    wire = del_cmd .. wire
  else
    local bytes, w_px, h_px = image_compose.render_rgba(left_img, right_img, analysis, spec)
    if not bytes or w_px <= 0 or h_px <= 0 then
      return nil
    end
    local payload, compressed = bytes, false
    local z = zlib.compress(bytes, 1)
    if z and #z < #bytes then
      payload, compressed = z, true
    end
    local chunks = protocol.transmit({
      id = id,
      width = w_px,
      height = h_px,
      cols = cols,
      rows = rows,
      medium = "d",
      data = payload,
      compressed = compressed,
      quiet = 2,
    })
    wire = del_cmd .. (session.use_tmux and tmux.wrap_all(chunks) or table.concat(chunks))
  end

  session.wire_parts[#session.wire_parts + 1] = wire
  local ldim = left_img and string.format("%d×%d", left_img.width, left_img.height) or "none"
  local rdim = right_img and string.format("%d×%d", right_img.width, right_img.height) or "none"
  local summary = string.format("Image diff: %s → %s · %.2f%% changed · %d %s",
    ldim, rdim, (analysis.changed_ratio or 0) * 100,
    #(analysis.regions or {}), (#(analysis.regions or {}) == 1) and "region" or "regions")

  return {
    rows = placeholder_rows_for_id(id, cols, rows),
    summary = summary,
  }
end

--- Flush all queued Kitty image transmissions to the host TTY (or test sink).
function M.flush(session)
  if not session or #(session.wire_parts or {}) == 0 then
    return true
  end
  local payload = table.concat(session.wire_parts)
  session.wire_parts = {}
  if session.sink then
    session.sink(payload)
    return true
  end
  if not session.tty_path then
    return false
  end
  local fh = io.open(session.tty_path, "wb")
  if not fh then
    return false
  end
  fh:write(payload)
  fh:flush()
  fh:close()
  return true
end

return M
