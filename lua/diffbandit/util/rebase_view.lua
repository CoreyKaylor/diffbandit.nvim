-- Visual Interactive Rebase Planner: an IDE-style two-pane workbench for
-- planning `git rebase -i` safely before touching Git history.
--
-- Left pane: editable commit plan (oldest -> newest) with color-coded action
-- pills ([pick], [reword], [squash], [fixup], [drop]), visual fold connectors
-- for squash/fixup, live guardrails, and autostash / reflog safety notice.
--
-- Right pane: live "Resulting History" (Before -> After) preview plus full
-- metadata and changed-files inspector for the commit under the cursor.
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
local PLAN_FIRST_LINE = 5 -- lines 1..4 are header, legend, safety bar, section title
local line_builder = graph_overlay.line_builder
local pad_right = graph_overlay.pad_right
local pad_left = graph_overlay.pad_left

local ACTION_META = {
  pick = { pill = "[pick  ]", hl = "DiffBanditLogAdded" },
  reword = { pill = "[reword]", hl = "DiffBanditGraphHead" },
  squash = { pill = "[squash]", hl = "DiffBanditLogRef" },
  fixup = { pill = "[fixup ]", hl = "DiffBanditLogChanged" },
  drop = { pill = "[drop  ]", hl = "DiffBanditLogRemoved" },
}

local function first_line_of(text)
  if not text or text == "" then
    return ""
  end
  return (text:match("^([^\r\n]*)") or "")
end

local function status_highlight(status)
  if status == "A" or status == "?" then
    return "DiffBanditLogAdded"
  elseif status == "D" then
    return "DiffBanditLogRemoved"
  end
  return "DiffBanditLogChanged"
end

-- Compute the exact resulting commits and summary counts from a rebase plan.
function M.compute_preview(plan)
  local result = {}
  local counts = {
    total = #(plan or {}),
    kept = 0,
    reworded = 0,
    squashed = 0,
    fixups = 0,
    dropped = 0,
  }
  local current = nil
  for _, item in ipairs(plan or {}) do
    local act = item.action or "pick"
    if act == "drop" then
      counts.dropped = counts.dropped + 1
    elseif act == "squash" or act == "fixup" then
      if current then
        if act == "squash" then
          counts.squashed = counts.squashed + 1
          current.squashed = current.squashed + 1
          if item.new_message and vim.trim(item.new_message) ~= "" then
            current.subject = first_line_of(item.new_message)
            current.edited = true
          end
        else
          counts.fixups = counts.fixups + 1
          current.fixups = current.fixups + 1
        end
        current.sources[#current.sources + 1] = item.short_hash
      end
    else
      local subj = (item.new_message and vim.trim(item.new_message) ~= "")
        and first_line_of(item.new_message)
        or (item.subject or "")
      current = {
        hash = item.hash,
        short_hash = item.short_hash,
        subject = subj,
        reworded = act == "reword",
        edited = item.new_message ~= nil and vim.trim(item.new_message) ~= "",
        squashed = 0,
        fixups = 0,
        sources = { item.short_hash },
      }
      if act == "reword" then
        counts.reworded = counts.reworded + 1
      end
      counts.kept = counts.kept + 1
      result[#result + 1] = current
    end
  end
  return result, counts
end

local function format_summary(counts)
  local parts = {}
  if counts.reworded > 0 then
    parts[#parts + 1] = counts.reworded .. " reworded"
  end
  if counts.squashed > 0 then
    parts[#parts + 1] = counts.squashed .. " squashed"
  end
  if counts.fixups > 0 then
    parts[#parts + 1] = counts.fixups .. " fixup"
  end
  if counts.dropped > 0 then
    parts[#parts + 1] = counts.dropped .. " dropped"
  end
  if #parts == 0 then
    return "no changes yet"
  end
  return table.concat(parts, ", ")
end

-- Ensure no orphaned squash/fixup sits as the first non-dropped commit.
local function repair_leading_squash(plan)
  local repaired = false
  for _, item in ipairs(plan or {}) do
    local act = item.action or "pick"
    if act ~= "drop" then
      if act == "squash" or act == "fixup" then
        item.action = "pick"
        repaired = true
      end
      break
    end
  end
  return repaired
end

local function first_active_index(plan)
  for idx, item in ipairs(plan or {}) do
    if (item.action or "pick") ~= "drop" then
      return idx
    end
  end
  return nil
end

-- Open a friendly floating multi-line commit message editor.
local function open_message_editor(title, initial_message, on_save, close_key)
  local buf = nvim.make_buffer(nil, nil, { buftype = "acwrite", bufhidden = "wipe", modifiable = true })
  pcall(vim.api.nvim_buf_set_name, buf, "diffbandit-rebase-message-" .. tostring(buf))
  local lines = vim.split((initial_message or ""):gsub("%s+$", ""), "\n", { plain = true })
  if #lines == 0 then
    lines = { "" }
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].filetype = "gitcommit"
  vim.bo[buf].modified = false

  local width = math.min(82, math.max(52, math.floor(vim.o.columns * 0.6)))
  local height = math.min(18, math.max(8, #lines + 4))
  local row = math.max(1, math.floor((vim.o.lines - height) / 2) - 1)
  local col = math.max(0, math.floor((vim.o.columns - width) / 2))
  local cancel_hint = close_key and (close_key .. " / <Esc>") or "<Esc>"

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = row,
    col = col,
    style = "minimal",
    border = "rounded",
    title = " " .. title .. " ",
    title_pos = "center",
    footer = " :w or <C-s> save  ·  " .. cancel_hint .. " cancel ",
    footer_pos = "center",
  })
  nvim.set_window_options(win, {
    wrap = true,
    linebreak = true,
    spell = vim.go.spell,
    number = false,
    relativenumber = false,
    signcolumn = "no",
  })

  local closed = false
  local function close_editor()
    if closed then
      return
    end
    closed = true
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
  end

  local function save_and_close()
    local cur_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local msg = table.concat(cur_lines, "\n"):gsub("%s+$", "")
    if vim.trim(msg) == "" then
      nvim.notify_error("commit message cannot be empty")
      return
    end
    vim.bo[buf].modified = false
    close_editor()
    on_save(msg)
  end

  vim.api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    callback = save_and_close,
  })
  local map_opts = { buffer = buf, nowait = true, noremap = true, silent = true }
  vim.keymap.set({ "n", "i" }, "<C-s>", function()
    vim.cmd("stopinsert")
    save_and_close()
  end, map_opts)
  if close_key then
    vim.keymap.set("n", close_key, close_editor, map_opts)
  end
  vim.keymap.set("n", "<Esc>", close_editor, map_opts)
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
  local active_op = git.in_progress_operation and git.in_progress_operation(root) or nil
  if active_op then
    return nil, string.format("%s is already in progress — resolve or abort it first (press C for Changes panel)", active_op.label)
  end

  local base_rev = opts.base
  if not base_rev or base_rev == "" then
    -- Default to merge-base with default branch (or HEAD~5 if on default branch).
    local default_br = git.default_branch and git.default_branch(root) or nil
    local cur_br = git.current_branch and git.current_branch(root) or nil
    if default_br and default_br ~= cur_br then
      base_rev = git.merge_base(root, default_br, "HEAD") or default_br
    elseif git.is_revision(root, "HEAD~5") then
      base_rev = "HEAD~5"
    else
      base_rev = "--root"
    end
  end

  local commits, cerr = git.rebase_commits(root, base_rev)
  if not commits then
    return nil, cerr
  end
  if #commits == 0 then
    return nil, "no commits between " .. tostring(base_rev) .. " and HEAD to rebase"
  end

  local head_meta = git.commit_metadata(root, "HEAD")
  local head_short = head_meta and head_meta.short_hash or "HEAD"
  local base_label = base_rev == "--root" and "root"
    or (opts.base_label or (git.commit_metadata(root, base_rev) or {}).short_hash or base_rev)
  local dirty = git.is_worktree_dirty(root)

  local plan = {}
  for _, c in ipairs(commits) do
    plan[#plan + 1] = {
      hash = c.hash,
      short_hash = c.short_hash,
      author = c.author,
      time = c.time,
      subject = c.subject,
      message = c.message,
      is_merge = c.is_merge,
      action = "pick",
      new_message = nil,
    }
  end

  local prev_tab = opts.return_tabpage or vim.api.nvim_get_current_tabpage()
  local view = {
    view_kind = "rebase",
    root = root,
    base_rev = base_rev,
    base_label = base_label,
    head_short = head_short,
    dirty = dirty == true,
    autostash = dirty == true,
    config = config,
    plan = plan,
    details_cache = {},
    details_file_rows = {},
    callbacks = callbacks,
    return_tabpage = prev_tab,
    ns = vim.api.nvim_create_namespace("DiffBanditGitRebase"),
    disposed = false,
  }

  view.buf = nvim.make_buffer("diffbandit-git-rebase", nil, { modifiable = false, bufhidden = "wipe" })
  view.details_buf = nvim.make_buffer("diffbandit-git-rebase-details", nil, { modifiable = false, bufhidden = "wipe" })

  if opts.fill then
    view.win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(view.win, view.buf)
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
  local details_w = math.max(38, math.floor(total_w * 0.48))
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

  local function selected_index()
    if not (view.win and vim.api.nvim_win_is_valid(view.win)) then
      return nil
    end
    local row = vim.api.nvim_win_get_cursor(view.win)[1]
    local idx = row - PLAN_FIRST_LINE + 1
    if idx >= 1 and idx <= #view.plan then
      return idx
    end
    return nil
  end

  local function set_cursor_index(idx)
    if not (view.win and vim.api.nvim_win_is_valid(view.win)) then
      return
    end
    idx = math.max(1, math.min(#view.plan, idx))
    pcall(vim.api.nvim_win_set_cursor, view.win, { PLAN_FIRST_LINE + idx - 1, 0 })
  end

  local function render_plan()
    if not (view.buf and vim.api.nvim_buf_is_valid(view.buf)) then
      return
    end
    graph_overlay.ensure_highlights()
    local width = (view.win and vim.api.nvim_win_is_valid(view.win))
      and math.max(44, vim.api.nvim_win_get_width(view.win))
      or 72
    local _, counts = M.compute_preview(view.plan)
    local summary = format_summary(counts)

    local lines = {}
    local marks = {}
    local function push(line)
      lines[#lines + 1] = line.text()
      for _, mark in ipairs(line.marks) do
        marks[#marks + 1] = { #lines - 1, mark[1], mark[2], mark[3] }
      end
    end

    -- Row 1: Title + live Before -> After counts
    local header = line_builder()
    if width >= 58 then
      header.add("Interactive Rebase onto ", "DiffBanditStatusAccent")
      header.add(view.base_label, "DiffBanditLogRef")
      header.add(string.format("  ·  %d → %d commits", counts.total, counts.kept), "DiffBanditStatusAccent")
      if width >= 72 then
        header.add(" (" .. ui.truncate_display(summary, math.max(12, width - vim.fn.strdisplaywidth(header.text()) - 14)) .. ")", "DiffBanditMutedText")
      end
    else
      header.add("Rebase onto ", "DiffBanditStatusAccent")
      header.add(ui.truncate_display(view.base_label, 12), "DiffBanditLogRef")
      header.add(string.format(" (%d → %d)", counts.total, counts.kept), "DiffBanditStatusAccent")
    end
    push(header)

    -- Row 2: Friendly one-line action legend
    local legend = line_builder()
    local legend_items = {
      { "p", " pick  " },
      { "r", " reword  " },
      { "s", " squash  " },
      { "f", " fixup  " },
      { "d", " drop  " },
      { "J/K", " move  " },
      { "x", " execute" },
    }
    local legend_close = config_mod.close_key(view.config)
    if legend_close then
      legend_items[#legend_items][2] = " execute  "
      legend_items[#legend_items + 1] = { legend_close, " cancel" }
    end
    for _, item in ipairs(legend_items) do
      legend.add(item[1], "DiffBanditGraphHead")
      legend.add(item[2], "DiffBanditMutedText")
    end
    push(legend)

    -- Row 3: Safety & worktree status bar
    local safety = line_builder()
    if view.dirty then
      safety.add("⚠ Dirty worktree", "DiffBanditLogChanged")
      safety.add("  ·  --autostash: ", "DiffBanditMutedText")
      safety.add(view.autostash and "ON" or "OFF", view.autostash and "DiffBanditLogAdded" or "DiffBanditLogRemoved")
      safety.add(" (A)  ·  HEAD: ", "DiffBanditMutedText")
      safety.add(view.head_short, "DiffBanditLogHash")
    else
      safety.add("✓ Clean worktree", "DiffBanditLogAdded")
      safety.add("  ·  HEAD before rebase: ", "DiffBanditMutedText")
      safety.add(view.head_short, "DiffBanditLogHash")
      safety.add(" (safe in reflog)", "DiffBanditMutedText")
    end
    push(safety)

    -- Row 4: Section label
    local sec = line_builder()
    sec.add("▾ Rebase Plan (applied oldest → newest)", "DiffBanditStatusAccent")
    push(sec)

    -- Rows 5..N: Commit plan rows
    local now = os.time()
    local num_w = #tostring(#view.plan)
    local hash_w, age_w = 0, 0
    for _, item in ipairs(view.plan) do
      hash_w = math.max(hash_w, #(item.short_hash or ""))
      age_w = math.max(age_w, #graph_overlay.age(item.time, now))
    end

    for idx, item in ipairs(view.plan) do
      local act = item.action or "pick"
      local meta = ACTION_META[act] or ACTION_META.pick
      local is_fold = act == "squash" or act == "fixup"
      local is_drop = act == "drop"

      local line = line_builder()
      line.add(pad_left(tostring(idx), num_w) .. " ", "DiffBanditMutedText")
      if is_fold then
        line.add("╰─▲ ", meta.hl)
      else
        line.add("    ")
      end
      line.add(meta.pill, meta.hl)
      line.add("  ")
      line.add(pad_right(item.short_hash or "", hash_w), is_drop and "DiffBanditMutedText" or "DiffBanditLogHash")
      line.add(" ")
      if age_w > 0 then
        line.add(pad_left(graph_overlay.age(item.time, now), age_w), "DiffBanditMutedText")
        line.add("  ")
      end

      local display_subj = item.subject or ""
      local subj_hl = is_drop and "DiffBanditMutedText" or nil
      if item.new_message and vim.trim(item.new_message) ~= "" then
        line.add("✎ ", "DiffBanditGraphHead")
        display_subj = first_line_of(item.new_message)
        subj_hl = "DiffBanditGraphHead"
      end
      local rem = math.max(10, width - vim.fn.strdisplaywidth(line.text()) - 1)
      line.add(ui.truncate_dotted(display_subj, rem), subj_hl)
      push(line)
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

  local function render_details(details)
    if not (view.details_buf and vim.api.nvim_buf_is_valid(view.details_buf)) then
      return
    end
    local width = (view.details_win and vim.api.nvim_win_is_valid(view.details_win))
      and math.max(36, vim.api.nvim_win_get_width(view.details_win))
      or 60
    local lines, marks, file_rows = {}, {}, {}
    local function push(line)
      lines[#lines + 1] = line.text()
      for _, mark in ipairs(line.marks) do
        marks[#marks + 1] = { #lines - 1, mark[1], mark[2], mark[3] }
      end
    end

    -- Section 1: Live Resulting History Preview
    local preview, counts = M.compute_preview(view.plan)
    local phead = line_builder()
    phead.add(string.format("▾ Resulting History (%d → %d commits)", counts.total, counts.kept), "DiffBanditStatusAccent")
    if counts.dropped > 0 then
      phead.add(string.format("  ·  %d dropped", counts.dropped), "DiffBanditLogRemoved")
    end
    push(phead)

    if #preview == 0 then
      local empty = line_builder()
      empty.add("  (all commits dropped — branch will match " .. view.base_label .. ")", "DiffBanditLogRemoved")
      push(empty)
    else
      for p_idx, entry in ipairs(preview) do
        local line = line_builder()
        line.add("  ● ", entry.reworded and "DiffBanditGraphHead" or "DiffBanditGraphLane0")
        line.add(tostring(p_idx) .. ". ", "DiffBanditMutedText")
        local badges = {}
        if entry.reworded or entry.edited then
          badges[#badges + 1] = { "[reword]", "DiffBanditGraphHead" }
        end
        if entry.squashed > 0 then
          badges[#badges + 1] = { string.format("[+%d squash]", entry.squashed), "DiffBanditLogRef" }
        end
        if entry.fixups > 0 then
          badges[#badges + 1] = { string.format("[+%d fixup]", entry.fixups), "DiffBanditLogChanged" }
        end
        for _, b in ipairs(badges) do
          line.add(b[1] .. " ", b[2])
        end
        local rem = math.max(10, width - vim.fn.strdisplaywidth(line.text()) - 1)
        line.add(ui.truncate_dotted(entry.subject, rem))
        push(line)
      end
    end

    lines[#lines + 1] = ""

    -- Section 2: Selected Commit Inspector
    local idx = selected_index()
    local item = idx and view.plan[idx] or nil
    if not item then
      local hint = line_builder()
      hint.add("Select a commit in the plan to inspect its message & files", "DiffBanditMutedText")
      push(hint)
    else
      local chead = line_builder()
      chead.add("▾ Selected Commit  ", "DiffBanditStatusAccent")
      chead.add(item.short_hash or "", "DiffBanditLogHash")
      local meta = ACTION_META[item.action or "pick"] or ACTION_META.pick
      chead.add("  " .. meta.pill, meta.hl)
      push(chead)

      if details then
        local auth = line_builder()
        auth.add(pad_right("Author", 8), "DiffBanditMutedText")
        auth.add((details.author or item.author or "") .. (details.author_date and ("  ·  " .. details.author_date) or ""))
        push(auth)
      end

      lines[#lines + 1] = ""
      local msg_text = (item.new_message and vim.trim(item.new_message) ~= "")
        and item.new_message
        or (details and table.concat(details.message or {}, "\n") or item.message or item.subject or "")
      if item.new_message and vim.trim(item.new_message) ~= "" then
        local ed_label = line_builder()
        ed_label.add("Edited message (press e to refine):", "DiffBanditGraphHead")
        push(ed_label)
      end
      for m_idx, mline in ipairs(vim.split(msg_text, "\n", { plain = true })) do
        local ml = line_builder()
        ml.add(mline, m_idx == 1 and "DiffBanditAccentText" or nil)
        push(ml)
      end
      lines[#lines + 1] = ""

      if details and details.files then
        local files = details.files
        local added, removed = 0, 0
        for _, f in ipairs(files) do
          added = added + (f.added or 0)
          removed = removed + (f.removed or 0)
        end
        local fsum = line_builder()
        fsum.add(string.format("▾ %d %s changed", #files, #files == 1 and "file" or "files"), "DiffBanditStatusAccent")
        if #files > 0 then
          fsum.add("  ")
          fsum.add("+" .. added, "DiffBanditLogAdded")
          fsum.add(" ")
          fsum.add("-" .. removed, "DiffBanditLogRemoved")
        end
        push(fsum)

        local aw, rw = 0, 0
        for _, f in ipairs(files) do
          if not f.binary then
            aw = math.max(aw, #tostring(f.added or 0) + 1)
            rw = math.max(rw, #tostring(f.removed or 0) + 1)
          end
        end
        for _, f in ipairs(files) do
          local fl = line_builder()
          fl.add("  ")
          fl.add(f.status or "M", status_highlight(f.status))
          fl.add("  ")
          if f.binary then
            fl.add(pad_right("bin", aw + 1 + rw), "DiffBanditMutedText")
          else
            fl.add(pad_left("+" .. (f.added or 0), aw), "DiffBanditLogAdded")
            fl.add(" ")
            fl.add(pad_right("-" .. (f.removed or 0), rw), "DiffBanditLogRemoved")
          end
          fl.add("  ")
          if f.old_path then
            fl.add(f.old_path .. " → ", "DiffBanditMutedText")
          end
          fl.add(f.path or "")
          push(fl)
          file_rows[#lines] = { path = f.path, old_path = f.old_path }
        end
      else
        local loading = line_builder()
        loading.add("  loading changed files…", "DiffBanditMutedText")
        push(loading)
      end
    end

    view.details_file_rows = file_rows
    nvim.set_buffer_options(view.details_buf, { modifiable = true })
    vim.api.nvim_buf_set_lines(view.details_buf, 0, -1, false, lines)
    vim.api.nvim_buf_clear_namespace(view.details_buf, view.ns, 0, -1)
    for _, mark in ipairs(marks) do
      vim.api.nvim_buf_set_extmark(view.details_buf, view.ns, mark[1], mark[2], { end_col = mark[3], hl_group = mark[4] })
    end
    nvim.set_buffer_options(view.details_buf, { modifiable = false })
  end

  local function show_details()
    if view.disposed then
      return
    end
    local idx = selected_index()
    local item = idx and view.plan[idx] or nil
    if not item then
      render_details(nil)
      return
    end
    local cached = view.details_cache[item.hash]
    if cached then
      render_details(cached)
      return
    end
    render_details(nil)
    git.commit_details_async(view.root, item.hash, nil, function(details)
      if view.disposed or not vim.api.nvim_buf_is_valid(view.buf) then
        return
      end
      if details then
        view.details_cache[item.hash] = details
        local cur_idx = selected_index()
        if cur_idx and view.plan[cur_idx] and view.plan[cur_idx].hash == item.hash then
          render_details(details)
        end
      end
    end)
  end

  local function schedule_details()
    ui.reschedule_once(view, "details_pending", show_details, DETAILS_DEBOUNCE_MS)
  end

  local function rerender()
    render_plan()
    show_details()
  end

  function view.preview_history()
    return M.compute_preview(view.plan)
  end

  -- Programmatic & interactive action setter with IDE guardrails.
  function view.set_action(idx, action, new_message)
    local item = view.plan[idx]
    if not item then
      return false, "no commit selected"
    end
    if action == "squash" or action == "fixup" then
      local first_act = first_active_index(view.plan)
      if not first_act or idx <= first_act then
        local msg = "first active commit cannot be squashed or fixup'd (nothing above it to fold into)"
        nvim.notify_warn(msg)
        return false, msg
      end
    end
    item.action = action
    if new_message ~= nil then
      item.new_message = new_message
    elseif action == "pick" or action == "fixup" or action == "drop" then
      item.new_message = nil
    end
    if repair_leading_squash(view.plan) then
      nvim.notify_info("promoted next commit to pick (cannot start rebase with squash/fixup)")
    end
    rerender()
    return true, nil
  end

  function view.move_item(idx, delta)
    local target = idx + delta
    if target < 1 or target > #view.plan then
      return false
    end
    view.plan[idx], view.plan[target] = view.plan[target], view.plan[idx]
    if repair_leading_squash(view.plan) then
      nvim.notify_info("promoted leading commit to pick (cannot start rebase with squash/fixup)")
    end
    rerender()
    set_cursor_index(target)
    return true
  end

  local function close_view(close_opts)
    close_opts = close_opts or {}
    if view.disposed then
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

  function view.execute(exec_opts)
    exec_opts = exec_opts or {}
    local _, counts = M.compute_preview(view.plan)
    if view.dirty and not view.autostash then
      nvim.notify_error("worktree has uncommitted changes — press A to enable --autostash or stash first")
      return false, "dirty worktree", false
    end
    if not exec_opts.skip_confirm then
      local extra = counts.kept == 0
        and "\nWARNING: All commits are marked drop!"
        or ""
      local stash_note = view.dirty and view.autostash and "\nUncommitted changes will be auto-stashed and reapplied." or ""
      local prompt = string.format(
        "Execute interactive rebase onto %s?\n%d → %d commits (%s).%s%s",
        view.base_label, counts.total, counts.kept, format_summary(counts), stash_note, extra
      )
      local choice = vim.fn.confirm(prompt, "&Execute\n&Cancel", 1)
      if choice ~= 1 then
        return false, "cancelled", false
      end
    end

    local ok, msg, conflicted = git.execute_interactive_rebase(view.root, view.base_rev, view.plan, {
      autostash = view.autostash,
    })
    if not ok then
      nvim.notify_error("rebase failed: " .. tostring(msg))
      return false, msg, false
    end

    close_view({ replacing = conflicted })
    if conflicted then
      nvim.notify_warn(tostring(msg))
      if callbacks.on_conflict then
        callbacks.on_conflict(view.root)
      end
    else
      nvim.notify_info(string.format("rebase complete (%d → %d commits)", counts.total, counts.kept))
      if callbacks.on_repo_changed then
        callbacks.on_repo_changed(view.root)
      end
    end
    return true, msg, conflicted
  end

  local function edit_message_at_cursor(set_reword)
    local idx = selected_index()
    if not idx then
      return
    end
    local item = view.plan[idx]
    local initial = (item.new_message and vim.trim(item.new_message) ~= "")
      and item.new_message
      or (item.message or item.subject or "")
    if set_reword and item.action ~= "squash" then
      item.action = "reword"
      rerender()
    end
    open_message_editor("Commit message (" .. (item.short_hash or "") .. ")", initial, function(msg)
      if view.disposed then
        return
      end
      item.new_message = msg
      if set_reword and item.action ~= "squash" then
        item.action = "reword"
      end
      rerender()
    end, config_mod.close_key(config))
  end

  local function open_commit_diff(preferred_path)
    local idx = selected_index()
    local item = idx and view.plan[idx] or nil
    if not item or not callbacks.open_commit then
      return
    end
    callbacks.open_commit(item.hash, {
      root = view.root,
      preferred_path = preferred_path,
      return_to = {
        session = view,
        tabpage = view:tabpage(),
        context = { win = vim.api.nvim_get_current_win() },
      },
    })
  end

  local function move_cursor(delta)
    local cur = selected_index() or 1
    local target = math.max(1, math.min(#view.plan, cur + delta))
    set_cursor_index(target)
    schedule_details()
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
  local group = vim.api.nvim_create_augroup("DiffBanditGitRebase" .. view.buf, { clear = true })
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
    callback = schedule_details,
  })
  vim.api.nvim_create_autocmd("WinResized", {
    group = group,
    callback = function()
      if view.disposed then
        return
      end
      local resized = vim.v.event.windows or {}
      if vim.tbl_contains(resized, view.win) then
        render_plan()
      end
      if vim.tbl_contains(resized, view.details_win) then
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
      vim.keymap.set("n", close_key, function() close_view() end, map_opts(buf, "General", "Cancel and close Rebase Planner"))
    end
    vim.keymap.set("n", "<Tab>", switch_focus, map_opts(buf, "General", "Switch focus between plan and preview/inspector"))
    vim.keymap.set("n", "x", function() view.execute() end, map_opts(buf, "Rebase", "Execute interactive rebase plan"))
    vim.keymap.set("n", "A", function()
      view.autostash = not view.autostash
      render_plan()
    end, map_opts(buf, "Rebase", "Toggle --autostash for uncommitted changes"))
  end

  map_common(view.buf, "Interactive rebase planner")
  vim.keymap.set("n", "j", function() move_cursor(1) end, map_opts(view.buf, "Rebase", "Next commit in plan"))
  vim.keymap.set("n", "k", function() move_cursor(-1) end, map_opts(view.buf, "Rebase", "Previous commit in plan"))
  vim.keymap.set("n", "p", function()
    local idx = selected_index()
    if idx then view.set_action(idx, "pick") end
  end, map_opts(view.buf, "Rebase", "Mark commit as pick"))
  vim.keymap.set("n", "r", function()
    edit_message_at_cursor(true)
  end, map_opts(view.buf, "Rebase", "Reword commit (edit message inline)"))
  vim.keymap.set("n", "e", function()
    edit_message_at_cursor(false)
  end, map_opts(view.buf, "Rebase", "Edit commit / squash message inline"))
  vim.keymap.set("n", "s", function()
    local idx = selected_index()
    if idx then view.set_action(idx, "squash") end
  end, map_opts(view.buf, "Rebase", "Squash commit into commit above (keep message)"))
  vim.keymap.set("n", "f", function()
    local idx = selected_index()
    if idx then view.set_action(idx, "fixup") end
  end, map_opts(view.buf, "Rebase", "Fixup commit into commit above (discard message)"))
  vim.keymap.set("n", "d", function()
    local idx = selected_index()
    if idx then view.set_action(idx, "drop") end
  end, map_opts(view.buf, "Rebase", "Drop commit from history"))
  vim.keymap.set("n", "J", function()
    local idx = selected_index()
    if idx then view.move_item(idx, 1) end
  end, map_opts(view.buf, "Rebase", "Move commit down (later in rebase)"))
  vim.keymap.set("n", "K", function()
    local idx = selected_index()
    if idx then view.move_item(idx, -1) end
  end, map_opts(view.buf, "Rebase", "Move commit up (earlier in rebase)"))
  vim.keymap.set("n", "<CR>", function()
    open_commit_diff(nil)
  end, map_opts(view.buf, "Rebase", "Inspect commit diff in DiffBandit"))

  map_common(view.details_buf, "Interactive rebase preview")
  vim.keymap.set("n", "<CR>", function()
    local row = vim.api.nvim_win_get_cursor(view.details_win)[1]
    open_commit_diff((view.details_file_rows or {})[row])
  end, map_opts(view.details_buf, "Rebase", "Inspect selected file diff in DiffBandit"))

  render_plan()
  set_cursor_index(1)
  show_details()

  return view, nil
end

return M
