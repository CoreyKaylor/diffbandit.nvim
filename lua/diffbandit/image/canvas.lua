-- Kitty Unicode-placeholder (U=1) canvas float and Telemetry/Mode HUD bar
-- for Visual Image Diffing.
--
-- Covers the diff viewport [left_edge .. right_edge] with a single borderless,
-- non-focusable zindex=1 float so popup modals (g? key help, PR modals,
-- pickers) layer cleanly on top without tearing or window-topology churn.
local color = require("diffbandit.kitty.color")
local compose = require("diffbandit.image.compose")
local detect = require("diffbandit.kitty.detect")
local format = require("diffbandit.image.format")
local kitty_canvas = require("diffbandit.kitty.canvas")
local protocol = require("diffbandit.kitty.protocol")
local winbar = require("diffbandit.util.winbar")
local zlib = require("diffbandit.kitty.zlib")

local M = {}

local hud_ns = vim.api.nvim_create_namespace("DiffBanditImageHud")

local function hl_rgb(name, field, fallback)
  local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
  local v = ok and hl and hl[field] or nil
  if type(v) == "number" then
    return { math.floor(v / 65536) % 256, math.floor(v / 256) % 256, v % 256 }
  end
  return fallback
end

local function close_win(win)
  if win and vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_win_close, win, true)
  end
end

local function delete_buf(buf)
  if buf and vim.api.nvim_buf_is_valid(buf) then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
end

local function place_float(win, cfg_key, buf, cfg, hl)
  local key = table.concat({ cfg.row, cfg.col, cfg.width, cfg.height }, ":")
  if win and vim.api.nvim_win_is_valid(win) then
    if cfg_key ~= key then
      pcall(vim.api.nvim_win_set_config, win, cfg)
    end
    return win, key
  end
  local open_cfg = vim.tbl_extend("force", cfg, {
    style = "minimal",
    noautocmd = true,
    mouse = false,
  })
  local ok, new_win = pcall(vim.api.nvim_open_win, buf, false, open_cfg)
  if not ok then
    open_cfg.mouse = nil
    ok, new_win = pcall(vim.api.nvim_open_win, buf, false, open_cfg)
  end
  if not ok then
    return nil, nil
  end
  vim.wo[new_win].winhighlight = table.concat({
    "Normal:" .. hl, "NormalNC:" .. hl, "NormalFloat:" .. hl, "EndOfBuffer:" .. hl,
  }, ",")
  vim.wo[new_win].wrap = false
  vim.wo[new_win].cursorline = false
  vim.wo[new_win].winblend = 0
  vim.wo[new_win].fillchars = "eob: "
  return new_win, key
end

local function valid_win(w)
  return w and vim.api.nvim_win_is_valid(w)
end

--- Compute the screen rectangle of the diff viewport owned by `host`
--- (supports both 2-way Session and 3-way Merge hosts).
function M.viewport_rect(host, config)
  if not host or host.disposed then
    return nil
  end
  local anchor_win = valid_win(host.left_win) and host.left_win
    or (valid_win(host.right_win) and host.right_win)
    or (valid_win(host.result_win) and host.result_win)
    or nil
  if not anchor_win then
    return nil
  end
  if vim.api.nvim_win_get_tabpage(anchor_win) ~= vim.api.nvim_get_current_tabpage() then
    return nil
  end

  local candidates = {
    host.left_overview_win,
    host.left_win,
    host.left_num_win,
    host.connector_win,
    host.right_num_win,
    host.right_win,
    host.right_overview_win,
    host.local_overview_win,
    host.local_win,
    host.result_win,
    host.remote_win,
    host.remote_overview_win,
  }
  local min_col, max_col = math.huge, -1
  for _, w in ipairs(candidates) do
    if valid_win(w) then
      local pos = vim.api.nvim_win_get_position(w)
      local c0 = pos[2]
      local c1 = c0 + vim.api.nvim_win_get_width(w) - 1
      if c0 < min_col then min_col = c0 end
      if c1 > max_col then max_col = c1 end
    end
  end
  if min_col > max_col then
    return nil
  end

  local pos = vim.api.nvim_win_get_position(anchor_win)
  local top_row = pos[1] + winbar.rows(anchor_win)
  local total_h = vim.fn.winheight(anchor_win)
  local cols = math.min(max_col - min_col + 1, protocol.MAX_INDEX + 1)
  if cols < 4 or total_h < 2 then
    return nil
  end

  local show_hud = format.image_config(config).hud ~= false and total_h >= 5
  local hud_rows = show_hud and (total_h >= 8 and 2 or 1) or 0
  local img_rows = math.min(math.max(1, total_h - hud_rows), protocol.MAX_INDEX + 1)

  return {
    row = top_row,
    col = min_col,
    cols = cols,
    rows = img_rows,
    hud_rows = hud_rows,
    hud_row = top_row + img_rows,
    total_rows = total_h,
  }
end

local function ensure_canvas_buf(st)
  if st.float_buf and vim.api.nvim_buf_is_valid(st.float_buf) then
    return st.float_buf
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].swapfile = false
  vim.bo[buf].undolevels = -1
  st.float_buf = buf
  st.float_lines_key = nil
  return buf
end

local function set_placeholder_lines(st, buf, cols, rows)
  local key = cols .. "x" .. rows
  if st.float_lines_key == key then
    return
  end
  local lines = {}
  for r = 0, rows - 1 do
    lines[r + 1] = protocol.placeholder_run(r, 0, cols) or ""
  end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  st.float_lines_key = key
end

local function ensure_image_hl(st)
  local ok_bg, norm = pcall(vim.api.nvim_get_hl, 0, { name = "Normal", link = false })
  local bg = ok_bg and norm and norm.bg or nil
  local ok, cur = pcall(vim.api.nvim_get_hl, 0, { name = st.hl, link = false })
  if ok and cur and cur.fg == st.id and cur.bg == bg then
    return
  end
  vim.api.nvim_set_hl(0, st.hl, { fg = protocol.id_to_hex(st.id), bg = bg })
end

local function capped_cell(cell, cols, rows, config)
  local w, h = math.max(1, cell.w or 10), math.max(1, cell.h or 20)
  local img_cfg = format.image_config(config)
  local kitty_cfg = ((config or {}).ui or {}).kitty or {}
  local max_px = tonumber(img_cfg.max_image_px) or tonumber(kitty_cfg.max_image_px) or 8000000
  local area = cols * w * rows * h
  if area > max_px and area > 0 then
    local scale = math.sqrt(max_px / area)
    w = math.max(1, math.floor(w * scale))
    h = math.max(1, math.floor(h * scale))
  end
  return w, h
end

local function build_palette(config)
  local dark = vim.o.background ~= "light"
  local theme_bg = hl_rgb("Normal", "bg", dark and { 30, 30, 46 } or { 239, 241, 245 })
  local divider = hl_rgb("DiffBanditSplit", "fg", dark and { 69, 71, 90 } or { 188, 192, 204 })
  local add_c = hl_rgb("DiffBanditConnectorAddLine", "fg", { 166, 227, 161 })
  local del_c = hl_rgb("DiffBanditConnectorDeleteLine", "fg", { 137, 180, 250 })
  local chg_c = hl_rgb("DiffBanditConnectorChangeLine", "fg", { 244, 63, 148 })
  local accent = hl_rgb("DiffBanditStatusAccent", "fg", { 249, 226, 175 })
  return {
    theme_bg = theme_bg,
    divider_color = divider,
    curtain_color = accent,
    add_color = add_c,
    delete_color = del_c,
    change_color = { 244, 63, 148 },
    active_box_color = accent,
    inactive_box_color = chg_c,
    loupe_color = accent,
  }
end

local function transmit_rgba(config, st, bytes, width, height, cols, rows)
  local medium = detect.transmission(config)
  local chunks
  if medium == "file" then
    local path = detect.temp_path("img-" .. tostring(st.id))
    local fh = io.open(path, "wb")
    if fh then
      fh:write(bytes)
      fh:close()
      st.files[#st.files + 1] = path
      if #st.files > 6 then
        pcall(os.remove, table.remove(st.files, 1))
      end
      chunks = protocol.transmit({
        id = st.id,
        width = width,
        height = height,
        cols = cols,
        rows = rows,
        medium = "t",
        path = path,
        quiet = 1,
      })
    end
  end
  if not chunks then
    local kitty_cfg = ((config or {}).ui or {}).kitty or {}
    local payload, compressed = bytes, false
    if kitty_cfg.compress ~= false then
      local z = zlib.compress(bytes, 1)
      if z and #z < #bytes then
        payload, compressed = z, true
      end
    end
    chunks = protocol.transmit({
      id = st.id,
      width = width,
      height = height,
      cols = cols,
      rows = rows,
      medium = "d",
      data = payload,
      compressed = compressed,
      quiet = 1,
    })
  end
  local grid = cols .. "x" .. rows
  if st.placed_grid and st.placed_grid ~= grid then
    table.insert(chunks, 1, protocol.delete(st.id))
  end
  st.placed_grid = grid
  st.transmits = (st.transmits or 0) + 1
  local ok = detect.send(chunks)
  detect.note_transmit()
  return ok
end

local function render_hud(ctrl, rect)
  if rect.hud_rows < 1 then
    close_win(ctrl._hud_win)
    ctrl._hud_win = nil
    ctrl._hud_cfg_key = nil
    return
  end
  if not (ctrl._hud_buf and vim.api.nvim_buf_is_valid(ctrl._hud_buf)) then
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].swapfile = false
    vim.bo[buf].undolevels = -1
    ctrl._hud_buf = buf
  end

  local lines, marks = ctrl:build_hud_lines(rect.cols, rect.hud_rows)
  vim.bo[ctrl._hud_buf].modifiable = true
  vim.api.nvim_buf_set_lines(ctrl._hud_buf, 0, -1, false, lines)
  vim.bo[ctrl._hud_buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(ctrl._hud_buf, hud_ns, 0, -1)
  for _, m in ipairs(marks or {}) do
    pcall(vim.api.nvim_buf_set_extmark, ctrl._hud_buf, hud_ns, m.row, m.col, {
      end_col = m.end_col,
      hl_group = m.hl,
      priority = 200,
    })
  end

  ctrl._hud_win, ctrl._hud_cfg_key = place_float(ctrl._hud_win, ctrl._hud_cfg_key, ctrl._hud_buf, {
    relative = "editor",
    row = rect.hud_row,
    col = rect.col,
    width = rect.cols,
    height = rect.hud_rows,
    focusable = false,
    zindex = 2,
    border = "none",
  }, "DiffBanditStatus")
end

--- Paint a plain status message over the canvas area (e.g. while async CLI
--- decoding is in flight or when a decoder error occurs).
function M.paint_message(ctrl, text_lines)
  local rect = M.viewport_rect(ctrl.host, ctrl.config)
  if not rect then
    return false
  end
  ctrl._last_rect = rect
  if ctrl._kitty_state then
    close_win(ctrl._kitty_state.float_win)
    ctrl._kitty_state.float_win = nil
    ctrl._kitty_state.float_cfg_key = nil
  end
  if not (ctrl._msg_buf and vim.api.nvim_buf_is_valid(ctrl._msg_buf)) then
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].swapfile = false
    vim.bo[buf].undolevels = -1
    ctrl._msg_buf = buf
  end
  local pad_top = math.max(0, math.floor((rect.rows - #text_lines) / 2))
  local lines = {}
  for _ = 1, pad_top do
    lines[#lines + 1] = ""
  end
  for _, line in ipairs(text_lines) do
    local pad_l = math.max(0, math.floor((rect.cols - vim.fn.strdisplaywidth(line)) / 2))
    lines[#lines + 1] = string.rep(" ", pad_l) .. line
  end
  vim.bo[ctrl._msg_buf].modifiable = true
  vim.api.nvim_buf_set_lines(ctrl._msg_buf, 0, -1, false, lines)
  vim.bo[ctrl._msg_buf].modifiable = false

  ctrl._msg_win, ctrl._msg_cfg_key = place_float(ctrl._msg_win, ctrl._msg_cfg_key, ctrl._msg_buf, {
    relative = "editor",
    row = rect.row,
    col = rect.col,
    width = rect.cols,
    height = rect.rows,
    focusable = false,
    zindex = 1,
    border = "none",
  }, "DiffBanditStatus")
  render_hud(ctrl, rect)
  return true
end

--- Paint the composited visual image diff into the Kitty U=1 float + HUD.
function M.paint(ctrl)
  local rect = M.viewport_rect(ctrl.host, ctrl.config)
  if not rect then
    M.hide(ctrl)
    return false
  end
  ctrl._last_rect = rect
  if ctrl._msg_win then
    close_win(ctrl._msg_win)
    ctrl._msg_win = nil
    ctrl._msg_cfg_key = nil
  end

  local st = ctrl._kitty_state
  if not st then
    st = kitty_canvas.new_state()
    ctrl._kitty_state = st
  end
  ensure_image_hl(st)

  local cell = detect.cell_size(ctrl.config)
  local cw, ch = capped_cell(cell, rect.cols, rect.rows, ctrl.config)
  local space = color.image_colorspace(ctrl.config)
  local pal = build_palette(ctrl.config)
  local spec = ctrl:compose_spec(rect.cols, rect.rows, cw, ch, pal, space == "display-p3")
  local key = ctrl:render_key(rect.cols, rect.rows, cw, ch, space, pal)

  if key ~= st.last_key then
    local medium = detect.transmission(ctrl.config)
    local kitty_cfg = ((ctrl.config or {}).ui or {}).kitty or {}
    local sent_native = false
    if medium == "direct" then
      local wire = compose.render_kitty_native(
        ctrl.left_img,
        ctrl.right_img,
        ctrl.diff_result,
        spec,
        st.id,
        kitty_cfg.compress ~= false,
        detect.passthrough() == "tmux"
      )
      if wire then
        local grid = rect.cols .. "x" .. rect.rows
        if st.placed_grid and st.placed_grid ~= grid then
          detect.send(protocol.delete(st.id))
        end
        st.placed_grid = grid
        st.transmits = (st.transmits or 0) + 1
        detect.send_raw(wire)
        detect.note_transmit()
        sent_native = true
      end
    end

    local rects
    if not sent_native then
      local bytes, w_px, h_px, r = compose.render_rgba(ctrl.left_img, ctrl.right_img, ctrl.diff_result, spec)
      rects = r
      transmit_rgba(ctrl.config, st, bytes, w_px, h_px, rect.cols, rect.rows)
    else
      local d = ctrl.diff_result
      local img_cw = (d and d.canvas_w) or math.max(1, ctrl.left_img and ctrl.left_img.width or 0, ctrl.right_img and ctrl.right_img.width or 0)
      local img_ch = (d and d.canvas_h) or math.max(1, ctrl.left_img and ctrl.left_img.height or 0, ctrl.right_img and ctrl.right_img.height or 0)
      rects = compose.compute_rects(rect.cols * cw, rect.rows * ch, img_cw, img_ch, spec)
    end
    ctrl._last_compose_rects = rects
    ctrl._last_cell_px = { w = cw, h = ch }
    st.last_key = key
  end

  local buf = ensure_canvas_buf(st)
  set_placeholder_lines(st, buf, rect.cols, rect.rows)
  st.float_win, st.float_cfg_key = place_float(st.float_win, st.float_cfg_key, buf, {
    relative = "editor",
    row = rect.row,
    col = rect.col,
    width = rect.cols,
    height = rect.rows,
    focusable = false,
    zindex = 1,
    border = "none",
  }, st.hl)
  render_hud(ctrl, rect)
  return true
end

function M.invalidate(ctrl)
  if ctrl and ctrl._kitty_state then
    ctrl._kitty_state.last_key = nil
  end
end

function M.hide(ctrl)
  if not ctrl then
    return
  end
  if ctrl._kitty_state then
    close_win(ctrl._kitty_state.float_win)
    ctrl._kitty_state.float_win = nil
    ctrl._kitty_state.float_cfg_key = nil
  end
  close_win(ctrl._hud_win)
  ctrl._hud_win = nil
  ctrl._hud_cfg_key = nil
  close_win(ctrl._msg_win)
  ctrl._msg_win = nil
  ctrl._msg_cfg_key = nil
end

function M.destroy(ctrl)
  if not ctrl then
    return
  end
  M.hide(ctrl)
  if ctrl._kitty_state then
    kitty_canvas.destroy_state(ctrl._kitty_state)
    ctrl._kitty_state = nil
  end
  delete_buf(ctrl._hud_buf)
  ctrl._hud_buf = nil
  delete_buf(ctrl._msg_buf)
  ctrl._msg_buf = nil
end

return M
