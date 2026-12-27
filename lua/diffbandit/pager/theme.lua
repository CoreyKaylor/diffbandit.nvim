-- Colorscheme palette synchronization between Neovim (`diffbandit.highlights`)
-- and DiffBandit's headless ANSI / Lazygit renderer (`nvim -l`).
--
-- When DiffBandit applies highlights in Neovim, `export_current()` writes a
-- tiny JSON snapshot of the user's real theme (diff bands, connector ribbons,
-- chrome, and Treesitter syntax capture colors) into Neovim's cache directory:
--   <stdpath("cache")>/diffbandit/pager-theme-<dark|light>.json
--
-- The headless pager loads that file in <0.2ms so Lazygit matches the user's
-- Neovim colorscheme (e.g. Kanagawa, Catppuccin, Tokyo Night, Gruvbox, etc.)
-- identically. On first run before Neovim has written a cache, `load()` runs a
-- one-time silent `nvim --headless` export to capture the active colorscheme.

local M = {}

local CACHE_VERSION = 1

local function color_to_rgb(c)
  if type(c) == "number" then
    return { math.floor(c / 65536) % 256, math.floor(c / 256) % 256, c % 256 }
  end
  if type(c) == "table" and type(c[1]) == "number" and type(c[2]) == "number" and type(c[3]) == "number" then
    return { c[1], c[2], c[3] }
  end
  return nil
end

local function blend(a, b, t)
  if not a or not b then
    return a or b
  end
  local function mix(x, y)
    return math.floor(x + (y - x) * t + 0.5)
  end
  return { mix(a[1], b[1]), mix(a[2], b[2]), mix(a[3], b[3]) }
end

local function get_hl_rgb(names, field)
  if type(names) == "string" then
    names = { names }
  end
  for _, name in ipairs(names) do
    local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
    if ok and hl and type(hl[field]) == "number" then
      return color_to_rgb(hl[field])
    end
  end
  return nil
end

-- Balanced fallback palettes when no Neovim colorscheme cache is available.
M.DEFAULTS = {
  dark = {
    normal_bg = nil,
    normal_fg = nil,
    add_bg = { 43, 51, 40 },
    delete_bg = { 67, 36, 43 },
    change_bg = { 37, 37, 53 },
    change_emph_bg = { 66, 66, 92 },
    move_bg = { 48, 39, 72 },
    move_emph_bg = { 91, 68, 144 },
    add_wedge = { 43, 51, 40 },
    delete_wedge = { 67, 36, 43 },
    change_wedge = { 37, 37, 53 },
    add_stroke = { 118, 148, 106 },
    delete_stroke = { 195, 64, 67 },
    change_stroke = { 126, 156, 216 },
    move_stroke = { 179, 136, 255 },
    add_badge = { 118, 148, 106 },
    delete_badge = { 195, 64, 67 },
    change_badge = { 126, 156, 216 },
    move_badge = { 179, 136, 255 },
    line_nr_fg = { 114, 113, 105 },
    line_nr_band_fg = { 200, 192, 147 },
    border_fg = { 68, 68, 82 },
    muted_fg = { 114, 113, 105 },
    header_fg = { 220, 215, 186 },
    header_bg = { 36, 36, 48 },
    accent_fg = { 126, 156, 216 },
    ref_fg = { 149, 127, 184 },
    fold_bg = { 36, 36, 48 },
    fold_fg = { 114, 113, 105 },
    syntax = {
      comment = { 114, 113, 105 },
      keyword = { 149, 127, 184 },
      func = { 126, 156, 216 },
      str = { 152, 187, 108 },
      number = { 210, 126, 153 },
      constant = { 255, 160, 102 },
      type = { 122, 168, 159 },
      property = { 230, 195, 132 },
      builtin = { 228, 104, 118 },
      operator = { 192, 163, 110 },
      punctuation = { 156, 171, 202 },
      tag = { 126, 156, 216 },
      attr = { 230, 195, 132 },
      escape = { 127, 180, 202 },
      label = { 149, 127, 184 },
    },
  },
  light = {
    normal_bg = nil,
    normal_fg = nil,
    add_bg = { 221, 244, 230 },
    delete_bg = { 248, 215, 218 },
    change_bg = { 221, 235, 255 },
    change_emph_bg = { 178, 209, 252 },
    move_bg = { 235, 224, 255 },
    move_emph_bg = { 214, 194, 255 },
    add_wedge = { 221, 244, 230 },
    delete_wedge = { 248, 215, 218 },
    change_wedge = { 221, 235, 255 },
    add_stroke = { 34, 134, 58 },
    delete_stroke = { 203, 36, 49 },
    change_stroke = { 9, 105, 218 },
    move_stroke = { 130, 80, 223 },
    add_badge = { 26, 127, 55 },
    delete_badge = { 207, 34, 46 },
    change_badge = { 9, 105, 218 },
    move_badge = { 130, 80, 223 },
    line_nr_fg = { 110, 119, 129 },
    line_nr_band_fg = { 66, 74, 83 },
    border_fg = { 208, 215, 222 },
    muted_fg = { 87, 96, 106 },
    header_fg = { 31, 35, 40 },
    header_bg = { 240, 243, 246 },
    accent_fg = { 9, 105, 218 },
    ref_fg = { 130, 80, 223 },
    fold_bg = { 240, 243, 246 },
    fold_fg = { 87, 96, 106 },
    syntax = {
      comment = { 106, 115, 125 },
      keyword = { 207, 34, 46 },
      func = { 130, 80, 223 },
      str = { 10, 48, 105 },
      number = { 5, 80, 174 },
      constant = { 5, 80, 174 },
      type = { 149, 56, 0 },
      property = { 5, 80, 174 },
      builtin = { 149, 56, 0 },
      operator = { 207, 34, 46 },
      punctuation = { 87, 96, 106 },
      tag = { 17, 99, 41 },
      attr = { 5, 80, 174 },
      escape = { 17, 99, 41 },
      label = { 149, 56, 0 },
    },
  },
}

local function cache_dir()
  local xdg = vim and vim.env and vim.env.XDG_CACHE_HOME
  local app = (vim and vim.env and (vim.env.DIFFBANDIT_NVIM_APPNAME or vim.env.NVIM_APPNAME)) or "nvim"
  if app == "" then
    app = "nvim"
  end
  if xdg and xdg ~= "" then
    return xdg:gsub("/+$", "") .. "/" .. app .. "/diffbandit"
  end
  if vim and vim.fn and vim.fn.stdpath then
    local ok, p = pcall(vim.fn.stdpath, "cache")
    if ok and type(p) == "string" and p ~= "" then
      return p:gsub("/+$", "") .. "/diffbandit"
    end
  end
  local home = vim and vim.env and vim.env.HOME or os.getenv("HOME") or "/tmp"
  return home:gsub("/+$", "") .. "/.cache/" .. app .. "/diffbandit"
end

function M.cache_path(mode)
  local bg = mode == "light" and "light" or "dark"
  return cache_dir() .. "/pager-theme-" .. bg .. ".json"
end

--- Snapshot the active Neovim colorscheme + DiffBandit highlights into a
--- pager theme table (requires Neovim highlight APIs).
function M.capture_from_nvim()
  local mode = (vim.o.background == "light") and "light" or "dark"
  local d = M.DEFAULTS[mode]

  local normal_bg = get_hl_rgb("Normal", "bg")
  local normal_fg = get_hl_rgb("Normal", "fg")
  local add_bg = get_hl_rgb({ "DiffBanditAdd", "DiffBanditConnectorAdd", "DiffAdd" }, "bg") or d.add_bg
  local delete_bg = get_hl_rgb({ "DiffBanditDelete", "DiffBanditConnectorDelete", "DiffDelete" }, "bg") or d.delete_bg
  local change_bg = get_hl_rgb({ "DiffBanditChangeLeft", "DiffBanditConnectorChange", "DiffChange" }, "bg") or d.change_bg
  local change_emph_bg = get_hl_rgb({ "DiffBanditChangeEmphasis", "DiffText" }, "bg") or d.change_emph_bg
  local move_bg = get_hl_rgb({ "DiffBanditMove", "DiffBanditConnectorMove" }, "bg") or d.move_bg
  local move_emph_bg = get_hl_rgb({ "DiffBanditMoveEmphasis" }, "bg") or d.move_emph_bg
  local move_badge = get_hl_rgb({ "DiffBanditMoveBadge", "DiffBanditConnectorMoveLine" }, "fg") or d.move_badge

  local add_badge = get_hl_rgb({ "DiffBanditLogAdded", "Added", "DiagnosticOk", "String" }, "fg") or d.add_badge
  local delete_badge = get_hl_rgb({ "DiffBanditLogRemoved", "Removed", "DiagnosticError", "DiffDelete" }, "fg") or d.delete_badge
  local change_badge = get_hl_rgb({ "DiffBanditLogChanged", "Changed", "Function", "Identifier" }, "fg") or d.change_badge

  local line_nr_fg = get_hl_rgb({ "DiffBanditLineNumberLeft", "LineNr", "Comment" }, "fg") or d.line_nr_fg
  local line_nr_band_fg = normal_fg and blend(line_nr_fg, normal_fg, 0.45) or d.line_nr_band_fg
  local border_fg = get_hl_rgb({ "DiffBanditSplit", "WinSeparator", "VertSplit" }, "fg") or d.border_fg
  local muted_fg = get_hl_rgb({ "DiffBanditMutedText", "Comment" }, "fg") or d.muted_fg
  local header_fg = get_hl_rgb({ "DiffBanditStatus", "StatusLine", "Title", "Normal" }, "fg") or normal_fg or d.header_fg
  local header_bg = get_hl_rgb({ "DiffBanditStatus", "StatusLine" }, "bg")
    or (normal_bg and blend(normal_bg, line_nr_fg, 0.10))
    or d.header_bg
  local fold_bg = get_hl_rgb("DiffBanditFold", "bg")
    or (normal_bg and blend(normal_bg, line_nr_fg, 0.12))
    or d.fold_bg
  local fold_fg = get_hl_rgb({ "DiffBanditFold", "Comment" }, "fg") or muted_fg or d.fold_fg
  local accent_fg = get_hl_rgb({ "DiffBanditStatusAccent", "DiffBanditAccentText", "Identifier", "Function" }, "fg") or d.accent_fg
  local ref_fg = get_hl_rgb({ "DiffBanditLogRef", "Label", "Keyword", "Special" }, "fg") or d.ref_fg

  local syn = {
    comment = get_hl_rgb({ "@comment", "Comment" }, "fg") or d.syntax.comment,
    keyword = get_hl_rgb({ "@keyword", "Keyword", "Statement" }, "fg") or d.syntax.keyword,
    func = get_hl_rgb({ "@function", "@function.call", "Function" }, "fg") or d.syntax.func,
    str = get_hl_rgb({ "@string", "String" }, "fg") or d.syntax.str,
    number = get_hl_rgb({ "@number", "Number", "Constant" }, "fg") or d.syntax.number,
    constant = get_hl_rgb({ "@constant", "Constant" }, "fg") or d.syntax.constant,
    type = get_hl_rgb({ "@type", "Type" }, "fg") or d.syntax.type,
    property = get_hl_rgb({ "@property", "@variable.member", "Identifier" }, "fg") or d.syntax.property,
    builtin = get_hl_rgb({ "@variable.builtin", "@constant.builtin", "Special" }, "fg") or d.syntax.builtin,
    operator = get_hl_rgb({ "@operator", "Operator" }, "fg") or d.syntax.operator,
    punctuation = get_hl_rgb({ "@punctuation.delimiter", "@punctuation.bracket", "Delimiter" }, "fg") or d.syntax.punctuation,
    tag = get_hl_rgb({ "@tag", "Tag", "Keyword" }, "fg") or d.syntax.tag,
    attr = get_hl_rgb({ "@tag.attribute", "@attribute", "Identifier" }, "fg") or d.syntax.attr,
    escape = get_hl_rgb({ "@string.escape", "SpecialChar", "Special" }, "fg") or d.syntax.escape,
    label = get_hl_rgb({ "@label", "Label", "Statement" }, "fg") or d.syntax.label,
  }

  return {
    version = CACHE_VERSION,
    colorscheme = vim.g.colors_name or "default",
    background = mode,
    normal_bg = normal_bg,
    normal_fg = normal_fg,
    add_bg = add_bg,
    delete_bg = delete_bg,
    change_bg = change_bg,
    change_emph_bg = change_emph_bg,
    move_bg = move_bg,
    move_emph_bg = move_emph_bg,
    add_wedge = add_bg,
    delete_wedge = delete_bg,
    change_wedge = change_bg,
    add_stroke = blend(add_bg, add_badge, 0.65),
    delete_stroke = blend(delete_bg, delete_badge, 0.65),
    change_stroke = blend(change_bg, change_badge, 0.65),
    move_stroke = blend(move_bg, move_badge, 0.65),
    add_badge = add_badge,
    delete_badge = delete_badge,
    change_badge = change_badge,
    move_badge = move_badge,
    line_nr_fg = line_nr_fg,
    line_nr_band_fg = line_nr_band_fg,
    border_fg = border_fg,
    muted_fg = muted_fg,
    header_fg = header_fg,
    header_bg = header_bg,
    accent_fg = accent_fg,
    ref_fg = ref_fg,
    fold_bg = fold_bg,
    fold_fg = fold_fg,
    syntax = syn,
  }
end

--- Persist the current Neovim colorscheme palette to the cache file.
--- Safe to call from `highlights.apply()` (never throws on read-only FS).
function M.export_current()
  if not (vim and vim.api and vim.json and vim.json.encode) then
    return false
  end
  local ok, data = pcall(M.capture_from_nvim)
  if not ok or not data then
    return false
  end
  local dir = cache_dir()
  pcall(vim.fn.mkdir, dir, "p")
  local path = M.cache_path(data.background)
  local encoded_ok, encoded = pcall(vim.json.encode, data)
  if not encoded_ok or not encoded then
    return false
  end
  local fh = io.open(path, "wb")
  if not fh then
    return false
  end
  fh:write(encoded)
  fh:close()
  return true
end

local function read_cached(mode)
  if not (vim and vim.json and vim.json.decode) then
    return nil
  end
  local path = M.cache_path(mode)
  local fh = io.open(path, "rb")
  if not fh then
    return nil
  end
  local raw = fh:read("*a")
  fh:close()
  if not raw or raw == "" then
    return nil
  end
  local ok, parsed = pcall(vim.json.decode, raw)
  if not ok or type(parsed) ~= "table" or parsed.version ~= CACHE_VERSION then
    return nil
  end
  -- Fill any missing keys from defaults so partial/older caches never nil out.
  local defaults = M.DEFAULTS[mode == "light" and "light" or "dark"]
  for k, v in pairs(defaults) do
    if parsed[k] == nil and k ~= "normal_bg" and k ~= "normal_fg" then
      parsed[k] = v
    end
  end
  parsed.syntax = parsed.syntax or defaults.syntax
  for k, v in pairs(defaults.syntax) do
    if parsed.syntax[k] == nil then
      parsed.syntax[k] = v
    end
  end
  return parsed
end

--- Run a one-time headless Neovim pass to export the user's real colorscheme
--- when no cached theme exists yet.
function M.sync_from_nvim(mode, repo_lua_dir)
  if not (vim and vim.system) then
    return false
  end
  local nvim_bin = (vim.env and vim.env.DIFFBANDIT_NVIM) or vim.v.progpath or "nvim"
  local bg = mode == "light" and "light" or "dark"
  local snippet = string.format(
    [[lua
      package.path = %q .. "/?.lua;" .. %q .. "/?/init.lua;" .. package.path
      pcall(vim.cmd, "silent! Lazy load diffbandit.nvim")
      if vim.o.background ~= %q then
        pcall(function() vim.o.background = %q end)
      end
      local cfg = {}
      local ok_st, st = pcall(require, "diffbandit.state")
      if ok_st and st.get_config then
        cfg = st.get_config() or {}
      end
      local ok_hl, hl = pcall(require, "diffbandit.highlights")
      if ok_hl then pcall(hl.apply, cfg) end
      local ok_t, t = pcall(require, "diffbandit.pager.theme")
      if ok_t then t.export_current() end
    ]],
    repo_lua_dir or "",
    repo_lua_dir or "",
    bg,
    bg
  )
  local res = vim.system({ nvim_bin, "--headless", "-c", snippet, "-c", "qa!" }, {
    text = true,
    timeout = 4000,
  }):wait()
  return res and res.code == 0
end

local loaded_cache = {}

--- Load the resolved theme table for `"dark"` or `"light"`.
function M.load(mode, opts)
  opts = opts or {}
  local bg = mode == "light" and "light" or "dark"
  if not opts.reload and loaded_cache[bg] then
    return loaded_cache[bg]
  end

  local cached = read_cached(bg)
  if not cached and not opts.no_autosync then
    local env_no_sync = vim and vim.env and vim.env.DIFFBANDIT_PAGER_NO_AUTOSYNC
    if env_no_sync ~= "1" and opts.lua_dir then
      M.sync_from_nvim(bg, opts.lua_dir)
      cached = read_cached(bg)
    end
  end

  local resolved = cached or M.DEFAULTS[bg]
  loaded_cache[bg] = resolved
  return resolved
end

return M
