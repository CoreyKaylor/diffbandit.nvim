-- Live reload: notices when something outside Neovim changes the files or the
-- repository behind the view in the current tabpage, and asks the view to
-- catch up. Off unless live_reload.enabled is set.
--
-- File events only mark the view as changed. Two checks then decide whether
-- anything is reloaded: stats of the files on screen, and a background scan
-- by the VCS backend (scan_async). Reloads wait for a pause in input, and
-- their spacing follows what the last one cost.
--
-- A view takes part by implementing:
--   live_files()           paths of the files on screen
--   live_reload_files()    re-read those that changed
--   live_apply_queue(scan) adopt the scanned file list. Returns "wait" when
--                          unsaved edits are in the way, "retry" on a failure.
--                          May return a second step (a function) that runs
--                          after another input check.
local git = require("diffbandit.vcs")
local state = require("diffbandit.state")

local M = {}

local uv = vim.uv or vim.loop

local INPUT_PAUSE_MS = 150
local MAX_DEBOUNCE_MS = 1000
local COST_FACTOR = 10
local BLOCKED_RETRY_MS = 250
-- Scans that fail in a row before waiting for the next file event.
local MAX_FAILURES = 6
-- Times a watch may break before the fallback check takes over from it.
local MAX_WATCH_ERRORS = 3
local MAX_WATCHES = 256

-- libuv watches directory trees only on these systems.
local sysname = uv.os_uname().sysname
local can_recurse = sysname == "Darwin" or sysname:find("Windows") ~= nil or sysname:find("MINGW") ~= nil

-- Everything below is nil/empty while nothing is being watched.
local running = false
local group, key_ns
local timer, timer_due
local fallback
local active
local last_input = 0
M.failed_retry_ms = 1000
M.stats = { scans = 0, file_checks = 0, applies = 0 }

local step

local function now()
  return uv.hrtime() / 1e6
end

local function options()
  local section = (state.get_config() or {}).live_reload or {}
  return {
    enabled = section.enabled == true,
    debounce = math.max(0, tonumber(section.debounce_ms) or 100),
    fallback = math.max(0, tonumber(section.fallback_interval_ms) or 0),
  }
end

local function usable(host)
  return host ~= nil and not host.disposed and type(host.live_reload_files) == "function"
end

local function current_host()
  local tab = vim.api.nvim_get_current_tabpage()
  if usable(state.sessions[tab]) then
    return state.sessions[tab]
  end
  return usable(state.panels[tab]) and state.panels[tab] or nil
end

-- Revision reviews never change, and custom queues belong to their caller.
local function repo_queue(host)
  local queue = host.file_queue
  if not queue or queue.kind ~= "git" or not queue.root then
    return nil
  end
  local opts = queue.opts or {}
  if opts.mode == "rev" or opts.review_kind == "pr" then
    return nil
  end
  return queue
end

-- Run step() after `delay` ms, or sooner if it is already due sooner. Safe to
-- call from a libuv callback.
local function arm(delay)
  if not running then
    return
  end
  local due = now() + math.max(0, delay)
  if timer_due and timer_due <= due then
    return
  end
  timer_due = due
  timer:stop()
  timer:start(math.ceil(math.max(0, delay)), 0, function()
    timer_due = nil
    vim.schedule(step)
  end)
end

-- Files in a Git directory that say what is staged, checked out, or in
-- progress. Everything else there is noise, and some of it is written by our
-- own scans (fsmonitor cookies).
local GIT_FILES = {
  index = true,
  HEAD = true,
  ["packed-refs"] = true,
  ["info/exclude"] = true,
  MERGE_HEAD = true,
  CHERRY_PICK_HEAD = true,
  REVERT_HEAD = true,
  REBASE_HEAD = true,
}

local function git_event(name)
  if name:sub(-5) == ".lock" then
    return false
  end
  return GIT_FILES[name] == true
    or name:find("^refs/") ~= nil
    or name:find("^reftable/") ~= nil
    or name:find("^rebase%-merge") ~= nil
    or name:find("^rebase%-apply") ~= nil
    or name:find("^modules/.+/HEAD$") ~= nil
end

-- Whether an event for `name`, relative to the repository root, may have
-- changed the review.
local function metadata_event(name)
  local git_name = name:match("^%.git/(.*)")
  if git_name then
    return git_event(git_name)
  end
  if name:find("^%.jj/") then
    return name:find("op_heads", 1, true) ~= nil
  end
  local hg_name = name:match("^%.hg/(.*)")
  if hg_name then
    return hg_name == "dirstate" or hg_name == "branch" or hg_name:find("^bookmarks") ~= nil
      or hg_name:find("^merge") ~= nil
  end
  -- The directories themselves are reported along with what is in them.
  return name ~= ".git" and name ~= ".jj" and name ~= ".hg"
end

local function mark(files, repo)
  local target = active
  if not target then
    return
  end
  target.files_dirty = target.files_dirty or files
  target.repo_dirty = target.repo_dirty or (repo and target.repo)
  if not (target.files_dirty or target.repo_dirty) then
    return
  end
  local time = now()
  target.last_event = time
  if not target.first_event then
    target.first_event = time
    arm(target.debounce)
  end
end

-- Runs in libuv's callback context for every file event: string checks only.
local function on_event(watch, err, filename)
  if not active or active.watches[watch.path] ~= watch then
    return
  end
  if active.failures >= MAX_FAILURES then
    -- Scanning had stopped; something moved, so try again.
    active.failures = 0
    active.next_scan = 0
  end
  if err then
    watch.failed = true
    active.watch_trouble = true
    active.watch_errors[watch.path] = (active.watch_errors[watch.path] or 0) + 1
    mark(true, true)
    return
  end
  if not filename then
    mark(true, true)
    return
  end
  local name = filename:gsub("\\", "/")
  if watch.prefix then
    if metadata_event(watch.prefix .. name) then
      mark(false, true)
    end
    return
  end
  if not metadata_event(name) then
    return
  end
  local path = watch.path .. "/" .. name
  if active.files[path] then
    mark(true, true)
  elseif active.repo then
    if active.listed and not active.listed[path] then
      active.unlisted = true
    end
    mark(false, true)
  end
end

local function close_handle(handle)
  if handle and not handle:is_closing() then
    handle:stop()
    handle:close()
  end
end

local function close_watches(target)
  for _, watch in pairs(target and target.watches or {}) do
    close_handle(watch.handle)
  end
  if target then
    target.watches = {}
  end
end

local function dirname(path)
  return (path:gsub("/[^/]*$", ""))
end

local function wanted_watches(target)
  local wanted, order = {}, {}
  local function add(path, spec)
    if path ~= "" and not wanted[path] and #order < MAX_WATCHES then
      wanted[path] = spec
      order[#order + 1] = path
    end
  end
  local tree = target.repo and can_recurse and target.root or nil
  local function covered(path)
    return tree and (path == tree or path:sub(1, #tree + 1) == tree .. "/")
  end
  if target.repo then
    add(target.root, { recursive = can_recurse })
    for _, item in ipairs(target.vcs_paths) do
      if not covered(item.path) then
        add(item.path, { prefix = item.prefix, recursive = can_recurse and item.recursive })
      end
    end
  end
  for path in pairs(target.files) do
    local dir = dirname(path)
    if not covered(dir) then
      add(dir, {})
    end
  end
  if target.repo and not can_recurse then
    for _, entry in ipairs(target.queue.entries or {}) do
      add(dirname(target.root .. "/" .. entry.path), {})
    end
  end
  return wanted
end

-- A watch stays on a directory that was deleted, and says nothing about the
-- one created in its place.
local function check_watches(target)
  for path, watch in pairs(target.watches) do
    local stat = uv.fs_stat(path)
    if not stat or stat.ino ~= watch.ino then
      watch.failed = true
      target.watch_trouble = true
    end
  end
end

local function update_watches(target)
  target.watch_trouble = false
  local wanted = wanted_watches(target)
  for path, watch in pairs(target.watches) do
    if not wanted[path] or watch.failed then
      close_handle(watch.handle)
      target.watches[path] = nil
    end
  end
  target.covered = target.repo and can_recurse or false
  for path, spec in pairs(wanted) do
    if not target.watches[path] then
      local stat = uv.fs_stat(path)
      local broken = not stat or (target.watch_errors[path] or 0) >= MAX_WATCH_ERRORS
      local handle = not broken and uv.new_fs_event() or nil
      local watch = { path = path, prefix = spec.prefix, handle = handle, ino = stat and stat.ino }
      target.watches[path] = watch
      local ok, started = pcall(function()
        return handle:start(path, { recursive = spec.recursive or false }, function(err, filename)
          on_event(watch, err, filename)
        end)
      end)
      if not ok or not started then
        close_handle(handle)
        target.watches[path] = nil
        -- Try again with the next check: the directory may come back.
        target.watch_trouble = true
        target.covered = false
      end
    end
  end

  local interval = target.covered and 0 or target.fallback
  if interval ~= target.fallback_running then
    fallback:stop()
    target.fallback_running = interval
    if interval > 0 then
      fallback:start(interval, interval, function()
        mark(true, true)
      end)
    end
  end
end

-- Apply the next scan whatever it finds, but keep what makes it cheap.
local function forget_scan(target)
  if target.scan then
    target.scan.fingerprint = nil
  end
end

-- What a scan was made for. DiffBandit's own actions replace one of these.
local function queue_state(queue)
  local generation = git.for_queue(queue).generation
  return {
    queue = queue,
    opts = queue.opts,
    entries = queue.entries,
    generation = generation and generation() or nil,
  }
end

local function same_queue_state(host, before)
  local queue = host.file_queue
  if queue ~= before.queue then
    return false
  end
  local current = queue_state(queue)
  return current.opts == before.opts and current.entries == before.entries
    and current.generation == before.generation
end

-- Match what is watched to the files and queue the view shows now. `own` is
-- set after a reload, when a new queue is the one that was just scanned.
local function refresh_target(target, own)
  local host = target.host
  local queue = repo_queue(host)
  local files = {}
  for _, path in ipairs(host:live_files()) do
    path = path:gsub("\\", "/")
    files[path] = true
  end
  local same_queue = target.queue == queue
  local same_files = target.files ~= nil and vim.deep_equal(files, target.files)
  if same_queue and same_files then
    if target.watch_trouble then
      update_watches(target)
    end
    return
  end
  if target.files and not same_files then
    -- Events for this file did not count until now.
    target.files_dirty = true
  end
  target.files = files
  target.queue = queue
  target.repo = queue ~= nil
  if not own then
    if not same_queue then
      forget_scan(target)
    end
    if target.waiting then
      -- The unsaved edits that held the list back may be off the screen.
      target.waiting = nil
      forget_scan(target)
      target.repo_dirty = target.repo
    end
  end
  target.listed = nil
  if queue and queue.vcs == "jj" then
    target.listed = {}
    for _, entry in ipairs(queue.entries or {}) do
      target.listed[queue.root .. "/" .. entry.path] = true
    end
  end
  if queue and target.root ~= queue.root then
    target.root = queue.root
    target.vcs_paths = git.live_watch_paths(queue.root) or {}
    target.scan = nil
  end
  update_watches(target)
end

local function release()
  if active then
    close_watches(active)
    active = nil
  end
  if fallback then
    fallback:stop()
  end
end

local function stop()
  release()
  if not running then
    return
  end
  running = false
  close_handle(timer)
  close_handle(fallback)
  timer, timer_due, fallback = nil, nil, nil
  pcall(vim.api.nvim_del_augroup_by_id, group)
  vim.on_key(nil, key_ns)
end

-- Follow the current tabpage, and stop once no view is left to watch.
function M.sync()
  local opts = options()
  local any = false
  if opts.enabled then
    for _, hosts in ipairs({ state.sessions, state.panels }) do
      for _, host in pairs(hosts) do
        any = any or usable(host)
      end
    end
  end
  if not any then
    stop()
    return
  end
  if not running then
    M.start()
  end
  local host = current_host()
  if active and active.host ~= host then
    release()
  end
  if not host then
    return
  end
  if not active then
    active = {
      host = host,
      watches = {},
      debounce = opts.debounce,
      fallback = opts.fallback,
      next_scan = 0,
      next_apply = 0,
      failures = 0,
      watch_errors = {},
    }
    refresh_target(active)
  end
end

function M.start()
  running = true
  timer = uv.new_timer()
  fallback = uv.new_timer()
  group = vim.api.nvim_create_augroup("DiffBanditLiveReload", { clear = true })
  key_ns = key_ns or vim.api.nvim_create_namespace("DiffBanditLiveReload")
  vim.on_key(function()
    last_input = now()
  end, key_ns)
  vim.api.nvim_create_autocmd("WinScrolled", {
    group = group,
    callback = function()
      -- Output scrolling a terminal split is not the user reading.
      for win in pairs(vim.v.event) do
        local id = tonumber(win)
        if id and vim.api.nvim_win_is_valid(id) and vim.bo[vim.api.nvim_win_get_buf(id)].buftype ~= "terminal" then
          last_input = now()
          return
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "TabEnter", "FocusGained" }, {
    group = group,
    callback = function()
      vim.schedule(function()
        M.sync()
        mark(true, true)
      end)
    end,
  })
  -- A reload held back by the mode, or by unsaved edits.
  vim.api.nvim_create_autocmd({ "ModeChanged", "BufModifiedSet" }, {
    group = group,
    callback = function(event)
      if not active then
        return
      end
      if event.event == "BufModifiedSet" and active.waiting then
        active.waiting = nil
        forget_scan(active)
        mark(true, true)
      elseif active.held then
        active.held = nil
        arm(INPUT_PAUSE_MS)
      end
    end,
  })
end

-- A view was opened or closed.
function M.attach()
  if not options().enabled and not running then
    return
  end
  M.sync()
  -- Anything that changed while the view was being built.
  mark(true, true)
end

-- The file list on screen changed without a reload, as when the user moves to
-- another file: watch that one, and catch up with edits made before it showed.
function M.view_changed(host)
  if active and active.host == host then
    arm(0)
  end
end

-- Try again later, less and less often. After MAX_FAILURES only a file event,
-- a change of tab, or the fallback check starts another scan.
local function scan_failed(target, err)
  target.failures = target.failures + 1
  local delay = M.failed_retry_ms * 2 ^ (math.min(target.failures, MAX_FAILURES) - 1)
  target.next_scan = math.max(target.next_scan, now() + delay)
  target.repo_dirty = target.failures < MAX_FAILURES
  if target.failures == MAX_FAILURES then
    require("diffbandit.util.nvim").notify_warn("live reload cannot read the repository; the file list may be out of date"
      .. (err and err ~= "" and (": " .. tostring(err)) or ""))
  end
end

local function start_scan(target)
  local queue = target.queue
  local before = queue_state(queue)
  local unlisted = target.unlisted
  target.unlisted = nil
  target.repo_dirty = false
  target.scanning = true
  M.stats.scans = M.stats.scans + 1
  local started = now()
  local previous = target.scan or {}
  local hint = {
    raw = previous.raw,
    paths = previous.paths,
    index_path = previous.index_path,
    unlisted_changed = unlisted,
  }
  if queue.vcs ~= "git" then
    hint.queue_paths = {}
    for index, entry in ipairs(queue.entries or {}) do
      hint.queue_paths[index] = queue.root .. "/" .. entry.path
    end
  end
  local function done(scan, err)
    if target ~= active then
      return
    end
    local finished = now()
    target.scanning = false
    target.next_scan = finished + COST_FACTOR * (finished - started)
    if target.host.disposed then
      return
    end
    if not scan then
      -- Locked, mid-rebase, or gone.
      target.unlisted = target.unlisted or unlisted
      scan_failed(target, err)
    elseif not same_queue_state(target.host, before) then
      -- DiffBandit changed the repository or its queue meanwhile.
      target.repo_dirty = true
    elseif not target.scan or target.scan.fingerprint ~= scan.fingerprint then
      target.ready = { scan = scan, before = before }
    else
      target.failures = 0
    end
    arm(0)
  end
  local ok, err = pcall(git.scan_async, queue.root, queue.opts, hint, done)
  if not ok then
    done(nil, err)
  end
end

-- Reloading must not land in the middle of what the user is doing. Terminal
-- mode is fine: an agent running in a split is a common source of changes.
local function blocked()
  local mode = vim.api.nvim_get_mode()
  if mode.blocking or not (mode.mode == "n" or mode.mode == "nt" or mode.mode == "t") then
    return "mode"
  end
  if vim.fn.reg_recording() ~= "" or vim.fn.reg_executing() ~= "" or vim.fn.getcmdwintype() ~= "" then
    return "busy"
  end
  return nil
end

-- Run one piece of reload work and space the next by what it cost.
local function apply(target, fn)
  local started = now()
  local ok, result = xpcall(fn, debug.traceback)
  vim.cmd("redraw")
  local function charge()
    local finished = now()
    target.next_apply = finished + COST_FACTOR * (finished - started)
  end
  charge()
  -- Count what the reload queued for the next turn too: a language server
  -- being sent the whole buffer again can cost more than the reload.
  vim.schedule(charge)
  if not ok then
    vim.schedule(function()
      require("diffbandit.util.nvim").notify_error("live reload failed: " .. tostring(result))
    end)
    return nil
  end
  return result
end

local function run_step()
  local target = active
  if not target then
    return
  end
  if target.host.disposed or target.host ~= current_host() then
    M.sync()
    return
  end
  refresh_target(target)

  local time = now()
  if target.first_event then
    local quiet = target.debounce - (time - target.last_event)
    local limit = MAX_DEBOUNCE_MS - (time - target.first_event)
    if quiet > 0 and limit > 0 then
      arm(math.min(quiet, limit))
      return
    end
    target.first_event = nil
    check_watches(target)
    if target.watch_trouble then
      update_watches(target)
    end
  end

  if target.repo_dirty and target.repo and not target.scanning and not target.ready and not target.second_step then
    if time >= target.next_scan then
      start_scan(target)
    else
      arm(target.next_scan - time)
    end
  end

  if not (target.files_dirty or target.ready or target.second_step) then
    return
  end
  local reason = blocked()
  if reason then
    target.held = true
    if reason == "busy" then
      arm(BLOCKED_RETRY_MS)
    end
    return
  end
  target.held = nil
  local wait = INPUT_PAUSE_MS - (time - last_input)
  if not target.second_step then
    wait = math.max(wait, target.next_apply - time)
  end
  if wait > 0 then
    arm(wait)
    return
  end

  local own = false
  if target.second_step then
    local second_step = target.second_step
    target.second_step = nil
    M.stats.applies = M.stats.applies + 1
    apply(target, second_step)
  elseif target.files_dirty then
    target.files_dirty = false
    M.stats.file_checks = M.stats.file_checks + 1
    if target.host:live_files_changed() then
      apply(target, function()
        target.host:live_reload_files()
      end)
    end
  else
    local scan, before = target.ready.scan, target.ready.before
    target.ready = nil
    if not same_queue_state(target.host, before) then
      -- The user staged, committed, or toggled amend while this one waited.
      target.repo_dirty = true
    else
      M.stats.applies = M.stats.applies + 1
      local result = apply(target, function()
        return target.host:live_apply_queue(scan)
      end)
      target.scan = scan
      if result == "retry" then
        forget_scan(target)
        scan_failed(target)
      else
        target.failures = 0
      end
      if result == "wait" then
        forget_scan(target)
        target.waiting = true
      elseif type(result) == "function" then
        target.second_step = result
      end
      own = true
    end
  end
  if active == target and not target.host.disposed then
    refresh_target(target, own)
    if target.files_dirty or target.repo_dirty or target.ready or target.second_step then
      arm(0)
    end
  end
end

step = function()
  if running then
    run_step()
  end
end

--- Look for changes now instead of waiting for an event.
function M.check_now()
  M.sync()
  mark(true, true)
end

--- What is running, for tests: nil when live reload is idle.
function M.status()
  if not running then
    return nil
  end
  local watches = {}
  for path in pairs(active and active.watches or {}) do
    watches[#watches + 1] = path
  end
  table.sort(watches)
  return {
    watches = watches,
    fallback = active and active.fallback_running or 0,
    busy = active ~= nil and (active.files_dirty or active.repo_dirty or active.scanning
      or active.ready ~= nil or active.second_step ~= nil or active.first_event ~= nil) or false,
    waiting = active and active.waiting or false,
    failures = active and active.failures or 0,
  }
end

M.on_event_for_test = function(path, filename, err)
  local watch = active and active.watches[path]
  if watch then
    on_event(watch, err, filename)
  end
end

return M
