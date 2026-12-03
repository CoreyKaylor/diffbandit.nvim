-- Shared emission + curated snapshot helpers for the integration surface.
--
-- The three hosts (diff / merge / folder) emit the same User autocmds and
-- expose the same curated snapshot shape, so the event + snapshot logic lives
-- here rather than being duplicated per host.
--
-- The snapshot is always a freshly built, function-free table: integrators
-- mutate it freely without touching live host state (no live references, no
-- full deepcopy of the host with its metatables and namespaces).
local document = require("diffbandit.util.document")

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

-- The file-queue view shared by snapshot(), queue_data(), and
-- get_session_files(): nil when the host has no queue.
function M.files_data(host)
  local queue = host.file_queue
  if not queue then
    return nil
  end
  local entries = queue.entries or {}
  local index = host.file_queue_index or queue.index
  return {
    file_index = (index and entries[index] ~= nil) and index or nil,
    file_count = #entries,
    files = file_entries(queue),
  }
end

-- Curated, JSON-safe, function-free snapshot. Kind-specific fields are
-- populated from whatever the host carries; the rest stay nil.
function M.snapshot(host)
  local queue = host.file_queue
  local files = M.files_data(host)
  return {
    id = host.id,
    tabpage = host.tabpage,
    kind = host.kind,
    vcs = queue and queue.vcs or nil,
    git_root = queue and queue.root or host.root or nil,
    -- diff (and folder panes)
    left_buf = host.left_buf,
    right_buf = host.right_buf,
    has_left = host.left_buf ~= nil,
    has_right = host.right_buf ~= nil,
    is_left_editable = host.left ~= nil and host.left.editable ~= nil,
    is_right_editable = host.right ~= nil and host.right.editable ~= nil,
    left_path = host.left and document.normalize_path(host.left.path) or nil,
    right_path = host.right and document.normalize_path(host.right.path) or nil,
    left_relpath = host.left and host.left.git_relpath or nil,
    right_relpath = host.right and host.right.git_relpath or nil,
    -- merge
    local_buf = host.local_buf,
    remote_buf = host.remote_buf,
    result_buf = host.result_buf,
    path = host.path,
    -- folder
    title = host.kind == "folder" and host.title or nil,
    left_root = host.left_root,
    right_root = host.right_root,
    -- file queue (when present)
    file_index = files and files.file_index or nil,
    file_count = files and files.file_count or nil,
    files = files and files.files or nil,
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
-- With an empty queue (the file went away) path and file_index are nil.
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
    file_index = entry and index or nil,
    file_count = queue and #(queue.entries or {}) or 0,
  }
end

-- DiffBanditQueueChanged carries the refreshed queue list.
function M.queue_data(host)
  local files = M.files_data(host)
  return {
    tabpage = host.tabpage,
    id = host.id,
    kind = "diff",
    file_index = files and files.file_index or nil,
    file_count = files and files.file_count or 0,
    files = files and files.files or {},
  }
end

return M
