-- Shared window-layout idioms: the unfocusable-window opener, the canonical
-- winhl strings, and the per-pane-role window option tables used by the
-- diff session, merge, folder, and commit panel layouts.
local M = {}

-- Open a helper window (gutter, overview sidecar, status header) that should
-- not take focus. Older Neovim versions reject focusable/mouse for splits, so
-- fall back to a plain split when the first attempt fails.
function M.open_unfocusable_win(buf, anchor_win, opts)
  if not buf then
    return nil
  end
  opts = opts or {}
  local base = {
    split = opts.split or "right",
    win = anchor_win,
    width = opts.width,
    height = opts.height,
  }
  local ok, win = pcall(vim.api.nvim_open_win, buf, false, vim.tbl_extend("force", base, {
    focusable = false,
    mouse = false,
  }))
  if ok then
    return win
  end
  return vim.api.nvim_open_win(buf, false, base)
end

--- Key for the parts of a tabpage's layout DiffBandit does not own: the
--- editor size plus every foreign split window (file trees, quickfix, …) with
--- its size. Owned windows contribute only their id, so resizing them (the
--- user dragging the separator between the source panes, or DiffBandit's own
--- relayout) leaves the key alone, while opening, closing, or resizing a
--- foreign window changes it. Floats are ignored.
function M.foreign_layout_key(tabpage, owned)
  if not (tabpage and vim.api.nvim_tabpage_is_valid(tabpage)) then
    return nil
  end
  local is_owned = {}
  for _, win in pairs(owned or {}) do
    is_owned[win] = true
  end
  local parts = { vim.o.columns .. "x" .. vim.o.lines }
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tabpage)) do
    if vim.api.nvim_win_get_config(win).relative == "" then
      if is_owned[win] then
        parts[#parts + 1] = tostring(win)
      else
        parts[#parts + 1] = win .. ":" .. vim.api.nvim_win_get_width(win)
          .. "x" .. vim.api.nvim_win_get_height(win)
      end
    end
  end
  return table.concat(parts, ",")
end

local split = "VertSplit:DiffBanditSplit,WinSeparator:DiffBanditSplit"
local hidden_split = "VertSplit:DiffBanditHiddenSplit,WinSeparator:DiffBanditHiddenSplit"

M.winhl = {
  split = split,
  hidden_split = hidden_split,
  source = split .. ",CursorLine:DiffBanditCursorLine,SignColumn:DiffBanditSignColumn,Folded:DiffBanditFold",
  hidden_source = hidden_split .. ",CursorLine:DiffBanditCursorLine,SignColumn:DiffBanditSignColumn,Folded:DiffBanditFold",
  gutter = "Normal:DiffBanditConnectorContext,NormalNC:DiffBanditConnectorContext,"
    .. "WinBar:DiffBanditConnectorContext,WinBarNC:DiffBanditConnectorContext,"
    .. split .. ",CursorLine:DiffBanditCursorLine",
  hidden_gutter = "Normal:DiffBanditConnectorContext,NormalNC:DiffBanditConnectorContext,"
    .. "WinBar:DiffBanditConnectorContext,WinBarNC:DiffBanditConnectorContext,"
    .. hidden_split .. ",CursorLine:DiffBanditCursorLine",
  overview = "Normal:DiffBanditOverviewContext,NormalNC:DiffBanditOverviewContext,"
    .. "WinBar:DiffBanditOverviewContext,WinBarNC:DiffBanditOverviewContext,"
    .. hidden_split .. ",CursorLine:DiffBanditCursorLine",
  status = "Normal:DiffBanditStatus,NormalNC:DiffBanditStatus,"
    .. "StatusLine:DiffBanditStatusLine,StatusLineNC:DiffBanditStatusLine,"
    .. "WinBar:DiffBanditStatus,WinBarNC:DiffBanditStatus,"
    .. split .. ",CursorLine:DiffBanditStatus",
  panel = split .. ",Normal:DiffBanditStatus,NormalNC:DiffBanditStatus,CursorLine:DiffBanditCursorLine",
}

M.win_opts = {}

--- Window-local 'fillchars' for windows whose separator is hidden
--- (winhl.hidden_split): the user's global fillchars with a blank `vert`.
--- DiffBanditHiddenSplit alone paints the glyph fg = bg, which only hides it
--- when the background is opaque; a transparent theme would show the glyph in
--- the reference colour over the terminal background.
function M.hidden_separator_fillchars()
  local chars = vim.opt_global.fillchars:get()
  chars.vert = " "
  local parts = {}
  for key, value in pairs(chars) do
    parts[#parts + 1] = key .. ":" .. value
  end
  table.sort(parts)
  return table.concat(parts, ",")
end

--- Window-local 'fillchars' for a folded source pane: blanks `fold` so the
--- foldtext bar has clean background padding instead of trailing dashes,
--- and keeps `vert` blank when the pane's separator is hidden.
function M.fold_fillchars(hide_vert)
  local chars = vim.opt_global.fillchars:get()
  chars.fold = " "
  if hide_vert then
    chars.vert = " "
  end
  local parts = {}
  for key, value in pairs(chars) do
    parts[#parts + 1] = key .. ":" .. value
  end
  table.sort(parts)
  return table.concat(parts, ",")
end

--- Whether Neovim's 'diffopt' includes `followwrap`, which leaves 'wrap' at
--- the user's global value instead of forcing nowrap in diff panes.
function M.follow_wrap()
  return ("," .. (vim.o.diffopt or "") .. ","):find(",followwrap,", 1, true) ~= nil
end

-- Source/content pane: cursorline on, no gutter columns. 'scrolloff' -1 defers
-- to the user's global value, which diff and merge navigation allow for
-- (nvim.jump_context, nvim.scrolloff_rows). 'wrap' follows the user's global
-- setting when 'diffopt' includes `followwrap`, matching native diff mode.
function M.win_opts.source(winhl, overrides)
  local opts = {
    number = false,
    relativenumber = false,
    cursorline = true,
    wrap = M.follow_wrap() and vim.go.wrap == true,
    signcolumn = "no",
    scrolloff = -1,
    sidescrolloff = 0,
    -- Borrowed buffers can carry these from a native diff window.
    diff = false,
    scrollbind = false,
    cursorbind = false,
    foldmethod = "manual",
    foldenable = false,
    winhl = winhl or M.winhl.source,
  }
  if overrides then
    opts = vim.tbl_extend("force", opts, overrides)
  end
  return opts
end

-- Fixed-width helper pane (number gutters, connectors, overview sidecars).
-- `hide_separator` blanks the window's right separator: the two separators
-- between the number panes and the connector core, which the connector
-- renderers bridge (connector/bridge.lua, or the Kitty image) so a route
-- runs straight from a triangle into the core.
function M.win_opts.gutter(winhl, hide_separator)
  if hide_separator then
    local opts = M.win_opts.gutter(winhl or M.winhl.hidden_gutter)
    opts.fillchars = M.hidden_separator_fillchars()
    return opts
  end
  return {
    number = false,
    relativenumber = false,
    list = false,
    spell = false,
    cursorline = false,
    wrap = false,
    signcolumn = "no",
    foldcolumn = "0",
    scrolloff = 0,
    sidescrolloff = 0,
    scrollbind = false,
    cursorbind = false,
    winfixwidth = true,
    winhl = winhl or M.winhl.gutter,
  }
end

-- DiffBandit places its helper windows (gutters, connectors, overviews,
-- headers) itself. A native bind would drag one off the rows it belongs to,
-- so keep 'scrollbind' and 'cursorbind' off the windows `is_helper` names
-- whenever something such as `:windo set scrollbind` turns them on.
function M.keep_helpers_unbound(augroup, is_helper)
  vim.api.nvim_create_autocmd("OptionSet", {
    group = augroup,
    pattern = { "scrollbind", "cursorbind" },
    callback = function(event)
      if vim.v.option_command == "setglobal" then
        return
      end
      local win = vim.api.nvim_get_current_win()
      if vim.wo[win][event.match] and is_helper(win) then
        vim.api.nvim_set_option_value(event.match, false, { scope = "local", win = win })
      end
    end,
  })
end

-- One-line status header above a pane.
function M.win_opts.header(winhl)
  return {
    number = false,
    relativenumber = false,
    list = false,
    spell = false,
    cursorline = false,
    wrap = false,
    signcolumn = "no",
    foldcolumn = "0",
    scrollbind = false,
    cursorbind = false,
    winfixheight = true,
    statusline = " ",
    winhl = winhl or M.winhl.status,
  }
end

-- Commit-panel nav/commit windows. Review panels and file lists are UI chrome
-- (spell off); editable commit message panes keep the user's global 'spell'.
function M.win_opts.panel(overrides)
  local opts = {
    number = false,
    relativenumber = false,
    list = false,
    spell = false,
    cursorline = true,
    wrap = false,
    signcolumn = "no",
    foldcolumn = "0",
    winfixwidth = true,
    winhl = M.winhl.panel,
  }
  if overrides then
    opts = vim.tbl_extend("force", opts, overrides)
  end
  return opts
end

function M.win_opts.panel_commit(is_review)
  if is_review then
    return M.win_opts.panel()
  end
  return M.win_opts.panel({ spell = vim.go.spell })
end

local function split_win_rect(win)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return nil
  end
  local ok_cfg, cfg = pcall(vim.api.nvim_win_get_config, win)
  if not ok_cfg or not cfg or (cfg.relative ~= nil and cfg.relative ~= "") then
    return nil
  end
  local pos = vim.api.nvim_win_get_position(win)
  local width = vim.api.nvim_win_get_width(win)
  local height = vim.api.nvim_win_get_height(win)
  return {
    win = win,
    top = pos[1],
    left = pos[2],
    bottom = pos[1] + height,
    right = pos[2] + width,
  }
end

local function span_overlap(a1, a2, b1, b2)
  return math.min(a2, b2) - math.max(a1, b1)
end

local function point_to_span(point, lo, hi_exclusive)
  local hi = math.max(lo, hi_exclusive - 1)
  if point < lo then
    return lo - point
  end
  if point > hi then
    return point - hi
  end
  return 0
end

local function cursor_screen_anchor(rect)
  local ok_cur, cur = pcall(vim.api.nvim_win_get_cursor, rect.win)
  if ok_cur and cur then
    local ok_sp, sp = pcall(vim.fn.screenpos, rect.win, cur[1], cur[2] + 1)
    if ok_sp and type(sp) == "table" and (sp.row or 0) > 0 and (sp.col or 0) > 0 then
      return sp.row - 1, sp.col - 1
    end
  end
  return math.floor((rect.top + rect.bottom - 1) / 2), math.floor((rect.left + rect.right - 1) / 2)
end

local function motion_direction(prev, cur)
  local v_ov = span_overlap(prev.top, prev.bottom, cur.top, cur.bottom)
  local h_ov = span_overlap(prev.left, prev.right, cur.left, cur.right)
  if cur.right <= prev.left and v_ov > 0 then
    return "left", prev.left - cur.right
  end
  if cur.left >= prev.right and v_ov > 0 then
    return "right", cur.left - prev.right
  end
  if cur.bottom <= prev.top and h_ov > 0 then
    return "up", prev.top - cur.bottom
  end
  if cur.top >= prev.bottom and h_ov > 0 then
    return "down", cur.top - prev.bottom
  end
  return nil, nil
end

--- Choose where focus should land when WinEnter hits an unfocusable helper
--- window (gutter, overview sidecar, connector, status header).
--- Follows the geometric direction from `prev_win` into `helper_win` so
--- `<C-w>h/j/k/l` crosses helper strips into panels, diff panes, or foreign
--- splits, and stays in `prev_win` at tab edges instead of bouncing sideways.
function M.redirect_helper_target(helper_win, prev_win, is_helper, fallback)
  local cur = split_win_rect(helper_win)
  if not cur then
    return fallback
  end
  local tab = vim.api.nvim_win_get_tabpage(helper_win)
  local prev_valid = prev_win
    and prev_win ~= helper_win
    and vim.api.nvim_win_is_valid(prev_win)
    and vim.api.nvim_win_get_tabpage(prev_win) == tab
    and not is_helper(prev_win)
  local prev = prev_valid and split_win_rect(prev_win) or nil
  if not prev then
    return fallback
  end

  local dir = motion_direction(prev, cur)
  if not dir then
    return prev_win
  end

  local anchor_row, anchor_col = cursor_screen_anchor(prev)
  local best_win, best_primary, best_secondary
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if win ~= helper_win and win ~= prev_win and not is_helper(win) then
      local r = split_win_rect(win)
      if r then
        local primary, secondary
        if dir == "left" and r.right <= prev.left and span_overlap(r.top, r.bottom, prev.top, prev.bottom) > 0 then
          primary = prev.left - r.right
          secondary = point_to_span(anchor_row, r.top, r.bottom)
        elseif dir == "right" and r.left >= prev.right and span_overlap(r.top, r.bottom, prev.top, prev.bottom) > 0 then
          primary = r.left - prev.right
          secondary = point_to_span(anchor_row, r.top, r.bottom)
        elseif dir == "up" and r.bottom <= prev.top and span_overlap(r.left, r.right, prev.left, prev.right) > 0 then
          primary = prev.top - r.bottom
          secondary = point_to_span(anchor_col, r.left, r.right)
        elseif dir == "down" and r.top >= prev.bottom and span_overlap(r.left, r.right, prev.left, prev.right) > 0 then
          primary = r.top - prev.bottom
          secondary = point_to_span(anchor_col, r.left, r.right)
        end
        if primary ~= nil and (best_win == nil
            or primary < best_primary
            or (primary == best_primary and secondary < best_secondary)) then
          best_win, best_primary, best_secondary = win, primary, secondary
        end
      end
    end
  end

  return best_win or prev_win
end

return M
