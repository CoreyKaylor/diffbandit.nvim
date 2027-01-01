-- Mercurial (hg) backend. Implements the DiffBandit VCS contract (routed by
-- diffbandit.vcs) with a scoped v1 feature set:
--   * Working-copy diff queue & revision/commit/compare diffs (`hg status`, `hg cat`)
--   * Commit panel with file-level selection (`hg commit`, `--amend`), worktree
--     discard (`hg revert`), untracked delete, and `.hgignore` append
--   * Commit log / DAG browser, commit detail inspector, `hg graft` & `hg backout`
--   * Branches & bookmarks browser (`hg branches`, `hg bookmarks`, `hg update`, `hg merge`)
--   * 3-way merge conflict resolution (`hg resolve --list`, `p1()`/`p2()`/`ancestor()`, `hg resolve -m`)
--
-- Hunk-level staging is intentionally unsupported (`CAPABILITIES.hunk_stage = false`)
-- because Mercurial has no Git-style index; discarding a hunk back into the
-- working-tree file still works cleanly.

local process = require("diffbandit.util.process")
local pending = require("diffbandit.util.pending")
local text = require("diffbandit.util.text")
local git = require("diffbandit.git")
local git_sources = require("diffbandit.git.sources")

local shared = git._shared

local M = {}

M.CAPABILITIES = {
  kind = "hg",
  label = "Mercurial",
  hunk_stage = false,
  hunk_discard = true,
  file_stage = true,
  stashes = false,
  reflog = false,
  ops = false,
  interactive_rebase = false,
  cherry_pick = true,
  revert = true,
  reset = false,
  jj_ops = false,
  branch_delete = true,
  branch_force_delete = false,
  branch_merge = true,
  branch_rebase = false,
  branch_label = "bookmark",
  remotes = true,
}

local NULL_NODE = "0000000000000000000000000000000000000000"
local GIT_EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

-- In-memory file-level commit selection per repository root. Toggling <Space>
-- in the commit panel selects/deselects files for the next `hg commit` without
-- mutating `.hg/dirstate` until commit time.
local selected_files = {}

local generation = 0
local function bump_generation()
  generation = generation + 1
end

function M.generation()
  return generation
end

local function hg_bin()
  local custom = vim.env.DIFFBANDIT_HG_BIN
  if custom and custom ~= "" then
    return custom
  end
  return "hg"
end

local function trim(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function normalize_path(path)
  return (tostring(path or ""):gsub("\\", "/"))
end

local function is_null_node(rev)
  if not rev or rev == "" or rev == "null" or rev == GIT_EMPTY_TREE then
    return true
  end
  return rev:match("^0+$") ~= nil
end

-- Map Git-centric sentinel names onto Mercurial revsets.
local function hg_rev(rev)
  if not rev or rev == "" or rev == "HEAD" then
    return "."
  end
  if rev == GIT_EMPTY_TREE then
    return "null"
  end
  return rev
end

-- ---------------------------------------------------------------------------
-- Process execution

local function build_cmd(args)
  local cmd = { hg_bin(), "--noninteractive" }
  vim.list_extend(cmd, args or {})
  return cmd
end

local function hg_exec(root, args, opts)
  opts = opts or {}
  local output, err = process.run(build_cmd(args), {
    cwd = root,
    env = vim.tbl_extend("force", { HGPLAIN = "1" }, opts.env or {}),
  })
  if output == nil then
    return nil, err or "hg command failed"
  end
  return output, nil
end

local function hg_read(root, args)
  return hg_exec(root, args)
end

local function hg_output(root, args)
  return hg_exec(root, args)
end

local function hg_async(root, args, callback)
  local cmd = build_cmd(args)
  if vim.system then
    local token = pending.begin("hg_async")
    local ok, spawn_err = pcall(vim.system, cmd, {
      cwd = root,
      text = false,
      env = { HGPLAIN = "1" },
    }, function(result)
      local err
      if result.code ~= 0 then
        err = trim(result.stderr or result.stdout or "")
        if err == "" then
          err = "hg command failed"
        end
      end
      vim.schedule(function()
        local cb_ok, cb_err = pcall(callback, result.code == 0, err, result.stdout or "")
        pending.done(token)
        if not cb_ok then
          error(cb_err, 0)
        end
      end)
    end)
    if not ok then
      pending.done(token)
      error(spawn_err, 0)
    end
    return true
  end
  local output, err = hg_exec(root, args)
  vim.schedule(function()
    callback(output ~= nil, err, output or "")
  end)
  return true
end

-- ---------------------------------------------------------------------------
-- Root & paths

local function abs_path(root, path)
  return root .. "/" .. normalize_path(path)
end

M.abs_path = abs_path
M.relpath = git.relpath
M.find_loaded_buffer = git.find_loaded_buffer

function M.find_root(start)
  local uv = vim.uv or vim.loop
  local dir = start and start ~= "" and start or uv.cwd()
  dir = vim.fn.fnamemodify(dir, ":p")
  if vim.fn.isdirectory(dir) ~= 1 then
    dir = vim.fn.fnamemodify(dir, ":h")
  end
  dir = (dir:gsub("/$", ""))
  local out, err = hg_output(dir, { "root" })
  if not out then
    return nil, err or "not a Mercurial repository"
  end
  local root = trim(out):gsub("/$", "")
  if root == "" then
    return nil, "not a Mercurial repository"
  end
  return root, nil
end

function M.root(opts)
  opts = opts or {}
  local uv = vim.uv or vim.loop
  local name = vim.api.nvim_buf_get_name(0)
  local start = opts.root
    or opts.path
    or (opts.scope == "current" and opts.pathspecs and opts.pathspecs[1])
    or (name ~= "" and name or nil)
    or uv.cwd()
  return M.find_root(start)
end

-- ---------------------------------------------------------------------------
-- Revisions & blobs

local function resolve_nodes(root, revset)
  local out, err = hg_output(root, { "log", "-r", hg_rev(revset), "-T", "{node}\n" })
  if not out then
    return nil, err
  end
  local nodes = {}
  for _, line in ipairs(text.split_lines(out)) do
    local t = trim(line)
    if t ~= "" then
      nodes[#nodes + 1] = t
    end
  end
  return nodes, nil
end

function M.resolve_single(root, rev)
  if is_null_node(rev) then
    return NULL_NODE, nil
  end
  local nodes, err = resolve_nodes(root, rev)
  if not nodes then
    return nil, err
  end
  if #nodes ~= 1 then
    return nil, string.format("revision %s resolves to %d changesets", tostring(rev), #nodes)
  end
  return nodes[1], nil
end

function M.is_revision(root, rev)
  if not rev or rev == "" or rev:sub(1, 1) == "-" then
    return false
  end
  return M.resolve_single(root, rev) ~= nil
end

local function spec_rev(root, rev)
  rev = hg_rev(rev)
  if is_null_node(rev) then
    return "null", nil
  end
  if not rev:find(":", 1, true) then
    return rev, nil
  end
  return M.resolve_single(root, rev)
end

local function read_rev_file(root, rev, path)
  rev = hg_rev(rev)
  if is_null_node(rev) then
    return nil, "file absent in null revision"
  end
  return hg_read(root, { "cat", "-r", rev, "--", normalize_path(path) })
end

-- Git-shaped spec: ":path" reads working-copy parent (`.`); "REV:path" reads REV.
local function read_blob(root, spec)
  if spec:sub(1, 1) == ":" then
    return read_rev_file(root, ".", spec:sub(2))
  end
  local rev, path = spec:match("^([^:]*):(.*)$")
  if not rev then
    return nil, "invalid blob spec: " .. tostring(spec)
  end
  return read_rev_file(root, rev, path)
end

function M.read_index(root, path)
  return read_blob(root, ":" .. normalize_path(path))
end

function M.read_head(root, path, base)
  return read_rev_file(root, base or ".", path)
end

function M.read_blobs(root, specs)
  local results = {}
  for index, spec in ipairs(specs or {}) do
    local output, err = read_blob(root, spec)
    results[index] = { output, err }
  end
  return results
end

function M.read_worktree(root, path, use_buffer)
  return git.read_worktree(root, path, use_buffer)
end

function M.write_worktree(root, path, value, use_buffer)
  return git.write_worktree(root, path, value, use_buffer)
end

-- ---------------------------------------------------------------------------
-- Status & diff sources

local function append_pathspecs(args, pathspecs)
  if pathspecs and #pathspecs > 0 then
    args[#args + 1] = "--"
    for _, p in ipairs(pathspecs) do
      args[#args + 1] = normalize_path(p)
    end
  end
end

-- Parse `hg status -C` output into DiffBandit queue entries.
-- Lines look like:
--   M path/a.lua
--   A path/new.lua
--     path/old.lua        (copy/rename source for the preceding A line)
--   R path/old.lua
--   ! path/missing.lua
--   ? path/untracked.lua
local function parse_status(output, read_only)
  local raw_entries = {}
  local removed_set = {}
  local last_added = nil

  for _, line in ipairs(text.split_lines(output or "")) do
    if line:sub(1, 2) == "  " and last_added then
      last_added.copy_source = normalize_path(line:sub(3))
      last_added = nil
    else
      local code = line:sub(1, 1)
      local rest = line:sub(3)
      if rest ~= "" and (code == "M" or code == "A" or code == "R" or code == "!" or code == "?") then
        local path = normalize_path(rest)
        local item = { code = code, path = path }
        raw_entries[#raw_entries + 1] = item
        if code == "R" then
          removed_set[path] = true
          last_added = nil
        elseif code == "A" then
          last_added = item
        else
          last_added = nil
        end
      else
        last_added = nil
      end
    end
  end

  -- Fold `A new` + copy source `old` + `R old` into a single rename entry.
  local folded_removed = {}
  for _, item in ipairs(raw_entries) do
    if item.code == "A" and item.copy_source and removed_set[item.copy_source] then
      item.is_rename = true
      folded_removed[item.copy_source] = true
    end
  end

  local entries = {}
  for _, item in ipairs(raw_entries) do
    if not (item.code == "R" and folded_removed[item.path]) then
      local status, raw_status, old_path, untracked
      if item.is_rename then
        status = "R"
        raw_status = "R"
        old_path = item.copy_source
      elseif item.code == "M" then
        status = "M"
        raw_status = "M"
      elseif item.code == "A" then
        status = "A"
        raw_status = "A"
        old_path = item.copy_source
      elseif item.code == "R" or item.code == "!" then
        status = "D"
        raw_status = item.code
      elseif item.code == "?" then
        status = "?"
        raw_status = "?"
        untracked = true
      end
      if status then
        entries[#entries + 1] = {
          status = status,
          raw_status = raw_status,
          path = item.path,
          old_path = old_path,
          untracked = untracked == true,
          actions_enabled = not read_only and status ~= "R",
          modes = {},
        }
      end
    end
  end

  table.sort(entries, function(a, b)
    return a.path < b.path
  end)
  return entries
end

local function list_working_changes(root, opts)
  local flags = opts.include_untracked == false and "-mard" or "-mardu"
  local args = { "status", flags, "-C" }
  append_pathspecs(args, opts.pathspecs)
  local out, err = hg_output(root, args)
  if not out then
    return nil, err
  end
  return parse_status(out, opts.read_only == true), nil
end

local function list_rev_changes(root, from_rev, to_rev, pathspecs, read_only)
  local args
  if is_null_node(from_rev) then
    args = { "status", "--change", hg_rev(to_rev), "-mard", "-C" }
  else
    args = { "status", "--rev", hg_rev(from_rev), "--rev", hg_rev(to_rev), "-mard", "-C" }
  end
  append_pathspecs(args, pathspecs)
  local out, err = hg_output(root, args)
  if not out then
    return nil, err
  end
  return parse_status(out, read_only), nil
end

local sources = git_sources.new({
  git_summary = function()
    return nil
  end,
  numstat = function()
    return nil
  end,
  entry_modes = function(_, _, entry)
    return entry and entry.modes or {}
  end,
  abs_path = abs_path,
  read_blob = read_blob,
  read_worktree = shared.read_worktree_text,
  read_worktree_raw = shared.read_worktree_raw,
  read_worktree_symlink = shared.read_worktree_symlink,
  find_loaded_buffer = shared.find_loaded_buffer,
  has_modified_loaded_buffer = shared.has_modified_loaded_buffer,
})

function M.sources_for_entry(queue, index)
  local entry = queue.entries[index]
  if not entry then
    return nil, "no changed file at queue index " .. tostring(index)
  end
  local left, left_err = sources.source_from_kind(queue, entry, "left")
  if not left then
    return nil, left_err
  end
  local right, right_err = sources.source_from_kind(queue, entry, "right")
  if not right then
    return nil, right_err
  end
  if left.git_binary_hex or right.git_binary_hex or left.git_binary_hidden or right.git_binary_hidden then
    entry.content_kind = "binary"
    entry.actions_enabled = false
    entry.actions_disabled_reason = (left.git_binary_hidden or right.git_binary_hidden)
      and "binary file is not rendered as text"
      or "binary hex view is read-only"
    left.git_readonly_reason = entry.actions_disabled_reason
    right.git_readonly_reason = entry.actions_disabled_reason
    left.editable = nil
    right.editable = nil
  end
  return { left = left, right = right, entry = entry, index = index }, nil
end

-- ---------------------------------------------------------------------------
-- Unmerged / 3-way merge conflicts

function M.unmerged_entries(root, pathspecs)
  local args = { "resolve", "--list" }
  append_pathspecs(args, pathspecs)
  local out = hg_output(root, args)
  if not out then
    return {}
  end
  local filter
  if pathspecs and #pathspecs > 0 then
    filter = {}
    for _, p in ipairs(pathspecs) do
      filter[normalize_path(p)] = true
    end
  end
  local entries = {}
  for _, line in ipairs(text.split_lines(out)) do
    local code, rest = line:match("^([UR])%s+(.+)$")
    if code == "U" and rest then
      local path = normalize_path(rest)
      if not filter or filter[path] then
        entries[#entries + 1] = {
          status = "U",
          raw_status = "UU",
          path = path,
          unmerged = true,
          actions_enabled = false,
          actions_disabled_reason = "resolve merge conflicts in 3-way merge view",
          modes = {},
        }
      end
    end
  end
  table.sort(entries, function(a, b)
    return a.path < b.path
  end)
  return entries
end

function M.has_unmerged(root)
  return #M.unmerged_entries(root) > 0
end

-- ---------------------------------------------------------------------------
-- Queue

local function normalize_opts(opts, config)
  opts = vim.tbl_extend("force", {}, config or {}, opts or {})
  opts.mode = opts.mode or "unstaged"
  if opts.mode == "cached" or opts.mode == "staged" then
    -- Mercurial has no staging area; treat staged/all working-copy views as
    -- working copy against `.` (or explicit `opts.base`).
    opts.mode = "unstaged"
  end
  opts.scope = opts.scope or opts.default_scope or "repo"
  if opts.mode == "rev" and (not opts.base or not opts.target) then
    return nil, "revision mode requires both base and target revisions"
  end
  opts.pathspecs = opts.pathspecs or {}
  opts.index_tracks_additions = false
  return opts, nil
end

function M.live_watch_paths(root)
  return {
    { path = root .. "/.hg", prefix = ".hg/" },
    -- Exists only while a merge is unfinished.
    { path = root .. "/.hg/merge", prefix = ".hg/merge/" },
  }
end

-- See git's live_event.
function M.live_event(name)
  local hg_name = name:match("^%.hg/(.*)")
  if hg_name then
    return hg_name == "dirstate" or hg_name == "branch" or hg_name:find("^bookmarks") ~= nil
      or hg_name:find("^merge") ~= nil
  end
  return git.live_event(name)
end

-- Live reload's background check (see git's scan_async). build() runs the
-- usual blocking queue build.
function M.scan_async(root, opts, hint, callback)
  process.run_many_async({
    build_cmd({ "status", "-mardu" }),
    build_cmd({ "log", "-r", ".", "-T", "{node} {branch}" }),
    build_cmd({ "resolve", "--list" }),
  }, function(results)
    for _, result in ipairs(results) do
      if not result[1] then
        callback(nil, result[2])
        return
      end
    end
    local output = table.concat({ results[1][1], results[2][1], results[3][1] }, "\2")
    shared.finish_scan(root, hint.entries, output, function()
      return M.queue(shared.scan_queue_opts(root, opts))
    end, callback)
  end, { cwd = root, env = { HGPLAIN = "1" } })
end

function M.queue(opts, config)
  local normalized, normalize_err = normalize_opts(opts, config)
  if not normalized then
    return nil, normalize_err
  end
  local root, root_err = M.root(normalized)
  if not root then
    return nil, root_err
  end
  normalized.root = root
  if normalized.scope == "current" then
    local name = vim.api.nvim_buf_get_name(0)
    local target = normalized.path or (normalized.pathspecs and normalized.pathspecs[1]) or (name ~= "" and name or nil)
    if not target then
      return nil, "no current file for hg diff"
    end
    normalized.pathspecs = { M.relpath(root, target) }
  end

  local entries, entries_err
  if normalized.mode == "rev" then
    local base_spec, base_err = spec_rev(root, normalized.base)
    if not base_spec then
      return nil, base_err
    end
    local target_spec, target_err = spec_rev(root, normalized.target)
    if not target_spec then
      return nil, target_err
    end
    normalized.ref_labels = {
      base = tostring(normalized.base),
      target = tostring(normalized.target),
      index = ".",
      worktree = "working copy",
    }
    normalized.base = base_spec
    normalized.target = target_spec
    entries, entries_err = list_rev_changes(root, base_spec, target_spec, normalized.pathspecs, normalized.read_only == true)
  else
    local base_ref = normalized.base and normalized.base ~= "" and normalized.base ~= "HEAD" and normalized.base or "."
    local base_spec, base_err = spec_rev(root, base_ref)
    if not base_spec then
      return nil, base_err
    end
    normalized.ref_labels = {
      index = base_ref,
      base = base_ref,
      worktree = "working copy",
    }
    if base_ref ~= "." then
      normalized.mode = "all"
      normalized.base = base_spec
      local args = { "status", "--rev", base_spec, "-mard" .. (normalized.include_untracked == false and "" or "u"), "-C" }
      append_pathspecs(args, normalized.pathspecs)
      local out, err = hg_output(root, args)
      if not out then
        return nil, err
      end
      entries = parse_status(out, normalized.read_only == true)
    else
      normalized.mode = "unstaged"
      entries, entries_err = list_working_changes(root, normalized)
    end
  end
  if not entries then
    return nil, entries_err
  end

  if normalized.mode ~= "rev" then
    local unmerged = M.unmerged_entries(root, normalized.pathspecs)
    local by_path = {}
    for index, entry in ipairs(entries) do
      by_path[entry.path] = index
    end
    for _, conflict in ipairs(unmerged) do
      if by_path[conflict.path] then
        entries[by_path[conflict.path]] = conflict
      else
        entries[#entries + 1] = conflict
      end
    end
    table.sort(entries, function(a, b)
      return a.path < b.path
    end)
  end

  if #entries == 0 and normalized.scope == "current" and normalized.use_buffer ~= false then
    local current_path = normalized.pathspecs and normalized.pathspecs[1]
    if current_path and shared.has_modified_loaded_buffer(root, current_path) then
      entries[#entries + 1] = {
        status = "M",
        raw_status = "buffer",
        path = current_path,
        buffer_only = true,
        modes = {},
      }
    end
  end
  if #entries == 0 then
    return nil, "no hg changes"
  end

  local queue = {
    kind = "git",
    vcs = "hg",
    root = root,
    opts = normalized,
    entries = entries,
    index = 1,
    source_cache = {},
  }

  function queue.load(index)
    local entry = queue.entries[index]
    local cacheable = normalized.use_buffer == false or not shared.entry_uses_modified_buffer(root, entry)
    if cacheable and queue.source_cache[index] then
      return queue.source_cache[index], nil
    end
    local loaded, load_err = M.sources_for_entry(queue, index)
    if loaded and cacheable then
      queue.source_cache[index] = loaded
    end
    return loaded, load_err
  end

  return queue, nil
end

-- ---------------------------------------------------------------------------
-- History / Log

local LOG_TEMPLATE = table.concat({
  "{node}",
  "{node|short}",
  "{p1node} {p2node}",
  "{author|person}",
  "{date|shortdate}",
  "{desc|firstline}",
  "{branch}",
  "{bookmarks}",
  "{tags}",
  "{phase}",
  "{desc}",
}, "\\x1f") .. "\\x1e"

local function split_parents(raw)
  local parents = {}
  for _, p in ipairs(vim.split(raw or "", "%s+", { trimempty = true })) do
    if not is_null_node(p) then
      parents[#parents + 1] = p
    end
  end
  return parents
end

local function build_refs(branch, bookmarks_raw, tags_raw, is_wc_parent)
  local refs = {}
  local seen = {}
  local function add(label)
    if label and label ~= "" and not seen[label] then
      seen[label] = true
      refs[#refs + 1] = label
    end
  end
  if is_wc_parent then
    add(branch and branch ~= "" and ("@ -> " .. branch) or "@")
  elseif branch and branch ~= "" and branch ~= "default" then
    add(branch)
  end
  for _, bm in ipairs(vim.split(bookmarks_raw or "", "%s+", { trimempty = true })) do
    add(bm)
  end
  for _, tag in ipairs(vim.split(tags_raw or "", "%s+", { trimempty = true })) do
    if tag ~= "tip" then
      add("tag: " .. tag)
    end
  end
  return refs
end

local function parse_log(output, wc_node)
  local commits = {}
  for _, record in ipairs(git._private.split_char(output or "", "\30")) do
    record = record:gsub("^\n", "")
    if record ~= "" then
      local f = git._private.split_char(record, "\31")
      local hash = f[1] or ""
      if hash ~= "" then
        local branch = f[7] or ""
        local bookmarks = vim.split(f[8] or "", "%s+", { trimempty = true })
        local is_wc = wc_node ~= nil and hash == wc_node
        commits[#commits + 1] = {
          hash = hash,
          short_hash = f[2] or hash:sub(1, 12),
          parents = split_parents(f[3]),
          author = f[4] or "",
          date = f[5] or "",
          subject = (f[6] and f[6] ~= "" and f[6]) or "(no description)",
          branch = branch,
          bookmarks = bookmarks,
          refs = build_refs(branch, f[8], f[9], is_wc),
          is_head = is_wc,
          immutable = f[10] == "public",
          working_copy = is_wc,
          description = f[11] or "",
        }
      end
    end
  end
  return commits
end

function M.log(root, opts)
  opts = opts or {}
  local args = { "log", "-T", LOG_TEMPLATE }
  if opts.rev and opts.rev ~= "" then
    args[#args + 1] = "-r"
    args[#args + 1] = hg_rev(opts.rev)
  elseif not opts.all then
    args[#args + 1] = "-r"
    args[#args + 1] = "reverse(ancestors(.))"
  else
    args[#args + 1] = "-r"
    args[#args + 1] = "reverse(all())"
  end
  if opts.max_count then
    args[#args + 1] = "-l"
    args[#args + 1] = tostring(opts.max_count)
  end
  append_pathspecs(args, opts.pathspecs)
  local out, err = hg_output(root, args)
  if not out then
    return nil, err
  end
  local wc_node = M.resolve_single(root, ".")
  return parse_log(out, wc_node), nil
end

function M.log_stats_async(root, opts, callback)
  opts = opts or {}
  local args = { "log", "-T", "{node}\\x1f{count(files)}\\x1e" }
  if opts.rev and opts.rev ~= "" then
    args[#args + 1] = "-r"
    args[#args + 1] = hg_rev(opts.rev)
  elseif not opts.all then
    args[#args + 1] = "-r"
    args[#args + 1] = "reverse(ancestors(.))"
  else
    args[#args + 1] = "-r"
    args[#args + 1] = "reverse(all())"
  end
  if opts.max_count then
    args[#args + 1] = "-l"
    args[#args + 1] = tostring(opts.max_count)
  end
  append_pathspecs(args, opts.pathspecs)
  hg_async(root, args, function(ok, err, output)
    if not ok then
      callback(nil, err)
      return
    end
    local stats = {}
    for _, record in ipairs(git._private.split_char(output, "\30")) do
      record = record:gsub("^\n", "")
      local f = git._private.split_char(record, "\31")
      if f[1] and f[1] ~= "" then
        stats[f[1]] = { files = tonumber(f[2]) or 0, added = 0, removed = 0 }
      end
    end
    callback(stats, nil)
  end)
end

local DETAILS_TEMPLATE = table.concat({
  "{node}",
  "{author|person}",
  "{author|email}",
  "{date|isodate}",
  "{branch}",
  "{bookmarks}",
  "{tags}",
  "{p1node} {p2node}",
  "{desc}",
}, "\\x1f")

function M.commit_details_async(root, hash, pathspecs, callback)
  hg_async(root, { "log", "-r", hg_rev(hash), "-T", DETAILS_TEMPLATE }, function(ok, err, output)
    if not ok then
      callback(nil, err)
      return
    end
    local f = git._private.split_char(output, "\31")
    local details = {
      hash = f[1] or hash,
      author = f[2] or "",
      author_email = f[3] or "",
      author_date = f[4] or "",
      committer = f[2] or "",
      committer_email = f[3] or "",
      committer_date = f[4] or "",
      refs = build_refs(f[5], f[6], f[7], false),
      parents = split_parents(f[8]),
      message = vim.split((f[9] or ""):gsub("%s+$", ""), "\n", { plain = true }),
      files = {},
    }
    local st_args = { "status", "--change", hg_rev(details.hash), "-mard", "-C" }
    append_pathspecs(st_args, pathspecs)
    hg_async(root, st_args, function(sok, _, sout)
      if sok then
        for _, entry in ipairs(parse_status(sout, true)) do
          details.files[#details.files + 1] = {
            path = entry.path,
            old_path = entry.old_path,
            status = entry.status,
          }
        end
      end
      callback(details, nil)
    end)
  end)
end

function M.commit_metadata(root, rev)
  local commits, err = M.log(root, { rev = hg_rev(rev), max_count = 2 })
  if not commits then
    return nil, err
  end
  if #commits ~= 1 then
    return nil, string.format("revision %s resolves to %d changesets", tostring(rev), #commits)
  end
  return commits[1], nil
end

local function review_queue_opts(opts, review)
  local next_opts = vim.tbl_extend("force", {}, opts or {})
  next_opts.mode = "rev"
  next_opts.read_only = true
  next_opts.include_untracked = false
  next_opts.review = review
  return next_opts
end

function M.commit_queue(root, rev, opts, config)
  if not rev or rev == "" then
    return nil, "commit revision is required"
  end
  local meta, meta_err = M.commit_metadata(root, rev)
  if not meta then
    return nil, meta_err
  end
  local base = #meta.parents == 1 and meta.parents[1] or (#meta.parents == 0 and "null" or nil)
  if not base then
    return nil, "merge commits are not supported in commit review yet"
  end
  local queue_opts = review_queue_opts(vim.tbl_extend("force", opts or {}, {
    root = root,
    base = base,
    target = meta.hash,
  }), {
    kind = "commit",
    title = (meta.short_hash or rev) .. " " .. (meta.subject or ""),
    commit = meta,
    base = base,
    target = meta.hash,
  })
  return M.queue(queue_opts, config)
end

function M.merge_base(root, base, target)
  return M.resolve_single(root, string.format("ancestor(%s, %s)", hg_rev(base), hg_rev(target)))
end

function M.compare_queue(root, base, target, opts, config)
  opts = opts or {}
  local base_ref = hg_rev(base)
  local target_ref = hg_rev(target)
  local compare_base = base_ref
  if opts.direct ~= true then
    local mb, err = M.merge_base(root, base_ref, target_ref)
    if not mb then
      return nil, err
    end
    compare_base = mb
  end
  local queue_opts = review_queue_opts(vim.tbl_extend("force", opts, {
    root = root,
    base = compare_base,
    target = target_ref,
  }), {
    kind = "compare",
    title = string.format("%s..%s", base_ref, target_ref),
    base = compare_base,
    requested_base = base_ref,
    target = target_ref,
    direct = opts.direct == true,
  })
  return M.queue(queue_opts, config)
end

-- ---------------------------------------------------------------------------
-- Branches & Bookmarks

function M.current_branch(root)
  local out = hg_output(root, { "branch" })
  local name = trim(out or "")
  return name ~= "" and name or "default"
end

function M.default_branch(root)
  for _, cand in ipairs({ "main", "master", "default" }) do
    if M.is_revision(root, cand) then
      return cand
    end
  end
  return M.current_branch(root)
end

function M.list_branches(root)
  local branches = {}
  local seen = {}
  local cur_branch = M.current_branch(root)

  -- Bookmarks first (lightweight Git-like branch pointers in Mercurial).
  local bm_out = hg_output(root, { "bookmarks", "-T", "{bookmark}\\x1f{node|short}\\x1f{if(active, 'true', '')}\\n" })
  for _, line in ipairs(text.split_lines(bm_out or "")) do
    local name, oid, active = line:match("^([^\31]+)\31([^\31]*)\31(.*)$")
    if name and name ~= "" and not seen[name] then
      seen[name] = true
      branches[#branches + 1] = {
        refname = name,
        name = name,
        oid = oid ~= "" and oid or nil,
        short_hash = oid ~= "" and oid or nil,
        current = active == "True" or active == "true" or active == "*" or active == name,
        remote = false,
        hg_kind = "bookmark",
      }
    end
  end

  -- Named branches.
  local br_out, br_err = hg_output(root, { "branches", "-T", "{branch}\\x1f{node|short}\\n" })
  if not br_out and #branches == 0 then
    return nil, br_err
  end
  for _, line in ipairs(text.split_lines(br_out or "")) do
    local name, oid = line:match("^([^\31]+)\31(.*)$")
    if name and name ~= "" and not seen[name] then
      seen[name] = true
      branches[#branches + 1] = {
        refname = name,
        name = name,
        oid = oid ~= "" and oid or nil,
        short_hash = oid ~= "" and oid or nil,
        current = name == cur_branch,
        remote = false,
        hg_kind = "branch",
      }
    end
  end

  table.sort(branches, function(a, b)
    if a.current ~= b.current then
      return a.current == true
    end
    return a.name < b.name
  end)
  return branches, nil
end

function M.branch_details(root, branch)
  local name = type(branch) == "table" and branch.name or tostring(branch or "")
  if name == "" then
    return nil, "branch or bookmark name is required"
  end
  local base_ref = M.default_branch(root)
  local mb = M.merge_base(root, base_ref, name)
  local ahead_nodes = resolve_nodes(root, string.format("only(%s, %s)", name, base_ref)) or {}
  local behind_nodes = resolve_nodes(root, string.format("only(%s, %s)", base_ref, name)) or {}
  local div_rev = mb
    and string.format("reverse((%s::%s) + (%s::%s))", mb, name, mb, base_ref)
    or string.format("reverse(ancestors(%s))", name)
  local commits = M.log(root, { rev = div_rev, max_count = 14 }) or {}
  local mb_meta = mb and M.commit_metadata(root, mb) or nil
  local changed_files = {}
  if mb and name ~= base_ref then
    local entries = list_rev_changes(root, mb, name, nil, true) or {}
    for _, e in ipairs(entries) do
      changed_files[#changed_files + 1] = { path = e.path, status = e.status, old_path = e.old_path }
    end
  end
  return {
    name = name,
    current = type(branch) == "table" and branch.current == true or false,
    remote = false,
    base_ref = base_ref,
    merge_base_hash = mb,
    merge_base_short = (mb_meta and mb_meta.short_hash) or (mb and mb:sub(1, 12)) or nil,
    merge_base_subject = mb_meta and mb_meta.subject or "",
    ahead_base = #ahead_nodes,
    behind_base = #behind_nodes,
    is_merged = mb ~= nil and #ahead_nodes == 0,
    divergence_commits = commits,
    changed_files = changed_files,
  }, nil
end

function M.branch_details_async(root, branch, callback)
  vim.schedule(function()
    local details, err = M.branch_details(root, branch)
    callback(details, err)
  end)
end

function M.is_worktree_dirty(root)
  local out = hg_output(root, { "status", "-mard" })
  return out ~= nil and trim(out) ~= "", nil
end

function M.checkout_branch(root, name)
  name = trim(name or "")
  if name == "" then
    return false, "branch or bookmark name is required"
  end
  local _, err = hg_output(root, { "update", "--", name })
  if err then
    return false, err
  end
  bump_generation()
  return true, "updated to " .. name
end

function M.create_branch(root, name, start_point)
  name = trim(name or "")
  if name == "" then
    return false, "bookmark name is required"
  end
  local args = { "bookmark" }
  if start_point and start_point ~= "" then
    args[#args + 1] = "-r"
    args[#args + 1] = hg_rev(start_point)
  end
  args[#args + 1] = "--"
  args[#args + 1] = name
  local _, err = hg_output(root, args)
  if err then
    return false, err
  end
  bump_generation()
  return true, "created bookmark " .. name
end

function M.delete_branch(root, name)
  name = trim(name or "")
  if name == "" then
    return false, "bookmark name is required"
  end
  local _, err = hg_output(root, { "bookmark", "-d", "--", name })
  if err then
    return false, err
  end
  bump_generation()
  return true, "deleted bookmark " .. name
end

function M.merge_branch(root, name)
  name = trim(name or "")
  if name == "" then
    return false, "branch or bookmark name is required", false
  end
  local out, err = hg_output(root, { "merge", "--", name })
  bump_generation()
  local conflicted = M.has_unmerged(root)
  if conflicted then
    return true, "merge has conflicts to resolve", true
  end
  if err then
    return false, err, false
  end
  return true, trim(out or ("merged " .. name)), false
end

-- ---------------------------------------------------------------------------
-- History actions & remotes

function M.cherry_pick(root, rev)
  if not rev or rev == "" then
    return false, "revision is required", false
  end
  local _, err = hg_output(root, { "graft", "--", hg_rev(rev) })
  bump_generation()
  local conflicted = M.has_unmerged(root)
  if conflicted then
    return true, "graft paused with conflicts", true
  end
  if err then
    return false, err, false
  end
  return true, "grafted " .. tostring(rev):sub(1, 12), false
end

function M.revert_commit(root, rev, opts)
  opts = opts or {}
  if not rev or rev == "" then
    return false, "revision is required", false
  end
  local args = { "backout", "-r", hg_rev(rev) }
  if opts.no_commit then
    args[#args + 1] = "--no-commit"
  end
  local _, err = hg_output(root, args)
  bump_generation()
  local conflicted = M.has_unmerged(root)
  if conflicted then
    return true, "backout paused with conflicts", true
  end
  if err then
    return false, err, false
  end
  return true, "backed out " .. tostring(rev):sub(1, 12), false
end

function M.fetch_async(root, callback)
  hg_async(root, { "pull" }, function(ok, err, out)
    bump_generation()
    callback(ok, ok and (trim(out) ~= "" and trim(out) or "pulled changes") or err)
  end)
end

function M.pull_async(root, callback)
  hg_async(root, { "pull", "-u" }, function(ok, err, out)
    bump_generation()
    callback(ok, ok and (trim(out) ~= "" and trim(out) or "pulled and updated") or err)
  end)
end

function M.push_async(root, _, callback)
  hg_async(root, { "push" }, function(ok, err, out)
    callback(ok, ok and (trim(out) ~= "" and trim(out) or "pushed changes") or err)
  end)
end

-- ---------------------------------------------------------------------------
-- File-level commit selection & worktree actions (no hunk staging)

local function set_selected(root, path, selected)
  selected_files[root] = selected_files[root] or {}
  selected_files[root][normalize_path(path)] = selected or nil
end

local function is_selected(root, entry)
  return not entry.unmerged and (selected_files[root] or {})[normalize_path(entry.path)] == true
end

function M.file_stage_states(root, entries)
  local states = {}
  for index, entry in ipairs(entries or {}) do
    local selected = entry and entry.path and is_selected(root, entry)
    states[index] = selected and "staged" or "unstaged"
  end
  return states
end

function M.queue_stage_states(queue)
  queue = queue or {}
  return M.file_stage_states(queue.root, queue.entries)
end

function M.snapshot_has_staged_changes()
  return false
end

function M.has_staged_changes(root, path)
  local sel = selected_files[root]
  return sel ~= nil and sel[normalize_path(path)] == true
end

function M.has_any_staged_changes(root)
  local sel = selected_files[root]
  return sel ~= nil and next(sel) ~= nil
end

function M.file_stage_state(root, entry)
  if not entry or not entry.path then
    return "unstaged"
  end
  return is_selected(root, entry) and "staged" or "unstaged"
end

function M.stage_file(root, entry)
  if not entry or not entry.path then
    return false, "no file entry to select"
  end
  set_selected(root, entry.path, true)
  bump_generation()
  return true, nil
end

function M.unstage_file(root, entry)
  if not entry or not entry.path then
    return false, "no file entry to deselect"
  end
  set_selected(root, entry.path, false)
  bump_generation()
  return true, nil
end

function M.toggle_file_stage(root, entry)
  if M.file_stage_state(root, entry) == "staged" then
    return M.unstage_file(root, entry)
  end
  return M.stage_file(root, entry)
end

function M.toggle_file_stage_async(root, entry, _, state, callback)
  local token = pending.begin("hg_toggle_file_stage")
  vim.schedule(function()
    local ok, err = pcall(function()
      if state == "staged" or state == "partial" then
        callback(M.unstage_file(root, entry))
      elseif state then
        callback(M.stage_file(root, entry))
      else
        callback(M.toggle_file_stage(root, entry))
      end
    end)
    pending.done(token)
    if not ok then
      error(err, 0)
    end
  end)
end

function M.discard_worktree_file(root, entry)
  if not entry or not entry.path then
    return false, "no file entry to discard"
  end
  local args = { "revert", "--no-backup", "--", normalize_path(entry.path) }
  local _, err = hg_output(root, args)
  if err then
    return false, err
  end
  set_selected(root, entry.path, false)
  bump_generation()
  vim.schedule(function()
    pcall(vim.cmd, "checktime")
  end)
  return true, nil
end

function M.delete_untracked_file(root, entry)
  local ok, err = git.delete_untracked_file(root, entry)
  if ok and entry and entry.path then
    set_selected(root, entry.path, false)
    bump_generation()
  end
  return ok, err
end

function M.append_gitignore(root, pattern)
  pattern = trim(pattern or "")
  if pattern == "" then
    return false, "ignore pattern cannot be empty"
  end
  local ignore_path = root .. "/.hgignore"
  local existing = vim.fn.filereadable(ignore_path) == 1 and vim.fn.readfile(ignore_path) or {}
  local has_glob = false
  for _, line in ipairs(existing) do
    local t = trim(line)
    if t == "syntax: glob" then
      has_glob = true
    elseif t == pattern then
      return true, nil
    end
  end
  if not has_glob then
    existing[#existing + 1] = "syntax: glob"
  end
  existing[#existing + 1] = pattern
  local ok, err = pcall(vim.fn.writefile, existing, ignore_path)
  if not ok then
    return false, tostring(err)
  end
  bump_generation()
  return true, nil
end

-- ---------------------------------------------------------------------------
-- Commit & Amend

function M.last_commit_message(root)
  local out = hg_output(root, { "log", "-r", ".", "-T", "{desc}" })
  if not out or trim(out) == "" then
    return nil
  end
  return (out:gsub("\n+$", ""))
end

function M.amend_base(root)
  local meta, err = M.commit_metadata(root, ".")
  if not meta then
    return nil, err or "no current changeset to amend"
  end
  if meta.immutable then
    return nil, "current changeset is public and cannot be amended"
  end
  if #meta.parents == 0 then
    return "null", nil
  end
  if #meta.parents > 1 then
    return nil, "merge changeset cannot be amended"
  end
  return meta.parents[1], nil
end

-- Sorts the working changes into what `hg commit` needs to know.
local function plan_commit(root, entries)
  local plan = {
    paths = {}, -- every selected path, including rename sources
    to_add = {}, -- selected untracked files
    to_remove = {}, -- selected files missing from disk
    partial = false, -- a tracked change is left out
  }
  for _, entry in ipairs(entries) do
    if is_selected(root, entry) then
      table.insert(plan.paths, entry.path)
      -- Renames only: a copy's source may have edits of its own.
      if entry.status == "R" and entry.old_path then
        table.insert(plan.paths, entry.old_path)
      end
      if entry.untracked then
        table.insert(plan.to_add, entry.path)
      elseif entry.raw_status == "!" then
        table.insert(plan.to_remove, entry.path)
      end
    elseif not entry.untracked then
      plan.partial = true
    end
  end
  return plan
end

local function is_merging(root)
  local out, err = hg_output(root, { "log", "-r", "p2()", "-T", "{node}" })
  if not out then
    return nil, err
  end
  return trim(out) ~= "", nil
end

-- Returns why the plan cannot be committed, or nil.
local function commit_refusal(plan, merging, amend, change_count)
  if merging then
    return plan.partial and "Mercurial cannot partially commit a merge; select every changed file" or nil
  end
  if amend or #plan.paths > 0 then
    return nil
  end
  return change_count > 0 and "no files selected; select files with <Space> first" or "nothing to commit"
end

-- Tells hg about new and deleted files before committing them.
local function track_files(root, plan)
  if #plan.to_add > 0 then
    local args = vim.list_extend({ "add", "--" }, plan.to_add)
    local _, err = hg_output(root, args)
    if err then
      return err
    end
  end
  if #plan.to_remove > 0 then
    local args = vim.list_extend({ "remove", "--after", "--" }, plan.to_remove)
    local _, err = hg_output(root, args)
    if err then
      return err
    end
  end
  return nil
end

local function commit_args(plan, message, amend)
  local args = { "commit", "-m", message }
  if amend then
    table.insert(args, "--amend")
  end
  -- Name files only when leaving some out: hg rejects file names in a merge.
  if not plan.partial then
    return args
  end
  if #plan.paths == 0 then
    -- Amend with nothing selected: change the message only.
    return vim.list_extend(args, { "-X", "glob:**" })
  end
  table.insert(args, "--")
  return vim.list_extend(args, plan.paths)
end

function M.commit(root, message, opts)
  local amend = (opts or {}).amend
  message = message or ""
  if trim(message) == "" then
    return false, "commit message cannot be empty"
  end
  if M.has_unmerged(root) then
    return false, "merge conflicts must be resolved before committing"
  end

  -- A failed status must not fall through to committing everything.
  local entries, status_err = list_working_changes(root, { include_untracked = true })
  if not entries then
    return false, status_err
  end
  local merging, merge_err = is_merging(root)
  if merging == nil then
    return false, merge_err
  end

  local plan = plan_commit(root, entries)
  local refusal = commit_refusal(plan, merging, amend, #entries)
  if refusal then
    return false, refusal
  end

  local track_err = track_files(root, plan)
  if track_err then
    return false, track_err
  end
  local _, err = hg_output(root, commit_args(plan, message, amend))
  if err then
    return false, err
  end
  selected_files[root] = nil
  bump_generation()
  return true, nil
end

-- ---------------------------------------------------------------------------
-- 3-way merge conflict resolution

function M.conflict_stages(root, path)
  path = normalize_path(path)
  local listed = M.unmerged_entries(root, { path })
  if #listed == 0 then
    return nil, "no unresolved hg conflict at " .. path
  end
  local base_text = read_rev_file(root, "ancestor(p1(), p2())", path)
  local local_text = read_rev_file(root, "p1()", path)
  local remote_text = read_rev_file(root, "p2()", path)
  if base_text == nil and local_text == nil and remote_text == nil then
    return nil, "unable to read conflict revisions for " .. path
  end
  return {
    base = base_text or "",
    local_text = local_text or "",
    remote = remote_text or "",
    has_base = base_text ~= nil,
    has_local = local_text ~= nil,
    has_remote = remote_text ~= nil,
  }, nil
end

local function parent_label(root, rev, fallback)
  local out = hg_output(root, { "log", "-r", rev, "-T", "{branch} ({node|short})" })
  local t = trim(out or "")
  return t ~= "" and t or fallback
end

function M.merge_context(root)
  return {
    operation = "hg merge",
    current = parent_label(root, "p1()", "p1 (local)"),
    incoming = parent_label(root, "p2()", "p2 (other)"),
  }
end

function M.merge_host()
  return {
    kind = "hg",
    context = function(root)
      return M.merge_context(root)
    end,
    result_path = function(root, path)
      return abs_path(root, path)
    end,
    resolve = function(session, value)
      if value == nil then
        local _, rm_err = hg_output(session.root, { "rm", "-f", "--", normalize_path(session.path) })
        if rm_err then
          return false, rm_err
        end
      else
        local ok, write_err = git.write_worktree(session.root, session.path, value, false)
        if not ok then
          return false, write_err
        end
      end
      local _, mark_err = hg_output(session.root, { "resolve", "-m", "--", normalize_path(session.path) })
      if mark_err then
        return false, mark_err
      end
      bump_generation()
      return true, nil
    end,
    after_resolve = function(session)
      session:refresh_git_queue(session.path)
    end,
  }
end

return M
