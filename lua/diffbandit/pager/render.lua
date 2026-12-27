-- Thin ANSI + Kitty graphics side-by-side serializer for DiffBandit's Lazygit
-- and CLI pager mode.
--
-- Reuses DiffBandit's exact diff, moved-block, structured/lockfile, folding,
-- connector routing (`connector.build_cell_grid`), and Kitty Bezier ribbon
-- (`pager.kitty` -> `kitty.canvas` + `connector.curves`) engines so the output
-- stays visually and logically identical to the Neovim diff view:
--   [ left_code ] [ │ ] [ left_num ] [ Kitty Bezier / cell connector ] [ right_num ] [ │ ] [ right_code ]
--
-- Emits strictly gocui-safe 24-bit SGR escapes (`0`/`1`/`3`/`4`/`38;2`/`48;2`).

local connector = require("diffbandit.connector")
local diff_mod = require("diffbandit.diff")
local fold_mod = require("diffbandit.diff.fold")
local moved_mod = require("diffbandit.diff.moved")
local pager_kitty = require("diffbandit.pager.kitty")
local structured_mod = require("diffbandit.structured")
local syntax = require("diffbandit.pager.syntax")
local text_util = require("diffbandit.util.text")
local theme_mod = require("diffbandit.pager.theme")
local view_mod = require("diffbandit.diff.view")

local M = {}

local RESET = "\27[0m"

local function rgb_eq(a, b)
  if a == b then return true end
  if not a or not b then return false end
  return a[1] == b[1] and a[2] == b[2] and a[3] == b[3]
end

local function sgr(fg, bg, bold, underline, italic)
  local parts = { "0" }
  if bold then parts[#parts + 1] = "1" end
  if italic then parts[#parts + 1] = "3" end
  if underline then parts[#parts + 1] = "4" end
  if fg then parts[#parts + 1] = string.format("38;2;%d;%d;%d", fg[1], fg[2], fg[3]) end
  if bg then parts[#parts + 1] = string.format("48;2;%d;%d;%d", bg[1], bg[2], bg[3]) end
  return "\27[" .. table.concat(parts, ";") .. "m"
end

local function paint(text, color, fg, bg, bold, underline, italic)
  if not color or text == "" then return text end
  if not fg and not bg and not bold and not underline and not italic then return text end
  return sgr(fg, bg, bold, underline, italic) .. text .. RESET
end

local function utf8_char_len(b)
  if b < 0x80 then return 1
  elseif b < 0xE0 then return 2
  elseif b < 0xF0 then return 3
  else return 4 end
end

local function char_display_width(ch)
  local b = ch:byte(1)
  if b >= 0x20 and b < 0x7F then return 1 end
  if vim and vim.fn and vim.fn.strdisplaywidth then
    local ok, w = pcall(vim.fn.strdisplaywidth, ch)
    if ok and type(w) == "number" then return math.max(0, w) end
  end
  return 1
end

local function str_display_width(s)
  if not s or s == "" then return 0 end
  if not s:find("[^\32-\126]") then return #s end
  if vim and vim.fn and vim.fn.strdisplaywidth then
    local ok, w = pcall(vim.fn.strdisplaywidth, s)
    if ok and type(w) == "number" then return w end
  end
  local w, i, len = 0, 1, #s
  while i <= len do
    w = w + 1
    i = i + utf8_char_len(s:byte(i))
  end
  return w
end

local function truncate_plain(s, max_width)
  if max_width <= 0 then return "", 0 end
  local w = str_display_width(s)
  if w <= max_width then return s, w end
  if max_width == 1 then return "…", 1 end
  local limit, out, cur_w, i, len = max_width - 1, {}, 0, 1, #s
  while i <= len do
    local clen = utf8_char_len(s:byte(i))
    local ch = s:sub(i, math.min(len, i + clen - 1))
    local cw = char_display_width(ch)
    if cur_w + cw > limit then break end
    out[#out + 1] = ch
    cur_w = cur_w + cw
    i = i + clen
  end
  out[#out + 1] = "…"
  return table.concat(out), cur_w + 1
end

local function render_code_cell(line, pane_w, opts)
  local color = opts.color
  local tab_width = opts.tab_width or 4
  local base_bg = opts.base_bg
  local bg_spans = opts.bg_spans
  local fg_spans = opts.fg_spans
  local theme = opts.theme
  local default_fg = opts.default_fg
  local ul_color = opts.underline_color
  local underline = ul_color ~= nil

  if pane_w <= 0 then return "" end
  if not line or line == "" then
    local pad = string.rep(" ", pane_w)
    if color and (base_bg or underline) then
      return sgr(underline and ul_color or nil, base_bg, false, underline) .. pad .. RESET
    end
    return pad
  end

  local len = #line
  local byte_bg
  if color and bg_spans and #bg_spans > 0 then
    byte_bg = {}
    for _, sp in ipairs(bg_spans) do
      for b = math.max(1, sp[1]), math.min(len, sp[2]) do
        byte_bg[b] = sp[3]
      end
    end
  end

  local byte_fg
  if color and fg_spans and #fg_spans > 0 then
    byte_fg = {}
    for _, sp in ipairs(fg_spans) do
      for b = math.max(1, sp[1]), math.min(len, sp[2]) do
        byte_fg[b] = sp[3]
      end
    end
  end

  local items, total_w, i = {}, 0, 1
  while i <= len do
    local b = line:byte(i)
    local clen = utf8_char_len(b)
    local is_ws = (b == 32 or b == 9)
    local fg = (underline and is_ws) and ul_color or ((byte_fg and byte_fg[i]) or default_fg)
    local bg = (byte_bg and byte_bg[i]) or base_bg
    if b == 9 then
      local spaces = tab_width - (total_w % tab_width)
      items[#items + 1] = { text = string.rep(" ", spaces), w = spaces, fg = fg, bg = bg }
      total_w = total_w + spaces
    elseif b < 0x20 or b == 0x7F then
      items[#items + 1] = { text = " ", w = 1, fg = underline and ul_color or fg, bg = bg }
      total_w = total_w + 1
    else
      local ch = line:sub(i, math.min(len, i + clen - 1))
      local cw = (clen == 1) and 1 or char_display_width(ch)
      items[#items + 1] = { text = ch, w = cw, fg = fg, bg = bg }
      total_w = total_w + cw
    end
    i = i + clen
  end

  local clipped = total_w > pane_w
  local limit = clipped and math.max(0, pane_w - 1) or pane_w
  local tail_bg = opts.eol_bg or base_bg

  local out, cur_w = {}, 0
  local active_fg, active_bg, active_ul, styled = nil, nil, false, false

  local function emit_piece(text, fg, bg, ul)
    if text == "" then return end
    if not color then
      out[#out + 1] = text
      return
    end
    if not styled or not rgb_eq(fg, active_fg) or not rgb_eq(bg, active_bg) or ul ~= active_ul then
      if fg == nil and bg == nil and not ul then
        if styled then
          out[#out + 1] = RESET
          styled = false
        end
      else
        out[#out + 1] = sgr(fg, bg, false, ul)
        styled = true
      end
      active_fg, active_bg, active_ul = fg, bg, ul
    end
    out[#out + 1] = text
  end

  for idx = 1, #items do
    local it = items[idx]
    if cur_w + it.w > limit then
      if it.text:sub(1, 1) == " " and it.w > 1 and cur_w < limit then
        local take = limit - cur_w
        emit_piece(string.rep(" ", take), it.fg, it.bg, underline)
        cur_w = cur_w + take
      end
      break
    end
    emit_piece(it.text, it.fg, it.bg, underline)
    cur_w = cur_w + it.w
  end

  if clipped and pane_w >= 1 then
    emit_piece("…", underline and ul_color or theme.muted_fg, tail_bg, underline)
    cur_w = cur_w + 1
  end
  if cur_w < pane_w then
    emit_piece(string.rep(" ", pane_w - cur_w), underline and ul_color or nil, tail_bg, underline)
  end
  if styled then
    out[#out + 1] = RESET
  end
  return table.concat(out)
end

local function format_num(num, width, align_left)
  if not num then return string.rep(" ", width) end
  local s = tostring(num)
  if #s >= width then return s:sub(#s - width + 1) end
  local pad = string.rep(" ", width - #s)
  return align_left and (s .. pad) or (pad .. s)
end

local function render_doc_sep(band_bg, ul_color, color, theme)
  if band_bg then return paint(" ", color, nil, band_bg) end
  if ul_color then return paint("│", color, ul_color, nil, false, true) end
  return paint("│", color, theme.border_fg)
end

local function cell_kind_rgb(kind, theme)
  if not kind then return nil end
  if kind == "change" then return theme.change_bg end
  if kind == "add_stroke" then return theme.add_stroke end
  if kind == "delete_stroke" then return theme.delete_stroke end
  if kind == "change_stroke" then return theme.change_stroke end
  if kind == "add_wedge" then return theme.add_wedge end
  if kind == "delete_wedge" then return theme.delete_wedge end
  if kind == "change_wedge" then return theme.change_wedge end
  return theme.change_stroke
end

local function resolve_intraline_spans(meta, hunks, left_line, right_line)
  local hunk = meta.chunk and hunks and hunks[meta.chunk]
  local inner = hunk and hunk.inner_spans
  if inner then
    return {
      left = inner.left[meta.left_line] or {},
      right_changes = inner.right[meta.right_line] or {},
      add_start = inner.add_start[meta.right_line],
      right_len = #right_line,
    }
  end
  return diff_mod.changed_spans(left_line, right_line)
end

local function build_left_bg_spans(spans, theme)
  if not spans or not spans.left or #spans.left == 0 then return nil end
  local out = {}
  for _, sp in ipairs(spans.left) do
    out[#out + 1] = { sp[1], sp[2], theme.change_emph_bg }
  end
  return out
end

local function build_right_bg_spans(spans, right_len, theme)
  if not spans then return nil, nil end
  local out = {}
  local add_start = spans.add_start
  local blue_end = add_start and math.min(add_start - 1, right_len) or right_len
  for _, sp in ipairs(spans.right_changes or {}) do
    local s, e = sp[1], math.min(sp[2], blue_end)
    if s <= e then out[#out + 1] = { s, e, theme.change_emph_bg } end
  end
  local eol_bg = nil
  if add_start and add_start <= right_len then
    out[#out + 1] = { add_start, right_len, theme.add_bg }
    eol_bg = theme.add_bg
  end
  return (#out > 0 and out or nil), eol_bg
end

local function render_section_narrow(section, opts, out)
  local left_lines = section.left_lines or {}
  local right_lines = section.right_lines or {}
  local theme, color, width = opts.theme, opts.color, math.max(10, opts.width)
  local hunks = section.hunks or diff_mod.compute_hunks_from_lines(
    left_lines, right_lines,
    { ignore_whitespace = opts.ignore_whitespace == true },
    { left = section.left_eol ~= false, right = section.right_eol ~= false }
  )
  local view = section.view or view_mod.build(left_lines, right_lines, hunks, {})
  for _, m in ipairs(view.line_meta) do
    if m.kind == "context" and not m.filler_left then
      out[#out + 1] = truncate_plain("  " .. (left_lines[m.left_line] or ""), width)
    else
      if not m.filler_left and m.left_line then
        local txt = truncate_plain("- " .. (left_lines[m.left_line] or ""), width)
        out[#out + 1] = paint(txt .. string.rep(" ", math.max(0, width - str_display_width(txt))), color, theme.normal_fg, theme.delete_bg)
      end
      if not m.filler_right and m.right_line then
        local txt = truncate_plain("+ " .. (right_lines[m.right_line] or ""), width)
        out[#out + 1] = paint(txt .. string.rep(" ", math.max(0, width - str_display_width(txt))), color, theme.normal_fg, theme.add_bg)
      end
    end
  end
end

--- Render one side-by-side DiffBandit section (compact no-filler layout with
--- Kitty Bezier ribbons or shared Unicode cell connector + moved blocks).
local function render_section_compact(section, opts, out)
  local left_lines = section.left_lines or {}
  local right_lines = section.right_lines or {}
  local left_offset = (section.left_start or 1) - 1
  local right_offset = (section.right_start or 1) - 1
  local left_n, right_n = #left_lines, #right_lines
  local total_rows = math.max(left_n, right_n)
  if total_rows == 0 then return end

  local theme, color, width = opts.theme, opts.color, opts.width
  local num_l, num_r = opts.num_l, opts.num_r
  local ksess = opts.kitty_session

  local hunks = section.hunks or diff_mod.compute_hunks_from_lines(
    left_lines, right_lines,
    { ignore_whitespace = opts.ignore_whitespace == true },
    { left = section.left_eol ~= false, right = section.right_eol ~= false }
  )
  local moves = section.moves
  if moves == nil and opts.moves ~= false then
    moves = moved_mod.detect(left_lines, right_lines, hunks, {})
  end
  moves = moves or {}

  local view = section.view or view_mod.build(left_lines, right_lines, hunks, {})
  local paths = connector.compute_paths(view.chunks, view.line_meta)
  local one_sided = (left_n == 0 or right_n == 0)

  local left_meta, right_meta = {}, {}
  local change_left_rows, change_right_rows, embedded_add_origin_left = {}, {}, {}
  for _, p in ipairs(paths) do
    if p.kind == "change" then
      if p.start_left_index and p.end_left_index then
        for r = p.start_left_index, p.end_left_index do change_left_rows[r] = true end
      end
      if p.start_right_index and p.end_right_index then
        for r = p.start_right_index, p.end_right_index do change_right_rows[r] = true end
      end
    elseif p.kind == "add" and p.embedded_in_change and p.origin_left_index then
      embedded_add_origin_left[p.origin_left_index] = true
    end
  end
  for _, meta in ipairs(view.line_meta) do
    if meta.left_index then left_meta[meta.left_index] = meta end
    if meta.right_index then right_meta[meta.right_index] = meta end
  end

  -- Index moved rows + intra-move edit spans (both same-section moves and
  -- cross-hunk / cross-fold move halves projected from the full file).
  local moved_left_rows, moved_right_rows = {}, {}
  local left_bg_spans, right_bg_spans, right_eol_bg = {}, {}, {}
  local function add_moved_side(target_rows, target_spans, side, inner_side)
    for r = side.start, side.start + side.count - 1 do
      target_rows[r] = true
    end
    if inner_side then
      for ln, sps in pairs(inner_side) do
        local list = {}
        for _, sp in ipairs(sps) do list[#list + 1] = { sp[1], sp[2], theme.move_emph_bg } end
        if #list > 0 then target_spans[ln] = list end
      end
    end
  end
  for _, m in ipairs(moves) do
    add_moved_side(moved_left_rows, left_bg_spans, m.left, m.inner_spans and m.inner_spans.left)
    add_moved_side(moved_right_rows, right_bg_spans, m.right, m.inner_spans and m.inner_spans.right)
  end
  for _, lm in ipairs(section.left_moved or {}) do
    add_moved_side(moved_left_rows, left_bg_spans, lm.range, lm.spans)
  end
  for _, rm in ipairs(section.right_moved or {}) do
    add_moved_side(moved_right_rows, right_bg_spans, rm.range, rm.spans)
  end

  -- Chrome outside connector: left_sep(1) + left_num(1+num_l) + right_num(num_r+1) + right_sep(1)
  local chrome_no_conn = 4 + num_l + num_r
  local use_kitty = color and ksess ~= nil and not one_sided

  local conn_w, kitty_rows, cell_grid
  local delete_origin_right = {}

  if use_kitty then
    conn_w = ksess.cols
    kitty_rows = pager_kitty.render_placeholders(ksess, paths, total_rows, theme, moves)
    for _, p in ipairs(paths) do
      if p.kind == "delete" and not p.embedded_in_change and p.origin_display_row
          and not p.synthetic_origin and p.origin_right_line then
        delete_origin_right[p.origin_right_line] = true
      end
    end
  else
    local min_core = 3
    local max_core_budget = math.max(min_core, width - chrome_no_conn - 2 - 20)
    local max_core = math.max(min_core, math.min(11, math.floor(width / 12), max_core_budget))
    if one_sided then
      cell_grid = {
        core_w = min_core,
        left_wedge = {},
        right_wedge = {},
        core_grid = {},
        delete_origin_right = {},
      }
      for r = 1, total_rows do
        cell_grid.left_wedge[r] = { glyph = " " }
        cell_grid.right_wedge[r] = { glyph = " " }
        local row_cells = {}
        for c = 1, min_core do row_cells[c] = { glyph = " " } end
        cell_grid.core_grid[r] = row_cells
      end
    else
      cell_grid = connector.build_cell_grid(paths, left_meta, right_meta, left_n, right_n, total_rows, {
        min_core = min_core,
        max_core = max_core,
        embedded_add_origin_left = embedded_add_origin_left,
      })
    end
    delete_origin_right = cell_grid.delete_origin_right or {}
    conn_w = cell_grid.core_w + 2
  end

  local code_total = math.max(2, width - chrome_no_conn - conn_w)
  local left_w = math.floor(code_total / 2)
  local right_w = code_total - left_w

  local left_syntax, right_syntax
  if color and opts.syntax ~= false and opts.filename and not opts.disable_syntax then
    left_syntax = syntax.highlight_lines(opts.filename, left_lines, opts.theme_name, theme.syntax)
    right_syntax = syntax.highlight_lines(opts.filename, right_lines, opts.theme_name, theme.syntax)
  end

  for _, meta in ipairs(view.line_meta) do
    if meta.kind == "change" and meta.left_index and meta.right_index
        and not meta.filler_left and not meta.filler_right
        and not moved_left_rows[meta.left_index] and not moved_right_rows[meta.right_index] then
      local ltxt = left_lines[meta.left_line] or ""
      local rtxt = right_lines[meta.right_line] or ""
      local spans = resolve_intraline_spans(meta, hunks, ltxt, rtxt)
      left_bg_spans[meta.left_index] = build_left_bg_spans(spans, theme)
      local rspans, eol = build_right_bg_spans(spans, #rtxt, theme)
      right_bg_spans[meta.right_index] = rspans
      right_eol_bg[meta.right_index] = eol
    end
  end

  for r = 1, total_rows do
    local lmeta = r <= left_n and left_meta[r] or nil
    local lline = r <= left_n and left_lines[r] or nil
    local lbg, lnum_bg, lul_color = nil, nil, nil
    if moved_left_rows[r] then
      lbg = theme.move_bg
      lnum_bg = theme.move_bg
    elseif lmeta then
      if lmeta.kind == "delete" then
        lbg = theme.delete_bg
        lnum_bg = change_left_rows[r] and theme.change_bg or theme.delete_bg
      elseif lmeta.kind == "change" or change_left_rows[r] then
        lbg = theme.change_bg
        lnum_bg = theme.change_bg
      end
      if lmeta.origin == "add" and not embedded_add_origin_left[r] then
        lul_color = use_kitty and theme.add_bg or theme.add_stroke
      end
    end

    local left_code_str = render_code_cell(lline or "", left_w, {
      color = color,
      tab_width = opts.tab_width,
      base_bg = lbg,
      bg_spans = left_bg_spans[r],
      fg_spans = left_syntax and left_syntax[r] or nil,
      default_fg = theme.normal_fg,
      underline_color = lul_color,
      theme = theme,
    })

    local left_sep_str = render_doc_sep(lnum_bg or lbg, lul_color, color, theme)
    local lnum_val = lmeta and lmeta.left_line and (left_offset + lmeta.left_line) or nil
    local lnum_fg = lul_color or (moved_left_rows[r] and theme.move_badge) or (lnum_bg and theme.line_nr_band_fg or theme.line_nr_fg)
    local left_num_str = paint(" " .. format_num(lnum_val, num_l, true), color, lnum_fg, lnum_bg, false, lul_color ~= nil)

    local conn_str
    if use_kitty then
      conn_str = kitty_rows[r] or string.rep(" ", conn_w)
    else
      local lw = cell_grid.left_wedge[r]
      local rw = cell_grid.right_wedge[r]
      local conn_parts = { paint(lw.glyph, color, cell_kind_rgb(lw.fg_kind, theme), cell_kind_rgb(lw.bg_kind, theme)) }
      for c = 1, cell_grid.core_w do
        local cell = cell_grid.core_grid[r][c]
        conn_parts[#conn_parts + 1] = paint(cell.glyph, color, cell_kind_rgb(cell.fg_kind, theme), cell_kind_rgb(cell.bg_kind, theme))
      end
      conn_parts[#conn_parts + 1] = paint(rw.glyph, color, cell_kind_rgb(rw.fg_kind, theme), cell_kind_rgb(rw.bg_kind, theme))
      conn_str = table.concat(conn_parts)
    end

    local rmeta = r <= right_n and right_meta[r] or nil
    local rline = r <= right_n and right_lines[r] or nil
    local rbg, rnum_bg, rul_color = nil, nil, nil
    if moved_right_rows[r] then
      rbg = theme.move_bg
      rnum_bg = theme.move_bg
    elseif rmeta then
      if change_right_rows[r] then
        rnum_bg = theme.change_bg
        rbg = rmeta.kind == "add" and theme.add_bg or theme.change_bg
      elseif rmeta.kind == "add" then
        rnum_bg = theme.add_bg
        rbg = theme.add_bg
      elseif rmeta.kind == "change" then
        rnum_bg = theme.change_bg
        rbg = theme.change_bg
      end
      if rmeta.right_line and delete_origin_right[rmeta.right_line] then
        rul_color = use_kitty and theme.delete_bg or theme.delete_stroke
      end
    end

    local rnum_val = rmeta and rmeta.right_line and (right_offset + rmeta.right_line) or nil
    local rnum_fg = rul_color or (moved_right_rows[r] and theme.move_badge) or (rnum_bg and theme.line_nr_band_fg or theme.line_nr_fg)
    local right_num_str = paint(format_num(rnum_val, num_r, false) .. " ", color, rnum_fg, rnum_bg, false, rul_color ~= nil)
    local right_sep_str = render_doc_sep(rbg or rnum_bg, rul_color, color, theme)

    local right_code_str = render_code_cell(rline or "", right_w, {
      color = color,
      tab_width = opts.tab_width,
      base_bg = rbg,
      eol_bg = right_eol_bg[r] or rbg,
      bg_spans = right_bg_spans[r],
      fg_spans = right_syntax and right_syntax[r] or nil,
      default_fg = theme.normal_fg,
      underline_color = rul_color,
      theme = theme,
    })

    out[#out + 1] = left_code_str .. left_sep_str .. left_num_str .. conn_str .. right_num_str .. right_sep_str .. right_code_str
  end
end

local function render_section(section, opts, out)
  if opts.width < 36 then
    render_section_narrow(section, opts, out)
  else
    render_section_compact(section, opts, out)
  end
  if section.left_eol == false and section.right_eol ~= false then
    out[#out + 1] = paint("  ⏎ Left: No newline at end of file", opts.color, opts.theme.muted_fg, nil, false, false, true)
  elseif section.right_eol == false and section.left_eol ~= false then
    out[#out + 1] = paint("  ⏎ Right: No newline at end of file", opts.color, opts.theme.muted_fg, nil, false, false, true)
  end
end

local function render_file_header(file, stats, opts, out)
  local theme, color, width = opts.theme, opts.color, opts.width
  local rule = paint(string.rep("─", width), color, theme.border_fg)

  local title
  if file.status == "renamed" or file.status == "copied" then
    title = string.format("%s → %s", file.old_path or "", file.new_path or "")
  elseif file.status == "deleted" then
    title = file.old_path or file.new_path or ""
  else
    title = file.new_path or file.old_path or ""
  end

  local badges = {}
  if file.status == "added" then
    badges[#badges + 1] = { text = "[new]", fg = theme.add_badge }
  elseif file.status == "deleted" then
    badges[#badges + 1] = { text = "[deleted]", fg = theme.delete_badge }
  elseif file.status == "renamed" then
    local pct = file.similarity and string.format(" %d%%", file.similarity) or ""
    badges[#badges + 1] = { text = "[renamed" .. pct .. "]", fg = theme.change_badge }
  elseif file.status == "copied" then
    local pct = file.similarity and string.format(" %d%%", file.similarity) or ""
    badges[#badges + 1] = { text = "[copied" .. pct .. "]", fg = theme.change_badge }
  end
  if file.old_mode and file.new_mode and file.old_mode ~= file.new_mode then
    badges[#badges + 1] = { text = string.format("[%s → %s]", file.old_mode, file.new_mode), fg = theme.muted_fg }
  end
  if file.smart_badge then
    badges[#badges + 1] = { text = "[" .. file.smart_badge .. "]", fg = theme.accent_fg }
  end
  if file.move_count and file.move_count > 0 then
    local noun = file.move_count == 1 and "moved" or "moved"
    badges[#badges + 1] = { text = string.format("[%d %s]", file.move_count, noun), fg = theme.move_badge }
  end
  if file.binary then
    badges[#badges + 1] = { text = file.image and "[image]" or "[binary]", fg = theme.muted_fg }
  end
  if stats and (stats.added > 0 or stats.deleted > 0) then
    if stats.added > 0 then badges[#badges + 1] = { text = "+" .. tostring(stats.added), fg = theme.add_badge } end
    if stats.deleted > 0 then badges[#badges + 1] = { text = "-" .. tostring(stats.deleted), fg = theme.delete_badge } end
  end

  local badges_w = 0
  for _, b in ipairs(badges) do badges_w = badges_w + 1 + str_display_width(b.text) end
  local avail_title = math.max(4, width - 2 - badges_w)
  local clipped_title, title_w = truncate_plain(title, avail_title)
  local pad_w = math.max(0, width - 1 - title_w - badges_w)

  local line_parts = { paint(" " .. clipped_title, color, theme.header_fg, theme.header_bg, true) }
  for _, b in ipairs(badges) do
    line_parts[#line_parts + 1] = paint(" " .. b.text, color, b.fg, theme.header_bg, false)
  end
  if pad_w > 0 then
    line_parts[#line_parts + 1] = paint(string.rep(" ", pad_w), color, nil, theme.header_bg)
  end

  out[#out + 1] = table.concat(line_parts)
  out[#out + 1] = rule
end

local function render_separator(label, opts, out)
  local theme, color, width = opts.theme, opts.color, opts.width
  local text, tw = truncate_plain(" " .. label .. " ", width)
  local pad = math.max(0, width - tw)
  out[#out + 1] = paint(text .. string.rep(" ", pad), color, theme.fold_fg, theme.fold_bg, false, false, true)
end

local function render_preamble(block, opts, out)
  local theme, color = opts.theme, opts.color
  for _, line in ipairs(block.lines or {}) do
    local sha, refs = line:match("^(commit %x+)%s+(%(.*%))$")
    if sha and refs then
      out[#out + 1] = paint(sha, color, theme.accent_fg, nil, true) .. " " .. paint(refs, color, theme.ref_fg, nil, true)
    elseif line:match("^commit %x+$") then
      out[#out + 1] = paint(line, color, theme.accent_fg, nil, true)
    elseif line:match("^Author:") or line:match("^AuthorDate:")
        or line:match("^Commit:") or line:match("^CommitDate:")
        or line:match("^Date:") or line:match("^Merge:") then
      local label, rest = line:match("^([^:]+:)(.*)$")
      out[#out + 1] = paint(label, color, theme.muted_fg, nil, true) .. rest
    elseif line:match("^ .+|%s+%d+%s+[%+%-]+$") then
      local prefix, pluses, minuses = line:match("^( .+|%s+%d+%s+)(%+*)(%-*)$")
      out[#out + 1] = prefix .. paint(pluses, color, theme.add_badge) .. paint(minuses, color, theme.delete_badge)
    else
      out[#out + 1] = line
    end
  end
end

local function render_raw_file(block, opts, out)
  local theme, color, width = opts.theme, opts.color, opts.width
  render_file_header({ old_path = block.path, new_path = block.path, status = "modified" }, nil, opts, out)
  for _, line in ipairs(block.lines or {}) do
    local clipped, cw = truncate_plain(line, width)
    local pad = clipped .. string.rep(" ", math.max(0, width - cw))
    if line:sub(1, 4) == "@@@ " then
      out[#out + 1] = paint(pad, color, theme.fold_fg, theme.fold_bg)
    elseif line:match("^%+[^+]") or line:match("^ %+") then
      out[#out + 1] = paint(pad, color, theme.normal_fg, theme.add_bg)
    elseif line:match("^%-[^-]") or line:match("^ %-") then
      out[#out + 1] = paint(pad, color, theme.normal_fg, theme.delete_bg)
    else
      out[#out + 1] = clipped
    end
  end
end

local function resolve_opts(opts)
  opts = opts or {}
  local theme_name = opts.theme == "light" and "light" or "dark"
  local theme = opts.theme_table or theme_mod.load(theme_name, {
    lua_dir = opts.lua_dir,
    no_autosync = opts.no_autosync,
  })
  local width = math.max(20, math.floor(tonumber(opts.width) or 120))
  local tab_width = math.max(1, math.floor(tonumber(opts.tab_width) or 4))
  local color = opts.color ~= false
  local renderer_mode = opts.renderer or "auto"
  local kitty_session = opts.kitty_session
  if kitty_session == nil and color and renderer_mode ~= "cells" then
    kitty_session = pager_kitty.create_session(renderer_mode, {
      env = opts.env,
      sink = opts.kitty_sink,
      tty_path = opts.kitty_tty,
      cell = opts.kitty_cell,
      tmux = opts.kitty_tmux,
    })
  end

  return {
    theme_name = theme_name,
    theme = theme,
    color = color,
    width = width,
    smart = opts.smart or "auto",
    moves = opts.moves ~= false,
    syntax = opts.syntax ~= false,
    tab_width = tab_width,
    ignore_whitespace = opts.ignore_whitespace == true,
    context = opts.context,
    full = opts.full == true,
    kitty_session = kitty_session,
  }
end

local function compute_hunk_stats(hunks)
  local added, deleted = 0, 0
  for _, h in ipairs(hunks or {}) do
    if h.type == "add" then
      added = added + (h.right.count or 0)
    elseif h.type == "delete" then
      deleted = deleted + (h.left.count or 0)
    else
      added = added + (h.right.count or 0)
      deleted = deleted + (h.left.count or 0)
    end
  end
  return { added = added, deleted = deleted }
end

--- Shift intra-move spans by `-base`, keeping only lines in `[1..limit]`.
local function unshift_spans(spans_map, base, limit)
  if not spans_map then return nil end
  local out = nil
  for ln, sps in pairs(spans_map) do
    local nl = ln - base
    if nl >= 1 and nl <= limit then
      out = out or {}
      out[nl] = sps
    end
  end
  return out
end

--- Detect moves once across all unified hunks of a file so blocks that moved
--- across separate `@@` hunks are still recognized as moves.
local function detect_file_unified_moves(prepared)
  if #prepared == 0 then return 0 end
  local all_left, all_right, shifted_hunks = {}, {}, {}
  local hunk_l_base, hunk_r_base = {}, {}
  local h_seq = 0

  for idx, item in ipairs(prepared) do
    local lb, rb = #all_left, #all_right
    hunk_l_base[idx], hunk_r_base[idx] = lb, rb
    for _, l in ipairs(item.uh.left_lines) do all_left[#all_left + 1] = l end
    for _, r in ipairs(item.uh.right_lines) do all_right[#all_right + 1] = r end
    for _, h in ipairs(item.hunks) do
      h_seq = h_seq + 1
      shifted_hunks[#shifted_hunks + 1] = {
        index = h_seq,
        type = h.type,
        kind = h.kind,
        left = { start = (h.left.start or 0) + lb, count = h.left.count or 0 },
        right = { start = (h.right.start or 0) + rb, count = h.right.count or 0 },
      }
    end
  end

  local file_moves = moved_mod.detect(all_left, all_right, shifted_hunks, {})
  if #file_moves == 0 then return 0 end

  local function find_owner(pos, bases, get_len)
    for idx = 1, #prepared do
      local b = bases[idx]
      local len = get_len(prepared[idx])
      if pos > b and pos <= b + len then
        return idx, b, len
      end
    end
    return nil, 0, 0
  end

  for _, m in ipairs(file_moves) do
    local kl, lb, llen = find_owner(m.left.start, hunk_l_base, function(it) return #it.uh.left_lines end)
    local kr, rb, rlen = find_owner(m.right.start, hunk_r_base, function(it) return #it.uh.right_lines end)
    if kl and kr and kl == kr then
      local local_l = { start = m.left.start - lb, count = math.min(m.left.count, llen - (m.left.start - lb) + 1) }
      local local_r = { start = m.right.start - rb, count = math.min(m.right.count, rlen - (m.right.start - rb) + 1) }
      local item = prepared[kl]
      item.moves[#item.moves + 1] = {
        id = m.id,
        left_hunk = m.left_hunk,
        right_hunk = m.right_hunk,
        left = local_l,
        right = local_r,
        exact = m.exact,
        indent_only = m.indent_only,
        inner_spans = m.inner_spans and {
          left = unshift_spans(m.inner_spans.left, lb, llen) or {},
          right = unshift_spans(m.inner_spans.right, rb, rlen) or {},
        } or nil,
      }
    else
      if kl then
        local item = prepared[kl]
        item.left_moved[#item.left_moved + 1] = {
          range = { start = m.left.start - lb, count = math.min(m.left.count, llen - (m.left.start - lb) + 1) },
          spans = unshift_spans(m.inner_spans and m.inner_spans.left, lb, llen),
        }
      end
      if kr then
        local item = prepared[kr]
        item.right_moved[#item.right_moved + 1] = {
          range = { start = m.right.start - rb, count = math.min(m.right.count, rlen - (m.right.start - rb) + 1) },
          spans = unshift_spans(m.inner_spans and m.inner_spans.right, rb, rlen),
        }
      end
    end
  end

  return #file_moves
end

--- Project file-level moves into a folded `[l_start..l_end]` x `[r_start..r_end]` slice.
local function slice_moves_for_section(file_moves, l_start, l_end, r_start, r_end)
  local local_moves, left_moved, right_moved = {}, {}, {}
  local l_len = math.max(0, l_end - l_start + 1)
  local r_len = math.max(0, r_end - r_start + 1)
  local lb, rb = l_start - 1, r_start - 1
  for _, m in ipairs(file_moves or {}) do
    local ml_s, ml_e = m.left.start, m.left.start + m.left.count - 1
    local mr_s, mr_e = m.right.start, m.right.start + m.right.count - 1
    local l_in = l_len > 0 and ml_s >= l_start and ml_e <= l_end
    local r_in = r_len > 0 and mr_s >= r_start and mr_e <= r_end
    if l_in and r_in then
      local_moves[#local_moves + 1] = {
        id = m.id,
        left_hunk = m.left_hunk,
        right_hunk = m.right_hunk,
        left = { start = ml_s - lb, count = m.left.count },
        right = { start = mr_s - rb, count = m.right.count },
        exact = m.exact,
        indent_only = m.indent_only,
        inner_spans = m.inner_spans and {
          left = unshift_spans(m.inner_spans.left, lb, l_len) or {},
          right = unshift_spans(m.inner_spans.right, rb, r_len) or {},
        } or nil,
      }
    else
      if l_len > 0 and ml_e >= l_start and ml_s <= l_end then
        local cs, ce = math.max(ml_s, l_start), math.min(ml_e, l_end)
        left_moved[#left_moved + 1] = {
          range = { start = cs - lb, count = ce - cs + 1 },
          spans = unshift_spans(m.inner_spans and m.inner_spans.left, lb, l_len),
        }
      end
      if r_len > 0 and mr_e >= r_start and mr_s <= r_end then
        local cs, ce = math.max(mr_s, r_start), math.min(mr_e, r_end)
        right_moved[#right_moved + 1] = {
          range = { start = cs - rb, count = ce - cs + 1 },
          spans = unshift_spans(m.inner_spans and m.inner_spans.right, rb, r_len),
        }
      end
    end
  end
  return local_moves, left_moved, right_moved
end

--- Render a parsed list of blocks from `diffbandit.pager.unified.parse()`.
function M.render_blocks(blocks, user_opts)
  local base_opts = resolve_opts(user_opts)
  local out = {}

  for b_idx, block in ipairs(blocks or {}) do
    if block.kind == "preamble" then
      render_preamble(block, base_opts, out)
    elseif block.kind == "raw_file" then
      if b_idx > 1 then out[#out + 1] = "" end
      render_raw_file(block, base_opts, out)
    elseif block.kind == "file" then
      if b_idx > 1 and #out > 0 and out[#out] ~= "" then out[#out + 1] = "" end

      local prepared = {}
      local total_added, total_deleted = 0, 0
      local max_left_ln, max_right_ln = 1, 1
      for _, uh in ipairs(block.hunks or {}) do
        local hunks = diff_mod.compute_hunks_from_lines(
          uh.left_lines, uh.right_lines,
          { ignore_whitespace = base_opts.ignore_whitespace },
          { left = uh.left_eol ~= false, right = uh.right_eol ~= false }
        )
        local view = view_mod.build(uh.left_lines, uh.right_lines, hunks, {})
        local st = compute_hunk_stats(hunks)
        total_added = total_added + st.added
        total_deleted = total_deleted + st.deleted
        local l_end = (uh.left_start or 1) + math.max(0, #uh.left_lines - 1)
        local r_end = (uh.right_start or 1) + math.max(0, #uh.right_lines - 1)
        if l_end > max_left_ln then max_left_ln = l_end end
        if r_end > max_right_ln then max_right_ln = r_end end
        prepared[#prepared + 1] = {
          uh = uh,
          hunks = hunks,
          moves = {},
          left_moved = {},
          right_moved = {},
          view = view,
        }
      end

      block.move_count = base_opts.moves and detect_file_unified_moves(prepared) or 0
      render_file_header(block, { added = total_added, deleted = total_deleted }, base_opts, out)

      if block.binary then
        out[#out + 1] = paint("  " .. (block.binary_notice or "Binary files differ"), base_opts.color, base_opts.theme.muted_fg, nil, false, false, true)
      elseif #prepared == 0 then
        local empty_note
        if block.status == "renamed" then empty_note = "File renamed without content changes"
        elseif block.status == "copied" then empty_note = "File copied without content changes"
        elseif block.old_mode and block.new_mode and block.old_mode ~= block.new_mode then
          empty_note = string.format("File mode changed: %s → %s", block.old_mode, block.new_mode)
        elseif block.status == "added" then empty_note = "Empty file added"
        elseif block.status == "deleted" then empty_note = "Empty file deleted" end
        if empty_note then
          out[#out + 1] = paint("  " .. empty_note, base_opts.color, base_opts.theme.muted_fg, nil, false, false, true)
        end
      else
        local min_num_w = base_opts.width < 60 and 2 or 3
        local file_opts = {}
        for k, v in pairs(base_opts) do file_opts[k] = v end
        file_opts.filename = block.new_path or block.old_path
        file_opts.num_l = math.max(min_num_w, #tostring(max_left_ln))
        file_opts.num_r = math.max(min_num_w, #tostring(max_right_ln))

        for h_idx, item in ipairs(prepared) do
          local uh = item.uh
          if h_idx > 1 or uh.heading or (uh.left_start and uh.left_start > 1) or (uh.right_start and uh.right_start > 1) then
            local range_str = string.format("@@ -%d,%d +%d,%d @@",
              uh.left_start or 1, uh.left_count or #uh.left_lines,
              uh.right_start or 1, uh.right_count or #uh.right_lines)
            render_separator(uh.heading and (range_str .. " " .. uh.heading) or range_str, file_opts, out)
          end
          render_section({
            left_lines = uh.left_lines,
            right_lines = uh.right_lines,
            left_start = uh.left_start,
            right_start = uh.right_start,
            left_eol = uh.left_eol,
            right_eol = uh.right_eol,
            hunks = item.hunks,
            moves = item.moves,
            left_moved = item.left_moved,
            right_moved = item.right_moved,
            view = item.view,
          }, file_opts, out)
        end
      end
    end
  end

  if base_opts.kitty_session then
    pager_kitty.flush(base_opts.kitty_session)
  end

  if #out == 0 then return "" end
  return table.concat(out, "\n") .. "\n"
end

local function slice_lines(lines, s, e)
  local res = {}
  for i = s, e do res[#res + 1] = lines[i] end
  return res
end

--- Render two full files directly (for `ext-diff` / `GIT_EXTERNAL_DIFF`).
function M.render_file_pair(spec, user_opts)
  local base_opts = resolve_opts(user_opts)
  local out = {}

  local left_lines = spec.left_lines or {}
  local right_lines = spec.right_lines or {}
  local file = {
    old_path = spec.old_path or spec.path,
    new_path = spec.new_path or spec.path,
    status = spec.status or "modified",
    old_mode = spec.old_mode,
    new_mode = spec.new_mode,
    binary = spec.binary == true,
    binary_notice = spec.binary_notice,
    image = spec.image == true,
  }

  if file.binary then
    if file.image and base_opts.color and base_opts.kitty_session then
      local img_res = pager_kitty.render_image_diff(
        base_opts.kitty_session,
        spec.left_bytes,
        spec.right_bytes,
        file.new_path or file.old_path,
        base_opts.width,
        base_opts.theme_name,
        base_opts.theme
      )
      if img_res then
        render_file_header(file, nil, base_opts, out)
        out[#out + 1] = paint("  " .. img_res.summary, base_opts.color, base_opts.theme.muted_fg, nil, false, false, true)
        for _, row in ipairs(img_res.rows) do
          out[#out + 1] = row
        end
        pager_kitty.flush(base_opts.kitty_session)
        return table.concat(out, "\n") .. "\n"
      end
    end
    render_file_header(file, nil, base_opts, out)
    out[#out + 1] = paint("  " .. (file.binary_notice or "Binary files differ"), base_opts.color, base_opts.theme.muted_fg, nil, false, false, true)
    return table.concat(out, "\n") .. "\n"
  end

  -- Structured / Lockfile Smart Diff projection when applicable.
  local path = file.new_path or file.old_path
  local disable_syntax = false
  if path and base_opts.smart ~= "off" then
    local use_smart = (base_opts.smart == "force") or structured_mod.default_smart_for(path, {})
    if use_smart and structured_mod.detect_format(path) then
      local proj = structured_mod.project(path, table.concat(left_lines, "\n"), table.concat(right_lines, "\n"), {})
      if proj then
        left_lines = (proj.left_text and proj.left_text ~= "") and (text_util.decode(proj.left_text)) or {}
        right_lines = (proj.right_text and proj.right_text ~= "") and (text_util.decode(proj.right_text)) or {}
        file.smart_badge = "smart: " .. structured_mod.format_label(proj.format or "structured")
        if proj.summary and proj.summary ~= "" then
          file.smart_summary = proj.summary
        end
        disable_syntax = structured_mod.is_lockfile(proj.format)
      end
    end
  end

  local hunks = diff_mod.compute_hunks_from_lines(
    left_lines, right_lines,
    { ignore_whitespace = base_opts.ignore_whitespace },
    { left = spec.left_eol ~= false, right = spec.right_eol ~= false }
  )
  local moves = base_opts.moves and moved_mod.detect(left_lines, right_lines, hunks, {}) or {}
  local view = view_mod.build(left_lines, right_lines, hunks, {})
  local stats = compute_hunk_stats(hunks)
  file.move_count = #moves

  render_file_header(file, stats, base_opts, out)
  if file.smart_summary then
    out[#out + 1] = paint("  " .. file.smart_summary, base_opts.color, base_opts.theme.muted_fg, nil, false, false, true)
  end

  if #hunks == 0 then
    local msg
    if file.old_mode and file.new_mode and file.old_mode ~= file.new_mode then
      msg = string.format("File mode changed: %s → %s", file.old_mode, file.new_mode)
    elseif file.status == "renamed" then
      msg = "File renamed without content changes"
    elseif #left_lines == 0 and #right_lines == 0 then
      msg = file.status == "added" and "Empty file added"
        or (file.status == "deleted" and "Empty file deleted" or "No changes")
    else
      msg = "No content changes"
    end
    out[#out + 1] = paint("  " .. msg, base_opts.color, base_opts.theme.muted_fg, nil, false, false, true)
    return table.concat(out, "\n") .. "\n"
  end

  local min_num_w = base_opts.width < 60 and 2 or 3
  local file_opts = {}
  for k, v in pairs(base_opts) do file_opts[k] = v end
  file_opts.filename = path
  file_opts.disable_syntax = disable_syntax
  file_opts.num_l = math.max(min_num_w, #tostring(math.max(1, #left_lines)))
  file_opts.num_r = math.max(min_num_w, #tostring(math.max(1, #right_lines)))

  local context = tonumber(base_opts.context)
  if context == nil then context = 3 end

  local folds = {}
  if not base_opts.full and context >= 0 then
    folds = fold_mod.compute_pairs(view, {
      context = math.max(0, math.floor(context)),
      min_lines = 3,
      left_count = #left_lines,
      right_count = #right_lines,
    })
  end

  if #folds == 0 then
    render_section({
      left_lines = left_lines,
      right_lines = right_lines,
      left_start = 1,
      right_start = 1,
      left_eol = spec.left_eol,
      right_eol = spec.right_eol,
      hunks = hunks,
      moves = moves,
      view = view,
    }, file_opts, out)
  else
    local cur_l, cur_r = 1, 1
    for _, fold in ipairs(folds) do
      local seg_l_end = fold.left.start - 1
      local seg_r_end = fold.right.start - 1
      if seg_l_end >= cur_l or seg_r_end >= cur_r then
        local sm, slm, srm = slice_moves_for_section(moves, cur_l, seg_l_end, cur_r, seg_r_end)
        render_section({
          left_lines = slice_lines(left_lines, cur_l, seg_l_end),
          right_lines = slice_lines(right_lines, cur_r, seg_r_end),
          left_start = cur_l,
          right_start = cur_r,
          left_eol = true,
          right_eol = true,
          moves = sm,
          left_moved = slm,
          right_moved = srm,
        }, file_opts, out)
      end
      local plural = fold.count == 1 and "line" or "lines"
      render_separator(
        string.format("··· %d unchanged %s (L%d–%d / R%d–%d) ···",
          fold.count, plural, fold.left.start, fold.left.finish, fold.right.start, fold.right.finish),
        file_opts, out
      )
      cur_l = fold.left.finish + 1
      cur_r = fold.right.finish + 1
    end

    if cur_l <= #left_lines or cur_r <= #right_lines then
      local sm, slm, srm = slice_moves_for_section(moves, cur_l, #left_lines, cur_r, #right_lines)
      render_section({
        left_lines = slice_lines(left_lines, cur_l, #left_lines),
        right_lines = slice_lines(right_lines, cur_r, #right_lines),
        left_start = cur_l,
        right_start = cur_r,
        left_eol = spec.left_eol,
        right_eol = spec.right_eol,
        moves = sm,
        left_moved = slm,
        right_moved = srm,
      }, file_opts, out)
    end
  end

  if base_opts.kitty_session then
    pager_kitty.flush(base_opts.kitty_session)
  end

  return table.concat(out, "\n") .. "\n"
end

return M
