local process = require("diffbandit.util.process")
local text = require("diffbandit.util.text")
local document = require("diffbandit.util.document")
local git_sources = require("diffbandit.git.sources")
local hex = require("diffbandit.util.hex")

local M = {}

M.CAPABILITIES = {
  kind = "git",
  label = "Git",
  hunk_stage = true,
  hunk_discard = true,
  file_stage = true,
  stashes = true,
  reflog = true,
  ops = false,
  interactive_rebase = true,
  cherry_pick = true,
  revert = true,
  reset = true,
  jj_ops = false,
  branch_delete = true,
  branch_force_delete = true,
  branch_merge = true,
  branch_rebase = true,
  branch_label = "branch",
  remotes = true,
}

-- Subcommands that never change the index, refs, or worktree. Every other
-- command bumps `generation`, which invalidates stage snapshots taken before
-- it (see take_stage_snapshot).
local READ_ONLY = {
  ["rev-parse"] = true,
  ["rev-list"] = true,
  ["symbolic-ref"] = true,
  diff = true,
  ["ls-files"] = true,
  ["ls-tree"] = true,
  show = true,
  log = true,
  ["for-each-ref"] = true,
  ["merge-base"] = true,
  ["name-rev"] = true,
  ["cat-file"] = true,
  status = true,
}
local generation = 0

local function invalidate_snapshots()
  generation = generation + 1
end

local function git_cmd(root, args)
  if not READ_ONLY[args[1]] then
    invalidate_snapshots()
  end
  local cmd = { "git" }
  if root and root ~= "" then
    cmd[#cmd + 1] = "-C"
    cmd[#cmd + 1] = root
  end
  for _, arg in ipairs(args) do
    cmd[#cmd + 1] = arg
  end
  return cmd
end

local function git_output(root, args)
  return process.run(git_cmd(root, args))
end

local function git_async(root, args, callback)
  local cmd = git_cmd(root, args)
  if process.run_async(cmd, callback) then
    return true
  end

  local output, err = process.run(cmd)
  vim.schedule(function()
    callback(err == nil, err, output or "")
  end)
  return true
end

local function git_exit_code(root, args)
  return process.run_exit_code(git_cmd(root, args))
end

local function git_lines(root, args)
  local output, err = git_output(root, args)
  if not output then
    return nil, err
  end

  return text.split_lines(output), nil
end

local empty_tree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

local function has_head(root)
  local _, err = git_output(root, { "rev-parse", "--verify", "HEAD" })
  return err == nil
end

local function split_nul(text)
  local items = {}
  if not text or text == "" then
    return items
  end
  local start = 1
  while start <= #text do
    local stop = text:find("\0", start, true)
    if not stop then
      stop = #text + 1
    end
    local item = text:sub(start, stop - 1)
    if item ~= "" then
      items[#items + 1] = item
    end
    start = stop + 1
  end
  return items
end

local function split_char(value, sep)
  local items = {}
  value = value or ""
  local start = 1
  while start <= #value do
    local stop = value:find(sep, start, true)
    if not stop then
      items[#items + 1] = value:sub(start)
      break
    end
    items[#items + 1] = value:sub(start, stop - 1)
    start = stop + #sep
  end
  return items
end

local function normalize_path(path)
  if not path or path == "" then
    return nil
  end
  return path:gsub("\\", "/")
end

local function realpath(path)
  if not path or path == "" then
    return nil
  end
  local uv = vim.uv or vim.loop
  return uv.fs_realpath(path) or vim.fn.fnamemodify(path, ":p")
end

local is_absolute = document.is_absolute_path

local fugitive = require("diffbandit.git.fugitive")

local function work_tree_of_git_dir(git_dir)
  local parent = git_dir:match("^(.*)/%.git/?$")
  if parent then
    return parent
  end
  -- A linked worktree's git dir names its work tree's .git file.
  local fd = io.open(git_dir .. "/gitdir", "r")
  if fd then
    local dot_git = fd:read("*l")
    fd:close()
    if dot_git and dot_git ~= "" then
      return (dot_git:gsub("/%.git/?$", ""))
    end
  end
  -- Submodules and core.worktree: only git knows.
  local output = vim.fn.systemlist({ "git", "--git-dir=" .. git_dir, "rev-parse", "--show-toplevel" })
  if vim.v.shell_error == 0 and output[1] and output[1] ~= "" then
    return output[1]
  end
  return nil
end

-- A buffer name that is a URL rather than a file. Returns nil for a plain path;
-- otherwise { file, work_tree }, either of which may be nil. vim-fugitive names
-- its buffers fugitive://<git dir>//<stage or commit>[/<path>], and its status
-- buffer has no path. Other schemes (term://, oil://) say nothing about git.
local function buffer_url(name)
  if not name or not name:match("^%a[%w+.-]*://") then
    return nil
  end
  local parsed = fugitive.parse_url(name)
  if not parsed then
    return {}
  end
  local work_tree = work_tree_of_git_dir(parsed.git_dir)
  return {
    work_tree = work_tree,
    file = work_tree and parsed.path and (work_tree .. "/" .. parsed.path) or nil,
  }
end

local function path_dir(path)
  if not path or path == "" then
    local uv = vim.uv or vim.loop
    return uv.cwd()
  end
  local expanded = vim.fn.fnamemodify(path, ":p")
  if vim.fn.isdirectory(expanded) == 1 then
    return expanded
  end
  return vim.fn.fnamemodify(expanded, ":h")
end

-- The work tree containing dir, found the way git discovers it: the nearest
-- ancestor holding a .git directory (with a HEAD) or a .git file (linked
-- worktrees, submodules). Nil when the environment redirects discovery or
-- nothing is found, so find_root asks git.
local function discover_root(dir)
  for _, var in ipairs({ "GIT_DIR", "GIT_WORK_TREE", "GIT_CEILING_DIRECTORIES" }) do
    if (vim.env[var] or "") ~= "" then
      return nil
    end
  end
  local uv = vim.uv or vim.loop
  local current = dir:gsub("/+$", "")
  while current ~= "" do
    local stat = uv.fs_stat(current .. "/.git")
    if stat then
      if stat.type == "file" or (stat.type == "directory" and uv.fs_stat(current .. "/.git/HEAD")) then
        return uv.fs_realpath(current)
      end
      return nil
    end
    current = current:match("^(.*)/[^/]*$") or ""
  end
  return nil
end

-- A process spawn is most of the cost of opening a view, so the root comes
-- from the filesystem when it can; git answers the unusual cases.
function M.find_root(start)
  local url = buffer_url(start)
  if url then
    start = url.work_tree
  end
  local dir = path_dir(start)
  local discovered = discover_root(dir)
  if discovered then
    return discovered, nil
  end
  local lines, err = git_lines(dir, { "rev-parse", "--show-toplevel" })
  if not lines or not lines[1] or lines[1] == "" then
    return nil, err ~= "" and err or "not inside a git repository"
  end
  return vim.fn.fnamemodify(lines[1], ":p"):gsub("/$", ""), nil
end

local function current_buffer_path()
  local name = vim.api.nvim_buf_get_name(0)
  if name == "" then
    return nil
  end
  local url = buffer_url(name)
  if url then
    if url.file or not url.work_tree then
      return url.file
    end
    -- fugitive's status buffer: the file under the cursor.
    local target = fugitive.status_target()
    return target and target.path and (url.work_tree .. "/" .. target.path) or nil
  end
  return name
end

function M.current_file()
  return current_buffer_path()
end

-- Where to look for the repository: the current file, or the work tree of a
-- buffer that belongs to one without being a file (fugitive's status).
local function current_buffer_start()
  local url = buffer_url(vim.api.nvim_buf_get_name(0))
  if url then
    return url.work_tree
  end
  return current_buffer_path()
end

local function relpath(root, path)
  if not path or path == "" then
    return nil
  end
  local url = buffer_url(path)
  if url then
    path = url.file
    if not path then
      return nil
    end
  end
  local abs = realpath(path) or vim.fn.fnamemodify(path, ":p")
  local root_abs = realpath(root) or vim.fn.fnamemodify(root, ":p")
  root_abs = root_abs:gsub("/$", "")
  if abs == root_abs then
    return ""
  end
  local prefix = root_abs .. "/"
  if abs:sub(1, #prefix) == prefix then
    return normalize_path(abs:sub(#prefix + 1))
  end
  return normalize_path(path)
end

function M.relpath(root, path)
  return relpath(root, path)
end

local function append_pathspecs(args, pathspecs)
  args[#args + 1] = "--"
  for _, pathspec in ipairs(pathspecs or {}) do
    args[#args + 1] = pathspec
  end
end

local function diff_args(opts)
  local mode = opts.mode or "unstaged"
  -- --raw costs the same as --name-status and also carries both sides'
  -- modes, which saves classify_entry three git calls per file.
  local args = { "diff", "--raw", "-z", "--no-ext-diff" }
  if opts.find_renames ~= false then
    args[#args + 1] = "-M"
  end
  if opts.find_copies == true then
    args[#args + 1] = "-C"
    args[#args + 1] = "--find-copies-harder"
  end

  if mode == "staged" then
    args[#args + 1] = "--cached"
  elseif mode == "all" then
    args[#args + 1] = opts.base or "HEAD"
  elseif mode == "rev" then
    args[#args + 1] = opts.base
    args[#args + 1] = opts.target
  elseif mode ~= "unstaged" then
    return nil, string.format("unsupported git diff mode: %s", tostring(mode))
  end

  append_pathspecs(args, opts.pathspecs)
  return args, nil
end

-- `git diff --raw -z`: ":<src mode> <dst mode> <src oid> <dst oid> <status>"
-- then one path, or two (old, new) for renames and copies. A 000000 mode is
-- a side the diff cannot see (absent, or not hashed yet); those entries keep
-- the lazy per-file mode lookup.
local function parse_raw(output)
  local tokens = split_nul(output)
  local entries = {}
  local i = 1
  while i <= #tokens do
    local src_mode, dst_mode, status = tokens[i]:match("^:(%d+) (%d+) %x+ %x+ (%u%d*)$")
    if not status then
      i = i + 1
    else
      local code = status:sub(1, 1)
      local entry
      if code == "R" or code == "C" then
        local old_path, new_path = tokens[i + 1], tokens[i + 2]
        if old_path and new_path then
          entry = { status = code, raw_status = status, path = normalize_path(new_path), old_path = normalize_path(old_path) }
        end
        i = i + 3
      else
        local path = tokens[i + 1]
        if path then
          entry = { status = code, raw_status = status, path = normalize_path(path) }
        end
        i = i + 2
      end
      if entry then
        if src_mode ~= "000000" and dst_mode ~= "000000" then
          entry.modes = { left = src_mode, right = dst_mode }
          entry.raw_modes = true
        end
        entries[#entries + 1] = entry
      end
    end
  end
  return entries
end

local function untracked_args(pathspecs)
  local args = { "ls-files", "--others", "--exclude-standard", "-z" }
  append_pathspecs(args, pathspecs)
  return args
end

local function parse_untracked(output)
  local entries = {}
  for _, path in ipairs(split_nul(output)) do
    entries[#entries + 1] = {
      status = "A",
      raw_status = "??",
      path = normalize_path(path),
      untracked = true,
    }
  end
  return entries
end

local function list_untracked(root, pathspecs)
  local output, err = git_output(root, untracked_args(pathspecs))
  if not output then
    return nil, err
  end
  return parse_untracked(output), nil
end

local function unmerged_args(pathspecs)
  local args = { "ls-files", "-u", "-z" }
  append_pathspecs(args, pathspecs)
  return args
end

local function parse_unmerged(output)
  local seen = {}
  local entries = {}
  for _, token in ipairs(split_nul(output)) do
    local path = token:match("\t(.+)$")
    path = normalize_path(path)
    if path and not seen[path] then
      seen[path] = true
      entries[#entries + 1] = {
        status = "U",
        raw_status = "U",
        path = path,
      }
    end
  end
  return entries
end

local function list_unmerged(root, pathspecs)
  local output, err = git_output(root, unmerged_args(pathspecs))
  if not output then
    return nil, err
  end
  return parse_unmerged(output), nil
end

local function path_set_from_nul(output)
  local set = {}
  for _, path in ipairs(split_nul(output)) do
    set[normalize_path(path)] = true
  end
  return set
end

local function stage_base_from_opts(opts)
  if type(opts) == "table" then
    return opts.stage_base
  elseif type(opts) == "string" then
    return opts
  end
  return nil
end

-- --no-renames lists both sides of a rename, which matches what per-path
-- `diff --cached -- <path>` checks report.
local function staged_set_args(stage_base)
  local args = { "diff", "--cached", "--name-only", "-z", "--no-ext-diff", "--no-renames" }
  if type(stage_base) == "string" and stage_base ~= "" then
    args[#args + 1] = stage_base
  end
  append_pathspecs(args, {})
  return args
end

local function worktree_set_args()
  return { "diff", "--name-only", "-z", "--no-ext-diff", "--" }
end

-- The git calls that list a queue's entries: the diff, untracked and unmerged
-- listings, the unborn-HEAD probe, and the stage snapshot that the panel and
-- stage markers read. They are independent and run concurrently.
local function listing_plan(root, opts)
  local probe_head = opts.mode == "all" and (opts.base == nil or opts.base == "HEAD")
  local args, arg_err = diff_args(opts)
  if not args then
    return nil, arg_err
  end
  local want_untracked = opts.include_untracked ~= false and (opts.mode == "unstaged" or opts.mode == "all")
  local pathspecs = opts.pathspecs or {}
  local want_snapshot = opts.mode ~= "rev" and opts.read_only ~= true
  -- The snapshot's untracked set is repository-wide; reuse the listing when
  -- it is too.
  local snapshot_untracked = want_snapshot and not (want_untracked and #pathspecs == 0)
  local cmds = {
    git_cmd(root, args),
    want_untracked and git_cmd(root, untracked_args(pathspecs)) or false,
    git_cmd(root, unmerged_args(pathspecs)),
    probe_head and git_cmd(root, { "rev-parse", "--verify", "HEAD" }) or false,
    want_snapshot and git_cmd(root, staged_set_args(stage_base_from_opts(opts))) or false,
    want_snapshot and git_cmd(root, worktree_set_args()) or false,
    snapshot_untracked and git_cmd(root, untracked_args({})) or false,
  }
  return {
    cmds = cmds,
    probe_head = probe_head,
    want_untracked = want_untracked,
    want_snapshot = want_snapshot,
    snapshot_untracked = snapshot_untracked,
  }
end

-- Entries and stage snapshot from the results of listing_plan's commands.
local function parse_listing(opts, plan, results, snapshot_generation)
  local want_untracked = plan.want_untracked
  local want_snapshot = plan.want_snapshot
  local snapshot_untracked = plan.snapshot_untracked
  local output, err = results[1][1], results[1][2]
  if not output then
    return nil, err
  end
  local entries = parse_raw(output)

  local untracked = {}
  if want_untracked then
    if not results[2][1] then
      return nil, results[2][2]
    end
    untracked = parse_untracked(results[2][1])
    for _, entry in ipairs(untracked) do
      entries[#entries + 1] = entry
    end
  end

  if not results[3][1] then
    return nil, results[3][2]
  end
  for _, entry in ipairs(parse_unmerged(results[3][1])) do
    entries[#entries + 1] = entry
  end

  local snapshot
  if want_snapshot and results[5][1] and results[6][1] then
    local worktree = path_set_from_nul(results[6][1])
    local untracked_ok = true
    if snapshot_untracked then
      if results[7][1] then
        untracked = parse_untracked(results[7][1])
      else
        untracked_ok = false
      end
    end
    for _, entry in ipairs(untracked) do
      worktree[entry.path] = true
    end
    if untracked_ok then
      snapshot = {
        generation = snapshot_generation,
        stage_base = stage_base_from_opts(opts),
        staged = path_set_from_nul(results[5][1]),
        worktree = worktree,
      }
    end
  end

  local by_path = {}
  local deduped = {}
  local function priority(entry)
    if entry.status == "U" then
      return 100
    elseif entry.status == "R" or entry.status == "C" then
      return 80
    elseif entry.status == "T" then
      return 70
    end
    return 10
  end
  for _, entry in ipairs(entries) do
    local key = entry.path or ""
    local existing = by_path[key]
    if not existing then
      by_path[key] = entry
      deduped[#deduped + 1] = entry
    elseif priority(entry) > priority(existing) then
      for index, candidate in ipairs(deduped) do
        if candidate == existing then
          deduped[index] = entry
          break
        end
      end
      by_path[key] = entry
    end
  end
  entries = deduped

  table.sort(entries, function(a, b)
    return (a.path or "") < (b.path or "")
  end)
  return entries, nil, snapshot
end

local function use_unborn_base(opts)
  opts.base = empty_tree
  opts.unborn_head = true
end

local function list_entries(root, opts)
  local plan, plan_err = listing_plan(root, opts)
  if not plan then
    return nil, plan_err
  end
  local snapshot_generation = generation
  local results = process.run_many(plan.cmds)
  if plan.probe_head and results[4][2] then
    -- Unborn HEAD: compare against the empty tree instead.
    use_unborn_base(opts)
    local output, err = git_output(root, (diff_args(opts)))
    results[1] = { output, err }
  end
  return parse_listing(opts, plan, results, snapshot_generation)
end

local function abs_path(root, path)
  if is_absolute(path) then
    return path
  end
  return root .. "/" .. path
end

local function find_loaded_buffer(path)
  return document.find_loaded_buffer(path)
end

local function has_modified_loaded_buffer(root, path)
  local bufnr = find_loaded_buffer(abs_path(root, path))
  return bufnr ~= nil and vim.api.nvim_get_option_value("modified", { buf = bufnr }) == true
end

local function entry_uses_modified_buffer(root, entry)
  if not root or not entry then
    return false
  end
  return (entry.path and has_modified_loaded_buffer(root, entry.path))
    or (entry.old_path and has_modified_loaded_buffer(root, entry.old_path))
    or false
end

local function read_worktree_raw(root, path, read_opts)
  local full_path = abs_path(root, path)
  local uv = vim.uv or vim.loop
  local stat = uv.fs_stat(full_path)
  if not stat then
    return nil, string.format("unable to read worktree file: %s", full_path)
  end
  local fd, open_err = uv.fs_open(full_path, "r", 438)
  if not fd then
    return nil, tostring(open_err or ("unable to open worktree file: " .. full_path))
  end
  local limit = read_opts and read_opts.binary_limit or nil
  if limit and stat.size > limit then
    local head, head_err = uv.fs_read(fd, limit, 0)
    if head == nil then
      uv.fs_close(fd)
      return nil, tostring(head_err or ("unable to read worktree file: " .. full_path))
    end
    if hex.is_binary(head) then
      uv.fs_close(fd)
      return head, nil, stat.size
    end
    local tail, tail_err = uv.fs_read(fd, stat.size - limit, limit)
    uv.fs_close(fd)
    if tail == nil then
      return nil, tostring(tail_err or ("unable to read worktree file: " .. full_path))
    end
    return head .. tail, nil, stat.size
  end
  local data, read_err = uv.fs_read(fd, stat.size, 0)
  uv.fs_close(fd)
  if data == nil then
    return nil, tostring(read_err or ("unable to read worktree file: " .. full_path))
  end
  return data, nil, stat.size
end

-- The worktree file as stored, or the text a modified loaded buffer would
-- write (its lines in the buffer's 'fileformat' and 'endofline').
local function read_worktree(root, path, use_buffer)
  local full_path = abs_path(root, path)
  if use_buffer ~= false then
    local bufnr = find_loaded_buffer(full_path)
    if bufnr and vim.api.nvim_get_option_value("modified", { buf = bufnr }) then
      local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      if #lines == 1 and lines[1] == "" then
        lines = {}
      end
      return text.encode(lines, text.buffer_format(bufnr, lines)), nil, "buffer"
    end
  end

  local data, err = read_worktree_raw(root, path)
  if not data then
    return nil, err
  end
  return data, nil, "working tree"
end

-- Blobs already read for the file being loaded (see sources_for_entry).
local blob_memo

-- Start a bounded `git cat-file --batch` reader: reads the exact blob size
-- from the header and stops early once `binary_limit` bytes have arrived for
-- a binary blob, avoiding buffering multi-megabyte binaries into Neovim.
local function start_bounded_blob(root, spec, binary_limit)
  local state = {
    header_buf = "",
    total_size = nil,
    non_blob = false,
    chunks = {},
    body_len = 0,
    binary_checked = false,
    early_binary = false,
  }
  local ok, handle = pcall(vim.system, git_cmd(root, { "cat-file", "--batch" }), {
    text = false,
    stdin = spec .. "\n",
    stdout = function(err, data)
      if err or not data or state.early_binary or state.non_blob then
        return
      end
      if state.total_size == nil then
        state.header_buf = state.header_buf .. data
        local nl = state.header_buf:find("\n", 1, true)
        if not nl then
          return
        end
        local header = state.header_buf:sub(1, nl - 1)
        local rest = state.header_buf:sub(nl + 1)
        state.header_buf = ""
        local oid, kind, sz = header:match("^(%x+) (%S+) (%d+)$")
        if not oid then
          state.total_size = -1
          return
        end
        if kind ~= "blob" then
          state.non_blob = true
          state.total_size = -1
          return
        end
        state.total_size = tonumber(sz)
        data = rest
      end
      if data == "" then
        return
      end
      state.chunks[#state.chunks + 1] = data
      state.body_len = state.body_len + #data
      if not state.binary_checked and state.total_size > binary_limit and state.body_len >= binary_limit then
        state.binary_checked = true
        local prefix = table.concat(state.chunks):sub(1, binary_limit)
        if hex.is_binary(prefix) then
          state.early_binary = true
          state.chunks = { prefix }
          state.body_len = #prefix
          if state.handle then
            pcall(function()
              state.handle:kill("sigterm")
            end)
          end
        end
      end
    end,
  })
  if not ok then
    return { spawn_error = tostring(handle) }
  end
  state.handle = handle
  return state
end

local function finish_bounded_blob(root, spec, state)
  if state.spawn_error then
    return nil, state.spawn_error, nil
  end
  local res = state.handle:wait()
  if state.early_binary then
    return state.chunks[1], nil, state.total_size
  end
  if state.non_blob then
    local output, err = git_output(root, { "show", "--no-ext-diff", spec })
    return output, err, output and #output or nil
  end
  if res.code ~= 0 or not state.total_size or state.total_size < 0 then
    local msg = vim.trim(res.stderr or "")
    if msg == "" then
      msg = "unable to read git blob: " .. tostring(spec)
    end
    return nil, msg, nil
  end
  local full = table.concat(state.chunks)
  if #full < state.total_size then
    return nil, "truncated git blob: " .. tostring(spec), nil
  end
  if #full > state.total_size then
    full = full:sub(1, state.total_size)
  end
  return full, nil, state.total_size
end

local LFS_VERSION_PREFIX = "version https://git-lfs.github.com/spec/v1"

-- Parse a Git LFS pointer blob (spec v1, <= 1024 bytes).
-- Returns { size = <number> } if `data` is a valid LFS pointer, or nil.
local function parse_lfs_pointer(data)
  if type(data) ~= "string" or #data == 0 or #data > 1024 then
    return nil
  end
  if data:sub(1, #LFS_VERSION_PREFIX) ~= LFS_VERSION_PREFIX then
    return nil
  end
  local next_byte = data:byte(#LFS_VERSION_PREFIX + 1)
  if next_byte ~= 10 and next_byte ~= 13 then
    return nil
  end
  local padded = data .. "\n"
  if not padded:match("\noid [^\r\n:]+:[^\r\n]+\r?\n") then
    return nil
  end
  local size_str = padded:match("\nsize (%d+)\r?\n")
  if not size_str then
    return nil
  end
  return { size = tonumber(size_str) }
end

-- Extract the repo-relative path from a `<rev>:<path>` (or `:[0-3]:<path>`) spec.
local function spec_path(spec)
  if type(spec) ~= "string" then
    return nil
  end
  local stage_path = spec:match("^:[0-3]:(.+)$")
  if stage_path then
    return stage_path
  end
  return spec:match("^[^:]*:(.+)$")
end

-- Start a bounded `git cat-file --filters -- <spec>` reader for smudging
-- Git LFS pointers without buffering multi-megabyte binaries into Neovim.
local function start_bounded_filtered_blob(root, spec, binary_limit, expected_size)
  local state = {
    chunks = {},
    body_len = 0,
    binary_checked = false,
    early_binary = false,
  }
  local ok, handle = pcall(vim.system, git_cmd(root, { "cat-file", "--filters", "--", spec }), {
    text = false,
    stdout = function(err, data)
      if err or not data or data == "" or state.early_binary then
        return
      end
      state.chunks[#state.chunks + 1] = data
      state.body_len = state.body_len + #data
      if
        not state.binary_checked
        and (
          state.body_len > binary_limit
          or (state.body_len >= binary_limit and expected_size and expected_size > binary_limit)
        )
      then
        state.binary_checked = true
        local prefix = table.concat(state.chunks):sub(1, binary_limit)
        if hex.is_binary(prefix) then
          state.early_binary = true
          state.chunks = { prefix }
          state.body_len = #prefix
          if state.handle then
            pcall(function()
              state.handle:kill("sigterm")
            end)
          end
        end
      end
    end,
  })
  if not ok then
    return { spawn_error = tostring(handle) }
  end
  state.handle = handle
  return state
end

local function finish_bounded_filtered_blob(state, fallback_data, fallback_total, expected_size)
  if state.spawn_error then
    return fallback_data, fallback_total
  end
  local res = state.handle:wait()
  if state.early_binary then
    local prefix = state.chunks[1]
    local total = (expected_size and expected_size >= #prefix) and expected_size or #prefix
    return prefix, total
  end
  if res.code ~= 0 then
    return fallback_data, fallback_total
  end
  local smudged = table.concat(state.chunks)
  if #smudged == 0 and expected_size ~= 0 then
    return fallback_data, fallback_total
  end
  return smudged, #smudged
end

-- If `data` is a Git LFS pointer and `spec` carries a path (`<rev>:<path>`),
-- re-read it through `git cat-file --filters` so Git applies the configured
-- smudge filter. Falls back to `data` if smudging fails or is unavailable.
local function maybe_smudge_lfs(root, spec, data, total_size, binary_limit)
  local pointer = parse_lfs_pointer(data)
  if not pointer or not spec_path(spec) then
    return data, total_size
  end
  if binary_limit and vim.system then
    local state = start_bounded_filtered_blob(root, spec, binary_limit, pointer.size)
    return finish_bounded_filtered_blob(state, data, total_size, pointer.size)
  end
  local smudged, err = git_output(root, { "cat-file", "--filters", "--", spec })
  if not err and smudged and (#smudged > 0 or pointer.size == 0) then
    return smudged, #smudged
  end
  return data, total_size
end

local function smudge_lfs_results(root, specs, results, binary_limit)
  local jobs = {}
  local key_to_job = {}
  for index, spec in ipairs(specs) do
    local res = results[index]
    local data = res and res[1]
    local pointer = parse_lfs_pointer(data)
    local path = pointer and spec_path(spec) or nil
    if pointer and path then
      local key = path .. "\0" .. data
      local job = key_to_job[key]
      if not job then
        job = {
          spec = spec,
          pointer = pointer,
          data = data,
          total_size = res[3],
          indices = { index },
        }
        key_to_job[key] = job
        jobs[#jobs + 1] = job
      else
        job.indices[#job.indices + 1] = index
      end
    end
  end
  if #jobs == 0 then
    return
  end

  if binary_limit and vim.system then
    for _, job in ipairs(jobs) do
      job.state = start_bounded_filtered_blob(root, job.spec, binary_limit, job.pointer.size)
    end
    for _, job in ipairs(jobs) do
      local smudged, total_size = finish_bounded_filtered_blob(
        job.state,
        job.data,
        job.total_size,
        job.pointer.size
      )
      for _, idx in ipairs(job.indices) do
        results[idx][1] = smudged
        results[idx][3] = total_size
      end
    end
    return
  end

  local cmds = {}
  for i, job in ipairs(jobs) do
    cmds[i] = git_cmd(root, { "cat-file", "--filters", "--", job.spec })
  end
  local out = process.run_many(cmds)
  for i, job in ipairs(jobs) do
    local r = out[i]
    local smudged = r and r[1]
    local err = r and r[2]
    if not err and smudged and (#smudged > 0 or job.pointer.size == 0) then
      for _, idx in ipairs(job.indices) do
        results[idx][1] = smudged
        if results[idx][3] ~= nil then
          results[idx][3] = #smudged
        end
      end
    end
  end
end

local function read_blob(root, spec, read_opts)
  local hit = blob_memo and blob_memo.root == root and blob_memo.blobs[spec]
  if hit then
    return hit[1], hit[2], hit[3]
  end
  local binary_limit = read_opts and read_opts.binary_limit or nil
  if binary_limit and vim.system and type(spec) == "string" and not spec:find("\n", 1, true) then
    local data, err, total_size = finish_bounded_blob(root, spec, start_bounded_blob(root, spec, binary_limit))
    if data then
      data, total_size = maybe_smudge_lfs(root, spec, data, total_size, binary_limit)
    end
    return data, err, total_size
  end
  local output, err = git_output(root, { "show", "--no-ext-diff", spec })
  if not output then
    return nil, err
  end
  output = maybe_smudge_lfs(root, spec, output)
  return output, nil
end

local function git_summary(root, opts, path)
  local args = { "diff", "--summary", "--no-ext-diff" }
  local mode = opts.mode or "unstaged"
  if mode == "staged" then
    args[#args + 1] = "--cached"
  elseif mode == "all" then
    args[#args + 1] = opts.base or "HEAD"
  elseif mode == "rev" then
    args[#args + 1] = opts.base
    args[#args + 1] = opts.target
  elseif mode ~= "unstaged" then
    return nil
  end
  append_pathspecs(args, { path })
  local output = git_output(root, args)
  output = output and vim.trim(output) or ""
  return output ~= "" and output or nil
end

local function tree_mode(root, ref, path)
  if not ref or ref == "" or not path or path == "" then
    return nil
  end
  local output = git_output(root, { "ls-tree", ref, "--", path })
  if not output or output == "" then
    return nil
  end
  return output:match("^(%d+)")
end

local function index_entry(root, path)
  local output = git_output(root, { "ls-files", "-s", "--", path })
  if not output or output == "" then
    return nil
  end
  local mode, oid = output:match("^(%d+)%s+(%x+)")
  return mode and { mode = mode, oid = oid } or nil
end

local function worktree_mode(root, path)
  local uv = vim.uv or vim.loop
  local stat = uv.fs_lstat(abs_path(root, path))
  if not stat then
    return nil
  end
  if stat.type == "link" then
    return "120000"
  end
  if stat.type == "directory" then
    return "040000"
  end
  if stat.mode and (stat.mode % 128) >= 64 then
    return "100755"
  end
  return "100644"
end

local function read_worktree_symlink(root, path)
  local uv = vim.uv or vim.loop
  return uv.fs_readlink(abs_path(root, path))
end

local function entry_modes(queue, entry)
  if entry.modes then
    return entry.modes
  end
  local root = queue.root
  local opts = queue.opts or {}
  local mode = opts.mode or "unstaged"
  local left_path = entry.old_path or entry.path
  local right_path = entry.path
  local modes = {}
  if entry.untracked then
    -- Not in the index or any tree: only the worktree side has a mode.
    modes.right = worktree_mode(root, right_path)
  elseif mode == "unstaged" then
    local index = index_entry(root, left_path)
    modes.left = index and index.mode or nil
    modes.right = worktree_mode(root, right_path) or modes.left
  elseif mode == "staged" then
    modes.left = tree_mode(root, opts.base or "HEAD", left_path)
    local index = index_entry(root, right_path)
    modes.right = index and index.mode or nil
  elseif mode == "all" then
    modes.left = tree_mode(root, opts.base or "HEAD", left_path)
    local index = index_entry(root, right_path)
    modes.right = worktree_mode(root, right_path) or (index and index.mode or nil)
  elseif mode == "rev" then
    modes.left = tree_mode(root, opts.base, left_path)
    modes.right = tree_mode(root, opts.target, right_path)
  end
  entry.modes = modes
  return modes
end

local function numstat(root, opts, path)
  local args = { "diff", "--numstat", "--no-ext-diff" }
  local mode = opts.mode or "unstaged"
  if mode == "staged" then
    args[#args + 1] = "--cached"
  elseif mode == "all" then
    args[#args + 1] = opts.base or "HEAD"
  elseif mode == "rev" then
    args[#args + 1] = opts.base
    args[#args + 1] = opts.target
  elseif mode ~= "unstaged" then
    return nil
  end
  append_pathspecs(args, { path })
  local output = git_output(root, args)
  output = output and vim.trim(output) or ""
  return output ~= "" and output or nil
end

-- The diff-source factory lives in git_sources.lua; hand it the low-level
-- readers it needs so the two modules stay cycle-free.
local sources = git_sources.new({
  git_summary = git_summary,
  numstat = numstat,
  entry_modes = entry_modes,
  abs_path = abs_path,
  read_blob = read_blob,
  read_worktree = read_worktree,
  read_worktree_raw = read_worktree_raw,
  read_worktree_symlink = read_worktree_symlink,
  find_loaded_buffer = find_loaded_buffer,
  has_modified_loaded_buffer = has_modified_loaded_buffer,
})
local source_from_kind = sources.source_from_kind

local function normalize_opts(opts, config)
  opts = vim.tbl_extend("force", {}, config or {}, opts or {})
  opts.mode = opts.mode or opts.default_mode or "unstaged"
  opts.scope = opts.scope or opts.default_scope or "repo"
  if opts.mode == "cached" then
    opts.mode = "staged"
  end
  if opts.mode == "rev" and (not opts.base or not opts.target) then
    return nil, "revision mode requires both base and target revisions"
  end
  if opts.mode == "all" then
    opts.base = opts.base or "HEAD"
  end
  opts.pathspecs = opts.pathspecs or {}
  return opts, nil
end

local function new_queue(root, normalized, entries, snapshot)
  if #entries == 0 and normalized.scope == "current" and normalized.use_buffer ~= false then
    local current_path = normalized.pathspecs and normalized.pathspecs[1]
    if current_path and has_modified_loaded_buffer(root, current_path) then
      entries[#entries + 1] = {
        status = "M",
        raw_status = "buffer",
        path = normalize_path(current_path),
        buffer_only = true,
      }
    end
  end
  if #entries == 0 then
    return nil, "no git changes"
  end

  local queue = {
    kind = "git",
    vcs = "git",
    root = root,
    opts = normalized,
    entries = entries,
    index = 1,
    source_cache = {},
  }
  if snapshot then
    queue.stage_snapshot = snapshot
    -- Valid for the synchronous build that follows (first file, panel
    -- marks). By the next event-loop turn the user may have saved a file or
    -- staged from a shell, so later reads go back to git.
    vim.schedule(function()
      if queue.stage_snapshot == snapshot then
        queue.stage_snapshot = nil
      end
    end)
  end

  function queue.load(index)
    local entry = queue.entries[index]
    local cacheable = normalized.use_buffer == false or not entry_uses_modified_buffer(root, entry)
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

function M.queue(opts, config)
  local normalized, normalize_err = normalize_opts(opts, config)
  if not normalized then
    return nil, normalize_err
  end

  local uv = vim.uv or vim.loop
  local start = normalized.root
    or normalized.path
    or (normalized.scope == "current" and normalized.pathspecs and normalized.pathspecs[1])
    or current_buffer_start()
    or uv.cwd()
  local root, root_err = M.find_root(start)
  if not root then
    return nil, root_err
  end
  normalized.root = root

  if normalized.scope == "current" then
    local target = normalized.path or (normalized.pathspecs and normalized.pathspecs[1]) or current_buffer_path()
    if not target then
      return nil, "no current file for git diff"
    end
    normalized.pathspecs = { relpath(root, target) }
  end
  if normalized.mode == "rev" and normalized.merge_base then
    local merge_base, merge_base_err = M.merge_base(root, normalized.base, normalized.target)
    if not merge_base then
      return nil, merge_base_err or "no merge base"
    end
    normalized.base = merge_base
    normalized.merge_base = nil
  end
  local entries, entries_err, snapshot = list_entries(root, normalized)
  if not entries then
    return nil, entries_err
  end
  return new_queue(root, normalized, entries, snapshot)
end

-- Git directories whose files change on a stage, commit, or checkout.
-- Linked worktrees keep HEAD and index apart from the shared refs.
local function live_dirs(root)
  local out = git_output(root, { "rev-parse", "--absolute-git-dir", "--git-common-dir" })
  local lines = text.split_lines(out or "")
  local git_dir, common = lines[1], lines[2]
  if not git_dir or git_dir == "" then
    return nil
  end
  common = common and realpath(abs_path(root, common)) or git_dir
  return git_dir, common
end

-- What live reload watches besides the worktree: { path, prefix, recursive }
-- each. `prefix` puts the names of events in the layout of a repository root.
function M.live_watch_paths(root)
  local git_dir, common = live_dirs(root)
  if not git_dir then
    return {}
  end
  local paths = {
    { path = git_dir, prefix = ".git/" },
    { path = common .. "/refs/heads", prefix = ".git/refs/heads/", recursive = true },
  }
  if common ~= git_dir then
    paths[#paths + 1] = { path = common, prefix = ".git/" }
  end
  return paths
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

local function git_dir_event(name)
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

-- Whether a file event for `name`, relative to the repository root, may have
-- changed the review. Runs in libuv's callback context: string checks only.
function M.live_event(name)
  local git_name = name:match("^%.git/(.*)")
  if git_name then
    return git_dir_event(git_name)
  end
  -- The directories themselves are reported along with what is in them.
  local top = name:match("^[^/]*")
  return top ~= ".git" and top ~= ".jj" and top ~= ".hg"
end

-- Files that exist while a merge, rebase, cherry-pick or revert is under way.
local OPERATION_FILES = {
  "MERGE_HEAD",
  "CHERRY_PICK_HEAD",
  "REVERT_HEAD",
  "REBASE_HEAD",
  "rebase-merge/head-name",
  "rebase-apply/head-name",
}
-- The step a rebase is at.
local REBASE_STEP_FILES = { "rebase-merge/msgnum", "rebase-apply/next" }

-- List the queue's entries in the background, without taking index.lock.
-- callback(scan, err): scan.fingerprint changes when the listing, HEAD, the
-- index, an operation in progress, or a listed file does. scan.operation is ""
-- when no merge, rebase or the like is under way. scan.build() makes the queue
-- from the same output without running git again, and is called at most once.
-- hint: previous          the last scan; its paths are reused when the output
--                         is the same, which skips parsing
--       watch_paths       what live_watch_paths() returned
--       entries           the entries on screen (used by jj and hg)
--       unlisted_changed  a file outside them changed (used by jj)
function M.scan_async(root, opts, hint, callback)
  opts = vim.tbl_extend("force", {}, opts or {})
  if opts.unborn_head then
    -- The first commit may have been made since.
    opts.base = "HEAD"
    opts.unborn_head = nil
  end
  local previous = hint.previous
  local git_dir = hint.watch_paths[1] and hint.watch_paths[1].path or live_dirs(root)
  if not git_dir then
    callback(nil, "not a git repository")
    return
  end
  local operation_paths = {}
  for _, names in ipairs({ OPERATION_FILES, REBASE_STEP_FILES }) do
    for _, name in ipairs(names) do
      operation_paths[#operation_paths + 1] = git_dir .. "/" .. name
    end
  end
  local start_generation = generation

  local function run()
    local plan, plan_err = listing_plan(root, opts)
    if not plan then
      callback(nil, plan_err)
      return
    end
    local cmds = plan.cmds
    cmds[8] = git_cmd(root, { "rev-parse", "--verify", "HEAD" })
    for index = 1, 8 do
      if cmds[index] then
        table.insert(cmds[index], 2, "--no-optional-locks")
      end
    end
    process.run_many_async(cmds, function(results)
      if plan.probe_head and results[4][2] then
        use_unborn_base(opts)
        run()
        return
      end
      for index = 1, 7 do
        if cmds[index] and not results[index][1] then
          callback(nil, results[index][2])
          return
        end
      end
      local raw = {}
      for index = 1, 8 do
        raw[index] = results[index][1] or ""
      end
      raw = table.concat(raw, "\1")
      local paths, parsed
      if previous and previous.raw == raw then
        paths = previous.paths
      else
        paths = { git_dir .. "/index" }
        parsed = vim.F.pack_len(parse_listing(opts, plan, results, start_generation))
        for _, entry in ipairs(parsed[1] or {}) do
          paths[#paths + 1] = root .. "/" .. entry.path
        end
      end
      local all_paths = vim.list_extend(vim.list_slice(operation_paths), paths)
      process.stat_many_async(all_paths, function(stats, keys)
        local operation = table.concat(keys, " ", 1, #operation_paths)
        callback({
          raw = raw,
          operation = operation:find("[^- ]") and operation or "",
          paths = paths,
          fingerprint = { raw, stats },
          build = function()
            local entries, err, snapshot
            if parsed then
              entries, err, snapshot = vim.F.unpack_len(parsed)
            else
              entries, err, snapshot = parse_listing(opts, plan, results, start_generation)
            end
            if not entries then
              return nil, err
            end
            return new_queue(root, opts, entries, snapshot)
          end,
        })
      end)
    end)
  end
  run()
end

-- The end of a scan whose output alone does not show edits to listed files:
-- adds their stats to the fingerprint (jj, hg).
local function finish_scan(root, entries, output, build, callback)
  local paths = {}
  for index, entry in ipairs(entries or {}) do
    paths[index] = root .. "/" .. entry.path
  end
  process.stat_many_async(paths, function(stats)
    callback({
      fingerprint = { output, table.concat(paths, "\n"), stats },
      build = build,
    })
  end)
end

-- The options a scan's build() lists with. A view of one file has to name it,
-- because the current buffer may be another one by then (jj, hg).
local function scan_queue_opts(root, opts)
  local path = opts.scope == "current" and (opts.pathspecs or {})[1]
  if not path then
    return opts
  end
  return vim.tbl_extend("force", opts, { path = abs_path(root, path) })
end

function M.root(opts)
  opts = opts or {}
  local uv = vim.uv or vim.loop
  local start = opts.root
    or opts.path
    or current_buffer_start()
    or uv.cwd()
  return M.find_root(start)
end

local function parse_upstream_track(raw)
  local trimmed = vim.trim(raw or ""):gsub("^%[", ""):gsub("%]$", "")
  if trimmed == "" then
    return "", 0, 0
  end
  if trimmed == "gone" then
    return "gone", 0, 0
  end
  local parts = {}
  local ahead, behind = 0, 0
  for _, piece in ipairs(vim.split(trimmed, ",", { plain = true, trimempty = true })) do
    local p = vim.trim(piece)
    local a = p:match("^ahead%s+(%d+)$")
    local b = p:match("^behind%s+(%d+)$")
    if a then
      ahead = tonumber(a) or 0
      parts[#parts + 1] = "↑" .. a
    elseif b then
      behind = tonumber(b) or 0
      parts[#parts + 1] = "↓" .. b
    end
  end
  return table.concat(parts, " "), ahead, behind
end

function M.list_branches(root)
  local output, err = git_output(root, {
    "for-each-ref",
    "--format=%(HEAD)%09%(refname)%09%(refname:short)%09%(objectname:short)%09%(committerdate:unix)%09%(authorname)%09%(upstream:short)%09%(upstream:track)%09%(contents:subject)",
    "refs/heads",
    "refs/remotes",
  })
  if not output then
    return nil, err
  end

  local branches = {}
  for _, line in ipairs(text.split_lines(output)) do
    local fields = split_char(line, "\t")
    local current = fields[1]
    local refname = fields[2]
    local name = fields[3]
    local oid = fields[4]
    if name and name ~= "" and not name:match("/HEAD$") then
      local upstream = fields[7] and vim.trim(fields[7]) or ""
      local track, ahead_up, behind_up = parse_upstream_track(fields[8])
      branches[#branches + 1] = {
        refname = refname,
        name = name,
        oid = oid ~= "" and oid or nil,
        short_hash = oid ~= "" and oid or nil,
        time = tonumber(fields[5]),
        author = fields[6] and vim.trim(fields[6]) or "",
        upstream = upstream ~= "" and upstream or nil,
        track = track,
        ahead_upstream = ahead_up,
        behind_upstream = behind_up,
        subject = fields[9] or "",
        current = current == "*",
        remote = refname and refname:match("^refs/remotes/") ~= nil,
      }
    end
  end
  table.sort(branches, function(a, b)
    if a.current ~= b.current then
      return a.current == true
    end
    if a.remote ~= b.remote then
      return a.remote ~= true
    end
    return (a.name or "") < (b.name or "")
  end)
  return branches, nil
end

-- Fields of one log record, in format order. %D is the ref decoration
-- ("HEAD -> main, origin/main, tag: v1"); %at the author time as a unix
-- timestamp, which the log view turns into a compact age.
local LOG_FORMAT = "%H%x1f%h%x1f%P%x1f%an%x1f%ad%x1f%at%x1f%D%x1f%s%x1e"

local function log_format_args()
  return {
    "--pretty=format:" .. LOG_FORMAT,
    "--date=short",
  }
end

local function parse_refs(decoration)
  local refs = {}
  for _, ref in ipairs(vim.split(decoration or "", ", ", { plain = true, trimempty = true })) do
    refs[#refs + 1] = vim.trim(ref)
  end
  return refs
end

local function parse_log(output)
  local commits = {}
  for _, record in ipairs(split_char(output, "\30")) do
    record = vim.trim(record)
    if record ~= "" then
      local fields = split_char(record, "\31")
      commits[#commits + 1] = {
        hash = fields[1],
        short_hash = fields[2],
        parents = fields[3] and vim.split(fields[3], " ", { plain = true, trimempty = true }) or {},
        author = fields[4],
        date = fields[5],
        time = tonumber(fields[6]),
        refs = parse_refs(fields[7]),
        subject = fields[8],
      }
    end
  end
  return commits
end

-- The revision and path arguments shared by the log and its stats pass, so
-- both walk the same commits.
local function append_log_selection(args, opts)
  if opts.all then
    args[#args + 1] = "--exclude=refs/stash"
    args[#args + 1] = "--all"
  end
  if opts.topo_order ~= false then
    args[#args + 1] = "--topo-order"
  end
  if opts.max_count then
    args[#args + 1] = "--max-count=" .. tostring(opts.max_count)
  end
  if opts.rev then
    args[#args + 1] = opts.rev
  end
  append_pathspecs(args, opts.pathspecs or {})
end

function M.log(root, opts)
  opts = opts or {}
  local args = { "log" }
  vim.list_extend(args, log_format_args())
  append_log_selection(args, opts)

  local output, err = git_output(root, args)
  if not output then
    return nil, err
  end
  return parse_log(output), nil
end

-- " 3 files changed, 12 insertions(+), 4 deletions(-)" -> { files, added, removed }
local function parse_shortstat(line)
  local files = tonumber(line:match("(%d+) files? changed"))
  if not files then
    return nil
  end
  return {
    files = files,
    added = tonumber(line:match("(%d+) insertions?%(%+%)")) or 0,
    removed = tonumber(line:match("(%d+) deletions?%(%-%)")) or 0,
  }
end

-- Size of every commit the log lists, measured the way a commit review
-- diffs it (first parent, renames found), so the counts match what opens.
-- callback(stats_by_hash | nil, err). A commit that changes nothing gets
-- { files = 0, added = 0, removed = 0 }.
function M.log_stats_async(root, opts, callback)
  opts = opts or {}
  local function run(diff_merges)
    local args = { "log", "--pretty=format:%x1e%H", "--shortstat", "-M" }
    if diff_merges then
      args[#args + 1] = "--diff-merges=first-parent"
    end
    append_log_selection(args, opts)
    git_async(root, args, function(ok, err, output)
      if not ok then
        if diff_merges then
          -- Git before 2.31 has no --diff-merges; merges then show no stat.
          run(false)
          return
        end
        callback(nil, err)
        return
      end
      local stats = {}
      for _, record in ipairs(split_char(output, "\30")) do
        local hash, rest = record:match("^%s*(%x+)(.*)$")
        if hash then
          stats[hash] = parse_shortstat(rest) or { files = 0, added = 0, removed = 0 }
        end
      end
      callback(stats, nil)
    end)
  end
  run(true)
end

-- `--numstat -z`: "<added>\t<removed>\t<path>", or for a rename
-- "<added>\t<removed>\t" followed by the old and new paths as tokens.
-- Binary files report "-" for both counts.
local function parse_numstat(tokens)
  local by_path = {}
  local i = 1
  while i <= #tokens do
    local added, removed, path = tokens[i]:match("^([%d%-]+)\t([%d%-]+)\t(.*)$")
    if not added then
      i = i + 1
    else
      if path == "" then
        path = tokens[i + 2]
        i = i + 3
      else
        i = i + 1
      end
      if path then
        by_path[normalize_path(path)] = {
          added = tonumber(added),
          removed = tonumber(removed),
          binary = added == "-",
        }
      end
    end
  end
  return by_path
end

local DETAILS_FORMAT = table.concat({ "%H", "%an", "%ae", "%ad", "%cn", "%ce", "%cd", "%D", "%P", "%B" }, "%x1f")

-- Everything the log's detail pane shows for one commit: full message,
-- author and committer, refs, and the files a review of it would open
-- (diffed against the first parent, like commit_queue, and limited to the
-- log's pathspecs, as its review is) with line counts.
-- callback(details | nil, err)
function M.commit_details_async(root, hash, pathspecs, callback)
  local show_args = { "show", "-s", "--date=format:%Y-%m-%d %H:%M", "--pretty=format:" .. DETAILS_FORMAT, hash }
  git_async(root, show_args, function(ok, err, output)
    if not ok then
      callback(nil, err)
      return
    end
    local fields = split_char(output, "\31")
    local details = {
      hash = fields[1],
      author = fields[2],
      author_email = fields[3],
      author_date = fields[4],
      committer = fields[5],
      committer_email = fields[6],
      committer_date = fields[7],
      refs = parse_refs(fields[8]),
      parents = vim.split(fields[9] or "", " ", { plain = true, trimempty = true }),
      message = vim.split((fields[10] or ""):gsub("%s+$", ""), "\n", { plain = true }),
    }
    -- The diff needs the parent, so it runs once the metadata is in.
    local base = details.parents[1] or empty_tree
    local diff_args_list = { "diff", "--raw", "--numstat", "-z", "--no-ext-diff", "-M", base, hash }
    append_pathspecs(diff_args_list, pathspecs)
    git_async(root, diff_args_list, function(diff_ok, diff_err, diff_output)
      if not diff_ok then
        callback(nil, diff_err)
        return
      end
      local counts = parse_numstat(split_nul(diff_output))
      local files = parse_raw(diff_output)
      for _, file in ipairs(files) do
        local count = counts[file.path]
        if count then
          file.added, file.removed, file.binary = count.added, count.removed, count.binary
        end
      end
      table.sort(files, function(a, b)
        return (a.path or "") < (b.path or "")
      end)
      details.files = files
      callback(details, nil)
    end)
  end)
end

function M.commit_metadata(root, rev)
  local args = { "log" }
  vim.list_extend(args, log_format_args())
  args[#args + 1] = "-1"
  if rev and rev ~= "" then
    args[#args + 1] = rev
  end
  local output, err = git_output(root, args)
  if not output then
    return nil, err
  end
  return parse_log(output)[1], nil
end

local function review_queue_opts(opts, review)
  local next_opts = vim.tbl_extend("force", {}, opts or {})
  next_opts.mode = "rev"
  next_opts.read_only = true
  next_opts.include_untracked = false
  next_opts.review = review
  return next_opts
end

-- A queue's options with a comparison from fugitive.entry_target applied, or nil
-- when DiffBandit has no way to show it: staged mode only compares against HEAD.
function M.with_comparison(root, opts, comparison)
  if comparison.mode == "staged" then
    local head = git_output(root, { "rev-parse", "HEAD" })
    if not head or vim.trim(head) ~= comparison.base then
      return nil
    end
  end
  local next_opts = vim.tbl_extend("force", {}, opts or {})
  next_opts.mode = comparison.mode
  next_opts.base = comparison.mode ~= "staged" and comparison.base or nil
  next_opts.target = comparison.target
  next_opts.merge_base = nil
  next_opts.review = nil
  next_opts.read_only = comparison.mode == "rev" or nil
  next_opts.include_untracked = nil
  if comparison.mode == "rev" then
    next_opts.include_untracked = false
  end
  return next_opts
end

function M.commit_queue(root, rev, opts, config)
  if not rev or rev == "" then
    return nil, "commit revision is required"
  end
  opts = opts or {}
  local meta, meta_err = M.commit_metadata(root, rev)
  if not meta then
    return nil, meta_err
  end
  local base = meta.parents and meta.parents[1]
  if not base or base == "" then
    base = empty_tree
  end
  local queue_opts = review_queue_opts(vim.tbl_extend("force", opts, {
    root = root,
    base = base,
    target = rev,
  }), {
    kind = "commit",
    title = (meta.short_hash or rev) .. " " .. (meta.subject or ""),
    commit = meta,
    base = base,
    target = rev,
  })
  return M.queue(queue_opts, config)
end

function M.merge_base(root, base, target)
  local output, err = git_output(root, { "merge-base", base, target })
  if not output then
    return nil, err
  end
  output = vim.trim(output)
  return output ~= "" and output or nil, nil
end

-- The branch a feature branch merges back into: the remote's HEAD
-- (origin/HEAD -> origin/main), else a local main or master.
function M.default_branch(root)
  local remotes = {}
  local upstream_remote = git_output(root, { "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}" })
  upstream_remote = upstream_remote and vim.trim(upstream_remote):match("^([^/]+)/")
  if upstream_remote then
    remotes[#remotes + 1] = upstream_remote
  end
  if upstream_remote ~= "origin" then
    remotes[#remotes + 1] = "origin"
  end
  for _, remote in ipairs(remotes) do
    local ref = git_output(root, { "rev-parse", "--abbrev-ref", remote .. "/HEAD" })
    ref = ref and vim.trim(ref) or ""
    if ref ~= "" and ref ~= remote .. "/HEAD" and M.is_revision(root, ref) then
      return ref, nil
    end
  end
  for _, name in ipairs({ "main", "master" }) do
    if M.is_revision(root, name) then
      return name, nil
    end
  end
  return nil, "no default branch found (no origin/HEAD, main, or master); name a base: diffbandit compare <base>"
end

-- The current branch's upstream (@{upstream}) as a short ref, or nil.
function M.upstream(root)
  local ref = git_output(root, { "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}" })
  ref = ref and vim.trim(ref) or ""
  if ref == "" then
    return nil, "the current branch has no upstream"
  end
  return ref, nil
end

-- True when rev names a commit-ish (used to tell revisions from pathspecs).
function M.is_revision(root, rev)
  if not rev or rev == "" or rev:sub(1, 1) == "-" then
    return false
  end
  return git_exit_code(root, { "rev-parse", "--verify", "--quiet", rev .. "^{commit}" }) == 0
end

function M.compare_queue(root, base, target, opts, config)
  opts = opts or {}
  base = base and base ~= "" and base or "HEAD"
  target = target and target ~= "" and target or "HEAD"
  local compare_base = base
  if opts.direct ~= true then
    local merge_base, err = M.merge_base(root, base, target)
    if not merge_base then
      return nil, err
    end
    compare_base = merge_base
  end
  local queue_opts = review_queue_opts(vim.tbl_extend("force", opts, {
    root = root,
    base = compare_base,
    target = target,
  }), {
    kind = "compare",
    title = string.format("%s..%s", base, target),
    base = compare_base,
    requested_base = base,
    target = target,
    direct = opts.direct == true,
  })
  return M.queue(queue_opts, config)
end

function M.is_worktree_dirty(root)
  local output, err = git_output(root, { "status", "--porcelain=v1", "-z" })
  if not output then
    return false, err
  end
  return output ~= "", nil
end

local has_in_progress_operation

function M.checkout_branch(root, branch, opts)
  opts = opts or {}
  if not branch or branch == "" then
    return false, "branch is required"
  end
  if has_in_progress_operation(root) then
    return false, "cannot switch branches while a Git operation is in progress"
  end
  local dirty, dirty_err = M.is_worktree_dirty(root)
  if dirty_err then
    return false, dirty_err
  end
  if dirty and opts.force ~= true then
    return false, "worktree has uncommitted changes"
  end
  local args = { "switch" }
  if opts.create == true then
    args[#args + 1] = "-c"
  elseif opts.remote == true then
    args[#args + 1] = "--track"
  end
  args[#args + 1] = branch
  local _, err = git_output(root, args)
  if err and opts.remote == true then
    -- Local tracking branch may already exist; switch to the stripped local name.
    local short_name = branch:match("^[^/]+/(.+)$")
    if short_name and M.is_revision(root, "refs/heads/" .. short_name) then
      local _, fallback_err = git_output(root, { "switch", short_name })
      return fallback_err == nil, fallback_err
    end
  end
  return err == nil, err
end

function M.create_branch(root, name, start_point)
  name = vim.trim(name or "")
  if name == "" then
    return false, "branch name is required"
  end
  if has_in_progress_operation(root) then
    return false, "cannot create branch while a Git operation is in progress"
  end
  local args = { "switch", "-c", name }
  if start_point and start_point ~= "" then
    args[#args + 1] = start_point
  end
  local _, err = git_output(root, args)
  return err == nil, err
end

function M.delete_branch(root, name, opts)
  opts = opts or {}
  name = vim.trim(name or "")
  if name == "" then
    return false, "branch name is required"
  end
  local current = M.current_branch and M.current_branch(root) or nil
  if current == name then
    return false, "cannot delete the currently checked-out branch " .. name
  end
  local flag = opts.force and "-D" or "-d"
  local _, err = git_output(root, { "branch", flag, name })
  return err == nil, err
end

function M.merge_branch(root, name)
  name = vim.trim(name or "")
  if name == "" then
    return false, "branch name is required"
  end
  local current = M.current_branch and M.current_branch(root) or nil
  if current == name then
    return false, "cannot merge " .. name .. " into itself"
  end
  local output, err = git_output(root, { "merge", name })
  if err then
    local combined = tostring(output or "") .. "\n" .. tostring(err or "")
    if combined:find("CONFLICT", 1, true) then
      return true, "merged " .. name .. " with conflicts — open files to resolve in 3-way merge", true
    end
    return false, err, false
  end
  local first_line = vim.trim(text.split_lines(output or "")[1] or "merged")
  return true, "merged " .. name .. ": " .. first_line, false
end

function M.fetch_async(root, callback)
  git_async(root, { "fetch", "--all", "--prune" }, function(ok, err, output)
    callback(ok, ok and vim.trim(output or "") or err)
  end)
end

function M.pull_async(root, callback)
  git_async(root, { "pull", "--ff-only" }, function(ok, err, output)
    callback(ok, ok and vim.trim(output or "") or err)
  end)
end

function M.push_async(root, opts, callback)
  if type(opts) == "function" then
    callback = opts
    opts = {}
  end
  opts = opts or {}
  local args = { "push" }
  if opts.set_upstream and opts.branch then
    args[#args + 1] = "-u"
    args[#args + 1] = opts.remote or "origin"
    args[#args + 1] = opts.branch
  end
  git_async(root, args, function(ok, err, output)
    callback(ok, ok and vim.trim(output or "") or err)
  end)
end

local function resolve_trunk_branch(root)
  local sym = git_output(root, { "symbolic-ref", "--short", "refs/remotes/origin/HEAD" })
  sym = sym and vim.trim(sym) or ""
  if sym ~= "" then
    local short_local = sym:match("^origin/(.+)$")
    if short_local and M.is_revision(root, short_local) then
      return short_local
    end
    if M.is_revision(root, sym) then
      return sym
    end
  end
  for _, cand in ipairs({ "main", "master", "origin/main", "origin/master" }) do
    if M.is_revision(root, cand) then
      return cand
    end
  end
  local cur = git_output(root, { "rev-parse", "--abbrev-ref", "HEAD" })
  cur = cur and vim.trim(cur) or ""
  return cur ~= "" and cur or "HEAD"
end

function M.branch_details(root, branch)
  local name = type(branch) == "table" and branch.name or tostring(branch or "")
  if name == "" then
    return nil, "branch name is required"
  end
  local is_remote = type(branch) == "table" and branch.remote == true or false
  local upstream = type(branch) == "table" and branch.upstream or nil
  local default_ref = resolve_trunk_branch(root)
  local base_ref = default_ref
  if name == default_ref then
    if upstream and M.is_revision(root, upstream) then
      base_ref = upstream
    end
  elseif is_remote then
    local stripped = name:match("^[^/]+/(.+)$")
    if stripped and stripped ~= name and M.is_revision(root, stripped) then
      base_ref = stripped
    end
  end

  local mb = M.merge_base(root, base_ref, name)
  local behind_base, ahead_base = 0, 0
  if name ~= base_ref then
    local lr = git_output(root, { "rev-list", "--left-right", "--count", base_ref .. "..." .. name })
    if lr then
      local b, a = lr:match("(%d+)%s+(%d+)")
      behind_base = tonumber(b) or 0
      ahead_base = tonumber(a) or 0
    end
  end

  local mb_short, mb_time, mb_subject = nil, nil, ""
  if mb then
    local meta = git_output(root, { "show", "-s", "--format=%h%x1f%at%x1f%s", mb })
    if meta then
      local parts = split_char(vim.trim(meta), "\31")
      mb_short = parts[1]
      mb_time = tonumber(parts[2])
      mb_subject = parts[3] or ""
    end
  end

  local is_merged = name ~= base_ref and mb ~= nil and ahead_base == 0

  -- Mini-DAG of branch + base_ref converging cleanly into their exact merge-base.
  local log_args = { "log", "--topo-order", "-n14" }
  vim.list_extend(log_args, log_format_args())
  log_args[#log_args + 1] = name
  if name ~= base_ref then
    log_args[#log_args + 1] = base_ref
    if mb and M.is_revision(root, mb .. "^1") then
      log_args[#log_args + 1] = "--not"
      log_args[#log_args + 1] = mb .. "^@"
    end
  end
  local log_out = git_output(root, log_args)
  local divergence_commits = log_out and parse_log(log_out) or {}

  local changed_files = {}
  if mb and name ~= base_ref and ahead_base > 0 then
    local diff_out = git_output(root, { "diff", "--raw", "--numstat", "-z", "--no-ext-diff", "-M", mb, name })
    if diff_out then
      local counts = parse_numstat(split_nul(diff_out))
      local files = parse_raw(diff_out)
      for _, file in ipairs(files) do
        local count = counts[file.path]
        if count then
          file.added, file.removed, file.binary = count.added, count.removed, count.binary
        end
      end
      table.sort(files, function(a, b)
        return (a.path or "") < (b.path or "")
      end)
      changed_files = files
    end
  end

  return {
    name = name,
    current = type(branch) == "table" and branch.current == true or false,
    remote = is_remote,
    upstream = upstream,
    ahead_upstream = type(branch) == "table" and branch.ahead_upstream or 0,
    behind_upstream = type(branch) == "table" and branch.behind_upstream or 0,
    base_ref = base_ref,
    merge_base_hash = mb,
    merge_base_short = mb_short,
    merge_base_time = mb_time,
    merge_base_subject = mb_subject,
    ahead_base = ahead_base,
    behind_base = behind_base,
    is_merged = is_merged,
    divergence_commits = divergence_commits,
    changed_files = changed_files,
  }, nil
end

function M.branch_details_async(root, branch, callback)
  vim.schedule(function()
    local details, err = M.branch_details(root, branch)
    callback(details, err)
  end)
end

local function parse_stash_branch_and_message(raw)
  local trimmed = vim.trim(raw or "")
  for _, prefix in ipairs({ "WIP on ", "On " }) do
    if trimmed:sub(1, #prefix) == prefix then
      local rest = trimmed:sub(#prefix + 1)
      local br, msg = rest:match("^(.-):%s*(.*)$")
      if br then
        return vim.trim(br), vim.trim(msg or "")
      end
    end
  end
  return "", trimmed
end

function M.list_stashes(root)
  local output, err = git_output(root, { "stash", "list", "--format=%gd%x09%H%x09%h%x09%at%x09%gs" })
  if not output then
    return nil, err
  end
  local stashes = {}
  for _, line in ipairs(text.split_lines(output)) do
    local fields = split_char(line, "\t")
    if #fields >= 5 then
      local branch, message = parse_stash_branch_and_message(fields[5])
      stashes[#stashes + 1] = {
        reference = fields[1],
        hash = fields[2],
        short_hash = fields[3],
        time = tonumber(fields[4]),
        branch = branch,
        message = message,
      }
    end
  end
  return stashes, nil
end

function M.stash_details(root, stash)
  local ref = type(stash) == "table" and stash.reference or tostring(stash or "")
  if ref == "" then
    return nil, "stash reference is required"
  end
  local meta, err = git_output(root, { "show", "-s", "--date=format:%Y-%m-%d %H:%M", "--format=%H%x1f%h%x1f%an%x1f%ad%x1f%gs", ref })
  if not meta then
    return nil, err
  end
  local parts = split_char(vim.trim(meta), "\31")
  local branch, message = parse_stash_branch_and_message(parts[5] or (type(stash) == "table" and stash.message or ""))
  if type(stash) == "table" then
    if branch == "" and stash.branch then
      branch = stash.branch
    end
    if stash.message and stash.message ~= "" then
      message = stash.message
    end
  end

  local parent_ref = ref .. "^1"
  local parent_short, parent_subject = "", ""
  local pmeta = git_output(root, { "show", "-s", "--format=%h%x1f%s", parent_ref })
  if pmeta then
    local pp = split_char(vim.trim(pmeta), "\31")
    parent_short = pp[1] or ""
    parent_subject = pp[2] or ""
  end

  local files = {}
  local diff_out = git_output(root, { "diff", "--raw", "--numstat", "-z", "--no-ext-diff", "-M", parent_ref, ref })
  if diff_out then
    local counts = parse_numstat(split_nul(diff_out))
    files = parse_raw(diff_out)
    for _, file in ipairs(files) do
      local count = counts[file.path]
      if count then
        file.added, file.removed, file.binary = count.added, count.removed, count.binary
      end
    end
  end

  -- Also include untracked files saved in `stash@{N}^3` when created with `-u`.
  local untracked_ref = ref .. "^3"
  if M.is_revision(root, untracked_ref) then
    local u_out = git_output(root, { "ls-tree", "-r", "--name-only", untracked_ref })
    if u_out then
      for _, upath in ipairs(text.split_lines(u_out)) do
        local norm = normalize_path(upath)
        if norm then
          local blob = read_blob(root, untracked_ref .. ":" .. norm)
          local is_bin = blob and blob:find("\0", 1, true) ~= nil or false
          local line_count = 0
          if blob and not is_bin and blob ~= "" then
            line_count = #text.split_lines(blob)
          end
          files[#files + 1] = {
            path = norm,
            status = "?",
            untracked = true,
            stash_untracked_rev = untracked_ref,
            added = not is_bin and line_count or nil,
            removed = not is_bin and 0 or nil,
            binary = is_bin,
          }
        end
      end
    end
  end

  table.sort(files, function(a, b)
    return (a.path or "") < (b.path or "")
  end)

  return {
    reference = ref,
    hash = parts[1] or (type(stash) == "table" and stash.hash or ""),
    short_hash = parts[2] or (type(stash) == "table" and stash.short_hash or ""),
    author = parts[3] or "",
    date = parts[4] or "",
    branch = branch,
    message = message,
    parent_short = parent_short,
    parent_subject = parent_subject,
    files = files,
  }, nil
end

function M.stash_details_async(root, stash, callback)
  vim.schedule(function()
    local details, err = M.stash_details(root, stash)
    callback(details, err)
  end)
end

function M.stash_queue(root, stash, opts, config)
  local ref = type(stash) == "table" and stash.reference or tostring(stash or "")
  if ref == "" then
    return nil, "stash reference is required"
  end
  opts = opts or {}
  local details, err = M.stash_details(root, stash)
  if not details then
    return nil, err
  end
  if #(details.files or {}) == 0 then
    return nil, "stash " .. ref .. " has no changed files"
  end
  local base = ref .. "^1"
  local queue_opts = review_queue_opts(vim.tbl_extend("force", opts, {
    root = root,
    base = base,
    target = ref,
  }), {
    kind = "stash",
    title = ref .. " " .. (details.message or ""),
    subtitle = (details.branch ~= "" and ("On " .. details.branch .. " · ") or "")
      .. "base " .. (details.parent_short or base),
    stash = details,
    base = base,
    target = ref,
  })
  local queue, qerr = M.queue(queue_opts, config)
  if not queue and qerr == "no git changes" then
    -- Stash contains ONLY untracked files (`stash@{N}^3`). Build a queue from them.
    local entries = {}
    for _, file in ipairs(details.files) do
      entries[#entries + 1] = {
        path = file.path,
        status = "A",
        untracked = true,
        stash_untracked_rev = file.stash_untracked_rev,
        actions_enabled = false,
      }
    end
    queue = {
      kind = "git",
      vcs = "git",
      root = root,
      opts = queue_opts,
      entries = entries,
      index = 1,
      source_cache = {},
    }
    function queue.load(index)
      if queue.source_cache[index] then
        return queue.source_cache[index], nil
      end
      local loaded, load_err = M.sources_for_entry(queue, index)
      if loaded then
        queue.source_cache[index] = loaded
      end
      return loaded, load_err
    end
    return queue, nil
  end
  if not queue then
    return nil, qerr
  end
  -- Append any `-u` untracked files from `stash@{N}^3` not already in the tracked diff.
  local existing = {}
  for _, entry in ipairs(queue.entries) do
    existing[entry.path] = true
  end
  for _, file in ipairs(details.files) do
    if file.stash_untracked_rev and not existing[file.path] then
      queue.entries[#queue.entries + 1] = {
        path = file.path,
        status = "A",
        untracked = true,
        stash_untracked_rev = file.stash_untracked_rev,
        actions_enabled = false,
      }
    end
  end
  return queue, nil
end

function M.stash_push(root, opts)
  opts = opts or {}
  local args = { "stash", "push" }
  if opts.include_untracked ~= false then
    args[#args + 1] = "-u"
  end
  local message = vim.trim(opts.message or "")
  if message ~= "" then
    args[#args + 1] = "-m"
    args[#args + 1] = message
  end
  local output, err = git_output(root, args)
  if err then
    return false, err
  end
  local line = vim.trim(text.split_lines(output or "")[1] or "Saved stash")
  if line:find("No local changes to save", 1, true) then
    return false, line
  end
  return true, line
end

function M.stash_apply(root, ref)
  ref = vim.trim(ref or "")
  if ref == "" then
    return false, "stash reference is required"
  end
  local output, err = git_output(root, { "stash", "apply", ref })
  if err then
    local combined = tostring(output or "") .. "\n" .. tostring(err or "")
    if combined:find("CONFLICT", 1, true) then
      return true, "applied " .. ref .. " with conflicts", true
    end
    return false, err, false
  end
  return true, "applied " .. ref, false
end

function M.stash_pop(root, ref)
  ref = vim.trim(ref or "")
  if ref == "" then
    return false, "stash reference is required"
  end
  local output, err = git_output(root, { "stash", "pop", ref })
  if err then
    local combined = tostring(output or "") .. "\n" .. tostring(err or "")
    if combined:find("CONFLICT", 1, true) then
      return true, "popped " .. ref .. " with conflicts (stash kept)", true
    end
    return false, err, false
  end
  return true, "popped " .. ref, false
end

function M.stash_drop(root, ref)
  ref = vim.trim(ref or "")
  if ref == "" then
    return false, "stash reference is required"
  end
  local _, err = git_output(root, { "stash", "drop", ref })
  return err == nil, err or ("dropped " .. ref)
end

-- HEAD and index blob specs for a file whose stage markers compare them
-- (session/actions staged_chunk_states), or nil.
local function stage_blob_specs(queue, entry)
  local opts = queue.opts or {}
  local mode = opts.mode or "unstaged"
  if (mode ~= "all" and mode ~= "unstaged") or (opts.base or "HEAD") ~= "HEAD" then
    return nil
  end
  if entry.untracked or not entry.path or not entry.actions_enabled then
    return nil
  end
  return { "HEAD:" .. entry.path, ":" .. entry.path }
end

function M.generation()
  return generation
end

function M.sources_for_entry(queue, index)
  local entry = queue.entries[index]
  if not entry then
    return nil, "no changed file at queue index " .. tostring(index)
  end

  -- Read the blobs the left side and the stage markers need in one
  -- concurrent batch; the left source then takes its blob from the memo.
  sources.classify_entry(queue, entry)
  local specs = stage_blob_specs(queue, entry)
  local stage_blobs
  if specs then
    local read_generation = generation
    local binary_limit = hex.binary_read_limit(queue.opts and queue.opts.hex, queue.opts and queue.opts.binary_view)
    local image_format = require("diffbandit.image.format")
    local cfg = require("diffbandit.state").get_config()
    if image_format.enabled(cfg) and image_format.is_image_path(entry.path, cfg) then
      binary_limit = math.max(binary_limit or 0, image_format.max_file_bytes(cfg))
    end
    local read = M.read_blobs(queue.root, specs, binary_limit and { binary_limit = binary_limit } or nil)
    blob_memo = { root = queue.root, blobs = { [specs[1]] = read[1], [specs[2]] = read[2] } }
    stage_blobs = { head = read[1][1] or "", index = read[2][1] or "", generation = read_generation }
  end
  local ok, left, left_err = pcall(source_from_kind, queue, entry, "left")
  blob_memo = nil
  if not ok then
    error(left, 0)
  end
  if not left then
    return nil, left_err
  end
  local right, right_err = source_from_kind(queue, entry, "right")
  if not right then
    return nil, right_err
  end
  left.git_stage_blobs = stage_blobs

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

  return {
    left = left,
    right = right,
    entry = entry,
    index = index,
  }, nil
end

function M.read_index(root, path)
  return read_blob(root, ":" .. path)
end

function M.read_head(root, path, base)
  return read_blob(root, (base or "HEAD") .. ":" .. path)
end

M.maybe_smudge_lfs = maybe_smudge_lfs

-- read_blob() for several specs at once, concurrently. Returns a list of
-- { text, err, total_bytes } in spec order.
function M.read_blobs(root, specs, read_opts)
  local binary_limit = read_opts and read_opts.binary_limit or nil
  if binary_limit and vim.system then
    local states = {}
    for index, spec in ipairs(specs) do
      if type(spec) == "string" and not spec:find("\n", 1, true) then
        states[index] = start_bounded_blob(root, spec, binary_limit)
      end
    end
    local results = {}
    for index, spec in ipairs(specs) do
      if states[index] then
        local data, err, total_size = finish_bounded_blob(root, spec, states[index])
        results[index] = { data, err, total_size }
      else
        local data, err = git_output(root, { "show", "--no-ext-diff", spec })
        results[index] = { data, err }
      end
    end
    smudge_lfs_results(root, specs, results, binary_limit)
    return results
  end
  local cmds = {}
  for index, spec in ipairs(specs) do
    cmds[index] = git_cmd(root, { "show", "--no-ext-diff", spec })
  end
  local results = process.run_many(cmds)
  smudge_lfs_results(root, specs, results, nil)
  return results
end

function M.read_conflict_stage(root, path, stage)
  stage = tonumber(stage)
  if not stage or stage < 1 or stage > 3 then
    return nil, "invalid conflict stage: " .. tostring(stage)
  end
  return read_blob(root, ":" .. tostring(stage) .. ":" .. path)
end

function M.conflict_stages(root, path)
  local base = M.read_conflict_stage(root, path, 1)
  local local_text = M.read_conflict_stage(root, path, 2)
  local remote_text = M.read_conflict_stage(root, path, 3)
  if not local_text and not remote_text then
    return nil, "no unmerged stages for " .. tostring(path)
  end
  return {
    base = base,
    local_text = local_text,
    remote = remote_text,
    has_base = base ~= nil,
    has_local = local_text ~= nil,
    has_remote = remote_text ~= nil,
  }, nil
end

local function first_line(text)
  if not text or text == "" then
    return nil
  end
  return vim.split(text, "\n", { plain = true })[1]
end

local function git_path(root, name)
  local output = git_output(root, { "rev-parse", "--git-path", name })
  output = output and vim.trim(output) or ""
  if output == "" then
    return nil
  end
  if is_absolute(output) then
    return output
  end
  return abs_path(root, output)
end

local function read_git_path(root, name)
  local path = git_path(root, name)
  if not path then
    return nil
  end
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok or not lines or not lines[1] then
    return nil
  end
  return lines[1]
end

function has_in_progress_operation(root)
  for _, name in ipairs(OPERATION_FILES) do
    if read_git_path(root, name) ~= nil then
      return true
    end
  end
  return false
end

local function short_commit(root, rev)
  local output = git_output(root, { "rev-parse", "--short", rev })
  output = output and vim.trim(output) or ""
  return output ~= "" and output or nil
end

local function current_branch_label(root)
  local branch = git_output(root, { "symbolic-ref", "--quiet", "--short", "HEAD" })
  branch = branch and vim.trim(branch) or ""
  if branch ~= "" then
    return branch
  end
  local short = short_commit(root, "HEAD")
  return short and ("detached " .. short) or "detached HEAD"
end

-- Defined after current_branch_label: above it, the name would resolve to
-- an (unset) global instead of the local.
function M.current_branch(root)
  return current_branch_label(root)
end

local function commit_name(root, rev)
  local name = git_output(root, { "name-rev", "--name-only", "--exclude=tags/*", rev })
  name = name and vim.trim(name) or ""
  if name ~= "" and name ~= "undefined" then
    name = name:gsub("^remotes/", "")
    name = name:gsub("%^0$", "")
    return name
  end
  return short_commit(root, rev)
end

function M.merge_context(root)
  local current = current_branch_label(root)
  local merge_head = first_line(read_git_path(root, "MERGE_HEAD"))
  if merge_head then
    return {
      operation = "merge",
      current = current,
      incoming = commit_name(root, merge_head) or short_commit(root, merge_head) or "incoming",
      incoming_ref = merge_head,
    }
  end

  local cherry_pick_head = first_line(read_git_path(root, "CHERRY_PICK_HEAD"))
  if cherry_pick_head then
    return {
      operation = "cherry-pick",
      current = current,
      incoming = commit_name(root, cherry_pick_head) or short_commit(root, cherry_pick_head) or "incoming commit",
      incoming_ref = cherry_pick_head,
    }
  end

  local rebase_head = first_line(read_git_path(root, "REBASE_HEAD"))
  if rebase_head then
    return {
      operation = "rebase",
      current = current,
      incoming = commit_name(root, rebase_head) or short_commit(root, rebase_head) or "rebased commit",
      incoming_ref = rebase_head,
    }
  end

  local revert_head = first_line(read_git_path(root, "REVERT_HEAD"))
  if revert_head then
    return {
      operation = "revert",
      current = current,
      incoming = commit_name(root, revert_head) or short_commit(root, revert_head) or "reverted commit",
      incoming_ref = revert_head,
    }
  end

  local rebase_branch = read_git_path(root, "rebase-merge/head-name")
    or read_git_path(root, "rebase-apply/head-name")
  if rebase_branch then
    return {
      operation = "rebase",
      current = current,
      incoming = rebase_branch:gsub("^refs/heads/", ""),
      incoming_ref = rebase_branch,
    }
  end

  return {
    operation = "merge",
    current = current,
    incoming = "incoming",
  }
end

function M.unmerged_entries(root, pathspecs)
  return list_unmerged(root, pathspecs or {})
end

-- Rich state of any active Git sequencer / merge operation for guided recovery
-- banners (rebase, cherry-pick, revert, merge), or nil when clean.
function M.in_progress_operation(root)
  if not has_in_progress_operation(root) then
    return nil
  end
  local conflicts = #(M.unmerged_entries(root) or {})
  local function commit_subject(rev)
    if not rev or rev == "" then
      return nil
    end
    local out = git_output(root, { "show", "-s", "--format=%s", rev })
    out = out and vim.trim(out) or ""
    return out ~= "" and out or nil
  end

  local rebase_merge = read_git_path(root, "rebase-merge/head-name") ~= nil
  local rebase_apply = read_git_path(root, "rebase-apply/head-name") ~= nil
  local rebase_head = first_line(read_git_path(root, "REBASE_HEAD"))
  if rebase_merge or rebase_apply or rebase_head then
    local dir = rebase_merge and "rebase-merge" or "rebase-apply"
    local step = tonumber(first_line(read_git_path(root, dir .. (rebase_merge and "/msgnum" or "/next"))))
    local total = tonumber(first_line(read_git_path(root, dir .. (rebase_merge and "/end" or "/last"))))
    local head_name = first_line(read_git_path(root, dir .. "/head-name"))
    local onto = first_line(read_git_path(root, dir .. "/onto"))
    local stopped = first_line(read_git_path(root, dir .. "/stopped-sha")) or rebase_head
    return {
      kind = "rebase",
      label = "REBASE",
      branch = head_name and head_name:gsub("^refs/heads/", "") or nil,
      onto = onto and short_commit(root, onto) or nil,
      step = step,
      total = total,
      stopped_sha = stopped and short_commit(root, stopped) or nil,
      stopped_subject = stopped and commit_subject(stopped) or nil,
      conflicts = conflicts,
      can_skip = true,
    }
  end

  local cherry_head = first_line(read_git_path(root, "CHERRY_PICK_HEAD"))
  if cherry_head then
    return {
      kind = "cherry-pick",
      label = "CHERRY-PICK",
      stopped_sha = short_commit(root, cherry_head),
      stopped_subject = commit_subject(cherry_head),
      conflicts = conflicts,
      can_skip = true,
    }
  end

  local revert_head = first_line(read_git_path(root, "REVERT_HEAD"))
  if revert_head then
    return {
      kind = "revert",
      label = "REVERT",
      stopped_sha = short_commit(root, revert_head),
      stopped_subject = commit_subject(revert_head),
      conflicts = conflicts,
      can_skip = true,
    }
  end

  local merge_head = first_line(read_git_path(root, "MERGE_HEAD"))
  if merge_head then
    return {
      kind = "merge",
      label = "MERGE",
      stopped_sha = short_commit(root, merge_head),
      stopped_subject = commit_subject(merge_head),
      conflicts = conflicts,
      can_skip = false,
    }
  end

  return nil
end

local function run_git_env(root, args, env)
  return process.run(git_cmd(root, args), { env = env })
end

local function is_conflict_result(root, output, err)
  if has_in_progress_operation(root) and #(M.unmerged_entries(root) or {}) > 0 then
    return true
  end
  local combined = tostring(output or "") .. "\n" .. tostring(err or "")
  return combined:find("CONFLICT", 1, true) ~= nil
    or combined:find("could not apply", 1, true) ~= nil
    or combined:find("Resolve all conflicts manually", 1, true) ~= nil
end

function M.operation_continue(root)
  local op = M.in_progress_operation(root)
  if not op then
    return false, "no Git operation in progress", false
  end
  if op.conflicts > 0 then
    return false, string.format("%d unresolved conflict%s remaining — resolve and stage first",
      op.conflicts, op.conflicts == 1 and "" or "s"), true
  end
  local subcmd = op.kind == "cherry-pick" and "cherry-pick" or op.kind
  local env = { GIT_EDITOR = "true" }
  local output, err = run_git_env(root, { subcmd, "--continue" }, env)
  if err then
    if is_conflict_result(root, output, err) then
      return true, op.label .. " paused on next conflict — resolve and press gc to continue", true
    end
    return false, err, false
  end
  return true, op.label .. " continued cleanly", false
end

function M.operation_skip(root)
  local op = M.in_progress_operation(root)
  if not op then
    return false, "no Git operation in progress", false
  end
  if not op.can_skip then
    return false, op.label .. " does not support --skip (use Abort or resolve conflicts)", false
  end
  local subcmd = op.kind == "cherry-pick" and "cherry-pick" or op.kind
  local output, err = run_git_env(root, { subcmd, "--skip" }, { GIT_EDITOR = "true" })
  if err then
    if is_conflict_result(root, output, err) then
      return true, op.label .. " skipped commit and paused on next conflict", true
    end
    return false, err, false
  end
  return true, "skipped current commit in " .. op.kind, false
end

function M.operation_abort(root)
  local op = M.in_progress_operation(root)
  if not op then
    return false, "no Git operation in progress"
  end
  local subcmd = op.kind == "cherry-pick" and "cherry-pick" or op.kind
  local _, err = git_output(root, { subcmd, "--abort" })
  if err then
    return false, err
  end
  return true, "aborted " .. op.kind .. " (restored previous state)"
end

function M.is_ancestor(root, rev, descendant)
  if not rev or rev == "" then
    return false
  end
  return git_exit_code(root, { "merge-base", "--is-ancestor", rev, descendant or "HEAD" }) == 0
end

function M.cherry_pick(root, rev, opts)
  opts = opts or {}
  if not rev or rev == "" then
    return false, "commit revision is required", false
  end
  if has_in_progress_operation(root) then
    return false, "cannot cherry-pick while another Git operation is in progress", false
  end
  local args = { "cherry-pick" }
  if opts.no_commit then
    args[#args + 1] = "--no-commit"
  end
  args[#args + 1] = rev
  local output, err = run_git_env(root, args, { GIT_EDITOR = "true" })
  if err then
    if is_conflict_result(root, output, err) then
      local short = short_commit(root, rev) or rev
      return true, "cherry-pick of " .. short .. " hit conflicts — resolve in 3-way merge, then press gc to continue", true
    end
    return false, err, false
  end
  local short = short_commit(root, rev) or rev
  if opts.no_commit then
    return true, "cherry-picked " .. short .. " into working tree (not committed)", false
  end
  return true, "cherry-picked " .. short, false
end

function M.revert_commit(root, rev, opts)
  opts = opts or {}
  if not rev or rev == "" then
    return false, "commit revision is required", false
  end
  if has_in_progress_operation(root) then
    return false, "cannot revert while another Git operation is in progress", false
  end
  local meta = M.commit_metadata(root, rev)
  local args = { "revert", "--no-edit" }
  if opts.no_commit then
    args = { "revert", "--no-commit" }
  end
  if meta and meta.parents and #meta.parents > 1 then
    args[#args + 1] = "-m"
    args[#args + 1] = tostring(opts.mainline or 1)
  end
  args[#args + 1] = rev
  local output, err = run_git_env(root, args, { GIT_EDITOR = "true" })
  if err then
    if is_conflict_result(root, output, err) then
      local short = short_commit(root, rev) or rev
      return true, "revert of " .. short .. " hit conflicts — resolve in 3-way merge, then press gc to continue", true
    end
    return false, err, false
  end
  local short = short_commit(root, rev) or rev
  if opts.no_commit then
    return true, "reverted " .. short .. " into working tree (not committed)", false
  end
  return true, "reverted " .. short, false
end

function M.reset_branch(root, rev, mode)
  if not rev or rev == "" then
    return false, "target commit is required"
  end
  if mode ~= "soft" and mode ~= "mixed" and mode ~= "hard" then
    return false, "reset mode must be soft, mixed, or hard"
  end
  if has_in_progress_operation(root) then
    return false, "cannot reset while a Git operation is in progress"
  end
  local _, err = git_output(root, { "reset", "--" .. mode, rev })
  if err then
    return false, err
  end
  local short = short_commit(root, rev) or rev
  return true, string.format("reset (%s) to %s", mode, short)
end

-- List commits to rebase in oldest -> newest execution order (`base..HEAD`,
-- or all commits from root when `base == "--root"`).
function M.rebase_commits(root, base_rev)
  local fmt = "%H%x1f%h%x1f%P%x1f%an%x1f%at%x1f%s%x1f%B%x1e"
  local args = { "log", "--reverse", "--topo-order", "--pretty=format:" .. fmt }
  if base_rev == "--root" then
    args[#args + 1] = "HEAD"
  else
    args[#args + 1] = tostring(base_rev) .. "..HEAD"
  end
  local output, err = git_output(root, args)
  if not output then
    return nil, err
  end
  local commits = {}
  for _, record in ipairs(split_char(output, "\30")) do
    record = record:gsub("^[\r\n]+", ""):gsub("[\r\n]+$", "")
    if record ~= "" then
      local fields = split_char(record, "\31")
      local parents = fields[3] and vim.split(fields[3], " ", { plain = true, trimempty = true }) or {}
      commits[#commits + 1] = {
        hash = fields[1],
        short_hash = fields[2],
        parents = parents,
        is_merge = #parents > 1,
        author = fields[4] or "",
        time = tonumber(fields[5]),
        subject = fields[6] or "",
        message = (fields[7] or ""):gsub("%s+$", ""),
      }
    end
  end
  return commits, nil
end

function M.rebase_onto(root, onto_ref, opts)
  opts = opts or {}
  onto_ref = vim.trim(onto_ref or "")
  if onto_ref == "" then
    return false, "target branch/ref is required", false
  end
  if has_in_progress_operation(root) then
    return false, "cannot rebase while another Git operation is in progress", false
  end
  local args = { "rebase" }
  if opts.autostash then
    args[#args + 1] = "--autostash"
  end
  args[#args + 1] = onto_ref
  local output, err = run_git_env(root, args, { GIT_EDITOR = "true" })
  if err then
    if is_conflict_result(root, output, err) then
      return true, "rebase onto " .. onto_ref .. " hit conflicts — resolve in 3-way merge, then press gc to continue", true
    end
    return false, err, false
  end
  return true, "rebased onto " .. onto_ref, false
end

local function write_temp_file(path, content, mode)
  local fd, err = io.open(path, "wb")
  if not fd then
    return false, err
  end
  fd:write(content)
  fd:close()
  if mode then
    pcall((vim.uv or vim.loop).fs_chmod, path, mode)
  end
  return true, nil
end

local function sh_single_quote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

-- Execute a Visual Interactive Rebase plan non-interactively (zero blocking
-- terminal editor!).
--
-- `plan` is a list of items in oldest -> newest execution order:
--   { hash, short_hash, subject, message, action = "pick"|"reword"|"squash"|"fixup"|"drop", new_message? }
--
-- Returns: ok (bool), message (string), conflicted (bool)
function M.execute_interactive_rebase(root, base_rev, plan, opts)
  opts = opts or {}
  if has_in_progress_operation(root) then
    return false, "cannot rebase while another Git operation is in progress", false
  end
  if not plan or #plan == 0 then
    return false, "rebase plan is empty", false
  end

  -- Validate plan: first non-dropped commit cannot be squash or fixup.
  local active_seen = 0
  for _, item in ipairs(plan) do
    local act = item.action or "pick"
    if act ~= "drop" then
      active_seen = active_seen + 1
      if active_seen == 1 and (act == "squash" or act == "fixup") then
        return false, "the first non-dropped commit cannot be squashed or fixup'd", false
      end
    end
  end

  local tmp_dir = vim.fn.tempname() .. "_diffbandit_rebase"
  vim.fn.mkdir(tmp_dir, "p")

  local function cleanup()
    pcall(vim.fn.delete, tmp_dir, "rf")
  end

  -- Build git-rebase-todo lines and pre-queued GIT_EDITOR messages in the
  -- exact order git will invoke GIT_EDITOR:
  --   1) Each `reword` invokes GIT_EDITOR immediately after applying that commit.
  --   2) Each contiguous group containing >=1 `squash` invokes GIT_EDITOR once
  --      at the end of the group.
  local todo_lines = {}
  local editor_queue = {} -- list of message strings (or false = keep git's default combined message)

  local i = 1
  while i <= #plan do
    local item = plan[i]
    local act = item.action or "pick"
    if act == "drop" then
      todo_lines[#todo_lines + 1] = string.format("drop %s %s", item.hash, item.subject or "")
      i = i + 1
    else
      todo_lines[#todo_lines + 1] = string.format("%s %s %s", act, item.hash, item.subject or "")
      if act == "reword" then
        editor_queue[#editor_queue + 1] = (item.new_message and vim.trim(item.new_message) ~= "")
          and item.new_message
          or (item.message or item.subject or "")
      end
      -- Collect any following squash/fixup entries belonging to this group.
      local group_has_squash = false
      local group_msgs = { (item.new_message and vim.trim(item.new_message) ~= "") and item.new_message or (item.message or item.subject or "") }
      local custom_squash_msg = nil
      local j = i + 1
      while j <= #plan do
        local nxt = plan[j]
        local nact = nxt.action or "pick"
        if nact == "drop" then
          todo_lines[#todo_lines + 1] = string.format("drop %s %s", nxt.hash, nxt.subject or "")
          j = j + 1
        elseif nact == "squash" or nact == "fixup" then
          todo_lines[#todo_lines + 1] = string.format("%s %s %s", nact, nxt.hash, nxt.subject or "")
          if nact == "squash" then
            group_has_squash = true
            if nxt.new_message and vim.trim(nxt.new_message) ~= "" then
              custom_squash_msg = nxt.new_message
            else
              group_msgs[#group_msgs + 1] = nxt.message or nxt.subject or ""
            end
          end
          j = j + 1
        else
          break
        end
      end
      if group_has_squash then
        editor_queue[#editor_queue + 1] = custom_squash_msg or table.concat(group_msgs, "\n\n")
      end
      i = j
    end
  end

  local todo_path = tmp_dir .. "/todo"
  local ok_todo, err_todo = write_temp_file(todo_path, table.concat(todo_lines, "\n") .. "\n")
  if not ok_todo then
    cleanup()
    return false, "failed to write rebase plan: " .. tostring(err_todo), false
  end

  local seq_script = tmp_dir .. "/seq_editor.sh"
  local seq_body = "#!/bin/sh\ncp " .. sh_single_quote(todo_path) .. ' "$1"\n'
  local ok_seq, err_seq = write_temp_file(seq_script, seq_body, tonumber("755", 8))
  if not ok_seq then
    cleanup()
    return false, "failed to write sequence editor: " .. tostring(err_seq), false
  end

  for idx, msg in ipairs(editor_queue) do
    local msg_text = msg
    if msg_text:sub(-1) ~= "\n" then
      msg_text = msg_text .. "\n"
    end
    write_temp_file(tmp_dir .. "/msg_" .. tostring(idx), msg_text)
  end
  write_temp_file(tmp_dir .. "/counter", "0\n")

  local ed_script = tmp_dir .. "/msg_editor.sh"
  local ed_body = table.concat({
    "#!/bin/sh",
    "DIR=" .. sh_single_quote(tmp_dir),
    'N=$(cat "$DIR/counter")',
    'N=$((N + 1))',
    'printf "%s\\n" "$N" > "$DIR/counter"',
    'if [ -f "$DIR/msg_$N" ]; then',
    '  cp "$DIR/msg_$N" "$1"',
    "fi",
    "exit 0",
    "",
  }, "\n")
  local ok_ed, err_ed = write_temp_file(ed_script, ed_body, tonumber("755", 8))
  if not ok_ed then
    cleanup()
    return false, "failed to write commit editor: " .. tostring(err_ed), false
  end

  local args = { "rebase", "-i" }
  if opts.autostash then
    args[#args + 1] = "--autostash"
  end
  if base_rev == "--root" then
    args[#args + 1] = "--root"
  else
    args[#args + 1] = tostring(base_rev)
  end

  local output, err = run_git_env(root, args, {
    GIT_SEQUENCE_EDITOR = seq_script,
    GIT_EDITOR = ed_script,
  })
  cleanup()

  if err then
    if is_conflict_result(root, output, err) then
      return true, "interactive rebase hit conflicts — resolve in 3-way merge, then press gc to continue", true
    end
    return false, err, false
  end
  return true, "interactive rebase complete", false
end

-- ---------------------------------------------------------------------------
-- Git Reflog / Time Machine

local function classify_reflog_action(action_text)
  local lower = vim.trim(action_text or ""):lower()
  if lower:match("^rebase") then
    return "rebase", "[REBASE  ]"
  elseif lower:match("^reset") then
    return "reset", "[RESET   ]"
  elseif lower:match("^commit %(amend%)") then
    return "amend", "[AMEND   ]"
  elseif lower:match("^commit") then
    return "commit", "[COMMIT  ]"
  elseif lower:match("^checkout") or lower:match("^switch") then
    return "checkout", "[CHECKOUT]"
  elseif lower:match("^merge") then
    return "merge", "[MERGE   ]"
  elseif lower:match("^cherry%-pick") then
    return "pick", "[PICK    ]"
  elseif lower:match("^revert") then
    return "revert", "[REVERT  ]"
  elseif lower:match("^pull") then
    return "pull", "[PULL    ]"
  end
  return "other", "[EVENT   ]"
end

local function compact_unix_age(ts)
  local num = tonumber(ts)
  if not num then
    return ""
  end
  local diff = math.max(0, os.time() - num)
  if diff < 60 then
    return diff < 5 and "now" or (tostring(diff) .. "s")
  elseif diff < 3600 then
    return tostring(math.floor(diff / 60)) .. "m"
  elseif diff < 86400 then
    return tostring(math.floor(diff / 3600)) .. "h"
  elseif diff < 86400 * 30 then
    return tostring(math.floor(diff / 86400)) .. "d"
  elseif diff < 86400 * 365 then
    return tostring(math.floor(diff / (86400 * 30))) .. "mo"
  end
  return tostring(math.floor(diff / (86400 * 365))) .. "y"
end

function M.create_branch_at(root, name, rev)
  name = vim.trim(name or "")
  if name == "" then
    return false, "branch name cannot be empty"
  end
  local _, err = git_output(root, { "branch", name, rev })
  if err then
    return false, err
  end
  local short = M.short_commit and M.short_commit(root, rev) or tostring(rev):sub(1, 8)
  return true, string.format("Created rescue branch %s at %s", name, short)
end

function M.list_reflog(root, limit)
  local lim = "-n" .. tostring(limit or 250)
  local out, err = git_output(root, {
    "reflog", "show", lim,
    "--format=%gd%x1f%H%x1f%h%x1f%gs%x1f%ct%x1f%an%x1f%ai%x1f%s%x1e",
  })
  if not out then
    return nil, err
  end
  local entries = {}
  local idx = 0
  for _, rec in ipairs(split_char(out, "\30")) do
    rec = rec:gsub("^\n+", "")
    if rec ~= "" then
      local f = split_char(rec, "\31")
      if #f >= 8 then
        idx = idx + 1
        local action_text = vim.trim(f[4] or "")
        local kind, pill = classify_reflog_action(action_text)
        entries[#entries + 1] = {
          selector = vim.trim(f[1] or ""),
          hash = vim.trim(f[2] or ""),
          short_hash = vim.trim(f[3] or ""),
          action_kind = kind,
          action_pill = pill,
          action_text = action_text,
          age = compact_unix_age(f[5]),
          author = vim.trim(f[6] or ""),
          date = vim.trim(f[7] or ""),
          subject = vim.trim(f[8] or ""),
          is_current = idx == 1,
        }
      end
    end
  end
  return entries, nil
end

local function diff_range_file_stats(root, left, right)
  local ns_out = git_output(root, { "diff", "--name-status", "-M", left, right }) or ""
  local num_out = git_output(root, { "diff", "--numstat", "-M", left, right }) or ""
  local counts = {}
  for _, line in ipairs(vim.split(num_out, "\n", { plain = true, trimempty = true })) do
    local add, del, path = line:match("^([^\t]+)\t([^\t]+)\t(.+)$")
    if path then
      local bin = add == "-" or del == "-"
      counts[path] = { added = tonumber(add) or 0, removed = tonumber(del) or 0, binary = bin }
    end
  end
  local files = {}
  for _, line in ipairs(vim.split(ns_out, "\n", { plain = true, trimempty = true })) do
    local cols = vim.split(line, "\t", { plain = true })
    if #cols >= 2 then
      local status = cols[1]:sub(1, 1)
      local path = (#cols >= 3 and cols[3]) or cols[2]
      local old_path = (#cols >= 3) and cols[2] or nil
      local c = counts[path] or { added = 0, removed = 0, binary = false }
      files[#files + 1] = {
        status = status,
        path = path,
        old_path = old_path,
        added = c.added,
        removed = c.removed,
        binary = c.binary,
      }
    end
  end
  return files
end

function M.reflog_details(root, entry)
  if not entry or not entry.hash then
    return nil, "reflog entry is required"
  end
  local head_out = git_output(root, { "rev-parse", "HEAD" }) or ""
  local head_hash = vim.trim(head_out)
  local same = head_hash ~= "" and head_hash == entry.hash
  local delta = same and {} or diff_range_file_stats(root, "HEAD", entry.hash)
  local commit_files = {}
  local cns = git_output(root, { "diff-tree", "--no-commit-id", "--name-status", "-r", "-M", "--root", entry.hash }) or ""
  local cnum = git_output(root, { "diff-tree", "--no-commit-id", "--numstat", "-r", "-M", "--root", entry.hash }) or ""
  local ccounts = {}
  for _, line in ipairs(vim.split(cnum, "\n", { plain = true, trimempty = true })) do
    local add, del, path = line:match("^([^\t]+)\t([^\t]+)\t(.+)$")
    if path then
      ccounts[path] = { added = tonumber(add) or 0, removed = tonumber(del) or 0, binary = (add == "-" or del == "-") }
    end
  end
  for _, line in ipairs(vim.split(cns, "\n", { plain = true, trimempty = true })) do
    local cols = vim.split(line, "\t", { plain = true })
    if #cols >= 2 then
      local status = cols[1]:sub(1, 1)
      local path = (#cols >= 3 and cols[3]) or cols[2]
      local c = ccounts[path] or { added = 0, removed = 0, binary = false }
      commit_files[#commit_files + 1] = {
        status = status,
        path = path,
        added = c.added,
        removed = c.removed,
        binary = c.binary,
      }
    end
  end
  return {
    selector = entry.selector,
    hash = entry.hash,
    short_hash = entry.short_hash,
    action_text = entry.action_text,
    author = entry.author,
    date = entry.date,
    subject = entry.subject,
    is_same_as_head = same,
    delta_vs_head = delta,
    commit_files = commit_files,
  }, nil
end

function M.read_worktree(root, path, use_buffer)
  return read_worktree(root, path, use_buffer)
end

function M.find_loaded_buffer(root, path)
  return find_loaded_buffer(abs_path(root, path))
end

function M.abs_path(root, path)
  return abs_path(root, path)
end

function M.git_output(root, args)
  return git_output(root, args)
end

function M.amend_base(root)
  if not has_head(root) then
    return nil, "cannot amend before the first commit"
  end
  local _, parent_err = git_output(root, { "rev-parse", "--verify", "HEAD^" })
  if not parent_err then
    return "HEAD^", nil
  end
  return empty_tree, nil
end

function M.has_staged_changes(root, path, base)
  local args = { "diff", "--cached", "--name-only" }
  if type(base) == "string" and base ~= "" then
    args[#args + 1] = base
  end
  append_pathspecs(args, { path })
  local output, err = git_output(root, args)
  if not output then
    return false, err
  end
  return vim.trim(output) ~= "", nil
end

local function has_untracked_file(root, path)
  local output = git_output(root, { "ls-files", "--others", "--exclude-standard", "--", path })
  return output and vim.trim(output) ~= ""
end

local function has_worktree_changes(root, path)
  local code = git_exit_code(root, { "diff", "--quiet", "--", path })
  return code == 1 or has_untracked_file(root, path)
end

local function has_entry_path(set, entry)
  if not set or not entry then
    return false
  end
  return (entry.path and set[entry.path])
    or (entry.old_path and set[entry.old_path])
    or false
end

-- Staged and worktree path sets, read concurrently.
local function stage_path_sets(root, opts)
  local results = process.run_many({
    git_cmd(root, staged_set_args(stage_base_from_opts(opts))),
    git_cmd(root, worktree_set_args()),
    git_cmd(root, untracked_args({})),
  })
  local staged = results[1][1] and path_set_from_nul(results[1][1]) or nil
  local worktree = results[2][1] and path_set_from_nul(results[2][1]) or nil
  if worktree and results[3][1] then
    for _, entry in ipairs(parse_untracked(results[3][1])) do
      worktree[entry.path] = true
    end
  end
  return staged, worktree
end

-- The queue's stage snapshot, when it is still current: taken during this
-- event-loop turn, with no index- or worktree-changing git command since,
-- and for the same stage base.
local function live_stage_snapshot(queue, opts)
  local snapshot = queue and queue.stage_snapshot
  if not snapshot or snapshot.generation ~= generation then
    return nil
  end
  if snapshot.stage_base ~= stage_base_from_opts(opts or queue.opts) then
    return nil
  end
  return snapshot
end

-- has_staged_changes() from the queue's stage snapshot: true/false while
-- the snapshot is live, nil when only git can tell.
function M.snapshot_has_staged_changes(queue, path)
  local snapshot = live_stage_snapshot(queue, {})
  if snapshot and path then
    return snapshot.staged[normalize_path(path)] == true
  end
  return nil
end

function M.file_stage_state(root, entry, opts)
  if not root or not entry or not entry.path then
    return "unstaged"
  end
  local stage_base = stage_base_from_opts(opts)
  local staged = M.has_staged_changes(root, entry.path, stage_base)
  if not staged and entry.old_path then
    staged = M.has_staged_changes(root, entry.old_path, stage_base)
  end
  local unstaged = has_worktree_changes(root, entry.path)
  if not unstaged and entry.old_path then
    unstaged = has_worktree_changes(root, entry.old_path)
  end
  if staged and unstaged then
    return "partial"
  elseif staged then
    return "staged"
  end
  return "unstaged"
end

local function states_from_sets(entries, staged_set, worktree_set)
  local states = {}
  for index, entry in ipairs(entries or {}) do
    local staged = has_entry_path(staged_set, entry)
    local unstaged = has_entry_path(worktree_set, entry)
    if staged and unstaged then
      states[index] = "partial"
    elseif staged then
      states[index] = "staged"
    else
      states[index] = "unstaged"
    end
  end
  return states
end

function M.file_stage_states(root, entries, opts)
  local states = {}
  if not root then
    for index, _ in ipairs(entries or {}) do
      states[index] = "unstaged"
    end
    return states
  end

  local staged_set, worktree_set = stage_path_sets(root, opts)
  if staged_set and worktree_set then
    return states_from_sets(entries, staged_set, worktree_set)
  end

  for index, entry in ipairs(entries or {}) do
    states[index] = M.file_stage_state(root, entry, opts)
  end
  return states
end

-- file_stage_states() for a queue, from its stage snapshot while it is live.
function M.queue_stage_states(queue)
  queue = queue or {}
  local snapshot = live_stage_snapshot(queue)
  if snapshot then
    return states_from_sets(queue.entries, snapshot.staged, snapshot.worktree)
  end
  return M.file_stage_states(queue.root, queue.entries, queue.opts or {})
end

local function entry_paths(entry)
  local paths = {}
  if entry and entry.old_path and entry.old_path ~= entry.path then
    paths[#paths + 1] = entry.old_path
  end
  if entry and entry.path then
    paths[#paths + 1] = entry.path
  end
  return paths
end

local function untracked_path_set(root, path)
  local entries, err = list_untracked(root, path and { path } or {})
  if not entries then
    return nil, err
  end
  local set = {}
  for _, entry in ipairs(entries) do
    if entry.path then
      set[entry.path] = true
    end
  end
  return set, nil
end

local function stage_args(entry)
  local args = { "add", "-A" }
  append_pathspecs(args, entry_paths(entry))
  return args
end

local function unstage_args(entry, opts)
  local args = { "restore", "--staged" }
  local stage_base = stage_base_from_opts(opts)
  if stage_base and stage_base ~= "" then
    args[#args + 1] = "--source=" .. stage_base
  end
  append_pathspecs(args, entry_paths(entry))
  return args
end

-- In an unborn repository there is no HEAD to restore from. Removing the
-- path from the index is the equivalent of unstaging the file.
local function unstage_fallback_args(entry)
  local args = { "rm", "--cached", "-r", "--ignore-unmatch" }
  append_pathspecs(args, entry_paths(entry))
  return args
end

function M.stage_file(root, entry)
  if not root or not entry or not entry.path then
    return false, "no Git file entry to stage"
  end
  local _, err = git_output(root, stage_args(entry))
  return err == nil, err
end

function M.unstage_file(root, entry, opts)
  if not root or not entry or not entry.path then
    return false, "no Git file entry to unstage"
  end

  local _, err = git_output(root, unstage_args(entry, opts))
  if not err then
    return true, nil
  end

  local _, rm_err = git_output(root, unstage_fallback_args(entry))
  return rm_err == nil, rm_err or err
end

function M.toggle_file_stage(root, entry, opts)
  local state = M.file_stage_state(root, entry, opts)
  if state == "staged" or state == "partial" then
    return M.unstage_file(root, entry, opts)
  end
  return M.stage_file(root, entry)
end

function M.discard_worktree_file(root, entry)
  if not root or not entry or not entry.path then
    return false, "no Git file entry to discard"
  end
  if entry.untracked then
    return false, "untracked files cannot be discarded from the index"
  end
  if entry.old_path and entry.old_path ~= entry.path then
    return false, "renamed files cannot be discarded from the commit panel"
  end
  local _, err = git_output(root, { "restore", "--worktree", "--", entry.path })
  return err == nil, err
end

function M.delete_untracked_file(root, entry)
  invalidate_snapshots()
  if not root or not entry or not entry.path then
    return false, "no untracked file entry to delete"
  end
  if not entry.untracked then
    return false, "refusing to delete a tracked file"
  end
  local untracked, err = untracked_path_set(root, entry.path)
  if not untracked then
    return false, err
  end
  if not untracked[entry.path] then
    return false, "refusing to delete a file that is no longer untracked"
  end
  local full_path = abs_path(root, entry.path)
  local uv = vim.uv or vim.loop
  local stat = uv.fs_lstat(full_path)
  if not stat then
    return true, nil
  end
  if stat.type == "directory" then
    return false, "refusing to recursively delete an untracked directory"
  end
  local ok, remove_err = os.remove(full_path)
  return ok == true, remove_err
end

function M.append_gitignore(root, pattern)
  invalidate_snapshots()
  if not root or root == "" then
    return false, "no Git root configured"
  end
  pattern = tostring(pattern or "")
  if pattern == "" then
    return false, "no .gitignore pattern supplied"
  end
  local path = abs_path(root, ".gitignore")
  local lines = {}
  if vim.fn.filereadable(path) == 1 then
    local ok, existing = pcall(vim.fn.readfile, path)
    if not ok then
      return false, tostring(existing)
    end
    lines = existing
  end
  for _, line in ipairs(lines) do
    if line == pattern then
      return true, nil
    end
  end
  lines[#lines + 1] = pattern
  local ok, write_err = pcall(vim.fn.writefile, lines, path)
  if not ok then
    return false, tostring(write_err)
  end
  return true, nil
end

function M.toggle_file_stage_async(root, entry, opts, state, callback)
  if not root or not entry or not entry.path then
    vim.schedule(function()
      callback(false, "no Git file entry to stage")
    end)
    return
  end

  local unstage = state == "staged" or state == "partial"
  if not state then
    state = M.file_stage_state(root, entry, opts)
    unstage = state == "staged" or state == "partial"
  end

  local args = unstage and unstage_args(entry, opts) or stage_args(entry)
  git_async(root, args, function(ok, err)
    if ok or not unstage then
      callback(ok, err)
      return
    end

    git_async(root, unstage_fallback_args(entry), function(rm_ok, rm_err)
      callback(rm_ok, rm_err or err)
    end)
  end)
end

function M.has_any_staged_changes(root)
  local code = git_exit_code(root, { "diff", "--cached", "--quiet" })
  return code == 1
end

function M.has_pending_merge_commit(root)
  return read_git_path(root, "MERGE_HEAD") ~= nil
end

function M.has_unmerged(root)
  local output, err = git_output(root, { "ls-files", "-u", "-z" })
  if not output then
    return false, err
  end
  return output ~= "", nil
end

function M.last_commit_message(root)
  local output, err = git_output(root, { "log", "-1", "--pretty=%B" })
  if not output then
    return nil, err
  end
  return vim.trim(output), nil
end

local function write_temp_lines(lines)
  local tmp = vim.fn.tempname()
  local ok, write_err = pcall(vim.fn.writefile, lines, tmp)
  if not ok then
    return nil, tostring(write_err)
  end
  return tmp, nil
end

-- Write `value` byte for byte: writefile() of split lines would add a final
-- newline the text may not have.
local function write_raw(path, value)
  local file, open_err = io.open(path, "wb")
  if not file then
    return false, tostring(open_err)
  end
  local ok, write_err = file:write(value)
  file:close()
  if not ok then
    return false, tostring(write_err)
  end
  return true, nil
end

function M.commit(root, message, opts)
  opts = opts or {}
  message = message or ""
  if vim.trim(message) == "" then
    return false, "commit message cannot be empty"
  end
  local unmerged, unmerged_err = M.has_unmerged(root)
  if unmerged_err then
    return false, unmerged_err
  elseif unmerged then
    return false, "merge conflicts must be resolved before committing"
  end
  if opts.amend then
    if not has_head(root) then
      return false, "cannot amend before the first commit"
    end
  elseif not M.has_any_staged_changes(root) and not M.has_pending_merge_commit(root) then
    return false, "no staged changes to commit"
  end

  local tmp, write_err = write_temp_lines(vim.split(message, "\n", { plain = true }))
  if not tmp then
    return false, write_err
  end

  local args = { "commit" }
  if opts.amend then
    args[#args + 1] = "--amend"
  end
  args[#args + 1] = "-F"
  args[#args + 1] = tmp
  local _, err = git_output(root, args)
  pcall(os.remove, tmp)
  return err == nil, err
end

local function index_mode(root, path)
  local output = git_output(root, { "ls-files", "-s", "--", path })
  if output and output ~= "" then
    local mode = output:match("^(%d+)%s")
    if mode and mode ~= "" then
      return mode
    end
  end

  local stat = (vim.uv or vim.loop).fs_stat(abs_path(root, path))
  if stat and stat.mode and (stat.mode % 128) >= 64 then
    return "100755"
  end
  return "100644"
end

function M.write_index(root, path, value)
  if value == nil then
    local _, err = git_output(root, { "update-index", "--force-remove", "--", path })
    return err == nil, err
  end

  local tmp = vim.fn.tempname()
  local written, write_err = write_raw(tmp, value)
  if not written then
    pcall(os.remove, tmp)
    return false, write_err
  end

  local hash, hash_err = git_output(root, { "hash-object", "-w", tmp })
  pcall(os.remove, tmp)
  if not hash then
    return false, hash_err
  end
  hash = vim.trim(hash)

  local mode = index_mode(root, path)
  local _, update_err = git_output(root, { "update-index", "--add", "--cacheinfo", mode .. "," .. hash .. "," .. path })
  if update_err then
    return false, update_err
  end
  return true, nil
end

function M.write_worktree(root, path, value, use_buffer)
  invalidate_snapshots()
  local full_path = abs_path(root, path)
  if use_buffer ~= false then
    local bufnr = find_loaded_buffer(full_path)
    if bufnr then
      local was_modifiable = vim.api.nvim_get_option_value("modifiable", { buf = bufnr })
      if not was_modifiable then
        local mod_ok, mod_err = pcall(vim.api.nvim_set_option_value, "modifiable", true, { buf = bufnr })
        if not mod_ok then
          return false, tostring(mod_err)
        end
      end
      local lines, format = text.decode(value or "")
      local ok, err = pcall(vim.api.nvim_buf_set_lines, bufnr, 0, -1, false, lines)
      if ok and value ~= nil then
        -- Keep the buffer's own writes in the format just stored.
        pcall(vim.api.nvim_set_option_value, "endofline", format.eol, { buf = bufnr })
        pcall(vim.api.nvim_set_option_value, "bomb", format.bom, { buf = bufnr })
        if format.line_ending then
          pcall(vim.api.nvim_set_option_value, "fileformat",
            format.line_ending == "crlf" and "dos" or "unix", { buf = bufnr })
        end
      end
      if not was_modifiable then
        pcall(vim.api.nvim_set_option_value, "modifiable", false, { buf = bufnr })
      end
      if not ok then
        return false, tostring(err)
      end
      if value == nil then
        if vim.fn.filereadable(full_path) == 1 then
          local remove_ok, remove_err = os.remove(full_path)
          if not remove_ok then
            return false, remove_err
          end
        end
      else
        vim.fn.mkdir(vim.fn.fnamemodify(full_path, ":h"), "p")
        local write_ok, write_err = write_raw(full_path, value)
        if not write_ok then
          return false, write_err
        end
      end
      pcall(vim.api.nvim_set_option_value, "modified", false, { buf = bufnr })
      return true, nil
    end
  end

  if value == nil then
    if vim.fn.filereadable(full_path) == 1 then
      local ok, err = os.remove(full_path)
      if not ok then
        return false, err
      end
    end
    return true, nil
  end

  vim.fn.mkdir(vim.fn.fnamemodify(full_path, ":h"), "p")
  return write_raw(full_path, value)
end

M._private = {
  parse_raw = parse_raw,
  discover_root = discover_root,
  split_char = split_char,
}

-- Worktree/buffer readers the jj backend reuses (the working copy is plain
-- files in both systems).
M._shared = {
  finish_scan = finish_scan,
  scan_queue_opts = scan_queue_opts,
  abs_path = abs_path,
  normalize_path = normalize_path,
  read_worktree = read_worktree,
  read_worktree_raw = read_worktree_raw,
  read_worktree_symlink = read_worktree_symlink,
  find_loaded_buffer = find_loaded_buffer,
  has_modified_loaded_buffer = has_modified_loaded_buffer,
  entry_uses_modified_buffer = entry_uses_modified_buffer,
  worktree_mode = worktree_mode,
}

return M
