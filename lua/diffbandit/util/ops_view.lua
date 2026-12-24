-- Jujutsu Operation Log Workspace (`:DiffBanditJjOps` / `S` or `O` in jj repos):
-- atomic repo time machine showing `jj op log` on the left (with fuzzy filter)
-- and syntax-colored `jj op show <id>` on the right, plus `u` (`jj undo`) and
-- `<CR>` / `r` (`jj op restore`).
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

local function filter_ops(all_ops, query)
  local trimmed = vim.trim(query or "")
  if trimmed == "" then
    return all_ops
  end
  local out = {}
  for _, op in ipairs(all_ops or {}) do
    if graph_overlay.fuzzy_matches(trimmed, { op.short_id, op.user, op.description }) then
      out[#out + 1] = op
    end
  end
  return out
end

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

function M.details_lines(op, show_lines)
  local lines, marks = {}, {}
  local function push(text_str, hl)
    lines[#lines + 1] = text_str
    if hl and #text_str > 0 then
      marks[#marks + 1] = { #lines - 1, 0, #text_str, hl }
    end
  end
  if not show_lines or #show_lines == 0 then
    push("Select an operation to inspect its exact changes", "DiffBanditMutedText")
    return lines, marks
  end
  for i, raw in ipairs(show_lines) do
    local trimmed = vim.trim(raw)
    local hl = nil
    if i == 1 then
      hl = "DiffBanditLogHead"
    elseif trimmed:sub(1, 2) == "+ " then
      hl = "DiffBanditLogAdded"
    elseif trimmed:sub(1, 2) == "- " then
      hl = "DiffBanditLogRemoved"
    elseif trimmed:match("^Changed ") or trimmed:match("^args:") then
      hl = "DiffBanditStatusAccent"
    end
    push(raw, hl)
  end
  return lines, marks
end

function M.open(config, opts, callbacks)
  opts = opts or {}
  callbacks = callbacks or {}
  local root, root_err = git.root(opts)
  if not root then
    return nil, root_err
  end
  if not git.capabilities(root).ops then
    return nil, "Operation Log is only available in Jujutsu (jj) repositories"
  end
  local ops, err = git.list_ops(root, opts.limit or 200)
  if not ops then
    return nil, err
  end

  local prev_tab = opts.return_tabpage or vim.api.nvim_get_current_tabpage()
  local list_buf = nvim.make_buffer("diffbandit-jj-ops", nil, { modifiable = false, bufhidden = "wipe" })
  local details_buf = nvim.make_buffer("diffbandit-jj-ops-details", nil, { modifiable = false, bufhidden = "wipe" })
  nvim.open_tab()
  local list_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(list_win, list_buf)
  local tabpage = vim.api.nvim_win_get_tabpage(list_win)
  set_window_options(list_win)

  local total_w = math.max(vim.o.columns, vim.api.nvim_win_get_width(list_win))
  local details_w = math.max(36, math.floor(total_w * 0.46))
  local details_win = vim.api.nvim_open_win(details_buf, false, {
    split = "right",
    win = list_win,
    width = details_w,
  })
  set_window_options(details_win)
  pcall(vim.api.nvim_win_set_width, list_win, math.max(48, total_w - details_w - 1))

  local ns = vim.api.nvim_create_namespace("diffbandit_ops_view")
  local det_ns = vim.api.nvim_create_namespace("diffbandit_ops_details")
  local augroup = vim.api.nvim_create_augroup("DiffBanditOpsView_" .. tostring(list_buf), { clear = true })

  local view = {
    view_kind = "ops",
    kind = "ops",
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
    all_ops = ops,
    ops = ops,
    filter = "",
    details_cache = {},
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

  local function ensure_details_window()
    if view.details_win and vim.api.nvim_win_is_valid(view.details_win)
      and view.details_buf and vim.api.nvim_buf_is_valid(view.details_buf) then
      return true
    end
    if not is_valid() then
      return false
    end
    local det_buf = vim.api.nvim_create_buf(false, true)
    nvim.set_buffer_options(det_buf, {
      buftype = "nofile",
      bufhidden = "wipe",
      swapfile = false,
      modifiable = false,
      filetype = "diffbandit-ops-details",
    })
    pcall(vim.api.nvim_buf_set_name, det_buf, "diffbandit-ops-details-" .. tostring(det_buf))
    local cur = vim.api.nvim_get_current_win()
    vim.api.nvim_set_current_win(view.list_win)
    vim.cmd("rightbelow vsplit")
    local det_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(det_win, det_buf)
    set_window_options(det_win)
    local total = vim.o.columns
    pcall(vim.api.nvim_win_set_width, det_win, math.max(44, math.floor(total * 0.48)))
    if vim.api.nvim_win_is_valid(cur) then
      pcall(vim.api.nvim_set_current_win, cur)
    end
    view.details_win = det_win
    view.details_buf = det_buf
    return true
  end

  local function op_at_cursor()
    if not is_valid() then
      return nil
    end
    local row = vim.api.nvim_win_get_cursor(view.list_win)[1]
    return view.ops[row], row
  end

  local function update_winbars()
    if not is_valid() then
      return
    end
    local flt = vim.trim(view.filter) ~= "" and string.format(" [/%s]", vim.trim(view.filter)) or ""
    pcall(vim.api.nvim_set_option_value, "winbar",
      string.format(" jj Operation Log (%d/%d)%s  %%<%%= <CR>/r restore │ u undo │ / filter │ g? help ",
        #view.ops, #view.all_ops, flt),
      { win = view.list_win })
    if view.details_win and vim.api.nvim_win_is_valid(view.details_win) then
      local op = op_at_cursor()
      local title = op and string.format(" Operation %s%s ", op.short_id, op.is_current and " (@ current)" or "")
        or " Operation Details "
      pcall(vim.api.nvim_set_option_value, "winbar", title, { win = view.details_win })
    end
  end

  local function render_details_for(op)
    if not ensure_details_window() then
      return
    end
    local show_lines = nil
    if op then
      show_lines = view.details_cache[op.id]
      if not show_lines then
        local fetched = git.op_show(view.root, op.id)
        if fetched then
          view.details_cache[op.id] = fetched
          show_lines = fetched
        end
      end
    end
    local lines, marks = M.details_lines(op, show_lines)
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
        render_details_for(op_at_cursor())
      end
    end)
  end

  local function render_list(keep_id)
    if not is_valid() then
      return
    end
    view.ops = filter_ops(view.all_ops, view.filter)
    local lines, marks = {}, {}
    local target_row = 1
    if #view.ops == 0 then
      lines[1] = vim.trim(view.filter) ~= ""
        and string.format("No operations matching '/%s' (Esc to clear)", vim.trim(view.filter))
        or "No jj operations found"
      marks[1] = { 0, 0, #lines[1], "DiffBanditMutedText" }
    else
      for idx, op in ipairs(view.ops) do
        if keep_id and op.id == keep_id then
          target_row = idx
        end
        local b = line_builder()
        b.add(op.is_current and " @ " or " ○ ", op.is_current and "DiffBanditLogAdded" or "DiffBanditMutedText")
        b.add(pad_right(op.short_id or "", 13), "DiffBanditLogHash")
        b.add(pad_left(op.age or "", 4) .. "  ", "DiffBanditMutedText")
        b.add(op.description or "")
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
    render_details_for(view.ops[row])
  end

  function view.reload(keep_id)
    local cur = op_at_cursor()
    local target = keep_id or (cur and cur.id)
    local fresh, ferr = git.list_ops(view.root, opts.limit or 200)
    if not fresh then
      nvim.notify_error("op log refresh failed: " .. tostring(ferr))
      return
    end
    view.all_ops = fresh
    view.details_cache = {}
    render_list(target)
  end

  function view.set_filter(query)
    view.filter = query or ""
    render_list(nil)
  end

  local function restore_selected()
    local op = op_at_cursor()
    if not op then
      return
    end
    if op.is_current then
      nvim.notify_info("Operation " .. op.short_id .. " is already the current state")
      return
    end
    local choice = vim.fn.confirm(
      string.format("Restore repo to operation %s?\n%s (%s)\n(Reversible anytime with u / jj undo)",
        op.short_id, op.description or "", op.age or ""),
      "&Restore\n&Cancel",
      1
    )
    if choice ~= 1 then
      return
    end
    local ok, msg = git.op_restore(view.root, op.id)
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

  local function run_undo()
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

  local function prompt_filter()
    vim.ui.input({ prompt = "Filter jj operations (/): ", default = view.filter }, function(input)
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
      vim.keymap.set("n", close_key, function() view:close() end, map_opts(buf, "General", "Close Operation Log"))
    end
    vim.keymap.set("n", "R", function() view.reload() end, map_opts(buf, "Ops", "Refresh operation log"))
    vim.keymap.set("n", "/", prompt_filter, map_opts(buf, "Ops", "Filter operations"))
    vim.keymap.set("n", "<Esc>", function()
      if view.filter ~= "" then
        view.set_filter("")
      end
    end, map_opts(buf, "Ops", "Clear filter"))
    vim.keymap.set("n", "u", run_undo, map_opts(buf, "Ops", "Undo last jj operation (jj undo)"))
    vim.keymap.set("n", "<CR>", restore_selected, map_opts(buf, "Ops", "Restore repo to selected operation"))
    vim.keymap.set("n", "r", restore_selected, map_opts(buf, "Ops", "Restore repo to selected operation"))
    if callbacks.open_log then
      vim.keymap.set("n", "L", function()
        callbacks.open_log({ root = view.root, replace_view = view, return_tabpage = view.return_tabpage })
      end, map_opts(buf, "Workspaces", "Switch to Log"))
    end
    if callbacks.open_branches then
      vim.keymap.set("n", "B", function()
        callbacks.open_branches({ root = view.root, replace_view = view, return_tabpage = view.return_tabpage })
      end, map_opts(buf, "Workspaces", "Switch to Bookmarks"))
    end
    if callbacks.open_panel then
      vim.keymap.set("n", "C", function()
        callbacks.open_panel({ root = view.root, replace_view = view })
      end, map_opts(buf, "Workspaces", "Switch to Changes panel"))
    end
  end

  ensure_details_window()
  map_common(view.list_buf, "jj Operation Log")
  if view.details_buf and vim.api.nvim_buf_is_valid(view.details_buf) then
    map_common(view.details_buf, "jj Operation Details")
  end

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
        pcall(vim.api.nvim_win_set_width, view.list_win, math.max(48, math.floor(w * 0.54)))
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
