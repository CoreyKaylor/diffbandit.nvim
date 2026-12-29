-- Local diff review comments and agent-friendly export for DiffBandit:
-- Works on any non-PR diff session (working tree, staged, commit, compare,
-- file diff, or folder diff) with Bezier-safe EOL extmarks, sidebar badges,
-- floating Composer / Drawer / Inbox / Export modals, clipboard copy, file
-- export, and unexported-drafts close guard.
local config_mod = require("diffbandit.config")
local nvim = require("diffbandit.util.nvim")
local ui = require("diffbandit.util.ui")
local keyhelp = require("diffbandit.util.keyhelp")
local graph_overlay = require("diffbandit.util.graph_overlay")

local M = {}

local LOCAL_REVIEW_NS = vim.api.nvim_create_namespace("DiffBanditLocalReview")
local MODAL_NS = vim.api.nvim_create_namespace("DiffBanditLocalReviewModal")
local line_builder = graph_overlay.line_builder

M.NS = LOCAL_REVIEW_NS

local FORMAT_ORDER = { "markdown", "compact", "json" }

local FORMAT_LABELS = {
  markdown = "Markdown",
  compact = "Compact",
  json = "JSON",
}

local function normalize_format(fmt)
  local lower = tostring(fmt or "markdown"):lower()
  if lower == "md" or lower == "markdown" then
    return "markdown"
  elseif lower == "compact" then
    return "compact"
  elseif lower == "json" then
    return "json"
  end
  return "markdown"
end

local function default_filename_for(fmt)
  if normalize_format(fmt) == "json" then
    return ".diffbandit-review.json"
  end
  return ".diffbandit-review.md"
end

local function snippet(text, max_len)
  max_len = max_len or 48
  local first = ""
  for line in ((text or "") .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    local t = vim.trim(line)
    if t ~= "" and not vim.startswith(t, "```") then
      first = t
      break
    end
  end
  if first == "" then
    first = vim.trim((text or ""):match("^[^\r\n]*") or "")
  end
  return ui.truncate_dotted(first, max_len)
end

local EXT_LANG = {
  rs = "rust",
  lua = "lua",
  ts = "ts",
  tsx = "tsx",
  js = "js",
  mjs = "js",
  cjs = "js",
  jsx = "jsx",
  py = "python",
  pyi = "python",
  go = "go",
  rb = "ruby",
  sh = "bash",
  bash = "bash",
  zsh = "zsh",
  fish = "fish",
  json = "json",
  jsonc = "json",
  toml = "toml",
  yaml = "yaml",
  yml = "yaml",
  md = "markdown",
  markdown = "markdown",
  c = "c",
  h = "c",
  cc = "cpp",
  cpp = "cpp",
  cxx = "cpp",
  hpp = "cpp",
  hh = "cpp",
  java = "java",
  kt = "kotlin",
  kts = "kotlin",
  swift = "swift",
  zig = "zig",
  css = "css",
  scss = "scss",
  html = "html",
  htm = "html",
  xml = "xml",
  svg = "xml",
  sql = "sql",
  kdl = "kdl",
  vim = "vim",
  nix = "nix",
  tf = "hcl",
}

function M.lang_for_path(path)
  local file = tostring(path or ""):match("[^/\\]+$") or ""
  local lower = file:lower()
  if lower == "dockerfile" then
    return "dockerfile"
  elseif lower == "makefile" or lower == "gnumakefile" then
    return "makefile"
  elseif lower == "cmakelists.txt" then
    return "cmake"
  elseif lower == "cargo.lock" then
    return "toml"
  end
  local ext = lower:match("%.([^.]+)$") or ""
  return EXT_LANG[ext] or ""
end

local function safe_fence_for_context(code_context)
  local max_ticks = 2
  for _, ctx in ipairs(code_context or {}) do
    local text = ctx.text or ""
    for run in text:gmatch("`+") do
      if #run > max_ticks then
        max_ticks = #run
      end
    end
  end
  return string.rep("`", max_ticks + 1)
end

local function line_range_label(c)
  if c.start_line and c.start_line < c.line then
    return string.format("L%d-L%d", c.start_line, c.line)
  end
  return string.format("L%d", c.line)
end

local function format_markdown_comment(c)
  local out = {}
  local side_note = (c.side == "LEFT") and " (old/deleted)" or ""
  out[#out + 1] = string.format("#### `%s:%s`%s", c.path, line_range_label(c), side_note)

  if c.code_context and #c.code_context > 0 then
    local lang = M.lang_for_path(c.path)
    local max_ln = 1
    for _, ctx in ipairs(c.code_context) do
      if (ctx.line or 1) > max_ln then
        max_ln = ctx.line
      end
    end
    local width = #tostring(max_ln)
    local fence = safe_fence_for_context(c.code_context)
    out[#out + 1] = fence .. lang
    for _, ctx in ipairs(c.code_context) do
      out[#out + 1] = string.format("%" .. width .. "d | %s", ctx.line or 1, ctx.text or "")
    end
    out[#out + 1] = fence
  end

  out[#out + 1] = vim.trim(c.body or "")
  return table.concat(out, "\n") .. "\n"
end

local function format_compact_comment(c)
  local side_note = (c.side == "LEFT") and " (old/deleted)" or ""
  local body = vim.trim(c.body or "")
  local lines = {}
  for l in (body .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    lines[#lines + 1] = l
  end
  local out = {
    string.format("- `%s:%s`%s: %s", c.path, line_range_label(c), side_note, lines[1] or ""),
  }
  for i = 2, #lines do
    out[#out + 1] = "  " .. lines[i]
  end
  return table.concat(out, "\n") .. "\n"
end

local function json_str(s)
  return vim.json.encode(tostring(s or ""))
end

local function format_json_comment(c, indent)
  local inner = indent .. "  "
  local lines = {
    indent .. "{",
    inner .. '"id": ' .. tostring(c.id) .. ",",
    inner .. '"path": ' .. json_str(c.path) .. ",",
    inner .. '"side": ' .. json_str(c.side) .. ",",
    inner .. '"start_line": ' .. (c.start_line and tostring(c.start_line) or "null") .. ",",
    inner .. '"line": ' .. tostring(c.line) .. ",",
    inner .. '"is_suggestion": ' .. (c.is_suggestion and "true" or "false") .. ",",
  }
  local ctx = c.code_context or {}
  if #ctx == 0 then
    lines[#lines + 1] = inner .. '"code_context": [],'
  else
    lines[#lines + 1] = inner .. '"code_context": ['
    for i, item in ipairs(ctx) do
      local comma = (i < #ctx) and "," or ""
      lines[#lines + 1] = string.format(
        '%s  {"line": %d, "text": %s}%s',
        inner,
        item.line or 1,
        json_str(item.text),
        comma
      )
    end
    lines[#lines + 1] = inner .. "],"
  end
  lines[#lines + 1] = inner .. '"body": ' .. json_str(vim.trim(c.body or ""))
  lines[#lines + 1] = indent .. "}"
  return table.concat(lines, "\n")
end

function M.format_single_comment(comment, fmt)
  fmt = normalize_format(fmt)
  if fmt == "compact" then
    return format_compact_comment(comment)
  elseif fmt == "json" then
    return format_json_comment(comment, "") .. "\n"
  end
  return format_markdown_comment(comment)
end

-- Format a PR Review's staged comments using the same agent-friendly formats.
function M.format_staged_pr_review(pr_number, staged, fmt)
  local temp = M.new(nil, { scope_label = "PR #" .. tostring(pr_number) })
  temp.body = (staged and staged.body) or ""
  for _, c in ipairs((staged and staged.comments) or {}) do
    temp:add_comment(c.path, c.side or "RIGHT", c.start_line, c.line, c.body, false, {})
  end
  return temp:format_export(fmt or "markdown")
end

local function open_float(title, lines, marks, opts)
  opts = opts or {}
  local editable = opts.editable == true
  local width = opts.width
    or math.min(math.max(64, math.floor(vim.o.columns * 0.72)), math.max(40, vim.o.columns - 6))
  local height = opts.height
    or math.min(math.max(12, #(lines or {}) + 2), math.max(8, vim.o.lines - 6))

  local buf = vim.api.nvim_create_buf(false, true)
  nvim.set_buffer_options(buf, {
    buftype = "nofile",
    bufhidden = "wipe",
    swapfile = false,
    modifiable = true,
    filetype = opts.filetype or "diffbandit-review-modal",
  })
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines or { "" })
  if marks and #marks > 0 then
    for _, m in ipairs(marks) do
      pcall(vim.api.nvim_buf_add_highlight, buf, MODAL_NS, m[4], m[1], m[2], m[3])
    end
  end
  if not editable then
    nvim.set_buffer_options(buf, { modifiable = false })
  end

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = math.max(1, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(1, math.floor((vim.o.columns - width) / 2)),
    width = width,
    height = height,
    style = "minimal",
    border = "rounded",
    title = " " .. tostring(title) .. " ",
    title_pos = "center",
    footer = opts.footer and (" " .. opts.footer .. " ") or nil,
    footer_pos = opts.footer and "center" or nil,
    zindex = 260,
  })
  pcall(vim.api.nvim_set_option_value, "cursorline", not editable, { win = win })
  pcall(vim.api.nvim_set_option_value, "wrap", opts.wrap ~= false, { win = win })
  pcall(vim.api.nvim_set_option_value, "linebreak", true, { win = win })

  local function close()
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
  end

  if not editable then
    local close_lhs
    if opts.close_key == nil then
      close_lhs = "q"
    elseif opts.close_key and opts.close_key ~= "" then
      close_lhs = opts.close_key
    end
    for _, lhs in ipairs({ "<Esc>", close_lhs or "" }) do
      if lhs ~= "" then
        vim.keymap.set("n", lhs, close, { buffer = buf, nowait = true, silent = true })
      end
    end
  end
  return buf, win, close
end

local LocalReview = {}
LocalReview.__index = LocalReview

local function infer_scope_label(session)
  if not session then
    return "local diff"
  end
  local q = session.file_queue
  if q and q.opts and q.opts.title and q.opts.title ~= "" then
    return q.opts.title
  end
  if q and q.kind == "git" then
    local mode = q.opts and q.opts.mode or "all"
    if mode == "staged" then
      return "staged"
    elseif mode == "rev" then
      return "revision diff"
    end
    return "working tree"
  end
  return "file diff"
end

function M.new(session, opts)
  opts = opts or {}
  local cfg = config_mod.section(session and session.config or nil, "review")
  local self = setmetatable({
    session = session,
    scope_label = opts.scope_label or infer_scope_label(session),
    body = "",
    comments = {},
    next_id = 1,
    format = normalize_format(opts.default_format or cfg.default_format or "markdown"),
    default_export_path = opts.default_export_path or cfg.default_export_path,
    register = opts.register or cfg.register or "+",
    dirty_since_export = false,
    force_closing = false,
    last_inbox_row = 1,
  }, LocalReview)
  return self
end

function LocalReview:close_key()
  return config_mod.close_key(self.session and self.session.config or nil)
end

function LocalReview:keys()
  local cfg = config_mod.section(self.session and self.session.config or nil, "review")
  return cfg.keys or {}
end

function LocalReview:has_content()
  return #self.comments > 0 or vim.trim(self.body or "") ~= ""
end

function LocalReview:has_unexported_work()
  return self.dirty_since_export and self:has_content()
end

function LocalReview:mark_dirty()
  self.dirty_since_export = self:has_content()
end

function LocalReview:mark_exported()
  self.dirty_since_export = false
end

function LocalReview:clear()
  self.comments = {}
  self.body = ""
  self.dirty_since_export = false
  self:sync_ui()
end

function LocalReview:add_comment(path, side, start_line, line, body, is_suggestion, code_context)
  body = vim.trim(body or "")
  if body == "" then
    return nil
  end
  local id = self.next_id
  self.next_id = id + 1
  local entry = {
    id = id,
    path = path,
    side = (side or "RIGHT"):upper(),
    start_line = (start_line and start_line < line) and start_line or nil,
    line = line,
    body = body,
    is_suggestion = is_suggestion == true,
    code_context = code_context or {},
  }
  self.comments[#self.comments + 1] = entry
  self:mark_dirty()
  self:sync_ui()
  return entry
end

function LocalReview:update_comment(id, new_body)
  new_body = vim.trim(new_body or "")
  if new_body == "" then
    return false
  end
  for _, c in ipairs(self.comments) do
    if c.id == id then
      c.body = new_body
      self:mark_dirty()
      self:sync_ui()
      return true
    end
  end
  return false
end

function LocalReview:remove_comment(id)
  for idx, c in ipairs(self.comments) do
    if c.id == id then
      table.remove(self.comments, idx)
      self:mark_dirty()
      self:sync_ui()
      return true
    end
  end
  return false
end

function LocalReview:count_for_file(path)
  local count = 0
  for _, c in ipairs(self.comments) do
    if not path or c.path == path then
      count = count + 1
    end
  end
  return count
end

function LocalReview:sidebar_badge(path)
  local n = self:count_for_file(path)
  if n > 0 then
    return "✎" .. tostring(n)
  end
  return ""
end

function LocalReview:items_at_line(path, side, line)
  local out = {}
  local want_side = side and side:upper() or nil
  for _, c in ipairs(self.comments) do
    if c.path == path and (not want_side or c.side == want_side) then
      local start_l = c.start_line or c.line
      if not line or (line >= start_l and line <= c.line) then
        out[#out + 1] = c
      end
    end
  end
  return out
end

function LocalReview:current_path()
  local s = self.session
  if not s then
    return nil
  end
  if s.file_queue and s.file_queue.entries then
    local entry = s.file_queue.entries[s.file_queue_index or s.file_queue.index or 1]
    if entry and entry.path then
      return entry.path
    end
  end
  if s.right and s.right.git_relpath and s.right.git_relpath ~= "" then
    return s.right.git_relpath
  end
  if s.right and s.right.path and s.right.path ~= "" then
    return s.right.path
  end
  if s.left and s.left.path and s.left.path ~= "" then
    return s.left.path
  end
  return "diff"
end

function LocalReview:grouped_by_file()
  local order = {}
  local seen = {}
  for _, c in ipairs(self.comments) do
    if not seen[c.path] then
      seen[c.path] = true
      order[#order + 1] = c.path
    end
  end
  local groups = {}
  for _, path in ipairs(order) do
    local items = {}
    for _, c in ipairs(self.comments) do
      if c.path == path then
        items[#items + 1] = c
      end
    end
    table.sort(items, function(a, b)
      local sa = a.start_line or a.line
      local sb = b.start_line or b.line
      if sa ~= sb then
        return sa < sb
      end
      if a.line ~= b.line then
        return a.line < b.line
      end
      return a.id < b.id
    end)
    groups[#groups + 1] = { path = path, items = items }
  end
  return groups
end

function LocalReview:format_export(fmt)
  fmt = normalize_format(fmt or self.format)
  if fmt == "json" then
    local out = {
      "{",
      '  "scope": ' .. json_str(self.scope_label) .. ",",
      '  "summary": ' .. json_str(vim.trim(self.body or "")) .. ",",
    }
    if #self.comments == 0 then
      out[#out + 1] = '  "comments": []'
    else
      out[#out + 1] = '  "comments": ['
      for i, c in ipairs(self.comments) do
        local block = format_json_comment(c, "    ")
        if i < #self.comments then
          block = block .. ","
        end
        out[#out + 1] = block
      end
      out[#out + 1] = "  ]"
    end
    out[#out + 1] = "}"
    return table.concat(out, "\n") .. "\n"
  end

  local parts = {}
  local summary = vim.trim(self.body or "")
  if fmt == "compact" then
    if summary ~= "" then
      parts[#parts + 1] = summary .. "\n"
      if #self.comments > 0 then
        parts[#parts + 1] = "\n"
      end
    end
    for _, g in ipairs(self:grouped_by_file()) do
      for _, c in ipairs(g.items) do
        parts[#parts + 1] = format_compact_comment(c)
      end
    end
    return table.concat(parts, "")
  end

  -- Rich Markdown (default)
  if summary ~= "" then
    parts[#parts + 1] = "## Review Summary\n\n" .. summary .. "\n"
  end
  for _, g in ipairs(self:grouped_by_file()) do
    if #parts > 0 then
      parts[#parts + 1] = "\n"
    end
    parts[#parts + 1] = "### " .. g.path .. "\n"
    for _, c in ipairs(g.items) do
      parts[#parts + 1] = "\n" .. format_markdown_comment(c)
    end
  end
  return table.concat(parts, "")
end

function LocalReview:copy_to_clipboard(text)
  local reg = self.register or "+"
  local ok = pcall(vim.fn.setreg, reg, text)
  if not ok or reg ~= '"' then
    pcall(vim.fn.setreg, '"', text)
  end
  return ok and reg or '"'
end

function LocalReview:resolved_export_path(fmt)
  local p = self.default_export_path
  if p and vim.trim(p) ~= "" then
    return p
  end
  return default_filename_for(fmt or self.format)
end

function LocalReview:write_to_file(raw_path, text)
  local trimmed = vim.trim(raw_path or "")
  if trimmed == "" then
    return nil, "export file path cannot be empty"
  end
  local path = trimmed
  if not vim.startswith(path, "/") and not path:match("^%a:[\\/]") then
    local root = self.session and self.session.file_queue and self.session.file_queue.root
    if root and root ~= "" then
      path = root .. "/" .. path
    end
  end
  local parent = vim.fn.fnamemodify(path, ":h")
  if parent and parent ~= "" and vim.fn.isdirectory(parent) == 0 then
    pcall(vim.fn.mkdir, parent, "p")
  end
  local f, err = io.open(path, "wb")
  if not f then
    return nil, tostring(err)
  end
  f:write(text)
  f:close()
  return path, nil
end

-- Bezier-safe inline indicators: paints EOL virtual text only (NEVER virt_lines)
-- so source line counts and Kitty Bezier ribbons stay pixel-aligned.
function LocalReview:paint_inline_comments()
  local s = self.session
  if not s or s.disposed then
    return
  end
  local path = self:current_path()
  local function paint_side(buf, side)
    if not buf or not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    vim.api.nvim_buf_clear_namespace(buf, LOCAL_REVIEW_NS, 0, -1)
    if not path then
      return
    end
    local line_count = vim.api.nvim_buf_line_count(buf)
    local by_line = {}
    for _, c in ipairs(self.comments) do
      if c.path == path and c.side == side and c.line then
        local l = math.max(1, math.min(c.line, line_count))
        by_line[l] = by_line[l] or {}
        by_line[l][#by_line[l] + 1] = c
      end
    end
    for l, list in pairs(by_line) do
      local c0 = list[1]
      local range_tag = c0.start_line and string.format("L%d-%d ", c0.start_line, c0.line) or ""
      local kind = c0.is_suggestion and "suggestion" or "comment"
      local extra = #list > 1 and string.format(" (+%d)", #list - 1) or ""
      local text = string.format('   ✎ %s%s%s: "%s"', range_tag, kind, extra, snippet(c0.body, 36))
      pcall(vim.api.nvim_buf_set_extmark, buf, LOCAL_REVIEW_NS, l - 1, 0, {
        virt_text = { { text, "DiffBanditLogAdded" } },
        virt_text_pos = "eol",
        priority = 180,
      })
    end
  end

  paint_side(s.left_buf, "LEFT")
  paint_side(s.right_buf, "RIGHT")
end

function LocalReview:sync_ui()
  local s = self.session
  if not s or s.disposed then
    return
  end
  self:paint_inline_comments()
  local panel = require("diffbandit.panel")
  if s.panel then
    panel.render_nav(s, s.file_queue_index)
  end
end

function LocalReview:cursor_context(visual_range)
  local s = self.session
  local path = self:current_path()
  if not s or not path then
    return nil
  end
  local win = vim.api.nvim_get_current_win()
  local side = (win == s.left_win) and "LEFT" or "RIGHT"
  local buf = (side == "LEFT") and s.left_buf or s.right_buf
  local start_line, end_line
  if visual_range then
    start_line, end_line = visual_range[1], visual_range[2]
  else
    local l = (win == s.left_win or win == s.right_win) and vim.api.nvim_win_get_cursor(win)[1] or 1
    start_line, end_line = l, l
  end
  if start_line > end_line then
    start_line, end_line = end_line, start_line
  end
  local raw_lines = {}
  if buf and vim.api.nvim_buf_is_valid(buf) then
    raw_lines = vim.api.nvim_buf_get_lines(buf, start_line - 1, end_line, false)
  end
  local code_context = {}
  for i, txt in ipairs(raw_lines) do
    code_context[#code_context + 1] = { line = start_line + i - 1, text = txt }
  end
  return {
    path = path,
    side = side,
    start_line = start_line,
    line = end_line,
    lines = raw_lines,
    code_context = code_context,
  }
end

function LocalReview:open_composer(kind, opts)
  opts = opts or {}
  local title, initial_lines
  if kind == "edit" and opts.comment then
    local c = opts.comment
    title = string.format("Edit Review Comment · %s:%s", c.path, line_range_label(c))
    initial_lines = {}
    for l in ((c.body or "") .. "\n"):gmatch("([^\r\n]*)\r?\n") do
      initial_lines[#initial_lines + 1] = l
    end
    if #initial_lines == 0 then
      initial_lines[1] = ""
    end
  elseif kind == "suggestion" then
    local loc = opts.start_line and opts.start_line < opts.line
      and string.format("%s L%d-%d", opts.path, opts.start_line, opts.line)
      or string.format("%s L%d", opts.path, opts.line)
    title = "Add Code Suggestion · " .. loc
    local fence = safe_fence_for_context(opts.code_context)
    initial_lines = { fence .. "suggestion" }
    for _, l in ipairs(opts.lines or { "" }) do
      initial_lines[#initial_lines + 1] = l
    end
    initial_lines[#initial_lines + 1] = fence
  else
    local side_lbl = (opts.side == "LEFT") and "OLD" or "NEW"
    local loc = opts.start_line and opts.start_line < opts.line
      and string.format("%s:%s L%d-%d", opts.path, side_lbl, opts.start_line, opts.line)
      or string.format("%s:%s L%d", opts.path, side_lbl, opts.line)
    title = "Add Local Review Comment · " .. loc
    initial_lines = { "" }
  end

  local close_key = self:close_key()
  local cancel_hint = close_key and (close_key .. " / Esc") or "Esc"
  local buf, win, close = open_float(title, initial_lines, nil, {
    editable = true,
    height = math.max(8, math.min(18, #initial_lines + 6)),
    filetype = "markdown",
    footer = "Ctrl-s: save · " .. cancel_hint .. " (normal): cancel",
  })

  local function save()
    local body = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
    if body == "" then
      nvim.notify_warn("Comment body is empty", "DiffBandit review")
      return
    end
    close()
    if kind == "edit" and opts.comment then
      self:update_comment(opts.comment.id, body)
      nvim.notify_info("Updated local review comment", "DiffBandit review")
    else
      self:add_comment(
        opts.path,
        opts.side,
        opts.start_line,
        opts.line,
        body,
        kind == "suggestion",
        opts.code_context
      )
      nvim.notify_info(
        string.format("Added review comment (%d total; gy copy, gR export)", #self.comments),
        "DiffBandit review"
      )
    end
    if type(opts.on_done) == "function" then
      opts.on_done()
    end
  end

  for _, mode in ipairs({ "n", "i" }) do
    vim.keymap.set(mode, "<C-s>", save, { buffer = buf, nowait = true, silent = true })
  end
  if close_key then
    vim.keymap.set("n", close_key, close, { buffer = buf, nowait = true, silent = true })
  end
  vim.keymap.set("n", "<Esc>", close, { buffer = buf, nowait = true, silent = true })

  if kind == "suggestion" and vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_win_set_cursor, win, { math.min(2, #initial_lines), 0 })
  end
  return buf, win
end

function LocalReview:open_drawer()
  local ctx = self:cursor_context()
  if not ctx then
    return nil
  end
  local items = self:items_at_line(ctx.path, ctx.side, ctx.line)
  if #items == 0 then
    return nil
  end

  local lines, marks, item_for_row = {}, {}, {}
  local function push(lb, item)
    lines[#lines + 1] = lb.text()
    item_for_row[#lines] = item
    for _, m in ipairs(lb.marks) do
      marks[#marks + 1] = { #lines - 1, m[1], m[2], m[3] }
    end
  end

  for idx, c in ipairs(items) do
    if idx > 1 then
      lines[#lines + 1] = ""
    end
    local dh = line_builder()
    local kind = c.is_suggestion and "✎ SUGGESTION  " or "✎ COMMENT  "
    dh.add(kind, "DiffBanditLogAdded")
    dh.add(string.format("%s:%s (%s)", c.path, line_range_label(c), c.side == "LEFT" and "OLD" or "NEW"), "DiffBanditStatusAccent")
    push(dh, c)
    for _, ctx_line in ipairs(c.code_context or {}) do
      local cl = line_builder()
      cl.add(string.format("  %4d │ %s", ctx_line.line or 1, ctx_line.text or ""), "DiffBanditMutedText")
      push(cl, c)
    end
    for raw in ((c.body or "") .. "\n"):gmatch("([^\r\n]*)\r?\n") do
      local bl = line_builder()
      bl.add("    " .. raw)
      push(bl, c)
    end
  end

  local close_key = self:close_key()
  local close_hint = close_key and (close_key .. ":close") or "Esc:close"
  local buf, win, close = open_float(
    string.format("Review Comments · %s L%d", ctx.path, ctx.line),
    lines,
    marks,
    { footer = "c:add · e:edit · d:delete · y:copy · " .. close_hint, close_key = close_key or false }
  )

  local function current_item()
    local row = vim.api.nvim_win_get_cursor(win)[1]
    return item_for_row[row] or items[1]
  end

  vim.keymap.set("n", "c", function()
    close()
    self:open_composer("comment", ctx)
  end, { buffer = buf, nowait = true, silent = true })

  vim.keymap.set("n", "e", function()
    local c = current_item()
    if not c then
      return
    end
    close()
    self:open_composer("edit", { comment = c })
  end, { buffer = buf, nowait = true, silent = true })

  vim.keymap.set("n", "d", function()
    local c = current_item()
    if not c then
      return
    end
    self:remove_comment(c.id)
    close()
    nvim.notify_info("Deleted local review comment", "DiffBandit review")
  end, { buffer = buf, nowait = true, silent = true })

  vim.keymap.set("n", "y", function()
    local c = current_item()
    if not c then
      return
    end
    local txt = M.format_single_comment(c, self.format)
    local reg = self:copy_to_clipboard(txt)
    nvim.notify_info(string.format("Copied comment to register %s", reg), "DiffBandit review")
  end, { buffer = buf, nowait = true, silent = true })

  return buf, win
end

function LocalReview:jump_to_location(path, side, line)
  local s = self.session
  if not s or s.disposed then
    return false
  end
  if s.file_queue and s.file_queue.entries then
    for idx, e in ipairs(s.file_queue.entries) do
      if e.path == path then
        if s.file_queue_index ~= idx then
          s:goto_queue_file(idx, "top")
        end
        break
      end
    end
  end
  local is_left = (side or "RIGHT"):upper() == "LEFT"
  local win = is_left and s.left_win or s.right_win
  local buf = is_left and s.left_buf or s.right_buf
  if win and vim.api.nvim_win_is_valid(win) and buf and vim.api.nvim_buf_is_valid(buf) then
    local max_l = math.max(1, vim.api.nvim_buf_line_count(buf))
    local clamped = math.max(1, math.min(line or 1, max_l))
    pcall(vim.api.nvim_set_current_win, win)
    pcall(vim.api.nvim_win_set_cursor, win, { clamped, 0 })
    pcall(vim.cmd, "normal! zz")
  end
  self:paint_inline_comments()
  return true
end

function LocalReview:jump_comment(delta)
  if #self.comments == 0 then
    nvim.notify_info("No local review comments yet", "DiffBandit review")
    return false
  end
  local s = self.session
  local entries = (s and s.file_queue and s.file_queue.entries) or {}
  local file_order = {}
  for idx, e in ipairs(entries) do
    file_order[e.path] = idx
  end
  local targets = {}
  for _, c in ipairs(self.comments) do
    targets[#targets + 1] = {
      path = c.path,
      side = c.side,
      line = c.line,
      order = file_order[c.path] or 9999,
    }
  end
  table.sort(targets, function(a, b)
    if a.order ~= b.order then
      return a.order < b.order
    end
    if a.path ~= b.path then
      return a.path < b.path
    end
    if a.line ~= b.line then
      return a.line < b.line
    end
    return a.side < b.side
  end)

  local cur_path = self:current_path() or ""
  local cur_order = file_order[cur_path] or 0
  local cur_win = vim.api.nvim_get_current_win()
  local cur_line = vim.api.nvim_win_is_valid(cur_win) and vim.api.nvim_win_get_cursor(cur_win)[1] or 0

  local pick = nil
  if (delta or 1) >= 0 then
    for _, t in ipairs(targets) do
      if t.order > cur_order
          or (t.order == cur_order and (t.path > cur_path or (t.path == cur_path and t.line > cur_line))) then
        pick = t
        break
      end
    end
    pick = pick or targets[1]
  else
    for i = #targets, 1, -1 do
      local t = targets[i]
      if t.order < cur_order
          or (t.order == cur_order and (t.path < cur_path or (t.path == cur_path and t.line < cur_line))) then
        pick = t
        break
      end
    end
    pick = pick or targets[#targets]
  end
  return self:jump_to_location(pick.path, pick.side, pick.line)
end

function LocalReview:quick_copy(fmt)
  if not self:has_content() then
    nvim.notify_info("No local review comments to copy", "DiffBandit review")
    return nil
  end
  fmt = normalize_format(fmt or self.format)
  local text = self:format_export(fmt)
  local reg = self:copy_to_clipboard(text)
  self:mark_exported()
  local n = #self.comments
  nvim.notify_info(
    string.format(
      "Copied %d review comment%s (%s) to register %s",
      n,
      n == 1 and "" or "s",
      FORMAT_LABELS[fmt] or fmt,
      reg
    ),
    "DiffBandit review"
  )
  return text
end

function LocalReview:inbox_row_for_cursor()
  if #self.comments == 0 then
    return 1
  end
  local ctx = self:cursor_context()
  if ctx and ctx.path then
    for idx, c in ipairs(self.comments) do
      local start_l = c.start_line or c.line
      if c.path == ctx.path and c.side == ctx.side and ctx.line >= start_l and ctx.line <= c.line then
        return idx
      end
    end
    for idx, c in ipairs(self.comments) do
      local start_l = c.start_line or c.line
      if c.path == ctx.path and ctx.line >= start_l and ctx.line <= c.line then
        return idx
      end
    end
    local best_idx, best_dist = nil, math.huge
    for idx, c in ipairs(self.comments) do
      if c.path == ctx.path then
        local d = math.abs((c.line or 1) - (ctx.line or 1))
        if d < best_dist then
          best_idx, best_dist = idx, d
        end
      end
    end
    if best_idx then
      return best_idx
    end
  end
  return math.max(1, math.min(self.last_inbox_row or 1, #self.comments))
end

function LocalReview:open_inbox()
  local initial_row = self:inbox_row_for_cursor()
  local lines, marks, row_map = {}, {}, {}
  if #self.comments == 0 then
    lines[1] = "  No local review comments yet."
    marks[1] = { 0, 0, #lines[1], "DiffBanditMutedText" }
  else
    for _, c in ipairs(self.comments) do
      local lb = line_builder()
      lb.add(" ✎ ", "DiffBanditLogAdded")
      local side_tag = c.side == "LEFT" and " (OLD)" or ""
      lb.add(string.format("%s:%s%s", c.path, line_range_label(c), side_tag), "DiffBanditStatusAccent")
      lb.add("  " .. (c.is_suggestion and "[suggest] " or ""), "DiffBanditMutedText")
      lb.add(snippet(c.body, 52))
      lines[#lines + 1] = lb.text()
      for _, m in ipairs(lb.marks) do
        marks[#marks + 1] = { #lines - 1, m[1], m[2], m[3] }
      end
      row_map[#lines] = c
    end
  end

  local close_key = self:close_key()
  local close_hint = close_key and (close_key .. ":close") or "Esc:close"
  local buf, win, close = open_float(
    string.format("Local Review Comments (%d)", #self.comments),
    lines,
    marks,
    {
      footer = "Enter:jump · e:edit · d:delete · y:copy all · R:export · " .. close_hint,
      wrap = false,
      close_key = close_key or false,
    }
  )

  if #self.comments > 0 and vim.api.nvim_win_is_valid(win) then
    local row = math.max(1, math.min(initial_row, #self.comments))
    self.last_inbox_row = row
    pcall(vim.api.nvim_win_set_cursor, win, { row, 0 })
  end

  vim.keymap.set("n", "<CR>", function()
    local row = vim.api.nvim_win_get_cursor(win)[1]
    local c = row_map[row]
    if not c then
      return
    end
    self.last_inbox_row = row
    close()
    self:jump_to_location(c.path, c.side, c.line)
  end, { buffer = buf, nowait = true, silent = true })

  vim.keymap.set("n", "e", function()
    local c = row_map[vim.api.nvim_win_get_cursor(win)[1]]
    if not c then
      return
    end
    close()
    self:open_composer("edit", {
      comment = c,
      on_done = function()
        self:open_inbox()
      end,
    })
  end, { buffer = buf, nowait = true, silent = true })

  vim.keymap.set("n", "d", function()
    local c = row_map[vim.api.nvim_win_get_cursor(win)[1]]
    if not c then
      return
    end
    self:remove_comment(c.id)
    close()
    self:open_inbox()
  end, { buffer = buf, nowait = true, silent = true })

  vim.keymap.set("n", "y", function()
    self:quick_copy()
  end, { buffer = buf, nowait = true, silent = true })

  vim.keymap.set("n", "R", function()
    close()
    self:open_export_modal()
  end, { buffer = buf, nowait = true, silent = true })

  return buf, win
end

function LocalReview:open_summary_editor(on_done)
  local initial = {}
  if self.body and self.body ~= "" then
    for l in (self.body .. "\n"):gmatch("([^\r\n]*)\r?\n") do
      initial[#initial + 1] = l
    end
  else
    initial[1] = ""
  end
  local close_key = self:close_key()
  local cancel_hint = close_key and (close_key .. " / Esc") or "Esc"
  local buf, win, close = open_float("Overall Review Summary", initial, nil, {
    editable = true,
    height = 10,
    filetype = "markdown",
    footer = "Ctrl-s: save summary · " .. cancel_hint .. " (normal): cancel",
  })

  local function save()
    local next_body = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
    if next_body ~= self.body then
      self.body = next_body
      self:mark_dirty()
    end
    close()
    if type(on_done) == "function" then
      on_done()
    end
  end

  local function cancel()
    close()
    if type(on_done) == "function" then
      on_done()
    end
  end

  for _, mode in ipairs({ "n", "i" }) do
    vim.keymap.set(mode, "<C-s>", save, { buffer = buf, nowait = true, silent = true })
  end
  for _, lhs in ipairs({ "<Esc>", close_key or "" }) do
    if lhs ~= "" then
      vim.keymap.set("n", lhs, cancel, { buffer = buf, nowait = true, silent = true })
    end
  end
  return buf, win
end

function LocalReview:open_export_modal(opts)
  opts = opts or {}
  local fmt_idx = 1
  for i, f in ipairs(FORMAT_ORDER) do
    if f == self.format then
      fmt_idx = i
      break
    end
  end
  local view_mode = opts.view_mode or "preview" -- "preview" | "list"
  local row_map = {}

  local function build_title()
    local pills = {}
    for i, f in ipairs(FORMAT_ORDER) do
      local lbl = (FORMAT_LABELS[f] or f):upper()
      pills[#pills + 1] = i == fmt_idx and ("[" .. lbl .. "]") or lbl
    end
    return string.format(
      "Export Local Review · %s · %d comment%s",
      table.concat(pills, " | "),
      #self.comments,
      #self.comments == 1 and "" or "s"
    )
  end

  local function build_content()
    row_map = {}
    local lines, marks = {}, {}
    local function push(lb, item)
      lines[#lines + 1] = lb.text()
      if item then
        row_map[#lines] = item
      end
      for _, m in ipairs(lb.marks) do
        marks[#marks + 1] = { #lines - 1, m[1], m[2], m[3] }
      end
    end

    local fbar = line_builder()
    fbar.add("Format:  ", "DiffBanditStatusAccent")
    for i, f in ipairs(FORMAT_ORDER) do
      local lbl = string.format("%d:%s", i, FORMAT_LABELS[f] or f)
      if i == fmt_idx then
        fbar.add("[" .. lbl .. "]  ", "DiffBanditLogAdded")
      else
        fbar.add(" " .. lbl .. "   ", "DiffBanditMutedText")
      end
    end
    fbar.add("(1-3 / h/l / Tab / Ctrl-f)", "DiffBanditMutedText")
    push(fbar)

    local sbar = line_builder()
    sbar.add("Summary: ", "DiffBanditStatusAccent")
    local trimmed_summary = vim.trim(self.body or "")
    if trimmed_summary == "" then
      sbar.add("(none — press i to add an overall summary)", "DiffBanditMutedText")
    else
      sbar.add(snippet(trimmed_summary, 72) .. "  (i: edit)")
    end
    push(sbar)

    local sep = line_builder()
    sep.add(string.rep("─", 74), "DiffBanditMutedText")
    push(sep)

    if view_mode == "list" then
      local hdr = line_builder()
      hdr.add(string.format("Inline Comments (%d)", #self.comments), "DiffBanditStatusAccent")
      hdr.add("  [Enter:jump  e:edit  d:delete  v:preview]", "DiffBanditMutedText")
      push(hdr)
      lines[#lines + 1] = ""
      if #self.comments == 0 then
        local empty = line_builder()
        empty.add("  No inline comments yet — press gn (or visual gn) in a diff to add one.", "DiffBanditMutedText")
        push(empty)
      else
        for _, c in ipairs(self.comments) do
          local lb = line_builder()
          lb.add(" ✎ ", "DiffBanditLogAdded")
          local side_tag = c.side == "LEFT" and " (OLD)" or ""
          lb.add(string.format("%s:%s%s", c.path, line_range_label(c), side_tag), "DiffBanditStatusAccent")
          lb.add("  " .. (c.is_suggestion and "[suggest] " or ""), "DiffBanditMutedText")
          lb.add(snippet(c.body, 52))
          push(lb, c)
        end
      end
    else
      local hdr = line_builder()
      hdr.add(
        string.format("Export Preview · %s", FORMAT_LABELS[FORMAT_ORDER[fmt_idx]] or ""),
        "DiffBanditStatusAccent"
      )
      hdr.add("  [v:switch to comments list]", "DiffBanditMutedText")
      push(hdr)
      lines[#lines + 1] = ""
      if not self:has_content() then
        local empty = line_builder()
        empty.add("  No comments or summary yet. Press i to add a summary, or gn in a diff to comment.", "DiffBanditMutedText")
        push(empty)
      else
        local exported = self:format_export(FORMAT_ORDER[fmt_idx])
        for raw in exported:gmatch("([^\r\n]*)\r?\n") do
          local lb = line_builder()
          if vim.startswith(raw, "## ") or vim.startswith(raw, "### ") or vim.startswith(raw, "#### ") then
            lb.add(raw, "DiffBanditStatusAccent")
          elseif vim.startswith(raw, "```") then
            lb.add(raw, "DiffBanditMutedText")
          elseif raw:match("^%s*%d+%s*|") then
            lb.add(raw, "DiffBanditMutedText")
          else
            lb.add(raw)
          end
          push(lb)
        end
      end
    end

    return lines, marks
  end

  local close_key = self:close_key()
  local close_hint = close_key and (close_key .. ":close") or "Esc:close"
  local init_lines, init_marks = build_content()
  local buf, win, close = open_float(build_title(), init_lines, init_marks, {
    editable = false,
    width = math.min(math.max(78, math.floor(vim.o.columns * 0.78)), math.max(48, vim.o.columns - 6)),
    height = math.min(math.max(16, math.floor(vim.o.lines * 0.72)), math.max(10, vim.o.lines - 6)),
    footer = "y/Ctrl-y:copy  Ctrl-s:copy & clear  w/Ctrl-w:file  i:summary  v:list/preview  " .. close_hint,
    wrap = true,
    close_key = close_key or false,
  })

  local function redraw()
    self.format = FORMAT_ORDER[fmt_idx]
    if not (vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_win_is_valid(win)) then
      return
    end
    local lines, marks = build_content()
    nvim.set_buffer_options(buf, { modifiable = true })
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.api.nvim_buf_clear_namespace(buf, MODAL_NS, 0, -1)
    for _, m in ipairs(marks) do
      pcall(vim.api.nvim_buf_add_highlight, buf, MODAL_NS, m[4], m[1], m[2], m[3])
    end
    nvim.set_buffer_options(buf, { modifiable = false })
    pcall(vim.api.nvim_win_set_config, win, {
      title = " " .. build_title() .. " ",
      title_pos = "center",
    })
  end

  local function do_copy(clear_after)
    self.format = FORMAT_ORDER[fmt_idx]
    if not self:has_content() then
      nvim.notify_warn("Nothing to export yet (add a summary or inline comments)", "DiffBandit review")
      return
    end
    local text = self:format_export(self.format)
    local reg = self:copy_to_clipboard(text)
    local count = #self.comments
    close()
    if clear_after then
      self:clear()
      nvim.notify_info(
        string.format(
          "Copied %d comment%s (%s) to register %s and cleared drafts",
          count,
          count == 1 and "" or "s",
          FORMAT_LABELS[self.format] or self.format,
          reg
        ),
        "DiffBandit review"
      )
    else
      self:mark_exported()
      nvim.notify_info(
        string.format(
          "Copied %d comment%s (%s, drafts kept) to register %s",
          count,
          count == 1 and "" or "s",
          FORMAT_LABELS[self.format] or self.format,
          reg
        ),
        "DiffBandit review"
      )
    end
  end

  local function do_write_file()
    self.format = FORMAT_ORDER[fmt_idx]
    if not self:has_content() then
      nvim.notify_warn("Nothing to export yet", "DiffBandit review")
      return
    end
    local default_path = self:resolved_export_path(self.format)
    vim.ui.input({ prompt = "Write review export to: ", default = default_path }, function(input)
      if not input or vim.trim(input) == "" then
        return
      end
      local text = self:format_export(self.format)
      local written, err = self:write_to_file(input, text)
      if not written then
        nvim.notify_error(tostring(err), "DiffBandit review")
        return
      end
      self.default_export_path = input
      self:mark_exported()
      close()
      nvim.notify_info(
        string.format("Wrote review export (%s) to %s", FORMAT_LABELS[self.format] or self.format, written),
        "DiffBandit review"
      )
    end)
  end

  local function next_fmt()
    fmt_idx = (fmt_idx % #FORMAT_ORDER) + 1
    redraw()
  end

  local function prev_fmt()
    fmt_idx = ((fmt_idx - 2) % #FORMAT_ORDER) + 1
    redraw()
  end

  for _, lhs in ipairs({ "y", "<C-y>" }) do
    vim.keymap.set("n", lhs, function()
      do_copy(false)
    end, { buffer = buf, nowait = true, silent = true })
  end
  vim.keymap.set("n", "<C-s>", function()
    do_copy(true)
  end, { buffer = buf, nowait = true, silent = true })
  for _, lhs in ipairs({ "w", "<C-w>" }) do
    vim.keymap.set("n", lhs, do_write_file, { buffer = buf, nowait = true, silent = true })
  end
  for _, lhs in ipairs({ "<Tab>", "<C-f>", "f", "l", "<Right>" }) do
    vim.keymap.set("n", lhs, next_fmt, { buffer = buf, nowait = true, silent = true })
  end
  for _, lhs in ipairs({ "<S-Tab>", "h", "<Left>" }) do
    vim.keymap.set("n", lhs, prev_fmt, { buffer = buf, nowait = true, silent = true })
  end
  for idx = 1, #FORMAT_ORDER do
    vim.keymap.set("n", tostring(idx), function()
      fmt_idx = idx
      redraw()
    end, { buffer = buf, nowait = true, silent = true })
  end
  vim.keymap.set("n", "i", function()
    close()
    self:open_summary_editor(function()
      self:open_export_modal({ view_mode = view_mode })
    end)
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "v", function()
    view_mode = (view_mode == "preview") and "list" or "preview"
    redraw()
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "<CR>", function()
    if view_mode ~= "list" then
      return
    end
    local c = row_map[vim.api.nvim_win_get_cursor(win)[1]]
    if not c then
      return
    end
    close()
    self:jump_to_location(c.path, c.side, c.line)
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "e", function()
    if view_mode ~= "list" then
      return
    end
    local c = row_map[vim.api.nvim_win_get_cursor(win)[1]]
    if not c then
      return
    end
    close()
    self:open_composer("edit", {
      comment = c,
      on_done = function()
        self:open_export_modal({ view_mode = "list" })
      end,
    })
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "d", function()
    if view_mode ~= "list" then
      return
    end
    local c = row_map[vim.api.nvim_win_get_cursor(win)[1]]
    if not c then
      return
    end
    self:remove_comment(c.id)
    redraw()
  end, { buffer = buf, nowait = true, silent = true })

  return buf, win
end

function LocalReview:confirm_close()
  if self.force_closing or not self:has_unexported_work() then
    return true
  end
  local msg = string.format(
    "This diff has %d unexported local review draft(s). What would you like to do?",
    math.max(1, #self.comments)
  )
  local choice = vim.fn.confirm(msg, "&Export review\n&Copy & close\n&Discard & close\n&Cancel", 4)
  if choice == 1 then
    vim.schedule(function()
      self:open_export_modal()
    end)
    return false
  elseif choice == 2 then
    self:quick_copy()
    self.force_closing = true
    return true
  elseif choice == 3 then
    self.force_closing = true
    return true
  end
  return false
end

local function visual_range()
  local s_line = vim.fn.line("v")
  local e_line = vim.fn.line(".")
  local esc = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
  vim.api.nvim_feedkeys(esc, "nx", false)
  return { math.min(s_line, e_line), math.max(s_line, e_line) }
end

function LocalReview:bind_diff_keys(session)
  if session.pr_review then
    return
  end
  local keys = self:keys()
  local function map(buf, mode, lhs, fn, desc)
    if not lhs or lhs == "" or lhs == false then
      return
    end
    if not buf or not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    session:set_buffer_keymap(mode, buf, lhs, fn, keyhelp.opts(buf, "Local Review", desc, {
      buffer = buf,
      nowait = true,
      silent = true,
    }))
  end

  for _, buf in ipairs({ session.left_buf, session.right_buf }) do
    map(buf, "n", keys.comment, function()
      local ctx = self:cursor_context()
      if ctx then
        self:open_composer("comment", ctx)
      end
    end, "Add local review comment on current line")
    map(buf, "x", keys.comment, function()
      local ctx = self:cursor_context(visual_range())
      if ctx then
        self:open_composer("comment", ctx)
      end
    end, "Add multi-line local review comment on selection")
    map(buf, "n", keys.suggest, function()
      local ctx = self:cursor_context()
      if ctx then
        self:open_composer("suggestion", ctx)
      end
    end, "Add local code suggestion on current line")
    map(buf, "x", keys.suggest, function()
      local ctx = self:cursor_context(visual_range())
      if ctx then
        self:open_composer("suggestion", ctx)
      end
    end, "Add multi-line local code suggestion on selection")
    map(buf, "n", keys.inspect, function()
      if not self:open_drawer() then
        nvim.notify_info("No local review comments on this line", "DiffBandit review")
      end
    end, "Inspect local review comments on current line")
    map(buf, "n", keys.inbox, function()
      self:open_inbox()
    end, "Open local review comment inbox")
    map(buf, "n", keys.export, function()
      self:open_export_modal()
    end, "Open local review export modal")
    map(buf, "n", keys.yank, function()
      self:quick_copy()
    end, "Copy all local review comments to clipboard")
    map(buf, "n", keys.next_comment, function()
      self:jump_comment(1)
    end, "Next local review comment")
    map(buf, "n", keys.prev_comment, function()
      self:jump_comment(-1)
    end, "Previous local review comment")
  end
end

function LocalReview:bind_panel_keys(session)
  if session.pr_review then
    return
  end
  local panel = session.panel
  if not panel or not panel.nav_buf or not vim.api.nvim_buf_is_valid(panel.nav_buf) then
    return
  end
  local keys = self:keys()
  local function map(lhs, fn, desc)
    if not lhs or lhs == "" or lhs == false then
      return
    end
    vim.keymap.set("n", lhs, fn, keyhelp.opts(panel.nav_buf, "Local Review", desc, {
      buffer = panel.nav_buf,
      nowait = true,
      silent = true,
    }))
  end
  map(keys.inbox, function() self:open_inbox() end, "Open local review comment inbox")
  map(keys.export, function() self:open_export_modal() end, "Open local review export modal")
  map(keys.yank, function() self:quick_copy() end, "Copy all local review comments to clipboard")
  map(keys.next_comment, function() self:jump_comment(1) end, "Next local review comment")
  map(keys.prev_comment, function() self:jump_comment(-1) end, "Previous local review comment")
end

function M.attach(session)
  if not session or session.pr_review then
    return nil
  end
  local cfg = config_mod.section(session.config, "review")
  if cfg.enabled == false then
    return nil
  end
  if session.local_review then
    return session.local_review
  end
  local review = M.new(session)
  session.local_review = review
  if not session.before_close then
    session.before_close = function()
      if session.pr_review then
        return true
      end
      return review:confirm_close()
    end
  end
  return review
end

return M
