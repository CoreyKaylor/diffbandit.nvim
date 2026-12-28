-- Pure-LuaJIT structured data canonicalizers for JSON/JSONC, TOML, YAML, and CSV/TSV.
-- Mirrors `crates/diffbandit-diff/src/structured/{json,toml_yaml,csv}.rs`.

local M = {}

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- ============================================================================
-- JSON / JSONC
-- ============================================================================

local function strip_jsonc(src)
  local out = {}
  local i, n = 1, #src
  local in_str, esc = false, false
  while i <= n do
    local c = src:sub(i, i)
    if in_str then
      out[#out + 1] = c
      if esc then
        esc = false
      elseif c == "\\" then
        esc = true
      elseif c == '"' then
        in_str = false
      end
      i = i + 1
    elseif c == '"' then
      in_str = true
      out[#out + 1] = c
      i = i + 1
    elseif c == "/" and src:sub(i + 1, i + 1) == "/" then
      i = i + 2
      while i <= n and src:sub(i, i) ~= "\n" do i = i + 1 end
    elseif c == "/" and src:sub(i + 1, i + 1) == "*" then
      i = i + 2
      while i < n and src:sub(i, i + 1) ~= "*/" do i = i + 1 end
      i = i + 2
    else
      out[#out + 1] = c
      i = i + 1
    end
  end
  -- Strip trailing commas before ] or }
  return (table.concat(out):gsub(",(%s*[%]}])", "%1"))
end

local function json_type(v)
  if v == vim.NIL or v == nil then return "null" end
  local t = type(v)
  if t == "boolean" then return "bool" end
  if t == "number" then return "number" end
  if t == "string" then return "string" end
  if t == "table" then
    if vim.islist and vim.islist(v) then return "array" end
    return "object"
  end
  return t
end

local function escape_json_str(s)
  return vim.json.encode(s)
end

local function format_json_val(v, peer, indent, out)
  local t = json_type(v)
  local mismatch = peer ~= nil and json_type(peer) ~= t
  if t == "null" then
    out[#out + 1] = "null"
  elseif t == "bool" then
    out[#out + 1] = v and "true" or "false"
  elseif t == "number" then
    out[#out + 1] = tostring(v)
  elseif t == "string" then
    out[#out + 1] = escape_json_str(v)
  elseif t == "array" then
    if #v == 0 then
      out[#out + 1] = "[]"
    else
      out[#out + 1] = "[\n"
      local p_arr = (peer and json_type(peer) == "array") and peer or nil
      for i = 1, #v do
        out[#out + 1] = string.rep(" ", indent + 2)
        format_json_val(v[i], p_arr and p_arr[i] or nil, indent + 2, out)
        if i < #v then out[#out + 1] = "," end
        out[#out + 1] = "\n"
      end
      out[#out + 1] = string.rep(" ", indent) .. "]"
    end
  elseif t == "object" then
    local keys = {}
    for k in pairs(v) do keys[#keys + 1] = tostring(k) end
    if #keys == 0 then
      out[#out + 1] = "{}"
    else
      table.sort(keys)
      local p_obj = (peer and json_type(peer) == "object") and peer or nil
      out[#out + 1] = "{\n"
      for i, k in ipairs(keys) do
        out[#out + 1] = string.rep(" ", indent + 2) .. escape_json_str(k) .. ": "
        format_json_val(v[k], p_obj and p_obj[k] or nil, indent + 2, out)
        if i < #keys then out[#out + 1] = "," end
        out[#out + 1] = "\n"
      end
      out[#out + 1] = string.rep(" ", indent) .. "}"
    end
  end
  if mismatch and t ~= "object" and t ~= "array" then
    out[#out + 1] = "  /* " .. t .. " */"
  end
end

local function extract_top_key_order(src)
  local keys = {}
  for k in src:gmatch('"([^"\\]+)"%s*:') do
    keys[#keys + 1] = k
  end
  return keys
end

local function count_order_diffs(ka, kb)
  local set_a, set_b = {}, {}
  for _, k in ipairs(ka) do set_a[k] = true end
  for _, k in ipairs(kb) do set_b[k] = true end
  local ca, cb = {}, {}
  for _, k in ipairs(ka) do if set_b[k] then ca[#ca + 1] = k end end
  for _, k in ipairs(kb) do if set_a[k] then cb[#cb + 1] = k end end
  local diff = 0
  for i = 1, math.min(#ca, #cb) do
    if ca[i] ~= cb[i] then diff = diff + 1 end
  end
  return diff
end

function M.project_json(left_src, right_src, allow_comments)
  local l_empty, r_empty = trim(left_src) == "", trim(right_src) == ""
  if l_empty and r_empty then return nil end
  local ls = allow_comments and strip_jsonc(left_src) or left_src
  local rs = allow_comments and strip_jsonc(right_src) or right_src
  local lv, rv = nil, nil
  if not l_empty then
    local ok, val = pcall(vim.json.decode, ls)
    if not ok then return nil end
    lv = val
  end
  if not r_empty then
    local ok, val = pcall(vim.json.decode, rs)
    if not ok then return nil end
    rv = val
  end
  local reordered = (not l_empty and not r_empty)
    and count_order_diffs(extract_top_key_order(ls), extract_top_key_order(rs)) or 0
  local lo, ro = {}, {}
  if lv ~= nil then format_json_val(lv, rv, 0, lo); lo[#lo + 1] = "\n" end
  if rv ~= nil then format_json_val(rv, lv, 0, ro); ro[#ro + 1] = "\n" end
  local label = allow_comments and "jsonc" or "json"
  local summary = reordered > 0
    and string.format("%s · %d reordered keys hidden", label, reordered)
    or (label .. " · canonical sorted")
  return table.concat(lo), table.concat(ro), summary, reordered
end

-- ============================================================================
-- TOML & YAML (common subset, sorted canonical output)
-- ============================================================================

local function format_table_node(tbl, indent, out)
  local keys = {}
  for k in pairs(tbl) do keys[#keys + 1] = k end
  table.sort(keys)
  for _, k in ipairs(keys) do
    local v = tbl[k]
    local pad = string.rep(" ", indent)
    if type(v) == "table" and not v.__is_array then
      if next(v) == nil then
        out[#out + 1] = pad .. k .. ": {}\n"
      else
        out[#out + 1] = pad .. k .. ":\n"
        format_table_node(v, indent + 2, out)
      end
    elseif type(v) == "table" and v.__is_array then
      out[#out + 1] = pad .. k .. ": [\n"
      for _, item in ipairs(v) do
        if type(item) == "table" then
          format_table_node(item, indent + 4, out)
          out[#out + 1] = pad .. "  ---\n"
        else
          out[#out + 1] = pad .. "  " .. tostring(item) .. "\n"
        end
      end
      out[#out + 1] = pad .. "]\n"
    else
      out[#out + 1] = pad .. k .. ": " .. tostring(v) .. "\n"
    end
  end
end

local function set_nested(root, path, val)
  local cur = root
  for i = 1, #path - 1 do
    local k = path[i]
    if type(cur[k]) ~= "table" then cur[k] = {} end
    cur = cur[k]
    if cur.__is_array then
      cur = cur[#cur]
    end
  end
  cur[path[#path]] = val
end

local function parse_toml_tree(src)
  local root = {}
  local cur_sec = {}
  local key_order = {}
  for raw in (src .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    local t = trim(raw:gsub("%s+#.*$", ""))
    if t ~= "" and t:sub(1, 1) ~= "#" then
      if t:sub(1, 2) == "[[" and t:sub(-2) == "]]" then
        local sec = trim(t:sub(3, -3))
        local parts = vim.split(sec, ".", { plain = true })
        local cur = root
        for i = 1, #parts - 1 do
          local k = trim(parts[i])
          if type(cur[k]) ~= "table" then cur[k] = {} end
          cur = cur[k]
        end
        local last = trim(parts[#parts])
        if type(cur[last]) ~= "table" then cur[last] = { __is_array = true } end
        cur[last][#cur[last] + 1] = {}
        cur_sec = parts
        key_order[#key_order + 1] = sec
      elseif t:sub(1, 1) == "[" and t:sub(-1) == "]" then
        local sec = trim(t:sub(2, -2))
        cur_sec = vim.split(sec, ".", { plain = true })
        set_nested(root, cur_sec, {})
        key_order[#key_order + 1] = sec
      else
        local eq = t:find("=", 1, true)
        if not eq then return nil end
        local kp = vim.split(trim(t:sub(1, eq - 1)), ".", { plain = true })
        local full = {}
        for _, p in ipairs(cur_sec) do full[#full + 1] = trim(p) end
        for _, p in ipairs(kp) do full[#full + 1] = trim(p) end
        set_nested(root, full, trim(t:sub(eq + 1)))
        key_order[#key_order + 1] = table.concat(full, ".")
      end
    end
  end
  return root, key_order
end

function M.project_toml(left_src, right_src)
  local l_empty, r_empty = trim(left_src) == "", trim(right_src) == ""
  if l_empty and r_empty then return nil end
  local lt, ko_l = nil, {}
  local rt, ko_r = nil, {}
  if not l_empty then
    lt, ko_l = parse_toml_tree(left_src)
    if not lt then return nil end
  end
  if not r_empty then
    rt, ko_r = parse_toml_tree(right_src)
    if not rt then return nil end
  end
  local reordered = count_order_diffs(ko_l, ko_r)
  local lo, ro = {}, {}
  if lt then format_table_node(lt, 0, lo) end
  if rt then format_table_node(rt, 0, ro) end
  local summary = reordered > 0
    and string.format("toml · %d reordered keys hidden", reordered)
    or "toml · canonical sorted"
  return table.concat(lo), table.concat(ro), summary, reordered
end

local function parse_yaml_tree(src)
  local clean = {}
  local key_order = {}
  for raw in (src .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    local no_c = raw:gsub("%s+#.*$", "")
    local t = trim(no_c)
    if t ~= "" and t ~= "---" and t ~= "..." and t:sub(1, 1) ~= "#" then
      if t:match("^<<:") or t:match("^[!&*]") or t:match(":%s+[&*!]") then
        return nil
      end
      local indent = #(no_c:match("^( *)") or "")
      clean[#clean + 1] = { indent = indent, text = t }
    end
  end
  local pos = 1
  local function parse_block(min_indent)
    if pos > #clean or clean[pos].indent < min_indent then return "" end
    local base = clean[pos].indent
    if clean[pos].text == "-" or clean[pos].text:sub(1, 2) == "- " then
      local arr = { __is_array = true }
      while pos <= #clean and clean[pos].indent == base do
        local txt = clean[pos].text
        if txt ~= "-" and txt:sub(1, 2) ~= "- " then return nil end
        pos = pos + 1
        local rest = trim(txt:sub(2))
        if rest == "" then
          arr[#arr + 1] = parse_block(base + 1)
        else
          arr[#arr + 1] = rest
        end
      end
      return arr
    end
    local tbl = {}
    while pos <= #clean and clean[pos].indent == base do
      local txt = clean[pos].text
      local k, v = txt:match("^([^:]+):%s*(.*)$")
      if not k then return nil end
      k = trim(k)
      key_order[#key_order + 1] = k
      pos = pos + 1
      if v == "" then
        if pos <= #clean and clean[pos].indent > base then
          local child = parse_block(base + 1)
          if child == nil then return nil end
          tbl[k] = child
        else
          tbl[k] = "null"
        end
      else
        tbl[k] = v
      end
    end
    return tbl
  end
  local tree = parse_block(0)
  if type(tree) ~= "table" or pos <= #clean then
    return nil
  end
  return tree, key_order
end

function M.project_yaml(left_src, right_src)
  local l_empty, r_empty = trim(left_src) == "", trim(right_src) == ""
  if l_empty and r_empty then return nil end
  local lt, ko_l = nil, {}
  local rt, ko_r = nil, {}
  if not l_empty then
    lt, ko_l = parse_yaml_tree(left_src)
    if not lt then return nil end
  end
  if not r_empty then
    rt, ko_r = parse_yaml_tree(right_src)
    if not rt then return nil end
  end
  local reordered = count_order_diffs(ko_l, ko_r)
  local lo, ro = {}, {}
  if lt then format_table_node(lt, 0, lo) end
  if rt then format_table_node(rt, 0, ro) end
  local summary = reordered > 0
    and string.format("yaml · %d reordered keys hidden", reordered)
    or "yaml · canonical sorted"
  return table.concat(lo), table.concat(ro), summary, reordered
end

-- ============================================================================
-- CSV / TSV
-- ============================================================================

local function parse_csv_rows(src, delim)
  local rows, row, field = {}, {}, {}
  local i, n = 1, #src
  local in_q, at_start = false, true
  while i <= n do
    local c = src:sub(i, i)
    if in_q then
      if c == '"' then
        if src:sub(i + 1, i + 1) == '"' then
          field[#field + 1] = '"'
          i = i + 2
        else
          in_q = false
          i = i + 1
        end
      else
        field[#field + 1] = c
        i = i + 1
      end
    elseif c == '"' and at_start then
      in_q = true
      at_start = false
      i = i + 1
    elseif c == delim then
      row[#row + 1] = table.concat(field)
      field = {}
      at_start = true
      i = i + 1
    elseif c == "\r" or c == "\n" then
      if c == "\r" and src:sub(i + 1, i + 1) == "\n" then i = i + 2 else i = i + 1 end
      row[#row + 1] = table.concat(field)
      field = {}
      if not (#row == 1 and row[1] == "") then
        rows[#rows + 1] = row
      end
      row = {}
      at_start = true
    else
      at_start = false
      field[#field + 1] = c
      i = i + 1
    end
  end
  if #field > 0 or #row > 0 then
    row[#row + 1] = table.concat(field)
    rows[#rows + 1] = row
  end
  return rows
end

function M.project_csv(left_src, right_src, is_tsv)
  local delim = is_tsv and "\t" or ","
  local lrows = parse_csv_rows(left_src, delim)
  local rrows = parse_csv_rows(right_src, delim)
  if #lrows == 0 and #rrows == 0 then return nil end
  local ncols = 0
  for _, r in ipairs(lrows) do if #r > ncols then ncols = #r end end
  for _, r in ipairs(rrows) do if #r > ncols then ncols = #r end end
  if ncols == 0 then return nil end

  local widths = {}
  for c = 1, ncols do widths[c] = 1 end
  for _, list in ipairs({ lrows, rrows }) do
    for _, r in ipairs(list) do
      for c = 1, #r do
        local w = vim.fn.strdisplaywidth(r[c])
        if w > widths[c] then widths[c] = math.min(48, w) end
      end
    end
  end

  local added_cols, removed_cols = {}, {}
  if lrows[1] and rrows[1] then
    local lset, rset = {}, {}
    for _, c in ipairs(lrows[1]) do lset[c] = true end
    for _, c in ipairs(rrows[1]) do rset[c] = true end
    for _, c in ipairs(rrows[1]) do if not lset[c] then added_cols[#added_cols + 1] = c end end
    for _, c in ipairs(lrows[1]) do if not rset[c] then removed_cols[#removed_cols + 1] = c end end
  end

  local function fmt_row(r)
    local parts = {}
    for c = 1, ncols do
      local cell = r[c] or ""
      local w = vim.fn.strdisplaywidth(cell)
      parts[c] = cell .. string.rep(" ", math.max(0, widths[c] - w))
    end
    return table.concat(parts, " │ ")
  end
  local sep_parts = {}
  for c = 1, ncols do sep_parts[c] = string.rep("─", widths[c]) end
  local sep = table.concat(sep_parts, "─┼─")

  local lo, ro = {}, {}
  if #added_cols > 0 or #removed_cols > 0 then
    local parts = { "── Schema:" }
    for _, c in ipairs(added_cols) do parts[#parts + 1] = "+col:" .. c end
    for _, c in ipairs(removed_cols) do parts[#parts + 1] = "-col:" .. c end
    parts[#parts + 1] = "──"
    local hdr = table.concat(parts, " ")
    lo[#lo + 1] = hdr
    ro[#ro + 1] = hdr
  end
  for i, r in ipairs(lrows) do
    lo[#lo + 1] = fmt_row(r)
    if i == 1 then lo[#lo + 1] = sep end
  end
  for i, r in ipairs(rrows) do
    ro[#ro + 1] = fmt_row(r)
    if i == 1 then ro[#ro + 1] = sep end
  end

  local label = is_tsv and "tsv" or "csv"
  local tag = (#added_cols > 0 or #removed_cols > 0)
    and string.format(" (+%d -%d cols)", #added_cols, #removed_cols) or ""
  local summary = string.format("%s · %d cols%s", label, ncols, tag)
  return table.concat(lo, "\n") .. "\n", table.concat(ro, "\n") .. "\n", summary, 0
end

return M
