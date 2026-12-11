-- Shared file-queue helpers for Session, Merge, and CommitPanel hosts.
local nvim = require("diffbandit.util.nvim")
local pending = require("diffbandit.util.pending")
local diff_document = require("diffbandit.diff.document")
local document = require("diffbandit.util.document")
local M = {}

function M.load_sources(host, index, step)
  local queue = host and host.file_queue
  if not queue or type(queue.load) ~= "function" then
    return nil, nil, "no file queue configured"
  end

  local count = #(queue.entries or {})
  local current = index
  while current >= 1 and current <= count do
    local loaded, err = queue.load(current)
    if loaded and loaded.left and loaded.right then
      -- Return the cache entry as-is so a document model on it survives.
      return loaded, current, nil
    end
    nvim.notify_warn("skipping " .. tostring(err or "unreadable git file"))
    current = current + step
  end

  return nil, nil, "no readable changed file"
end

function M.set_index(host, index)
  if not host then
    return
  end
  host.file_queue_index = index
  if host.file_queue then
    host.file_queue.index = index
  end
  if host.panel then
    -- Keep the panel's open-file marker on the file being shown.
    require("diffbandit.panel").sync_current(host)
  end
end

function M.current_index(host)
  local queue = host and host.file_queue
  if not queue then
    return nil
  end
  return host.file_queue_index or queue.index or 1
end

function M.current_entry(host)
  local queue = host and host.file_queue
  if not queue then
    return nil
  end
  return queue.entries and queue.entries[M.current_index(host)]
end

local function collect_prefetch_neighbors(host, queue, center)
  local count = #(queue.entries or {})
  local seen = { [center] = true }
  local neighbors = {}
  local function add(idx)
    if idx and idx >= 1 and idx <= count and not seen[idx] then
      seen[idx] = true
      neighbors[#neighbors + 1] = idx
    end
  end

  -- When the file panel is visible (tree or grouped order), prioritize
  -- neighbors in panel display order so pressing `j`/`k` in the panel hits
  -- preloaded entries immediately.
  local rows = host.panel and host.panel.visible and host.panel.rows or nil
  if rows and #rows > 0 then
    local file_indices = {}
    local pos = nil
    for _, row in ipairs(rows) do
      if row.type == "file" and row.index then
        file_indices[#file_indices + 1] = row.index
        if row.index == center and not pos then
          pos = #file_indices
        end
      end
    end
    if pos then
      add(file_indices[pos + 1])
      add(file_indices[pos - 1])
      add(file_indices[pos + 2])
    elseif center == 0 then
      add(file_indices[1])
      add(file_indices[2])
      add(file_indices[3])
    end
  end

  -- Always include raw queue neighbors (for `]f`/`[f`) as well, next file first.
  if center == 0 then
    add(1)
    add(2)
    add(3)
  else
    add(center + 1)
    add(center - 1)
    add(center + 2)
  end
  return neighbors
end

function M.prefetch_neighbors(host, index, delay)
  local queue = host and host.file_queue
  if not queue or type(queue.load) ~= "function" then
    return
  end
  host.prefetch_token = (host.prefetch_token or 0) + 1
  local token = host.prefetch_token
  local pending_token = pending.begin("prefetch")
  vim.defer_fn(function()
    pending.done(pending_token)
    if host.disposed or host.prefetch_token ~= token then
      return
    end
    local center = index or M.current_index(host) or 1
    local neighbors = collect_prefetch_neighbors(host, queue, center)
    local i = 1
    local function prefetch_one()
      if host.disposed or host.prefetch_token ~= token then
        return
      end
      local neighbor = neighbors[i]
      while neighbor do
        i = i + 1
        local cached = queue.source_cache and queue.source_cache[neighbor]
        if not (cached and cached.document and cached.document.view) then
          break
        end
        neighbor = neighbors[i]
      end
      if not neighbor then
        return
      end
      pcall(queue.load, neighbor)
      local loaded = queue.source_cache and queue.source_cache[neighbor]
      if loaded and loaded.left and loaded.right then
        pcall(diff_document.get_or_build, loaded, host.config, { store = loaded })
        document.warm_syntax(loaded.left.filetype)
        document.warm_syntax(loaded.right.filetype)
      end
      if neighbors[i] then
        vim.schedule(prefetch_one)
      end
    end
    prefetch_one()
  end, delay or 20)
end

return M
