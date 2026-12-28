-- Window and buffer geometry for a diff session: creates the tabpage, the
-- seven content panes (plus headers and panel when enabled), applies window
-- options, and keeps widths in sync on resize. Pure layout — rendering lives
-- in the session render pipeline.
local nvim = require("diffbandit.util.nvim")
local document = require("diffbandit.util.document")
local config_mod = require("diffbandit.config")
local layout = require("diffbandit.util.layout")
local smooth_scroll = require("diffbandit.util.smooth_scroll")
local winbar = require("diffbandit.util.winbar")

local set_buffer_options = nvim.set_buffer_options
local set_window_options = nvim.set_window_options
local set_window_width = nvim.set_window_width
local set_window_height = nvim.set_window_height

local M = {}

local function source_buffer_tag(source, side)
  if source.git_state == "untracked" then
    return "not tracked"
  end
  if source.git_state == "deleted" then
    return "deleted"
  end
  if source.git_ref and source.git_ref ~= "" then
    return source.git_ref
  end
  if source.git_target == "head" then
    return "HEAD"
  end
  if source.git_target == "index" then
    return "index"
  end
  if source.git_target == "worktree" then
    return "working tree"
  end
  if source.git_target == "rev" then
    return "revision"
  end
  return side
end

-- Display name for a scratch source pane, so `<C-g>`, `%` and statuslines show
-- the full path instead of "[Scratch]". The "(tag)" suffix keeps it distinct
-- from the real file's buffer (and from `document.find_loaded_buffer`).
local function source_buffer_name(source, side)
  local path = source.path
  if document.is_absolute_path(path) then
    return string.format("%s (%s)", path, source_buffer_tag(source, side))
  end
  local label = source.label or path
  if label and label ~= "" then
    return label:find("%(") and label or string.format("%s (%s)", label, side)
  end
  return string.format("[DiffBandit %s]", side)
end

local function set_scratch_name(buf, name)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return
  end
  local old_name = vim.api.nvim_buf_get_name(buf)
  local candidate = name
  local ok = false
  for n = 1, 50 do
    if n > 1 then
      candidate = string.format("%s [%d]", name, n)
    end
    if old_name == vim.fn.fnamemodify(candidate, ":p") or old_name == candidate then
      return
    end
    ok = pcall(vim.api.nvim_buf_set_name, buf, candidate)
    if ok then
      break
    end
  end
  if not ok or old_name == "" then
    return
  end
  -- Renaming leaves an unloaded, unlisted alternate buffer under the old name.
  for _, other in ipairs(vim.api.nvim_list_bufs()) do
    if other ~= buf and not vim.api.nvim_buf_is_loaded(other)
      and vim.api.nvim_buf_get_name(other) == old_name then
      pcall(vim.api.nvim_buf_delete, other, { force = true })
    end
  end
end

-- Name the non-editable source panes after their sources. Editable right
-- panes are the real file buffer and keep their own name.
function M.name_source_buffers(session)
  if session.left and (not session.left.editable or session.left.editable.deferred) then
    set_scratch_name(session.left_buf, source_buffer_name(session.left, "left"))
  end
  if session.right and (not session.right.editable or session.right.editable.deferred) then
    set_scratch_name(session.right_buf, source_buffer_name(session.right, "right"))
  end
end

local function create_buffers(session)
  -- Create buffers with basic options first (avoid bufhidden=wipe until in windows)
  local left_buf
  if session.left.editable then
    local acquired, acquire_err = document.acquire_buffer(session.left.editable)
    if acquired then
      left_buf = acquired
      document.refresh_source_from_editable(session.left)
    else
      nvim.notify_warn(tostring(acquire_err))
      session.left.editable = nil
      session.preserve_left_buffer_lines = false
    end
  end
  left_buf = left_buf or vim.api.nvim_create_buf(false, true)

  local left_overview_buf = session.overview_enabled and vim.api.nvim_create_buf(false, true) or nil
  local left_num_buf = vim.api.nvim_create_buf(false, true)
  local connector_buf = vim.api.nvim_create_buf(false, true)
  local right_num_buf = vim.api.nvim_create_buf(false, true)
  local right_overview_buf = session.overview_enabled and vim.api.nvim_create_buf(false, true) or nil
  local right_buf
  if session.right.editable then
    local acquired, acquire_err = document.acquire_buffer(session.right.editable)
    if acquired then
      right_buf = acquired
      document.refresh_source_from_editable(session.right)
    else
      nvim.notify_warn(tostring(acquire_err))
      session.right.editable = nil
      session.preserve_right_buffer_lines = false
    end
  end
  right_buf = right_buf or vim.api.nvim_create_buf(false, true)

  local left_header_buf = session.status_enabled and vim.api.nvim_create_buf(false, true) or nil
  local center_header_buf = session.status_enabled and vim.api.nvim_create_buf(false, true) or nil
  local right_header_buf = session.status_enabled and vim.api.nvim_create_buf(false, true) or nil
  local panel_nav_buf = session.panel_enabled and vim.api.nvim_create_buf(false, true) or nil
  local panel_commit_buf = session.panel_enabled and vim.api.nvim_create_buf(false, true) or nil
  if panel_nav_buf then
    local nav_prefix = session.panel_mode == "review" and "diffbandit-review-" or "diffbandit-changes-"
    pcall(vim.api.nvim_buf_set_name, panel_nav_buf, nav_prefix .. tostring(session.id))
  end
  if panel_commit_buf then
    pcall(vim.api.nvim_buf_set_name, panel_commit_buf, "diffbandit-commit-" .. tostring(session.id))
  end

  session.left_buf = left_buf
  session.left_overview_buf = left_overview_buf
  session.left_num_buf = left_num_buf
  session.connector_buf = connector_buf
  session.right_num_buf = right_num_buf
  session.right_overview_buf = right_overview_buf
  session.right_buf = right_buf
  session.left_header_buf = left_header_buf
  session.center_header_buf = center_header_buf
  session.right_header_buf = right_header_buf
  if session.panel_enabled then
    session.panel = {
      nav_buf = panel_nav_buf,
      commit_buf = panel_commit_buf,
      message_lines = session.panel_message_lines or { "" },
      amend = session.panel_amend == true,
      mode = session.panel_mode,
      details = session.panel_details,
      visible = false,
      -- A review opened from the Git log shows the commit in the docked
      -- log's detail pane, so its panel is just the file tree.
      nav_only = session:docks_log(),
    }
  end

  -- Set non-destructive options first
  if session.left.editable then
    set_buffer_options(left_buf, { modifiable = true, filetype = session.left.filetype })
  else
    set_buffer_options(left_buf, {
      buftype = "nofile",
      swapfile = false,
      modifiable = false,
      filetype = session.left.filetype,
    })
  end

  if session.right.editable then
    set_buffer_options(right_buf, {
      modifiable = true,
      filetype = session.right.filetype,
    })
  else
    set_buffer_options(right_buf, {
      buftype = "nofile",
      swapfile = false,
      modifiable = true,
      filetype = session.right.filetype,
    })
  end

  local helper_bufs = {
    left_num_buf,
    connector_buf,
    right_num_buf,
  }
  for _, extra in ipairs({
    left_overview_buf or false,
    right_overview_buf or false,
    left_header_buf or false,
    center_header_buf or false,
    right_header_buf or false,
  }) do
    if extra then
      helper_bufs[#helper_bufs + 1] = extra
    end
  end
  for _, buf in ipairs(helper_bufs) do
    set_buffer_options(buf, {
      buftype = "nofile",
      swapfile = false,
      modifiable = false,
    })
    smooth_scroll.disable_chrome(buf)
  end

  if panel_nav_buf then
    set_buffer_options(panel_nav_buf, {
      buftype = "nofile",
      swapfile = false,
      modifiable = false,
    })
  end
  if panel_commit_buf then
    set_buffer_options(panel_commit_buf, {
      buftype = "acwrite",
      swapfile = false,
      modifiable = false,
    })
  end
end

local function open_windows(session)
  -- Put buffers in windows BEFORE setting bufhidden=wipe.
  -- Final order:
  -- LEFT OVERVIEW | LEFT CONTENT | LEFT NUMBERS | CONNECTOR | RIGHT NUMBERS | RIGHT CONTENT | RIGHT OVERVIEW.
  -- nvim_open_win() split configs let gutter panes opt out of mouse/focus where
  -- the running Nvim supports it.
  local left_win
  local left_overview_win
  local right_win
  local right_overview_win
  local left_header_win
  local center_header_win
  local right_header_win
  local panel_nav_win
  local panel_commit_win
  local left_num_win
  local connector_win
  local right_num_win

  local function open_gutter_win(buf, anchor_win, width)
    return layout.open_unfocusable_win(buf, anchor_win, { width = width })
  end

  local function open_sidecar_win(buf, anchor_win, split, width)
    return layout.open_unfocusable_win(buf, anchor_win, { split = split, width = width })
  end

  local function open_status_win(buf, anchor_win, split)
    return layout.open_unfocusable_win(buf, anchor_win, { split = split })
  end

  if session.panel_enabled then
    local panel_config = config_mod.section(session.config, "git", "panel")
    panel_nav_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(panel_nav_win, session.panel.nav_buf)
    set_window_width(panel_nav_win, panel_config.width or 42)
    if session.status_enabled then
      left_header_win = vim.api.nvim_open_win(session.left_header_buf, false, {
        split = "right",
        win = panel_nav_win,
      })
    else
      left_win = vim.api.nvim_open_win(session.left_buf, false, {
        split = "right",
        win = panel_nav_win,
      })
      left_overview_win = open_sidecar_win(session.left_overview_buf, left_win, "left", session.overview_width)
    end
    if not session.panel.nav_only then
      panel_commit_win = vim.api.nvim_open_win(session.panel.commit_buf, false, {
        split = "below",
        win = panel_nav_win,
        height = panel_config.commit_height or 10,
      })
    end
  end

  if session.status_enabled then
    if not session.panel_enabled then
      left_header_win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(left_header_win, session.left_header_buf)
    end
    left_win = vim.api.nvim_open_win(session.left_buf, false, {
      split = "below",
      win = left_header_win,
    })
    left_overview_win = open_sidecar_win(session.left_overview_buf, left_win, "left", session.overview_width)

    center_header_win = open_status_win(session.center_header_buf, left_header_win, "right")
    right_header_win = open_status_win(session.right_header_buf, center_header_win, "right")

    right_win = vim.api.nvim_open_win(session.right_buf, false, {
      split = "right",
      win = left_win,
    })
    left_num_win = open_gutter_win(session.left_num_buf, left_win, session.left_number_pane_width)
    connector_win = open_gutter_win(session.connector_buf, left_num_win, session.connector_core_width)
    right_num_win = open_gutter_win(session.right_num_buf, connector_win, session.right_number_pane_width)
    right_overview_win = open_sidecar_win(session.right_overview_buf, right_win, "right", session.overview_width)
  else
    if not session.panel_enabled then
      left_win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(left_win, session.left_buf)
    end
    if not left_overview_win then
      left_overview_win = open_sidecar_win(session.left_overview_buf, left_win, "left", session.overview_width)
    end
    right_win = vim.api.nvim_open_win(session.right_buf, false, {
      split = "right",
      win = left_win,
    })
    vim.api.nvim_win_set_buf(right_win, session.right_buf)
    left_num_win = open_gutter_win(session.left_num_buf, left_win, session.left_number_pane_width)
    connector_win = open_gutter_win(session.connector_buf, left_num_win, session.connector_core_width)
    right_num_win = open_gutter_win(session.right_num_buf, connector_win, session.right_number_pane_width)
    right_overview_win = open_sidecar_win(session.right_overview_buf, right_win, "right", session.overview_width)
  end

  session.left_win = left_win
  session.left_overview_win = left_overview_win
  session.left_num_win = left_num_win
  session.connector_win = connector_win
  session.right_num_win = right_num_win
  session.right_overview_win = right_overview_win
  session.right_win = right_win
  session.left_header_win = left_header_win
  session.center_header_win = center_header_win
  session.right_header_win = right_header_win
  if session.panel_enabled then
    session.panel.nav_win = panel_nav_win
    session.panel.commit_win = panel_commit_win
  end
end

-- Window-local options live per (window, buffer): displaying a different
-- buffer in the window (editable worktree files swapped in by the file
-- queue) silently reverts them to that buffer's defaults — 'wrap' coming
-- back on desyncs the pane's screen rows from its unwrappable gutters,
-- and folds undo ]c alignment. Re-apply after every right-buffer swap.
-- The windows whose rows line up under a winbar (see util/winbar).
local function compact_list(...)
  local out = {}
  for i = 1, select("#", ...) do
    local v = select(i, ...)
    if v then
      out[#out + 1] = v
    end
  end
  return out
end

local function winbar_spec(session)
  return {
    content = compact_list(session.left_win, session.right_win),
    gutters = compact_list(
      session.left_overview_win,
      session.left_num_win,
      session.connector_win,
      session.right_num_win,
      session.right_overview_win
    ),
    headers = compact_list(session.left_header_win, session.center_header_win, session.right_header_win),
  }
end

local function apply_left_source_window_options(session)
  local hidden = session.overview_enabled
  local highlight = hidden and layout.winhl.hidden_source or layout.winhl.source
  local options = layout.win_opts.source(highlight, {
    signcolumn = session.left.editable and "auto" or "no",
    fillchars = hidden and layout.hidden_separator_fillchars() or nil,
  })

  set_window_options(session.left_win, options)
end

local function apply_right_source_window_options(session)
  local hidden = session.overview_enabled
  set_window_options(session.right_win, layout.win_opts.source(hidden and layout.winhl.hidden_source or layout.winhl.source, {
    signcolumn = session.right.editable and "auto" or "no",
    fillchars = hidden and layout.hidden_separator_fillchars() or nil,
  }))
  winbar.align(winbar_spec(session))
end

local function apply_window_options(session)
  if session.left.editable then
    apply_left_source_window_options(session)
  else
    set_window_options(session.left_win, layout.win_opts.source())
  end

  for _, win in ipairs({ session.left_overview_win, session.right_overview_win }) do
    if win then
      set_window_options(win, layout.win_opts.gutter(layout.winhl.overview))
      set_window_options(win, { fillchars = layout.hidden_separator_fillchars() })
      set_window_width(win, session.overview_width)
    end
  end

  -- The number pane | core | number pane separators are bridged, not drawn.
  set_window_options(session.left_num_win, layout.win_opts.gutter(nil, true))
  set_window_options(session.connector_win, layout.win_opts.gutter(nil, true))
  set_window_options(session.right_num_win, layout.win_opts.gutter())

  apply_right_source_window_options(session)

  for _, win in ipairs({ session.left_header_win, session.center_header_win, session.right_header_win }) do
    if win then
      set_window_options(win, layout.win_opts.header())
      set_window_height(win, 1)
    end
  end

  if session.panel_enabled then
    local panel_config = config_mod.section(session.config, "git", "panel")
    local is_review = session.panel.mode == "review"
      or (((session.file_queue or {}).opts or {}).read_only == true)
    if session.panel.nav_win then
      set_window_options(session.panel.nav_win, layout.win_opts.panel())
      set_window_width(session.panel.nav_win, panel_config.width or 42)
    end
    if session.panel.commit_win then
      set_window_options(session.panel.commit_win, layout.win_opts.panel_commit(is_review))
      set_window_width(session.panel.commit_win, panel_config.width or 42)
      set_window_height(session.panel.commit_win, panel_config.commit_height or 10)
    end
  end
end

-- A quickfix jump replaces the focused pane's buffer before the session can
-- react, and wiping a source pane ends the session. Sessions that follow the
-- list keep their scratch panes alive and delete them in dispose.
function M.source_scratch_bufhidden(session)
  return session:follows_quickfix() and "hide" or "wipe"
end

-- Now that all buffers are displayed in windows, set bufhidden for cleanup:
-- wipe for session-owned scratch buffers, hide for panel and editable buffers
-- that outlive the layout.
local function finalize_bufhidden(session)
  set_buffer_options(session.left_buf, {
    bufhidden = session.left.editable and "hide" or M.source_scratch_bufhidden(session),
  })
  for _, field in ipairs({
    "left_overview_buf",
    "right_overview_buf",
    "left_num_buf",
    "connector_buf",
    "right_num_buf",
    "left_header_buf",
    "center_header_buf",
    "right_header_buf",
  }) do
    local buf = session[field]
    if buf then
      set_buffer_options(buf, { bufhidden = "wipe" })
    end
  end
  set_buffer_options(session.right_buf, {
    bufhidden = session.right.editable and "hide" or M.source_scratch_bufhidden(session),
  })
  if session.panel then
    for _, buf in ipairs({ session.panel.nav_buf, session.panel.commit_buf }) do
      if buf then
        set_buffer_options(buf, { bufhidden = "hide" })
      end
    end
  end
end

local function set_initial_focus(session)
  local navigation = session.config.navigation or {}
  local initial_focus = navigation.initial_focus == "left" and "left" or "right"
  local initial_win = initial_focus == "left" and session.left_win or session.right_win
  if session.panel_enabled and (config_mod.section(session.config, "git", "panel").focus_on_open or "panel") == "panel" then
    initial_win = session.panel.nav_win
  end
  if session.left.editable then
    document.ensure_language_features(session.left_buf, session.left.filetype)
  else
    document.ensure_syntax_features(session.left_buf, session.left.filetype)
  end
  if session.right.editable then
    document.ensure_language_features(session.right_buf, session.right.filetype)
  else
    document.ensure_syntax_features(session.right_buf, session.right.filetype)
  end
  vim.api.nvim_set_current_win(initial_win)
  session.last_source_win = (session.panel and initial_win == session.panel.nav_win) and session.right_win or initial_win
  session.last_source_side = initial_focus

  local left_name = session.left.label or session.left.path or ""
  local right_name = session.right.label or session.right.path or ""
  session.title = string.format("DiffBandit: %s ↔ %s", left_name, right_name)
  vim.api.nvim_tabpage_set_var(session.tabpage, "diffbandit_title", session.title)
end

function M.apply_left_source_window_options(session)
  apply_left_source_window_options(session)
end

-- A quickfix jump replaced a pane's buffer, which reverts its window options.
function M.apply_source_window_options(session)
  apply_window_options(session)
end

function M.apply_right_source_window_options(session)
  apply_right_source_window_options(session)
end

M.winbar_spec = winbar_spec
M._private = { source_buffer_name = source_buffer_name }

function M.open(session)
  nvim.open_tab()
  session.tabpage = vim.api.nvim_get_current_tabpage()
  session.tabnr = vim.api.nvim_tabpage_get_number(session.tabpage)

  create_buffers(session)
  M.name_source_buffers(session)
  open_windows(session)
  apply_window_options(session)
  session:resize_layout()
  finalize_bufhidden(session)

  set_initial_focus(session)
end

function M.resize(session)
  if session.panel then
    local panel_config = config_mod.section(session.config, "git", "panel")
    if session.panel.nav_win and vim.api.nvim_win_is_valid(session.panel.nav_win) then
      set_window_width(session.panel.nav_win, panel_config.width or 42)
    end
    if session.panel.commit_win and vim.api.nvim_win_is_valid(session.panel.commit_win) then
      set_window_width(session.panel.commit_win, panel_config.width or 42)
      set_window_height(session.panel.commit_win, panel_config.commit_height or 10)
    end
  end

  local valid_windows = compact_list(
    session.left_overview_win,
    session.left_win,
    session.left_num_win,
    session.connector_win,
    session.right_num_win,
    session.right_win,
    session.right_overview_win
  )
  for _, win in ipairs(valid_windows) do
    if not vim.api.nvim_win_is_valid(win) then
      return
    end
  end

  local function apply_fixed_widths()
    if session.left_overview_win then
      set_window_width(session.left_overview_win, session.overview_width)
    end
    set_window_width(session.left_num_win, session.left_number_pane_width)
    set_window_width(session.connector_win, session.connector_core_width)
    set_window_width(session.right_num_win, session.right_number_pane_width)
    if session.right_overview_win then
      set_window_width(session.right_overview_win, session.overview_width)
    end
  end

  apply_fixed_widths()

  local total_width = 0
  for _, win in ipairs(valid_windows) do
    total_width = total_width + vim.api.nvim_win_get_width(win)
  end
  local separator_width = #valid_windows - 1
  total_width = total_width + separator_width

  local overview_fixed_width = (session.overview_enabled and (session.overview_width * 2) or 0)
  local fixed_width = session.left_number_pane_width + session.connector_core_width
    + session.right_number_pane_width + overview_fixed_width
  local content_width = total_width - fixed_width - separator_width
  if content_width < 2 then
    return
  end

  local left_width = math.floor(content_width / 2)
  local right_width = content_width - left_width
  set_window_width(session.left_win, left_width)
  set_window_width(session.right_win, right_width)
  apply_fixed_widths()

  if session.status_enabled then
    local overview_header_extra = session.overview_enabled and (session.overview_width + 1) or 0
    local center_fixed_width = session.left_number_pane_width + session.connector_core_width + session.right_number_pane_width
    local center_header_width = center_fixed_width + 2
    -- Image connectors shrink the core to an IntelliJ-sized divider; the
    -- header row is its own split row, so keep the center header wide
    -- enough for the compact status instead of truncating it.
    local header_extra = 0
    if session.connector_renderer == "kitty" then
      local ok, lines = pcall(require("diffbandit.util.status").build, session)
      local need = ok and lines and lines.center_compact and (vim.fn.strdisplaywidth(lines.center_compact) + 2) or 0
      header_extra = math.max(0, math.min(need - center_header_width, left_width + right_width - 20))
    end
    local left_extra = math.floor(header_extra / 2)
    set_window_width(session.left_header_win, left_width + overview_header_extra - left_extra)
    set_window_width(session.center_header_win, center_header_width + header_extra)
    set_window_width(session.right_header_win, right_width + overview_header_extra - (header_extra - left_extra))
    set_window_height(session.left_header_win, 1)
    set_window_height(session.center_header_win, 1)
    set_window_height(session.right_header_win, 1)
    session:render_status_headers()
  end
end

return M
