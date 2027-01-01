local nvim = require("diffbandit.util.nvim")
local state = require("diffbandit.state")
local diff_mod = require("diffbandit.diff")
local Session = require("diffbandit.session")
local highlights = require("diffbandit.highlights")
local git_mod = require("diffbandit.vcs")
local fugitive = require("diffbandit.git.fugitive")
local source_mod = require("diffbandit.util.source")
local text = require("diffbandit.util.text")
local document = require("diffbandit.util.document")
local CommitPanel = require("diffbandit.panel.commit_host")

-- Views most launches never open load on first use.
local function lazy(name)
  return setmetatable({}, {
    __index = function(_, key)
      return require(name)[key]
    end,
  })
end
local Merge = lazy("diffbandit.merge")
local Folder = lazy("diffbandit.folder")
local git_workflows = lazy("diffbandit.git.workflows")
local queue_host = require("diffbandit.host.queue")
local config_mod = require("diffbandit.config")
local events = require("diffbandit.events")

local M = {}

M.engine = require("diffbandit.engine")

local function configure_theme_refresh(config)
  if state.theme_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, state.theme_augroup)
    state.theme_augroup = nil
  end

  local theme = config_mod.section(config, "ui", "theme")
  if theme.auto_refresh == false then
    return
  end

  state.theme_augroup = vim.api.nvim_create_augroup("DiffBanditTheme", { clear = true })
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = state.theme_augroup,
    callback = function()
      highlights.apply(state.get_config())
      state.highlights_ready = true
    end,
  })
end

local function ensure_highlights(config)
  if not state.highlights_ready then
    highlights.apply(config or state.get_config())
    configure_theme_refresh(config or state.get_config())
    state.highlights_ready = true
  end
end

function M.setup(opts)
  local config = state.set_config(opts)
  highlights.apply(config)
  configure_theme_refresh(config)
  state.highlights_ready = true
  require("diffbandit.git.fugitive_auto").setup(config)
  return config
end

local function start_session(left_source, right_source, opts)
  local config = state.get_config()
  ensure_highlights(config)
  local session, err = Session.start({ left = left_source, right = right_source }, config, opts)
  if not session then
    return nil, err
  end
  state.register(session)
  events.emit("DiffBanditSessionOpen", events.snapshot(session))
  return session
end

local function live_session(tabpage)
  local session = state.sessions[tabpage or vim.api.nvim_get_current_tabpage()]
  if session and not session.disposed then
    return session
  end
  return nil
end

local function live_panel(tabpage)
  local panel = state.panels[tabpage or vim.api.nvim_get_current_tabpage()]
  if panel and not panel.disposed then
    return panel
  end
  return nil
end

local function current_session()
  return live_session()
end

local function current_panel()
  return live_panel()
end

local CONTENT_BUF_FIELDS = {
  "left_buf",
  "right_buf",
  "local_buf",
  "result_buf",
  "remote_buf",
}

local function host_owns_buf(host, bufnr)
  if not host or host.disposed then
    return false
  end
  for i = 1, #CONTENT_BUF_FIELDS do
    if host[CONTENT_BUF_FIELDS[i]] == bufnr then
      return true
    end
  end
  local editable = host.right and host.right.editable
  if editable and editable.bufnr == bufnr then
    return true
  end
  local panel = host.panel
  if panel and (panel.nav_buf == bufnr or panel.commit_buf == bufnr) then
    return true
  end
  return false
end

local function any_live(map)
  for _, host in pairs(map) do
    if host and not host.disposed then
      return true
    end
  end
  return false
end

function M.has_session(tabpage)
  return live_session(tabpage) ~= nil
end

function M.has_any_session()
  return any_live(state.sessions)
end

function M.owns_buffer(bufnr)
  bufnr = tonumber(bufnr)
  if not bufnr then
    return false
  end
  for _, session in pairs(state.sessions) do
    if host_owns_buf(session, bufnr) then
      return true
    end
  end
  for _, panel in pairs(state.panels) do
    if host_owns_buf(panel, bufnr) then
      return true
    end
  end
  return false
end

-- Tabpage handles and bufnrs are both integers, so a bare number is
-- ambiguous. Use { tab = } / { buf = } or the named predicates.
function M.is_running(query)
  if query == nil then
    return M.has_session()
  end
  if type(query) ~= "table" then
    return false
  end

  local include_panel = query.panel == true
  if query.any then
    return M.has_any_session() or (include_panel and any_live(state.panels))
  end
  if query.buf ~= nil then
    return M.owns_buffer(query.buf)
  end
  if query.tab ~= nil or include_panel then
    local tab = query.tab
    if tab == nil or tab == true or tab == 0 then
      tab = vim.api.nvim_get_current_tabpage()
    end
    return M.has_session(tab) or (include_panel and live_panel(tab) ~= nil)
  end
  return false
end

-- Curated snapshot of the live session in `tabpage` (default: current tab), or
-- nil when there is none. The snapshot is a fresh, deep-copy-safe table.
function M.get_session(tabpage)
  local session = live_session(tabpage)
  if not session then
    return nil
  end
  return events.snapshot(session)
end

-- Curated snapshots of every live session, sorted by tabpage.
function M.get_sessions()
  local tabs = {}
  for tabpage, session in pairs(state.sessions) do
    if session and not session.disposed then
      tabs[#tabs + 1] = tabpage
    end
  end
  table.sort(tabs)
  local snapshots = {}
  for i, tabpage in ipairs(tabs) do
    snapshots[i] = events.snapshot(state.sessions[tabpage])
  end
  return snapshots
end

-- File-queue view for the live session in `tabpage` (default: current tab), or
-- nil when there is no session or the session has no file queue.
function M.get_session_files(tabpage)
  local session = live_session(tabpage)
  if not (session and session.file_queue) then
    return nil
  end
  return events.files_data(session)
end

-- Jump the queue-backed session in `tabpage` (default: current tab) to the
-- entry whose path or old_path matches `path`. Returns true on success.
-- Called with a single argument, that argument is the path and the current
-- tab's session is used (matching the other getters' optional tabpage).
-- The path may be git-relative or absolute (normalized against the queue root).
function M.goto_file(tabpage, path)
  if type(tabpage) == "string" and path == nil then
    path = tabpage
    tabpage = nil
  end
  if type(path) ~= "string" or path == "" then
    return false
  end
  local session = live_session(tabpage)
  local queue = session and session.file_queue
  if not queue then
    return false
  end
  local relative = queue.root and git_mod.relpath(queue.root, path) or nil
  local candidates = { path, relative }
  for i, entry in ipairs(queue.entries or {}) do
    for _, candidate in ipairs(candidates) do
      if entry.path == candidate or entry.old_path == candidate then
        if (entry.status == "U" or entry.kind == "unmerged") and type(session.open_merge_file) == "function" then
          return session:open_merge_file(i, {})
        end
        return session:goto_queue_file(i, "top")
      end
    end
  end
  return false
end

local function call_current_session(method, ...)
  local session = current_session()
  if not session then
    nvim.notify_info("no active DiffBandit session")
    return nil
  end
  if type(session[method]) ~= "function" then
    nvim.notify_error("unsupported action " .. method)
    return nil
  end
  return session[method](session, ...)
end

local function load_queue_entry(queue, start_index, step)
  local sources, index, err = queue_host.load_sources({ file_queue = queue }, start_index, step)
  if not sources then
    return nil, err
  end
  queue.index = index
  return sources, nil
end

-- A side that shows a file on disk, with what live reload needs to read it again.
local function disk_side(path, read)
  local function load()
    local source, err = read()
    if source then
      source.disk_path = document.normalize_path(path) or path
      source.reread = load
    end
    return source, err
  end
  return load()
end

function M.files(left_path, right_path, opts)
  opts = opts or {}
  local config = state.get_config()
  local left_source, left_err

  -- The same file on both sides would share one buffer between the panes;
  -- keep the left a read-only snapshot then.
  local same_file = document.normalize_path(left_path) == document.normalize_path(right_path)
  if opts.editable_left and not same_file then
    left_source, left_err = disk_side(left_path, function()
      return document.source_from_file_or_buffer(left_path, opts.left_label, {
        editable = { target = "file" },
      }, function()
        return source_mod.from_file(left_path, opts.left_label, config)
      end)
    end)
  else
    left_source, left_err = disk_side(left_path, function()
      return source_mod.from_file(left_path, opts.left_label, config)
    end)
  end

  if not left_source then
    return nil, left_err
  end

  local right_source, right_err = disk_side(right_path, function()
    return document.source_from_file_or_buffer(right_path, opts.right_label, {
      editable = { target = "file" },
    }, function()
      return source_mod.from_file(right_path, opts.right_label, config)
    end)
  end)
  if not right_source then
    return nil, right_err
  end

  return start_session(left_source, right_source, opts)
end

function M.buffers(bufnr_a, bufnr_b, opts)
  opts = opts or {}
  bufnr_a = bufnr_a == 0 and vim.api.nvim_get_current_buf() or bufnr_a
  bufnr_b = bufnr_b == 0 and vim.api.nvim_get_current_buf() or bufnr_b

  local left_source = source_mod.from_buffer(bufnr_a, opts.left_label)
  local right_source = source_mod.from_buffer(bufnr_b, opts.right_label)

  local function attach(source, bufnr)
    source.editable = {
      target = "buffer",
      bufnr = bufnr,
      path = source.path,
      saved_bufhidden = vim.bo[bufnr].bufhidden,
    }
  end

  if opts.editable_left and bufnr_a ~= bufnr_b then
    attach(left_source, bufnr_a)
  end
  if opts.editable_right ~= false then
    attach(right_source, bufnr_b)
  end

  return start_session(left_source, right_source, opts)
end

-- The buffer against the file it was read from: what :w would change. The
-- disk side is read again whenever the buffer is written or re-read.
function M.orig(bufnr, opts)
  opts = opts or {}
  if bufnr == nil or bufnr == 0 then
    bufnr = vim.api.nvim_get_current_buf()
  end
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return nil, "invalid buffer"
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" or vim.bo[bufnr].buftype ~= "" then
    return nil, "the buffer is not a file"
  end
  local config = state.get_config()
  local path = document.normalize_path(name) or name
  local display = vim.fn.fnamemodify(path, ":~:.")

  local right = document.source_from_buffer(bufnr, opts.right_label or (display .. " (buffer)"), {
    ref_label = "buffer",
    display_path = display,
  })
  right.editable = {
    target = "file",
    bufnr = bufnr,
    path = path,
    disk_snapshot = document.disk_text(path),
  }

  local function read_disk()
    local encoding = vim.api.nvim_buf_is_valid(bufnr) and vim.bo[bufnr].fileencoding or nil
    local left, err = source_mod.from_disk(path, opts.left_label or (display .. " (disk)"), config, encoding)
    if not left then
      return nil, err
    end
    left.ref_label = left.missing_on_disk and "not on disk" or "disk"
    left.display_path = display
    if not (left.binary_hex or left.binary_hidden) then
      left.filetype = right.filetype
    end
    left.reload = read_disk
    left.disk_path = path
    return left
  end

  local left, left_err = read_disk()
  if not left then
    return nil, left_err
  end
  return start_session(left, right, opts)
end

function M.git(opts)
  opts = opts or {}
  local config = state.get_config()
  ensure_highlights(config)
  local git_config = vim.tbl_extend("force", {}, config.git or {}, {
    hex = (config.ui or {}).hex or {},
  })
  -- Opened from a quickfix entry with no comparison asked for: show the entry's.
  local entry, items, idx, context
  if not opts.mode and not opts.base then
    entry, items, idx, context = fugitive.current_entry()
    local target = entry
      and fugitive.entry_target(vim.api.nvim_buf_get_name(entry.bufnr), fugitive.context_item(context, idx))
    local root = target and target.comparison and git_mod.root(opts)
    local entry_opts = root and git_mod.with_comparison(root, opts, target.comparison)
    if entry_opts then
      opts = entry_opts
    else
      entry = nil
    end
  end
  local queue, err = git_mod.queue(opts, git_config)
  if not queue then
    return nil, err
  end

  local loaded, load_err = load_queue_entry(queue, queue.index or 1, 1)
  if not loaded then
    return nil, load_err
  end

  local session, start_err = start_session(loaded.left, loaded.right, { queue = queue, chunk_position = "top" })
  if session and entry then
    session:follow_quickfix_entry(entry, items, idx, context)
  end
  return session, start_err
end

local function git_config_for(config)
  return vim.tbl_extend("force", {}, config.git or {}, {
    hex = (config.ui or {}).hex or {},
  })
end

local function start_review_queue(queue, opts)
  opts = opts or {}
  local loaded, load_err = load_queue_entry(queue, queue.index or 1, 1)
  if not loaded then
    return nil, load_err
  end
  return start_session(loaded.left, loaded.right, {
    queue = queue,
    chunk_position = "top",
    panel = true,
    panel_mode = "review",
    panel_initial_selection = queue.index or 1,
    panel_details = require("diffbandit.panel").review_details(queue),
    return_to = opts.return_to,
    fold_unchanged = opts.fold_unchanged,
    fold_context = opts.fold_context,
  })
end

-- The entry for preferred_path, following a rename in either direction so
-- walking a file's history stays on that file.
local function queue_index_for_path(queue, preferred)
  if not preferred then
    return nil
  end
  for index, entry in ipairs(queue.entries or {}) do
    if entry.path == preferred.path
        or (preferred.old_path and entry.path == preferred.old_path)
        or (entry.old_path and entry.old_path == preferred.path) then
      return index
    end
  end
  return nil
end

-- opts.log_walk = { commits, index, browser, opts }: the review was opened
-- from a log browser, so the log keys can step to its neighbors.
-- opts.preferred_path = { path, old_path }: open on that file when present.
function M.git_commit(rev, opts)
  opts = opts or {}
  rev = rev or fugitive.current_commit()
  if not rev then
    return nil, "provide a revision"
  end
  local log_walk = opts.log_walk
  local preferred_path = opts.preferred_path
  local return_to = opts.return_to
  local fold_unchanged = opts.fold_unchanged
  local fold_context = opts.fold_context
  if log_walk or preferred_path or return_to or fold_unchanged ~= nil or fold_context ~= nil then
    opts = vim.tbl_extend("force", {}, opts)
    opts.log_walk = nil
    opts.preferred_path = nil
    opts.return_to = nil
    opts.fold_unchanged = nil
    opts.fold_context = nil
  end
  local config = state.get_config()
  ensure_highlights(config)
  local root, root_err = git_mod.root(opts)
  if not root then
    return nil, root_err
  end
  local queue, err = git_mod.commit_queue(root, rev, opts, git_config_for(config))
  if not queue then
    return nil, err
  end
  queue.log_walk = log_walk
  queue.index = queue_index_for_path(queue, preferred_path) or queue.index
  return start_review_queue(queue, {
    return_to = return_to,
    fold_unchanged = fold_unchanged,
    fold_context = fold_context,
  })
end

local function focused_role(session)
  local win = vim.api.nvim_get_current_win()
  local panel = session.panel or {}
  local dock = session.log_dock or {}
  if win == dock.win then
    return "log"
  elseif dock.details_win and win == dock.details_win then
    return "log_details"
  elseif win == panel.nav_win then
    return "nav"
  elseif win == panel.commit_win then
    return "commit"
  elseif win == session.left_win then
    return "left"
  elseif win == session.right_win then
    return "right"
  end
  return nil
end

local function focus_role(session, role)
  local panel = session.panel or {}
  local dock = session.log_dock or {}
  local win = ({
    log = dock.win,
    log_details = dock.details_win or dock.win,
    nav = panel.nav_win,
    commit = panel.commit_win,
    left = session.left_win,
    right = session.right_win,
  })[role or ""]
  if win and vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_set_current_win, win)
  end
end

-- Replace a commit review opened from a log with the review of
-- walk.commits[target], keeping the file and the focused pane. A commit with
-- nothing to show (an empty commit) cannot open, so the walk steps over it
-- in direction delta (1 = older, -1 = newer).
-- opts.commits: the log's current list (R may have refreshed it).
-- opts.preferred_path: the file to open; defaults to the current one.
-- opts.role: the pane to focus afterwards; defaults to the focused one.
local function log_goto(session, target, delta, opts)
  opts = opts or {}
  local walk = session.file_queue.log_walk
  if opts.commits then
    walk = vim.tbl_extend("force", {}, walk, { commits = opts.commits })
  end
  local preferred_path = opts.preferred_path
  if not preferred_path then
    local entry = queue_host.current_entry(session)
    preferred_path = entry and { path = entry.path, old_path = entry.old_path } or nil
  end
  local role = opts.role or focused_role(session)
  local next_session, commit, skipped
  while walk.commits[target] do
    commit = walk.commits[target]
    next_session = M.git_commit(commit.hash, vim.tbl_extend("force", {}, walk.opts or {}, {
      log_walk = vim.tbl_extend("force", {}, walk, { index = target }),
      preferred_path = preferred_path,
      fold_unchanged = session.fold_unchanged,
      fold_context = session.fold_context,
    }))
    if next_session then
      break
    end
    skipped = (skipped or 0) + 1
    target = target + delta
  end
  if not next_session then
    nvim.notify_info(delta > 0 and "no older commit in this log" or "no newer commit in this log")
    return false
  end
  if skipped then
    nvim.notify_info(string.format("skipped %d commit%s with no changes to show", skipped, skipped == 1 and "" or "s"))
  end
  session:close_for_replacement(next_session)
  focus_role(next_session, role)
  if walk.browser and not walk.browser.disposed then
    -- Keep every view of the log on the commit under review.
    require("diffbandit.util.log_view").sync_cursor(walk.browser, commit.hash)
  end
  return true
end

-- Replace a commit review opened from the log with the review of the commit
-- delta rows away (1 = older, -1 = newer), keeping the file and focused pane.
function M.git_log_step(session, delta)
  session = session or current_session()
  local walk = session and session.file_queue and session.file_queue.log_walk
  if not walk then
    nvim.notify_info("this review was not opened from a Git log")
    return false
  end
  return log_goto(session, walk.index + delta, delta)
end

-- Live commit reviews walking this log browser, the current tab's first.
local function log_reviews(browser)
  local list = {}
  local current = live_session()
  for _, session in pairs(state.sessions) do
    local walk = session and not session.disposed and session.file_queue and session.file_queue.log_walk
    if walk and walk.browser == browser then
      if session == current then
        table.insert(list, 1, session)
      else
        list[#list + 1] = session
      end
    end
  end
  return list
end

-- The hash a review walking the log shows.
local function reviewed_hash(session)
  local walk = session.file_queue.log_walk
  local commit = walk.commits[walk.index]
  return commit and commit.hash
end

function M.git_compare(base, target, opts)
  opts = opts or {}
  local preferred_path = opts.preferred_path
  local return_to = opts.return_to
  if preferred_path or return_to then
    opts = vim.tbl_extend("force", {}, opts)
    opts.preferred_path = nil
    opts.return_to = nil
  end
  local config = state.get_config()
  ensure_highlights(config)
  local root, root_err = git_mod.root(opts)
  if not root then
    return nil, root_err
  end
  local queue, err = git_mod.compare_queue(root, base, target, opts, git_config_for(config))
  if not queue then
    return nil, err
  end
  queue.index = queue_index_for_path(queue, preferred_path) or queue.index
  return start_review_queue(queue, { return_to = return_to })
end

function M.git_stash(ref, opts)
  opts = opts or {}
  local preferred_path = opts.preferred_path
  local return_to = opts.return_to
  if preferred_path or return_to then
    opts = vim.tbl_extend("force", {}, opts)
    opts.preferred_path = nil
    opts.return_to = nil
  end
  local config = state.get_config()
  ensure_highlights(config)
  local root, root_err = git_mod.root(opts)
  if not root then
    return nil, root_err
  end
  local queue, err = git_mod.stash_queue(root, ref or "stash@{0}", opts, git_config_for(config))
  if not queue then
    return nil, err
  end
  queue.index = queue_index_for_path(queue, preferred_path) or queue.index
  return start_review_queue(queue, { return_to = return_to })
end

local function refresh_repo_sessions(root)
  for _, session in pairs(state.sessions or {}) do
    if session and not session.disposed and session.file_queue
        and session.file_queue.root == root
        and (session.file_queue.opts or {}).read_only ~= true
        and type(session.refresh_git_queue) == "function" then
      pcall(session.refresh_git_queue, session)
    end
  end
  for view in pairs(state.views or {}) do
    if view and not view.disposed and view.root == root then
      if type(view.reload) == "function" then
        pcall(view.reload)
      elseif type(view.refresh) == "function" then
        pcall(view.refresh)
      end
    end
  end
end

local function open_conflict_recovery(root)
  refresh_repo_sessions(root)
  local host, tab = nil, nil
  for t, session in pairs(state.sessions or {}) do
    if session and not session.disposed and vim.api.nvim_tabpage_is_valid(t)
        and session.file_queue and session.file_queue.root == root
        and (session.file_queue.opts or {}).read_only ~= true then
      host, tab = session, t
      break
    end
  end
  if host and tab then
    pcall(vim.api.nvim_set_current_tabpage, tab)
    if type(host.refresh_git_queue) == "function" then
      pcall(host.refresh_git_queue, host)
    end
    if type(host.focus_commit_panel_for_current_file) == "function" then
      host:focus_commit_panel_for_current_file()
    end
    return host
  end
  return M.git_panel({ root = root })
end

function M.git_compare_branches(opts)
  opts = opts or {}
  local root, root_err = git_mod.root(opts)
  if not root then
    return nil, root_err
  end
  git_workflows.select_branch(root, "DiffBandit compare base", function(base)
    git_workflows.select_branch(root, "DiffBandit compare target", function(target)
      local session, err = M.git_compare(base, target, opts)
      if not session and err then
        nvim.notify_error(tostring(err))
      end
    end)
  end)
  return true, nil
end

local function find_open_view(kind, root)
  for view in pairs(state.views or {}) do
    if view and not view.disposed and view.view_kind == kind and view.root == root
        and type(view.is_open) == "function" and view:is_open() then
      return view
    end
  end
  return nil
end

local function find_open_changes_host(root)
  for tab, session in pairs(state.sessions or {}) do
    if session and not session.disposed and vim.api.nvim_tabpage_is_valid(tab)
        and session.file_queue and session.file_queue.root == root
        and (session.file_queue.opts or {}).read_only ~= true then
      return session, tab
    end
  end
  for tab, panel in pairs(state.panels or {}) do
    if panel and not panel.disposed and vim.api.nvim_tabpage_is_valid(tab)
        and panel.file_queue and panel.file_queue.root == root then
      return panel, tab
    end
  end
  return nil, nil
end

local function close_replaced_view(replace_view, kept)
  if replace_view and replace_view ~= kept and not replace_view.disposed and type(replace_view.close) == "function" then
    replace_view.close({ replacing = true })
  end
end

local function open_or_focus_changes(action_opts)
  action_opts = action_opts or {}
  local replace_view = action_opts.replace_view
  local root = action_opts.root
  local host, tab = root and find_open_changes_host(root) or nil, nil
  if host and tab then
    pcall(vim.api.nvim_set_current_tabpage, tab)
    if type(host.focus_commit_panel_for_current_file) == "function" then
      host:focus_commit_panel_for_current_file()
    elseif host.panel and host.panel.nav_win and vim.api.nvim_win_is_valid(host.panel.nav_win) then
      pcall(vim.api.nvim_set_current_win, host.panel.nav_win)
    end
    close_replaced_view(replace_view, nil)
    return host, nil
  end
  local clean_opts = vim.tbl_extend("force", {}, action_opts)
  clean_opts.replace_view = nil
  local panel, err = M.commit_panel(clean_opts)
  if not panel and err then
    nvim.notify_error(tostring(err))
  else
    close_replaced_view(replace_view, nil)
  end
  return panel, err
end

function M.git_log(opts)
  opts = opts or {}
  local replace_view = opts.replace_view
  local config = state.get_config()
  ensure_highlights(config)
  if opts.tab then
    local root = git_mod.root(opts)
    local existing = root and find_open_view("log", root) or nil
    if existing and existing.owns_tab and type(existing.focus) == "function" then
      existing:focus()
      close_replaced_view(replace_view, existing)
      return existing, nil
    end
  end
  local browser, err = git_workflows.open_log(config, opts, {
    open_commit = function(rev, open_opts)
      open_opts = open_opts or {}
      local browser = open_opts.browser
      local index = open_opts.log_index
      -- A review already walking this log takes the commit in place (its dock
      -- shows the log), instead of stacking another review tab.
      local review = browser and index and log_reviews(browser)[1]
      if review then
        if reviewed_hash(review) == rev and not open_opts.preferred_path then
          if not open_opts.from_dock then
            pcall(vim.api.nvim_set_current_tabpage, review.tabpage)
            focus_role(review, "log")
          end
          return
        end
        -- Empty commits are skipped moving away from the reviewed one.
        local current_row = review.file_queue.log_walk.index
        for row, listed in ipairs(browser.commits) do
          if listed.hash == reviewed_hash(review) then
            current_row = row
            break
          end
        end
        if not open_opts.from_dock then
          -- From the home pane: go to the review, then replace it.
          pcall(vim.api.nvim_set_current_tabpage, review.tabpage)
        end
        log_goto(review, index, current_row <= index and 1 or -1, {
          commits = browser.commits,
          preferred_path = open_opts.preferred_path,
          -- The cursor stays on the log row; the dock is the log there.
          role = not open_opts.from_dock and "log" or nil,
        })
        return
      end
      local commit_opts = vim.tbl_extend("force", {}, opts, open_opts)
      commit_opts.browser = nil
      commit_opts.log_index = nil
      commit_opts.from_dock = nil
      if browser and index then
        commit_opts.log_walk = {
          commits = browser.commits,
          index = open_opts.log_index,
          browser = browser,
          opts = vim.tbl_extend("force", {}, opts, { root = open_opts.root }),
        }
      end
      local session, err = M.git_commit(rev, commit_opts)
      if not session and err then
        nvim.notify_error(tostring(err))
      elseif session then
        if session.log_dock and not open_opts.from_dock and browser and browser.close_home then
          -- The review's dock is the log now: opening a commit replaces the
          -- log rather than leaving a second copy behind, so q in the review
          -- closes everything.
          browser.close_home()
        end
        -- Keep the cursor on the log row, now in the review's dock.
        focus_role(session, "log")
      end
    end,
    -- Diff keys that work from a review's dock, acting on the review while
    -- the cursor stays in the log.
    remote_keys = (function()
      local navigation = config.navigation or {}
      local document_keys = navigation.document_keys or {}
      local hunk_keys = navigation.hunk_keys or {}
      local file_keys = config_mod.section(config, "git", "file_keys")
      local log_keys = config_mod.section(config, "git", "log_keys")
      local fold_key = require("diffbandit.diff.fold").config(config).toggle_key
      local keys, seen = {}, {}
      for _, key in ipairs({
        { hunk_keys.next, "Next hunk" },
        { hunk_keys.prev, "Previous hunk" },
        { document_keys.top, "Align the diff to the top" },
        { document_keys.bottom, "Align the diff to the bottom" },
        { navigation.snap_key, "Snap the other pane to the cursor line" },
        { fold_key, "Toggle folding unchanged lines" },
        { file_keys.next, "Next changed file" },
        { file_keys.prev, "Previous changed file" },
        { log_keys.next, "Next commit in the log (older)" },
        { log_keys.prev, "Previous commit in the log (newer)" },
      }) do
        local lhs = key[1]
        if lhs and lhs ~= "" and not seen[lhs] then
          seen[lhs] = true
          keys[#keys + 1] = { lhs = lhs, desc = key[2] }
        end
      end
      return keys
    end)(),
    remote = function(tabpage, lhs)
      local review = live_session(tabpage)
      if not review then
        return
      end
      local role = focused_role(review)
      local win = review.last_source_win
      if not (win and vim.api.nvim_win_is_valid(win)) then
        win = review.right_win
      end
      if not (win and vim.api.nvim_win_is_valid(win)) then
        return
      end
      vim.api.nvim_set_current_win(win)
      -- The cursor is in the log, not the diff: hunk jumps step from the
      -- active hunk rather than from where the diff cursor was left.
      review.hunk_jump_from_active = true
      local ok, err = pcall(function()
        local mapping = vim.fn.maparg(lhs, "n", false, true)
        if type(mapping) == "table" and mapping.callback then
          mapping.callback()
        else
          vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(lhs, true, false, true), "mx", false)
        end
      end)
      review.hunk_jump_from_active = nil
      -- ]f and ]r replace the review, so focus whichever one is here now.
      local now = live_session()
      if now then
        focus_role(now, role or "log")
      end
      if not ok then
        error(err, 0)
      end
    end,
    in_use = function(browser)
      return #log_reviews(browser) > 0
    end,
    is_reviewing = function(browser, index)
      local review = live_session()
      local walk = review and review.file_queue and review.file_queue.log_walk
      local commit = browser.commits[index]
      return not (walk and walk.browser == browser) or (commit and reviewed_hash(review) == commit.hash)
    end,
    focus_review = function(tabpage, target)
      local review = live_session(tabpage)
      if not review then
        return
      end
      if target == "panel" then
        review:focus_commit_panel_for_current_file()
      else
        review:focus_source()
      end
    end,
    close_review = function(browser, tabpage)
      local review = live_session(tabpage)
      if review then
        review:close()
      else
        require("diffbandit.util.log_view").undock(browser, tabpage)
      end
    end,
    hide_dock = function(browser, tabpage)
      local review = live_session(tabpage)
      if review and review.hide_log_dock then
        review:hide_log_dock()
      else
        require("diffbandit.util.log_view").undock(browser, tabpage)
      end
    end,
    open_branches = function(action_opts)
      local view, err = M.git_branches(action_opts)
      if not view and err then
        nvim.notify_error(tostring(err))
      end
    end,
    open_stashes = function(action_opts)
      local view, err = M.git_stashes(action_opts)
      if not view and err then
        nvim.notify_error(tostring(err))
      end
    end,
    open_reflog = function(action_opts)
      local view, err = M.git_reflog(action_opts)
      if not view and err then
        nvim.notify_error(tostring(err))
      end
    end,
    open_panel = open_or_focus_changes,
    open_rebase = function(base, action_opts)
      local view, rerr = M.git_rebase(base, action_opts)
      if not view and rerr then
        nvim.notify_error(tostring(rerr))
      end
    end,
    on_repo_changed = refresh_repo_sessions,
    on_conflict = open_conflict_recovery,
  })
  if browser then
    close_replaced_view(replace_view, browser)
  end
  return browser, err
end

function M.git_branches(opts)
  opts = opts or {}
  local replace_view = opts.replace_view
  local config = state.get_config()
  ensure_highlights(config)
  local root = git_mod.root(opts)
  local existing = root and find_open_view("branches", root) or nil
  if existing and type(existing.focus) == "function" then
    existing:focus()
    close_replaced_view(replace_view, existing)
    return existing, nil
  end
  local view, err = git_workflows.open_branches(config, opts, {
    open_compare = function(base, target, open_opts)
      local session, err = M.git_compare(base, target, open_opts)
      if not session and err then
        nvim.notify_error(tostring(err))
      end
    end,
    open_log = function(action_opts)
      local browser, err = M.git_log(action_opts)
      if not browser and err then
        nvim.notify_error(tostring(err))
      end
    end,
    open_stashes = function(action_opts)
      local view, err = M.git_stashes(action_opts)
      if not view and err then
        nvim.notify_error(tostring(err))
      end
    end,
    open_reflog = function(action_opts)
      local view, err = M.git_reflog(action_opts)
      if not view and err then
        nvim.notify_error(tostring(err))
      end
    end,
    open_panel = open_or_focus_changes,
    open_rebase = function(base, action_opts)
      local rview, rerr = M.git_rebase(base, action_opts)
      if not rview and rerr then
        nvim.notify_error(tostring(rerr))
      end
    end,
    on_repo_changed = refresh_repo_sessions,
    on_conflict = open_conflict_recovery,
  })
  if view then
    close_replaced_view(replace_view, view)
  end
  return view, err
end

function M.jj_ops(opts)
  opts = opts or {}
  local replace_view = opts.replace_view
  local config = state.get_config()
  ensure_highlights(config)
  local root = git_mod.root(opts)
  local existing = root and find_open_view("ops", root) or nil
  if existing and type(existing.focus) == "function" then
    existing:focus()
    close_replaced_view(replace_view, existing)
    return existing, nil
  end
  local view, err = git_workflows.open_ops(config, opts, {
    open_log = function(action_opts)
      local browser, lerr = M.git_log(action_opts)
      if not browser and lerr then
        nvim.notify_error(tostring(lerr))
      end
    end,
    open_branches = function(action_opts)
      local bview, berr = M.git_branches(action_opts)
      if not bview and berr then
        nvim.notify_error(tostring(berr))
      end
    end,
    open_panel = open_or_focus_changes,
    on_repo_changed = refresh_repo_sessions,
  })
  if view then
    close_replaced_view(replace_view, view)
  end
  return view, err
end

function M.git_reflog(opts)
  opts = opts or {}
  local replace_view = opts.replace_view
  local config = state.get_config()
  ensure_highlights(config)
  local root = git_mod.root(opts)
  local caps = root and git_mod.capabilities(root) or nil
  if caps and not caps.reflog then
    if caps.ops then
      return M.jj_ops(opts)
    end
    return nil, "Reflog is not supported in " .. (caps.label or "this") .. " repositories"
  end
  local existing = root and find_open_view("reflog", root) or nil
  if existing and type(existing.focus) == "function" then
    existing:focus()
    close_replaced_view(replace_view, existing)
    return existing, nil
  end
  local view, err = git_workflows.open_reflog(config, opts, {
    open_compare = function(base, target, open_opts)
      local session, cerr = M.git_compare(base, target, open_opts)
      if not session and cerr then
        nvim.notify_error(tostring(cerr))
      end
    end,
    open_log = function(action_opts)
      local browser, lerr = M.git_log(action_opts)
      if not browser and lerr then
        nvim.notify_error(tostring(lerr))
      end
    end,
    open_branches = function(action_opts)
      local bview, berr = M.git_branches(action_opts)
      if not bview and berr then
        nvim.notify_error(tostring(berr))
      end
    end,
    open_stashes = function(action_opts)
      local sview, serr = M.git_stashes(action_opts)
      if not sview and serr then
        nvim.notify_error(tostring(serr))
      end
    end,
    open_panel = open_or_focus_changes,
    on_repo_changed = refresh_repo_sessions,
    on_conflict = open_conflict_recovery,
  })
  if view then
    close_replaced_view(replace_view, view)
  end
  return view, err
end

function M.git_stashes(opts)
  opts = opts or {}
  local replace_view = opts.replace_view
  local config = state.get_config()
  ensure_highlights(config)
  local root = git_mod.root(opts)
  local caps = root and git_mod.capabilities(root) or nil
  if caps and not caps.stashes then
    if caps.ops then
      return M.jj_ops(opts)
    end
    return nil, "Stashes are not supported in " .. (caps.label or "this") .. " repositories"
  end
  local existing = root and find_open_view("stashes", root) or nil
  if existing and type(existing.focus) == "function" then
    existing:focus()
    close_replaced_view(replace_view, existing)
    return existing, nil
  end
  local view, err = git_workflows.open_stashes(config, opts, {
    open_stash = function(stash, open_opts)
      local session, err = M.git_stash(stash, open_opts)
      if not session and err then
        nvim.notify_error(tostring(err))
      end
    end,
    open_log = function(action_opts)
      local browser, err = M.git_log(action_opts)
      if not browser and err then
        nvim.notify_error(tostring(err))
      end
    end,
    open_branches = function(action_opts)
      local view, err = M.git_branches(action_opts)
      if not view and err then
        nvim.notify_error(tostring(err))
      end
    end,
    open_reflog = function(action_opts)
      local view, err = M.git_reflog(action_opts)
      if not view and err then
        nvim.notify_error(tostring(err))
      end
    end,
    open_panel = open_or_focus_changes,
    on_repo_changed = refresh_repo_sessions,
  })
  if view then
    close_replaced_view(replace_view, view)
  end
  return view, err
end

function M.git_prs(opts)
  opts = opts or {}
  local replace_view = opts.replace_view
  local config = state.get_config()
  ensure_highlights(config)
  local root = git_mod.root(opts)
  local existing = root and find_open_view("prs", root) or nil
  if existing and type(existing.focus) == "function" then
    existing:focus()
    close_replaced_view(replace_view, existing)
    return existing, nil
  end
  local pr_view = require("diffbandit.pr.view")
  local view, err = pr_view.open(config, opts, {
    open_pr = function(number, open_opts)
      local session, serr = M.git_pr(number, open_opts)
      if not session and serr then
        nvim.notify_error(tostring(serr), "DiffBandit pr")
      end
    end,
    open_log = function(action_opts)
      local browser, lerr = M.git_log(action_opts)
      if not browser and lerr then
        nvim.notify_error(tostring(lerr))
      end
    end,
    open_branches = function(action_opts)
      local bview, berr = M.git_branches(action_opts)
      if not bview and berr then
        nvim.notify_error(tostring(berr))
      end
    end,
    open_stashes = function(action_opts)
      local sview, serr = M.git_stashes(action_opts)
      if not sview and serr then
        nvim.notify_error(tostring(serr))
      end
    end,
    open_reflog = function(action_opts)
      local rview, rerr = M.git_reflog(action_opts)
      if not rview and rerr then
        nvim.notify_error(tostring(rerr))
      end
    end,
    open_panel = open_or_focus_changes,
  })
  if view then
    close_replaced_view(replace_view, view)
  end
  return view, err
end

function M.git_pr(number, opts)
  opts = opts or {}
  if not number or tostring(number) == "" then
    return M.git_prs(opts)
  end
  local num = tonumber((tostring(number):gsub("^#", "")))
  if not num then
    return nil, "invalid PR number: " .. tostring(number)
  end
  local config = state.get_config()
  ensure_highlights(config)
  local root, root_err = git_mod.root(opts)
  if not root then
    return nil, root_err or "not inside a Git repository"
  end

  local gh = require("diffbandit.pr.gh")
  local repo_info = opts.repo
  if not repo_info then
    local rerr
    repo_info, rerr = gh.detect_repo(root)
    if not repo_info then
      return nil, rerr
    end
  end
  local details = opts.details
  if not details then
    local derr
    details, derr = gh.fetch_pr_details(root, repo_info.owner, repo_info.name, num)
    if not details then
      return nil, derr
    end
  end

  gh.ensure_pr_objects_local(root, details.base_ref, details.base_oid, details.head_oid, details.number)

  local pr_review_mod = require("diffbandit.pr.review")
  local review = pr_review_mod.new(root, details, {
    hex_opts = (config.ui or {}).hex or {},
  })
  local queue = review:build_queue(opts.preferred_path)
  if #queue.entries == 0 then
    return nil, string.format("PR #%d has no changed files", num)
  end
  local session, serr = start_review_queue(queue, { return_to = opts.return_to })
  if not session then
    return nil, serr
  end
  review:attach(session)
  return session, nil
end

function M.git_rebase(base, opts)
  opts = opts or {}
  local config = state.get_config()
  ensure_highlights(config)
  local root = git_mod.root(opts)
  local caps = root and git_mod.capabilities(root) or nil
  if caps and not caps.interactive_rebase then
    return nil, "Interactive rebase is not supported in " .. (caps.label or "this") .. " repositories"
  end
  local rebase_opts = vim.tbl_extend("force", {}, opts, { base = base or opts.base })
  return git_workflows.open_rebase(config, rebase_opts, {
    open_commit = function(rev, open_opts)
      local session, cerr = M.git_commit(rev, open_opts)
      if not session and cerr then
        nvim.notify_error(tostring(cerr))
      end
    end,
    on_repo_changed = refresh_repo_sessions,
    on_conflict = open_conflict_recovery,
  })
end

function M.git_checkout(branch, opts)
  opts = opts or {}
  local root, root_err = git_mod.root(opts)
  if not root then
    return nil, root_err
  end
  local function checkout(selected)
    local ok, err = git_mod.checkout_branch(root, selected, opts)
    if ok then
      nvim.notify_info("checked out " .. tostring(selected))
    else
      nvim.notify_error(tostring(err))
    end
    return ok, err
  end
  if branch and branch ~= "" then
    return checkout(branch)
  end
  git_workflows.select_branch(root, "DiffBandit checkout branch", function(selected)
    checkout(selected)
  end, { local_only = true })
  return true, nil
end

function M.git_menu(opts)
  opts = opts or {}
  local root, root_err = git_mod.root(opts)
  if not root then
    return nil, root_err
  end
  git_workflows.open_menu(root, {
    changes = function(action_opts)
      local panel, err = M.commit_panel(action_opts)
      if not panel and err then
        nvim.notify_error(tostring(err))
      end
    end,
    branches = function(action_opts)
      local view, err = M.git_branches(action_opts)
      if not view and err then
        nvim.notify_error(tostring(err))
      end
    end,
    stashes = function(action_opts)
      local view, err = M.git_stashes(action_opts)
      if not view and err then
        nvim.notify_error(tostring(err))
      end
    end,
    reflog = function(action_opts)
      local view, err = M.git_reflog(action_opts)
      if not view and err then
        nvim.notify_error(tostring(err))
      end
    end,
    prs = function(action_opts)
      local view, err = M.git_prs(action_opts)
      if not view and err then
        nvim.notify_error(tostring(err))
      end
    end,
    rebase = function(action_opts)
      local view, err = M.git_rebase(nil, action_opts)
      if not view and err then
        nvim.notify_error(tostring(err))
      end
    end,
    compare = function(action_opts)
      M.git_compare_branches(action_opts)
    end,
    log = function(action_opts)
      local browser, err = M.git_log(action_opts)
      if not browser and err then
        nvim.notify_error(tostring(err))
      end
    end,
    file_log = function(action_opts)
      local path = vim.api.nvim_buf_get_name(0)
      local rel = git_mod.relpath(root, path)
      action_opts.pathspecs = rel and rel ~= "" and { rel } or {}
      local browser, err = M.git_log(action_opts)
      if not browser and err then
        nvim.notify_error(tostring(err))
      end
    end,
    checkout = function(action_opts)
      M.git_checkout(nil, action_opts)
    end,
  })
  return true, nil
end

local function start_merge_for_entry(queue, entry, opts)
  opts = opts or {}
  if not queue or not entry then
    return nil, "no conflict entry selected"
  end
  local config = state.get_config()
  ensure_highlights(config)
  local data, err = Merge.load(queue.root, entry.path, config)
  if not data then
    return nil, err
  end
  return Merge.start(data, config, vim.tbl_extend("force", opts, {
    queue = queue,
    queue_index = opts.queue_index or queue.index,
  }))
end

function M.merge(path, opts)
  local config = state.get_config()
  ensure_highlights(config)
  return Merge.start_for_path(path, opts or {}, config)
end

-- File-based three-way merge for external tools (jj ui.merge-editor, git
-- mergetool). opts: { base, left, right, output, path?, labels? }.
function M.merge_files(opts)
  local config = state.get_config()
  ensure_highlights(config)
  return Merge.start_files(opts or {}, config)
end

local function start_folder_file_diff(folder_session, row, context)
  if not row then
    return nil, "no folder row selected"
  end
  local config = state.get_config()
  local left_source
  local right_source
  if row.left then
    left_source = source_mod.from_file(row.left.path, row.rel, config)
  else
    left_source = source_mod.from_text("", row.rel, row.rel .. " (missing left)", {
      empty_reason = "missing from left folder",
    })
  end
  if not left_source then
    return nil, "unable to read left file"
  end
  if folder_session.editable_right then
    -- Diff-editor mode (jj split / squash -i): the right folder is the edit
    -- target. A file missing on the right is created on :w.
    local right_path = row.right and row.right.path or (folder_session.right_root .. "/" .. row.rel)
    if row.right then
      right_source = document.source_from_file_or_buffer(right_path, row.rel, {
        editable = { target = "file" },
      }, function()
        return source_mod.from_file(right_path, row.rel, config)
      end)
    else
      vim.fn.mkdir(vim.fn.fnamemodify(right_path, ":h"), "p")
      right_source = source_mod.from_text("", row.rel, row.rel .. " (missing right)", {
        empty_reason = "missing from right folder",
      })
      if right_source then
        right_source.editable = { target = "file", path = document.normalize_path(right_path) or right_path }
      end
    end
  elseif row.right then
    right_source = source_mod.from_file(row.right.path, row.rel, config)
  else
    right_source = source_mod.from_text("", row.rel, row.rel .. " (missing right)", {
      empty_reason = "missing from right folder",
    })
  end
  if not right_source then
    return nil, "unable to read right file"
  end

  local session, err = start_session(left_source, right_source, {
    return_to = {
      session = folder_session,
      tabpage = context and context.tabpage,
      context = context,
    },
  })
  if not session then
    nvim.notify_error(tostring(err))
    return nil, err
  end
  return session, nil
end

function M.folder_diff(left_path, right_path, opts)
  opts = opts or {}
  local config = state.get_config()
  ensure_highlights(config)
  return Folder.start(left_path, right_path, config, vim.tbl_extend("force", opts, {
    open_file_diff = opts.open_file_diff or start_folder_file_diff,
  }))
end

function M.commit_panel(opts)
  local existing_panel = current_panel()
  if existing_panel and not existing_panel.disposed then
    return existing_panel:toggle_commit_panel()
  end

  local existing = current_session()
  if existing and existing.file_queue
      and (existing.file_queue.kind == "git" or existing.file_queue.kind == "custom")
      and type(existing.toggle_commit_panel) == "function" then
    return existing:toggle_commit_panel()
  end

  local config = state.get_config()
  ensure_highlights(config)
  local git_config = git_config_for(config)
  local queue, err = git_mod.queue(opts or {}, git_config)
  if not queue then
    return nil, err
  end
  queue.index = 0

  return CommitPanel.start(config, queue, {
    start_diff = function(left, right, start_opts)
      return start_session(left, right, start_opts)
    end,
    start_merge = function(entry, merge_queue, start_opts)
      return start_merge_for_entry(merge_queue or queue, entry, start_opts)
    end,
  })
end

-- Working-tree changes with the commit panel, opened on the first file
-- (unlike commit_panel(), which waits for a selection before showing a diff).
function M.git_panel(opts)
  local config = state.get_config()
  ensure_highlights(config)
  local queue, err = git_mod.queue(opts or {}, git_config_for(config))
  if not queue then
    return nil, err
  end
  local entry = queue.entries[1]
  if entry.status == "U" then
    queue.index = 1
    return start_merge_for_entry(queue, entry, {
      queue_index = 1,
      panel = true,
      panel_initial_selection = 1,
    })
  end
  local loaded, load_err = load_queue_entry(queue, 1, 1)
  if not loaded then
    return nil, load_err
  end
  return start_session(loaded.left, loaded.right, {
    queue = queue,
    chunk_position = "top",
    panel = true,
    panel_initial_selection = queue.index,
  })
end

local function join_root(root, path)
  if type(path) ~= "string" or path == "" then
    return nil
  end
  if not root or root == "" or document.is_absolute_path(path) then
    return path
  end
  return root:gsub("[/\\]+$", "") .. "/" .. path:gsub("^[/\\]+", "")
end

local function normalize_custom_entries(files)
  local entries = {}
  for i, item in ipairs(files or {}) do
    if type(item) == "string" and item ~= "" then
      entries[#entries + 1] = {
        path = item,
        status = "M",
        actions_enabled = false,
      }
    elseif type(item) == "table" and type(item.path) == "string" and item.path ~= "" then
      local entry = vim.tbl_extend("force", {}, item)
      entry.status = entry.status or "M"
      entry.actions_enabled = false
      entries[#entries + 1] = entry
    else
      return nil, string.format("open_queue: invalid file entry at index %d", i)
    end
  end
  return entries, nil
end

local function resolve_custom_index(entries, index, root)
  if type(index) == "number" then
    local n = math.floor(index)
    if n >= 1 and n <= #entries then
      return n
    end
    return 1
  end
  if type(index) == "string" and index ~= "" then
    local rel = root and git_mod.relpath(root, index) or nil
    for i, entry in ipairs(entries) do
      if entry.path == index or entry.old_path == index or (rel and (entry.path == rel or entry.old_path == rel)) then
        return i
      end
    end
  end
  return 1
end

local function apply_side_overrides(source, side)
  if not source or type(side) ~= "table" then
    return source
  end
  if side.filetype ~= nil then
    source.filetype = side.filetype
  end
  if side.ref_label ~= nil then
    source.ref_label = side.ref_label
  end
  if side.label ~= nil then
    source.label = side.label
  end
  return source
end

local function build_disk_source(path, label, editable, encoding, config)
  local uv = vim.uv or vim.loop
  if editable then
    local exists = uv.fs_stat(path) ~= nil or document.find_loaded_buffer(path) ~= nil
    if exists then
      return document.source_from_file_or_buffer(path, label, {
        editable = { target = "file" },
      }, function()
        return source_mod.from_file(path, label, config, encoding)
      end)
    end
    local source = source_mod.from_lines({}, path, label, {
      missing_on_disk = true,
    })
    source.editable = {
      target = "file",
      path = document.normalize_path(path) or path,
    }
    return source, nil
  end
  return source_mod.from_disk(path, label, config, encoding)
end

local function resolve_custom_side(side, entry, side_name, spec, config)
  local default_label = entry.label or entry.path
  local default_editable = (side_name == "right") and (spec.read_only ~= true)

  if side == nil then
    return source_mod.from_lines({}, entry.path, default_label, {
      empty_reason = string.format("missing on %s", side_name),
    }), nil
  end

  if type(side) == "string" then
    if side == "disk" then
      local abs = join_root(spec.root, entry.path)
      return disk_side(abs, function()
        return build_disk_source(abs, default_label, default_editable, nil, config)
      end)
    end
    return source_mod.from_text(side, entry.path, default_label), nil
  end

  if type(side) ~= "table" then
    return nil, string.format("open_queue: unsupported %s side (%s)", side_name, type(side))
  end

  local label = side.label or default_label
  local want_editable
  if side.editable ~= nil then
    want_editable = side.editable == true
  else
    want_editable = default_editable
  end

  if side.bufnr ~= nil then
    local bufnr = tonumber(side.bufnr)
    if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then
      return nil, string.format("open_queue: invalid buffer %s", tostring(side.bufnr))
    end
    local buf_path = vim.api.nvim_buf_get_name(bufnr)
    local meta = nil
    if want_editable then
      local normalized = buf_path ~= "" and document.normalize_path(buf_path) or nil
      meta = {
        editable = {
          target = "file",
          bufnr = bufnr,
          path = normalized,
          disk_snapshot = normalized and document.disk_text(normalized) or nil,
        },
      }
    end
    local source = document.source_from_buffer(bufnr, label, meta)
    return apply_side_overrides(source, side), nil
  end

  if side.disk == true or (side.text == nil and side.lines == nil and type(side.path) == "string") then
    local raw_path = side.path or entry.path
    local abs = join_root(spec.root, raw_path)
    return disk_side(abs, function()
      local source, err = build_disk_source(abs, label, want_editable, side.encoding, config)
      return apply_side_overrides(source, side), err
    end)
  end

  if side.text ~= nil then
    local source = source_mod.from_text(side.text, side.path or entry.path, label, side.metadata)
    return apply_side_overrides(source, side), nil
  end

  if side.lines ~= nil then
    local source = source_mod.from_lines(side.lines, side.path or entry.path, label, side.metadata, side.format)
    return apply_side_overrides(source, side), nil
  end

  return nil, string.format("open_queue: %s side table must specify disk, path, bufnr, text, or lines", side_name)
end

-- Open DiffBandit over an arbitrary caller-supplied file queue without any
-- Git/jj invocation. Intended for external VCS plugins (e.g. vcsigns.nvim) and
-- custom review workflows.
--
-- spec:
--   files       (required) non-empty list of paths or { path, status?, old_path?, label?, ... }
--   load        (required) function(entry, index) -> { left = side, right = side } | nil, err
--                          where side is "disk", a raw string, nil, or a table:
--                            { disk = true, path?, editable?, label?, ref_label?, encoding? }
--                            { path = ..., editable?, label?, ref_label?, encoding? }
--                            { bufnr = N, editable?, label?, ref_label? }
--                            { text = "...", path?, label?, ref_label?, filetype? }
--                            { lines = {...}, path?, label?, ref_label?, filetype?, format? }
--   root        (optional) base directory for relative paths and goto_file()
--   index       (optional) initial 1-based index or matching path (default 1)
--   title       (optional) panel/status title (default "Diff")
--   subtitle    (optional) panel subtitle
--   panel       (optional) show the file panel on start (default #files > 1)
--   read_only   (optional) disable default right-side editing for disk/buffer sides
--   cache       (optional) cache loaded sources across file switches (default true)
--   on_refresh  (optional) function(queue) -> new_files? | false, err
--   vcs         (optional) informational VCS label exposed by get_session()
--   chunk_position (optional) initial hunk alignment (default "top")
function M.open_queue(spec)
  if type(spec) ~= "table" then
    return nil, "open_queue: spec table required"
  end
  if type(spec.files) ~= "table" or #spec.files == 0 then
    return nil, "open_queue: non-empty files list required"
  end
  if type(spec.load) ~= "function" then
    return nil, "open_queue: load(entry, index) callback required"
  end

  local entries, entries_err = normalize_custom_entries(spec.files)
  if not entries then
    return nil, entries_err
  end

  local config = state.get_config()
  ensure_highlights(config)

  local use_cache = spec.cache ~= false
  local root = spec.root and document.normalize_path(spec.root) or nil
  local start_index = resolve_custom_index(entries, spec.index, root)

  local queue = {
    kind = "custom",
    vcs = spec.vcs,
    root = root,
    entries = entries,
    index = start_index,
    source_cache = use_cache and {} or nil,
    opts = {
      read_only = spec.read_only == true,
      review = {
        kind = "custom",
        title = spec.title or "Diff",
        subtitle = spec.subtitle,
      },
    },
  }

  queue.load = function(index)
    local entry = queue.entries[index]
    if not entry then
      return nil, "invalid file index"
    end
    if use_cache and queue.source_cache and queue.source_cache[index] then
      return queue.source_cache[index], nil
    end
    local ok, raw, load_err = pcall(spec.load, entry, index)
    if not ok then
      return nil, tostring(raw)
    end
    if not raw then
      return nil, load_err or ("unable to load " .. tostring(entry.path))
    end
    if type(raw) ~= "table" then
      return nil, "open_queue: load callback must return a { left = ..., right = ... } table"
    end
    local left_source, left_err = resolve_custom_side(raw.left, entry, "left", spec, config)
    if not left_source then
      return nil, left_err
    end
    local right_source, right_err = resolve_custom_side(raw.right, entry, "right", spec, config)
    if not right_source then
      return nil, right_err
    end
    -- Avoid sharing one live editable buffer across both panes simultaneously.
    if left_source.editable and right_source.editable then
      local left_path = left_source.editable.path
      local right_path = right_source.editable.path
      local same_buf = left_source.editable.bufnr and left_source.editable.bufnr == right_source.editable.bufnr
      local same_path = left_path and right_path and left_path == right_path
      if same_buf or same_path then
        left_source.editable = nil
        local reread = left_source.reread
        local function read_only()
          local fresh, err = reread()
          if fresh then
            fresh.editable = nil
            fresh.reread = read_only
          end
          return fresh, err
        end
        left_source.reread = reread and read_only
      end
    end
    local pair = { left = left_source, right = right_source }
    if use_cache then
      queue.source_cache = queue.source_cache or {}
      queue.source_cache[index] = pair
    end
    return pair, nil
  end

  if type(spec.on_refresh) == "function" then
    queue.refresh = function()
      local ok, refreshed, err = pcall(spec.on_refresh, queue)
      if not ok then
        return false, tostring(refreshed)
      end
      if refreshed == false then
        return false, err
      end
      if type(refreshed) == "table" then
        local next_entries, next_err = normalize_custom_entries(refreshed)
        if not next_entries then
          return false, next_err
        end
        queue.entries = next_entries
      end
      if use_cache then
        queue.source_cache = {}
      end
      return true, nil
    end
  end

  local loaded, load_err = load_queue_entry(queue, start_index, 1)
  if not loaded then
    return nil, load_err
  end

  local open_panel = spec.panel
  if open_panel == nil then
    open_panel = #queue.entries > 1
  end

  return start_session(loaded.left, loaded.right, {
    queue = queue,
    chunk_position = spec.chunk_position or "top",
    panel = open_panel,
    panel_mode = "review",
    panel_initial_selection = queue.index,
    panel_details = require("diffbandit.panel").review_details(queue),
  })
end

-- Standalone entry point used by bin/diffbandit (see diffbandit.launcher).
function M.launch(args, opts)
  return require("diffbandit.launcher").launch(args, opts)
end

-- Download (or build via `{ from_source = true }`) the optional prebuilt
-- `libdiffbandit_ffi` native Rust core library.
function M.install_native(opts)
  return require("diffbandit.native").install(opts)
end

-- Remove any managed `libdiffbandit_ffi` binary and fall back to pure Lua.
function M.uninstall_native(opts)
  return require("diffbandit.native").uninstall(opts)
end

-- Return native backend status (`backend`, `available`, `path`, `abi_version`, `target`).
function M.native_status()
  return require("diffbandit.native").status()
end

function M.git_file(path, opts)
  opts = vim.tbl_extend("force", {}, opts or {}, {
    scope = "current",
    path = path,
  })
  -- From fugitive's status buffer, the section says which side of the file.
  if not path and not opts.mode then
    local target = fugitive.status_target()
    opts.mode = target and target.mode or nil
  end
  return M.git(opts)
end

function M.toggle_stage_hunk()
  return call_current_session("toggle_stage_hunk")
end

function M.stage_hunk()
  return call_current_session("stage_hunk")
end

function M.unstage_hunk()
  return call_current_session("unstage_hunk")
end

function M.discard_hunk()
  return call_current_session("discard_hunk")
end

function M.apply_left_hunk()
  return call_current_session("apply_left_hunk")
end

function M.apply_right_hunk()
  return call_current_session("apply_right_hunk")
end

--- Apply every hunk touching lines first..last of the focused pane (editable
--- diffs only), as the visual-mode >> and << do.
function M.apply_left_range(first, last)
  return call_current_session("apply_left_range", first, last)
end

function M.apply_right_range(first, last)
  return call_current_session("apply_right_range", first, last)
end

function M.apply_left_others()
  return call_current_session("apply_left_others")
end

function M.apply_right_others()
  return call_current_session("apply_right_others")
end

function M.undo()
  return call_current_session("undo_action")
end

function M.toggle_fold()
  return call_current_session("toggle_fold_unchanged")
end

function M.set_fold(enabled, opts)
  return call_current_session("set_fold_unchanged", enabled, opts)
end

function M.toggle_image_diff(force_on)
  return call_current_session("toggle_image_diff", force_on)
end

function M.set_image_mode(mode)
  return call_current_session("set_image_mode", mode)
end

local function current_local_review()
  local session = live_session()
  if not session then
    nvim.notify_info("no DiffBandit diff session in this tab", "DiffBandit review")
    return nil
  end
  if session.pr_review then
    nvim.notify_info("use PR Review keys inside a GitHub PR review session", "DiffBandit review")
    return nil
  end
  local review_mod = require("diffbandit.review")
  return session.local_review or review_mod.attach(session)
end

function M.review_comment(visual_range)
  local lr = current_local_review()
  if not lr then
    return nil
  end
  local ctx = lr:cursor_context(visual_range)
  if ctx then
    return lr:open_composer("comment", ctx)
  end
  return nil
end

function M.review_suggest(visual_range)
  local lr = current_local_review()
  if not lr then
    return nil
  end
  local ctx = lr:cursor_context(visual_range)
  if ctx then
    return lr:open_composer("suggestion", ctx)
  end
  return nil
end

function M.review_inbox()
  local lr = current_local_review()
  if not lr then
    return nil
  end
  return lr:open_inbox()
end

function M.review_export()
  local lr = current_local_review()
  if not lr then
    return nil
  end
  return lr:open_export_modal()
end

function M.review_copy(fmt)
  local lr = current_local_review()
  if not lr then
    return nil
  end
  return lr:quick_copy(fmt)
end

function M.review_clear()
  local lr = current_local_review()
  if not lr then
    return false
  end
  lr:clear()
  nvim.notify_info("Cleared local review comments", "DiffBandit review")
  return true
end

-- Close the DiffBandit view in the current tab: a diff, merge, or folder
-- session (with its tabpage) and/or a standalone commit panel. Under the
-- bin/diffbandit launcher this quits nvim, matching the panel's close key.
function M.close()
  local tab = vim.api.nvim_get_current_tabpage()
  local session = live_session(tab)
  local panel = live_panel(tab)
  if not session and not panel then
    nvim.notify_info("no DiffBandit view in this tab")
    return false
  end
  if require("diffbandit.launcher").should_quit_on_close(tab) then
    pcall(vim.cmd, "confirm qall")
    return true
  end
  if panel then
    panel:close()
  end
  if session then
    session:close()
  end
  return true
end

return M
