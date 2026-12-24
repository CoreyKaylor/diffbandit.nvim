-- Stashes Workspace: stash table on the left, rich metadata + selectable
-- tracked & untracked (-u) changed-files inspector on the right, with fuzzy
-- filtering and full DiffBandit diff preview on <CR>.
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

function M.details_lines(stash, details, width)
  width = math.max(40, width or 60)
  local lines, marks, file_rows = {}, {}, {}
  local function push(line)
    lines[#lines + 1] = line.text()
    for _, mark in ipairs(line.marks) do
      marks[#marks + 1] = { #lines - 1, mark[1], mark[2], mark[3] }
    end
  end

  local title = line_builder()
  title.add(details.reference or stash.reference or "", "DiffBanditLogHead")
  if details.short_hash and details.short_hash ~= "" then
    title.add("  " .. details.short_hash, "DiffBanditLogHash")
  end
  if details.branch and details.branch ~= "" then
    title.add("  on ", "DiffBanditMutedText")
    title.add(details.branch, "DiffBanditLogRef")
  end
  push(title)

  local function field(label, value, hl)
    if not value or value == "" then
      return
    end
    local line = line_builder()
    line.add(pad_right(label, 8), "DiffBanditMutedText")
    line.add(value, hl)
    push(line)
  end

  if details.parent_short and details.parent_short ~= "" then
    local base_line = line_builder()
    base_line.add(pad_right("Base", 8), "DiffBanditMutedText")
    base_line.add(details.parent_short, "DiffBanditLogHash")
    if details.parent_subject and details.parent_subject ~= "" then
      base_line.add("  ")
      base_line.add(ui.truncate_dotted(details.parent_subject, math.max(16, width - 20)), "DiffBanditMutedText")
    end
    push(base_line)
  end
  field("Author", details.author)
  field("Date", details.date)

  lines[#lines + 1] = ""
  local msg = line_builder()
  msg.add(details.message or stash.message or "", "DiffBanditAccentText")
  push(msg)
  lines[#lines + 1] = ""

  local files = details.files or {}
  local added, removed, untracked_count = 0, 0, 0
  for _, file in ipairs(files) do
    added = added + (file.added or 0)
    removed = removed + (file.removed or 0)
    if file.untracked then
      untracked_count = untracked_count + 1
    end
  end

  local summary = line_builder()
  summary.add(string.format("▾ %d %s changed", #files, #files == 1 and "file" or "files"), "DiffBanditStatusAccent")
  if untracked_count > 0 then
    summary.add(string.format(" (%d untracked)", untracked_count), "DiffBanditMutedText")
  end
  if #files > 0 then
    summary.add("  ")
    summary.add("+" .. added, "DiffBanditLogAdded")
    summary.add(" ")
    summary.add("-" .. removed, "DiffBanditLogRemoved")
  end
  push(summary)

  if #files == 0 then
    local empty = line_builder()
    empty.add("  (no file changes)", "DiffBanditMutedText")
    push(empty)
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
      if file.untracked then
        line.add("  [untracked]", "DiffBanditMutedText")
      end
      push(line)
      file_rows[#lines] = { path = file.path, old_path = file.old_path }
    end
  end

  return lines, marks, file_rows
end

local function filter_stashes(all_stashes, query)
  local trimmed = vim.trim(query or "")
  if trimmed == "" then
    return all_stashes
  end
  local out = {}
  for _, st in ipairs(all_stashes or {}) do
    if graph_overlay.fuzzy_matches(trimmed, { st.reference, st.short_hash, st.branch, st.message }) then
      out[#out + 1] = st
    end
  end
  return out
end

local function set_window_options(win)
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
  local stashes, err = git.list_stashes(root)
  if not stashes then
    return nil, err
  end

  local prev_tab = opts.return_tabpage or vim.api.nvim_get_current_tabpage()
  local view = {
    view_kind = "stashes",
    root = root,
    opts = vim.tbl_extend("force", {}, opts),
    config = config,
    all_stashes = stashes,
    stashes = stashes,
    filter = "",
    details_cache = {},
    details_file_rows = {},
    callbacks = callbacks,
    return_tabpage = prev_tab,
    ns = vim.api.nvim_create_namespace("DiffBanditGitStashes"),
    disposed = false,
  }

  view.buf = nvim.make_buffer("diffbandit-git-stashes", nil, { modifiable = false, bufhidden = "wipe" })
  view.details_buf = nvim.make_buffer("diffbandit-git-stashes-details", nil, { modifiable = false, bufhidden = "wipe" })

  if opts.fill then
    view.win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(view.win, view.buf)
    view.owns_tab = false
  elseif opts.split == "below" then
    view.win = vim.api.nvim_open_win(view.buf, true, {
      split = "below",
      height = opts.height or 16,
    })
    view.owns_tab = false
  else
    nvim.open_tab()
    view.win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(view.win, view.buf)
    view.owns_tab = true
  end
  view._tabpage = vim.api.nvim_win_get_tabpage(view.win)
  set_window_options(view.win)

  local total_w = vim.api.nvim_win_get_width(view.win)
  local details_w = math.max(36, math.floor(total_w * 0.5))
  view.details_win = vim.api.nvim_open_win(view.details_buf, false, {
    split = "right",
    win = view.win,
    width = details_w,
  })
  set_window_options(view.details_win)

  function view.is_open(self)
    return not self.disposed and self.win ~= nil and vim.api.nvim_win_is_valid(self.win)
  end

  function view.tabpage(self)
    if self:is_open() then
      return vim.api.nvim_win_get_tabpage(self.win)
    end
    return nil
  end

  local function stash_at_cursor()
    if not (view.win and vim.api.nvim_win_is_valid(view.win)) then
      return nil, nil
    end
    local idx = vim.api.nvim_win_get_cursor(view.win)[1] - 1 -- line 1 is header
    return view.stashes[idx], idx
  end

  local function render_list()
    if not (view.buf and vim.api.nvim_buf_is_valid(view.buf)) then
      return
    end
    local width = (view.win and vim.api.nvim_win_is_valid(view.win))
      and math.max(30, vim.api.nvim_win_get_width(view.win))
      or 60
    local count_label = view.filter ~= ""
      and string.format("%d/%d", #view.stashes, #view.all_stashes)
      or tostring(#view.stashes)
    local header = string.format("Stashes (%s)", count_label)
    if view.filter ~= "" then
      header = header .. "  /" .. view.filter
    end
    local lines = { header }
    local marks = { { 0, 0, #header, "DiffBanditStatusAccent" } }

    local now = os.time()
    local ref_w, branch_w, age_w = 0, 0, 0
    for _, st in ipairs(view.stashes) do
      ref_w = math.max(ref_w, #(st.reference or ""))
      branch_w = math.max(branch_w, math.min(20, vim.fn.strdisplaywidth(st.branch or "")))
      age_w = math.max(age_w, #graph_overlay.age(st.time, now))
    end

    for _, st in ipairs(view.stashes) do
      local line = line_builder()
      line.add(pad_right(st.reference or "", ref_w), "DiffBanditLogHash")
      line.add("  ")
      if branch_w > 0 then
        line.add(pad_right(ui.truncate_dotted(st.branch or "", branch_w), branch_w), "DiffBanditLogRef")
        line.add("  ")
      end
      if age_w > 0 then
        line.add(pad_left(graph_overlay.age(st.time, now), age_w), "DiffBanditMutedText")
        line.add("  ")
      end
      local rem = math.max(10, width - vim.fn.strdisplaywidth(line.text()) - 1)
      line.add(ui.truncate_dotted(st.message or "", rem))
      lines[#lines + 1] = line.text()
      for _, mark in ipairs(line.marks) do
        marks[#marks + 1] = { #lines - 1, mark[1], mark[2], mark[3] }
      end
    end

    if #view.stashes == 0 then
      lines[#lines + 1] = view.filter ~= ""
        and ("No stashes matching \"" .. view.filter .. "\" (press <Esc> or / to clear)")
        or "No stashes — press n or Z to stash working-tree changes"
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

  local function set_details_content(lines, marks, file_rows)
    if not (view.details_buf and vim.api.nvim_buf_is_valid(view.details_buf)) then
      return
    end
    view.details_file_rows = file_rows or {}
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
  end

  local function show_details()
    if view.disposed or not (view.details_win and vim.api.nvim_win_is_valid(view.details_win)) then
      return
    end
    local st = stash_at_cursor()
    if not st then
      view.details_ref = nil
      set_details_content({ #view.all_stashes == 0 and "No stashes in this repository" or "No stash selected" }, {}, {})
      return
    end
    local width = vim.api.nvim_win_get_width(view.details_win)
    local cached = view.details_cache[st.reference]
    if cached then
      view.details_ref = st.reference
      set_details_content(M.details_lines(st, cached, width))
      return
    end
    view.details_ref = st.reference
    git.stash_details_async(view.root, st, function(details, derr)
      if view.disposed or not vim.api.nvim_buf_is_valid(view.buf) then
        return
      end
      if not details then
        if view.details_ref == st.reference then
          set_details_content({ "Cannot read stash: " .. tostring(derr) }, {}, {})
        end
        return
      end
      view.details_cache[st.reference] = details
      if view.details_ref == st.reference and view.details_win and vim.api.nvim_win_is_valid(view.details_win) then
        set_details_content(M.details_lines(st, details, vim.api.nvim_win_get_width(view.details_win)))
      end
    end)
  end

  local function schedule_details()
    ui.reschedule_once(view, "details_pending", function()
      show_details()
    end, DETAILS_DEBOUNCE_MS)
  end

  function view.reload(preferred_ref)
    local cur = stash_at_cursor()
    local target_ref = preferred_ref or (cur and cur.reference) or nil
    local next_stashes, rerr = git.list_stashes(view.root)
    if not next_stashes then
      nvim.notify_error(tostring(rerr))
      return false
    end
    view.all_stashes = next_stashes
    view.stashes = filter_stashes(next_stashes, view.filter)
    view.details_cache = {}
    view.details_ref = nil
    render_list()
    local row = #view.stashes > 0 and 2 or 1
    if target_ref then
      for idx, st in ipairs(view.stashes) do
        if st.reference == target_ref then
          row = idx + 1
          break
        end
      end
    end
    if view.win and vim.api.nvim_win_is_valid(view.win) then
      pcall(vim.api.nvim_win_set_cursor, view.win, { row, 0 })
    end
    show_details()
    return true
  end

  function view.set_filter(query)
    view.filter = vim.trim(query or "")
    view.stashes = filter_stashes(view.all_stashes, view.filter)
    view.details_ref = nil
    render_list()
    if view.win and vim.api.nvim_win_is_valid(view.win) then
      pcall(vim.api.nvim_win_set_cursor, view.win, { #view.stashes > 0 and 2 or 1, 0 })
    end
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

  local function open_stash_diff(preferred_path)
    local st = stash_at_cursor()
    if not st then
      return
    end
    if callbacks.open_stash then
      callbacks.open_stash(st, {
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

  local function apply_selected()
    local st = stash_at_cursor()
    if not st then
      return
    end
    local ok, msg, conflicted = git.stash_apply(view.root, st.reference)
    if not ok then
      nvim.notify_error(tostring(msg))
      return
    end
    if conflicted then
      nvim.notify_warn(tostring(msg))
    else
      nvim.notify_info(tostring(msg))
    end
    if callbacks.on_repo_changed then
      callbacks.on_repo_changed(view.root)
    end
  end

  local function pop_selected()
    local st = stash_at_cursor()
    if not st then
      return
    end
    local ok, msg, conflicted = git.stash_pop(view.root, st.reference)
    if not ok then
      nvim.notify_error(tostring(msg))
      return
    end
    if conflicted then
      nvim.notify_warn(tostring(msg))
    else
      nvim.notify_info(tostring(msg))
    end
    view.reload()
    if callbacks.on_repo_changed then
      callbacks.on_repo_changed(view.root)
    end
  end

  local function drop_selected()
    local st = stash_at_cursor()
    if not st then
      return
    end
    local choice = vim.fn.confirm(string.format("Drop %s (%s)?", st.reference, st.message or ""), "&Yes\n&No", 2)
    if choice ~= 1 then
      return
    end
    local ok, msg = git.stash_drop(view.root, st.reference)
    if not ok then
      nvim.notify_error(tostring(msg))
      return
    end
    nvim.notify_info(tostring(msg))
    view.reload()
  end

  local function push_new_stash()
    vim.ui.input({ prompt = "Stash message (optional, includes untracked): " }, function(input)
      if input == nil then
        return
      end
      local ok, msg = git.stash_push(view.root, { message = input, include_untracked = true })
      if not ok then
        nvim.notify_error(tostring(msg))
        return
      end
      nvim.notify_info(tostring(msg))
      view.reload("stash@{0}")
      if callbacks.on_repo_changed then
        callbacks.on_repo_changed(view.root)
      end
    end)
  end

  local function prompt_filter()
    vim.ui.input({ prompt = "Filter stashes: ", default = view.filter or "" }, function(input)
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
  local group = vim.api.nvim_create_augroup("DiffBanditGitStashes" .. view.buf, { clear = true })

  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = view.buf,
    once = true,
    callback = function()
      view.disposed = true
      state.unregister_view(view)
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
        view.details_ref = nil
        show_details()
      end
    end,
  })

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
      vim.keymap.set("n", close_key, close_view, map_opts(buf, "General", "Close Stashes workspace"))
    end
    vim.keymap.set("n", "<Tab>", switch_focus, map_opts(buf, "General", "Switch focus between stashes and inspector"))
    vim.keymap.set("n", "R", function() view.reload() end, map_opts(buf, "Stashes", "Refresh stashes"))
    vim.keymap.set("n", "/", prompt_filter, map_opts(buf, "Stashes", "Filter stashes"))
    vim.keymap.set("n", "<Esc>", function()
      if view.filter ~= "" then
        view.set_filter("")
      end
    end, map_opts(buf, "Stashes", "Clear active stash filter"))
    vim.keymap.set("n", "a", apply_selected, map_opts(buf, "Stashes", "Apply selected stash"))
    vim.keymap.set("n", "p", pop_selected, map_opts(buf, "Stashes", "Pop selected stash"))
    vim.keymap.set("n", "d", drop_selected, map_opts(buf, "Stashes", "Drop selected stash"))
    vim.keymap.set("n", "n", push_new_stash, map_opts(buf, "Stashes", "Create new stash (including untracked)"))
    vim.keymap.set("n", "Z", push_new_stash, map_opts(buf, "Stashes", "Create new stash (including untracked)"))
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
    if callbacks.open_branches then
      vim.keymap.set("n", "B", function()
        callbacks.open_branches({
          root = view.root,
          replace_view = view.owns_tab and view or nil,
          return_tabpage = view.return_tabpage,
        })
      end, map_opts(buf, "Workspaces", "Open Branches workspace"))
    end
    if callbacks.open_reflog then
      vim.keymap.set("n", "O", function()
        callbacks.open_reflog({
          root = view.root,
          replace_view = view.owns_tab and view or nil,
          return_tabpage = view.return_tabpage,
        })
      end, map_opts(buf, "Workspaces", "Open Reflog Time Machine"))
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

  map_common(view.buf, "Git stashes")
  vim.keymap.set("n", "<CR>", function()
    open_stash_diff(nil)
  end, map_opts(view.buf, "Stashes", "Open stash diff in DiffBandit"))

  map_common(view.details_buf, "Stash inspector")
  vim.keymap.set("n", "<CR>", function()
    local row = vim.api.nvim_win_get_cursor(view.details_win)[1]
    open_stash_diff((view.details_file_rows or {})[row])
  end, map_opts(view.details_buf, "Stashes", "Open stash diff on the file under the cursor"))

  render_list()
  pcall(vim.api.nvim_win_set_cursor, view.win, { #view.stashes > 0 and 2 or 1, 0 })
  show_details()

  return view, nil
end

return M
