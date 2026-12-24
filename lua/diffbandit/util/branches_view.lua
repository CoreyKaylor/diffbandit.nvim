-- Branches & Origin/Divergence Workspace: grouped Local/Remote branches on the
-- left, with an Origin & Divergence inspector, embedded Kitty Cubic-Bezier /
-- box-drawing Fork Graph, and changed-files list on the right.
--
-- Falls back cleanly to pure-Lua text when the native Rust library or Kitty
-- graphics protocol is unavailable.
local git = require("diffbandit.vcs")
local nvim = require("diffbandit.util.nvim")
local ui = require("diffbandit.util.ui")
local keyhelp = require("diffbandit.util.keyhelp")
local config_mod = require("diffbandit.config")
local state = require("diffbandit.state")
local graph_overlay = require("diffbandit.util.graph_overlay")

local M = {}

local WINHL = "Normal:DiffBanditStatus,NormalNC:DiffBanditStatus,CursorLine:DiffBanditCursorLine"
local DETAILS_DEBOUNCE_MS = 35
local line_builder = graph_overlay.line_builder
local pad_right = graph_overlay.pad_right
local pad_left = graph_overlay.pad_left

local function status_highlight(status)
  if status == "A" or status == "?" then
    return "DiffBanditLogAdded"
  elseif status == "D" then
    return "DiffBanditLogRemoved"
  end
  return "DiffBanditLogChanged"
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

-- Build the visual divergence meter: e.g. `-3 ━━━●━━━━ +4  vs main`
local function add_divergence_meter(line, behind, ahead, base_ref, is_merged)
  if behind == 0 and ahead == 0 then
    line.add("● ", "DiffBanditLogAdded")
    line.add("up to date with ", "DiffBanditMutedText")
    line.add(base_ref or "", "DiffBanditLogRef")
    return
  end
  local max_half = 8
  local b_len = behind > 0 and math.max(1, math.min(max_half, behind)) or 0
  local a_len = ahead > 0 and math.max(1, math.min(max_half, ahead)) or 0
  if behind > 0 then
    line.add("-" .. tostring(behind) .. " ", "DiffBanditLogRemoved")
    line.add(string.rep("━", b_len), "DiffBanditLogRemoved")
  else
    line.add("0 ", "DiffBanditMutedText")
  end
  line.add("●", "DiffBanditGraphHead")
  if ahead > 0 then
    line.add(string.rep("━", a_len), "DiffBanditLogAdded")
    line.add(" +" .. tostring(ahead), "DiffBanditLogAdded")
  else
    line.add(" +0", "DiffBanditMutedText")
  end
  line.add("  vs ", "DiffBanditMutedText")
  line.add(base_ref or "", "DiffBanditLogRef")
  if is_merged then
    line.add("  ✓ merged", "DiffBanditLogAdded")
  end
end

-- Build inspector buffer lines, extmarks, file_rows map, and fork-graph span.
function M.inspector_lines(branch, details, width)
  width = math.max(40, width or 60)
  local lines, marks, file_rows = {}, {}, {}
  local function push(line)
    lines[#lines + 1] = line.text()
    for _, mark in ipairs(line.marks) do
      marks[#marks + 1] = { #lines - 1, mark[1], mark[2], mark[3] }
    end
  end

  graph_overlay.ensure_highlights()

  -- Title
  local title = line_builder()
  if branch.current then
    title.add("* ", "DiffBanditGraphHead")
  end
  title.add(branch.name or "", branch.current and "DiffBanditLogHead" or "DiffBanditAccentText")
  if branch.remote then
    title.add("  [remote]", "DiffBanditMutedText")
  elseif branch.current then
    title.add("  [current]", "DiffBanditGraphHead")
  end
  if branch.short_hash or branch.oid then
    title.add("  " .. (branch.short_hash or branch.oid), "DiffBanditLogHash")
  end
  push(title)

  if branch.subject and branch.subject ~= "" then
    local subj = line_builder()
    subj.add(ui.truncate_dotted(branch.subject, width - 2), "DiffBanditMutedText")
    push(subj)
  end

  if details.upstream and details.upstream ~= "" then
    local up = line_builder()
    up.add(pad_right("Upstream", 10), "DiffBanditMutedText")
    up.add(details.upstream, "DiffBanditLogRef")
    if (details.ahead_upstream or 0) > 0 or (details.behind_upstream or 0) > 0 then
      up.add("  ")
      if (details.ahead_upstream or 0) > 0 then
        up.add("↑" .. details.ahead_upstream, "DiffBanditLogAdded")
      end
      if (details.ahead_upstream or 0) > 0 and (details.behind_upstream or 0) > 0 then
        up.add(" ")
      end
      if (details.behind_upstream or 0) > 0 then
        up.add("↓" .. details.behind_upstream, "DiffBanditLogRemoved")
      end
    end
    push(up)
  end

  -- Origin / Merge-base
  local origin = line_builder()
  origin.add(pad_right("Origin", 10), "DiffBanditMutedText")
  origin.add(details.base_ref or "", "DiffBanditLogRef")
  if details.merge_base_short then
    origin.add(" @ ", "DiffBanditMutedText")
    origin.add(details.merge_base_short, "DiffBanditLogHash")
    local mb_age = graph_overlay.age(details.merge_base_time)
    if mb_age ~= "" then
      origin.add(" (" .. mb_age .. ")", "DiffBanditMutedText")
    end
  end
  push(origin)

  if details.merge_base_subject and details.merge_base_subject ~= "" then
    local mb_subj = line_builder()
    mb_subj.add(string.rep(" ", 10))
    mb_subj.add(ui.truncate_dotted(details.merge_base_subject, math.max(16, width - 12)), "DiffBanditMutedText")
    push(mb_subj)
  end

  -- Divergence meter
  local meter = line_builder()
  meter.add(pad_right("Diverge", 10), "DiffBanditMutedText")
  add_divergence_meter(meter, details.behind_base or 0, details.ahead_base or 0, details.base_ref, details.is_merged)
  push(meter)

  lines[#lines + 1] = ""

  -- Embedded Fork Graph
  local commits = details.divergence_commits or {}
  local graph_cells = graph_overlay.render_cells(commits, 0)
  local fork_gcols = graph_overlay.graph_cols(graph_cells, { min_cols = 4, max_cols = 12 })
  local graph_start_line = nil
  local graph_count = #commits
  if graph_count > 0 then
    local ghead = line_builder()
    local title_str = (details.name ~= details.base_ref)
      and string.format("▾ Fork Graph (%s vs %s)", details.name or "", details.base_ref or "")
      or string.format("▾ Recent History (%s)", details.name or "")
    ghead.add(title_str, "DiffBanditStatusAccent")
    push(ghead)
    graph_start_line = #lines + 1 -- 1-based buffer line of first commit row

    local now = os.time()
    for idx, commit in ipairs(commits) do
      local grow = graph_cells and graph_cells.rows and graph_cells.rows[idx] or nil
      local is_fork = details.merge_base_hash and commit.hash == details.merge_base_hash
      local is_head = false
      for _, r in ipairs(commit.refs or {}) do
        if r == "HEAD" or r:match("^HEAD %-> ") then
          is_head = true
          break
        end
      end
      local line = line_builder()
      local fb = is_head and "◉" or (is_fork and "◎" or "●")
      local fb_hl = (is_head or is_fork) and "DiffBanditGraphHead" or "DiffBanditGraphLane0"
      graph_overlay.add_prefix(line, grow, fb, fb_hl, fork_gcols)
      line.add(commit.short_hash or "", "DiffBanditLogHash")
      line.add(" ")
      if is_fork then
        line.add("[fork] ", "DiffBanditGraphHead")
      end
      local age = graph_overlay.age(commit.time, now)
      if age ~= "" then
        line.add(pad_left(age, 3), "DiffBanditMutedText")
        line.add(" ")
      end
      local remaining = math.max(10, width - vim.fn.strdisplaywidth(line.text()) - 1)
      local refs = commit.refs or {}
      if #refs > 0 then
        local budget = math.max(10, math.floor(remaining * 0.45))
        local used = 1
        line.add("(", "DiffBanditMutedText")
        for ridx, ref in ipairs(refs) do
          local rtext = display_ref(ref)
          local sep = ridx < #refs and ", " or ""
          if vim.fn.strdisplaywidth(rtext .. sep) > budget - used - 1 then
            line.add(ui.truncate_display(rtext, math.max(1, budget - used - 1)), ref_highlight(ref))
            used = budget - 1
            break
          end
          line.add(rtext, ref_highlight(ref))
          line.add(sep, "DiffBanditMutedText")
          used = used + vim.fn.strdisplaywidth(rtext .. sep)
        end
        line.add(") ", "DiffBanditMutedText")
        remaining = math.max(8, remaining - used - 2)
      end
      line.add(ui.truncate_dotted(commit.subject or "", remaining))
      push(line)
    end
    lines[#lines + 1] = ""
  end

  -- Changed files vs merge-base
  local files = details.changed_files or {}
  local added, removed = 0, 0
  for _, file in ipairs(files) do
    added = added + (file.added or 0)
    removed = removed + (file.removed or 0)
  end
  local summary = line_builder()
  summary.add(
    string.format("▾ %d %s changed vs %s", #files, #files == 1 and "file" or "files", details.base_ref or "base"),
    "DiffBanditStatusAccent"
  )
  if #files > 0 then
    summary.add("  ")
    summary.add("+" .. added, "DiffBanditLogAdded")
    summary.add(" ")
    summary.add("-" .. removed, "DiffBanditLogRemoved")
  end
  push(summary)

  if #files == 0 then
    local empty_line = line_builder()
    empty_line.add(
      details.name == details.base_ref
        and "  (this is the base branch)"
        or "  (no file differences ahead of merge-base)",
      "DiffBanditMutedText"
    )
    push(empty_line)
  else
    local added_w, removed_w = 0, 0
    for _, file in ipairs(files) do
      if not file.binary then
        added_w = math.max(added_w, #tostring(file.added or 0) + 1)
        removed_w = math.max(removed_w, #tostring(file.removed or 0) + 1)
      end
    end
    for _, file in ipairs(files) do
      local line = line_builder()
      line.add("  ")
      line.add(file.status or "M", status_highlight(file.status))
      line.add("  ")
      if file.binary then
        line.add(pad_right("bin", added_w + 1 + removed_w), "DiffBanditMutedText")
      else
        line.add(pad_left("+" .. (file.added or 0), added_w), "DiffBanditLogAdded")
        line.add(" ")
        line.add(pad_right("-" .. (file.removed or 0), removed_w), "DiffBanditLogRemoved")
      end
      line.add("  ")
      if file.old_path then
        line.add(file.old_path .. " → ", "DiffBanditMutedText")
      end
      line.add(file.path or "")
      push(line)
      file_rows[#lines] = { path = file.path, old_path = file.old_path }
    end
  end

  return lines, marks, file_rows, {
    commits = commits,
    graph_cells = graph_cells,
    start_line = graph_start_line,
    count = graph_count,
    branch_name = details.name,
  }
end

local function build_list_rows(branches, filter)
  local locals, remotes = {}, {}
  for _, b in ipairs(branches or {}) do
    if graph_overlay.fuzzy_matches(filter, { b.name, b.upstream, b.short_hash or b.oid, b.author, b.subject }) then
      if b.remote then
        remotes[#remotes + 1] = b
      else
        locals[#locals + 1] = b
      end
    end
  end
  local rows = {}
  if #locals > 0 then
    rows[#rows + 1] = { type = "section", title = "Local Branches", count = #locals }
    for _, b in ipairs(locals) do
      rows[#rows + 1] = { type = "branch", branch = b }
    end
  end
  if #remotes > 0 then
    rows[#rows + 1] = { type = "section", title = "Remote Branches", count = #remotes }
    for _, b in ipairs(remotes) do
      rows[#rows + 1] = { type = "branch", branch = b }
    end
  end
  return rows, #locals, #remotes
end

local function set_list_window_options(win)
  nvim.set_window_options(win, {
    number = false,
    relativenumber = false,
    spell = false,
    cursorline = true,
    wrap = false,
    signcolumn = "no",
    foldcolumn = "0",
    winhl = WINHL,
  })
end

local function set_details_window_options(win)
  nvim.set_window_options(win, {
    number = false,
    relativenumber = false,
    spell = false,
    cursorline = true,
    wrap = false,
    signcolumn = "no",
    foldcolumn = "0",
    winhl = WINHL,
  })
end

function M.open(config, opts, callbacks)
  opts = opts or {}
  callbacks = callbacks or {}
  local root, root_err = git.root(opts)
  if not root then
    return nil, root_err
  end
  local branches, err = git.list_branches(root)
  if not branches then
    return nil, err
  end

  local prev_tab = opts.return_tabpage or vim.api.nvim_get_current_tabpage()
  local view = {
    view_kind = "branches",
    root = root,
    opts = vim.tbl_extend("force", {}, opts),
    config = config,
    branches = branches,
    rows = {},
    filter = "",
    details_cache = {},
    details_file_rows = {},
    graph_meta = nil,
    kitty_graph = {},
    callbacks = callbacks,
    return_tabpage = prev_tab,
    ns = vim.api.nvim_create_namespace("DiffBanditGitBranches"),
    disposed = false,
  }

  view.buf = nvim.make_buffer("diffbandit-git-branches", nil, { modifiable = false, bufhidden = "wipe" })
  view.details_buf = nvim.make_buffer("diffbandit-git-branches-details", nil, { modifiable = false, bufhidden = "wipe" })

  if opts.fill then
    view.win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(view.win, view.buf)
    view.owns_tab = false
  elseif opts.split == "below" then
    view.win = vim.api.nvim_open_win(view.buf, true, {
      split = "below",
      height = opts.height or 18,
    })
    view.owns_tab = false
  else
    nvim.open_tab()
    view.win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(view.win, view.buf)
    view.owns_tab = true
  end
  view._tabpage = vim.api.nvim_win_get_tabpage(view.win)
  set_list_window_options(view.win)

  -- Open inspector split on the right.
  local total_w = vim.api.nvim_win_get_width(view.win)
  local details_w = math.max(36, math.floor(total_w * 0.56))
  view.details_win = vim.api.nvim_open_win(view.details_buf, false, {
    split = "right",
    win = view.win,
    width = details_w,
  })
  set_details_window_options(view.details_win)

  function view.is_open(self)
    return not self.disposed and self.win ~= nil and vim.api.nvim_win_is_valid(self.win)
  end

  function view.tabpage(self)
    if self:is_open() then
      return vim.api.nvim_win_get_tabpage(self.win)
    end
    return nil
  end

  local function close_kitty()
    graph_overlay.close(view.kitty_graph)
  end

  local function paint_fork_graph()
    if view.disposed then
      close_kitty()
      return
    end
    local gm = view.graph_meta
    if not (gm and gm.graph_cells and gm.start_line and (gm.count or 0) > 0) then
      close_kitty()
      return
    end
    if not (view.details_win and vim.api.nvim_win_is_valid(view.details_win)) then
      close_kitty()
      return
    end
    local topline = vim.fn.line("w0", view.details_win)
    local win_h = vim.fn.winheight(view.details_win)
    local first_visible_commit = 1
    local screen_row_offset = gm.start_line - topline
    if screen_row_offset < 0 then
      first_visible_commit = 1 - screen_row_offset
      screen_row_offset = 0
    end
    if first_visible_commit > gm.count or screen_row_offset >= win_h then
      close_kitty()
      return
    end
    local vis_rows = math.min(gm.count - first_visible_commit + 1, win_h - screen_row_offset)
    graph_overlay.paint(view.kitty_graph, {
      config = view.config,
      win = view.details_win,
      commits = gm.commits,
      graph_cells = gm.graph_cells,
      cols = graph_overlay.graph_cols(gm.graph_cells, { min_cols = 4, max_cols = 12 }),
      start_commit = first_visible_commit,
      vis_rows = vis_rows,
      screen_row_offset = screen_row_offset,
      selected_vis = nil,
      commits_key = "branch:" .. tostring(gm.branch_name or ""),
    })
  end

  local function branch_at_cursor()
    if not (view.win and vim.api.nvim_win_is_valid(view.win)) then
      return nil, nil
    end
    local line_nr = vim.api.nvim_win_get_cursor(view.win)[1]
    local row = view.rows[line_nr - 1] -- line 1 is header
    if row and row.type == "branch" then
      return row.branch, line_nr
    end
    return nil, line_nr
  end

  local function first_branch_line()
    for idx, row in ipairs(view.rows) do
      if row.type == "branch" then
        return idx + 1
      end
    end
    return 1
  end

  local function find_branch_line(name)
    for idx, row in ipairs(view.rows) do
      if row.type == "branch" and row.branch.name == name then
        return idx + 1
      end
    end
    return nil
  end

  local function render_list()
    if not (view.buf and vim.api.nvim_buf_is_valid(view.buf)) then
      return
    end
    local width = (view.win and vim.api.nvim_win_is_valid(view.win))
      and math.max(30, vim.api.nvim_win_get_width(view.win))
      or 60
    local rows, n_local, n_remote = build_list_rows(view.branches, view.filter)
    view.rows = rows

    local header = width >= 40
      and string.format("Branches (%d local · %d remote)", n_local, n_remote)
      or string.format("Branches (%dL · %dR)", n_local, n_remote)
    if view.filter ~= "" then
      header = header .. "  /" .. view.filter
    end
    header = ui.truncate_display(header, math.max(12, width - 10))
    local lines = { header }
    local marks = { { 0, 0, #header, "DiffBanditStatusAccent" } }

    -- Measure column widths across visible branches.
    local now = os.time()
    local name_w, track_w, hash_w, age_w = 0, 0, 0, 0
    for _, row in ipairs(rows) do
      if row.type == "branch" then
        local b = row.branch
        name_w = math.max(name_w, math.min(28, vim.fn.strdisplaywidth(b.name or "")))
        track_w = math.max(track_w, vim.fn.strdisplaywidth(b.track or ""))
        hash_w = math.max(hash_w, #(b.short_hash or b.oid or ""))
        age_w = math.max(age_w, #graph_overlay.age(b.time, now))
      end
    end

    graph_overlay.ensure_highlights()
    for _, row in ipairs(rows) do
      local line = line_builder()
      if row.type == "section" then
        line.add(string.format("▾ %s (%d)", row.title, row.count), "DiffBanditStatusAccent")
      else
        local b = row.branch
        line.add(b.current and "* " or "  ", b.current and "DiffBanditGraphHead" or nil)
        line.add(
          pad_right(ui.truncate_dotted(b.name or "", name_w), name_w),
          b.current and "DiffBanditLogHead" or (b.remote and "DiffBanditMutedText" or "DiffBanditLogRef")
        )
        if track_w > 0 then
          line.add(" ")
          if b.track and b.track ~= "" then
            local thl = b.track == "gone" and "DiffBanditLogRemoved"
              or ((b.behind_upstream or 0) > 0 and (b.ahead_upstream or 0) == 0 and "DiffBanditLogRemoved" or "DiffBanditLogAdded")
            line.add(pad_right(b.track, track_w), thl)
          else
            line.add(string.rep(" ", track_w))
          end
        end
        if hash_w > 0 then
          line.add("  ")
          line.add(pad_right(b.short_hash or b.oid or "", hash_w), "DiffBanditLogHash")
        end
        if age_w > 0 then
          line.add(" ")
          line.add(pad_left(graph_overlay.age(b.time, now), age_w), "DiffBanditMutedText")
        end
        local rem = width - vim.fn.strdisplaywidth(line.text()) - 2
        if rem >= 8 and b.subject and b.subject ~= "" then
          line.add("  ")
          line.add(ui.truncate_dotted(b.subject, rem), "DiffBanditMutedText")
        end
      end
      lines[#lines + 1] = line.text()
      for _, mark in ipairs(line.marks) do
        marks[#marks + 1] = { #lines - 1, mark[1], mark[2], mark[3] }
      end
    end

    if #rows == 0 then
      lines[#lines + 1] = view.filter ~= ""
        and ("No branches matching \"" .. view.filter .. "\" (press <Esc> or / to clear)")
        or "No branches"
    end

    nvim.set_buffer_options(view.buf, { modifiable = true })
    vim.api.nvim_buf_set_lines(view.buf, 0, -1, false, lines)
    vim.api.nvim_buf_clear_namespace(view.buf, view.ns, 0, -1)
    for _, mark in ipairs(marks) do
      vim.api.nvim_buf_set_extmark(view.buf, view.ns, mark[1], mark[2], { end_col = mark[3], hl_group = mark[4] })
    end
    keyhelp.place_hint(view.buf, view.ns, 0,
      keyhelp.hint(config_mod.section(view.config, "navigation").help_key))
    nvim.set_buffer_options(view.buf, { modifiable = false })
  end

  local function set_inspector_content(lines, marks, file_rows, graph_meta)
    if not (view.details_buf and vim.api.nvim_buf_is_valid(view.details_buf)) then
      return
    end
    view.details_file_rows = file_rows or {}
    view.graph_meta = graph_meta
    nvim.set_buffer_options(view.details_buf, { modifiable = true })
    vim.api.nvim_buf_set_lines(view.details_buf, 0, -1, false, lines)
    vim.api.nvim_buf_clear_namespace(view.details_buf, view.ns, 0, -1)
    for _, mark in ipairs(marks or {}) do
      vim.api.nvim_buf_set_extmark(view.details_buf, view.ns, mark[1], mark[2], { end_col = mark[3], hl_group = mark[4] })
    end
    nvim.set_buffer_options(view.details_buf, { modifiable = false })
    if view.details_win and vim.api.nvim_win_is_valid(view.details_win) then
      pcall(vim.api.nvim_win_set_cursor, view.details_win, { 1, 0 })
    end
    paint_fork_graph()
  end

  local function show_details()
    if view.disposed or not (view.details_win and vim.api.nvim_win_is_valid(view.details_win)) then
      return
    end
    local branch = branch_at_cursor()
    if not branch then
      view.details_name = nil
      set_inspector_content({ "Select a branch to inspect its origin and divergence" }, {}, {}, nil)
      return
    end
    local width = vim.api.nvim_win_get_width(view.details_win)
    local cached = view.details_cache[branch.name]
    if cached then
      view.details_name = branch.name
      set_inspector_content(M.inspector_lines(branch, cached, width))
      return
    end
    view.details_name = branch.name
    git.branch_details_async(view.root, branch, function(details, derr)
      if view.disposed or not vim.api.nvim_buf_is_valid(view.buf) then
        return
      end
      if not details then
        if view.details_name == branch.name then
          set_inspector_content({ "Cannot inspect branch: " .. tostring(derr) }, {}, {}, nil)
        end
        return
      end
      view.details_cache[branch.name] = details
      if view.details_name == branch.name and view.details_win and vim.api.nvim_win_is_valid(view.details_win) then
        set_inspector_content(M.inspector_lines(branch, details, vim.api.nvim_win_get_width(view.details_win)))
      end
    end)
  end

  local function schedule_details()
    ui.reschedule_once(view, "details_pending", function()
      show_details()
    end, DETAILS_DEBOUNCE_MS)
  end

  local function move_branch(delta)
    if not (view.win and vim.api.nvim_win_is_valid(view.win)) then
      return
    end
    local cur = vim.api.nvim_win_get_cursor(view.win)[1]
    local target = cur + delta
    while target >= 2 and target <= #view.rows + 1 do
      if view.rows[target - 1] and view.rows[target - 1].type == "branch" then
        pcall(vim.api.nvim_win_set_cursor, view.win, { target, 0 })
        schedule_details()
        return
      end
      target = target + delta
    end
  end

  function view.reload(preferred_name)
    local cur_branch = branch_at_cursor()
    local target_name = preferred_name or (cur_branch and cur_branch.name) or nil
    local next_branches, rerr = git.list_branches(view.root)
    if not next_branches then
      nvim.notify_error(tostring(rerr))
      return false
    end
    view.branches = next_branches
    view.details_cache = {}
    view.details_name = nil
    render_list()
    local row = (target_name and find_branch_line(target_name)) or first_branch_line()
    if view.win and vim.api.nvim_win_is_valid(view.win) then
      pcall(vim.api.nvim_win_set_cursor, view.win, { row, 0 })
    end
    show_details()
    return true
  end

  function view.set_filter(query)
    view.filter = vim.trim(query or "")
    render_list()
    if view.win and vim.api.nvim_win_is_valid(view.win) then
      pcall(vim.api.nvim_win_set_cursor, view.win, { first_branch_line(), 0 })
    end
    view.details_name = nil
    show_details()
  end

  function view.restore_from_child(_, ctx)
    if view.disposed then
      return
    end
    local target_win = ctx and ctx.win
    if target_win and vim.api.nvim_win_is_valid(target_win) then
      pcall(vim.api.nvim_set_current_win, target_win)
    elseif view.win and vim.api.nvim_win_is_valid(view.win) then
      pcall(vim.api.nvim_set_current_win, view.win)
    end
    vim.schedule(paint_fork_graph)
  end

  local function close_view(close_opts)
    close_opts = close_opts or {}
    if view.disposed then
      return
    end
    if not close_opts.replacing and require("diffbandit.launcher").should_quit_on_close(view:tabpage()) then
      pcall(vim.cmd, "confirm qall")
      return
    end
    close_kitty()
    local return_tab = (not close_opts.replacing) and view.return_tabpage or nil
    if view.owns_tab and view._tabpage and vim.api.nvim_tabpage_is_valid(view._tabpage)
        and #vim.api.nvim_list_tabpages() > 1 then
      local cur_tab = vim.api.nvim_get_current_tabpage()
      pcall(vim.api.nvim_set_current_tabpage, view._tabpage)
      pcall(vim.cmd, "tabclose")
      if close_opts.replacing and cur_tab ~= view._tabpage and vim.api.nvim_tabpage_is_valid(cur_tab) then
        pcall(vim.api.nvim_set_current_tabpage, cur_tab)
      elseif return_tab and return_tab ~= view._tabpage and vim.api.nvim_tabpage_is_valid(return_tab) then
        pcall(vim.api.nvim_set_current_tabpage, return_tab)
      end
    else
      if view.details_win and vim.api.nvim_win_is_valid(view.details_win) then
        pcall(vim.api.nvim_win_close, view.details_win, true)
      end
      if view.win and vim.api.nvim_win_is_valid(view.win) then
        if not pcall(vim.api.nvim_win_close, view.win, true) then
          pcall(vim.api.nvim_win_set_buf, view.win, vim.api.nvim_create_buf(true, true))
        end
      end
    end
  end

  view.close = close_view

  function view.focus(self)
    if self.disposed then
      return false
    end
    if self._tabpage and vim.api.nvim_tabpage_is_valid(self._tabpage) then
      pcall(vim.api.nvim_set_current_tabpage, self._tabpage)
    end
    if self.win and vim.api.nvim_win_is_valid(self.win) then
      pcall(vim.api.nvim_set_current_win, self.win)
    end
    self.reload()
    return true
  end

  local function open_branch_diff(preferred_path)
    local branch = branch_at_cursor()
    if not branch then
      return
    end
    local details = view.details_cache[branch.name]
    if not details then
      details = git.branch_details(view.root, branch)
      if details then
        view.details_cache[branch.name] = details
      end
    end
    local base = details and details.base_ref or nil
    if not base or base == "" or base == branch.name then
      nvim.notify_info(branch.name .. " is the base branch; select a feature branch to compare")
      return
    end
    if callbacks.open_compare then
      close_kitty()
      callbacks.open_compare(base, branch.name, {
        root = view.root,
        preferred_path = preferred_path,
        return_to = {
          session = view,
          tabpage = view:tabpage(),
          context = { win = vim.api.nvim_get_current_win() },
        },
      })
    end
  end

  local function checkout_selected()
    local branch = branch_at_cursor()
    if not branch then
      return
    end
    if branch.current then
      nvim.notify_info("already on " .. branch.name)
      return
    end
    local ok, cerr = git.checkout_branch(view.root, branch.name, { remote = branch.remote })
    if not ok then
      nvim.notify_error(tostring(cerr))
      return
    end
    nvim.notify_info("switched to " .. branch.name)
    local expected = branch.remote and (branch.name:match("^[^/]+/(.+)$") or branch.name) or branch.name
    view.reload(expected)
    if callbacks.on_repo_changed then
      callbacks.on_repo_changed(view.root)
    end
  end

  local function create_branch_prompt()
    vim.ui.input({ prompt = "New branch name: " }, function(name)
      name = vim.trim(name or "")
      if name == "" then
        return
      end
      local ok, cerr = git.create_branch(view.root, name)
      if not ok then
        nvim.notify_error(tostring(cerr))
        return
      end
      nvim.notify_info("created and switched to " .. name)
      view.reload(name)
      if callbacks.on_repo_changed then
        callbacks.on_repo_changed(view.root)
      end
    end)
  end

  local function delete_selected(force)
    local branch = branch_at_cursor()
    if not branch then
      return
    end
    if branch.remote then
      nvim.notify_error("deleting remote-tracking branches is not enabled here")
      return
    end
    if branch.current then
      nvim.notify_error("cannot delete the currently checked-out branch " .. branch.name)
      return
    end
    local prompt = string.format("%s branch %s?", force and "Force delete (-D)" or "Delete (-d)", branch.name)
    local choice = vim.fn.confirm(prompt, "&Yes\n&No", 2)
    if choice ~= 1 then
      return
    end
    local ok, derr = git.delete_branch(view.root, branch.name, { force = force })
    if not ok then
      nvim.notify_error(tostring(derr))
      return
    end
    nvim.notify_info("deleted branch " .. branch.name)
    view.reload()
    if callbacks.on_repo_changed then
      callbacks.on_repo_changed(view.root)
    end
  end

  local caps = git.capabilities(view.root)

  local function jj_edit_selected()
    local branch = branch_at_cursor()
    if not branch then
      return
    end
    local ok, msg, conflicted = git.jj_edit(view.root, branch.name)
    if not ok then
      nvim.notify_error(tostring(msg))
      return
    end
    if conflicted then
      nvim.notify_warn(tostring(msg))
      if callbacks.on_conflict then
        callbacks.on_conflict(view.root)
      end
      return
    end
    nvim.notify_info(tostring(msg))
    view.reload(branch.name)
    if callbacks.on_repo_changed then
      callbacks.on_repo_changed(view.root)
    end
  end

  local function jj_set_bookmark_selected()
    local branch = branch_at_cursor()
    if not branch then
      return
    end
    if branch.remote then
      nvim.notify_warn("cannot move remote bookmark " .. branch.name .. " locally")
      return
    end
    local items = {
      { rev = "@", label = "Move " .. branch.name .. " to working copy @" },
      { rev = "@-", label = "Move " .. branch.name .. " to parent @-" },
    }
    vim.ui.select(items, {
      prompt = "Move bookmark " .. branch.name .. ":",
      format_item = function(it) return it.label end,
    }, function(choice)
      if not choice then
        return
      end
      local ok, msg = git.set_bookmark(view.root, branch.name, choice.rev)
      if not ok then
        nvim.notify_error(tostring(msg))
        return
      end
      nvim.notify_info(tostring(msg))
      view.reload(branch.name)
      if callbacks.on_repo_changed then
        callbacks.on_repo_changed(view.root)
      end
    end)
  end

  local function jj_track_selected()
    local branch = branch_at_cursor()
    if not branch then
      return
    end
    if not branch.remote then
      nvim.notify_info(branch.name .. " is already a local bookmark")
      return
    end
    local ok, msg = git.track_bookmark(view.root, branch.name)
    if not ok then
      nvim.notify_error(tostring(msg))
      return
    end
    nvim.notify_info(tostring(msg))
    view.reload(branch.name)
  end

  local function jj_forget_selected()
    local branch = branch_at_cursor()
    if not branch then
      return
    end
    local ok, msg = git.forget_bookmark(view.root, branch.name)
    if not ok then
      nvim.notify_error(tostring(msg))
      return
    end
    nvim.notify_info(tostring(msg))
    view.reload()
    if callbacks.on_repo_changed then
      callbacks.on_repo_changed(view.root)
    end
  end

  local function jj_rebase_onto_selected()
    local branch = branch_at_cursor()
    if not branch then
      return
    end
    local items = {
      { mode = "branch", label = "Rebase current branch (-b @) onto " .. branch.name },
      { mode = "source", label = "Rebase @ + descendants (-s @) onto " .. branch.name },
      { mode = "revision", label = "Rebase only @ (-r @) onto " .. branch.name },
    }
    vim.ui.select(items, {
      prompt = "jj rebase onto " .. branch.name .. ":",
      format_item = function(it) return it.label end,
    }, function(choice)
      if not choice then
        return
      end
      local ok, msg, conflicted = git.jj_rebase(view.root, choice.mode, "@", branch.name)
      if not ok then
        nvim.notify_error(tostring(msg))
        return
      end
      if conflicted then
        nvim.notify_warn(tostring(msg))
        if callbacks.on_conflict then
          callbacks.on_conflict(view.root)
        end
        return
      end
      nvim.notify_info(tostring(msg))
      view.reload(branch.name)
      if callbacks.on_repo_changed then
        callbacks.on_repo_changed(view.root)
      end
    end)
  end

  local function jj_undo_now()
    local ok, msg = git.jj_undo(view.root)
    if not ok then
      nvim.notify_error(tostring(msg))
      return
    end
    nvim.notify_info(tostring(msg))
    view.reload()
    if callbacks.on_repo_changed then
      callbacks.on_repo_changed(view.root)
    end
  end

  local function rebase_onto_selected()
    local branch = branch_at_cursor()
    if not branch then
      return
    end
    if branch.current then
      nvim.notify_info("cannot rebase " .. branch.name .. " onto itself")
      return
    end
    local cur_br = git.current_branch and git.current_branch(view.root) or "HEAD"
    local dirty = git.is_worktree_dirty(view.root)
    local stash_suffix = dirty and " (with --autostash)" or ""
    local items = {
      { id = "interactive", label = "Interactive Rebase Planner onto " .. branch.name .. " (preview & edit commits)" },
      { id = "standard", label = "Standard Rebase " .. cur_br .. " onto " .. branch.name .. stash_suffix },
    }
    vim.ui.select(items, {
      prompt = string.format("Rebase %s onto %s:", cur_br, branch.name),
      format_item = function(item) return item.label end,
    }, function(choice)
      if not choice then
        return
      end
      if choice.id == "interactive" then
        if callbacks.open_rebase then
          callbacks.open_rebase(branch.name, {
            root = view.root,
            base_label = branch.name,
            return_tabpage = view:tabpage() or view.return_tabpage,
          })
        end
        return
      end
      local ok, msg, conflicted = git.rebase_onto(view.root, branch.name, { autostash = dirty })
      if not ok then
        nvim.notify_error(tostring(msg))
        return
      end
      if conflicted then
        nvim.notify_warn(tostring(msg))
        if callbacks.on_conflict then
          callbacks.on_conflict(view.root)
        end
        return
      end
      nvim.notify_info(tostring(msg))
      view.reload(branch.name)
      if callbacks.on_repo_changed then
        callbacks.on_repo_changed(view.root)
      end
    end)
  end

  local function merge_selected()
    local branch = branch_at_cursor()
    if not branch then
      return
    end
    if branch.current then
      nvim.notify_error("cannot merge " .. branch.name .. " into itself")
      return
    end
    local choice = vim.fn.confirm("Merge " .. branch.name .. " into current branch?", "&Yes\n&No", 2)
    if choice ~= 1 then
      return
    end
    local ok, msg, conflicted = git.merge_branch(view.root, branch.name)
    if not ok then
      nvim.notify_error(tostring(msg))
      return
    end
    if conflicted then
      nvim.notify_warn(tostring(msg))
    else
      nvim.notify_info(tostring(msg))
    end
    view.reload(branch.name)
    if callbacks.on_repo_changed then
      callbacks.on_repo_changed(view.root)
    end
  end

  local function run_fetch()
    nvim.notify_info("fetching remotes…")
    git.fetch_async(view.root, function(ok, msg)
      if not ok then
        nvim.notify_error("fetch failed: " .. tostring(msg))
        return
      end
      nvim.notify_info("fetched all remotes")
      if not view.disposed then
        view.reload()
      end
      if callbacks.on_repo_changed then
        callbacks.on_repo_changed(view.root)
      end
    end)
  end

  local function run_pull()
    nvim.notify_info("pulling (ff-only)…")
    git.pull_async(view.root, function(ok, msg)
      if not ok then
        nvim.notify_error("pull failed: " .. tostring(msg))
        return
      end
      nvim.notify_info(msg ~= "" and msg or "pulled latest changes")
      if not view.disposed then
        view.reload()
      end
      if callbacks.on_repo_changed then
        callbacks.on_repo_changed(view.root)
      end
    end)
  end

  local function run_push()
    local branch = branch_at_cursor()
    local cur = git.current_branch and git.current_branch(view.root) or nil
    local need_upstream = false
    if branch and branch.current and not branch.upstream then
      need_upstream = true
    end
    nvim.notify_info("pushing…")
    git.push_async(view.root, { set_upstream = need_upstream, branch = cur }, function(ok, msg)
      if not ok then
        nvim.notify_error("push failed: " .. tostring(msg))
        return
      end
      nvim.notify_info(msg ~= "" and msg or "pushed")
      if not view.disposed then
        view.reload()
      end
    end)
  end

  local function prompt_filter()
    vim.ui.input({ prompt = "Filter branches: ", default = view.filter or "" }, function(input)
      if input == nil then
        return
      end
      view.set_filter(input)
    end)
  end

  local function switch_focus()
    local cur = vim.api.nvim_get_current_win()
    if cur == view.win and view.details_win and vim.api.nvim_win_is_valid(view.details_win) then
      vim.api.nvim_set_current_win(view.details_win)
    elseif view.win and vim.api.nvim_win_is_valid(view.win) then
      vim.api.nvim_set_current_win(view.win)
    end
  end

  state.register_view(view)
  local group = vim.api.nvim_create_augroup("DiffBanditGitBranches" .. view.buf, { clear = true })
  view.kitty_unsub = require("diffbandit.kitty.detect").on_change(function()
    if not view.disposed then
      vim.schedule(paint_fork_graph)
    end
  end)

  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = view.buf,
    once = true,
    callback = function()
      view.disposed = true
      state.unregister_view(view)
      if view.kitty_unsub then
        view.kitty_unsub()
        view.kitty_unsub = nil
      end
      close_kitty()
      if view.details_win and vim.api.nvim_win_is_valid(view.details_win) then
        pcall(vim.api.nvim_win_close, view.details_win, true)
      end
      pcall(vim.api.nvim_del_augroup_by_id, group)
    end,
  })

  vim.api.nvim_create_autocmd("CursorMoved", {
    group = group,
    buffer = view.buf,
    callback = function()
      schedule_details()
    end,
  })

  vim.api.nvim_create_autocmd("WinScrolled", {
    group = group,
    callback = function()
      paint_fork_graph()
    end,
  })

  vim.api.nvim_create_autocmd("TabEnter", {
    group = group,
    callback = function()
      vim.schedule(paint_fork_graph)
    end,
  })

  vim.api.nvim_create_autocmd("ColorScheme", {
    group = group,
    callback = function()
      graph_overlay.reset_highlights()
      vim.schedule(function()
        if not view.disposed then
          render_list()
          view.details_name = nil
          show_details()
        end
      end)
    end,
  })

  vim.api.nvim_create_autocmd("WinResized", {
    group = group,
    callback = function()
      if view.disposed then
        return
      end
      local resized = vim.v.event.windows or {}
      if vim.tbl_contains(resized, view.win) then
        render_list()
      end
      if vim.tbl_contains(resized, view.details_win) then
        view.details_name = nil
        show_details()
      end
    end,
  })

  -- Keymaps (all registered through keyhelp.opts)
  local base_opts = { nowait = true, noremap = true, silent = true }
  local function map_opts(buf, section, desc)
    return keyhelp.opts(buf, section, desc, vim.tbl_extend("force", base_opts, { buffer = buf }))
  end
  local help_key = config_mod.section(config, "navigation").help_key
  local close_key = config_mod.close_key(config)

  local function map_common(buf, title)
    if help_key then
      vim.keymap.set("n", help_key, function()
        keyhelp.open(buf, { title = title, help_key = help_key, close_key = close_key or false })
      end, map_opts(buf, "General", "Show this key help"))
    end
    if close_key then
      vim.keymap.set("n", close_key, close_view, map_opts(buf, "General", "Close Branches workspace"))
    end
    vim.keymap.set("n", "<Tab>", switch_focus, map_opts(buf, "General", "Switch focus between branches and inspector"))
    vim.keymap.set("n", "R", function() view.reload() end, map_opts(buf, "Branches", "Refresh branches and divergence"))
    vim.keymap.set("n", "/", prompt_filter, map_opts(buf, "Branches", "Filter branches"))
    vim.keymap.set("n", "<Esc>", function()
      if view.filter ~= "" then
        view.set_filter("")
      end
    end, map_opts(buf, "Branches", "Clear active branch filter"))
    vim.keymap.set("n", "<Space>", checkout_selected, map_opts(buf, "Branches", "Checkout selected " .. (caps.branch_label or "branch") .. " in-place"))
    vim.keymap.set("n", "n", create_branch_prompt, map_opts(buf, "Branches", "Create a new " .. (caps.branch_label or "branch")))
    if caps.branch_delete then
      vim.keymap.set("n", "d", function() delete_selected(false) end, map_opts(buf, "Branches", "Delete " .. (caps.branch_label or "branch")))
    end
    if caps.jj_ops then
      vim.keymap.set("n", "D", jj_forget_selected, map_opts(buf, "jj", "Forget bookmark (jj bookmark forget)"))
      vim.keymap.set("n", "e", jj_edit_selected, map_opts(buf, "jj", "Edit bookmark change (jj edit)"))
      vim.keymap.set("n", "m", jj_set_bookmark_selected, map_opts(buf, "jj", "Move/set bookmark to @ or @-"))
      vim.keymap.set("n", "M", merge_selected, map_opts(buf, "jj", "Create merge change (@ + bookmark)"))
      vim.keymap.set("n", "t", jj_track_selected, map_opts(buf, "jj", "Track remote bookmark"))
      vim.keymap.set("n", "r", jj_rebase_onto_selected, map_opts(buf, "jj", "Rebase onto selected bookmark"))
      vim.keymap.set("n", "u", jj_undo_now, map_opts(buf, "jj", "Undo last jj operation (jj undo)"))
    else
      if caps.branch_force_delete then
        vim.keymap.set("n", "D", function() delete_selected(true) end, map_opts(buf, "Branches", "Force delete branch (-D)"))
      end
      if caps.branch_merge then
        vim.keymap.set("n", "m", merge_selected, map_opts(buf, "Branches", "Merge selected " .. (caps.branch_label or "branch") .. " into current"))
      end
      if caps.branch_rebase then
        vim.keymap.set("n", "r", rebase_onto_selected, map_opts(buf, "Rebase", "Rebase current branch onto selected branch (interactive or standard)"))
      end
    end
    if caps.remotes then
      vim.keymap.set("n", "f", run_fetch, map_opts(buf, "Remote", "Fetch from remote"))
      vim.keymap.set("n", "p", run_pull, map_opts(buf, "Remote", "Pull current branch"))
      vim.keymap.set("n", "P", run_push, map_opts(buf, "Remote", "Push current branch"))
    end
    if callbacks.open_log then
      vim.keymap.set("n", "L", function()
        callbacks.open_log({
          root = view.root,
          all = true,
          tab = true,
          replace_view = view.owns_tab and view or nil,
          return_tabpage = view.return_tabpage,
        })
      end, map_opts(buf, "Workspaces", "Open Commit Log workspace"))
    end
    if (caps.stashes or caps.ops) and callbacks.open_stashes then
      vim.keymap.set("n", "S", function()
        callbacks.open_stashes({
          root = view.root,
          replace_view = view.owns_tab and view or nil,
          return_tabpage = view.return_tabpage,
        })
      end, map_opts(buf, "Workspaces", "Open Stashes workspace"))
    end
    if (caps.reflog or caps.ops) and callbacks.open_reflog then
      vim.keymap.set("n", "O", function()
        callbacks.open_reflog({
          root = view.root,
          replace_view = view.owns_tab and view or nil,
          return_tabpage = view.return_tabpage,
        })
      end, map_opts(buf, "Workspaces", "Open Reflog / Operation Log Time Machine"))
    end
    if callbacks.open_panel then
      vim.keymap.set("n", "C", function()
        callbacks.open_panel({
          root = view.root,
          replace_view = view.owns_tab and view or nil,
        })
      end, map_opts(buf, "Workspaces", "Open Changes / Commit Panel"))
    end
  end

  map_common(view.buf, "Git branches")
  vim.keymap.set("n", "j", function() move_branch(1) end, map_opts(view.buf, "Branches", "Next branch"))
  vim.keymap.set("n", "k", function() move_branch(-1) end, map_opts(view.buf, "Branches", "Previous branch"))
  vim.keymap.set("n", "<CR>", function()
    open_branch_diff(nil)
  end, map_opts(view.buf, "Branches", "Compare branch against its base (non-destructive diff)"))

  map_common(view.details_buf, "Branch inspector")
  vim.keymap.set("n", "<CR>", function()
    local row = vim.api.nvim_win_get_cursor(view.details_win)[1]
    open_branch_diff((view.details_file_rows or {})[row])
  end, map_opts(view.details_buf, "Branches", "Compare branch, opening the file under the cursor"))

  render_list()
  pcall(vim.api.nvim_win_set_cursor, view.win, { first_branch_line(), 0 })
  show_details()

  return view, nil
end

return M
