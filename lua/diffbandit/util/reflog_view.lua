-- Git Reflog Time Machine (`:DiffBanditGitReflog` / `O`):
-- visual safety net showing `git reflog` with color-coded action pills on the
-- left and a live Snapshot + Delta-vs-HEAD inspector on the right.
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

local function set_lines(buf, lines)
  nvim.set_buffer_options(buf, { modifiable = true })
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  nvim.set_buffer_options(buf, { modifiable = false })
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

local function pill_hl(kind)
  if kind == "reset" then
    return "DiffBanditLogRemoved"
  elseif kind == "rebase" then
    return "DiffBanditStatusAccent"
  elseif kind == "amend" or kind == "revert" then
    return "DiffBanditLogHash"
  elseif kind == "commit" or kind == "pick" then
    return "DiffBanditLogAdded"
  elseif kind == "checkout" or kind == "merge" or kind == "pull" then
    return "DiffBanditLogRef"
  end
  return "DiffBanditMutedText"
end

local function status_hl(status)
  if status == "A" then
    return "DiffBanditLogAdded"
  elseif status == "D" then
    return "DiffBanditLogRemoved"
  end
  return "DiffBanditLogChanged"
end

local function filter_entries(all_entries, query)
  local trimmed = vim.trim(query or "")
  if trimmed == "" then
    return all_entries
  end
  local out = {}
  for _, e in ipairs(all_entries or {}) do
    if graph_overlay.fuzzy_matches(trimmed, { e.selector, e.short_hash, e.action_pill, e.action_text, e.subject }) then
      out[#out + 1] = e
    end
  end
  return out
end

function M.details_lines(entry, details)
  local lines, marks, file_rows = {}, {}, {}
  local function push(b)
    lines[#lines + 1] = b.text()
    for _, m in ipairs(b.marks) do
      marks[#marks + 1] = { #lines - 1, m[1], m[2], m[3] }
    end
  end
  if not entry or not details then
    local b = line_builder()
    b.add("Select a reflog snapshot to inspect its delta against HEAD", "DiffBanditMutedText")
    push(b)
    return lines, marks, file_rows
  end

  local hdr = line_builder()
  hdr.add((details.selector or entry.selector or "") .. "  ·  " .. (details.hash or entry.hash or ""), "DiffBanditLogHash")
  push(hdr)

  local ev = line_builder()
  ev.add(pad_right("Event", 8), "DiffBanditMutedText")
  ev.add(details.action_text or "", "DiffBanditStatusAccent")
  push(ev)

  local au = line_builder()
  au.add(pad_right("Author", 8), "DiffBanditMutedText")
  au.add((details.author or "") .. "  ·  " .. (details.date or ""), "DiffBanditMutedText")
  push(au)

  local sb = line_builder()
  sb.add(pad_right("Commit", 8), "DiffBanditMutedText")
  sb.add(details.subject or "", "DiffBanditAccentText")
  push(sb)

  lines[#lines + 1] = ""

  if details.is_same_as_head then
    local ok = line_builder()
    ok.add("✓ Identical to current HEAD (no changes to recover)", "DiffBanditLogAdded")
    push(ok)
  else
    local delta = details.delta_vs_head or {}
    local add, del = 0, 0
    for _, f in ipairs(delta) do
      add = add + (f.added or 0)
      del = del + (f.removed or 0)
    end
    local dh = line_builder()
    dh.add(
      string.format("▾ Delta vs current HEAD (%d %s", #delta, #delta == 1 and "file" or "files"),
      "DiffBanditStatusAccent"
    )
    dh.add("  ")
    dh.add("+" .. add, "DiffBanditLogAdded")
    dh.add(" ")
    dh.add("-" .. del, "DiffBanditLogRemoved")
    dh.add(")  [<CR> to diff]", "DiffBanditMutedText")
    push(dh)

    for _, f in ipairs(delta) do
      local fl = line_builder()
      fl.add("  ")
      fl.add(f.status or "M", status_hl(f.status))
      fl.add("  ")
      if f.binary then
        fl.add("bin  ", "DiffBanditMutedText")
      else
        fl.add("+" .. tostring(f.added or 0), "DiffBanditLogAdded")
        fl.add(" ")
        fl.add("-" .. tostring(f.removed or 0), "DiffBanditLogRemoved")
        fl.add("  ")
      end
      fl.add(f.path or "")
      push(fl)
      file_rows[#lines] = f.path
    end
  end

  local cfiles = details.commit_files or {}
  if #cfiles > 0 then
    lines[#lines + 1] = ""
    local ch = line_builder()
    ch.add(
      string.format("▾ Snapshot commit %s touched (%d %s)", details.short_hash or "", #cfiles, #cfiles == 1 and "file" or "files"),
      "DiffBanditMutedText"
    )
    push(ch)
    for _, f in ipairs(cfiles) do
      local fl = line_builder()
      fl.add(string.format("  %s +%d -%d  %s", f.status or "M", f.added or 0, f.removed or 0, f.path or ""), "DiffBanditMutedText")
      push(fl)
    end
  end

  return lines, marks, file_rows
end

function M.open(config, opts, callbacks)
  opts = opts or {}
  callbacks = callbacks or {}
  local root, root_err = git.root(opts)
  if not root then
    return nil, root_err
  end
  local caps = git.capabilities(root)
  if not caps.reflog then
    if caps.ops then
      return nil, "use :DiffBandit ops for Jujutsu Operation Log"
    end
    return nil, "Reflog is not supported in " .. (caps.label or "this") .. " repositories"
  end
  local entries, err = git.list_reflog(root, opts.limit or 250)
  if not entries then
    return nil, err
  end

  local prev_tab = opts.return_tabpage or vim.api.nvim_get_current_tabpage()
  local list_buf = nvim.make_buffer("diffbandit-git-reflog", nil, { modifiable = false, bufhidden = "wipe" })
  local details_buf = nvim.make_buffer("diffbandit-git-reflog-details", nil, { modifiable = false, bufhidden = "wipe" })
  nvim.open_tab()
  local list_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(list_win, list_buf)
  local tabpage = vim.api.nvim_win_get_tabpage(list_win)
  set_window_options(list_win)

  local total_w = math.max(vim.o.columns, vim.api.nvim_win_get_width(list_win))
  local details_w = math.max(36, math.floor(total_w * 0.44))
  local details_win = vim.api.nvim_open_win(details_buf, false, {
    split = "right",
    win = list_win,
    width = details_w,
  })
  set_window_options(details_win)
  pcall(vim.api.nvim_win_set_width, list_win, math.max(48, total_w - details_w - 1))

  local ns = vim.api.nvim_create_namespace("diffbandit_reflog_view")
  local det_ns = vim.api.nvim_create_namespace("diffbandit_reflog_details")
  local augroup = vim.api.nvim_create_augroup("DiffBanditReflogView_" .. tostring(list_buf), { clear = true })

  local view = {
    view_kind = "reflog",
    kind = "reflog",
    root = root,
    tabpage = tabpage,
    return_tabpage = prev_tab,
    owns_tab = true,
    win = list_win,
    buf = list_buf,
    list_win = list_win,
    list_buf = list_buf,
    details_win = details_win,
    details_buf = details_buf,
    all_entries = entries,
    entries = entries,
    filter = "",
    details_cache = {},
    details_file_rows = {},
    disposed = false,
  }

  local function is_valid()
    return not view.disposed
      and view.list_win and vim.api.nvim_win_is_valid(view.list_win)
      and view.list_buf and vim.api.nvim_buf_is_valid(view.list_buf)
  end

  function view:is_open()
    return is_valid()
  end

  function view:tabpage_id()
    if self.list_win and vim.api.nvim_win_is_valid(self.list_win) then
      return vim.api.nvim_win_get_tabpage(self.list_win)
    end
    return self.tabpage
  end

  function view:focus()
    local tp = self:tabpage_id()
    if tp and vim.api.nvim_tabpage_is_valid(tp) then
      pcall(vim.api.nvim_set_current_tabpage, tp)
    end
    if self.list_win and vim.api.nvim_win_is_valid(self.list_win) then
      pcall(vim.api.nvim_set_current_win, self.list_win)
    end
  end

  local function dispose()
    if view.disposed then
      return
    end
    view.disposed = true
    pcall(vim.api.nvim_del_augroup_by_id, augroup)
    state.unregister_view(view)
  end

  function view:close()
    local tp = self:tabpage_id()
    local ret = self.return_tabpage
    dispose()
    for _, win in ipairs({ self.details_win, self.list_win }) do
      if win and vim.api.nvim_win_is_valid(win) then
        pcall(vim.api.nvim_win_close, win, true)
      end
    end
    if ret and ret ~= tp and vim.api.nvim_tabpage_is_valid(ret) then
      pcall(vim.api.nvim_set_current_tabpage, ret)
    end
  end

  local function entry_at_cursor()
    if not is_valid() then
      return nil
    end
    local row = vim.api.nvim_win_get_cursor(view.list_win)[1]
    return view.entries[row], row
  end

  local function update_winbars()
    if not is_valid() then
      return
    end
    local flt = vim.trim(view.filter) ~= "" and string.format(" [/%s]", vim.trim(view.filter)) or ""
    pcall(vim.api.nvim_set_option_value, "winbar",
      string.format(" Reflog Time Machine (%d/%d)%s  %%<%%= <CR> diff │ b rescue │ y pick │ r reset │ / filter │ g? help ",
        #view.entries, #view.all_entries, flt),
      { win = view.list_win })
    if view.details_win and vim.api.nvim_win_is_valid(view.details_win) then
      local e = entry_at_cursor()
      local title = e and string.format(" Snapshot %s · %s & Delta vs HEAD ", e.selector, e.short_hash)
        or " Snapshot Inspector "
      pcall(vim.api.nvim_set_option_value, "winbar", title, { win = view.details_win })
    end
  end

  local function render_details_for(entry)
    if not (view.details_win and vim.api.nvim_win_is_valid(view.details_win)
      and view.details_buf and vim.api.nvim_buf_is_valid(view.details_buf)) then
      return
    end
    local det = nil
    if entry then
      det = view.details_cache[entry.selector]
      if not det then
        local fetched = git.reflog_details(view.root, entry)
        if fetched then
          view.details_cache[entry.selector] = fetched
          det = fetched
        end
      end
    end
    local lines, marks, file_rows = M.details_lines(entry, det)
    view.details_file_rows = file_rows
    set_lines(view.details_buf, lines)
    vim.api.nvim_buf_clear_namespace(view.details_buf, det_ns, 0, -1)
    for _, m in ipairs(marks) do
      pcall(vim.api.nvim_buf_set_extmark, view.details_buf, det_ns, m[1], m[2], {
        end_col = m[3],
        hl_group = m[4],
      })
    end
    update_winbars()
  end

  local details_timer = nil
  local function schedule_details()
    if details_timer then
      pcall(vim.fn.timer_stop, details_timer)
      details_timer = nil
    end
    details_timer = vim.fn.timer_start(DETAILS_DEBOUNCE_MS, function()
      details_timer = nil
      if is_valid() then
        render_details_for(entry_at_cursor())
      end
    end)
  end

  local function render_list(keep_selector)
    if not is_valid() then
      return
    end
    view.entries = filter_entries(view.all_entries, view.filter)
    local lines, marks = {}, {}
    local target_row = 1
    if #view.entries == 0 then
      lines[1] = vim.trim(view.filter) ~= ""
        and string.format("No reflog entries matching '/%s' (Esc to clear)", vim.trim(view.filter))
        or "No reflog entries found"
      marks[1] = { 0, 0, #lines[1], "DiffBanditMutedText" }
    else
      for idx, e in ipairs(view.entries) do
        if keep_selector and e.selector == keep_selector then
          target_row = idx
        end
        local b = line_builder()
        b.add(e.is_current and " @ " or " ○ ", e.is_current and "DiffBanditLogAdded" or "DiffBanditMutedText")
        b.add((e.action_pill or "[EVENT   ]") .. " ", pill_hl(e.action_kind))
        b.add(pad_right(e.selector or "", 10), "DiffBanditMutedText")
        b.add(pad_right(e.short_hash or "", 9), "DiffBanditLogHash")
        b.add(pad_left(e.age or "", 4) .. "  ", "DiffBanditMutedText")
        b.add(e.action_text or "")
        lines[#lines + 1] = b.text()
        for _, m in ipairs(b.marks) do
          marks[#marks + 1] = { #lines - 1, m[1], m[2], m[3] }
        end
      end
    end
    set_lines(view.list_buf, lines)
    vim.api.nvim_buf_clear_namespace(view.list_buf, ns, 0, -1)
    for _, m in ipairs(marks) do
      pcall(vim.api.nvim_buf_set_extmark, view.list_buf, ns, m[1], m[2], {
        end_col = m[3],
        hl_group = m[4],
      })
    end
    local row = math.min(math.max(1, target_row), math.max(1, #lines))
    pcall(vim.api.nvim_win_set_cursor, view.list_win, { row, 0 })
    render_details_for(view.entries[row])
  end

  function view.reload(keep_selector)
    local cur = entry_at_cursor()
    local target = keep_selector or (cur and cur.selector)
    local fresh, ferr = git.list_reflog(view.root, opts.limit or 250)
    if not fresh then
      nvim.notify_error("reflog refresh failed: " .. tostring(ferr))
      return
    end
    view.all_entries = fresh
    view.details_cache = {}
    render_list(target)
  end

  function view.set_filter(query)
    view.filter = query or ""
    render_list(nil)
  end

  local function finish_recovery(ok, msg, conflicted)
    if not ok then
      nvim.notify_error(tostring(msg))
      return
    end
    if conflicted then
      nvim.notify_warn(tostring(msg))
      view.reload()
      if callbacks.on_conflict then
        callbacks.on_conflict(view.root)
      end
      return
    end
    nvim.notify_info(tostring(msg))
    view.reload()
    if callbacks.on_repo_changed then
      callbacks.on_repo_changed(view.root)
    end
  end

  local function open_diff(preferred_path)
    local entry = entry_at_cursor()
    if not entry or not callbacks.open_compare then
      return
    end
    callbacks.open_compare("HEAD", entry.short_hash or entry.hash, {
      root = view.root,
      direct = true,
      initial_path = preferred_path,
      return_tabpage = view:tabpage_id(),
    })
  end

  local function rescue_branch()
    local entry = entry_at_cursor()
    if not entry then
      return
    end
    vim.ui.input({
      prompt = string.format("Create rescue branch at %s (%s): ", entry.selector, entry.short_hash),
      default = "rescue/" .. (entry.short_hash or "snapshot"),
    }, function(name)
      if not name or vim.trim(name) == "" then
        return
      end
      local ok, msg = git.create_branch_at(view.root, vim.trim(name), entry.hash)
      finish_recovery(ok, msg, false)
    end)
  end

  local function cherry_pick_selected()
    local entry = entry_at_cursor()
    if not entry then
      return
    end
    local cur_br = git.current_branch and git.current_branch(view.root) or "HEAD"
    local items = {
      { id = "commit", label = string.format("Cherry-pick & commit onto %s", cur_br) },
      { id = "no_commit", label = "Cherry-pick without committing (-n, stage into working tree)" },
    }
    vim.ui.select(items, {
      prompt = string.format("Cherry-pick %s (%s):", entry.selector, ui.truncate_dotted(entry.subject or "", 42)),
      format_item = function(it) return it.label end,
    }, function(choice)
      if not choice then
        return
      end
      local ok, msg, conflicted = git.cherry_pick(view.root, entry.hash, { no_commit = choice.id == "no_commit" })
      finish_recovery(ok, msg, conflicted)
    end)
  end

  local function reset_to_selected()
    local entry = entry_at_cursor()
    if not entry then
      return
    end
    local cur_br = git.current_branch and git.current_branch(view.root) or "HEAD"
    local items = {
      { id = "soft", label = "Soft (--soft)   — move branch here; keep all changes STAGED" },
      { id = "mixed", label = "Mixed (--mixed) — move branch here; keep changes UNSTAGED in worktree" },
      { id = "hard", label = "Hard (--hard)   — restore exact snapshot (DISCARD uncommitted changes)" },
    }
    vim.ui.select(items, {
      prompt = string.format("Time-Travel %s to %s (%s):", cur_br, entry.selector, entry.short_hash),
      format_item = function(it) return it.label end,
    }, function(choice)
      if not choice then
        return
      end
      if choice.id == "hard" then
        local confirm = vim.fn.confirm(
          string.format("HARD reset %s to %s (%s)?\nUncommitted working-tree changes will be permanently discarded.",
            cur_br, entry.selector, entry.short_hash),
          "&Reset --hard\n&Cancel",
          2
        )
        if confirm ~= 1 then
          return
        end
      end
      local ok, msg = git.reset_branch(view.root, entry.hash, choice.id)
      finish_recovery(ok, msg, false)
    end)
  end

  local function prompt_filter()
    vim.ui.input({ prompt = "Filter reflog (/): ", default = view.filter }, function(input)
      if input ~= nil then
        view.set_filter(input)
      end
    end)
  end

  local help_key = config_mod.section(config, "navigation").help_key
  local close_key = config_mod.close_key(config)
  local base_opts = { nowait = true, noremap = true, silent = true }
  local function map_opts(buf, group, desc)
    return keyhelp.opts(buf, group, desc, vim.tbl_extend("force", base_opts, { buffer = buf }))
  end

  local function map_common(buf, title)
    if help_key then
      vim.keymap.set("n", help_key, function()
        keyhelp.open(buf, { title = title, help_key = help_key, close_key = close_key or false })
      end, map_opts(buf, "General", "Show key help"))
    end
    if close_key then
      vim.keymap.set("n", close_key, function() view:close() end, map_opts(buf, "General", "Close Reflog Time Machine"))
    end
    vim.keymap.set("n", "R", function() view.reload() end, map_opts(buf, "Reflog", "Refresh reflog"))
    vim.keymap.set("n", "/", prompt_filter, map_opts(buf, "Reflog", "Filter reflog timeline"))
    vim.keymap.set("n", "<Esc>", function()
      if view.filter ~= "" then
        view.set_filter("")
      end
    end, map_opts(buf, "Reflog", "Clear filter"))
    vim.keymap.set("n", "b", rescue_branch, map_opts(buf, "Recovery", "Create non-destructive rescue branch at snapshot"))
    vim.keymap.set("n", "y", cherry_pick_selected, map_opts(buf, "Recovery", "Cherry-pick snapshot commit"))
    vim.keymap.set("n", "r", reset_to_selected, map_opts(buf, "Recovery", "Time-travel reset to snapshot (soft/mixed/hard)"))
    vim.keymap.set("n", "X", reset_to_selected, map_opts(buf, "Recovery", "Time-travel reset to snapshot (soft/mixed/hard)"))
    if callbacks.open_log then
      vim.keymap.set("n", "L", function()
        callbacks.open_log({ root = view.root, all = true, tab = true, replace_view = view, return_tabpage = view.return_tabpage })
      end, map_opts(buf, "Workspaces", "Switch to Log"))
    end
    if callbacks.open_branches then
      vim.keymap.set("n", "B", function()
        callbacks.open_branches({ root = view.root, replace_view = view, return_tabpage = view.return_tabpage })
      end, map_opts(buf, "Workspaces", "Switch to Branches"))
    end
    if callbacks.open_stashes then
      vim.keymap.set("n", "S", function()
        callbacks.open_stashes({ root = view.root, replace_view = view, return_tabpage = view.return_tabpage })
      end, map_opts(buf, "Workspaces", "Switch to Stashes"))
    end
    if callbacks.open_panel then
      vim.keymap.set("n", "C", function()
        callbacks.open_panel({ root = view.root, replace_view = view })
      end, map_opts(buf, "Workspaces", "Switch to Changes panel"))
    end
  end

  map_common(view.list_buf, "Git Reflog Time Machine")
  vim.keymap.set("n", "<CR>", function() open_diff(nil) end, map_opts(view.list_buf, "Reflog", "Diff HEAD..snapshot"))
  map_common(view.details_buf, "Reflog Snapshot Inspector")
  vim.keymap.set("n", "<CR>", function()
    local row = vim.api.nvim_win_get_cursor(view.details_win)[1]
    open_diff((view.details_file_rows or {})[row])
  end, map_opts(view.details_buf, "Reflog", "Diff HEAD..snapshot at selected file"))

  vim.api.nvim_create_autocmd("CursorMoved", {
    group = augroup,
    buffer = view.list_buf,
    callback = schedule_details,
  })
  vim.api.nvim_create_autocmd("VimResized", {
    group = augroup,
    callback = function()
      if is_valid() and view.details_win and vim.api.nvim_win_is_valid(view.details_win) then
        local w = vim.o.columns
        pcall(vim.api.nvim_win_set_width, view.list_win, math.max(48, math.floor(w * 0.56)))
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "BufWipeout", "WinClosed" }, {
    group = augroup,
    buffer = view.list_buf,
    callback = dispose,
  })

  state.register_view(view)
  render_list(nil)
  return view, nil
end

return M
