-- Cached hunks/view/paths. Store hits still compare content identity because
-- git source_cache tables are mutated in place by refresh_source_from_editable.

local diff = require("diffbandit.diff")
local moved = require("diffbandit.diff.moved")
local view_builder = require("diffbandit.diff.view")
local connector = require("diffbandit.connector")

local M = {}

local LRU_CAP = 8

local function is_binary_source(source)
  return source ~= nil and (
    source.binary_hex == true
    or source.git_binary_hex == true
    or source.binary_hidden == true
    or source.git_binary_hidden == true
  )
end

local function diff_key(diff_opts, binary)
  if binary then
    return "bin"
  end
  diff_opts = diff_opts or {}
  local mb = moved.normalize_opts(diff_opts.moved_blocks)
  local mkey = mb.enabled
    and string.format("m1:%d:%d:%d:%d:%.2f", mb.min_lines, mb.min_non_trivial,
      mb.ignore_indent and 1 or 0, mb.detect_fuzzy and 1 or 0, mb.fuzzy_threshold)
    or "m0"
  return (diff_opts.ignore_whitespace and "iw" or "w") .. "|" .. mkey
end

local function digest_source(source)
  if not source then
    return "1:0:" .. vim.fn.sha256("")
  end
  local value = source.text
  if value == nil then
    value = table.concat(source.lines or {}, "\n")
  end
  local eol = source.eol ~= false and "1" or "0"
  return eol .. ":" .. tostring(#value) .. ":" .. vim.fn.sha256(value)
end

-- Content-based identity. Editable buffers are refreshed into `source.text`
-- before lookup, so omitting `b:changedtick` preserves prefetched document
-- models when `acquire_buffer` loads an unmodified file for the first time.
function M.identity_key(sources, config)
  local left = sources and sources.left or {}
  local right = sources and sources.right or {}
  local binary = is_binary_source(left) or is_binary_source(right)
  return table.concat({
    diff_key((config or {}).diff, binary),
    digest_source(left),
    digest_source(right),
  }, "|")
end

function M.new_lru(cap)
  return {
    cap = cap or LRU_CAP,
    keys = {},
    map = {},
  }
end

local function lru_touch(lru, key)
  local keys = lru.keys
  for i = 1, #keys do
    if keys[i] == key then
      table.remove(keys, i)
      break
    end
  end
  keys[#keys + 1] = key
end

function M.lru_get(lru, key)
  if not lru or not key then
    return nil
  end
  local model = lru.map[key]
  if model then
    lru_touch(lru, key)
  end
  return model
end

function M.lru_put(lru, key, model)
  if not lru or not key or not model then
    return
  end
  if lru.map[key] then
    lru_touch(lru, key)
  else
    while #lru.keys >= lru.cap do
      local old = table.remove(lru.keys, 1)
      lru.map[old] = nil
    end
    lru.keys[#lru.keys + 1] = key
  end
  lru.map[key] = model
end

local function model_valid(model, dkey)
  return model
    and model.diff_key == dkey
    and type(model.hunks) == "table"
    and type(model.view) == "table"
end

local function ensure_base_paths(model)
  if model and not model.base_paths and model.view then
    model.base_paths = connector.compute_paths(model.view.chunks, model.view.line_meta)
  end
  return model
end

local function hit(model)
  ensure_base_paths(model)
  model.cache_hit = true
  return model, nil
end

-- Session.start often gets a {left, right} wrapper; find the cache entry by
-- source-table pointer so .document is not dropped.
function M.resolve_store(host, sources)
  if not sources then
    return nil
  end
  if sources.document then
    return sources
  end
  local queue = host and host.file_queue
  local cache = queue and queue.source_cache
  if not cache then
    return sources
  end
  local index = host.file_queue_index or queue.index or 1
  local cached = cache[index]
  if cached and cached.left == sources.left and cached.right == sources.right then
    return cached
  end
  for _, entry in pairs(cache) do
    if entry and entry.left == sources.left and entry.right == sources.right then
      return entry
    end
  end
  return sources
end

function M.same_identity(host, sources, config)
  if not host or not host.document_identity or not sources then
    return false
  end
  return host.document_identity == M.identity_key(sources, config or host.config)
end

function M.get_or_build(sources, config, opts)
  opts = opts or {}
  if not sources or not sources.left or not sources.right then
    return nil, "missing sources"
  end
  config = config or {}
  local binary = is_binary_source(sources.left) or is_binary_source(sources.right)
  local dkey = diff_key(config.diff, binary)
  local store = opts.store or sources
  local lru = opts.lru
  local identity = M.identity_key(sources, config)

  local attached = store.document
  if attached and (not model_valid(attached, dkey) or attached.identity ~= identity) then
    store.document = nil
    attached = nil
  end
  if attached then
    return hit(attached)
  end

  if lru then
    local cached = M.lru_get(lru, identity)
    if model_valid(cached, dkey) then
      store.document = cached
      return hit(cached)
    end
  end

  local left_lines = sources.left.lines or {}
  local right_lines = sources.right.lines or {}
  local hunks, err
  if binary then
    hunks, err = diff.compute_aligned_hunks(left_lines, right_lines)
  else
    hunks, err = diff.compute_hunks_from_lines(left_lines, right_lines, config.diff or {},
      { left = sources.left.eol, right = sources.right.eol })
  end
  if err then
    return nil, err
  end
  if type(hunks) ~= "table" then
    hunks = {}
  end
  local moves = {}
  if not binary then
    local mb_opts = moved.normalize_opts((config.diff or {}).moved_blocks)
    if mb_opts.enabled then
      moves = moved.detect(left_lines, right_lines, hunks, mb_opts, {
        left_text = sources.left.text,
        right_text = sources.right.text,
        ignore_whitespace = (config.diff or {}).ignore_whitespace == true,
      })
    end
  end
  local view = view_builder.build(left_lines, right_lines, hunks, config)
  local model = {
    hunks = hunks,
    moves = moves,
    move_index = moved.index(moves),
    view = view,
    diff_key = dkey,
    identity = identity,
    cache_hit = false,
  }
  ensure_base_paths(model)
  store.document = model
  if lru then
    M.lru_put(lru, identity, model)
  end
  return model, nil
end

return M
