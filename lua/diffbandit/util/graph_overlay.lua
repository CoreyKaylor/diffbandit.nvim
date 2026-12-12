-- Shared commit/branch DAG renderer and Kitty Cubic-Bezier graph overlay
-- used by both the Git Log browser and the Branches Origin/Divergence view.
-- When the native Rust library is absent, every graph helper degrades cleanly
-- to pure-Lua text without erroring.
local native = require("diffbandit.native")

local M = {}

local GRAPH_LANE_HEX = {
  0x89b4fa, -- sky blue
  0xa6e3a1, -- mint green
  0xcba6f7, -- lavender
  0xfab387, -- peach
  0x94e2d5, -- teal
  0xf38ba8, -- rose
  0xf9e2af, -- gold
  0x89dceb, -- cyan
}

local GRAPH_LANE_RGB = {
  { 0x89, 0xb4, 0xfa },
  { 0xa6, 0xe3, 0xa1 },
  { 0xcb, 0xa6, 0xf7 },
  { 0xfa, 0xb3, 0x87 },
  { 0x94, 0xe2, 0xd5 },
  { 0xf3, 0x8b, 0xa8 },
  { 0xf9, 0xe2, 0xaf },
  { 0x89, 0xdc, 0xeb },
}

local GRAPH_HEAD_RGB = { 0xf9, 0xe2, 0xaf }
local graph_hls_installed = false

function M.ensure_highlights()
  if graph_hls_installed then
    return
  end
  for i = 0, 7 do
    vim.api.nvim_set_hl(0, "DiffBanditGraphLane" .. i, { fg = GRAPH_LANE_HEX[i + 1], default = true })
  end
  vim.api.nvim_set_hl(0, "DiffBanditGraphHead", { fg = 0xf9e2af, bold = true, default = true })
  graph_hls_installed = true
end

function M.reset_highlights()
  graph_hls_installed = false
end

local function hl_rgb(name, field, fallback)
  local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
  local v = ok and hl and hl[field] or nil
  if type(v) == "number" then
    return { math.floor(v / 65536) % 256, math.floor(v / 256) % 256, v % 256 }
  end
  return fallback
end

-- Compact age of a unix timestamp: "now", "47m", "3h", "4d", "2w", "5mo", "2y".
function M.age(time, now)
  if not time then
    return ""
  end
  local seconds = math.max(0, (now or os.time()) - time)
  if seconds < 60 then
    return "now"
  elseif seconds < 3600 then
    return math.floor(seconds / 60) .. "m"
  elseif seconds < 86400 then
    return math.floor(seconds / 3600) .. "h"
  elseif seconds < 14 * 86400 then
    return math.floor(seconds / 86400) .. "d"
  elseif seconds < 60 * 86400 then
    return math.floor(seconds / (7 * 86400)) .. "w"
  elseif seconds < 365 * 86400 then
    return math.floor(seconds / (30 * 86400)) .. "mo"
  end
  return math.floor(seconds / (365 * 86400)) .. "y"
end

-- A line assembled from highlighted pieces; tracks byte columns as it goes.
function M.line_builder()
  local self = { parts = {}, marks = {}, col = 0 }
  function self.add(text, hl)
    if text == nil or text == "" then
      return
    end
    if hl then
      self.marks[#self.marks + 1] = { self.col, self.col + #text, hl }
    end
    self.parts[#self.parts + 1] = text
    self.col = self.col + #text
  end
  function self.text()
    return table.concat(self.parts)
  end
  return self
end

function M.pad_right(text, width)
  text = text or ""
  return text .. string.rep(" ", math.max(0, width - vim.fn.strdisplaywidth(text)))
end

function M.pad_left(text, width)
  text = text or ""
  return string.rep(" ", math.max(0, width - vim.fn.strdisplaywidth(text))) .. text
end

-- Case-insensitive whitespace-separated subsequence/substring matcher across
-- multiple candidate fields (matches `diffbandit-tui/src/fuzzy.rs`).
local function token_matches(token, haystack)
  if haystack:find(token, 1, true) then
    return true
  end
  local pos = 1
  for i = 1, #token do
    local found = haystack:find(token:sub(i, i), pos, true)
    if not found then
      return false
    end
    pos = found + 1
  end
  return true
end

function M.fuzzy_matches(query, fields)
  local trimmed = vim.trim(query or "")
  if trimmed == "" then
    return true
  end
  local lowered_fields = {}
  for _, f in ipairs(fields or {}) do
    if type(f) == "string" and f ~= "" then
      lowered_fields[#lowered_fields + 1] = f:lower()
    end
  end
  if #lowered_fields == 0 then
    return false
  end
  for token in trimmed:lower():gmatch("%S+") do
    local hit = false
    for _, h in ipairs(lowered_fields) do
      if token_matches(token, h) then
        hit = true
        break
      end
    end
    if not hit then
      return false
    end
  end
  return true
end

-- Pure-Lua commit DAG lane layout + 4-way connectivity box-drawing renderer
-- (1:1 fallback for `diffbandit-gfx/src/graph.rs` when native FFI is absent).
local function is_head_commit(commit)
  if commit.is_head then
    return true
  end
  for _, ref in ipairs(commit.refs or {}) do
    if ref == "HEAD" or ref:match("^HEAD %-> ") then
      return true
    end
  end
  return false
end

local function compute_graph_layout_lua(commits)
  local lanes = {} -- 1-based; false = free slot, table = { expected_hash, color }
  local lane_count = 0
  local next_color = 0
  local rows = {}
  local max_lanes = 1

  local function find_free_lane()
    for i = 1, lane_count do
      if lanes[i] == false then
        return i
      end
    end
    lane_count = lane_count + 1
    lanes[lane_count] = false
    return lane_count
  end

  local function alloc_lane(hash, color)
    local pos = find_free_lane()
    lanes[pos] = { expected_hash = hash, color = color }
    return pos
  end

  for _, commit in ipairs(commits) do
    local hash = commit.hash or ""
    local parents = commit.parents or {}

    -- Find all active lanes currently expecting `hash`.
    local matching = {}
    for i = 1, lane_count do
      local slot = lanes[i]
      if slot and slot.expected_hash == hash then
        matching[#matching + 1] = i
      end
    end

    local node_lane, node_color
    if #matching > 0 then
      node_lane = matching[1]
      node_color = lanes[node_lane].color
    else
      node_color = next_color
      next_color = next_color + 1
      node_lane = find_free_lane()
    end

    -- Secondary lanes expecting `hash` converge into `node_lane`.
    local top_to_node = {}
    for m = 2, #matching do
      local other = matching[m]
      local al = lanes[other]
      if al then
        lanes[other] = false
        top_to_node[#top_to_node + 1] = { other - 1, al.color }
      end
    end

    -- All other occupied lanes pass straight through top -> bottom.
    local pass_through = {}
    for i = 1, lane_count do
      if i ~= node_lane and lanes[i] then
        pass_through[#pass_through + 1] = { i - 1, lanes[i].color }
      end
    end

    -- Free `node_lane` before assigning outgoing parent edges.
    lanes[node_lane] = false

    local node_to_bot = {}
    local is_merge = #parents > 1

    for p_idx, parent_hash in ipairs(parents) do
      local existing_lane = nil
      for i = 1, lane_count do
        if lanes[i] and lanes[i].expected_hash == parent_hash then
          existing_lane = i
          break
        end
      end

      if p_idx == 1 then
        if existing_lane and existing_lane < node_lane then
          node_to_bot[#node_to_bot + 1] = { existing_lane - 1, node_color }
        else
          lanes[node_lane] = { expected_hash = parent_hash, color = node_color }
        end
      elseif existing_lane then
        local edge_color = lanes[existing_lane].color
        if existing_lane ~= node_lane then
          node_to_bot[#node_to_bot + 1] = { existing_lane - 1, edge_color }
        end
      else
        local branch_color = next_color
        next_color = next_color + 1
        local target_lane = alloc_lane(parent_hash, branch_color)
        node_to_bot[#node_to_bot + 1] = { target_lane - 1, branch_color }
      end
    end

    while lane_count > 0 and lanes[lane_count] == false do
      lanes[lane_count] = nil
      lane_count = lane_count - 1
    end

    local row_max = node_lane
    for _, p in ipairs(pass_through) do
      row_max = math.max(row_max, p[1] + 1)
    end
    for _, t in ipairs(top_to_node) do
      row_max = math.max(row_max, t[1] + 1)
    end
    for _, b in ipairs(node_to_bot) do
      row_max = math.max(row_max, b[1] + 1)
    end
    max_lanes = math.max(max_lanes, row_max)

    rows[#rows + 1] = {
      lane = node_lane - 1,
      color = node_color,
      is_head = is_head_commit(commit),
      is_merge = is_merge,
      pass_through = pass_through,
      top_to_node = top_to_node,
      node_to_bot = node_to_bot,
    }
  end

  return { rows = rows, max_lanes = max_lanes }
end

local MASK_GLYPH = {
  [0] = " ",
  [1] = "│", [2] = "│", [3] = "│", -- UP, DOWN, VERT
  [4] = "─", [8] = "─", [12] = "─", -- LEFT, RIGHT, HORIZ
  [5] = "╯", -- UP | LEFT
  [9] = "╰", -- UP | RIGHT
  [6] = "╮", -- DOWN | LEFT
  [10] = "╭", -- DOWN | RIGHT
  [7] = "┤", -- UP | DOWN | LEFT
  [11] = "├", -- UP | DOWN | RIGHT
  [13] = "┴", -- UP | LEFT | RIGHT
  [14] = "┬", -- DOWN | LEFT | RIGHT
  [15] = "┼", -- CROSS
}

local function render_graph_cells_lua(commits, cols_opt)
  local layout = compute_graph_layout_lua(commits)
  local cols = (cols_opt and cols_opt > 0)
    and cols_opt
    or math.max(4, math.min(16, math.max(1, layout.max_lanes) * 2))
  local out_rows = {}

  for _, row in ipairs(layout.rows) do
    local masks = {}
    local colors = {}
    for c = 1, cols do
      masks[c] = 0
      colors[c] = nil
    end

    local nc = row.lane * 2 + 1 -- 1-based column
    for _, pt in ipairs(row.pass_through) do
      local col = pt[1] * 2 + 1
      if col <= cols then
        masks[col] = bit.bor(masks[col], 3) -- UP | DOWN
        colors[col] = pt[2] % 8
      end
    end

    local function connect_branch(l, c, vert_bit)
      local lc = l * 2 + 1
      if lc == nc then
        return
      end
      local toward_node = lc > nc and 4 or 8 -- LEFT or RIGHT
      if lc <= cols then
        masks[lc] = bit.bor(masks[lc], vert_bit, toward_node)
        if colors[lc] == nil then
          colors[lc] = c % 8
        end
      end
      local lo = math.min(nc, lc) + 1
      local hi = math.max(nc, lc) - 1
      for col = lo, hi do
        if col <= cols then
          masks[col] = bit.bor(masks[col], 12) -- LEFT | RIGHT
          if colors[col] == nil then
            colors[col] = c % 8
          end
        end
      end
    end

    for _, t in ipairs(row.top_to_node) do
      connect_branch(t[1], t[2], 1) -- UP
    end
    for _, b in ipairs(row.node_to_bot) do
      connect_branch(b[1], b[2], 2) -- DOWN
    end

    local chars = {}
    local cell_colors = {}
    for col = 1, cols do
      chars[col] = MASK_GLYPH[masks[col]] or "─"
      cell_colors[col] = colors[col] ~= nil and colors[col] or 255
    end
    if nc <= cols then
      chars[nc] = row.is_head and "◉" or (row.is_merge and "◎" or "●")
      cell_colors[nc] = row.is_head and 254 or (row.color % 8)
    end

    out_rows[#out_rows + 1] = {
      text = table.concat(chars),
      cell_colors = cell_colors,
    }
  end

  return {
    rows = out_rows,
    max_lanes = layout.max_lanes,
  }
end

M._render_cells_lua = render_graph_cells_lua

function M.render_cells(commits, cols)
  if #(commits or {}) == 0 then
    return nil
  end
  local api = native.get()
  if api and api.render_graph_cells then
    return api.render_graph_cells(commits, cols or 0)
  end
  return render_graph_cells_lua(commits, cols or 0)
end

function M.graph_cols(graph_cells, opts)
  if not graph_cells then
    return 0
  end
  opts = opts or {}
  local min_cols = opts.min_cols or 4
  local max_cols = opts.max_cols or 16
  return math.max(min_cols, math.min(max_cols, math.max(1, graph_cells.max_lanes or 1) * 2))
end

function M.add_prefix(line, grow, fallback_glyph, fallback_hl, target_cols)
  M.ensure_highlights()
  if not grow or not grow.text then
    if fallback_glyph and fallback_glyph ~= "" then
      line.add(fallback_glyph, fallback_hl)
      line.add(" ")
    end
    return
  end
  local text = grow.text
  local colors = grow.cell_colors or {}
  local pos = 1
  local len = #text
  local ci = 1
  local display_w = 0
  while pos <= len do
    local b = text:byte(pos)
    local step = 1
    if b >= 0xF0 then
      step = 4
    elseif b >= 0xE0 then
      step = 3
    elseif b >= 0xC0 then
      step = 2
    end
    local ch = text:sub(pos, pos + step - 1)
    local cid = colors[ci]
    local hl = nil
    if cid == 254 then
      hl = "DiffBanditGraphHead"
    elseif cid and cid < 8 then
      hl = "DiffBanditGraphLane" .. cid
    end
    line.add(ch, hl)
    display_w = display_w + vim.fn.strdisplaywidth(ch)
    pos = pos + step
    ci = ci + 1
  end
  if target_cols and display_w < target_cols then
    line.add(string.rep(" ", target_cols - display_w))
  end
  line.add(" ")
end

function M.close(holder)
  if not holder then
    return
  end
  local st = holder.state
  if not st then
    return
  end
  holder.state = nil
  local kitty_canvas = require("diffbandit.kitty.canvas")
  kitty_canvas.destroy_state(st)
end

-- Paint (or clear) an anti-aliased Kitty Cubic-Bezier graph overlay over a
-- rectangular region inside `spec.win`.
--
-- spec fields:
--   config: DiffBandit config
--   win: target window id
--   commits: commit list passed to native render_graph_rgba
--   graph_cells: result of M.render_cells(commits)
--   cols: column width of the graph gutter
--   start_commit: 1-based index of the first visible commit
--   vis_rows: number of visible commit rows
--   screen_row_offset: 0-based row offset from top of win text area
--   screen_col_offset: 0-based col offset from left of win (default 0)
--   selected_vis: 0-based visible row index for selection highlight, or nil
--   commits_key: disambiguator string when commits list changes
--   bg_hl: background highlight group (default "DiffBanditStatus")
--   sel_hl: selected row highlight group (default "DiffBanditPanelCurrent")
function M.paint(holder, spec)
  if not holder then
    return
  end
  local api = native.get()
  local commits = spec and spec.commits or nil
  local gc = spec and spec.graph_cells or nil
  if not (api and api.render_graph_rgba and gc and commits and #commits > 0) then
    M.close(holder)
    return
  end
  local detect = require("diffbandit.kitty.detect")
  if detect.failed() or detect.resolve(spec.config) ~= "kitty" then
    M.close(holder)
    return
  end
  local win = spec.win
  if not (win and vim.api.nvim_win_is_valid(win)) then
    M.close(holder)
    return
  end
  if vim.api.nvim_win_get_tabpage(win) ~= vim.api.nvim_get_current_tabpage() then
    M.close(holder)
    return
  end

  local cols = spec.cols or M.graph_cols(gc)
  local win_h = vim.fn.winheight(win)
  local win_w = vim.api.nvim_win_get_width(win)
  local row_offset = spec.screen_row_offset or 0
  local col_offset = spec.screen_col_offset or 0
  if cols < 2 or win_h < 1 or row_offset < 0 or row_offset >= win_h or win_w <= cols + col_offset + 6 then
    M.close(holder)
    return
  end

  local protocol = require("diffbandit.kitty.protocol")
  local avail_rows = win_h - row_offset
  local start_commit = math.max(1, spec.start_commit or 1)
  local vis_rows = math.min(spec.vis_rows or (#commits - start_commit + 1), #commits - start_commit + 1, avail_rows, protocol.MAX_INDEX + 1)
  if vis_rows < 1 then
    M.close(holder)
    return
  end

  local kitty_canvas = require("diffbandit.kitty.canvas")
  local kitty_color = require("diffbandit.kitty.color")
  local winbar = require("diffbandit.util.winbar")
  local zlib = require("diffbandit.kitty.zlib")

  local st = holder.state
  if not st then
    st = kitty_canvas.new_state()
    holder.state = st
  end

  local cell = detect.cell_size(spec.config)
  local cw, ch = math.max(1, cell.w or 10), math.max(1, cell.h or 20)
  local space = kitty_color.image_colorspace(spec.config)
  local bg_hl_name = spec.bg_hl or "DiffBanditStatus"
  local sel_hl_name = spec.sel_hl or "DiffBanditPanelCurrent"
  local bg_rgb = hl_rgb(bg_hl_name, "bg", hl_rgb("Normal", "bg", { 30, 30, 46 }))
  local sel_rgb = hl_rgb(sel_hl_name, "bg", hl_rgb("CursorLine", "bg", bg_rgb))

  local ok_bg, st_hl = pcall(vim.api.nvim_get_hl, 0, { name = bg_hl_name, link = false })
  local bg_num = ok_bg and st_hl and st_hl.bg or nil
  local ok_hl, cur_hl = pcall(vim.api.nvim_get_hl, 0, { name = st.hl, link = false })
  if not (ok_hl and cur_hl and cur_hl.fg == st.id and cur_hl.bg == bg_num) then
    vim.api.nvim_set_hl(0, st.hl, { fg = protocol.id_to_hex(st.id), bg = bg_num })
  end

  local first_hash = commits[start_commit] and commits[start_commit].hash or ""
  local last_hash = commits[start_commit + vis_rows - 1] and commits[start_commit + vis_rows - 1].hash or ""
  local key = table.concat({
    cols, vis_rows, cw, ch, start_commit, tostring(spec.selected_vis), space,
    tostring(spec.commits_key or ""), first_hash, last_hash, #commits,
    table.concat(bg_rgb, ","), table.concat(sel_rgb, ","),
  }, "|")

  if key ~= st.last_key then
    local bytes, w_px, h_px = api.render_graph_rgba(commits, {
      cols = cols,
      rows = vis_rows,
      cell_w = cw,
      cell_h = ch,
      start_row = start_commit - 1,
      selected_row = spec.selected_vis,
      palette = {
        bg = bg_rgb,
        selected_bg = sel_rgb,
        head_core = GRAPH_HEAD_RGB,
        lane_colors = GRAPH_LANE_RGB,
      },
      display_p3 = space == "display-p3",
    })
    if w_px == 0 or h_px == 0 or #bytes == 0 then
      M.close(holder)
      return
    end
    local kitty_cfg = (((spec.config or {}).ui or {}).kitty) or {}
    local payload, compressed = bytes, false
    if kitty_cfg.compress ~= false then
      local z = zlib.compress(bytes, 1)
      if z and #z < #bytes then
        payload, compressed = z, true
      end
    end
    local chunks = protocol.transmit({
      id = st.id,
      width = w_px,
      height = h_px,
      cols = cols,
      rows = vis_rows,
      medium = "d",
      data = payload,
      compressed = compressed,
      quiet = 1,
    })
    local grid = cols .. "x" .. vis_rows
    if st.placed_grid and st.placed_grid ~= grid then
      table.insert(chunks, 1, protocol.delete(st.id))
    end
    st.placed_grid = grid
    st.transmits = st.transmits + 1
    st.last_key = key
    detect.send(chunks)
    detect.note_transmit()
  end

  if not (st.float_buf and vim.api.nvim_buf_is_valid(st.float_buf)) then
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].swapfile = false
    vim.bo[buf].undolevels = -1
    st.float_buf = buf
    st.float_lines_key = nil
  end
  local lkey = cols .. "x" .. vis_rows
  if st.float_lines_key ~= lkey then
    local lines = {}
    for r = 0, vis_rows - 1 do
      lines[r + 1] = protocol.placeholder_run(r, 0, cols) or ""
    end
    vim.bo[st.float_buf].modifiable = true
    vim.api.nvim_buf_set_lines(st.float_buf, 0, -1, false, lines)
    vim.bo[st.float_buf].modifiable = false
    st.float_lines_key = lkey
  end

  local pos = vim.api.nvim_win_get_position(win)
  local cfg = {
    relative = "editor",
    row = pos[1] + winbar.rows(win) + row_offset,
    col = pos[2] + col_offset,
    width = cols,
    height = vis_rows,
    focusable = false,
    zindex = 1,
    border = "none",
  }
  local ckey = table.concat({ cfg.row, cfg.col, cfg.width, cfg.height }, ":")
  if st.float_win and vim.api.nvim_win_is_valid(st.float_win) then
    if st.float_cfg_key ~= ckey then
      pcall(vim.api.nvim_win_set_config, st.float_win, cfg)
      st.float_cfg_key = ckey
    end
  else
    local open_cfg = vim.tbl_extend("force", cfg, { style = "minimal", noautocmd = true, mouse = false })
    local ok, fwin = pcall(vim.api.nvim_open_win, st.float_buf, false, open_cfg)
    if not ok then
      open_cfg.mouse = nil
      ok, fwin = pcall(vim.api.nvim_open_win, st.float_buf, false, open_cfg)
    end
    if ok and fwin then
      vim.wo[fwin].winhighlight = table.concat({
        "Normal:" .. st.hl, "NormalNC:" .. st.hl, "NormalFloat:" .. st.hl, "EndOfBuffer:" .. st.hl,
      }, ",")
      vim.wo[fwin].wrap = false
      vim.wo[fwin].cursorline = false
      vim.wo[fwin].winblend = 0
      vim.wo[fwin].fillchars = "eob: "
      st.float_win = fwin
      st.float_cfg_key = ckey
    end
  end
end

return M
