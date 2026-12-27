-- Public API and CLI argument parser for DiffBandit's Lazygit / ANSI renderer.
--
-- Two modes:
--   - `pager`:    reads unified diff from stdin (Lazygit `stdinFilter`, like delta)
--   - `ext-diff`: reads left/right files from Git's `GIT_EXTERNAL_DIFF` args
--                 (Lazygit `extDiff`, like difftastic) or a direct `<left> <right>` pair.

local image_format = require("diffbandit.image.format")
local render = require("diffbandit.pager.render")
local text_util = require("diffbandit.util.text")
local unified = require("diffbandit.pager.unified")

local M = {}

local DEFAULT_WIDTH = 120
local BINARY_SNIFF_BYTES = 8192

M.USAGE = [[usage: diffbandit pager [options]            (reads unified diff from stdin)
       diffbandit ext-diff [options] <path> <old-file> <old-hex> <old-mode> <new-file> <new-hex> <new-mode>
       diffbandit ext-diff [options] <left> <right>

Render a DiffBandit side-by-side ANSI diff to stdout for Lazygit (git.diffRenderers)
or any terminal pager.

Options:
  --dark | --light          Color palette (matches Lazygit's --{{colorScheme}})
  --width N, -w N           Output width in columns (matches Lazygit's --width={{width}})
  --renderer=auto|kitty|cells
                            Connector renderer: auto-detect Kitty Bezier ribbons (default),
                            force Kitty graphics (--kitty), or Unicode cells (--cells)
  --kitty | --cells         Shorthand for --renderer=kitty / --renderer=cells
  --context N, -U N         Unchanged context lines around hunks in ext-diff (default: 3)
  --full                    Show full file without folding unchanged lines (ext-diff)
  --smart | --no-smart      Enable/disable structured & lockfile Smart Diff (default: auto lockfiles)
  --moves | --no-moves      Enable/disable within-file moved-block detection (default: on)
  --syntax | --no-syntax    Enable/disable Treesitter syntax highlighting (default: on)
  --color=always|auto|never Control ANSI color output (default: always)
  --no-color                Disable ANSI colors
  --tab-width N             Tab expansion width (default: 4)
  --ignore-whitespace, -b   Ignore whitespace differences
  --paging=never            Accepted for delta compatibility (always non-paging)
  --side-by-side            Accepted for delta compatibility (always side-by-side)
  -h, --help                Show this help]]

--- Parse CLI arguments for `pager` or `ext-diff`.
--- Returns `{ mode, opts, positionals, help }`, or `nil, err`.
function M.parse_args(mode, args, env)
  env = env or (vim and vim.env) or {}
  args = args or {}

  local opts = {
    theme = "dark",
    width = nil,
    renderer = nil,
    context = 3,
    full = false,
    smart = "auto", -- "auto" | "force" | "off"
    moves = true,
    syntax = true,
    color = nil,
    tab_width = 4,
    ignore_whitespace = false,
  }
  local positionals = {}
  local help = false

  local i = 1
  local n = #args
  while i <= n do
    local a = args[i]
    if mode == "ext-diff" and #positionals > 0 then
      positionals[#positionals + 1] = a
      i = i + 1
    elseif a == "--" then
      for j = i + 1, n do
        positionals[#positionals + 1] = args[j]
      end
      break
    elseif a == "-h" or a == "--help" then
      help = true
      i = i + 1
    elseif a == "--dark" then
      opts.theme = "dark"
      i = i + 1
    elseif a == "--light" then
      opts.theme = "light"
      i = i + 1
    elseif a == "--compact" then
      -- Always uses DiffBandit's compact ribbon layout; kept for compatibility.
      i = i + 1
    elseif a == "--kitty" then
      opts.renderer = "kitty"
      i = i + 1
    elseif a == "--cells" then
      opts.renderer = "cells"
      i = i + 1
    elseif a:match("^%-%-renderer=(.+)$") then
      local v = a:match("^%-%-renderer=(.+)$")
      if v ~= "auto" and v ~= "kitty" and v ~= "cells" then
        return nil, "invalid --renderer value: " .. v
      end
      opts.renderer = v
      i = i + 1
    elseif a == "--full" then
      opts.full = true
      i = i + 1
    elseif a == "--smart" then
      opts.smart = "force"
      i = i + 1
    elseif a == "--no-smart" then
      opts.smart = "off"
      i = i + 1
    elseif a == "--moves" then
      opts.moves = true
      i = i + 1
    elseif a == "--no-moves" then
      opts.moves = false
      i = i + 1
    elseif a == "--syntax" then
      opts.syntax = true
      i = i + 1
    elseif a == "--no-syntax" then
      opts.syntax = false
      i = i + 1
    elseif a == "--no-color" then
      opts.color = false
      i = i + 1
    elseif a == "--ignore-whitespace" or a == "-b" then
      opts.ignore_whitespace = true
      i = i + 1
    elseif a == "--side-by-side" or a == "--paging=never" or a == "--paging" then
      if a == "--paging" and i < n then
        i = i + 2
      else
        i = i + 1
      end
    elseif a:match("^%-%-color=(.+)$") then
      local v = a:match("^%-%-color=(.+)$")
      if v == "never" then
        opts.color = false
      elseif v == "always" or v == "auto" then
        opts.color = true
      else
        return nil, "invalid --color value: " .. v
      end
      i = i + 1
    elseif a == "--width" or a == "-w" then
      local val = tonumber(args[i + 1])
      if not val or val < 1 then
        return nil, a .. " requires a positive integer"
      end
      opts.width = math.floor(val)
      i = i + 2
    elseif a:match("^%-%-width=(.+)$") then
      local val = tonumber(a:match("^%-%-width=(.+)$"))
      if not val or val < 1 then
        return nil, "invalid --width value: " .. a
      end
      opts.width = math.floor(val)
      i = i + 1
    elseif a == "--context" or a == "-U" then
      local val = tonumber(args[i + 1])
      if not val then
        return nil, a .. " requires an integer"
      end
      opts.context = math.floor(val)
      i = i + 2
    elseif a:match("^%-%-context=(.+)$") then
      local val = tonumber(a:match("^%-%-context=(.+)$"))
      if not val then
        return nil, "invalid --context value: " .. a
      end
      opts.context = math.floor(val)
      i = i + 1
    elseif a:match("^%-U(%-?%d+)$") then
      opts.context = math.floor(tonumber(a:match("^%-U(%-?%d+)$")))
      i = i + 1
    elseif a == "--tab-width" or a == "--tabs" then
      local val = tonumber(args[i + 1])
      if not val or val < 1 then
        return nil, a .. " requires a positive integer"
      end
      opts.tab_width = math.floor(val)
      i = i + 2
    elseif a:match("^%-%-tab%-width=(.+)$") or a:match("^%-%-tabs=(.+)$") then
      local raw = a:match("^%-%-tab%-width=(.+)$") or a:match("^%-%-tabs=(.+)$")
      local val = tonumber(raw)
      if not val or val < 1 then
        return nil, "invalid tab width: " .. a
      end
      opts.tab_width = math.floor(val)
      i = i + 1
    elseif a:sub(1, 1) == "-" and #a > 1 then
      return nil, "unknown option: " .. a
    else
      positionals[#positionals + 1] = a
      i = i + 1
    end
  end

  if not opts.width then
    local env_cols = tonumber(env.COLUMNS)
    opts.width = (env_cols and env_cols > 0) and math.floor(env_cols) or DEFAULT_WIDTH
  end

  if opts.color == nil then
    local no_color = env.NO_COLOR
    opts.color = not (no_color and no_color ~= "")
  end

  if not opts.renderer then
    local env_r = env.DIFFBANDIT_CONNECTOR_RENDERER
    if env_r == "kitty" or env_r == "cells" or env_r == "auto" then
      opts.renderer = env_r
    else
      opts.renderer = "auto"
    end
  end

  return {
    mode = mode,
    opts = opts,
    positionals = positionals,
    help = help,
  }, nil
end

local function is_binary_bytes(data)
  if not data or #data == 0 then
    return false
  end
  local sample = #data > BINARY_SNIFF_BYTES and data:sub(1, BINARY_SNIFF_BYTES) or data
  return sample:find("\0", 1, true) ~= nil
end

local function read_file_bytes(path)
  if not path or path == "" or path == "/dev/null" then
    return "", true
  end
  local f, err = io.open(path, "rb")
  if not f then
    return nil, err
  end
  local data = f:read("*a") or ""
  f:close()
  return data, nil
end

local function format_bytes(n)
  if n < 1024 then
    return string.format("%d B", n)
  elseif n < 1024 * 1024 then
    return string.format("%.1f KiB", n / 1024)
  end
  return string.format("%.1f MiB", n / (1024 * 1024))
end

--- Render unified diff text (from stdin or a string) as ANSI side-by-side output.
function M.render_unified(input, opts)
  if not input or input == "" then
    return ""
  end
  local blocks = unified.parse(input)
  return render.render_blocks(blocks, opts)
end

--- Render a git external diff (`GIT_EXTERNAL_DIFF`) or direct 2-file comparison.
function M.render_ext_diff(positionals, opts)
  local n = #(positionals or {})
  if n == 0 then
    return nil, "ext-diff requires git external-diff arguments or <left> <right>"
  end

  if n == 1 then
    local path = positionals[1]
    return string.format("* Unmerged path %s\n", path), nil
  end

  local path, old_file, old_mode, new_file, new_mode, rename_to
  if n == 2 then
    old_file, new_file = positionals[1], positionals[2]
    path = new_file
  elseif n >= 7 then
    path = positionals[1]
    old_file = positionals[2]
    old_mode = positionals[4]
    new_file = positionals[5]
    new_mode = positionals[7]
    rename_to = positionals[8]
  else
    return nil, string.format("ext-diff expected 2 or 7+ arguments, got %d", n)
  end

  local is_added = old_file == "/dev/null" or old_mode == "."
  local is_deleted = new_file == "/dev/null" or new_mode == "."
  local status = "modified"
  local old_path = path
  local new_path = path
  if is_added then
    status = "added"
  elseif is_deleted then
    status = "deleted"
  elseif rename_to and rename_to ~= "" and rename_to ~= path then
    status = "renamed"
    new_path = rename_to
  end
  if old_mode == "." then old_mode = nil end
  if new_mode == "." then new_mode = nil end

  local left_bytes, left_err
  if is_added then
    left_bytes = ""
  else
    left_bytes, left_err = read_file_bytes(old_file)
    if left_bytes == nil then
      return nil, string.format("failed to read %s: %s", tostring(old_file), tostring(left_err))
    end
  end

  local right_bytes, right_err
  if is_deleted then
    right_bytes = ""
  else
    right_bytes, right_err = read_file_bytes(new_file)
    if right_bytes == nil then
      return nil, string.format("failed to read %s: %s", tostring(new_file), tostring(right_err))
    end
  end

  local is_img = image_format.is_image_path(path)
    or image_format.detect_bytes(left_bytes) ~= nil
    or image_format.detect_bytes(right_bytes) ~= nil

  if is_img or is_binary_bytes(left_bytes) or is_binary_bytes(right_bytes) then
    local notice
    if is_added then
      notice = string.format("Binary file added (%s)", format_bytes(#right_bytes))
    elseif is_deleted then
      notice = string.format("Binary file deleted (%s)", format_bytes(#left_bytes))
    else
      notice = string.format("Binary files differ (%s → %s)", format_bytes(#left_bytes), format_bytes(#right_bytes))
    end
    return render.render_file_pair({
      path = path,
      old_path = old_path,
      new_path = new_path,
      status = status,
      old_mode = old_mode,
      new_mode = new_mode,
      binary = true,
      binary_notice = notice,
      image = is_img,
      left_bytes = is_img and left_bytes or nil,
      right_bytes = is_img and right_bytes or nil,
    }, opts), nil
  end

  local left_lines, left_fmt
  if is_added or left_bytes == "" then
    left_lines, left_fmt = {}, { eol = true }
  else
    left_lines, left_fmt = text_util.decode(left_bytes)
  end

  local right_lines, right_fmt
  if is_deleted or right_bytes == "" then
    right_lines, right_fmt = {}, { eol = true }
  else
    right_lines, right_fmt = text_util.decode(right_bytes)
  end

  return render.render_file_pair({
    path = path,
    old_path = old_path,
    new_path = new_path,
    status = status,
    old_mode = old_mode,
    new_mode = new_mode,
    left_lines = left_lines,
    right_lines = right_lines,
    left_eol = left_fmt.eol,
    right_eol = right_fmt.eol,
  }, opts), nil
end

return M
