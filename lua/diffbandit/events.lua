-- Shared emission + curated snapshot helpers for the integration surface.
--
-- The three hosts (diff / merge / folder) emit the same User autocmds and
-- expose the same curated snapshot shape, so the event + snapshot logic lives
-- here rather than being duplicated per host.
--
-- The snapshot is always a freshly built, function-free table: integrators
-- mutate it freely without touching live host state (no live references, no
-- full deepcopy of the host with its metatables and namespaces).
local M = {}

function M.emit(event_name, data)
  vim.api.nvim_exec_autocmds("User", { pattern = event_name, data = data })
end

local function file_entries(queue)
  local entries = (queue and queue.entries) or {}
  local files = {}
  for i = 1, #entries do
    files[i] = { path = entries[i].path, old_path = entries[i].old_path }
  end
  return files
end

-- Curated, JSON-safe, function-free snapshot (plan §5). Kind-specific fields
-- are populated from whatever the host carries; the rest stay nil.
function M.snapshot(host)
  local queue = host.file_queue
  local has_queue = queue ~= nil
  return {
    id = host.id,
    tabpage = host.tabpage,
    kind = host.kind,
    vcs = has_queue and queue.vcs or nil,
    git_root = has_queue and queue.root or host.root or nil,
    -- diff (and folder panes)
    left_buf = host.left_buf,
    right_buf = host.right_buf,
    left_path = host.left and host.left.path,
    right_path = host.right and host.right.path,
    left_relpath = host.left and host.left.git_relpath or nil,
    right_relpath = host.right and host.right.git_relpath or nil,
    left_editable = host.left ~= nil and host.left.editable ~= nil,
    right_editable = host.right ~= nil and host.right.editable ~= nil,
    -- merge
    local_buf = host.local_buf,
    remote_buf = host.remote_buf,
    result_buf = host.result_buf,
    path = host.path,
    -- folder
    title = host.title,
    left_root = host.left_root,
    right_root = host.right_root,
    -- file queue (when present)
    file_index = has_queue and (host.file_queue_index or queue.index) or nil,
    file_count = has_queue and #(queue.entries or {}) or nil,
    files = has_queue and file_entries(queue) or nil,
  }
end

-- DiffBanditSessionClose carries only identity: a disposed host is no longer
-- readable through get_session().
function M.close_data(host)
  return {
    tabpage = host.tabpage,
    id = host.id,
    kind = host.kind,
  }
end

-- DiffBanditFileChanged carries the queue entry the host just moved to.
function M.file_data(host)
  local queue = host.file_queue
  local index = host.file_queue_index or (queue and queue.index)
  local entry = queue and queue.entries and queue.entries[index]
  return {
    tabpage = host.tabpage,
    id = host.id,
    kind = "diff",
    path = entry and entry.path or nil,
    old_path = entry and entry.old_path or nil,
    index = index,
    file_count = queue and #(queue.entries or {}) or 0,
  }
end

return M
