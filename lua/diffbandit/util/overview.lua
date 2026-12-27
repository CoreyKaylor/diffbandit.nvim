local config_mod = require("diffbandit.config")
local native = require("diffbandit.native")
local M = {}

local KIND_PRIORITY = {
  delete = 1,
  add = 2,
  change = 3,
}

local SIDE_KINDS = {
  left = {
    delete = true,
    change = true,
  },
  right = {
    add = true,
    change = true,
  },
}

local KIND_HIGHLIGHTS = {
  add = "DiffBanditOverviewAdd",
  delete = "DiffBanditOverviewDelete",
  change = "DiffBanditOverviewChange",
}

local function overview_config(config)
  return config_mod.section(config, "ui", "overview")
end

--- True when purrview.nvim is installed/loaded and replacing DiffBandit's
--- built-in overview sidecars. Never forces purrview to load when absent.
function M.replaced_by_purrview(config)
  local cfg = overview_config(config)
  if cfg.enabled == false or cfg.purrview == false then
    return false
  end
  if not (vim.g.loaded_purrview or package.loaded["purrview"] or package.loaded["purrview.integrations.diffbandit"]) then
    return false
  end
  local ok, integration = pcall(require, "purrview.integrations.diffbandit")
  if not (ok and type(integration) == "table" and type(integration.replaces_overview) == "function") then
    return false
  end
  local ok_rep, replaces = pcall(integration.replaces_overview)
  return ok_rep and replaces == true
end

function M.notify_purrview(session)
  local ok, integration = pcall(require, "purrview.integrations.diffbandit")
  if ok and type(integration) == "table" and type(integration.refresh_session) == "function" then
    pcall(integration.refresh_session, session)
  end
end

function M.enabled(config)
  if overview_config(config).enabled == false then
    return false
  end
  return not M.replaced_by_purrview(config)
end

function M.width(config)
  return math.max(1, tonumber(overview_config(config).width) or 1)
end

local function cursor_enabled(config)
  return overview_config(config).cursor ~= false
end

local function row_for_line(line, line_count, height)
  line_count = math.max(1, tonumber(line_count) or 1)
  height = math.max(1, tonumber(height) or 1)
  line = math.max(1, math.min(line_count, tonumber(line) or 1))
  return math.max(1, math.min(height, math.floor(((line - 1) * height) / line_count) + 1))
end

local function mark_for_meta(meta, side)
  if not meta or not SIDE_KINDS[side] or not SIDE_KINDS[side][meta.kind] then
    return nil
  end
  if side == "left" then
    if meta.left_index and not meta.filler_left then
      return meta.left_index
    end
  elseif side == "right" then
    if meta.right_index and not meta.filler_right then
      return meta.right_index
    end
  end
  return nil
end

function M.build_marks(view, side, current_chunk)
  local marks = {}
  for _, meta in ipairs((view or {}).line_meta or {}) do
    local line = mark_for_meta(meta, side)
    if line then
      marks[#marks + 1] = {
        line = line,
        kind = meta.kind,
        current = current_chunk and meta.chunk == current_chunk or false,
      }
    end
  end
  return marks
end

local function should_replace(existing, next_mark)
  if not existing then
    return true
  end
  if next_mark.current and not existing.current then
    return true
  end
  if existing.current and not next_mark.current then
    return false
  end
  return (KIND_PRIORITY[next_mark.kind] or 0) > (KIND_PRIORITY[existing.kind] or 0)
end

function M.project_marks(marks, line_count, height)
  local rows = {}
  for _, mark in ipairs(marks or {}) do
    local row = row_for_line(mark.line, line_count, height)
    if should_replace(rows[row], mark) then
      rows[row] = {
        kind = mark.kind,
        current = mark.current,
      }
    end
  end
  return rows
end

local function set_lines(buf, height, width)
  local lines = {}
  local text = string.rep(" ", math.max(1, width or 1))
  for i = 1, math.max(1, height or 1) do
    lines[i] = text
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
end

function M.render_side_with_marks(buf, namespace, marks, line_count, height, cursor_line, current_chunk, config)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return
  end

  local width = M.width(config)
  height = math.max(1, tonumber(height) or 1)
  set_lines(buf, height, width)
  vim.api.nvim_buf_clear_namespace(buf, namespace, 0, -1)

  for row = 1, height do
    vim.api.nvim_buf_add_highlight(buf, namespace, "DiffBanditOverviewContext", row - 1, 0, -1)
  end

  local rows = M.project_marks(marks, line_count, height)
  for row, mark in pairs(rows) do
    local hl = KIND_HIGHLIGHTS[mark.kind]
    if hl then
      vim.api.nvim_buf_add_highlight(buf, namespace, hl, row - 1, 0, -1)
    end
  end

  if cursor_enabled(config) and cursor_line then
    local cursor_row = row_for_line(cursor_line, line_count, height)
    vim.api.nvim_buf_set_extmark(buf, namespace, cursor_row - 1, 0, {
      end_row = cursor_row - 1,
      end_col = math.max(1, width),
      hl_group = "DiffBanditOverviewCursor",
      hl_mode = "combine",
      priority = 9000,
    })
  end
end

local function hl_rgb(name, field, fallback)
  local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
  local v = ok and hl and hl[field] or nil
  if type(v) == "number" then
    return { math.floor(v / 65536) % 256, math.floor(v / 256) % 256, v % 256 }
  end
  return fallback
end

local function mix_rgb(a, b, t)
  local inv = 1 - t
  return {
    math.floor(a[1] * inv + b[1] * t + 0.5),
    math.floor(a[2] * inv + b[2] * t + 0.5),
    math.floor(a[3] * inv + b[3] * t + 0.5),
  }
end

local function coalesce_marks(marks)
  local runs = {}
  for _, m in ipairs(marks or {}) do
    local line = tonumber(m.line)
    if line then
      local prev = runs[#runs]
      local active = m.current == true
      if prev and prev.kind == m.kind and prev.active == active
          and prev.start_line + prev.line_count == line then
        prev.line_count = prev.line_count + 1
      else
        runs[#runs + 1] = {
          kind = m.kind,
          start_line = line,
          line_count = 1,
          active = active,
        }
      end
    end
  end
  return runs
end

--- Render a pixel-resolution Kitty Graphics overview minimap via native Rust
--- FFI (`libdiffbandit_ffi`). Returns `true` when rendered, or `false` to fall
--- back to the pure-Lua cell overview (`render_side_with_marks`).
function M.render_side_kitty(host, slot, buf, namespace, marks, line_count, height, topline, cursor_line, config)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return false
  end
  if overview_config(config).kitty == false then
    return false
  end
  local api = native.get()
  if not (api and api.render_minimap_rgba) then
    return false
  end

  local kitty_canvas = require("diffbandit.kitty.canvas")
  local kitty_color = require("diffbandit.kitty.color")
  local detect = require("diffbandit.kitty.detect")
  local protocol = require("diffbandit.kitty.protocol")
  local zlib = require("diffbandit.kitty.zlib")

  local cols = M.width(config)
  local rows = math.min(math.max(1, tonumber(height) or 1), protocol.MAX_INDEX + 1)
  local total = math.max(1, tonumber(line_count) or 1)
  local cell = detect.cell_size(config)
  local cw, ch = math.max(1, cell.w or 10), math.max(1, cell.h or 20)
  local space = kitty_color.image_colorspace(config)

  local normal_fg = hl_rgb("Normal", "fg", { 205, 214, 244 })
  local add_bg = hl_rgb("DiffBanditOverviewAdd", "bg", { 43, 89, 66 })
  local del_bg = hl_rgb("DiffBanditOverviewDelete", "bg", { 94, 46, 61 })
  local chg_bg = hl_rgb("DiffBanditOverviewChange", "bg", { 42, 67, 101 })
  local palette = {
    add = mix_rgb(add_bg, { 166, 227, 161 }, 0.45),
    delete = mix_rgb(del_bg, { 243, 139, 168 }, 0.45),
    change = mix_rgb(chg_bg, { 137, 180, 250 }, 0.45),
    active_border = hl_rgb("DiffBanditOverviewCursor", "fg", { 249, 226, 175 }),
    viewport_fill = normal_fg,
    viewport_border = hl_rgb("LineNr", "fg", { 127, 132, 156 }),
    cursor = hl_rgb("DiffBanditOverviewCursor", "fg", { 245, 224, 220 }),
  }

  local runs = coalesce_marks(marks)
  local run_parts = {}
  for i, r in ipairs(runs) do
    run_parts[i] = string.format("%s:%d:%d:%d", r.kind:sub(1, 1), r.start_line, r.line_count, r.active and 1 or 0)
  end
  local cur = cursor_enabled(config) and cursor_line or 0
  local top = math.max(1, tonumber(topline) or 1)
  local pal_key = table.concat({
    space,
    table.concat(palette.add, ","),
    table.concat(palette.delete, ","),
    table.concat(palette.change, ","),
    table.concat(palette.cursor, ","),
  }, ";")
  local key = table.concat({
    cols, rows, cw, ch, total, top, cur, pal_key, table.concat(run_parts, ","),
  }, "|")

  host.kitty_states = host.kitty_states or {}
  local st = host.kitty_states[slot]
  if not st then
    st = kitty_canvas.new_state()
    host.kitty_states[slot] = st
  end

  local ok_bg, ctx_hl = pcall(vim.api.nvim_get_hl, 0, { name = "DiffBanditOverviewContext", link = false })
  local bg = ok_bg and ctx_hl and ctx_hl.bg or nil
  local ok_hl, cur_hl = pcall(vim.api.nvim_get_hl, 0, { name = st.hl, link = false })
  if not (ok_hl and cur_hl and cur_hl.fg == st.id and cur_hl.bg == bg) then
    vim.api.nvim_set_hl(0, st.hl, { fg = protocol.id_to_hex(st.id), bg = bg })
  end

  if key ~= st.last_key then
    local bytes, width_px, height_px = api.render_minimap_rgba(runs, {
      cols = cols,
      rows = rows,
      cell_w = cw,
      cell_h = ch,
      total_lines = total,
      viewport_top = top,
      viewport_lines = rows,
      cursor_line = cur,
      palette = palette,
      display_p3 = space == "display-p3",
    })
    if width_px == 0 or height_px == 0 or #bytes == 0 then
      return false
    end
    local kitty_cfg = (((config or {}).ui or {}).kitty) or {}
    local payload, compressed = bytes, false
    if kitty_cfg.compress ~= false then
      local z = zlib.compress(bytes, 1)
      if z and #z < #bytes then
        payload, compressed = z, true
      end
    end
    local chunks = protocol.transmit({
      id = st.id,
      width = width_px,
      height = height_px,
      cols = cols,
      rows = rows,
      medium = "d",
      data = payload,
      compressed = compressed,
      quiet = 1,
    })
    local grid = cols .. "x" .. rows
    if st.placed_grid and st.placed_grid ~= grid then
      table.insert(chunks, 1, protocol.delete(st.id))
    end
    st.placed_grid = grid
    st.transmits = st.transmits + 1
    st.last_key = key
    detect.send(chunks)
    detect.note_transmit()
  end

  local lines = {}
  for r = 0, rows - 1 do
    lines[r + 1] = protocol.placeholder_run(r, 0, cols) or string.rep(" ", cols)
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
  for r = 0, rows - 1 do
    vim.api.nvim_buf_add_highlight(buf, namespace, st.hl, r, 0, -1)
  end
  return true
end

return M
