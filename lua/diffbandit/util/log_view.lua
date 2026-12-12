-- Git log browser: a bottom split listing commits, with a detail pane beside
-- it for the commit under the cursor. Extracted from git_workflows.lua,
-- which keeps only workflow orchestration.
--
-- One log buffer can show in several panes: the home pane (browser.win and
-- browser.details_win, where the log was opened) and a dock in each commit
-- review opened from it (browser.docks[tabpage]), so the log stays beside
-- the diff while the review walks it. A pane is any table with win and
-- details_win; the home pane is the browser itself.
--
-- Row N + 1 of the list is commits[N] (row 1 is the header); the log walk
-- (diffbandit.git_log_step) relies on that to keep the cursor in sync.
local git = require("diffbandit.vcs")
local nvim = require("diffbandit.util.nvim")
local ui = require("diffbandit.util.ui")
local keyhelp = require("diffbandit.util.keyhelp")
local config_mod = require("diffbandit.config")
local state = require("diffbandit.state")
local native = require("diffbandit.native")

local M = {}

local WINHL = "Normal:DiffBanditStatus,NormalNC:DiffBanditStatus,CursorLine:DiffBanditCursorLine"
local DETAILS_DEBOUNCE_MS = 40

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

local function ensure_graph_highlights()
  if graph_hls_installed then
    return
  end
  for i = 0, 7 do
    vim.api.nvim_set_hl(0, "DiffBanditGraphLane" .. i, { fg = GRAPH_LANE_HEX[i + 1], default = true })
  end
  vim.api.nvim_set_hl(0, "DiffBanditGraphHead", { fg = 0xf9e2af, bold = true, default = true })
  graph_hls_installed = true
end

local function hl_rgb(name, field, fallback)
  local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
  local v = ok and hl and hl[field] or nil
  if type(v) == "number" then
    return { math.floor(v / 65536) % 256, math.floor(v / 256) % 256, v % 256 }
  end
  return fallback
end

local function graph_cols_for(browser)
  local gc = browser.graph_cells
  if not gc then
    return 0
  end
  return math.max(4, math.min(16, math.max(1, gc.max_lanes or 1) * 2))
end

local function ensure_graph_cells(browser)
  local api = native.get()
  if not (api and api.render_graph_cells) or #(browser.commits or {}) == 0 then
    browser.graph_cells = nil
    return nil
  end
  if not browser.graph_cells then
    browser.graph_cells = api.render_graph_cells(browser.commits, 0)
  end
  return browser.graph_cells
end

local function add_graph_prefix(line, grow)
  if not grow or not grow.text then
    return
  end
  ensure_graph_highlights()
  local text = grow.text
  local colors = grow.cell_colors or {}
  local pos = 1
  local len = #text
  local ci = 1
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
    pos = pos + step
    ci = ci + 1
  end
  line.add(" ")
end

local function log_config(config)
  return (config_mod.section(config, "git") or {}).log or {}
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

local function ref_highlight(ref)
  if ref == "HEAD" or ref:match("^HEAD %-> ") then
    return "DiffBanditLogHead"
  elseif ref:match("^tag: ") then
    return "DiffBanditLogTag"
  end
  return "DiffBanditLogRef"
end

local function display_ref(ref)
  return (ref:gsub("^HEAD %-> ", "HEAD → "))
end

-- A line assembled from highlighted pieces; tracks byte columns as it goes.
local function line_builder()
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

local function pad_right(text, width)
  return text .. string.rep(" ", math.max(0, width - vim.fn.strdisplaywidth(text)))
end

local function pad_left(text, width)
  return string.rep(" ", math.max(0, width - vim.fn.strdisplaywidth(text))) .. text
end

-- Column widths shared by every row, so the list reads as a table.
local function measure(browser, width)
  local widths = { hash = 0, age = 0, added = 0, removed = 0 }
  local now = os.time()
  for _, commit in ipairs(browser.commits) do
    widths.hash = math.max(widths.hash, #(commit.short_hash or ""))
    widths.age = math.max(widths.age, #M.age(commit.time, now))
    local stat = browser.stats and browser.stats[commit.hash]
    if stat and stat.files > 0 then
      widths.added = math.max(widths.added, #tostring(stat.added) + 1)
      widths.removed = math.max(widths.removed, #tostring(stat.removed) + 1)
    end
  end
  widths.author = math.min(18, math.max(8, math.floor(width / 6)))
  widths.now = now
  return widths
end

local function build_row(browser, commit, widths, width, graph_row)
  local line = line_builder()
  if graph_row then
    add_graph_prefix(line, graph_row)
  end
  line.add(pad_right(commit.short_hash or "", widths.hash), "DiffBanditLogHash")
  line.add("  ")
  line.add(pad_left(M.age(commit.time, widths.now), widths.age), "DiffBanditMutedText")
  line.add("  ")
  line.add(pad_right(ui.truncate_dotted(commit.author or "", widths.author), widths.author), "DiffBanditMutedText")
  line.add("  ")
  if widths.added > 0 then
    local stat = browser.stats[commit.hash]
    if stat and stat.files > 0 then
      line.add(pad_left("+" .. stat.added, widths.added), "DiffBanditLogAdded")
      line.add(" ")
      line.add(pad_right("-" .. stat.removed, widths.removed), "DiffBanditLogRemoved")
    else
      line.add(string.rep(" ", widths.added + 1 + widths.removed))
    end
    line.add("  ")
  end

  local remaining = math.max(10, width - vim.fn.strdisplaywidth(line.text()))
  local refs = commit.refs or {}
  if #refs > 0 then
    -- Refs never take more than ~40% of what is left, so the subject shows.
    local budget = math.max(12, math.floor(remaining * 0.4))
    local used = 1
    line.add("(", "DiffBanditMutedText")
    for index, ref in ipairs(refs) do
      local text = display_ref(ref)
      local sep = index < #refs and ", " or ""
      local room = budget - used - 1
      if vim.fn.strdisplaywidth(text .. sep) > room then
        line.add(ui.truncate_display(text, math.max(1, room)), ref_highlight(ref))
        used = budget - 1
        break
      end
      line.add(text, ref_highlight(ref))
      line.add(sep, "DiffBanditMutedText")
      used = used + vim.fn.strdisplaywidth(text .. sep)
    end
    line.add(") ", "DiffBanditMutedText")
    remaining = math.max(10, remaining - used - 2)
  end
  line.add(ui.truncate_dotted(commit.subject or "", remaining))
  return line
end

local function shows(win, buf)
  return win ~= nil and buf ~= nil and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf
end

-- Home pane first, then the docks still on screen.
local function panes(browser)
  local list = { browser }
  for tab, dock in pairs(browser.docks or {}) do
    if shows(dock.win, browser.buf) then
      list[#list + 1] = dock
    else
      browser.docks[tab] = nil
    end
  end
  return list
end

-- The pane the user is working in: the one holding the current window, else
-- this tab's dock, else the home pane, else any pane still on screen.
local function active_pane(browser)
  local current = vim.api.nvim_get_current_win()
  local all = panes(browser)
  for _, pane in ipairs(all) do
    if pane.win == current or (pane.details_win and pane.details_win == current) then
      return pane
    end
  end
  local dock = (browser.docks or {})[vim.api.nvim_get_current_tabpage()]
  if dock then
    return dock
  end
  for _, pane in ipairs(all) do
    if shows(pane.win, browser.buf) then
      return pane
    end
  end
  return nil
end

-- Every window showing the list, so cursor syncs reach the home pane and docks.
function M.list_windows(browser)
  local wins = {}
  for _, pane in ipairs(panes(browser)) do
    if shows(pane.win, browser.buf) then
      wins[#wins + 1] = pane.win
    end
  end
  return wins
end

local function list_width(browser)
  local pane = active_pane(browser)
  if pane and vim.api.nvim_win_is_valid(pane.win) then
    return math.max(40, vim.api.nvim_win_get_width(pane.win))
  end
  return 80
end

local function close_kitty_graph(browser)
  local st = browser.kitty_graph_state
  if not st then
    return
  end
  browser.kitty_graph_state = nil
  local kitty_canvas = require("diffbandit.kitty.canvas")
  kitty_canvas.destroy_state(st)
end

local function paint_kitty_graph(browser)
  if browser.disposed then
    close_kitty_graph(browser)
    return
  end
  local api = native.get()
  local gc = browser.graph_cells
  if not (api and api.render_graph_rgba and gc and #(browser.commits or {}) > 0) then
    close_kitty_graph(browser)
    return
  end
  local detect = require("diffbandit.kitty.detect")
  if detect.failed() or detect.resolve(browser.config) ~= "kitty" then
    close_kitty_graph(browser)
    return
  end
  local pane = active_pane(browser)
  local win = pane and pane.win or nil
  if not (win and vim.api.nvim_win_is_valid(win)) then
    close_kitty_graph(browser)
    return
  end
  if vim.api.nvim_win_get_tabpage(win) ~= vim.api.nvim_get_current_tabpage() then
    close_kitty_graph(browser)
    return
  end

  local cols = graph_cols_for(browser)
  local win_h = vim.fn.winheight(win)
  local win_w = vim.api.nvim_win_get_width(win)
  if cols < 2 or win_h < 2 or win_w <= cols + 8 then
    close_kitty_graph(browser)
    return
  end

  local topline = vim.fn.line("w0", win)
  local first_commit = math.max(1, topline - 1) -- buffer row 1 is header
  local row_offset = topline == 1 and 1 or 0
  local avail_rows = win_h - row_offset
  local vis_rows = math.min(#browser.commits - first_commit + 1, avail_rows)
  local protocol = require("diffbandit.kitty.protocol")
  vis_rows = math.min(vis_rows, protocol.MAX_INDEX + 1)
  if vis_rows < 1 then
    close_kitty_graph(browser)
    return
  end

  local cursor_line = vim.api.nvim_win_get_cursor(win)[1]
  local sel_commit = cursor_line - 1
  local sel_vis = nil
  if sel_commit >= first_commit and sel_commit < first_commit + vis_rows then
    sel_vis = sel_commit - first_commit
  end

  local kitty_canvas = require("diffbandit.kitty.canvas")
  local kitty_color = require("diffbandit.kitty.color")
  local winbar = require("diffbandit.util.winbar")
  local zlib = require("diffbandit.kitty.zlib")

  local st = browser.kitty_graph_state
  if not st then
    st = kitty_canvas.new_state()
    browser.kitty_graph_state = st
  end

  local cell = detect.cell_size(browser.config)
  local cw, ch = math.max(1, cell.w or 10), math.max(1, cell.h or 20)
  local space = kitty_color.image_colorspace(browser.config)
  local bg_rgb = hl_rgb("DiffBanditStatus", "bg", hl_rgb("Normal", "bg", { 30, 30, 46 }))
  local sel_rgb = hl_rgb("DiffBanditPanelCurrent", "bg", hl_rgb("CursorLine", "bg", bg_rgb))

  local ok_bg, st_hl = pcall(vim.api.nvim_get_hl, 0, { name = "DiffBanditStatus", link = false })
  local bg_num = ok_bg and st_hl and st_hl.bg or nil
  local ok_hl, cur_hl = pcall(vim.api.nvim_get_hl, 0, { name = st.hl, link = false })
  if not (ok_hl and cur_hl and cur_hl.fg == st.id and cur_hl.bg == bg_num) then
    vim.api.nvim_set_hl(0, st.hl, { fg = protocol.id_to_hex(st.id), bg = bg_num })
  end

  local key = table.concat({
    cols, vis_rows, cw, ch, first_commit, tostring(sel_vis), space,
    table.concat(bg_rgb, ","), table.concat(sel_rgb, ","),
  }, "|")

  if key ~= st.last_key then
    local bytes, w_px, h_px = api.render_graph_rgba(browser.commits, {
      cols = cols,
      rows = vis_rows,
      cell_w = cw,
      cell_h = ch,
      start_row = first_commit - 1,
      selected_row = sel_vis,
      palette = {
        bg = bg_rgb,
        selected_bg = sel_rgb,
        head_core = GRAPH_HEAD_RGB,
        lane_colors = GRAPH_LANE_RGB,
      },
      display_p3 = space == "display-p3",
    })
    if w_px == 0 or h_px == 0 or #bytes == 0 then
      close_kitty_graph(browser)
      return
    end
    local kitty_cfg = (((browser.config or {}).ui or {}).kitty) or {}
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
    col = pos[2],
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

local function render_log(browser)
  local width = list_width(browser)
  browser.rendered_width = width
  local graph_cells = ensure_graph_cells(browser)
  local widths = measure(browser, width)
  local header = string.format("Git Log (%d)", #browser.commits)
  if browser.stats_loading then
    header = header .. " · counting changes…"
  end
  local lines = { header }
  local marks = { { 0, 0, #header, "DiffBanditStatusAccent" } }
  for index, commit in ipairs(browser.commits) do
    local grow = graph_cells and graph_cells.rows and graph_cells.rows[index] or nil
    local line = build_row(browser, commit, widths, width, grow)
    lines[#lines + 1] = line.text()
    for _, mark in ipairs(line.marks) do
      marks[#marks + 1] = { index, mark[1], mark[2], mark[3] }
    end
  end
  if #browser.commits == 0 then
    lines[#lines + 1] = "No commits"
  end
  nvim.set_buffer_options(browser.buf, { modifiable = true })
  vim.api.nvim_buf_set_lines(browser.buf, 0, -1, false, lines)
  vim.api.nvim_buf_clear_namespace(browser.buf, browser.ns, 0, -1)
  for _, mark in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(browser.buf, browser.ns, mark[1], mark[2], { end_col = mark[3], hl_group = mark[4] })
  end
  keyhelp.place_hint(browser.buf, browser.ns, 0,
    keyhelp.hint(config_mod.section(browser.config, "navigation").help_key))
  nvim.set_buffer_options(browser.buf, { modifiable = false })
  paint_kitty_graph(browser)
end

-- Counting every commit's changes is a second, slower walk, so the list
-- shows first and the counts fill in when git finishes.
local function load_stats(browser)
  browser.stats_seq = (browser.stats_seq or 0) + 1
  local seq = browser.stats_seq
  browser.stats_loading = #browser.commits > 0
  if not browser.stats_loading then
    return
  end
  git.log_stats_async(browser.root, browser.opts, function(stats)
    if seq ~= browser.stats_seq or not vim.api.nvim_buf_is_valid(browser.buf) then
      return
    end
    browser.stats_loading = false
    -- A failed count leaves the list as it was rather than erroring.
    browser.stats = stats or browser.stats or {}
    render_log(browser)
  end)
end

local function commit_at_cursor(browser)
  local pane = active_pane(browser)
  if not pane then
    return nil, nil
  end
  local index = vim.api.nvim_win_get_cursor(pane.win)[1] - 1
  return browser.commits[index], index
end

-- Detail pane ---------------------------------------------------------------

local function details_open(browser, pane)
  pane = pane or browser
  return shows(pane.details_win, browser.details_buf)
end

local function any_details_open(browser)
  for _, pane in ipairs(panes(browser)) do
    if details_open(browser, pane) then
      return true
    end
  end
  return false
end

local function status_highlight(status)
  if status == "A" then
    return "DiffBanditLogAdded"
  elseif status == "D" then
    return "DiffBanditLogRemoved"
  end
  return "DiffBanditLogChanged"
end

local function person(name, email)
  if email and email ~= "" then
    return string.format("%s <%s>", name or "", email)
  end
  return name or ""
end

-- Lines, highlights and the row -> { path, old_path } map for one commit's
-- details (the shape git_commit's preferred_path takes).
function M.details_lines(commit, details)
  local lines, marks, file_rows = {}, {}, {}
  local function push(line)
    lines[#lines + 1] = line.text()
    for _, mark in ipairs(line.marks) do
      marks[#marks + 1] = { #lines - 1, mark[1], mark[2], mark[3] }
    end
  end

  local head = line_builder()
  head.add(details.hash or commit.hash or "", "DiffBanditLogHash")
  push(head)
  if #(details.refs or {}) > 0 then
    local refs = line_builder()
    for index, ref in ipairs(details.refs) do
      refs.add(display_ref(ref), ref_highlight(ref))
      if index < #details.refs then
        refs.add(", ", "DiffBanditMutedText")
      end
    end
    push(refs)
  end

  local function field(label, value)
    local line = line_builder()
    line.add(pad_right(label, 8), "DiffBanditMutedText")
    line.add(value)
    push(line)
  end
  field("Author", person(details.author, details.author_email))
  field("Date", details.author_date or "")
  -- Rebases and cherry-picks keep the author but change the committer.
  local other = {}
  if details.committer ~= details.author or details.committer_email ~= details.author_email then
    other[#other + 1] = person(details.committer, details.committer_email)
  end
  if details.committer_date and details.committer_date ~= details.author_date then
    other[#other + 1] = details.committer_date
  end
  if #other > 0 then
    field("Commit", table.concat(other, "  "))
  end
  local parents = details.parents or {}
  if #parents > 1 then
    local short = {}
    for _, parent in ipairs(parents) do
      short[#short + 1] = parent:sub(1, 8)
    end
    field("Merge", table.concat(short, " ") .. " (files vs first parent)")
  end

  lines[#lines + 1] = ""
  for index, text in ipairs(details.message or {}) do
    local line = line_builder()
    line.add(text, index == 1 and "DiffBanditAccentText" or nil)
    push(line)
  end
  lines[#lines + 1] = ""

  local files = details.files or {}
  local added, removed = 0, 0
  for _, file in ipairs(files) do
    added = added + (file.added or 0)
    removed = removed + (file.removed or 0)
  end
  local summary = line_builder()
  summary.add(string.format("%d %s changed", #files, #files == 1 and "file" or "files"), "DiffBanditStatusAccent")
  if #files > 0 then
    summary.add("  ")
    summary.add("+" .. added, "DiffBanditLogAdded")
    summary.add(" ")
    summary.add("-" .. removed, "DiffBanditLogRemoved")
  end
  push(summary)

  local added_width, removed_width = 0, 0
  for _, file in ipairs(files) do
    if not file.binary then
      added_width = math.max(added_width, #tostring(file.added or 0) + 1)
      removed_width = math.max(removed_width, #tostring(file.removed or 0) + 1)
    end
  end
  for _, file in ipairs(files) do
    local line = line_builder()
    line.add(file.status or "?", status_highlight(file.status))
    line.add("  ")
    if file.binary then
      line.add(pad_right("bin", added_width + 1 + removed_width), "DiffBanditMutedText")
    else
      line.add(pad_left("+" .. (file.added or 0), added_width), "DiffBanditLogAdded")
      line.add(" ")
      line.add(pad_right("-" .. (file.removed or 0), removed_width), "DiffBanditLogRemoved")
    end
    line.add("  ")
    if file.old_path then
      line.add(file.old_path .. " → ", "DiffBanditMutedText")
    end
    line.add(file.path or "")
    push(line)
    file_rows[#lines] = { path = file.path, old_path = file.old_path }
  end
  return lines, marks, file_rows
end

local function set_details_content(browser, lines, marks, file_rows)
  local buf = browser.details_buf
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  browser.details_file_rows = file_rows or {}
  nvim.set_buffer_options(buf, { modifiable = true })
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_buf_clear_namespace(buf, browser.ns, 0, -1)
  for _, mark in ipairs(marks or {}) do
    vim.api.nvim_buf_set_extmark(buf, browser.ns, mark[1], mark[2], { end_col = mark[3], hl_group = mark[4] })
  end
  nvim.set_buffer_options(buf, { modifiable = false })
  for _, pane in ipairs(panes(browser)) do
    if details_open(browser, pane) then
      pcall(vim.api.nvim_win_set_cursor, pane.details_win, { 1, 0 })
    end
  end
end

local function show_details(browser)
  if not any_details_open(browser) then
    return
  end
  local commit = commit_at_cursor(browser)
  if not commit then
    browser.details_hash = nil
    set_details_content(browser, { "No commit" }, {}, {})
    return
  end
  if browser.details_hash == commit.hash then
    return
  end
  browser.details_hash = commit.hash
  local cached = browser.details_cache[commit.hash]
  if cached then
    set_details_content(browser, M.details_lines(commit, cached))
    return
  end
  git.commit_details_async(browser.root, commit.hash, browser.opts.pathspecs, function(details, err)
    if not vim.api.nvim_buf_is_valid(browser.buf) then
      return
    end
    if not details then
      if browser.details_hash == commit.hash then
        set_details_content(browser, { "Cannot read commit: " .. tostring(err) }, {}, {})
      end
      return
    end
    browser.details_cache[commit.hash] = details
    if browser.details_hash == commit.hash then
      set_details_content(browser, M.details_lines(commit, details))
    end
  end)
end

local function schedule_details(browser)
  if any_details_open(browser) then
    ui.reschedule_once(browser, "details_pending", function()
      show_details(browser)
    end, DETAILS_DEBOUNCE_MS)
  end
end

local function close_details(browser, pane)
  pane = pane or browser
  if details_open(browser, pane) then
    pcall(vim.api.nvim_win_close, pane.details_win, true)
  end
  pane.details_win = nil
  if not any_details_open(browser) then
    browser.details_hash = nil
  end
end

local function open_details(browser, pane)
  pane = pane or browser
  if details_open(browser, pane) or not shows(pane.win, browser.buf) then
    return
  end
  if not browser.details_buf or not vim.api.nvim_buf_is_valid(browser.details_buf) then
    browser.details_buf = nvim.make_buffer("diffbandit-git-log-details", nil, { modifiable = false })
    browser.map_details(browser.details_buf)
  end
  local total = vim.api.nvim_win_get_width(pane.win)
  local fraction = tonumber(log_config(browser.config).details_width) or 0.4
  local width = math.max(30, math.floor(total * fraction))
  pane.details_win = vim.api.nvim_open_win(browser.details_buf, false, {
    split = "right",
    win = pane.win,
    width = width,
  })
  nvim.set_window_options(pane.details_win, {
    number = false,
    relativenumber = false,
    cursorline = false,
    wrap = true,
    linebreak = true,
    signcolumn = "no",
    foldcolumn = "0",
    winfixwidth = true,
    winhl = WINHL,
  })
  browser.details_hash = nil
  show_details(browser)
end

local function toggle_details(browser)
  local pane = active_pane(browser)
  if not pane then
    return
  end
  if details_open(browser, pane) then
    close_details(browser, pane)
  else
    open_details(browser, pane)
  end
  if pane ~= browser then
    -- Later docks open the way this one was left.
    browser.dock_details = details_open(browser, pane)
  end
  render_log(browser)
end

local function details_fit(browser, pane)
  local log_opts = log_config(browser.config)
  return log_opts.details
    and shows(pane.win, browser.buf)
    and vim.api.nvim_win_get_width(pane.win) >= (tonumber(log_opts.details_min_columns) or 0)
end

-- Docks ---------------------------------------------------------------------

local function list_window_options(win)
  nvim.set_window_options(win, {
    number = false,
    relativenumber = false,
    cursorline = true,
    wrap = false,
    signcolumn = "no",
    foldcolumn = "0",
    winfixheight = true,
    winhl = WINHL,
  })
end

local function row_for_hash(browser, hash)
  for index, commit in ipairs(browser.commits or {}) do
    if commit.hash == hash then
      return index + 1
    end
  end
  return nil
end

-- Put every list window's cursor on the commit with this hash.
function M.sync_cursor(browser, hash)
  local row = row_for_hash(browser, hash)
  if not row then
    return
  end
  for _, win in ipairs(M.list_windows(browser)) do
    if vim.api.nvim_win_get_cursor(win)[1] ~= row then
      pcall(vim.api.nvim_win_set_cursor, win, { row, 0 })
    end
  end
end

function M.dock_for(browser, tabpage)
  local dock = (browser.docks or {})[tabpage]
  if dock and shows(dock.win, browser.buf) then
    return dock
  end
  return nil
end

-- Open the log along the bottom of the current tab (a review's), its cursor
-- on hash. Returns the dock pane.
function M.dock(browser, hash)
  if browser.disposed or not vim.api.nvim_buf_is_valid(browser.buf) then
    return nil
  end
  local tab = vim.api.nvim_get_current_tabpage()
  local existing = M.dock_for(browser, tab)
  if existing then
    return existing
  end
  local log_opts = log_config(browser.config)
  local height = tonumber(log_opts.dock_height) or 12
  height = math.max(3, math.min(height, math.floor(vim.o.lines * 0.4)))
  local ok, win = pcall(vim.api.nvim_open_win, browser.buf, false, {
    split = "below",
    win = -1,
    height = height,
  })
  if not ok then
    return nil
  end
  list_window_options(win)
  local dock = { win = win, tabpage = tab }
  browser.docks[tab] = dock
  local row = hash and row_for_hash(browser, hash)
  if row then
    pcall(vim.api.nvim_win_set_cursor, win, { row, 0 })
    vim.api.nvim_win_call(win, function()
      vim.cmd("normal! zz")
    end)
  end
  local want_details = browser.dock_details
  if want_details == nil then
    want_details = details_fit(browser, dock)
  end
  if want_details then
    open_details(browser, dock)
  end
  render_log(browser)
  return dock
end

-- Close the dock on tabpage (the current one by default).
function M.undock(browser, tabpage)
  tabpage = tabpage or vim.api.nvim_get_current_tabpage()
  local dock = (browser.docks or {})[tabpage]
  if not dock then
    return false
  end
  browser.docks[tabpage] = nil
  close_kitty_graph(browser)
  if dock.details_win and vim.api.nvim_win_is_valid(dock.details_win) then
    pcall(vim.api.nvim_win_close, dock.details_win, true)
  end
  if dock.win and vim.api.nvim_win_is_valid(dock.win) then
    pcall(vim.api.nvim_win_close, dock.win, true)
  end
  if not any_details_open(browser) then
    browser.details_hash = nil
  end
  return true
end

-- Opening -------------------------------------------------------------------

function M.open(config, opts, callbacks)
  opts = opts or {}
  callbacks = callbacks or {}
  local root, root_err = git.root(opts)
  if not root then
    return nil, root_err
  end
  local commits, err = git.log(root, opts)
  if not commits then
    return nil, err
  end

  local log_opts = log_config(config)
  local keys = log_opts.keys or {}
  local browser = {
    root = root,
    opts = opts,
    config = config,
    commits = commits,
    stats = {},
    details_cache = {},
    callbacks = callbacks,
    docks = {},
    ns = vim.api.nvim_create_namespace("DiffBanditGitLog"),
  }
  -- Kept while hidden: a review's dock can be toggled off and back on after
  -- the home pane is gone. dispose_if_unused wipes it once nothing needs it.
  browser.buf = nvim.make_buffer("diffbandit-git-log", nil, { modifiable = false, bufhidden = "hide" })
  if opts.fill then
    -- The launcher's log takes the whole (empty) startup window.
    browser.win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(browser.win, browser.buf)
  else
    browser.win = vim.api.nvim_open_win(browser.buf, true, {
      split = "below",
      height = opts.height or 15,
    })
  end
  -- Open while the home pane shows the list: a review's dock alone does not
  -- keep the launcher alive, the review it sits in does.
  function browser.is_open(self)
    return shows(self.win, self.buf)
  end
  function browser.tabpage(self)
    return self:is_open() and vim.api.nvim_win_get_tabpage(self.win) or nil
  end
  state.register_view(browser)
  local group = vim.api.nvim_create_augroup("DiffBanditGitLog" .. browser.buf, { clear = true })
  browser.kitty_unsub = require("diffbandit.kitty.detect").on_change(function()
    if not browser.disposed then
      vim.schedule(function()
        paint_kitty_graph(browser)
      end)
    end
  end)
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = browser.buf,
    once = true,
    callback = function()
      state.unregister_view(browser)
      browser.disposed = true
      if browser.kitty_unsub then
        browser.kitty_unsub()
        browser.kitty_unsub = nil
      end
      close_kitty_graph(browser)
      for _, pane in ipairs(panes(browser)) do
        close_details(browser, pane)
      end
      if browser.details_buf and vim.api.nvim_buf_is_valid(browser.details_buf) then
        pcall(vim.api.nvim_buf_delete, browser.details_buf, { force = true })
      end
      pcall(vim.api.nvim_del_augroup_by_id, group)
    end,
  })
  -- Once no window shows the list and no review walks it, wipe it.
  local function dispose_if_unused()
    if browser.disposed or not vim.api.nvim_buf_is_valid(browser.buf) then
      return
    end
    if #vim.fn.win_findbuf(browser.buf) > 0 then
      return
    end
    if callbacks.in_use and callbacks.in_use(browser) then
      return
    end
    pcall(vim.api.nvim_buf_delete, browser.buf, { force = true })
  end
  vim.api.nvim_create_autocmd({ "WinClosed", "TabClosed" }, {
    group = group,
    callback = function()
      -- Scheduled so a review replacing its tab opens its dock first.
      vim.schedule(dispose_if_unused)
    end,
  })
  -- BufEnter: a review walked with ]r moves this cursor from another tab,
  -- and the home pane and a dock can differ in width.
  vim.api.nvim_create_autocmd("BufEnter", {
    group = group,
    buffer = browser.buf,
    callback = function()
      if browser.rendered_width ~= list_width(browser) then
        render_log(browser)
      else
        paint_kitty_graph(browser)
      end
      schedule_details(browser)
    end,
  })
  vim.api.nvim_create_autocmd("CursorMoved", {
    group = group,
    buffer = browser.buf,
    callback = function()
      paint_kitty_graph(browser)
      schedule_details(browser)
      browser.schedule_follow()
    end,
  })
  vim.api.nvim_create_autocmd("WinScrolled", {
    group = group,
    callback = function()
      paint_kitty_graph(browser)
    end,
  })
  vim.api.nvim_create_autocmd("TabEnter", {
    group = group,
    callback = function()
      vim.schedule(function()
        paint_kitty_graph(browser)
      end)
    end,
  })
  vim.api.nvim_create_autocmd("WinResized", {
    group = group,
    callback = function()
      local resized = vim.v.event.windows or {}
      for _, win in ipairs(M.list_windows(browser)) do
        if vim.tbl_contains(resized, win) then
          render_log(browser)
          return
        end
      end
    end,
  })
  list_window_options(browser.win)

  local base_opts = { nowait = true, noremap = true, silent = true }
  local function map_opts(buf, section, desc)
    return keyhelp.opts(buf, section, desc, vim.tbl_extend("force", base_opts, { buffer = buf }))
  end
  local help_key = config_mod.section(config, "navigation").help_key

  -- Close the home pane (where the log was opened), leaving any docks.
  function browser.close_home()
    close_kitty_graph(browser)
    close_details(browser)
    if browser.win and vim.api.nvim_win_is_valid(browser.win) then
      if not pcall(vim.api.nvim_win_close, browser.win, true) then
        -- The last window of the last tab cannot close; leave an empty one.
        pcall(vim.api.nvim_win_set_buf, browser.win, vim.api.nvim_create_buf(true, true))
      end
    end
    browser.win = nil
    vim.schedule(dispose_if_unused)
  end

  local function close_log()
    local pane = active_pane(browser)
    if pane and pane ~= browser then
      -- q in a review's dock closes the review, and the log with it once
      -- nothing else shows it (gzg only hides the dock).
      if callbacks.close_review then
        callbacks.close_review(browser, pane.tabpage)
      elseif callbacks.hide_dock then
        callbacks.hide_dock(browser, pane.tabpage)
      else
        M.undock(browser, pane.tabpage)
      end
      return
    end
    if require("diffbandit.launcher").should_quit_on_close(browser:tabpage()) then
      pcall(vim.cmd, "confirm qall")
      return
    end
    state.unregister_view(browser)
    browser.close_home()
  end

  -- from_dock: the request came from a review's dock, so the review on this
  -- tab is replaced and focus stays in the dock.
  local function open_commit(index, preferred_path, from_dock)
    local commit = browser.commits[index]
    if commit and callbacks.open_commit then
      callbacks.open_commit(commit.hash, {
        root = root,
        browser = browser,
        log_index = index,
        preferred_path = preferred_path,
        from_dock = from_dock,
      })
    end
  end

  -- With git.log.follow, moving the cursor in a dock opens that commit.
  function browser.schedule_follow()
    if not log_opts.follow then
      return
    end
    local pane = active_pane(browser)
    if not pane or pane == browser or pane.win ~= vim.api.nvim_get_current_win() then
      return
    end
    ui.reschedule_once(browser, "follow_pending", function()
      if browser.disposed or vim.api.nvim_get_current_win() ~= pane.win then
        return
      end
      local _, index = commit_at_cursor(browser)
      if index and callbacks.is_reviewing and not callbacks.is_reviewing(browser, index) then
        open_commit(index, nil, true)
      end
    end, tonumber(log_opts.follow_debounce_ms) or 150)
  end

  local function refresh()
    local next_commits, refresh_err = git.log(root, opts)
    if not next_commits then
      nvim.notify_error(tostring(refresh_err))
      return
    end
    browser.commits = next_commits
    browser.details_cache = {}
    browser.details_hash = nil
    load_stats(browser)
    render_log(browser)
    show_details(browser)
  end

  -- Keys shared by the list and the detail pane.
  local function map_common(buf, title)
    if help_key then
      vim.keymap.set("n", help_key, function()
        keyhelp.open(buf, { title = title, help_key = help_key })
      end, map_opts(buf, "General", "Show this key help"))
    end
    vim.keymap.set("n", "q", close_log, map_opts(buf, "General", "Close the log (in a review's dock: close the review)"))
    if keys.toggle_details then
      vim.keymap.set("n", keys.toggle_details, function()
        toggle_details(browser)
      end, map_opts(buf, "Log", "Toggle the commit detail pane"))
    end
    if keys.refresh then
      vim.keymap.set("n", keys.refresh, refresh, map_opts(buf, "Log", "Refresh the log"))
    end
    -- Leaving a review's dock; the home log has no review beside it.
    local function leave_dock(target)
      return function()
        local pane = active_pane(browser)
        if pane and pane ~= browser and callbacks.focus_review then
          callbacks.focus_review(pane.tabpage, target)
        end
      end
    end
    for _, remote in ipairs(callbacks.remote_keys or {}) do
      vim.keymap.set("n", remote.lhs, function()
        local pane = active_pane(browser)
        if pane and pane ~= browser and callbacks.remote then
          callbacks.remote(pane.tabpage, remote.lhs)
        end
      end, map_opts(buf, "Dock", remote.desc .. " (in a review's dock)"))
    end
    if keys.focus_diff then
      vim.keymap.set("n", keys.focus_diff, leave_dock("diff"),
        map_opts(buf, "Dock", "Back to the diff (in a review's dock)"))
    end
    if keys.focus_panel then
      vim.keymap.set("n", keys.focus_panel, leave_dock("panel"),
        map_opts(buf, "Dock", "Focus the commit panel (in a review's dock)"))
    end
  end

  map_common(browser.buf, "Git log")
  vim.keymap.set("n", "<CR>", function()
    local _, index = commit_at_cursor(browser)
    if index then
      open_commit(index, nil, active_pane(browser) ~= browser)
    end
  end, map_opts(browser.buf, "Log", "Review the commit under the cursor"))

  function browser.map_details(buf)
    map_common(buf, "Git log details")
    vim.keymap.set("n", "<CR>", function()
      -- The commit the pane shows, which can trail the list cursor while
      -- the pane's debounce is pending.
      for index, commit in ipairs(browser.commits) do
        if commit.hash == browser.details_hash then
          local row = vim.api.nvim_win_get_cursor(0)[1]
          open_commit(index, (browser.details_file_rows or {})[row], active_pane(browser) ~= browser)
          return
        end
      end
    end, map_opts(buf, "Log", "Review the commit, opening the file under the cursor"))
  end

  render_log(browser)
  if #commits > 0 then
    pcall(vim.api.nvim_win_set_cursor, browser.win, { 2, 0 })
  end
  load_stats(browser)
  if details_fit(browser, browser) then
    open_details(browser)
    render_log(browser)
  end
  return browser, nil
end

return M
