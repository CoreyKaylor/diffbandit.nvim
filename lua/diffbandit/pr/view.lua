-- GitHub Pull Requests Browser Workspace (`:DiffBandit pr`):
-- Full-width two-pane workspace powered by `gh` CLI.
-- Left pane: filterable PR list across Review Req / Open / Mine / Drafts / Closed
-- with CI status, review decision / draft badges, diff stats, and thread counts.
-- Right pane: live PR preview (branches, labels, CI summary, viewed/thread/commit
-- progress, description, and selectable Changed Files list).
local gh = require("diffbandit.pr.gh")
local git = require("diffbandit.vcs")
local nvim = require("diffbandit.util.nvim")
local ui = require("diffbandit.util.ui")
local keyhelp = require("diffbandit.util.keyhelp")
local config_mod = require("diffbandit.config")
local state = require("diffbandit.state")
local graph_overlay = require("diffbandit.util.graph_overlay")

local M = {}

local WINHL = "Normal:DiffBanditStatus,NormalNC:DiffBanditStatus,CursorLine:DiffBanditCursorLine"
local DETAILS_DEBOUNCE_MS = 45
local line_builder = graph_overlay.line_builder

local function ci_badge(ci)
  if not ci or ci.state == "none" then
    return "·", "DiffBanditMutedText"
  elseif ci.state == "pass" then
    return "✓", "DiffBanditLogAdded"
  elseif ci.state == "fail" then
    return "✗", "DiffBanditLogRemoved"
  end
  return "◐", "DiffBanditLogChanged"
end

local function review_badge(pr)
  if pr.is_draft then
    return "✎", "DiffBanditMutedText"
  elseif pr.review_decision == "APPROVED" then
    return "●", "DiffBanditLogAdded"
  elseif pr.review_decision == "CHANGES_REQUESTED" then
    return "●", "DiffBanditLogRemoved"
  end
  return "○", "DiffBanditLogChanged"
end

local function change_type_hl(change_type)
  local ct = (change_type or ""):upper()
  if ct == "ADDED" then
    return "A", "DiffBanditLogAdded"
  elseif ct == "DELETED" then
    return "D", "DiffBanditLogRemoved"
  elseif ct == "RENAMED" then
    return "R", "DiffBanditLogChanged"
  end
  return "M", "DiffBanditLogChanged"
end

local function viewed_badge(viewed_state)
  if viewed_state == "VIEWED" then
    return "[✓]", "DiffBanditLogAdded"
  elseif viewed_state == "DISMISSED" then
    return "[!]", "DiffBanditLogChanged"
  end
  return "[ ]", "DiffBanditMutedText"
end

local function short_timestamp(ts)
  if not ts or ts == "" then
    return ""
  end
  local d, hm = ts:match("^(%d%d%d%d%-%d%d%-%d%d)T(%d%d:%d%d)")
  if d and hm then
    return d .. " " .. hm
  end
  return ts
end

local function unresolved_count(details)
  local count = 0
  for _, th in ipairs((details and details.threads) or {}) do
    if not th.is_resolved then
      count = count + 1
    end
  end
  return count
end

local function viewed_counts(details)
  local viewed, total = 0, #((details and details.files) or {})
  for _, f in ipairs((details and details.files) or {}) do
    if f.viewed_state == "VIEWED" then
      viewed = viewed + 1
    end
  end
  return viewed, total
end

function M.preview_lines(pr, details, width)
  width = math.max(40, width or 64)
  local lines, marks, file_rows = {}, {}, {}
  local function push(line)
    lines[#lines + 1] = line.text()
    for _, mark in ipairs(line.marks) do
      marks[#marks + 1] = { #lines - 1, mark[1], mark[2], mark[3] }
    end
  end

  if not pr then
    local empty = line_builder()
    empty.add("No pull request selected.", "DiffBanditMutedText")
    push(empty)
    return lines, marks, file_rows
  end

  local title = line_builder()
  title.add(string.format("#%d ", pr.number), "DiffBanditLogHash")
  title.add(pr.title or "", "DiffBanditAccentText")
  push(title)

  local meta = line_builder()
  meta.add(pr.head_ref or "", "DiffBanditLogRef")
  meta.add(" → ", "DiffBanditMutedText")
  meta.add(pr.base_ref or "", "DiffBanditLogHead")
  meta.add("   by ", "DiffBanditMutedText")
  meta.add("@" .. (pr.author or "ghost"), "DiffBanditStatusAccent")
  local updated = short_timestamp(pr.updated_at)
  if updated ~= "" then
    meta.add("   " .. updated, "DiffBanditMutedText")
  end
  push(meta)

  local stat = line_builder()
  local state_lbl = pr.is_draft and "DRAFT" or (pr.state or "OPEN")
  local state_hl = pr.is_draft and "DiffBanditMutedText"
    or (state_lbl == "OPEN" and "DiffBanditLogAdded" or "DiffBanditLogRemoved")
  stat.add(state_lbl, state_hl)
  if pr.review_decision and pr.review_decision ~= "" then
    stat.add(" · ", "DiffBanditMutedText")
    local rd_hl = pr.review_decision == "APPROVED" and "DiffBanditLogAdded"
      or (pr.review_decision == "CHANGES_REQUESTED" and "DiffBanditLogRemoved" or "DiffBanditLogChanged")
    stat.add(pr.review_decision:gsub("_", " "):lower(), rd_hl)
  end
  stat.add(string.format(" · %d files ", pr.changed_files or 0), "DiffBanditMutedText")
  stat.add("+" .. tostring(pr.additions or 0), "DiffBanditLogAdded")
  stat.add("/", "DiffBanditMutedText")
  stat.add("-" .. tostring(pr.deletions or 0), "DiffBanditLogRemoved")
  if pr.labels and #pr.labels > 0 then
    stat.add("   [" .. table.concat(pr.labels, ", ") .. "]", "DiffBanditLogTag")
  end
  push(stat)

  -- CI summary line
  local ci = (details and details.ci) or pr.ci
  local ci_line = line_builder()
  ci_line.add("CI: ", "DiffBanditMutedText")
  if not ci or ci.total == 0 then
    ci_line.add("no checks reported", "DiffBanditMutedText")
  elseif ci.failed > 0 then
    ci_line.add(string.format("✗ %d/%d failed", ci.failed, ci.total), "DiffBanditLogRemoved")
    if ci.failed_names and #ci.failed_names > 0 then
      ci_line.add(" (" .. table.concat(ci.failed_names, ", ") .. ")", "DiffBanditMutedText")
    end
  elseif ci.pending > 0 then
    ci_line.add(string.format("◐ %d/%d pending", ci.pending, ci.total), "DiffBanditLogChanged")
  else
    ci_line.add(string.format("✓ %d/%d passed", ci.passed, ci.total), "DiffBanditLogAdded")
  end
  push(ci_line)

  if details then
    local viewed, total = viewed_counts(details)
    local open_th = unresolved_count(details)
    local rev = line_builder()
    rev.add("Review: ", "DiffBanditMutedText")
    rev.add(string.format("%d/%d viewed", viewed, total), viewed == total and total > 0 and "DiffBanditLogAdded" or "DiffBanditStatusAccent")
    rev.add(" · ", "DiffBanditMutedText")
    rev.add(string.format("%d unresolved %s", open_th, open_th == 1 and "thread" or "threads"), open_th > 0 and "DiffBanditLogRemoved" or "DiffBanditLogAdded")
    rev.add(string.format(" · %d %s", #(details.commits or {}), #(details.commits or {}) == 1 and "commit" or "commits"), "DiffBanditMutedText")
    push(rev)
  else
    local loading = line_builder()
    loading.add("Loading full PR details...", "DiffBanditMutedText")
    push(loading)
  end

  local rule = line_builder()
  rule.add(string.rep("─", math.max(20, width - 2)), "DiffBanditMutedText")
  push(rule)

  local body = vim.trim((details and details.body) or pr.body or "")
  if body == "" then
    local no_desc = line_builder()
    no_desc.add("(no description)", "DiffBanditMutedText")
    push(no_desc)
  else
    local count = 0
    for raw_line in (body .. "\n"):gmatch("([^\r\n]*)\r?\n") do
      count = count + 1
      if count > 18 then
        local more = line_builder()
        more.add("... (press P inside review for full overview)", "DiffBanditMutedText")
        push(more)
        break
      end
      local l = line_builder()
      local hl = raw_line:match("^#+%s") and "DiffBanditStatusAccent" or nil
      l.add(ui.truncate_dotted(raw_line, width - 2), hl)
      push(l)
    end
  end

  lines[#lines + 1] = ""

  if details and details.files then
    local fh = line_builder()
    fh.add(string.format("▾ Changed Files (%d)", #details.files), "DiffBanditStatusAccent")
    fh.add("  [Tab/l: focus · <CR>: open in review]", "DiffBanditMutedText")
    push(fh)

    local open_by_path = {}
    for _, th in ipairs(details.threads or {}) do
      if not th.is_resolved and th.path then
        open_by_path[th.path] = (open_by_path[th.path] or 0) + 1
      end
    end

    for _, f in ipairs(details.files) do
      local fl = line_builder()
      local vb, vhl = viewed_badge(f.viewed_state)
      local ct, chl = change_type_hl(f.change_type)
      fl.add("  ")
      fl.add(vb, vhl)
      fl.add(" ")
      fl.add(ct, chl)
      fl.add("  ")
      fl.add(f.path or "")
      fl.add("  ")
      fl.add("+" .. tostring(f.additions or 0), "DiffBanditLogAdded")
      fl.add("/", "DiffBanditMutedText")
      fl.add("-" .. tostring(f.deletions or 0), "DiffBanditLogRemoved")
      local tc = open_by_path[f.path] or 0
      if tc > 0 then
        fl.add(string.format("  ◆%d", tc), "DiffBanditLogRemoved")
      end
      push(fl)
      file_rows[#lines] = { path = f.path }
    end
  end

  return lines, marks, file_rows
end

local function filter_prs(all_prs, query)
  local trimmed = vim.trim(query or "")
  if trimmed == "" then
    return all_prs
  end
  local out = {}
  for _, pr in ipairs(all_prs or {}) do
    local hay = {
      "#" .. tostring(pr.number),
      pr.title,
      pr.author,
      pr.head_ref,
      pr.base_ref,
      table.concat(pr.labels or {}, " "),
    }
    if graph_overlay.fuzzy_matches(trimmed, hay) then
      out[#out + 1] = pr
    end
  end
  return out
end

local function set_window_options(win)
  nvim.set_window_options(win, {
    number = false,
    relativenumber = false,
    cursorline = true,
    wrap = false,
    signcolumn = "no",
    foldcolumn = "0",
    spell = false,
    list = false,
    winhighlight = WINHL,
  })
end

function M.open(config, opts, callbacks)
  opts = opts or {}
  callbacks = callbacks or {}

  local root, root_err = git.root(opts)
  if not root then
    return nil, root_err or "not inside a Git repository"
  end

  local repo_info, repo_err = gh.detect_repo(root)
  if not repo_info then
    return nil, repo_err
  end

  local filter_idx = 2 -- Default to "Open" so users immediately see active PRs
  if opts.filter then
    for idx, f in ipairs(gh.FILTERS) do
      if f.id == opts.filter then
        filter_idx = idx
        break
      end
    end
  end

  local prs, list_err = gh.list_prs(root, gh.FILTERS[filter_idx].id)
  if not prs then
    return nil, list_err
  end

  local prev_tab = opts.return_tabpage or vim.api.nvim_get_current_tabpage()
  nvim.open_tab()
  local tabpage = vim.api.nvim_get_current_tabpage()

  local list_buf = nvim.make_buffer(nil, {}, { modifiable = false, filetype = "diffbandit-prs" })
  local preview_buf = nvim.make_buffer(nil, {}, { modifiable = false, filetype = "diffbandit-pr-preview" })
  local list_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(list_win, list_buf)
  set_window_options(list_win)

  vim.cmd("rightbelow vsplit")
  local preview_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(preview_win, preview_buf)
  set_window_options(preview_win)
  pcall(vim.api.nvim_win_set_width, preview_win, math.max(44, math.floor(vim.o.columns * 0.45)))
  vim.api.nvim_set_current_win(list_win)

  local ns = vim.api.nvim_create_namespace("DiffBanditPrBrowser" .. tostring(list_buf))
  local preview_ns = vim.api.nvim_create_namespace("DiffBanditPrPreview" .. tostring(preview_buf))

  local view = {
    kind = "prs",
    root = root,
    repo = repo_info,
    _tabpage = tabpage,
    list_win = list_win,
    list_buf = list_buf,
    preview_win = preview_win,
    preview_buf = preview_buf,
    filter_idx = filter_idx,
    query = "",
    all_prs = prs,
    visible_prs = prs,
    row_prs = {},
    file_rows = {},
    details_cache = {},
    disposed = false,
  }

  local details_timer = nil

  local function is_open()
    return not view.disposed
      and vim.api.nvim_tabpage_is_valid(view._tabpage)
      and vim.api.nvim_win_is_valid(view.list_win)
      and vim.api.nvim_buf_is_valid(view.list_buf)
  end

  local function selected_pr()
    if not is_open() then
      return nil
    end
    local row = vim.api.nvim_win_get_cursor(view.list_win)[1]
    return view.row_prs[row]
  end

  local function filter_strip_text()
    local parts = {}
    for idx, f in ipairs(gh.FILTERS) do
      if idx == view.filter_idx then
        parts[#parts + 1] = "[" .. f.label .. "]"
      else
        parts[#parts + 1] = f.label
      end
    end
    return table.concat(parts, "  ")
  end

  local function update_winbars()
    if vim.api.nvim_win_is_valid(view.list_win) then
      local q = view.query ~= "" and ("  /" .. view.query) or ""
      local bar = string.format(
        " PRs (%s) · %s  (%d)%s",
        repo_info.full_name,
        filter_strip_text(),
        #view.visible_prs,
        q
      )
      pcall(vim.api.nvim_set_option_value, "winbar", bar:gsub("%%", "%%%%"), { scope = "local", win = view.list_win })
    end
    if vim.api.nvim_win_is_valid(view.preview_win) then
      local pr = selected_pr()
      local bar = pr and string.format(" PR #%d Preview  (Enter:review  gx:web  g?:help)", pr.number)
        or " PR Preview  (g?:help)"
      pcall(vim.api.nvim_set_option_value, "winbar", bar:gsub("%%", "%%%%"), { scope = "local", win = view.preview_win })
    end
  end

  local function render_preview(pr)
    if not (vim.api.nvim_win_is_valid(view.preview_win) and vim.api.nvim_buf_is_valid(view.preview_buf)) then
      return
    end
    local details = pr and view.details_cache[pr.number] or nil
    local width = nvim.get_window_width(view.preview_win)
    local lines, marks, file_rows = M.preview_lines(pr, details, width)
    view.file_rows = file_rows
    nvim.set_buffer_options(view.preview_buf, { modifiable = true })
    vim.api.nvim_buf_set_lines(view.preview_buf, 0, -1, false, lines)
    nvim.set_buffer_options(view.preview_buf, { modifiable = false })
    vim.api.nvim_buf_clear_namespace(view.preview_buf, preview_ns, 0, -1)
    for _, m in ipairs(marks) do
      pcall(vim.api.nvim_buf_add_highlight, view.preview_buf, preview_ns, m[4], m[1], m[2], m[3])
    end
    update_winbars()
  end

  local function ensure_details(pr)
    if not pr or view.details_cache[pr.number] then
      render_preview(pr)
      return
    end
    render_preview(pr)
    if details_timer then
      pcall(vim.fn.timer_stop, details_timer)
    end
    local num = pr.number
    details_timer = vim.fn.timer_start(DETAILS_DEBOUNCE_MS, function()
      details_timer = nil
      if not is_open() then
        return
      end
      local cur = selected_pr()
      if not cur or cur.number ~= num then
        return
      end
      local details = gh.fetch_pr_details(root, repo_info.owner, repo_info.name, num)
      if details and is_open() then
        view.details_cache[num] = details
        local now_cur = selected_pr()
        if now_cur and now_cur.number == num then
          render_preview(now_cur)
        end
      end
    end)
  end

  local function render_list(keep_number)
    if not is_open() then
      return
    end
    view.visible_prs = filter_prs(view.all_prs, view.query)
    view.row_prs = {}
    local width = math.max(40, nvim.get_window_width(view.list_win))
    local lines, marks = {}, {}

    if #view.visible_prs == 0 then
      local msg = view.query ~= ""
        and string.format("  No PRs matching %q (press / to clear filter)", view.query)
        or string.format("  No %s pull requests in %s", gh.FILTERS[view.filter_idx].label:lower(), repo_info.full_name)
      lines[1] = msg
      marks[1] = { 0, 0, #msg, "DiffBanditMutedText" }
    else
      for _, pr in ipairs(view.visible_prs) do
        local lb = line_builder()
        local ci_g, ci_hl = ci_badge(pr.ci)
        local rv_g, rv_hl = review_badge(pr)
        lb.add(" ")
        lb.add(ci_g, ci_hl)
        lb.add(" ")
        lb.add(rv_g, rv_hl)
        lb.add(" ")
        local num_str = string.format("#%-4d ", pr.number)
        lb.add(num_str, "DiffBanditLogHash")

        local right_meta = string.format(" @%s +%d/-%d", pr.author or "ghost", pr.additions or 0, pr.deletions or 0)
        local details = view.details_cache[pr.number]
        local open_th = details and unresolved_count(details) or 0
        if open_th > 0 then
          right_meta = right_meta .. string.format(" ◆%d", open_th)
        end
        local title_budget = math.max(16, width - 14 - vim.fn.strdisplaywidth(right_meta))
        local title_str = ui.truncate_dotted(pr.title or "", title_budget)
        lb.add(title_str)
        local pad = math.max(1, title_budget - vim.fn.strdisplaywidth(title_str))
        lb.add(string.rep(" ", pad))
        lb.add("@" .. (pr.author or "ghost"), "DiffBanditMutedText")
        lb.add(" ")
        lb.add("+" .. tostring(pr.additions or 0), "DiffBanditLogAdded")
        lb.add("/", "DiffBanditMutedText")
        lb.add("-" .. tostring(pr.deletions or 0), "DiffBanditLogRemoved")
        if open_th > 0 then
          lb.add(string.format(" ◆%d", open_th), "DiffBanditLogRemoved")
        end

        lines[#lines + 1] = lb.text()
        for _, m in ipairs(lb.marks) do
          marks[#marks + 1] = { #lines - 1, m[1], m[2], m[3] }
        end
        view.row_prs[#lines] = pr
      end
    end

    nvim.set_buffer_options(view.list_buf, { modifiable = true })
    vim.api.nvim_buf_set_lines(view.list_buf, 0, -1, false, lines)
    nvim.set_buffer_options(view.list_buf, { modifiable = false })
    vim.api.nvim_buf_clear_namespace(view.list_buf, ns, 0, -1)
    for _, m in ipairs(marks) do
      pcall(vim.api.nvim_buf_add_highlight, view.list_buf, ns, m[4], m[1], m[2], m[3])
    end

    local target_row = 1
    if keep_number then
      for row, pr in pairs(view.row_prs) do
        if pr.number == keep_number then
          target_row = row
          break
        end
      end
    end
    pcall(vim.api.nvim_win_set_cursor, view.list_win, { math.min(target_row, #lines), 0 })
    update_winbars()
    ensure_details(selected_pr())
  end

  local function reload(clear_cache)
    if clear_cache then
      view.details_cache = {}
    end
    local cur = selected_pr()
    local fresh, err = gh.list_prs(root, gh.FILTERS[view.filter_idx].id)
    if not fresh then
      nvim.notify_error(tostring(err), "DiffBandit pr")
      return
    end
    view.all_prs = fresh
    render_list(cur and cur.number)
  end

  local function switch_filter(delta)
    local n = #gh.FILTERS
    view.filter_idx = ((view.filter_idx - 1 + delta) % n) + 1
    reload(false)
  end

  local function close_view()
    if view.disposed then
      return
    end
    view.disposed = true
    if details_timer then
      pcall(vim.fn.timer_stop, details_timer)
      details_timer = nil
    end
    state.unregister_view(view)
    if vim.api.nvim_tabpage_is_valid(view._tabpage) then
      local tabs = vim.api.nvim_list_tabpages()
      if #tabs == 1 then
        vim.cmd("tabnew")
      end
      pcall(vim.api.nvim_set_current_tabpage, view._tabpage)
      pcall(vim.cmd, "tabclose")
    end
    if prev_tab and vim.api.nvim_tabpage_is_valid(prev_tab) then
      pcall(vim.api.nvim_set_current_tabpage, prev_tab)
    end
  end

  local function open_review(preferred_path)
    local pr = selected_pr()
    if not pr then
      return
    end
    if type(callbacks.open_pr) == "function" then
      callbacks.open_pr(pr.number, {
        root = root,
        repo = repo_info,
        details = view.details_cache[pr.number],
        preferred_path = preferred_path,
        return_to = {
          session = view,
          tabpage = view._tabpage,
          context = { number = pr.number },
        },
      })
    end
  end

  local function open_workspace(cb_name)
    local fn = callbacks[cb_name]
    if type(fn) ~= "function" then
      return
    end
    fn({ root = root, replace_view = view, return_tabpage = prev_tab })
  end

  function view:is_open()
    return is_open()
  end

  function view:tabpage()
    return self._tabpage
  end

  function view:focus()
    if is_open() then
      pcall(vim.api.nvim_set_current_tabpage, view._tabpage)
      pcall(vim.api.nvim_set_current_win, view.list_win)
    end
  end

  function view:close()
    close_view()
  end

  function view:reload()
    reload(true)
  end

  function view:restore_from_child(ctx)
    if not is_open() then
      return
    end
    if ctx and ctx.number then
      view.details_cache[ctx.number] = nil
    end
    render_list(ctx and ctx.number)
  end

  local help_key = config_mod.section(config, "navigation").help_key or "g?"
  local close_key = config_mod.close_key(config)
  local function show_help()
    keyhelp.open(vim.api.nvim_get_current_buf(), { title = "Pull Requests", help_key = help_key, close_key = close_key or false })
  end

  local function map(buf, lhs, fn, section, desc)
    if not lhs or lhs == "" then
      return
    end
    vim.keymap.set("n", lhs, fn, keyhelp.opts(buf, section, desc, {
      buffer = buf,
      nowait = true,
      silent = true,
    }))
  end

  for _, buf in ipairs({ list_buf, preview_buf }) do
    map(buf, close_key, close_view, "General", "Close PR browser")
    map(buf, help_key, show_help, "General", "Show key help")
    map(buf, "R", function() reload(true) end, "PRs", "Reload PR list and details")
    map(buf, "f", function() switch_filter(1) end, "PRs", "Next PR filter tab")
    map(buf, "]", function() switch_filter(1) end, "PRs", "Next PR filter tab")
    map(buf, "[", function() switch_filter(-1) end, "PRs", "Previous PR filter tab")
    map(buf, "/", function()
      vim.ui.input({ prompt = "Filter PRs: ", default = view.query }, function(input)
        if input == nil then
          return
        end
        view.query = input
        render_list()
      end)
    end, "PRs", "Fuzzy filter PRs")
    map(buf, "gx", function()
      local pr = selected_pr()
      if not pr then
        return
      end
      local ok, err = gh.open_in_browser(root, pr.number)
      if not ok then
        nvim.notify_error(tostring(err), "DiffBandit pr")
      else
        nvim.notify_info(string.format("Opened PR #%d in browser", pr.number), "DiffBandit pr")
      end
    end, "PRs", "Open PR in browser")
    map(buf, "<Space>", function()
      local pr = selected_pr()
      if not pr then
        return
      end
      local ok, err = gh.checkout_pr(root, pr.number)
      if not ok then
        nvim.notify_error(tostring(err), "DiffBandit pr")
      else
        nvim.notify_info(string.format("Checked out PR #%d (%s)", pr.number, pr.head_ref), "DiffBandit pr")
      end
    end, "PRs", "Checkout PR branch locally (gh pr checkout)")

    -- Single-workbench-tab switching
    map(buf, "C", function() open_workspace("open_panel") end, "Workspaces", "Switch to Changes commit panel")
    map(buf, "L", function() open_workspace("open_log") end, "Workspaces", "Switch to Commit Log workspace")
    map(buf, "B", function() open_workspace("open_branches") end, "Workspaces", "Switch to Branches workspace")
    map(buf, "S", function() open_workspace("open_stashes") end, "Workspaces", "Switch to Stashes workspace")
    map(buf, "O", function() open_workspace("open_reflog") end, "Workspaces", "Switch to Reflog / Ops Time Machine")
  end

  map(list_buf, "<CR>", function() open_review(nil) end, "PRs", "Open selected PR in Review mode")
  map(list_buf, "<Tab>", function()
    if vim.api.nvim_win_is_valid(view.preview_win) then
      vim.api.nvim_set_current_win(view.preview_win)
    end
  end, "PRs", "Focus PR preview / changed files")
  map(list_buf, "l", function()
    if vim.api.nvim_win_is_valid(view.preview_win) then
      vim.api.nvim_set_current_win(view.preview_win)
    end
  end, "PRs", "Focus PR preview / changed files")

  map(preview_buf, "<CR>", function()
    local row = vim.api.nvim_win_get_cursor(view.preview_win)[1]
    local entry = view.file_rows[row]
    open_review(entry and entry.path or nil)
  end, "PRs", "Open PR review (jumping to selected file if on a file row)")
  map(preview_buf, "<Tab>", function()
    if vim.api.nvim_win_is_valid(view.list_win) then
      vim.api.nvim_set_current_win(view.list_win)
    end
  end, "PRs", "Focus PR list")
  map(preview_buf, "h", function()
    if vim.api.nvim_win_is_valid(view.list_win) then
      vim.api.nvim_set_current_win(view.list_win)
    end
  end, "PRs", "Focus PR list")

  local grp = vim.api.nvim_create_augroup("DiffBanditPrBrowser" .. tostring(list_buf), { clear = true })
  vim.api.nvim_create_autocmd("CursorMoved", {
    group = grp,
    buffer = list_buf,
    callback = function()
      if is_open() then
        ensure_details(selected_pr())
      end
    end,
  })
  vim.api.nvim_create_autocmd("TabClosed", {
    group = grp,
    callback = function()
      if not vim.api.nvim_tabpage_is_valid(view._tabpage) then
        view.disposed = true
        state.unregister_view(view)
        pcall(vim.api.nvim_del_augroup_by_id, grp)
      end
    end,
  })

  state.register_view(view)
  render_list(opts.select_number)
  return view, nil
end

return M
