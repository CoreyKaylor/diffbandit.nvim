-- Unified diff parser for DiffBandit's Lazygit/stdin pager mode.
--
-- Turns `git diff`, `git show`, `git log -p`, `git stash show -p`, or plain
-- `diff -u` output (with or without incoming ANSI color codes) into a list of
-- structured blocks:
--   - { kind = "preamble", lines = { ... } }         (commit header, message, diffstat)
--   - { kind = "file", ... }                         (2-way unified diff file with hunks)
--   - { kind = "raw_file", header = ..., lines = ... } (combined diff --cc / binary patch)
--
-- Hunk line counts from `@@ -l,lc +r,rc @@` are tracked so deleted lines that
-- happen to start with `--- ` or `diff --git ` are never misread as headers.

local native = require("diffbandit.native")

local M = {}

--- Strip ANSI SGR / CSI / OSC escape sequences from a string.
function M.strip_ansi(s)
  if type(s) ~= "string" or not s:find("\27", 1, true) then
    return s or ""
  end
  -- OSC: ESC ] ... (BEL | ST)
  s = s:gsub("\27%].-\7", "")
  s = s:gsub("\27%].-\27\\", "")
  -- CSI: ESC [ params intermediates final
  s = s:gsub("\27%[[0-9;?]*[ -/]*[@-~]", "")
  return s
end

--- Unquote a C-style git quoted path (`"a/foo bar.lua"` -> `a/foo bar.lua`).
local function unquote_git_path(path)
  if not path then
    return nil
  end
  if path:sub(1, 1) == '"' and path:sub(-1) == '"' and #path >= 2 then
    local inner = path:sub(2, -2)
    inner = inner:gsub("\\([0-7][0-7][0-7])", function(oct)
      return string.char(tonumber(oct, 8) % 256)
    end)
    local map = {
      ['"'] = '"',
      ["\\"] = "\\",
      n = "\n",
      t = "\t",
      r = "\r",
      b = "\b",
      f = "\f",
      a = "\a",
      v = "\v",
    }
    inner = inner:gsub("\\(.)", function(ch)
      return map[ch] or ch
    end)
    return inner
  end
  return path
end

--- Strip git's `a/` / `b/` (or `i/` / `w/` / `c/` / `o/`) diff prefix when present.
local function strip_git_prefix(path)
  if not path or path == "/dev/null" then
    return path
  end
  return (path:gsub("^[abciwo]/", ""))
end

--- Parse `diff --git <left> <right>`, handling both bare and C-quoted paths.
local function parse_diff_git_line(line)
  local rest = line:match("^diff %-%-git (.+)$")
  if not rest then
    return nil, nil
  end
  local function read_token(s, pos)
    while pos <= #s and s:sub(pos, pos) == " " do
      pos = pos + 1
    end
    if pos > #s then
      return nil, pos
    end
    if s:sub(pos, pos) == '"' then
      local i = pos + 1
      while i <= #s do
        local ch = s:sub(i, i)
        if ch == "\\" then
          i = i + 2
        elseif ch == '"' then
          return unquote_git_path(s:sub(pos, i)), i + 1
        else
          i = i + 1
        end
      end
      return unquote_git_path(s:sub(pos)), #s + 1
    end
    -- Bare git paths: look for ` b/` (or ` w/`/` c/`/` i/`) boundary when paths
    -- contain unquoted spaces.
    local sp = s:find(" [bwcoi]/", pos)
    if sp then
      return s:sub(pos, sp - 1), sp + 1
    end
    local next_sp = s:find(" ", pos, true)
    if next_sp then
      return s:sub(pos, next_sp - 1), next_sp + 1
    end
    return s:sub(pos), #s + 1
  end

  local left, pos = read_token(rest, 1)
  local right = read_token(rest, pos)
  return strip_git_prefix(left), strip_git_prefix(right)
end

--- Parse `--- <path>` / `+++ <path>` (ignoring optional trailing tab+timestamp).
local function parse_file_marker(line, prefix)
  if line:sub(1, #prefix) ~= prefix then
    return nil
  end
  local rest = line:sub(#prefix + 1)
  local tab = rest:find("\t", 1, true)
  if tab then
    rest = rest:sub(1, tab - 1)
  end
  rest = unquote_git_path(rest)
  if rest == "/dev/null" then
    return "/dev/null"
  end
  return strip_git_prefix(rest)
end

--- Parse a unified hunk header: `@@ -l_start[,l_count] +r_start[,r_count] @@[ heading]`
local function parse_hunk_header(line)
  local l_s, l_c, r_s, r_c, heading =
    line:match("^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@ ?(.*)$")
  if not l_s then
    return nil
  end
  return {
    left_start = tonumber(l_s) or 1,
    left_count = l_c ~= "" and tonumber(l_c) or 1,
    right_start = tonumber(r_s) or 1,
    right_count = r_c ~= "" and tonumber(r_c) or 1,
    heading = heading ~= "" and heading or nil,
    left_lines = {},
    right_lines = {},
    left_eol = true,
    right_eol = true,
  }
end

local function split_lines(text)
  local lines = {}
  if not text or text == "" then
    return lines
  end
  local pos = 1
  local len = #text
  while pos <= len do
    local nl = text:find("\n", pos, true)
    local line
    if nl then
      line = text:sub(pos, nl - 1)
      pos = nl + 1
    else
      line = text:sub(pos)
      pos = len + 1
    end
    if line:sub(-1) == "\r" then
      line = line:sub(1, -2)
    end
    lines[#lines + 1] = line
  end
  return lines
end

--- Parse unified diff text into an ordered list of blocks.
function M.parse(input)
  if type(input) ~= "string" or input == "" then
    return {}
  end
  local n = native.get()
  if n and n.parse_unified_diff then
    local res = n.parse_unified_diff(input)
    if res then
      return res
    end
  end
  local raw_lines = split_lines(input)
  local clean_lines = {}
  for i = 1, #raw_lines do
    clean_lines[i] = M.strip_ansi(raw_lines[i])
  end

  local blocks = {}
  local i = 1
  local n = #clean_lines

  local function push_preamble_line(line)
    local last = blocks[#blocks]
    if not last or last.kind ~= "preamble" then
      last = { kind = "preamble", lines = {} }
      blocks[#blocks + 1] = last
    end
    last.lines[#last.lines + 1] = line
  end

  local function is_new_file_start(idx, allow_bare_markers)
    local line = clean_lines[idx]
    if not line then
      return false
    end
    if line:match("^diff %-%-git ") or line:match("^diff %-%-cc ") or line:match("^diff %-%-combined ") then
      return true
    end
    if line:match("^commit %x%x%x%x%x%x%x+") then
      return true
    end
    if allow_bare_markers ~= false and line:sub(1, 4) == "--- "
        and clean_lines[idx + 1] and clean_lines[idx + 1]:sub(1, 4) == "+++ " then
      return true
    end
    return false
  end

  while i <= n do
    local line = clean_lines[i]

    -- Combined/merge diff (`diff --cc` or `diff --combined`): preserve raw lines cleanly.
    if line:match("^diff %-%-cc ") or line:match("^diff %-%-combined ") then
      local block = {
        kind = "raw_file",
        header = line,
        path = line:match("^diff %-%-%S+ (.+)$") or line,
        lines = {},
      }
      i = i + 1
      while i <= n and not is_new_file_start(i, false) do
        block.lines[#block.lines + 1] = clean_lines[i]
        i = i + 1
      end
      blocks[#blocks + 1] = block

    -- Standard 2-way `diff --git` or bare `---`/`+++` unified diff.
    elseif line:match("^diff %-%-git ")
        or (line:sub(1, 4) == "--- " and clean_lines[i + 1] and clean_lines[i + 1]:sub(1, 4) == "+++ ") then
      local file = {
        kind = "file",
        old_path = nil,
        new_path = nil,
        status = "modified",
        old_mode = nil,
        new_mode = nil,
        similarity = nil,
        binary = false,
        binary_notice = nil,
        meta = {},
        hunks = {},
      }

      if line:match("^diff %-%-git ") then
        file.old_path, file.new_path = parse_diff_git_line(line)
        i = i + 1
      end

      -- Parse extended headers and --- / +++ lines before hunks.
      while i <= n do
        local cur = clean_lines[i]
        if cur:sub(1, 3) == "@@ " then
          break
        elseif cur:match("^diff %-%-git ") or cur:match("^diff %-%-cc ")
            or cur:match("^diff %-%-combined ") or cur:match("^commit %x%x%x%x%x%x%x+") then
          break
        elseif cur:match("^new file mode (.+)$") then
          file.status = "added"
          file.new_mode = cur:match("^new file mode (.+)$")
          i = i + 1
        elseif cur:match("^deleted file mode (.+)$") then
          file.status = "deleted"
          file.old_mode = cur:match("^deleted file mode (.+)$")
          i = i + 1
        elseif cur:match("^old mode (.+)$") then
          file.old_mode = cur:match("^old mode (.+)$")
          i = i + 1
        elseif cur:match("^new mode (.+)$") then
          file.new_mode = cur:match("^new mode (.+)$")
          i = i + 1
        elseif cur:match("^rename from (.+)$") then
          file.status = "renamed"
          file.old_path = unquote_git_path(cur:match("^rename from (.+)$"))
          i = i + 1
        elseif cur:match("^rename to (.+)$") then
          file.status = "renamed"
          file.new_path = unquote_git_path(cur:match("^rename to (.+)$"))
          i = i + 1
        elseif cur:match("^copy from (.+)$") then
          file.status = "copied"
          file.old_path = unquote_git_path(cur:match("^copy from (.+)$"))
          i = i + 1
        elseif cur:match("^copy to (.+)$") then
          file.status = "copied"
          file.new_path = unquote_git_path(cur:match("^copy to (.+)$"))
          i = i + 1
        elseif cur:match("^similarity index (%d+)%%") then
          file.similarity = tonumber(cur:match("^similarity index (%d+)%%"))
          i = i + 1
        elseif cur:match("^index ") or cur:match("^dissimilarity index ") then
          file.meta[#file.meta + 1] = cur
          i = i + 1
        elseif cur:match("^Binary files ") or cur == "GIT binary patch" then
          file.binary = true
          file.binary_notice = cur
          i = i + 1
          if cur == "GIT binary patch" then
            while i <= n and not is_new_file_start(i) do
              i = i + 1
            end
          end
          break
        elseif cur:sub(1, 4) == "--- " then
          local p = parse_file_marker(cur, "--- ")
          if p == "/dev/null" then
            file.status = "added"
          elseif p then
            file.old_path = p
          end
          i = i + 1
        elseif cur:sub(1, 4) == "+++ " then
          local p = parse_file_marker(cur, "+++ ")
          if p == "/dev/null" then
            file.status = "deleted"
          elseif p then
            file.new_path = p
          end
          i = i + 1
        else
          -- Unknown line outside hunk: stop file header scan.
          break
        end
      end

      -- Parse hunks belonging to this file.
      while i <= n do
        local cur = clean_lines[i]
        local hunk = parse_hunk_header(cur)
        if not hunk then
          break
        end
        i = i + 1
        local left_rem = hunk.left_count
        local right_rem = hunk.right_count
        local last_side = nil

        while i <= n and (left_rem > 0 or right_rem > 0) do
          local hl = clean_lines[i]
          local tag = hl:sub(1, 1)
          if tag == " " or hl == "" then
            local content = tag == " " and hl:sub(2) or ""
            hunk.left_lines[#hunk.left_lines + 1] = content
            hunk.right_lines[#hunk.right_lines + 1] = content
            left_rem = left_rem - 1
            right_rem = right_rem - 1
            last_side = "both"
            i = i + 1
          elseif tag == "-" then
            hunk.left_lines[#hunk.left_lines + 1] = hl:sub(2)
            left_rem = left_rem - 1
            last_side = "left"
            i = i + 1
          elseif tag == "+" then
            hunk.right_lines[#hunk.right_lines + 1] = hl:sub(2)
            right_rem = right_rem - 1
            last_side = "right"
            i = i + 1
          elseif tag == "\\" then
            if last_side == "left" then
              hunk.left_eol = false
            elseif last_side == "right" then
              hunk.right_eol = false
            elseif last_side == "both" then
              hunk.left_eol = false
              hunk.right_eol = false
            end
            i = i + 1
          else
            -- Unexpected truncation or boundary: stop this hunk cleanly.
            break
          end
        end

        -- Consume any trailing "\ No newline at end of file" immediately after hunk end.
        while i <= n and clean_lines[i]:sub(1, 1) == "\\" do
          if last_side == "left" then
            hunk.left_eol = false
          elseif last_side == "right" then
            hunk.right_eol = false
          elseif last_side == "both" then
            hunk.left_eol = false
            hunk.right_eol = false
          end
          i = i + 1
        end

        file.hunks[#file.hunks + 1] = hunk
      end

      blocks[#blocks + 1] = file
    else
      push_preamble_line(line)
      i = i + 1
    end
  end

  return blocks
end

return M
