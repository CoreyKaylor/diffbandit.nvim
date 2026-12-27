-- Fast Treesitter syntax highlighting for DiffBandit's ANSI pager (`nvim -l`).
--
-- Uses Neovim's built-in `vim.filetype.match` + `vim.treesitter.get_string_parser`
-- (zero buffer allocations) and maps Treesitter capture groups to balanced
-- dark/light RGB palettes designed to stay legible over DiffBandit's add,
-- delete, change, and emphasis backgrounds. Gracefully returns `nil` when no
-- parser or query is installed for the file's language.

local theme_mod = require("diffbandit.pager.theme")

local M = {}

-- Map Treesitter capture prefixes (most specific first) to palette keys.
local CAPTURE_RULES = {
  { "comment", "comment" },
  { "string.escape", "escape" },
  { "string.special", "escape" },
  { "string", "str" },
  { "character", "str" },
  { "keyword", "keyword" },
  { "conditional", "keyword" },
  { "repeat", "keyword" },
  { "exception", "keyword" },
  { "include", "keyword" },
  { "function", "func" },
  { "method", "func" },
  { "constructor", "type" },
  { "type", "type" },
  { "module", "type" },
  { "namespace", "type" },
  { "constant.builtin", "builtin" },
  { "constant", "constant" },
  { "boolean", "constant" },
  { "number", "number" },
  { "float", "number" },
  { "variable.builtin", "builtin" },
  { "variable.member", "property" },
  { "property", "property" },
  { "field", "property" },
  { "operator", "operator" },
  { "punctuation", "punctuation" },
  { "tag.attribute", "attr" },
  { "tag", "tag" },
  { "attribute", "attr" },
  { "label", "label" },
  { "markup.heading", "func" },
  { "markup.link", "str" },
  { "markup.raw", "str" },
}

local capture_key_cache = {}
local query_cache = {}
local lang_cache = {}

local function capture_palette_key(name)
  local cached = capture_key_cache[name]
  if cached ~= nil then
    return cached or nil
  end
  for i = 1, #CAPTURE_RULES do
    local prefix = CAPTURE_RULES[i][1]
    if name == prefix or name:sub(1, #prefix + 1) == prefix .. "." then
      capture_key_cache[name] = CAPTURE_RULES[i][2]
      return CAPTURE_RULES[i][2]
    end
  end
  capture_key_cache[name] = false
  return nil
end

local function detect_lang(filename)
  if not filename or filename == "" or filename == "/dev/null" then
    return nil
  end
  if not (vim and vim.filetype and vim.treesitter) then
    return nil
  end
  local ext = filename:match("%.([^./\\]+)$") or filename:match("([^/\\]+)$")
  local cache_key = ext or filename
  if lang_cache[cache_key] ~= nil then
    return lang_cache[cache_key] or nil
  end
  local ok_ft, ft = pcall(vim.filetype.match, { filename = filename })
  if not ok_ft or not ft or ft == "" then
    lang_cache[cache_key] = false
    return nil
  end
  local lang = ft
  if vim.treesitter.language and vim.treesitter.language.get_lang then
    local ok_l, mapped = pcall(vim.treesitter.language.get_lang, ft)
    if ok_l and mapped and mapped ~= "" then
      lang = mapped
    end
  end
  lang_cache[cache_key] = lang
  return lang
end

local function get_query(lang)
  if query_cache[lang] ~= nil then
    return query_cache[lang] or nil
  end
  local ok, query = pcall(vim.treesitter.query.get, lang, "highlights")
  if not ok or not query then
    query_cache[lang] = false
    return nil
  end
  query_cache[lang] = query
  return query
end

--- Compute per-line syntax foreground color spans for `lines`.
--- Returns `per_line[1..#lines] = { { start_byte_1based, end_byte_1based_incl, rgb }, ... }`
--- or `nil` if syntax highlighting is unavailable for this file.
--- `palette_override` is an optional table mapping capture keys (comment, keyword,
--- func, str, ...) to `{ r, g, b }` from the user's Neovim colorscheme.
function M.highlight_lines(filename, lines, theme, palette_override)
  if not lines or #lines == 0 then
    return nil
  end
  if not (vim and vim.treesitter and vim.treesitter.get_string_parser) then
    return nil
  end
  local lang = detect_lang(filename)
  if not lang then
    return nil
  end
  local query = get_query(lang)
  if not query then
    return nil
  end

  local source = table.concat(lines, "\n")
  local ok_p, parser = pcall(vim.treesitter.get_string_parser, source, lang)
  if not ok_p or not parser then
    return nil
  end
  local ok_t, trees = pcall(parser.parse, parser)
  if not ok_t or not trees or not trees[1] then
    return nil
  end

  local palette = palette_override or theme_mod.DEFAULTS[theme == "light" and "light" or "dark"].syntax
  local per_line = {}
  local root = trees[1]:root()

  for id, node in query:iter_captures(root, source, 0, #lines) do
    local name = query.captures[id]
    local key = name and capture_palette_key(name)
    if key then
      local rgb = palette[key]
      if rgb then
        local sr, sc, er, ec = node:range()
        if sr >= 0 and er >= sr then
          local first_row = sr + 1
          local last_row = math.min(#lines, er + 1)
          for row = first_row, last_row do
            local line = lines[row]
            if line and #line > 0 then
              local s = (row == first_row) and (sc + 1) or 1
              local e = (row == last_row) and ec or #line
              if s <= e and s <= #line then
                e = math.min(e, #line)
                local list = per_line[row]
                if not list then
                  list = {}
                  per_line[row] = list
                end
                list[#list + 1] = { s, e, rgb }
              end
            end
          end
        end
      end
    end
  end

  return per_line
end

return M
