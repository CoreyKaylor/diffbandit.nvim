local pending = require("diffbandit.util.pending")

local M = {}

-- opts.env: extra environment variables; opts.cwd: working directory
-- (vim.system only).
function M.run(cmd, opts)
  if vim.system then
    local result = vim.system(cmd, {
      text = false,
      env = opts and opts.env or nil,
      cwd = opts and opts.cwd or nil,
    }):wait()
    if result.code ~= 0 then
      return nil, vim.trim(result.stderr or result.stdout or "")
    end
    return result.stdout or "", nil
  end

  local output = vim.fn.system(cmd)
  local code = vim.v.shell_error
  if code ~= 0 then
    return nil, vim.trim(output or "")
  end
  return output or "", nil
end

-- Runs independent commands concurrently and waits for all of them, so the
-- wall time is the slowest command instead of the sum. Results line up with
-- cmds: { output, err } with run()'s convention (output nil on failure). A
-- false/nil entry in cmds yields an empty result slot.
function M.run_many(cmds)
  local results = {}
  local count = table.maxn(cmds)
  if not vim.system then
    for index = 1, count do
      if cmds[index] then
        local output, err = M.run(cmds[index])
        results[index] = { output, err }
      else
        results[index] = {}
      end
    end
    return results
  end
  local handles = {}
  for index = 1, count do
    if cmds[index] then
      local ok, handle = pcall(vim.system, cmds[index], { text = false })
      handles[index] = ok and handle or { spawn_error = tostring(handle) }
    end
  end
  for index = 1, count do
    local handle = handles[index]
    if not handle then
      results[index] = {}
    elseif handle.spawn_error then
      results[index] = { nil, handle.spawn_error }
    else
      local result = handle:wait()
      if result.code ~= 0 then
        results[index] = { nil, vim.trim(result.stderr or result.stdout or "") }
      else
        results[index] = { result.stdout or "", nil }
      end
    end
  end
  return results
end

function M.run_async(cmd, callback)
  if vim.system then
    local token = pending.begin("process")
    local ok, spawn_err = pcall(vim.system, cmd, { text = false }, function(result)
      local err
      if result.code ~= 0 then
        err = vim.trim(result.stderr or result.stdout or "")
      end
      vim.schedule(function()
        pending.done(token)
        callback(result.code == 0, err, result.stdout or "")
      end)
    end)
    if not ok then
      pending.done(token)
      error(spawn_err, 0)
    end
    return true
  end
  return false
end

-- run_many() without waiting: callback(results) runs on the main loop once
-- every command has finished. opts: { cwd, env } for all of them.
function M.run_many_async(cmds, callback, opts)
  local system_opts = vim.tbl_extend("force", { text = false }, opts or {})
  local results, remaining = {}, 1
  local token = pending.begin("process")
  local function finish()
    remaining = remaining - 1
    if remaining == 0 then
      vim.schedule(function()
        pending.done(token)
        callback(results)
      end)
    end
  end
  for index = 1, table.maxn(cmds) do
    results[index] = {}
    if cmds[index] then
      remaining = remaining + 1
      local ok, spawn_err = pcall(vim.system, cmds[index], system_opts, function(result)
        if result.code == 0 then
          results[index] = { result.stdout or "", nil }
        else
          local message = vim.trim(result.stderr or "")
          results[index] = { nil, message ~= "" and message or "command failed" }
        end
        finish()
      end)
      if not ok then
        results[index] = { nil, tostring(spawn_err) }
        finish()
      end
    end
  end
  finish()
end

-- Short text that changes when the file is written, replaced, or removed.
function M.stat_key(stat)
  if not stat then
    return "-"
  end
  return string.format("%d.%d:%d:%s", stat.mtime.sec, stat.mtime.nsec, stat.size, tostring(stat.ino))
end

-- Stat many paths with a few requests in flight at a time, off the main loop.
-- callback(text, keys) gets one stat_key() per path, in order, also joined
-- into lines.
function M.stat_many_async(paths, callback)
  local uv = vim.uv or vim.loop
  local keys, next_index, active = {}, 1, 0
  local token = pending.begin("stat")
  local function pump()
    while active < 16 and next_index <= #paths do
      local index = next_index
      next_index = next_index + 1
      active = active + 1
      uv.fs_lstat(paths[index], function(_, stat)
        keys[index] = M.stat_key(stat)
        active = active - 1
        pump()
      end)
    end
    if active == 0 and token then
      local done = token
      token = nil
      vim.schedule(function()
        pending.done(done)
        callback(table.concat(keys, "\n"), keys)
      end)
    end
  end
  pump()
end

function M.run_exit_code(cmd, opts)
  if vim.system then
    local result = vim.system(cmd, { text = true, cwd = opts and opts.cwd or nil }):wait()
    return result.code, result.stdout or "", result.stderr or ""
  end

  local output = vim.fn.system(cmd)
  return vim.v.shell_error, output or "", ""
end

function M.run_raw_async(cmd, callback)
  if vim.system then
    local token = pending.begin("process")
    local ok, spawn_err = pcall(vim.system, cmd, { text = false }, function(result)
      vim.schedule(function()
        pending.done(token)
        callback(result.code or 0, result.stdout or "", result.stderr or "")
      end)
    end)
    if not ok then
      pending.done(token)
      error(spawn_err, 0)
    end
    return
  end
  local output = vim.fn.system(cmd)
  local code = vim.v.shell_error
  vim.schedule(function()
    callback(code, output or "", "")
  end)
end

return M
