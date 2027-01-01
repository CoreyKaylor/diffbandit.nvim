-- Fixtures shared by the live reload specs (42, 43, 44). Cases run one after
-- another and report together, so one failure does not hide the rest.
local M = {}

local uv = vim.uv

function M.new(name)
  local api = require("diffbandit")
  local live = require("diffbandit.host.live")
  local state = require("diffbandit.state")
  local saved_config = state._config
  local dir = uv.fs_realpath(vim.fn.fnamemodify(vim.fn.tempname(), ":h")) .. "/" .. name
  vim.fn.mkdir(dir, "p")
  local t = { api = api, live = live, dir = dir, messages = {} }
  local failures = {}

  function t.write(path, value)
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
    local file = assert(io.open(path, "wb"))
    file:write(type(value) == "table" and table.concat(value, "\n") .. "\n" or value)
    file:close()
  end

  function t.git(root, ...)
    local cmd = { "git", "-C", root, "-c", "user.name=t", "-c", "user.email=t@example.com", ... }
    local result = vim.system(cmd, { text = true }):wait()
    assert(result.code == 0, table.concat(cmd, " ") .. ": " .. (result.stderr or ""))
    return vim.trim(result.stdout)
  end

  function t.jj(root, ...)
    local cmd = { "jj", "--config", "user.name=t", "--config", "user.email=t@example.com", ... }
    local result = vim.system(cmd, { cwd = root, text = true }):wait()
    assert(result.code == 0, result.stderr)
    return result.stdout
  end

  function t.repo(repo_name, files)
    local root = dir .. "/" .. repo_name
    vim.fn.mkdir(root, "p")
    t.git(root, "init", "-q", "-b", "main")
    for path, value in pairs(files) do
      t.write(root .. "/" .. path, value)
    end
    t.git(root, "add", ".")
    t.git(root, "commit", "-qm", "base")
    return root
  end

  function t.eq(actual, expected, message)
    if not vim.deep_equal(actual, expected) then
      error(string.format("%s: expected %s, got %s", message, vim.inspect(expected), vim.inspect(actual)), 2)
    end
  end

  -- Scans are spaced by what the last one cost, so a busy machine can take many
  -- seconds to show a change.
  function t.wait(message, condition, timeout)
    if not vim.wait(timeout or 20000, condition, 10) then
      error(message .. " " .. vim.inspect(live.status()), 2)
    end
  end

  function t.settle()
    t.wait("live reload settles", function()
      local status = live.status()
      return status == nil or not status.busy
    end)
  end

  function t.text(buf)
    return (table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "|"):gsub("|+$", ""))
  end

  function t.names(host)
    return table.concat(vim.tbl_map(function(entry) return entry.path end, host.file_queue.entries), ",")
  end

  -- Hold reloads back as Insert mode does, run fn, then let them through.
  function t.in_insert_mode(fn)
    local original = vim.api.nvim_get_mode
    vim.api.nvim_get_mode = function() return { mode = "i", blocking = false } end
    local ok, err = pcall(fn)
    vim.api.nvim_get_mode = original
    vim.api.nvim_exec_autocmds("ModeChanged", {})
    assert(ok, err)
  end

  function t.enable(config)
    api.setup(vim.tbl_deep_extend("force",
      { live_reload = { enabled = true, debounce_ms = 20, fallback_interval_ms = 0 } }, config or {}))
  end

  function t.case(case_name, fn)
    t.messages = {}
    local notify = vim.notify
    vim.notify = function(message) t.messages[#t.messages + 1] = tostring(message) end
    t.enable()
    local opened
    local ok, err = xpcall(function()
      fn(function(host, open_err)
        opened = assert(host, open_err)
        t.settle()
        return opened
      end)
    end, debug.traceback)
    vim.notify = notify
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].buftype == "" then
        vim.bo[buf].modified = false
      end
    end
    if opened and not opened.disposed then
      pcall(opened.close, opened)
    end
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_get_name(buf):sub(1, #dir) == dir then
        vim.cmd("silent! bwipeout! " .. buf)
      end
    end
    if not ok then
      failures[#failures + 1] = case_name .. ": " .. err
    end
  end

  function t.finish()
    api.setup({})
    state._config = saved_config
    vim.fn.delete(dir, "rf")
    if #failures > 0 then
      error(#failures .. " live reload cases failed\n" .. table.concat(failures, "\n\n"), 0)
    end
  end

  return t
end

return M
