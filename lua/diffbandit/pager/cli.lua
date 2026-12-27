-- Fast headless CLI entry point for `diffbandit pager`, `diffbandit ext-diff`,
-- and `diffbandit sync-theme`.
-- Invoked directly by `bin/diffbandit` via `nvim -l` (~10ms startup, zero user config).

local lua_dir
local source = debug.getinfo(1, "S").source
if type(source) == "string" and source:sub(1, 1) == "@" then
  local path = source:sub(2)
  local uv = vim and (vim.uv or vim.loop)
  if uv and uv.fs_realpath then
    path = uv.fs_realpath(path) or path
  end
  -- .../lua/diffbandit/pager/cli.lua -> .../lua
  lua_dir = vim.fn.fnamemodify(path, ":p:h:h:h")
  package.path = lua_dir .. "/?.lua;" .. lua_dir .. "/?/init.lua;" .. package.path
end

local pager = require("diffbandit.pager")
local theme_mod = require("diffbandit.pager.theme")

local raw_args = _G.arg or {}
local mode = raw_args[1]
local sub_args = {}
for i = 2, #raw_args do
  sub_args[#sub_args + 1] = raw_args[i]
end

if mode == "sync-theme" then
  local bg = "dark"
  for _, a in ipairs(sub_args) do
    if a == "--light" then
      bg = "light"
    elseif a == "--dark" then
      bg = "dark"
    end
  end
  local ok = theme_mod.sync_from_nvim(bg, lua_dir)
  if not ok then
    io.stderr:write("diffbandit sync-theme: failed to export Neovim colorscheme\n")
    os.exit(1)
  end
  os.exit(0)
end

if mode ~= "pager" and mode ~= "ext-diff" then
  io.stderr:write("diffbandit: expected 'pager', 'ext-diff', or 'sync-theme'\n")
  os.exit(2)
end

local parsed, parse_err = pager.parse_args(mode, sub_args)
if not parsed then
  io.stderr:write("diffbandit " .. mode .. ": " .. tostring(parse_err) .. "\n")
  os.exit(2)
end

if parsed.help then
  io.stdout:write(pager.USAGE .. "\n")
  os.exit(0)
end

parsed.opts.lua_dir = lua_dir

if mode == "pager" then
  if #parsed.positionals == 2 then
    -- Convenience: `diffbandit pager <left> <right>` renders two files directly.
    local output, err = pager.render_ext_diff(parsed.positionals, parsed.opts)
    if not output then
      io.stderr:write("diffbandit pager: " .. tostring(err) .. "\n")
      os.exit(1)
    end
    io.stdout:write(output)
    os.exit(0)
  end
  local input = io.stdin:read("*a") or ""
  local output = pager.render_unified(input, parsed.opts)
  if output and output ~= "" then
    io.stdout:write(output)
  end
  os.exit(0)
end

-- ext-diff mode
local output, err = pager.render_ext_diff(parsed.positionals, parsed.opts)
if not output then
  io.stderr:write("diffbandit ext-diff: " .. tostring(err) .. "\n")
  os.exit(1)
end
if output ~= "" then
  io.stdout:write(output)
end
os.exit(0)
