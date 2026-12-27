-- Memory-bounded LRU cache for decoded RgbaImage buffers and computed
-- DiffAnalysis objects. Explicitly calls `:free()` on eviction so Rust FFI
-- handles release immediately instead of waiting for GC.
local config_mod = require("diffbandit.config")

local M = {}

local DEFAULT_CACHE_MB = 64
local DIFF_CACHE_CAP = 16

local image_lru = {
  bytes = 0,
  keys = {},
  map = {},
}

local diff_lru = {
  keys = {},
  map = {},
}

local function budget_bytes(config)
  local mb = tonumber(config_mod.section(config, "ui", "image").cache_mb) or DEFAULT_CACHE_MB
  return math.max(8, mb) * 1024 * 1024
end

local function touch(list, key)
  for i = 1, #list do
    if list[i] == key then
      table.remove(list, i)
      break
    end
  end
  list[#list + 1] = key
end

function M.image_key(source, max_dim)
  if not source then
    return nil
  end
  local cap = tostring(max_dim or 0)
  if type(source.image_bytes) == "string" and #source.image_bytes > 0 then
    local sample = source.image_bytes
    local hash = vim.fn.sha256(sample)
    return "b:" .. cap .. ":" .. tostring(#sample) .. ":" .. hash
  end
  if type(source.image_path) == "string" and source.image_path ~= "" then
    local uv = vim.uv or vim.loop
    local st = uv.fs_stat(source.image_path)
    if st then
      local mt = st.mtime or {}
      return string.format("f:%s:%s:%d:%d.%d", cap, source.image_path, st.size or 0, mt.sec or 0, mt.nsec or 0)
    end
    return "f:" .. cap .. ":" .. source.image_path
  end
  return nil
end

function M.get_image(key)
  if not key then
    return nil
  end
  local entry = image_lru.map[key]
  if entry then
    touch(image_lru.keys, key)
  end
  return entry
end

function M.put_image(key, img, config)
  if not (key and img) then
    return
  end
  local limit = budget_bytes(config)
  local sz = tonumber(img.byte_size) or ((img.width or 0) * (img.height or 0) * 4)
  if image_lru.map[key] then
    local old = image_lru.map[key]
    image_lru.bytes = math.max(0, image_lru.bytes - (old.byte_size or 0))
    if old ~= img and old.free then
      pcall(old.free, old)
    end
    touch(image_lru.keys, key)
  else
    image_lru.keys[#image_lru.keys + 1] = key
  end
  image_lru.map[key] = img
  image_lru.bytes = image_lru.bytes + sz

  while image_lru.bytes > limit and #image_lru.keys > 2 do
    local oldest = table.remove(image_lru.keys, 1)
    local evicted = image_lru.map[oldest]
    image_lru.map[oldest] = nil
    if evicted then
      image_lru.bytes = math.max(0, image_lru.bytes - (evicted.byte_size or 0))
      if evicted.free then
        pcall(evicted.free, evicted)
      end
    end
  end
end

function M.get_diff(key)
  if not key then
    return nil
  end
  local entry = diff_lru.map[key]
  if entry then
    touch(diff_lru.keys, key)
  end
  return entry
end

function M.put_diff(key, diff_obj)
  if not (key and diff_obj) then
    return
  end
  if diff_lru.map[key] then
    local old = diff_lru.map[key]
    if old ~= diff_obj and old.free then
      pcall(old.free, old)
    end
    touch(diff_lru.keys, key)
  else
    while #diff_lru.keys >= DIFF_CACHE_CAP do
      local oldest = table.remove(diff_lru.keys, 1)
      local evicted = diff_lru.map[oldest]
      diff_lru.map[oldest] = nil
      if evicted and evicted.free then
        pcall(evicted.free, evicted)
      end
    end
    diff_lru.keys[#diff_lru.keys + 1] = key
  end
  diff_lru.map[key] = diff_obj
end

function M.clear()
  for _, img in pairs(image_lru.map) do
    if img and img.free then
      pcall(img.free, img)
    end
  end
  image_lru.map = {}
  image_lru.keys = {}
  image_lru.bytes = 0
  for _, d in pairs(diff_lru.map) do
    if d and d.free then
      pcall(d.free, d)
    end
  end
  diff_lru.map = {}
  diff_lru.keys = {}
end

function M.stats()
  return {
    images = #image_lru.keys,
    image_bytes = image_lru.bytes,
    diffs = #diff_lru.keys,
  }
end

return M
