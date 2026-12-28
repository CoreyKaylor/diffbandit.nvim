-- Pure-LuaJIT lockfile parsers and Dependency Delta View formatter.
--
-- Mirrors `crates/diffbandit-diff/src/structured/lockfile.rs` with zero
-- external dependencies: Cargo.lock, uv.lock, poetry.lock, package-lock.json,
-- pnpm-lock.yaml, yarn.lock, and go.sum.

local M = {}

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function unquote(s)
  local t = trim(s or "")
  local q1, q2 = t:sub(1, 1), t:sub(-1)
  if (q1 == '"' and q2 == '"') or (q1 == "'" and q2 == "'") then
    return t:sub(2, -2)
  end
  return t
end

local function insert_pkg(map, name, entry)
  if not name or name == "" then
    return
  end
  local list = map[name]
  if not list then
    list = {}
    map[name] = list
  end
  for _, e in ipairs(list) do
    if e.version == entry.version and e.source == entry.source and e.checksum == entry.checksum then
      return
    end
  end
  list[#list + 1] = entry
  table.sort(list, function(a, b)
    if a.version ~= b.version then return a.version < b.version end
    if a.source ~= b.source then return a.source < b.source end
    return a.checksum < b.checksum
  end)
end

function M.parse_toml_lockfile(src)
  local map = {}
  local in_pkg = false
  local name, version, source, checksum = "", "", "", ""
  local function flush()
    if name ~= "" then
      insert_pkg(map, name, { version = version, source = source, checksum = checksum })
    end
    name, version, source, checksum = "", "", "", ""
  end
  for raw in (src .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    local t = trim(raw)
    if t ~= "" and t:sub(1, 1) ~= "#" then
      if t == "[[package]]" then
        flush()
        in_pkg = true
      elseif t:sub(1, 1) == "[" then
        if t:sub(1, 9) ~= "[package." then
          flush()
          in_pkg = false
        end
      elseif in_pkg then
        local eq = t:find("=", 1, true)
        if eq then
          local k = trim(t:sub(1, eq - 1))
          local v = unquote(t:sub(eq + 1))
          if k == "name" and name == "" then name = v
          elseif k == "version" and version == "" then version = v
          elseif k == "source" and source == "" then source = v
          elseif k == "checksum" and checksum == "" then checksum = v
          end
        end
      end
    end
  end
  flush()
  return map
end

function M.parse_package_lock_json(src)
  if trim(src) == "" then
    return {}
  end
  local ok, obj = pcall(vim.json.decode, src)
  if not ok or type(obj) ~= "table" then
    return nil
  end
  local map = {}
  if type(obj.packages) == "table" then
    for k, v in pairs(obj.packages) do
      if k ~= "" and type(v) == "table" then
        local name = type(v.name) == "string" and v.name or k:match(".*node_modules/(.+)$") or k
        insert_pkg(map, name, {
          version = type(v.version) == "string" and v.version or "",
          source = type(v.resolved) == "string" and v.resolved or "",
          checksum = type(v.integrity) == "string" and v.integrity or "",
        })
      end
    end
    return map
  end
  local function walk_v1(deps)
    if type(deps) ~= "table" then return end
    for name, v in pairs(deps) do
      if type(v) == "table" then
        insert_pkg(map, name, {
          version = type(v.version) == "string" and v.version or "",
          source = type(v.resolved) == "string" and v.resolved or "",
          checksum = type(v.integrity) == "string" and v.integrity or "",
        })
        if type(v.dependencies) == "table" then
          walk_v1(v.dependencies)
        end
      end
    end
  end
  walk_v1(obj.dependencies)
  return map
end

function M.parse_pnpm_lock_yaml(src)
  local map = {}
  local in_pkgs = false
  local cur_name, cur_ver, cur_hash = "", "", ""
  local function flush()
    if cur_name ~= "" then
      insert_pkg(map, cur_name, { version = cur_ver, source = "", checksum = cur_hash })
    end
    cur_name, cur_ver, cur_hash = "", "", ""
  end
  for raw in (src .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    local indent = #(raw:match("^( *)") or "")
    local t = trim(raw)
    if t ~= "" and t:sub(1, 1) ~= "#" then
      if indent == 0 then
        flush()
        in_pkgs = (t == "packages:" or t == "snapshots:")
      elseif in_pkgs then
        if indent == 2 and t:sub(-1) == ":" then
          flush()
          local key = unquote(t:sub(1, -2)):gsub("^/", "")
          local base = key:match("^([^%(]+)") or key
          local name, ver = base:match("^(.+)@([^@]+)$")
          if name and ver then
            cur_name, cur_ver = name, ver
          end
        elseif t:sub(1, 10) == "integrity:" then
          cur_hash = unquote(t:sub(11))
        end
      end
    end
  end
  flush()
  return map
end

function M.parse_yarn_lock(src)
  local map = {}
  local cur_name, cur_ver, cur_src, cur_hash = "", "", "", ""
  local function flush()
    if cur_name ~= "" and cur_ver ~= "" then
      insert_pkg(map, cur_name, { version = cur_ver, source = cur_src, checksum = cur_hash })
    end
    cur_name, cur_ver, cur_src, cur_hash = "", "", "", ""
  end
  for raw in (src .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    local indent = #(raw:match("^( *)") or "")
    local t = trim(raw)
    if t ~= "" and t:sub(1, 1) ~= "#" then
      if indent == 0 and t:sub(-1) == ":" then
        flush()
        local hdr = unquote(t:sub(1, -2))
        if hdr ~= "__metadata" then
          local first = unquote(hdr:match("^([^,]+)") or hdr)
          local name = first:match("^(.+)@[^@]+$")
          if name then cur_name = name end
        end
      elseif cur_name ~= "" then
        if t:sub(1, 8) == "version:" or t:sub(1, 8) == "version " then
          cur_ver = unquote(t:sub(9))
        elseif t:sub(1, 9) == "resolved " then
          cur_src = unquote(t:sub(10))
        elseif t:sub(1, 11) == "resolution:" then
          cur_src = unquote(t:sub(12))
        elseif t:sub(1, 10) == "integrity " then
          cur_hash = unquote(t:sub(11))
        elseif t:sub(1, 9) == "checksum:" then
          cur_hash = unquote(t:sub(10))
        end
      end
    end
  end
  flush()
  return map
end

function M.parse_go_sum(src)
  local map = {}
  for raw in (src .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    local mod, ver, hash = raw:match("^%s*(%S+)%s+(%S+)%s*(%S*)")
    if mod and ver and not ver:match("/go%.mod$") then
      insert_pkg(map, mod, { version = ver, source = "", checksum = hash or "" })
    end
  end
  return map
end

local function parse_semver(v)
  local clean = trim(v or ""):gsub("^v", "")
  local core = clean:match("^([^%-+]+)") or clean
  local a, b, c = core:match("^(%d+)%.(%d+)%.(%d+)")
  if not a then
    a, b = core:match("^(%d+)%.(%d+)")
    c = "0"
  end
  if not a then return nil end
  return tonumber(a), tonumber(b or 0), tonumber(c or 0)
end

local function classify_bump(va, vb)
  local a1, a2, a3 = parse_semver(va)
  local b1, b2, b3 = parse_semver(vb)
  if not a1 or not b1 then return "changed" end
  if b1 < a1 or (b1 == a1 and (b2 < a2 or (b2 == a2 and b3 < a3))) then
    return "downgrade"
  elseif b1 > a1 then
    return "major"
  elseif b2 > a2 then
    return "minor"
  elseif b3 > a3 then
    return "patch"
  end
  return "changed"
end

local function entries_equal(a, b)
  if #a ~= #b then return false end
  for i = 1, #a do
    if a[i].version ~= b[i].version or a[i].source ~= b[i].source or a[i].checksum ~= b[i].checksum then
      return false
    end
  end
  return true
end

local function fmt_versions(list)
  local parts = {}
  for i, e in ipairs(list) do parts[i] = e.version end
  return table.concat(parts, ", ")
end

function M.format_diff(label, left, right)
  local name_set, names = {}, {}
  for k in pairs(left) do if not name_set[k] then name_set[k] = true; names[#names + 1] = k end end
  for k in pairs(right) do if not name_set[k] then name_set[k] = true; names[#names + 1] = k end end
  table.sort(names)

  local hash_only, majors, upgrades, added, removed = {}, {}, {}, {}, {}
  local unchanged = 0
  for _, name in ipairs(names) do
    local a, b = left[name], right[name]
    if a and b then
      if entries_equal(a, b) then
        unchanged = unchanged + 1
      else
        local va, vb = fmt_versions(a), fmt_versions(b)
        if va == vb then
          hash_only[#hash_only + 1] = { name, va, vb }
        elseif #a == 1 and #b == 1 then
          local kind = classify_bump(va, vb)
          if kind == "major" then
            majors[#majors + 1] = { name, va, vb }
          else
            upgrades[#upgrades + 1] = { name, va, vb, "[" .. kind .. "]" }
          end
        else
          upgrades[#upgrades + 1] = { name, va, vb, "[multi]" }
        end
      end
    elseif b then
      added[#added + 1] = { name, fmt_versions(b) }
    elseif a then
      removed[#removed + 1] = { name, fmt_versions(a) }
    end
  end

  local name_w = 12
  for _, list in ipairs({ hash_only, majors, upgrades, added, removed }) do
    for _, item in ipairs(list) do
      if #item[1] > name_w then name_w = #item[1] end
    end
  end
  name_w = math.min(36, name_w)
  local function pad(s)
    if #s >= name_w then return s end
    return s .. string.rep(" ", name_w - #s)
  end

  local ll, rl = {}, {}
  local function push_hdr(title)
    ll[#ll + 1] = title
    rl[#rl + 1] = title
  end

  if #hash_only > 0 then
    push_hdr(string.format("── ⚠ Checksum / Source Changed (same version) (%d) ──", #hash_only))
    for _, it in ipairs(hash_only) do
      ll[#ll + 1] = string.format("  %s  %s  [old hash/source]", pad(it[1]), it[2])
      rl[#rl + 1] = string.format("  %s  %s  [⚠ hash/source changed]", pad(it[1]), it[3])
    end
  end
  if #majors > 0 then
    push_hdr(string.format("── Major Upgrades (%d) ──", #majors))
    for _, it in ipairs(majors) do
      ll[#ll + 1] = string.format("  %s  %s", pad(it[1]), it[2])
      rl[#rl + 1] = string.format("  %s  %s  [MAJOR]", pad(it[1]), it[3])
    end
  end
  if #upgrades > 0 then
    push_hdr(string.format("── Upgraded / Changed (%d) ──", #upgrades))
    for _, it in ipairs(upgrades) do
      ll[#ll + 1] = string.format("  %s  %s", pad(it[1]), it[2])
      rl[#rl + 1] = string.format("  %s  %s  %s", pad(it[1]), it[3], it[4])
    end
  end
  if #added > 0 then
    push_hdr(string.format("── Added (%d) ──", #added))
    for _, it in ipairs(added) do
      rl[#rl + 1] = string.format("  %s  %s  [+new]", pad(it[1]), it[2])
    end
  end
  if #removed > 0 then
    push_hdr(string.format("── Removed (%d) ──", #removed))
    for _, it in ipairs(removed) do
      ll[#ll + 1] = string.format("  %s  %s", pad(it[1]), it[2])
    end
  end
  push_hdr(string.format("── Unchanged: %d packages ──", unchanged))

  local parts = {}
  local up_n = #majors + #upgrades
  if up_n > 0 then parts[#parts + 1] = "↑" .. up_n end
  if #added > 0 then parts[#parts + 1] = "+" .. #added end
  if #removed > 0 then parts[#parts + 1] = "-" .. #removed end
  if #hash_only > 0 then parts[#parts + 1] = "⚠" .. #hash_only end
  local summary = #parts == 0
    and string.format("%s · no package changes (%d unchanged)", label, unchanged)
    or (label .. " · " .. table.concat(parts, " "))

  return table.concat(ll, "\n") .. "\n", table.concat(rl, "\n") .. "\n", summary
end

return M
