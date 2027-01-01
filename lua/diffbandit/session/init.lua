local state = require("diffbandit.state")
local actions = require("diffbandit.session.actions")
local status = require("diffbandit.util.status")
local panel_mod = require("diffbandit.panel")
local nvim = require("diffbandit.util.nvim")
local document = require("diffbandit.util.document")
local overview = require("diffbandit.util.overview")
local amend_mode = require("diffbandit.util.amend_mode")
local queue_host = require("diffbandit.host.queue")
local quickfix = require("diffbandit.host.quickfix")
local git = require("diffbandit.git")
local fugitive = require("diffbandit.git.fugitive")
local ui = require("diffbandit.util.ui")
local rowmap = require("diffbandit.util.rowmap")
local connector_width = require("diffbandit.connector.width")
local separator_bridge = require("diffbandit.connector.bridge")
local keymaps = require("diffbandit.util.keymaps")
local session_layout = require("diffbandit.session.layout")
local render_host = require("diffbandit.session.render_host")
local config_mod = require("diffbandit.config")
local keyhelp = require("diffbandit.util.keyhelp")
local view_builder = require("diffbandit.diff.view")
local keep_view = require("diffbandit.session.keep_view")
local live_sources = require("diffbandit.session.live")
local diff_document = require("diffbandit.diff.document")
local structured = require("diffbandit.structured")
local kitty = require("diffbandit.kitty")
local winbar = require("diffbandit.util.winbar")
local layout = require("diffbandit.util.layout")
local smooth_scroll = require("diffbandit.util.smooth_scroll")
local open_file = require("diffbandit.session.open_file")
local events = require("diffbandit.events")
local diff_fold = require("diffbandit.diff.fold")
local local_review_mod = require("diffbandit.review")
local session_render = require("diffbandit.session.render")
local image_mod = require("diffbandit.image")

local Session = {}
Session.__index = Session
render_host.install(Session)

local function display_number_width(source)
  local width = ui.digits_of(#(source and source.lines or {}))
  local override = tonumber(source and source.display_number_width)
  if override and override > width then
    width = override
  end
  return width
end

local function is_git_queue(queue)
  return queue and queue.kind == "git"
end

local function has_panel_queue(queue)
  return queue ~= nil and (queue.kind == "git" or queue.kind == "custom")
end

local function is_active_editable(source)
  return source ~= nil and source.editable ~= nil and source.editable.deferred ~= true
end

local function prepare_editable_side(source, defer)
  if not (source and source.editable) then
    return
  end
  local editable = source.editable
  if editable.bufnr and vim.api.nvim_buf_is_loaded(editable.bufnr) then
    editable.deferred = nil
    document.refresh_source_from_editable(source)
    return
  end
  local existing = editable.path and document.find_loaded_buffer(editable.path) or nil
  if existing then
    editable.bufnr = existing
    editable.deferred = nil
    document.refresh_source_from_editable(source)
    return
  end
  if defer then
    editable.bufnr = nil
    editable.deferred = true
    return
  end
  editable.deferred = nil
  local acquired, acquire_err = document.acquire_buffer(editable)
  if acquired then
    document.refresh_source_from_editable(source)
  else
    nvim.notify_warn(tostring(acquire_err))
    source.editable = nil
  end
end

local function displayed_staged_chunks(session)
  if not config_mod.staging_enabled(session.config) then
    return {}
  end
  return actions.staged_chunk_states(session)
end

local function git_action_markers_enabled(session)
  local queue, index = session.file_queue, session.file_queue_index
  if not is_git_queue(queue) or not config_mod.staging_enabled(session.config) then
    return false
  end
  local entry = queue.entries and queue.entries[index or queue.index or 1]
  return entry ~= nil and entry.actions_enabled ~= false
end

local set_win_view_topline = nvim.set_win_view_topline
local get_win_view_topline = nvim.get_win_view_topline

local set_buffer_options = nvim.set_buffer_options

local function apply_document_model(self, model, invalidate)
  self.hunks = model.hunks
  self.moves = model.moves or {}
  self.move_index = model.move_index or { left_map = {}, right_map = {}, by_id = {} }
  self.aligned_move = nil
  if self.detect_moved == nil then
    local mb = (((self.config or {}).diff or {}).moved_blocks) or {}
    self.detect_moved = mb.enabled ~= false
  end
  self.view = model.view
  self.document_model = model
  self.document_identity = model.identity
  if invalidate ~= false then
    self:invalidate_render_caches()
  end
  if model.base_paths then
    self.base_paths_cache = model.base_paths
  end
end

local function build_document_for_sources(self, sources, config)
  self.document_lru = self.document_lru or diff_document.new_lru()
  return diff_document.get_or_build(sources, config, {
    store = diff_document.resolve_store(self, sources),
    lru = self.document_lru,
  })
end

function Session:overview_marks(side)
  self.overview_marks_cache = self.overview_marks_cache or {}
  local key = tostring(side) .. ":" .. tostring(self.current_chunk or 0)
  if not self.overview_marks_cache[key] then
    self.overview_marks_cache[key] = overview.build_marks(self.view, side, self.current_chunk)
  end
  return self.overview_marks_cache[key]
end

-- Width/marker fields shared by Session.start and replace_sources; both must
-- recompute these identically whenever sources or view change.
local function assign_pane_metrics(self, sources, view)
  self.left_number_width = display_number_width(sources.left)
  self.right_number_width = display_number_width(sources.right)
  self.stage_marker_width = git_action_markers_enabled(self) and 1 or 0
  self.left_stage_marker_width = 0
  self.right_stage_marker_width = self.stage_marker_width
  self.left_number_pane_width = ui.number_pane_width(self.left_number_width) + self.left_stage_marker_width
  self.right_number_pane_width = ui.number_pane_width(self.right_number_width) + self.right_stage_marker_width
  self.connector_core_width = connector_width.base(view, self.config)
end

local function entry_identity(entry)
  if not entry then
    return nil
  end
  return { path = entry.path, old_path = entry.old_path }
end

local function source_text_string(src)
  if not src then
    return ""
  end
  if type(src.text) == "string" then
    return src.text
  end
  return table.concat(src.lines or {}, "\n")
end

local function make_projected_side(orig, text_str, summary)
  local clean = (text_str or ""):gsub("\r\n", "\n"):gsub("\n$", "")
  local lines = clean == "" and {} or vim.split(clean, "\n", { plain = true })
  return {
    lines = lines,
    text = text_str or "",
    eol = true,
    editable = nil,
    filetype = nil,
    path = orig and orig.path or nil,
    display_path = orig and orig.display_path or nil,
    git_relpath = orig and orig.git_relpath or nil,
    label = orig and orig.label or nil,
    ref_label = orig and orig.ref_label or nil,
    git_ref = orig and orig.git_ref or nil,
    git_target = orig and orig.git_target or nil,
    git_state = orig and orig.git_state or nil,
    structured = true,
    structured_summary = summary,
  }
end

local function resolve_structured_sources(self, raw_sources)
  self.structured_overrides = self.structured_overrides or {}
  self._raw_sources = raw_sources
  self.structured_active = false
  self.structured_summary = nil
  self.structured_format = nil
  self.structured_available = false
  self.structured_path = nil

  if not raw_sources or not raw_sources.left or not raw_sources.right then
    return raw_sources
  end
  local l, r = raw_sources.left, raw_sources.right
  if l.binary_hex or r.binary_hex or l.binary_hidden or r.binary_hidden
      or l.image_meta or r.image_meta then
    return raw_sources
  end
  local path = r.git_relpath or r.path or r.display_path or l.git_relpath or l.path or l.display_path
  local default_smart, fmt = structured.default_smart_for(path, self.config)
  if not fmt then
    return raw_sources
  end
  local sc = structured.config(self.config)
  if (structured.is_lockfile(fmt) and sc.lockfiles == "off")
      or (not structured.is_lockfile(fmt) and sc.data == "off") then
    return raw_sources
  end
  self.structured_available = true
  self.structured_path = path
  self.structured_format = fmt

  local override = self.structured_overrides[path]
  local want_smart = override ~= nil and override or default_smart
  if not want_smart then
    return raw_sources
  end

  local proj = structured.project(path, source_text_string(l), source_text_string(r), self.config)
  if not proj then
    return raw_sources
  end
  self.structured_active = true
  self.structured_summary = proj.summary
  return {
    left = make_projected_side(l, proj.left_text, proj.summary),
    right = make_projected_side(r, proj.right_text, proj.summary),
  }
end

function Session.start(sources, config, opts)
  opts = opts or {}
  local self = setmetatable({}, Session)
  self.id = state.next_session_id()
  self.kind = "diff"
  self.config = config
  self.file_queue = opts.queue
  self.file_queue_index = opts.queue and (opts.queue.index or 1) or nil
  self.last_emitted_file = entry_identity(queue_host.current_entry(self))
  self.document_lru = diff_document.new_lru()
  sources = resolve_structured_sources(self, sources)
  local model, err = build_document_for_sources(self, sources, config)
  if not model then
    return nil, err
  end

  self.left = sources.left
  self.right = sources.right
  apply_document_model(self, model, false)
  local view = model.view
  self.current_chunk = opts.chunk_position == "top" and 0 or (view.chunks[1] and 1 or 0)
  self.pending_file_boundary = nil
  self.right_number_padding = self.config.ui.right_number_padding or 2
  self.ns = vim.api.nvim_create_namespace("DiffBanditHighlights" .. self.id)
  self.active_ns = vim.api.nvim_create_namespace("DiffBanditActive" .. self.id)
  self.path_ns = vim.api.nvim_create_namespace("DiffBanditConnectorPaths" .. self.id)
  self.overview_ns = vim.api.nvim_create_namespace("DiffBanditOverview" .. self.id)
  self.autocmd_group = nil
  self.disposed = false

  assign_pane_metrics(self, sources, view)
  self.purrview_overview = overview.replaced_by_purrview(self.config)
  self.overview_enabled = overview.enabled(self.config)
  self.overview_width = self.overview_enabled and overview.width(self.config) or 0
  self.connector_width_cache = {}
  self:invalidate_render_caches()
  if model.base_paths then
    self.base_paths_cache = model.base_paths
  end
  self.staged_chunk_states = displayed_staged_chunks(self)
  self.status_enabled = status.enabled(self.config)
  self.panel_enabled = opts.panel == true
  self.panel_mode = opts.panel_mode or "commit"
  self.panel_details = opts.panel_details
  self.panel_initial_selection = opts.panel_initial_selection
  self.panel_message_lines = opts.panel_message_lines
  self.panel_amend = opts.panel_amend == true
  self.normal_queue_opts = opts.panel_normal_queue_opts or (self.file_queue and self.file_queue.normal_opts)
  self.return_to = opts.return_to
  self.preserve_left_buffer_lines = self.left.editable ~= nil
  self.preserve_right_buffer_lines = self.right.editable ~= nil
  self.suppress_right_context_highlights = self.right.editable ~= nil

  local fold_cfg = diff_fold.config(self.config)
  if opts.fold_unchanged ~= nil then
    self.fold_unchanged = opts.fold_unchanged == true
  else
    self.fold_unchanged = fold_cfg.enabled == true
  end
  self.fold_context = opts.fold_context ~= nil
    and math.max(0, math.floor(tonumber(opts.fold_context) or fold_cfg.context))
    or nil
  self.fold_groups = {}
  self.fold_group_states = {}
  self.syncing_folds = false

  self.image_diff = image_mod.new(self, self.config)

  -- Optional Kitty graphics connector: resolves "kitty" or "cells" now and
  -- flips later if an "auto" probe answers (or the terminal rejects images).
  kitty.attach(self, {
    on_change = function()
      if self.disposed then
        return
      end
      local was_img = self.image_diff and self.image_diff.active
      if self.image_diff and not self.image_diff.user_disabled then
        self.image_diff:set_sources(self.left, self.right)
      elseif self.image_diff and not kitty.enabled(self) then
        self.image_diff.active = false
        self.image_diff:hide()
      end
      local is_img = self.image_diff and self.image_diff.active
      if was_img ~= is_img then
        self:clear_keymaps()
        self:setup_keymaps()
      end
      self:invalidate_render_caches()
      self:precompute_connector_core_width()
      self.last_viewport_render_key = nil
      self:rerender_for_viewport()
    end,
    refresh = function()
      if self.disposed then
        return
      end
      if self.image_diff and self.image_diff.active then
        self.image_diff:invalidate()
        self.image_diff:render()
        return
      end
      self.last_viewport_render_key = nil
      self:rerender_for_viewport()
    end,
  })

  local is_pr_queue = self.file_queue and self.file_queue.opts and self.file_queue.opts.review_kind == "pr"
  if not self.pr_review and not is_pr_queue then
    local_review_mod.attach(self)
  end
  self:open_layout()
  if self.panel_enabled then
    panel_mod.attach(self, {
      initial_selection = self.panel_initial_selection,
      no_initial_selection = not self.panel_initial_selection,
    })
  end
  local walk = self.file_queue and self.file_queue.log_walk
  if self:docks_log() and not walk.dock_hidden then
    self:show_log_dock()
  end
  if self.fold_unchanged then
    session_render.ensure_source_text(self)
    self:apply_folds()
  end
  self.image_diff:set_sources(self.left, self.right)
  self:precompute_connector_core_width()
  self:render()
  self:setup_autocmds()
  self:setup_keymaps()
  if self.local_review and not self.pr_review then
    self.local_review:paint_inline_comments()
  end
  if self.file_queue and #(self.file_queue.entries or {}) > 1 then
    -- Warm the next files right after first paint so the very first `j` or `]f`
    -- is already a cache hit.
    queue_host.prefetch_neighbors(self, self.file_queue_index, 20)
  end

  if self.current_chunk > 0 and not (self.image_diff and self.image_diff.active) then
    vim.schedule(function()
      if not self.disposed then
        local chunk = self.view.chunks[self.current_chunk]
        if chunk then
          -- Mirror goto_chunk's clip-bounded active paint, but only scroll
          -- when the first hunk is outside the initial top-of-file viewport.
          -- Near-top diffs (and the integration visual contracts) keep
          -- document start; distant first hunks still jump so the clip
          -- covers the overlay.
          local clip = self.last_render_clip or self.last_paint_clip
          local in_open_viewport = false
          if clip and clip.meta_min and clip.meta_max then
            in_open_viewport = chunk.display_end >= clip.meta_min
              and chunk.display_start <= clip.meta_max
          end
          if not in_open_viewport then
            self:align_chunk_viewports(chunk)
            clip = self.last_render_clip or self.last_paint_clip
          end
          self:highlight_active_chunk(chunk, {
            clip = clip,
            -- Align already placed cursors/gutters; otherwise match the
            -- pre-scroll open path (cursor on hunk, toplines unchanged).
            position_cursor = in_open_viewport,
            sync_gutters = in_open_viewport,
            render_chrome = true,
          })
          self:note_chunk_anchor()
        end
      end
    end)
  end
  self:note_chunk_anchor()

  return self
end

function Session:open_layout()
  session_layout.open(self)
end

function Session:resize_layout()
  session_layout.resize(self)
  self.foreign_layout_key = layout.foreign_layout_key(self.tabpage, self:owned_windows())
  if self.image_diff and self.image_diff.active then
    self.image_diff:render()
  end
end

-- Split windows this session lays out (content, gutters, sidecars, headers,
-- and the attached commit panel).
function Session:owned_windows()
  local panel = self.panel or {}
  local wins = {}
  for _, win in ipairs({
    self.left_overview_win or false,
    self.left_win or false,
    self.left_num_win or false,
    self.connector_win or false,
    self.right_num_win or false,
    self.right_win or false,
    self.right_overview_win or false,
    self.left_header_win or false,
    self.center_header_win or false,
    self.right_header_win or false,
    panel.nav_win or false,
    panel.commit_win or false,
  }) do
    if win then
      wins[#wins + 1] = win
    end
  end
  return wins
end

-- Wrapped line heights follow the source panes' width and wrap-related
-- options ('wrap', 'linebreak', 'tabstop', …). When either row map
-- changes, the gutters and routes must be rebuilt in the new row space.
function Session:refresh_row_maps()
  ui.schedule_once(self, "row_map_refresh_scheduled", function()
    if self.disposed then
      return
    end
    local before = self.row_map_signature
    self:row_maps({ verify = true })
    if self.row_map_signature ~= before then
      self:render()
      self:sync_gutter_viewports()
    end
  end, 0)
end

function Session:render_overviews()
  if not self.overview_enabled then
    if self.purrview_overview then
      overview.notify_purrview(self)
    end
    return
  end
  if not (
        self.left_overview_buf
        and self.right_overview_buf
        and self.left_overview_win
        and self.right_overview_win
        and vim.api.nvim_buf_is_valid(self.left_overview_buf)
        and vim.api.nvim_buf_is_valid(self.right_overview_buf)
        and vim.api.nvim_win_is_valid(self.left_overview_win)
        and vim.api.nvim_win_is_valid(self.right_overview_win)
      ) then
    return
  end

  local left_height = math.max(1, nvim.get_window_height(self.left_win))
  local right_height = math.max(1, nvim.get_window_height(self.right_win))
  local left_cursor = vim.api.nvim_win_is_valid(self.left_win) and vim.api.nvim_win_get_cursor(self.left_win)[1] or 1
  local right_cursor = vim.api.nvim_win_is_valid(self.right_win) and vim.api.nvim_win_get_cursor(self.right_win)[1] or 1
  local left_topline = vim.api.nvim_win_is_valid(self.left_win) and nvim.get_win_view_topline(self.left_win) or 1
  local right_topline = vim.api.nvim_win_is_valid(self.right_win) and nvim.get_win_view_topline(self.right_win) or 1

  set_buffer_options(self.left_overview_buf, { modifiable = true })
  set_buffer_options(self.right_overview_buf, { modifiable = true })
  local use_kitty_mm = self.connector_renderer == "kitty"
  local left_ok = use_kitty_mm and overview.render_side_kitty(
    self,
    "overview_left",
    self.left_overview_buf,
    self.overview_ns,
    self:overview_marks("left"),
    #((self.view or {}).left or {}),
    left_height,
    left_topline,
    left_cursor,
    self.config
  )
  if not left_ok then
    overview.render_side_with_marks(
      self.left_overview_buf,
      self.overview_ns,
      self:overview_marks("left"),
      #((self.view or {}).left or {}),
      left_height,
      left_cursor,
      self.current_chunk,
      self.config
    )
  end
  local right_ok = use_kitty_mm and overview.render_side_kitty(
    self,
    "overview_right",
    self.right_overview_buf,
    self.overview_ns,
    self:overview_marks("right"),
    #((self.view or {}).right or {}),
    right_height,
    right_topline,
    right_cursor,
    self.config
  )
  if not right_ok then
    overview.render_side_with_marks(
      self.right_overview_buf,
      self.overview_ns,
      self:overview_marks("right"),
      #((self.view or {}).right or {}),
      right_height,
      right_cursor,
      self.current_chunk,
      self.config
    )
  end
  set_buffer_options(self.left_overview_buf, { modifiable = false })
  set_buffer_options(self.right_overview_buf, { modifiable = false })
end

function Session:get_scroll_padding()
  local height = 1
  local wins = { self.left_win, self.right_win, self.connector_win }
  for _, win in ipairs(wins) do
    if win and vim.api.nvim_win_is_valid(win) then
      height = math.max(height, nvim.get_window_height(win))
    end
  end
  return math.max(0, height - 1)
end

function Session:setup_autocmds()
  local augroup = vim.api.nvim_create_augroup("DiffBanditSession" .. self.id, { clear = true })
  self.autocmd_group = augroup
  self.syncing_scroll = false  -- Flag to prevent infinite sync loops
  self.rendering_viewport = false

  vim.api.nvim_create_autocmd("TabClosed", {
    group = augroup,
    callback = function(event)
      if tonumber(event.file) == self.tabnr then
        self:dispose()
      end
    end,
  })

  if self:follows_quickfix() then
    quickfix.watch(self, augroup, {
      panes = function()
        return self:pane_buffers()
      end,
      follow = function(entry, items, idx, context)
        self:follow_quickfix_entry(entry, items, idx, context)
      end,
    })
  end

  -- Diagnostics arriving (or clearing) after the initial render toggle the
  -- editable pane's sign column: the band-colored sign fills must be
  -- (re)painted, and the viewport dedupe key would otherwise skip the
  -- repaint since nothing else changed. Checked by buffer in the callback
  -- because replace_sources swaps the right buffer.
  vim.api.nvim_create_autocmd("DiagnosticChanged", {
    group = augroup,
    callback = function(event)
      if self.disposed or (event.buf ~= self.right_buf and event.buf ~= self.left_buf) then
        return
      end
      -- Band rows mirror diagnostic glyphs in the sign column, so any
      -- diagnostic change (arrival, clearing, moving lines, severity)
      -- needs a repaint; the request is debounced, and the dedupe key must
      -- not swallow it since the viewport itself is unchanged.
      self.last_viewport_render_key = nil
      pcall(Session.request_viewport_rerender, self)
    end,
  })

  -- Dispose the session when any of its buffers is wiped; the right buffer
  -- survives wipes triggered by replace_sources.
  for _, field in ipairs({
    "left_buf",
    "left_num_buf",
    "right_num_buf",
    "left_overview_buf",
    "right_overview_buf",
    "left_header_buf",
    "center_header_buf",
    "right_header_buf",
  }) do
    local buf = self[field]
    if buf then
      vim.api.nvim_create_autocmd("BufWipeout", {
        group = augroup,
        buffer = buf,
        callback = function()
          self:dispose()
        end,
      })
    end
  end

  vim.api.nvim_create_autocmd("BufWipeout", {
    group = augroup,
    buffer = self.right_buf,
    callback = function()
      if self.replacing_sources then
        return
      end
      self:dispose()
    end,
  })

  local function is_helper_win(win)
    return win == self.left_num_win
      or win == self.left_overview_win
      or win == self.connector_win
      or win == self.right_num_win
      or win == self.right_overview_win
      or win == self.left_header_win
      or win == self.center_header_win
      or win == self.right_header_win
  end

  vim.api.nvim_create_autocmd("WinEnter", {
    group = augroup,
    callback = function()
      if self.disposed then
        return
      end
      local win = vim.api.nvim_get_current_win()
      if win == self.left_win then
        if self.left and self.left.editable then
          document.ensure_language_features(self.left_buf, self.left.filetype)
        end
        self.last_source_win = self.left_win
        self.last_source_side = "left"
      elseif win == self.right_win then
        if self.right and self.right.editable then
          document.ensure_language_features(self.right_buf, self.right.filetype)
        end
        self.last_source_win = self.right_win
        self.last_source_side = "right"
      elseif is_helper_win(win) then
        local prev_win = vim.fn.win_getid(vim.fn.winnr("#"))
        vim.schedule(function()
          if self.disposed or vim.api.nvim_get_current_win() ~= win then
            return
          end
          local fallback = self.last_source_side == "left" and self.right_win or self.left_win
          if not (fallback and vim.api.nvim_win_is_valid(fallback)) then
            fallback = self.right_win
          end
          local target = layout.redirect_helper_target(win, prev_win, is_helper_win, fallback)
          if target and vim.api.nvim_win_is_valid(target) then
            pcall(vim.api.nvim_set_current_win, target)
          end
        end)
      end
    end,
  })

  -- A winbar set on a source pane after open (breadcrumb plugins attach
  -- lazily) moves its text a row down; give the gutters the same bar row.
  winbar.watch(self, function()
    return session_layout.winbar_spec(self)
  end, function()
    self:sync_gutter_viewports()
    self:render()
  end)

  local function on_height_change()
    if self.disposed or self.rendering_viewport then
      return
    end
    self:refresh_row_maps()
  end
  -- A foreign split (a file tree, quickfix, …) opening or closing in this
  -- tabpage, or the editor resizing, hands columns to whichever DiffBandit
  -- window is adjacent; re-run the width layout so the panel and gutters
  -- return to their sizes and the source panes split what is left. Resizes
  -- of DiffBandit's own windows (a dragged separator) keep the key and stay.
  local function on_resize()
    if self.disposed then
      return
    end
    on_height_change()
    ui.schedule_once(self, "foreign_layout_scheduled", function()
      if self.disposed or vim.api.nvim_get_current_tabpage() ~= self.tabpage then
        return
      end
      if layout.foreign_layout_key(self.tabpage, self:owned_windows()) ~= self.foreign_layout_key then
        self:resize_layout()
      end
    end, 0)
  end
  vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, { group = augroup, callback = on_resize })
  vim.api.nvim_create_autocmd("TabEnter", {
    group = augroup,
    callback = function()
      if self.disposed or vim.api.nvim_get_current_tabpage() ~= self.tabpage then
        return
      end
      if self.image_diff and self.image_diff.active then
        vim.schedule(function()
          if not self.disposed and self.image_diff and self.image_diff.active then
            self.image_diff:render()
          end
        end)
      end
    end,
  })
  vim.api.nvim_create_autocmd("OptionSet", {
    group = augroup,
    pattern = rowmap.HEIGHT_OPTIONS,
    callback = on_height_change,
  })

  local function is_static_win(win)
    return win == self.left_header_win
      or win == self.center_header_win
      or win == self.right_header_win
      or win == self.left_overview_win
      or win == self.right_overview_win
  end

  layout.keep_helpers_unbound(augroup, function(win)
    return is_static_win(win)
      or win == self.left_num_win
      or win == self.connector_win
      or win == self.right_num_win
  end)

  vim.api.nvim_create_autocmd("WinScrolled", {
    group = augroup,
    callback = function(event)
      if self.syncing_scroll or self.rendering_viewport or self.disposed then
        return
      end
      -- Headers and overviews never scroll with the panes; any other window
      -- in the event (not only <amatch>, its first) moves the view.
      for _, win in ipairs(nvim.scrolled_wins(event)) do
        if not is_static_win(win) then
          self:follow_scroll_lock()
          self:sync_gutter_viewports()
          self:request_viewport_rerender()
          return
        end
      end
    end,
  })

  -- Custom gutter synchronization: numbers follow their owner buffers.
  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
    group = augroup,
    buffer = self.left_buf,
    callback = function()
      if self.syncing_scroll then
        return
      end
      self.last_source_win = self.left_win
      self.last_source_side = "left"
      self:sync_from_left()
      self:request_overview_render()
    end,
  })

  -- Custom gutter synchronization: numbers follow their owner buffers.
  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
    group = augroup,
    buffer = self.right_buf,
    callback = function()
      if self.syncing_scroll then
        return
      end
      self.last_source_win = self.right_win
      self.last_source_side = "right"
      self:sync_from_right()
      self:request_overview_render()
    end,
  })

  -- LSP configs commonly install buffer-local diagnostic maps ([d/]d) from
  -- LspAttach handlers; those fire after this session claimed a real file
  -- buffer and would shadow the document-navigation maps. Re-assert ours
  -- after the handlers have run. BufEnter covers git file-queue swaps where
  -- gitsigns (and similar) bind ]c from a scheduled attach, not LspAttach.
  local function reassert_source_maps(args)
    if self.disposed then
      return
    end
    if args.buf == self.left_buf or args.buf == self.right_buf then
      keymaps.reassert_later(self, { args.buf })
    end
  end
  vim.api.nvim_create_autocmd("LspAttach", {
    group = augroup,
    callback = reassert_source_maps,
  })
  vim.api.nvim_create_autocmd("BufEnter", {
    group = augroup,
    callback = reassert_source_maps,
  })
  vim.api.nvim_create_autocmd("WinEnter", {
    group = augroup,
    callback = function()
      if self.disposed or self.replacing_sources or self.materializing_editable then
        return
      end
      local win = vim.api.nvim_get_current_win()
      if (win == self.left_win and self.left and self.left.editable and self.left.editable.deferred)
          or (win == self.right_win and self.right and self.right.editable and self.right.editable.deferred) then
        self:materialize_editable_buffers()
      end
    end,
  })

  for _, side in ipairs({ "left", "right" }) do
    local source = self[side]
    local bufnr = self[side .. "_buf"]
    if source and source.editable then
      vim.api.nvim_create_autocmd("BufEnter", {
        group = augroup,
        buffer = bufnr,
        callback = function()
          if not self.disposed then
            document.ensure_language_features(bufnr, source.filetype)
          end
        end,
      })
      vim.api.nvim_create_autocmd("TextChanged", {
        group = augroup,
        buffer = bufnr,
        callback = function()
          if self.disposed then
            return
          end
          -- Undo/redo of a hunk action brings its 'endofline' change along.
          document.sync_eol_state(self[side] and self[side].editable, bufnr)

          -- Undo records the post-undo changedtick; only suppress TextChanged
          -- when the tick still matches (if TextChanged never fires, a later
          -- real edit has a new tick and must not be swallowed).
          local ticks = self.suppress_editable_textchanged_ticks or {}
          local suppress_tick = ticks[side]
          if suppress_tick ~= nil then
            ticks[side] = nil
            if vim.api.nvim_buf_get_changedtick(bufnr) == suppress_tick then
              return
            end
          end
          self:request_editable_side_refresh(side)
        end,
      })
      vim.api.nvim_create_autocmd("TextChangedI", {
        group = augroup,
        buffer = bufnr,
        callback = function()
          if not self.disposed then
            document.refresh_source_from_editable(source)
          end
        end,
      })
      vim.api.nvim_create_autocmd("InsertLeave", {
        group = augroup,
        buffer = bufnr,
        callback = function()
          if not self.disposed then
            self:request_editable_side_refresh(side)
          end
        end,
      })
      vim.api.nvim_create_autocmd("BufWritePost", {
        group = augroup,
        buffer = bufnr,
        callback = function()
          if self.disposed then
            return
          end

          document.update_disk_snapshot(self[side] and self[side].editable)
          -- A side showing the file on disk (:DiffBanditOrig) is stale now.
          self.reload_disk_sources = true
          self:request_editable_side_refresh(side)
        end,
      })
      -- :e, :checktime and autoread re-read the file: the buffer matches disk
      -- again, so hunk actions may land on it. The read also resets
      -- 'endofline' from the file, so earlier hunk-action records are void.
      vim.api.nvim_create_autocmd("BufReadPost", {
        group = augroup,
        buffer = bufnr,
        callback = function()
          local editable = self[side] and self[side].editable
          if self.disposed or not editable then
            return
          end
          document.update_disk_snapshot(editable)
          editable.eol_changes = nil
          actions.note_buffer_reload(self, bufnr)
          self.reload_disk_sources = true
          self:refresh_editable_side(side)
        end,
      })
    end
  end
end

function Session:setup_keymaps()
  local opts = { nowait = true, noremap = true, silent = true }
  -- section/desc label the mapping for the help window (util/keyhelp).
  local function map(buf, lhs, rhs, section, desc)
    self:set_buffer_keymap("n", buf, lhs, rhs, keyhelp.opts(buf, section, desc, opts))
  end
  local function action_map(buf, lhs, command, fallback, desc)
    if vim.fn.exists(":" .. command) == 2 then
      map(buf, lhs, "<Cmd>" .. command .. "<CR>", "Staging and actions", desc)
    else
      map(buf, lhs, fallback, "Staging and actions", desc)
    end
  end
  -- Visual-mode action on the selected lines; leaves visual mode first.
  local function visual_map(buf, lhs, fn, desc)
    self:set_buffer_keymap("x", buf, lhs, function()
      local first, last = vim.fn.line("v"), vim.fn.line(".")
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
      fn(math.min(first, last), math.max(first, last))
    end, keyhelp.opts(buf, "Staging and actions", desc, opts))
  end
  local navigation = self.config.navigation or {}
  local document_keys = navigation.document_keys or {}
  local hunk_keys = navigation.hunk_keys or {}
  local git_keys = config_mod.section(self.config, "git", "file_keys")
  local log_keys = config_mod.section(self.config, "git", "log_keys")
  local log_walk = self.file_queue and self.file_queue.log_walk
  local panel_keys = config_mod.section(self.config, "git", "panel", "keys")
  local action_keys = ((self.config.actions or {}).keys or {})
  local fold_cfg = diff_fold.config(self.config)
  local is_git = self.file_queue and self.file_queue.kind == "git"
  local show_staging = config_mod.staging_enabled(self.config)
  local can_apply_left, can_apply_right = true, true
  if is_git and not show_staging then
    -- Keep discard available for worktree changes.
    can_apply_left = (self.file_queue.opts or {}).mode ~= "staged"
    can_apply_right = false
  end

  local function buffer_maps(buf)
    if navigation.help_key then
      map(buf, navigation.help_key, function()
        self:show_key_help()
      end, "General", "Show this key help")
    end
    if navigation.close_key then
      map(buf, navigation.close_key, function()
        self:close()
      end, "General", "Close this view")
    end
    if hunk_keys.next then
      map(buf, hunk_keys.next, function()
        self.aligned_move = nil
        self:goto_next_chunk()
      end, "Hunks", "Next hunk")
    end
    if hunk_keys.prev then
      map(buf, hunk_keys.prev, function()
        self.aligned_move = nil
        self:goto_prev_chunk()
      end, "Hunks", "Previous hunk")
    end
    if document_keys.top then
      map(buf, document_keys.top, function()
        self:goto_document_edge("top")
      end, "Navigation", "Align both panes to the top")
    end
    if document_keys.bottom then
      map(buf, document_keys.bottom, function()
        self:goto_document_edge("bottom")
      end, "Navigation", "Align both panes to the bottom")
    end
    if navigation.open_file_key then
      local open_key = navigation.open_file_key
      map(buf, open_key, function()
        -- The pane may be the file's own buffer, shown in other tabs too:
        -- there the key keeps its usual meaning.
        if vim.api.nvim_get_current_tabpage() ~= self.tabpage then
          vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(open_key, true, false, true), "n", false)
          return
        end
        self:open_file()
      end, "Files", "Open the file in a new tab at the cursor line")
    end
    if navigation.snap_key then
      map(buf, navigation.snap_key, function()
        self:snap_to_cursor()
      end, "Navigation", "Line up the other pane with the cursor line")
    end
    if fold_cfg.toggle_key then
      map(buf, fold_cfg.toggle_key, function()
        self:toggle_fold_unchanged()
      end, "View", "Toggle folding unchanged lines")
    end
    local mb_cfg = (((self.config or {}).diff or {}).moved_blocks) or {}
    if mb_cfg.jump_key ~= false then
      map(buf, mb_cfg.jump_key or "gm", function()
        self:jump_moved_peer()
      end, "Navigation", "Jump to moved block origin / destination")
    end
    if mb_cfg.align_key ~= false then
      map(buf, mb_cfg.align_key or "gM", function()
        self:toggle_align_moved()
      end, "Navigation", "Temporarily align moved block side-by-side")
    end
    if mb_cfg.toggle_key ~= false then
      map(buf, mb_cfg.toggle_key or "gzm", function()
        self:toggle_moved_blocks()
      end, "View", "Toggle moved-block detection")
    end
    local sc = structured.config(self.config)
    local has_img = self.image_diff and (self.image_diff.active or self.image_diff.left_img or self.image_diff.right_img)
    if self.structured_available and not has_img then
      if sc.toggle_key and sc.toggle_key ~= false then
        map(buf, sc.toggle_key, function()
          self:toggle_structured_view()
        end, "View", self.structured_active and "Switch to raw editable diff" or "Switch to Smart structured view")
      end
      map(buf, "gzs", function()
        self:toggle_structured_view()
      end, "View", self.structured_active and "Switch to raw editable diff" or "Switch to Smart structured view")
    end
    if self.file_queue and git_keys.next then
      map(buf, git_keys.next, function()
        self:goto_next_file()
      end, "Files", "Next file")
    end
    if self.file_queue and git_keys.prev then
      map(buf, git_keys.prev, function()
        self:goto_prev_file()
      end, "Files", "Previous file")
    end
    if log_walk and log_keys.next then
      map(buf, log_keys.next, function()
        require("diffbandit").git_log_step(self, 1)
      end, "Commits", "Next commit in the log (older)")
    end
    if log_walk and log_keys.prev then
      map(buf, log_keys.prev, function()
        require("diffbandit").git_log_step(self, -1)
      end, "Commits", "Previous commit in the log (newer)")
    end
    if log_walk and log_walk.browser and log_keys.toggle_dock then
      map(buf, log_keys.toggle_dock, function()
        self:toggle_log_dock()
      end, "Commits", "Show or hide the Git log")
    end
    if show_staging and action_keys.toggle_stage then
      action_map(buf, action_keys.toggle_stage, "DiffBanditToggleStageHunk", function()
        self:toggle_stage_hunk()
      end, "Stage or unstage the active hunk")
    end
    if can_apply_left and action_keys.apply_left then
      action_map(buf, action_keys.apply_left, "DiffBanditApplyLeftHunk", function()
        self:apply_left_hunk()
      end, "Copy the left side of the hunk to the right")
    end
    if can_apply_right and action_keys.apply_right then
      action_map(buf, action_keys.apply_right, "DiffBanditApplyRightHunk", function()
        self:apply_right_hunk()
      end, "Copy the right side of the hunk to the left")
    end
    -- Editable diffs only: the same keys on a visual selection apply every
    -- hunk it touches.
    local source_pane = buf == self.left_buf or buf == self.right_buf
    if source_pane and not is_git and action_keys.apply_left and self.right and self.right.editable then
      visual_map(buf, action_keys.apply_left, function(first, last)
        self:apply_left_range(first, last)
      end, "Copy the left side of every selected hunk to the right")
    end
    if source_pane and not is_git and action_keys.apply_right and self.left and self.left.editable then
      visual_map(buf, action_keys.apply_right, function(first, last)
        self:apply_right_range(first, last)
      end, "Copy the right side of every selected hunk to the left")
    end
    -- Editable diffs only (jj split / squash -i): keep the active hunk's
    -- change and take the other side for every other hunk.
    if action_keys.apply_left_others and not is_git and self.right and self.right.editable then
      action_map(buf, action_keys.apply_left_others, "DiffBanditApplyLeftOthers", function()
        self:apply_left_others()
      end, "Copy the left side to every other hunk (keep only this one on the right)")
    end
    if action_keys.apply_right_others and not is_git and self.left and self.left.editable then
      action_map(buf, action_keys.apply_right_others, "DiffBanditApplyRightOthers", function()
        self:apply_right_others()
      end, "Copy the right side to every other hunk (keep only this one on the left)")
    end
    if action_keys.undo then
      if (buf == self.right_buf and self.right and self.right.editable)
          or (buf == self.left_buf and self.left and self.left.editable) then
        map(buf, action_keys.undo, function()
          self:undo_edit_or_action()
        end, "Staging and actions", "Undo the last edit or hunk action")
      else
        action_map(buf, action_keys.undo, "DiffBanditUndo", function()
          self:undo_action()
        end, "Undo the last hunk action")
      end
    end
  end

  buffer_maps(self.left_buf)
  buffer_maps(self.left_num_buf)
  buffer_maps(self.connector_buf)
  buffer_maps(self.right_num_buf)
  buffer_maps(self.right_buf)
  if self.file_queue and panel_keys.focus_panel then
    for _, buf in ipairs({ self.left_buf, self.right_buf }) do
      map(buf, panel_keys.focus_panel, function()
        self:focus_commit_panel_for_current_file()
      end, "Panel", "Open or focus the commit panel")
    end
  end
  if log_walk and log_walk.browser and log_keys.focus_dock then
    for _, buf in ipairs({ self.left_buf, self.right_buf }) do
      map(buf, log_keys.focus_dock, function()
        self:focus_log_dock()
      end, "Commits", "Focus the Git log (opening it if hidden)")
    end
  end
  if has_panel_queue(self.file_queue) and panel_keys.toggle_panel then
    for _, buf in ipairs({ self.left_buf, self.right_buf }) do
      map(buf, panel_keys.toggle_panel, function()
        self:toggle_commit_panel()
      end, "Panel", "Show or hide the file panel")
    end
    self:map_panel_toggle()
  end
  map(self.left_buf, "<C-w>l", function()
    if vim.api.nvim_get_current_win() ~= self.left_win then
      vim.cmd("wincmd l")
      return
    end
    if self.right_win and vim.api.nvim_win_is_valid(self.right_win) then
      vim.api.nvim_set_current_win(self.right_win)
    end
  end, "Navigation", "Go to the right pane")
  map(self.right_buf, "<C-w>h", function()
    if vim.api.nvim_get_current_win() ~= self.right_win then
      vim.cmd("wincmd h")
      return
    end
    if self.left_win and vim.api.nvim_win_is_valid(self.left_win) then
      vim.api.nvim_set_current_win(self.left_win)
    end
  end, "Navigation", "Go to the left pane")
  -- Synchronously mirror native fold commands across both panes when
  -- unchanged-line folding is active. Outside this tab or when folding is
  -- off, pass the key through untouched (same idiom as open_file_key).
  local fold_keys = {
    { "za", "Toggle the unchanged-line fold under the cursor (both panes)" },
    { "zo", "Open the unchanged-line fold under the cursor (both panes)" },
    { "zc", "Close the unchanged-line fold under the cursor (both panes)" },
    { "zO", "Open all folds under the cursor (both panes)" },
    { "zC", "Close all folds under the cursor (both panes)" },
    { "zR", "Open all unchanged-line folds (both panes)" },
    { "zM", "Close all unchanged-line folds (both panes)" },
  }
  for _, buf in ipairs({ self.left_buf, self.right_buf }) do
    for _, spec in ipairs(fold_keys) do
      local key, desc = spec[1], spec[2]
      self:set_buffer_keymap("n", buf, key, function()
        local count = vim.v.count > 0 and tostring(vim.v.count) or ""
        if vim.api.nvim_get_current_tabpage() ~= self.tabpage or not self.fold_unchanged then
          vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(count .. key, true, false, true), "n", false)
          return
        end
        pcall(vim.cmd, "normal! " .. count .. key)
        self:sync_folds_from(vim.api.nvim_get_current_win())
      end, keyhelp.opts(buf, "Folding", desc, opts))
    end
  end
  if self.pr_review and type(self.pr_review.bind_diff_keys) == "function" then
    self.pr_review:bind_diff_keys(self)
  elseif self.local_review and type(self.local_review.bind_diff_keys) == "function" then
    self.local_review:bind_diff_keys(self)
  end
  if self.image_diff then
    self.image_diff:bind_keymaps({ self.left_buf, self.right_buf }, function(mode, buf, lhs, rhs, map_opts)
      self:set_buffer_keymap(mode, buf, lhs, rhs, map_opts)
    end)
    if self.panel and self.panel.nav_buf then
      self.image_diff:sync_panel_keymaps(self.panel.nav_buf)
    end
  end
  if self.panel and self.panel.nav_buf and vim.api.nvim_buf_is_valid(self.panel.nav_buf) then
    local nav = self.panel.nav_buf
    local mb_cfg = (((self.config or {}).diff or {}).moved_blocks) or {}
    if mb_cfg.jump_key ~= false then
      pcall(vim.keymap.set, "n", mb_cfg.jump_key or "gm", function()
        self:jump_moved_peer()
      end, keyhelp.opts(nav, "Navigation", "Jump to moved block origin / destination", opts))
    end
    if mb_cfg.align_key ~= false then
      pcall(vim.keymap.set, "n", mb_cfg.align_key or "gM", function()
        self:toggle_align_moved()
      end, keyhelp.opts(nav, "Navigation", "Temporarily align moved block side-by-side", opts))
    end
    if mb_cfg.toggle_key ~= false then
      pcall(vim.keymap.set, "n", mb_cfg.toggle_key or "gzm", function()
        self:toggle_moved_blocks()
      end, keyhelp.opts(nav, "View", "Toggle moved-block detection", opts))
    end
    local sc = structured.config(self.config)
    local has_img = self.image_diff and (self.image_diff.active or self.image_diff.left_img or self.image_diff.right_img)
    if sc.toggle_key and sc.toggle_key ~= false and not has_img then
      if self.structured_available then
        pcall(vim.keymap.set, "n", sc.toggle_key, function()
          self:toggle_structured_view()
        end, keyhelp.opts(nav, "View", self.structured_active and "Switch to raw editable diff" or "Switch to Smart structured view", opts))
      else
        pcall(vim.keymap.del, "n", sc.toggle_key, { buffer = nav })
      end
    end
  end
  keymaps.reassert_later(self, { self.left_buf, self.right_buf })
end

-- Header legend for the help window: what the compact status fields mean.
function Session:key_help_notes()
  if not self.status_enabled then
    return nil
  end
  local rows = {}
  if self.file_queue and self.file_queue.kind == "git" then
    rows[#rows + 1] = { keys = "all/unstg/stg", desc = "Which changes this review shows" }
    rows[#rows + 1] = { keys = "2/6", desc = "File 2 of 6 in the review" }
    rows[#rows + 1] = { keys = "h3/5", desc = "Hunk 3 of 5 (h-/5: cursor is between hunks)" }
    rows[#rows + 1] = { keys = "M A D R ??", desc = "Git status of this file (?? untracked)" }
    if config_mod.staging_enabled(self.config) then
      rows[#rows + 1] = { keys = "1/5", desc = "Hunks of this file that are staged" }
    end
  elseif self.file_queue and self.file_queue.kind == "custom" then
    rows[#rows + 1] = { keys = "2/6", desc = "File 2 of 6 in the queue" }
    rows[#rows + 1] = { keys = "h3/5", desc = "Hunk 3 of 5 (h-/5: cursor is between hunks)" }
  else
    rows[#rows + 1] = { keys = "h3/5", desc = "Hunk 3 of 5 (h-/5: cursor is between hunks)" }
  end
  return { { title = "Header", rows = rows } }
end

function Session:show_key_help()
  keyhelp.open(vim.api.nvim_get_current_buf(), {
    title = "Diff",
    notes = self:key_help_notes(),
    help_key = (self.config.navigation or {}).help_key,
    close_key = config_mod.close_key(self.config) or false,
  })
end

function Session:set_buffer_keymap(mode, buf, lhs, rhs, opts)
  keymaps.set(self, mode, buf, lhs, rhs, opts)
end

function Session:clear_keymaps()
  keymaps.clear(self)
end

local function sync_source_to_gutter(self, source_win, number_win)
  if self.disposed or not vim.api.nvim_win_is_valid(source_win) then
    return
  end

  local cursor = vim.api.nvim_win_get_cursor(source_win)
  local source_line = cursor[1]

  local left_row, right_row = self:gutter_toplines()
  local left_map, right_map = self:row_maps({ stale_ok = true })
  local map = source_win == self.left_win and left_map or right_map
  self.syncing_scroll = true
  if number_win and vim.api.nvim_win_is_valid(number_win) then
    pcall(vim.api.nvim_win_set_cursor, number_win, { map:first_row(source_line), 0 })
    set_win_view_topline(number_win, source_win == self.left_win and left_row or right_row)
  end
  if self.connector_win and vim.api.nvim_win_is_valid(self.connector_win) then
    set_win_view_topline(self.connector_win, left_row)
  end
  self.syncing_scroll = false
end

function Session:sync_gutter_viewports()
  local left_row, right_row = self:gutter_toplines()
  self.syncing_scroll = true
  set_win_view_topline(self.left_num_win, left_row)
  set_win_view_topline(self.right_num_win, right_row)
  set_win_view_topline(self.connector_win, left_row)
  self.syncing_scroll = false
end

function Session:sync_from_left()
  sync_source_to_gutter(self, self.left_win, self.left_num_win)
end

function Session:sync_from_right()
  sync_source_to_gutter(self, self.right_win, self.right_num_win)
end

function Session:request_viewport_rerender()
  if self.disposed or self.rendering_viewport then
    return
  end
  local delay = tonumber(config_mod.section(self.config, "ui").scroll_debounce_ms) or 16
  ui.schedule_once(self, "viewport_rerender_scheduled", function()
    self:rerender_for_viewport()
    if self.connector_renderer == "kitty" then
      self:request_overview_render()
    end
  end, delay)
end

-- Debounced overview paint for CursorMoved (full render still paints immediately).
function Session:request_overview_render()
  if self.disposed or (not self.overview_enabled and not self.purrview_overview) then
    return
  end
  local overview_cfg = config_mod.section(self.config, "ui", "overview")
  local delay = tonumber(overview_cfg.debounce_ms)
  if delay == nil then
    delay = 32
  end
  ui.schedule_once(self, "overview_rerender_scheduled", function()
    self:render_overviews()
  end, delay)
end

-- Immediate re-diff after an editable side's text changed (also used after
-- undo). request_editable_side_refresh() is the debounced form for typing.
-- view_before: a keep_view snapshot, to follow the lines that were on screen.
function Session:refresh_editable_side(side, view_before)
  local source = self[side]
  if self.disposed or not (source and source.editable) then
    return
  end
  if self.live_rereading then
    self.live_rereading.side = side
    return
  end

  -- Cancel any armed debounce so the deferred callback does not re-diff again.
  ui.cancel_schedule_once(self, "editable_" .. side .. "_refresh_scheduled")
  document.sync_eol_state(source.editable, self[side .. "_buf"])
  document.refresh_source_from_editable(source)
  local sources = { left = self.left, right = self.right }
  if self.reload_disk_sources then
    self.reload_disk_sources = nil
    for _, other in ipairs({ "left", "right" }) do
      local current = sources[other]
      if current.reload and not current.editable then
        sources[other] = current.reload() or current
      end
    end
  end
  self:replace_sources(sources, {
    preserve_view = true,
    view_before = view_before,
    chunk_position = "preserve",
    preferred_chunk = self.current_chunk,
    chunk_from_cursor = true,
  })
end

function Session:refresh_editable_right()
  return self:refresh_editable_side("right")
end

function Session:request_editable_side_refresh(side)
  local source = self[side]
  if self.disposed or not (source and source.editable) then
    return
  end

  local ui_cfg = config_mod.section(self.config, "ui")
  local delay = tonumber(ui_cfg.edit_refresh_debounce_ms) or 150
  -- Restart the timer on each keystroke so a sustained edit burst only
  -- re-diffs after idle (schedule_once would fire mid-stream).
  ui.reschedule_once(self, "editable_" .. side .. "_refresh_scheduled", function()
    self:refresh_editable_side(side)
  end, delay)
end

function Session:request_editable_right_refresh()
  return self:request_editable_side_refresh("right")
end

-- Validated topline of a source pane (line("w0") settles a pending scroll).
local function pane_topline(win)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return nil
  end
  local ok, top = pcall(vim.api.nvim_win_call, win, function()
    return vim.fn.line("w0")
  end)
  return ok and top or nil
end

-- Validated leftcol of a source pane (winsaveview settles the cursor first).
local function pane_leftcol(win)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return nil
  end
  local ok, view = pcall(vim.api.nvim_win_call, win, vim.fn.winsaveview)
  return ok and view and view.leftcol or nil
end

--- Remember where the source panes sit. DiffBandit's own placements call this
--- so the scroll lock follows only what the user scrolls afterwards.
function Session:note_pane_views()
  self.locked_toplines = {
    left = pane_topline(self.left_win),
    right = pane_topline(self.right_win),
  }
  self.locked_leftcols = {
    left = pane_leftcol(self.left_win),
    right = pane_leftcol(self.right_win),
  }
end

-- Scroll `win` sideways to `leftcol`. Neovim keeps the cursor on screen, so a
-- leftcol past the end of the cursor's line snaps back (native 'scrollopt'
-- "hor" does the same). Like zl/zh, the cursor moves instead: into the new
-- columns, and onto the nearest visible line long enough to reach them. With
-- no such line in view the pane goes as far as its cursor line allows.
local function scroll_pane_sideways(win, leftcol)
  if vim.wo[win].wrap then
    return
  end
  pcall(vim.api.nvim_win_call, win, function()
    local view = vim.fn.winsaveview()
    if view.leftcol == leftcol then
      return
    end
    local info = vim.fn.getwininfo(win)[1]
    local width = math.max(1, vim.api.nvim_win_get_width(win) - (info and info.textoff or 0))
    local so = vim.wo[win].sidescrolloff
    if so < 0 then
      so = vim.go.sidescrolloff
    end
    so = math.min(so, math.floor((width - 1) / 2))
    -- Screen columns the cursor may sit in (1-based virtual columns).
    local lo = leftcol > 0 and leftcol + 1 + so or 1
    local hi = leftcol + width - so
    local function reaches(lnum)
      return vim.fn.virtcol({ lnum, "$" }) - 1 >= lo
    end
    local lnum = view.lnum
    if not reaches(lnum) then
      local top, bot = vim.fn.line("w0"), vim.fn.line("w$")
      for dist = 1, math.max(lnum - top, bot - lnum) do
        if lnum - dist >= top and reaches(lnum - dist) then
          lnum = lnum - dist
          break
        end
        if lnum + dist <= bot and reaches(lnum + dist) then
          lnum = lnum + dist
          break
        end
      end
    end
    local vcol = vim.fn.virtcol({ lnum, view.col + 1 })
    if lnum ~= view.lnum then
      vcol = view.curswant + 1
    end
    vcol = math.max(lo, math.min(hi, vcol))
    local col = math.max(1, vim.fn.virtcol2col(0, lnum, vcol))
    vim.fn.winrestview({ lnum = lnum, col = col - 1, curswant = vcol - 1, leftcol = leftcol, topline = view.topline })
  end)
end

-- Scroll `win` by `delta` lines the way <C-e>/<C-y> would, so its cursor and
-- 'scrolloff' behave as in a native scroll. 'smoothscroll' counts screen rows;
-- the lock moves whole lines.
local function scroll_pane(win, delta)
  pcall(vim.api.nvim_win_call, win, function()
    local smooth = vim.wo[win].smoothscroll
    if smooth then
      vim.cmd("noautocmd setlocal nosmoothscroll")
    end
    local key = delta > 0 and "\5" or "\25"
    pcall(vim.cmd, "normal! " .. math.abs(delta) .. key)
    if smooth then
      vim.cmd("noautocmd setlocal smoothscroll")
    end
  end)
end

-- Counterpart of a topline row, through the current view. Rows past the
-- document (scroll padding) continue one for one from its last row.
local function lock_counterpart(self, side, row)
  local view = self.view
  if not (view and view.line_meta) then
    return row
  end
  local cache = self.scroll_lock_maps
  if not cache or cache.view ~= view then
    cache = { view = view }
    self.scroll_lock_maps = cache
  end
  local rows = cache[side]
  if not rows then
    rows = view_builder.counterpart_rows(view.line_meta, side)
    cache[side] = rows
  end
  local last = #(view[side] or {})
  if last == 0 then
    return row
  end
  if row > last then
    return (rows[last] or last) + (row - last)
  end
  return rows[row] or row
end

--- Scroll lock (ui.scroll_lock): when the user scrolls one source pane, the
--- other follows through the diff. Across unchanged text both move together;
--- while one pane scrolls through an added or deleted block, the other holds
--- at the block's origin. DiffBandit's placements (navigation, snaps,
--- refreshes) set both panes, and the lock keeps the offset they leave.
--- The horizontal lock runs here too, independent of ui.scroll_lock.
function Session:follow_scroll_lock()
  local before = self.locked_toplines
  local left, right = pane_topline(self.left_win), pane_topline(self.right_win)
  if not (left and right) then
    return
  end
  if config_mod.section(self.config, "ui").scroll_lock ~= false and before and before.left and before.right then
    local left_delta, right_delta = left - before.left, right - before.right
    local left_map, right_map = self:row_maps({ stale_ok = true })
    local follower, delta
    if left_delta ~= 0 and right_delta == 0 then
      follower = self.right_win
      delta = right_map:first_row(lock_counterpart(self, "left", left))
        - right_map:first_row(lock_counterpart(self, "left", before.left))
    elseif right_delta ~= 0 and left_delta == 0 then
      follower = self.left_win
      delta = left_map:first_row(lock_counterpart(self, "right", right))
        - left_map:first_row(lock_counterpart(self, "right", before.right))
    end
    if follower and delta ~= 0 then
      self.syncing_scroll = true
      smooth_scroll.sync_scroll(follower, function()
        scroll_pane(follower, delta)
      end)
      self.syncing_scroll = false
    end
  end
  self:follow_horizontal_scroll_lock()
  self:note_pane_views()
end

--- Horizontal scroll lock (ui.horizontal_scroll_lock): when the user scrolls
--- one source pane sideways (zl, zh, zs, or the cursor running off the edge),
--- the other pane shows the same columns. A pane with 'wrap' never scrolls
--- sideways and is left alone.
function Session:follow_horizontal_scroll_lock()
  if config_mod.section(self.config, "ui").horizontal_scroll_lock == false then
    return
  end
  local before = self.locked_leftcols
  local left, right = pane_leftcol(self.left_win), pane_leftcol(self.right_win)
  if not (left and right and before and before.left and before.right) then
    return
  end
  local follower, leftcol
  if left ~= before.left and right == before.right then
    follower, leftcol = self.right_win, left
  elseif right ~= before.right and left == before.left then
    follower, leftcol = self.left_win, right
  end
  if follower then
    self.syncing_scroll = true
    scroll_pane_sideways(follower, leftcol)
    self.syncing_scroll = false
  end
end

local function apply_viewport_toplines(self, left_topline, right_topline, opts)
  smooth_scroll.sync_scroll_wins({ self.left_win, self.right_win }, function()
    set_win_view_topline(self.left_win, left_topline, opts)
    set_win_view_topline(self.right_win, right_topline, opts)
  end)
  local left_row, right_row = self:gutter_toplines()
  set_win_view_topline(self.left_num_win, left_row, opts)
  set_win_view_topline(self.right_num_win, right_row, opts)
  set_win_view_topline(self.connector_win, left_row, opts)
  self:note_pane_views()
end

function Session:set_viewport_toplines(left_topline, right_topline)
  apply_viewport_toplines(self, left_topline, right_topline)
  self:rerender_for_viewport()
end

function Session:set_viewport_toplines_preserve_cursors(left_topline, right_topline, left_cursor, right_cursor, opts)
  opts = opts or {}
  apply_viewport_toplines(self, left_topline, right_topline)
  local function cursor_pair(cursor)
    if type(cursor) == "table" then
      return { math.max(1, cursor[1] or 1), math.max(0, cursor[2] or 0) }
    end
    if cursor then
      return { math.max(1, cursor), 0 }
    end
    return nil
  end
  local left_pair = cursor_pair(left_cursor)
  local right_pair = cursor_pair(right_cursor)
  local left_map, right_map = self:row_maps({ stale_ok = true })
  if left_pair then
    pcall(vim.api.nvim_win_set_cursor, self.left_win, left_pair)
    pcall(vim.api.nvim_win_set_cursor, self.left_num_win, { left_map:first_row(left_pair[1]), 0 })
  end
  if right_pair then
    pcall(vim.api.nvim_win_set_cursor, self.right_win, right_pair)
    pcall(vim.api.nvim_win_set_cursor, self.right_num_win, { right_map:first_row(right_pair[1]), 0 })
  end
  -- nvim_win_set_cursor honors 'scrolloff', which independently shifts each
  -- pane (add/delete cursors are not the same offset from the navigation
  -- anchors). Re-apply the intended toplines after cursor placement without
  -- resetting the cursor column; a topline inside the margin still moves.
  apply_viewport_toplines(self, left_topline, right_topline, { preserve_cursor = true })
  if opts.defer_render then
    -- The viewport (text, backgrounds, cursors) moves immediately; only the
    -- route overlay repaint rides the scroll debounce, so rapid navigation
    -- coalesces into one render — same contract as wheel scrolling.
    self:request_viewport_rerender()
  else
    self:rerender_for_viewport()
  end
end

local function first_meta_index_with(meta_list, start_idx, end_idx, predicate)
  for idx = start_idx, end_idx do
    local meta = meta_list[idx]
    if meta and predicate(meta) then
      return idx, meta
    end
  end
  return nil, nil
end

-- Shared scanner for chunk anchors (viewport alignment) and cursor rows
-- (cursor placement). The two differ only in how an add chunk picks its right
-- row (origin row vs first real right line) and whether missing origin rows
-- fall back to row 1.
local function chunk_rows(self, chunk, opts)
  local meta_list = self.view and self.view.line_meta or {}
  local start_idx = chunk and chunk.display_start or 1
  local end_idx = chunk and chunk.display_end or start_idx

  local function first_left()
    local _, meta = first_meta_index_with(meta_list, start_idx, end_idx, function(m)
      return m.left_index ~= nil
    end)
    return meta and meta.left_index or nil
  end
  local function first_right()
    local _, meta = first_meta_index_with(meta_list, start_idx, end_idx, function(m)
      return m.right_index ~= nil
    end)
    return meta and meta.right_index or nil
  end

  local left_row
  local right_row
  if chunk and chunk.type == "add" then
    local origin_meta = meta_list[start_idx - 1]
    left_row = origin_meta and origin_meta.left_index or opts.origin_fallback
    if opts.add_right_from_origin then
      right_row = origin_meta and origin_meta.right_index or opts.origin_fallback
    else
      right_row = first_right()
    end
  elseif chunk and chunk.type == "delete" then
    left_row = first_left()
    local origin_meta = meta_list[start_idx - 1]
    right_row = origin_meta and origin_meta.right_index or opts.origin_fallback
  else
    left_row = first_left()
    right_row = first_right()
  end

  return left_row or first_left(), right_row or first_right()
end

function Session:chunk_navigation_anchors(chunk)
  return chunk_rows(self, chunk, { origin_fallback = 1, add_right_from_origin = true })
end

function Session:chunk_cursor_rows(chunk)
  return chunk_rows(self, chunk, { add_right_from_origin = false })
end

function Session:align_chunk_viewports(chunk)
  local navigation = self.config.navigation or {}
  if navigation.align_on_jump == false then
    self:sync_gutter_viewports()
    return
  end

  local focused_win = vim.api.nvim_get_current_win()
  local left_anchor, right_anchor = self:chunk_navigation_anchors(chunk)
  if not left_anchor or not right_anchor then
    self:sync_gutter_viewports()
    return
  end

  local left_map, right_map = self:row_maps({ stale_ok = true })
  local context = nvim.jump_context(navigation, { self.left_win, self.right_win })
  local left_topline = left_map:line_at_row(math.max(1, left_map:first_row(left_anchor) - context))
  local right_topline = right_map:line_at_row(math.max(1, right_map:first_row(right_anchor) - context))
  local left_cursor, right_cursor = self:chunk_cursor_rows(chunk)
  left_cursor = left_cursor or left_topline
  right_cursor = right_cursor or right_topline

  -- Defer the route repaint through the scroll debounce when the target
  -- viewport is already inside the last render's styled window: rapid ]c/[c
  -- keeps the UI responsive and coalesces repaints. Long jumps outside the
  -- window render synchronously so no unstyled rows ever appear.
  local clip = self.last_render_clip
  local left_height = vim.api.nvim_win_is_valid(self.left_win) and nvim.get_window_height(self.left_win) or 1
  local right_height = vim.api.nvim_win_is_valid(self.right_win) and nvim.get_window_height(self.right_win) or 1
  local left_top_row = left_map:first_row(left_topline)
  local right_top_row = right_map:first_row(right_topline)
  local within_styled_window = clip ~= nil
    and left_top_row >= (clip.left_nmin or clip.left_min)
    and (left_top_row + left_height) <= (clip.left_nmax or clip.left_max)
    and right_top_row >= (clip.right_nmin or clip.right_min)
    and (right_top_row + right_height) <= (clip.right_nmax or clip.right_max)

  self:set_viewport_toplines_preserve_cursors(left_topline, right_topline, left_cursor, right_cursor,
    { defer_render = within_styled_window })

  if focused_win == self.left_win or focused_win == self.right_win then
    pcall(vim.api.nvim_set_current_win, focused_win)
  elseif self.last_source_win and vim.api.nvim_win_is_valid(self.last_source_win) then
    pcall(vim.api.nvim_set_current_win, self.last_source_win)
  end
end

-- Scroll the opposite pane so the row facing the cursor line sits at the same
-- screen offset, and put its cursor on that row. Panes scroll independently;
-- this is the manual "re-align on demand" complement to ]c alignment. Snap is
-- a viewport operation, not navigation — it never touches chunk or
-- file-boundary state.
function Session:snap_to_cursor()
  local focused_win = vim.api.nvim_get_current_win()
  local source_win
  if focused_win == self.left_win or focused_win == self.right_win then
    source_win = focused_win
  elseif focused_win == self.left_num_win then
    source_win = self.left_win
  elseif focused_win == self.right_num_win then
    source_win = self.right_win
  elseif self.last_source_win and vim.api.nvim_win_is_valid(self.last_source_win) then
    source_win = self.last_source_win
  end
  if not (source_win and vim.api.nvim_win_is_valid(source_win)) then
    return
  end
  local from_side = source_win == self.left_win and "left" or "right"

  local source_cursor = vim.api.nvim_win_get_cursor(source_win)
  local cursor_row = source_cursor[1]
  local topline = get_win_view_topline(source_win)
  local left_map, right_map = self:row_maps({ stale_ok = true })
  local source_map = from_side == "left" and left_map or right_map
  local target_map = from_side == "left" and right_map or left_map
  local offset = math.max(0, source_map:first_row(cursor_row) - source_map:first_row(topline))

  local target_row = view_builder.counterpart_row(self.view.line_meta, from_side, cursor_row)
  local target_lines = from_side == "left" and #self.view.right or #self.view.left
  target_row = math.min(math.max(1, target_row), math.max(1, target_lines))
  local target_topline = target_map:line_at_row(math.max(1, target_map:first_row(target_row) - offset))

  -- Pass the full {row, col} pair for the focused side so its cursor column
  -- survives the snap untouched.
  if from_side == "left" then
    self:set_viewport_toplines_preserve_cursors(topline, target_topline, source_cursor, target_row)
  else
    self:set_viewport_toplines_preserve_cursors(target_topline, topline, target_row, source_cursor)
  end

  if focused_win ~= vim.api.nvim_get_current_win() then
    pcall(vim.api.nvim_set_current_win, focused_win)
  end
end

-- navigation.open_file_key: the file under the cursor in a tab of its own.
function Session:open_file()
  return open_file.open_at_cursor(self)
end

-- The same from the commit panel: at the active hunk, else the first one.
function Session:open_file_at_hunk()
  return open_file.open_at_hunk(self)
end

function Session:goto_document_edge(edge)
  self:reset_pending_file_boundary()
  self.chunk_not_reached = false
  local focused_win = vim.api.nvim_get_current_win()
  local left_line_count = math.max(1, #self.view.left)
  local right_line_count = math.max(1, #self.view.right)
  local left_line = edge == "bottom" and left_line_count or 1
  local right_line = edge == "bottom" and right_line_count or 1
  local left_height = vim.api.nvim_win_is_valid(self.left_win) and nvim.get_window_height(self.left_win) or 1
  local right_height = vim.api.nvim_win_is_valid(self.right_win) and nvim.get_window_height(self.right_win) or 1
  local left_map, right_map = self:row_maps({ stale_ok = true })
  -- The margin holds only in a pane with padding below its last line, so ask
  -- for it in every pane to keep them level.
  local left_topline = edge == "bottom"
    and left_map:line_at_row(math.max(1, left_map:total_rows(left_line_count) - left_height + 1 + nvim.scrolloff_rows(self.left_win))) or 1
  local right_topline = edge == "bottom"
    and right_map:line_at_row(math.max(1, right_map:total_rows(right_line_count) - right_height + 1 + nvim.scrolloff_rows(self.right_win))) or 1

  self.syncing_scroll = true
  pcall(vim.api.nvim_win_set_cursor, self.left_win, { left_line, 0 })
  pcall(vim.api.nvim_win_set_cursor, self.left_num_win, { left_map:first_row(left_line), 0 })
  pcall(vim.api.nvim_win_set_cursor, self.right_win, { right_line, 0 })
  pcall(vim.api.nvim_win_set_cursor, self.right_num_win, { right_map:first_row(right_line), 0 })
  self.syncing_scroll = false

  if edge == "bottom" then
    self.current_chunk = #self.view.chunks + 1
  else
    self.current_chunk = 0
  end
  self:clear_active_chunk()
  -- Viewport paint is non-structural and skips chrome; chunk index still
  -- changed, so refresh status/overview explicitly for top/bottom position.
  self:set_viewport_toplines_preserve_cursors(left_topline, right_topline, left_line, right_line)
  self:render_status_headers()
  ui.cancel_schedule_once(self, "overview_rerender_scheduled")
  self:render_overviews()

  if focused_win == self.left_win or focused_win == self.right_win then
    pcall(vim.api.nvim_set_current_win, focused_win)
  elseif self.last_source_win and vim.api.nvim_win_is_valid(self.last_source_win) then
    pcall(vim.api.nvim_set_current_win, self.last_source_win)
  end
  self:note_chunk_anchor()
end

-- Remove DiffBandit paint marks from a buffer that may outlive the session
-- (editable right / worktree buffers keep bufhidden=hide). Scratch panes are
-- wiped on tab close, but clearing them here is harmless and keeps one path.
function Session:clear_buffer_paint_namespaces(buf)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return
  end
  for _, ns in ipairs({ self.ns, self.active_ns, self.extmark_ns, self.path_ns, local_review_mod.NS }) do
    if ns then
      pcall(vim.api.nvim_buf_clear_namespace, buf, ns, 0, -1)
    end
  end
end

local function restore_borrowed_bufhidden(editable, tabpage)
  if not editable or editable.saved_bufhidden == nil then
    return
  end

  local buf = editable.bufnr
  local function restore()
    if vim.api.nvim_buf_is_valid(buf)
        and vim.bo[buf].bufhidden == "hide"
        and not require("diffbandit").owns_buffer(buf) then
      vim.bo[buf].bufhidden = editable.saved_bufhidden
    end
  end

  local windows = vim.fn.win_findbuf(buf)
  for _, win in ipairs(windows) do
    if vim.api.nvim_win_get_tabpage(win) ~= tabpage then
      restore()
      return
    end
  end

  -- A scratch pane can trigger disposal before the source windows close.
  -- Keep the last window from unloading or wiping the borrowed buffer.
  if #windows > 0 then
    vim.schedule(restore)
  else
    restore()
  end
end

function Session:dispose()
  if self.disposed then
    return
  end
  panel_mod.save_draft(self)
  self.disposed = true
  if self.image_diff then
    self.image_diff:dispose()
  end
  diff_fold.unwatch(self)
  kitty.detach(self)
  self:clear_keymaps()
  panel_mod.delete_buffers(self)
  -- Editable right reuses the user's buffer; without this, band/intraline
  -- extmarks stay visible after q returns to that buffer (issue #5).
  self:clear_buffer_paint_namespaces(self.left_buf)
  self:clear_buffer_paint_namespaces(self.right_buf)
  smooth_scroll.flush(self.left_buf)
  smooth_scroll.flush(self.right_buf)
  document.cleanup_created_buffer(self.left and self.left.editable)
  document.cleanup_created_buffer(self.right and self.right.editable)
  restore_borrowed_bufhidden(self.left and self.left.editable, self.tabpage)
  restore_borrowed_bufhidden(self.right and self.right.editable, self.tabpage)
  state.unregister(self.tabpage)
  if self.autocmd_group then
    pcall(vim.api.nvim_del_augroup_by_id, self.autocmd_group)
    self.autocmd_group = nil
  end
  -- Scratch panes kept alive for quickfix jumps (see source_scratch_bufhidden).
  if self:follows_quickfix() then
    local scratch = {}
    if not is_active_editable(self.left) then
      scratch[#scratch + 1] = self.left_buf
    end
    if not is_active_editable(self.right) then
      scratch[#scratch + 1] = self.right_buf
    end
    for _, buf in ipairs(scratch) do
      if buf and vim.api.nvim_buf_is_valid(buf) then
        if #vim.fn.win_findbuf(buf) == 0 then
          pcall(vim.api.nvim_buf_delete, buf, { force = true })
        else
          pcall(vim.api.nvim_set_option_value, "bufhidden", "wipe", { buf = buf })
        end
      end
    end
  end
  events.emit("DiffBanditSessionClose", events.close_data(self))
end

-- Repository views follow the quickfix list; a plain two-file diff has no other
-- files to move to.
-- Quickfix entries (fugitive's) name git revisions; jj queues, which also
-- carry kind = "git", have nothing to match them against.
function Session:follows_quickfix()
  local queue = self.file_queue
  return queue ~= nil and queue.kind == "git" and (queue.vcs or "git") == "git"
end

function Session:pane_buffers()
  local panes = {
    { self.left_win, self.left_buf },
    { self.right_win, self.right_buf },
  }
  if self.panel then
    panes[#panes + 1] = { self.panel.nav_win, self.panel.nav_buf }
    panes[#panes + 1] = { self.panel.commit_win, self.panel.commit_buf }
  end
  return panes
end

-- The chunk nearest a line of the right side. Unlike merge results, the right
-- side holds the entry's real text, so quickfix line numbers are meaningful.
function Session:chunk_for_right_line(line)
  local best, best_distance
  for index, chunk in ipairs(self.view.chunks) do
    local first = chunk.right.start
    local last = math.max(first, chunk.right.finish)
    local distance = line < first and (first - line) or (line > last and (line - last) or 0)
    if not best or distance < best_distance then
      best, best_distance = index, distance
    end
  end
  return best
end

local function queue_index(queue, rel)
  for index, entry in ipairs(queue.entries or {}) do
    if entry.path == rel then
      return index
    end
  end
  return nil
end

function Session:git_config()
  return vim.tbl_extend("force", {}, self.config.git or {}, {
    hex = (self.config.ui or {}).hex or {},
  })
end

-- A queue with these options, narrowed to rel when the view shows one file.
function Session:rebuild_queue(opts, rel)
  local next_opts = vim.tbl_extend("force", {}, opts, { root = self.file_queue.root })
  if opts.scope == "current" then
    if not rel then
      return nil
    end
    next_opts.path = git.abs_path(self.file_queue.root, rel)
    next_opts.pathspecs = { rel }
  end
  return (git.queue(next_opts, self:git_config()))
end

local function shows_comparison(opts, comparison)
  if (opts.mode or "unstaged") ~= comparison.mode then
    return false
  end
  if comparison.mode == "all" then
    return (opts.base or "HEAD") == comparison.base
  end
  if comparison.mode == "rev" then
    return opts.base == comparison.base and opts.target == comparison.target
  end
  return true
end

-- The queue an entry calls for when this view's queue is the wrong one. Returns
-- nil when the current queue is right; false when the entry needs a queue that
-- has nothing to show.
function Session:queue_for_entry(target, rel)
  local queue = self.file_queue
  local opts = queue.opts or {}
  if target.commit then
    local commit = opts.review and opts.review.commit
    if commit and commit.hash == target.commit then
      return nil
    end
    return git.commit_queue(queue.root, target.commit, {}, self:git_config()) or false
  end
  if target.comparison then
    local next_opts = git.with_comparison(queue.root, opts, target.comparison)
    if next_opts and not shows_comparison(opts, target.comparison) then
      return self:rebuild_queue(next_opts, rel) or false
    end
  end
  -- A current-file view lists one path, so another file needs its own queue.
  if opts.scope == "current" and rel and not queue_index(queue, rel) then
    return self:rebuild_queue(opts, rel) or false
  end
  return nil
end

function Session:follow_quickfix_entry(entry, _, idx, context)
  local focus = vim.api.nvim_get_current_win()
  local name = vim.api.nvim_buf_get_name(entry.bufnr)
  local target = fugitive.entry_target(name, fugitive.context_item(context, idx))
  local rel = name ~= "" and git.relpath(self.file_queue.root, name) or nil
  if quickfix.restore_panes(self:pane_buffers()) then
    session_layout.apply_source_window_options(self)
  end

  local function nothing_to_show()
    self:sync_gutter_viewports()
    nvim.notify_info(string.format("%s has no changes in this view", rel or target.commit or name))
  end

  local replacement = self:queue_for_entry(target, rel)
  if replacement == false then
    return nothing_to_show()
  end
  local queue = replacement or self.file_queue
  local index = rel and queue_index(queue, rel)
  if rel and not index then
    return nothing_to_show()
  end
  local current = queue_host.current_entry(self)
  if replacement or (rel and (not current or rel ~= current.path)) then
    self.file_queue = queue
    local queued = queue.entries[index or 1]
    if queued.status == "U" or queued.kind == "unmerged" then
      self:open_merge_file(index or 1, {})
      return
    end
    if self.panel and self.panel.mode == "review" then
      self.panel.details = panel_mod.review_details(queue)
    end
    if not self:goto_queue_file(index or 1, "top", {}) then
      return
    end
    if replacement then
      events.emit("DiffBanditQueueChanged", events.queue_data(self))
    end
  end
  local chunk = self:chunk_for_right_line(math.max(entry.lnum, 1))
  if chunk then
    self:goto_chunk(chunk)
  end
  self:sync_gutter_viewports()
  if vim.api.nvim_win_is_valid(focus) then
    pcall(vim.api.nvim_set_current_win, focus)
  end
end

-- Close this session's tab. The last tab cannot close, which happens when
-- the review replaced the Git log that filled nvim (the launcher's log), so
-- open an empty tab to land on first; the launcher then quits as usual.
local function close_tab(tabpage)
  pcall(vim.api.nvim_set_current_tabpage, tabpage)
  if #vim.api.nvim_list_tabpages() == 1 then
    vim.cmd("tabnew")
    pcall(vim.api.nvim_set_current_tabpage, tabpage)
  end
  pcall(vim.cmd, "tabclose")
end

function Session:close()
  if self.disposed then
    return
  end
  if type(self.before_close) == "function" and self.before_close(self) == false then
    return
  end
  local return_to = self.return_to
  if return_to then
    local parent_session = return_to.session
    local parent_tab = return_to.tabpage
    if self.tabpage and vim.api.nvim_tabpage_is_valid(self.tabpage) then
      close_tab(self.tabpage)
    else
      self:dispose()
    end
    if parent_session and not parent_session.disposed
        and parent_tab and vim.api.nvim_tabpage_is_valid(parent_tab) then
      pcall(vim.api.nvim_set_current_tabpage, parent_tab)
      if type(parent_session.restore_from_child) == "function" then
        parent_session:restore_from_child(return_to.context or {})
      end
    end
    return
  end
  if vim.api.nvim_tabpage_is_valid(self.tabpage) then
    local current = vim.api.nvim_get_current_tabpage()
    close_tab(self.tabpage)
    if vim.api.nvim_tabpage_is_valid(current) then
      pcall(vim.api.nvim_set_current_tabpage, current)
    end
  else
    self:dispose()
  end
end

-- Switching the panel between a changed file and a merge conflict starts a
-- different host in its own tab; close this one so the switch replaces the
-- view instead of stacking a tab per move (issue #20). Unlike close(), this
-- never returns to a parent view: the replacement is where focus belongs.
function Session:close_for_replacement(next_host)
  if self.tabpage and vim.api.nvim_tabpage_is_valid(self.tabpage) then
    pcall(vim.api.nvim_set_current_tabpage, self.tabpage)
    pcall(vim.cmd, "tabclose")
  end
  self:dispose()
  local next_tab = next_host and next_host.tabpage
  if next_tab and vim.api.nvim_tabpage_is_valid(next_tab) then
    pcall(vim.api.nvim_set_current_tabpage, next_tab)
  end
end

function Session:reset_pending_file_boundary()
  self.pending_file_boundary = nil
end

function Session:update_title()
  if not (self.tabpage and vim.api.nvim_tabpage_is_valid(self.tabpage)) then
    return
  end
  local left_name = self.left.label or self.left.path or ""
  local right_name = self.right.label or self.right.path or ""
  self.title = string.format("DiffBandit: %s ↔ %s", left_name, right_name)
  vim.api.nvim_tabpage_set_var(self.tabpage, "diffbandit_title", self.title)
end

function Session:render_status_headers()
  if not self.status_enabled then
    return
  end
  if not (
        self.left_header_win
        and self.center_header_win
        and self.right_header_win
        and vim.api.nvim_win_is_valid(self.left_header_win)
        and vim.api.nvim_win_is_valid(self.center_header_win)
        and vim.api.nvim_win_is_valid(self.right_header_win)
      ) then
    return
  end

  local lines = status.build(self)
  local center_width = vim.api.nvim_win_get_width(self.center_header_win)
  if lines.center_compact and vim.fn.strdisplaywidth(lines.center) > math.max(1, center_width - 1) then
    lines.center = lines.center_compact
  end
  self.status_lines = lines
  ui.set_header_line(self.left_header_buf, self.ns, self.status_lines.left, vim.api.nvim_win_get_width(self.left_header_win))
  ui.set_header_line(self.center_header_buf, self.ns, self.status_lines.center, center_width)
  ui.set_header_line_with_right(
    self.right_header_buf,
    self.ns,
    self.status_lines.right,
    keyhelp.hint((self.config.navigation or {}).help_key),
    vim.api.nvim_win_get_width(self.right_header_win)
  )
end

-- The render above ran with a provisional active chunk.
local function clear_active_position(self)
  self:clear_active_chunk()
  self:render_status_headers()
  self:render_overviews()
  self:rerender_for_viewport()
end

function Session:has_deferred_editable()
  return (self.left and self.left.editable and self.left.editable.deferred == true)
    or (self.right and self.right.editable and self.right.editable.deferred == true)
end

function Session:materialize_editable_buffers()
  if self.disposed or self.materializing_editable or not self:has_deferred_editable() then
    return false
  end
  self.materializing_editable = true
  local ok = pcall(function()
    self:replace_sources({ left = self.left, right = self.right }, {
      preserve_view = true,
      chunk_position = "preserve",
      defer_editable = false,
    })
  end)
  self.materializing_editable = false
  return ok
end

function Session:replace_sources(sources, opts)
  opts = opts or {}
  self:clear_keymaps()
  sources = resolve_structured_sources(self, sources)
  local old_left_editable = self.left and self.left.editable
  local old_left_active = self.preserve_left_buffer_lines == true
  local old_left_buf = self.left_buf
  local old_right_editable = self.right and self.right.editable
  local old_right_active = self.preserve_right_buffer_lines == true
  local old_right_buf = self.right_buf
  local defer = opts.defer_editable == true
  prepare_editable_side(sources and sources.left, defer)
  prepare_editable_side(sources and sources.right, defer)
  local preserve_view = opts.preserve_view == true
  local preserved_left_topline = preserve_view and get_win_view_topline(self.left_win) or nil
  local preserved_right_topline = preserve_view and get_win_view_topline(self.right_win) or nil
  local preserved_left_cursor = { 1, 0 }
  local preserved_right_cursor = { 1, 0 }
  local preserved_open_intervals = nil
  local preserved_fold_side = nil
  if preserve_view then
    local ok_left, left_cursor = pcall(vim.api.nvim_win_get_cursor, self.left_win)
    local ok_right, right_cursor = pcall(vim.api.nvim_win_get_cursor, self.right_win)
    preserved_left_cursor = ok_left and left_cursor or { preserved_left_topline or 1, 0 }
    preserved_right_cursor = ok_right and right_cursor or { preserved_right_topline or 1, 0 }
    if self.fold_unchanged and #(self.fold_groups or {}) > 0 then
      preserved_fold_side = self.last_source_side == "left" and "left" or "right"
      local fold_win = preserved_fold_side == "left" and self.left_win or self.right_win
      preserved_open_intervals = diff_fold.capture_open_intervals(fold_win, self.fold_groups, preserved_fold_side)
    end
  end

  local model, model_err
  local same_live = self.left == (sources and sources.left)
    and self.right == (sources and sources.right)
    and self.document_model
    and self.hunks
    and self.view
  local same_document = same_live
  local has_editable_source = same_live
    and ((sources.left and sources.left.editable) or (sources.right and sources.right.editable))
  if has_editable_source then
    same_document = diff_document.same_identity(self, sources, self.config)
  end
  if same_document then
    model = self.document_model
  else
    model, model_err = build_document_for_sources(self, sources, self.config)
    if not model then
      return nil, model_err
    end
  end
  local view = model.view
  if opts.view_before then
    local planned = keep_view.plan(opts.view_before, view, sources.left.lines, sources.right.lines)
    preserved_left_topline, preserved_right_topline = planned.left.topline, planned.right.topline
    preserved_left_cursor, preserved_right_cursor = planned.left.cursor, planned.right.cursor
  end
  self.chunk_not_reached = false

  local previous_replacing_sources = self.replacing_sources
  self.replacing_sources = true
  self.left = sources.left
  self.right = sources.right
  local new_left_active = is_active_editable(self.left)
  local new_right_active = is_active_editable(self.right)
  self.preserve_left_buffer_lines = new_left_active
  self.preserve_right_buffer_lines = new_right_active
  self.suppress_right_context_highlights = new_right_active

  if new_left_active and self.left.editable.bufnr and self.left.editable.bufnr ~= self.left_buf then
    self.left_buf = self.left.editable.bufnr
    if self.left_win and vim.api.nvim_win_is_valid(self.left_win) then
      vim.api.nvim_win_set_buf(self.left_win, self.left_buf)
      session_layout.apply_left_source_window_options(self)
    end
  elseif not new_left_active and old_left_active then
    self.left_buf = vim.api.nvim_create_buf(false, true)
    set_buffer_options(self.left_buf, {
      buftype = "nofile",
      swapfile = false,
      modifiable = false,
    })
    if self.left_win and vim.api.nvim_win_is_valid(self.left_win) then
      vim.api.nvim_win_set_buf(self.left_win, self.left_buf)
      session_layout.apply_left_source_window_options(self)
    end
    set_buffer_options(self.left_buf, { bufhidden = session_layout.source_scratch_bufhidden(self) })
  end
  if old_left_buf ~= self.left_buf then
    self:clear_buffer_paint_namespaces(old_left_buf)
    if old_left_active and old_left_editable ~= self.left.editable then
      document.cleanup_created_buffer(old_left_editable)
    elseif not old_left_active and vim.api.nvim_buf_is_valid(old_left_buf) then
      pcall(vim.api.nvim_buf_delete, old_left_buf, { force = true })
    end
  end

  if new_right_active and self.right.editable.bufnr and self.right.editable.bufnr ~= self.right_buf then
    self.right_buf = self.right.editable.bufnr
    if self.right_win and vim.api.nvim_win_is_valid(self.right_win) then
      vim.api.nvim_win_set_buf(self.right_win, self.right_buf)
      -- Window-local options are per (window, buffer); the swap reverted
      -- them to the new buffer's defaults ('wrap' on desyncs the pane's
      -- screen rows from its gutters).
      session_layout.apply_right_source_window_options(self)
    end
  elseif not new_right_active and old_right_active then
    self.right_buf = vim.api.nvim_create_buf(false, true)
    set_buffer_options(self.right_buf, {
      buftype = "nofile",
      swapfile = false,
      modifiable = false,
    })
    if self.right_win and vim.api.nvim_win_is_valid(self.right_win) then
      vim.api.nvim_win_set_buf(self.right_win, self.right_buf)
      session_layout.apply_right_source_window_options(self)
    end
    set_buffer_options(self.right_buf, { bufhidden = session_layout.source_scratch_bufhidden(self) })
  end
  if old_right_buf ~= self.right_buf then
    -- Detached right buffers (esp. editable worktree files) must not keep
    -- DiffBandit band/sign marks after the session moves on.
    self:clear_buffer_paint_namespaces(old_right_buf)
    if old_right_active and old_right_editable ~= self.right.editable then
      document.cleanup_created_buffer(old_right_editable)
    elseif not old_right_active and vim.api.nvim_buf_is_valid(old_right_buf) then
      -- A scratch pane kept alive for quickfix jumps no longer wipes itself.
      pcall(vim.api.nvim_buf_delete, old_right_buf, { force = true })
    end
  end
  session_layout.name_source_buffers(self)
  self.replacing_sources = previous_replacing_sources
  apply_document_model(self, model, not same_document or old_left_buf ~= self.left_buf or old_right_buf ~= self.right_buf)
  self.current_chunk = opts.chunk_position == "top" and 0 or (view.chunks[1] and 1 or 0)
  assign_pane_metrics(self, sources, view)
  self:reset_pending_file_boundary()
  self.staged_chunk_states = displayed_staged_chunks(self)

  set_buffer_options(self.left_buf, {
    modifiable = new_left_active,
  })
  set_buffer_options(self.right_buf, {
    modifiable = new_right_active,
  })
  if new_left_active then
    document.ensure_language_features(self.left_buf, self.left.filetype)
  else
    document.ensure_syntax_features(self.left_buf, self.left.filetype)
  end
  if new_right_active then
    document.ensure_language_features(self.right_buf, self.right.filetype)
  else
    document.ensure_syntax_features(self.right_buf, self.right.filetype)
  end
  self:update_title()
  self:resize_layout()
  if self.fold_unchanged then
    session_render.ensure_source_text(self)
    local fold_opts
    if preserve_view then
      local side = preserved_fold_side or (self.last_source_side == "left" and "left" or "right")
      local cur = side == "left" and preserved_left_cursor or preserved_right_cursor
      fold_opts = {
        side = side,
        open_intervals = preserved_open_intervals,
        keep_unfolded_line = cur and cur[1] or nil,
      }
    end
    self:apply_folds(fold_opts)
  else
    self:clear_folds()
  end
  if self.image_diff then
    self.image_diff:set_sources(self.left, self.right)
  end
  self:precompute_connector_core_width()
  self:render()
  if self.id then
    self:setup_autocmds()
  end
  self:setup_keymaps()

  if preserve_view then
    local left_cursor = {
      math.max(1, math.min(preserved_left_cursor[1] or 1, math.max(1, #self.left.lines))),
      math.max(0, preserved_left_cursor[2] or 0),
    }
    local right_cursor = {
      math.max(1, math.min(preserved_right_cursor[1] or 1, math.max(1, #self.right.lines))),
      math.max(0, preserved_right_cursor[2] or 0),
    }
    local left_map, right_map = self:row_maps({ stale_ok = true })
    pcall(vim.api.nvim_win_set_cursor, self.left_win, left_cursor)
    pcall(vim.api.nvim_win_set_cursor, self.left_num_win, { left_map:first_row(left_cursor[1]), 0 })
    pcall(vim.api.nvim_win_set_cursor, self.right_win, right_cursor)
    pcall(vim.api.nvim_win_set_cursor, self.right_num_win, { right_map:first_row(right_cursor[1]), 0 })
    self:set_viewport_toplines_preserve_cursors(
      preserved_left_topline or 1,
      preserved_right_topline or 1,
      left_cursor,
      right_cursor
    )
  else
    pcall(vim.api.nvim_win_set_cursor, self.left_win, { 1, 0 })
    pcall(vim.api.nvim_win_set_cursor, self.left_num_win, { 1, 0 })
    pcall(vim.api.nvim_win_set_cursor, self.right_win, { 1, 0 })
    pcall(vim.api.nvim_win_set_cursor, self.right_num_win, { 1, 0 })
    self:set_viewport_toplines_preserve_cursors(1, 1, 1, 1)
  end

  if opts.chunk_position == "top" then
    self.current_chunk = 0
    self:clear_active_chunk()
    self:render_status_headers()
  elseif opts.chunk_position == "preserve" then
    local at_cursor = opts.chunk_from_cursor and actions.chunk_index_at_cursor(self) or nil
    local preferred = at_cursor or opts.preferred_chunk or self.current_chunk or 1
    local count = #self.view.chunks
    if preferred < 1 or count == 0 then
      -- Above the first chunk (the top of the file): ]c should still reach it.
      self.current_chunk = 0
      clear_active_position(self)
    elseif opts.chunk_from_cursor and preferred > count then
      -- Past the last chunk: [c should still reach it.
      self.current_chunk = count + 1
      clear_active_position(self)
    elseif count > 0 then
      self.current_chunk = math.min(preferred, count)
      local chunk = self.view.chunks[self.current_chunk]
      self:highlight_active_chunk(chunk, {
        position_cursor = false,
        clip = self.last_render_clip or self.last_paint_clip,
      })
      -- The next chunk slid into this index while the cursor stayed put.
      self.chunk_not_reached = opts.chunk_from_cursor == true
        and not at_cursor
        and not actions.chunk_on_screen(self, chunk)
    else
      self:clear_active_chunk()
    end
  elseif opts.chunk_position == "nearest" and opts.preferred_chunk and #self.view.chunks > 0 then
    self:goto_chunk(math.min(opts.preferred_chunk, #self.view.chunks))
  elseif opts.chunk_position == "last" and #self.view.chunks > 0 then
    self:goto_chunk(#self.view.chunks)
  elseif #self.view.chunks > 0 then
    self:goto_chunk(1)
  else
    self:clear_active_chunk()
  end
  self:note_chunk_anchor()

  local live = package.loaded["diffbandit.host.live"]
  if live then
    live.view_changed(self)
  end
  return true, nil
end

local function clear_active_ns_range(buf, ns, row_min, row_max, full)
  if not buf or not vim.api.nvim_buf_is_valid(buf) or not ns then
    return
  end
  if full or not row_min or not row_max or row_max < row_min then
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, ns, math.max(0, row_min - 1), row_max)
end

function Session:clear_active_chunk(clip)
  -- Full clear when no clip; viewport paints clear only the padded window so
  -- a multi-thousand-row active chunk does not thrash the whole buffer.
  local full = not clip
  local left_min = clip and clip.left_min
  local left_max = clip and clip.left_max
  local right_min = clip and clip.right_min
  local right_max = clip and clip.right_max
  local conn_min = clip and clip.connector_min
  local conn_max = clip and clip.connector_max
  clear_active_ns_range(self.left_buf, self.active_ns, left_min, left_max, full)
  clear_active_ns_range(self.left_num_buf, self.active_ns, clip and clip.left_nmin, clip and clip.left_nmax, full)
  clear_active_ns_range(self.right_buf, self.active_ns, right_min, right_max, full)
  clear_active_ns_range(self.right_num_buf, self.active_ns, clip and clip.right_nmin, clip and clip.right_nmax, full)
  clear_active_ns_range(self.connector_buf, self.active_ns, conn_min, conn_max, full)
end

function Session:highlight_active_chunk(chunk, opts)
  opts = opts or {}
  local clip = opts.clip
  local prev_clip = opts.prev_clip
  -- Union prev+cur clip for clear so marks do not accumulate off-screen.
  -- Connector active marks use meta-index rows (same as historical paint);
  -- clear them via meta_min/max, not left-row connector bounds.
  local clear_clip = nil
  if clip then
    local meta_lo = clip.meta_min
    local meta_hi = clip.meta_max
    if prev_clip then
      if prev_clip.meta_min then
        meta_lo = math.min(meta_lo or prev_clip.meta_min, prev_clip.meta_min)
      end
      if prev_clip.meta_max then
        meta_hi = math.max(meta_hi or prev_clip.meta_max, prev_clip.meta_max)
      end
    end
    local function lo(field)
      return prev_clip and math.min(prev_clip[field] or clip[field], clip[field]) or clip[field]
    end
    local function hi(field)
      return prev_clip and math.max(prev_clip[field] or clip[field], clip[field]) or clip[field]
    end
    clear_clip = {
      left_min = lo("left_min"),
      left_max = hi("left_max"),
      right_min = lo("right_min"),
      right_max = hi("right_max"),
      left_nmin = lo("left_nmin"),
      left_nmax = hi("left_nmax"),
      right_nmin = lo("right_nmin"),
      right_nmax = hi("right_nmax"),
      connector_min = meta_lo,
      connector_max = meta_hi,
    }
  end
  self:clear_active_chunk(clear_clip)

  local active_hl = "DiffBanditActiveChunk"
  local add_hl = vim.api.nvim_buf_add_highlight
  local left_map, right_map = self:row_maps()
  local left_min = clip and clip.left_min
  local left_max = clip and clip.left_max
  local right_min = clip and clip.right_min
  local right_max = clip and clip.right_max

  local function left_ok(row)
    return not clip or (row and row >= left_min and row <= left_max)
  end
  local function right_ok(row)
    return not clip or (row and row >= right_min and row <= right_max)
  end

  -- Walk only chunk ∩ viewport meta ranges (or the full chunk when unclipped).
  local function paint_meta(meta_idx)
    local meta = self.view.line_meta[meta_idx]
    if not meta then
      return
    end
    -- Skip sides with strong backgrounds to avoid washing out colors.
    -- Strength is PER SIDE: an embedded add row is a gap on the left but
    -- real green content (and its gutter band) on the right — a single
    -- per-row flag painted the overlay across the right gutter and
    -- punched holes in the band above the wedge (and symmetrically over
    -- the left delete background).
    local left_strong = meta.kind ~= "context" and not meta.filler_left
    local right_strong = meta.kind ~= "context" and not meta.filler_right

    if meta.left_index and not left_strong and left_ok(meta.left_index) then
      local row = meta.left_index - 1
      add_hl(self.left_buf, self.active_ns, active_hl, row, 0, -1)
      local first = left_map:first_row(meta.left_index)
      for r = first, first + left_map:height(meta.left_index) - 1 do
        add_hl(self.left_num_buf, self.active_ns, active_hl, r - 1, 0, -1)
      end
    end

    if meta.right_index and not right_strong and right_ok(meta.right_index) then
      local row = meta.right_index - 1
      add_hl(self.right_buf, self.active_ns, active_hl, row, 0, -1)
      local first = right_map:first_row(meta.right_index)
      for r = first, first + right_map:height(meta.right_index) - 1 do
        add_hl(self.right_num_buf, self.active_ns, active_hl, r - 1, 0, -1)
      end
    end

    -- Connector active overlay uses meta-index rows (display model), matching
    -- the historical unclipped paint and connector buffer layout.
    if not (left_strong and right_strong) then
      add_hl(self.connector_buf, self.active_ns, active_hl, meta_idx - 1, 0, -1)
    end
  end

  local ranges = clip and clip.meta_ranges
  if ranges and #ranges > 0 then
    for _, r in ipairs(ranges) do
      local lo = math.max(chunk.display_start, r[1])
      local hi = math.min(chunk.display_end, r[2])
      for meta_idx = lo, hi do
        paint_meta(meta_idx)
      end
    end
  else
    local lo = chunk.display_start
    local hi = chunk.display_end
    if clip and clip.meta_min and clip.meta_max then
      lo = math.max(lo, clip.meta_min)
      hi = math.min(hi, clip.meta_max)
    end
    for meta_idx = lo, hi do
      paint_meta(meta_idx)
    end
  end

  -- The active tint reaches the connector's edge cells; carry it across the
  -- separator bridges (a render repaints them itself afterwards).
  if self.connector_renderer ~= "kitty" and not opts.skip_separator_bridge then
    separator_bridge.paint(self)
  end

  if opts.position_cursor ~= false then
    -- Position source cursors on real hunk content where possible, while
    -- keeping the opposite side on the contextual origin for pure add/delete hunks.
    local left_cursor, right_cursor = self:chunk_cursor_rows(chunk)
    smooth_scroll.sync_scroll_wins({ self.left_win, self.right_win }, function()
      if left_cursor then
        vim.api.nvim_win_set_cursor(self.left_win, { left_cursor, 0 })
      end
      if right_cursor then
        vim.api.nvim_win_set_cursor(self.right_win, { right_cursor, 0 })
      end
    end)
    vim.api.nvim_win_set_cursor(self.connector_win, { chunk.display_start, 0 })
    self:note_pane_views()
  end
  if opts.sync_gutters ~= false then
    self:sync_gutter_viewports()
  end
  if opts.render_chrome ~= false then
    self:render_status_headers()
    self:render_overviews()
  end
end

function Session:goto_chunk(index)
  if #self.view.chunks == 0 then
    return
  end
  self:reset_pending_file_boundary()
  self.chunk_not_reached = false
  if index < 1 then
    index = 1
  elseif index > #self.view.chunks then
    index = #self.view.chunks
  end
  self.current_chunk = index
  local chunk = self.view.chunks[self.current_chunk]
  -- Align first so last_render_clip matches the destination viewport, then
  -- paint the active overlay only inside that clip (large hunks stay cheap).
  self:align_chunk_viewports(chunk)
  self:highlight_active_chunk(chunk, {
    clip = self.last_render_clip or self.last_paint_clip,
    -- align_chunk_viewports already placed cursors and synced gutters.
    position_cursor = false,
    sync_gutters = false,
    render_chrome = true,
  })
  self:note_chunk_anchor()
end

function Session:load_queue_sources(index, step)
  return queue_host.load_sources(self, index, step)
end

function Session:prefetch_queue_neighbors(index)
  queue_host.prefetch_neighbors(self, index)
end

-- True when two queue entries name the same file (renames included).
local function same_queue_entry(a, b)
  if a == nil or b == nil then
    return a == b
  end
  return a.path == b.path and a.old_path == b.old_path
end

function Session:sync_emitted_file(next_entry)
  if same_queue_entry(self.last_emitted_file, next_entry) then
    return
  end
  self.last_emitted_file = entry_identity(next_entry)
  if self.local_review and not self.pr_review then
    self.local_review:paint_inline_comments()
  end
  events.emit("DiffBanditFileChanged", events.file_data(self))
end

function Session:goto_queue_file(index, chunk_position, opts)
  opts = opts or {}
  local current = self.file_queue_index or 1
  local step = index >= current and 1 or -1
  local sources, resolved_index, err = self:load_queue_sources(index, step)
  if not sources then
    nvim.notify_info(err)
    self:reset_pending_file_boundary()
    return false
  end

  queue_host.set_index(self, resolved_index)
  local focused_win = opts.preserve_focus and vim.api.nvim_get_current_win() or nil
  local ok, replace_err = self:replace_sources(sources, {
    chunk_position = chunk_position,
    defer_editable = opts.defer_editable,
  })
  if not ok then
    nvim.notify_error(replace_err)
    return false
  end
  -- Compare with the last emission: refresh and quickfix callers replace the
  -- queue and index before navigating, so the current entry is not a baseline.
  self:sync_emitted_file(queue_host.current_entry(self))
  actions.note_file_shown(self)
  if self.panel and (not opts.skip_panel_render or resolved_index ~= index) then
    panel_mod.render(self, resolved_index)
  end
  self:prefetch_queue_neighbors(resolved_index)
  if focused_win and vim.api.nvim_win_is_valid(focused_win) then
    pcall(vim.api.nvim_set_current_win, focused_win)
  end
  return true
end

function Session:open_merge_file(index, opts)
  opts = opts or {}
  local queue = self.file_queue
  local entry = queue and queue.entries and queue.entries[index]
  if not entry then
    return false
  end
  local Merge = require("diffbandit.merge")
  local data, err = Merge.load(queue.root, entry.path, self.config)
  if not data then
    nvim.notify_error(tostring(err))
    return false
  end
  queue.index = index
  self.file_queue_index = index
  local panel_message_lines = self.panel and panel_mod.capture_message_lines(self) or nil
  local session, start_err = Merge.start(data, self.config, {
    queue = queue,
    queue_index = index,
    panel = self.panel and self.panel.visible == true,
    panel_initial_selection = index,
    panel_message_lines = panel_message_lines,
    panel_amend = self.panel and self.panel.amend == true,
    fold_unchanged = self.fold_unchanged,
    fold_context = self.fold_context,
  })
  if not session then
    nvim.notify_error(tostring(start_err))
    return false
  end
  self:close_for_replacement(session)
  if opts.navigate_change == "prev" then
    session:goto_prev_conflict()
  elseif opts.navigate_change == "next" then
    session:goto_next_conflict()
  end
  if opts.preserve_focus
      and session.panel
      and session.panel.nav_win
      and vim.api.nvim_win_is_valid(session.panel.nav_win) then
    pcall(vim.api.nvim_set_current_win, session.panel.nav_win)
  end
  return true
end

function Session:goto_next_file()
  if not self.file_queue then
    nvim.notify_info("no changed file queue configured")
    return
  end
  self:reset_pending_file_boundary()
  self:goto_queue_file((self.file_queue_index or 1) + 1, "top")
end

function Session:goto_prev_file()
  if not self.file_queue then
    nvim.notify_info("no changed file queue configured")
    return
  end
  self:reset_pending_file_boundary()
  self:goto_queue_file((self.file_queue_index or 1) - 1, "top")
end

local function empty_git_source(label)
  return {
    path = nil,
    label = label,
    lines = {},
    text = "",
    filetype = nil,
    empty_reason = label,
  }
end

-- The index may have changed without changing the text on screen.
function Session:refresh_staged_markers()
  local states = displayed_staged_chunks(self)
  if vim.deep_equal(states, self.staged_chunk_states or {}) then
    return
  end
  self.staged_chunk_states = states
  self:render()
  self:render_status_headers()
end

function Session:show_no_changes()
  self:replace_sources({
    left = empty_git_source("No Git changes"),
    right = empty_git_source("No Git changes"),
  }, { chunk_position = "top" })
  -- The active file went away; repeated empty refreshes stay silent.
  self:sync_emitted_file(nil)
end

function Session:refresh_git_queue(preferred_path, refresh_opts)
  refresh_opts = refresh_opts or {}
  local ok = panel_mod.refresh_git_queue(self, {
    preferred_path = preferred_path,
    default_index = refresh_opts.default_index or 1,
    fallback_index = refresh_opts.fallback_index,
    empty_index = 1,
    on_no_changes = function(session)
      session:show_no_changes()
      if session.panel then
        panel_mod.render(session, nil, { refresh_stage_states = true, no_initial_selection = true })
      end
    end,
    on_queue = function(session, queue, target_index)
      local target = queue.entries and queue.entries[target_index]
      local on_preferred = preferred_path
        and target
        and (target.path == preferred_path or target.old_path == preferred_path)
      local already_loaded = refresh_opts.keep_loaded_file and on_preferred
      if refresh_opts.stay_on and not on_preferred then
        -- An undo elsewhere changed nothing about the file on screen.
        for index, entry in ipairs(queue.entries or {}) do
          if entry.path == refresh_opts.stay_on then
            target_index = index
            queue_host.set_index(session, index)
            already_loaded = true
            break
          end
        end
      end
      if already_loaded then
        -- The hunk action reloaded this file; only the queue around it is new.
        session:prefetch_queue_neighbors(target_index)
      else
        session:goto_queue_file(target_index, "top", {
          preserve_focus = session.panel and session.panel.visible,
          skip_panel_render = true,
        })
      end
      if session.panel then
        -- The load may have skipped an unreadable file: select the one shown.
        local selected = refresh_opts.preserve_panel_selection or session.file_queue_index or target_index
        panel_mod.render(session, selected, { refresh_stage_states = true })
      end
    end,
  })
  if ok then
    -- The queue was rebuilt: the file list may have changed (entries added,
    -- dropped, or reordered) even when the file on screen stayed put.
    events.emit("DiffBanditQueueChanged", events.queue_data(self))
  end
  return ok
end

live_sources.install(Session)

function Session:set_amend_mode(enabled)
  return amend_mode.set_amend_mode(self, enabled)
end

function Session:clear_amend_mode()
  amend_mode.clear_amend_mode(self)
end

function Session:ensure_panel_buffers()
  if self.panel and self.panel.nav_buf and vim.api.nvim_buf_is_valid(self.panel.nav_buf) then
    return
  end
  local nav_buf = vim.api.nvim_create_buf(false, true)
  local nav_prefix = self.panel_mode == "review" and "diffbandit-review-" or "diffbandit-changes-"
  pcall(vim.api.nvim_buf_set_name, nav_buf, nav_prefix .. tostring(self.id))
  local nav_only = self:panel_nav_only()
  local commit_buf = not nav_only and vim.api.nvim_create_buf(false, true) or nil
  if commit_buf then
    pcall(vim.api.nvim_buf_set_name, commit_buf, "diffbandit-commit-" .. tostring(self.id))
  end
  set_buffer_options(nav_buf, {
    buftype = "nofile",
    swapfile = false,
    modifiable = false,
    bufhidden = "hide",
  })
  set_buffer_options(commit_buf, {
    buftype = "acwrite",
    swapfile = false,
    modifiable = false,
    bufhidden = "hide",
  })
  self.panel = self.panel or {}
  self.panel.nav_buf = nav_buf
  self.panel.commit_buf = commit_buf
  self.panel.message_lines = self.panel.message_lines or { "" }
  self.panel.amend = self.panel.amend or false
  self.panel.mode = self.panel.mode or self.panel_mode or "commit"
  self.panel.details = self.panel.details or self.panel_details
  self.panel.nav_only = nav_only
end

function Session:panel_nav_only()
  local review = self.panel_mode == "review" or (((self.file_queue or {}).opts or {}).read_only == true)
  return self:docks_log() or (not review and not config_mod.staging_enabled(self.config))
end

-- True for a review opened from a Git log with the dock enabled: the docked
-- log's detail pane shows the commit, so the panel shows only the files.
function Session:docks_log()
  local walk = self.file_queue and self.file_queue.log_walk
  return (walk and walk.browser ~= nil
    and config_mod.section(self.config, "git", "log").dock ~= false) and true or false
end

function Session:show_commit_panel(opts)
  opts = opts or {}
  if not has_panel_queue(self.file_queue) then
    nvim.notify_info("file panel is only available for multi-file diff sessions")
    return false
  end
  self:ensure_panel_buffers()
  if panel_mod.is_open(self) then
    panel_mod.focus_nav(self)
    return true
  end

  local anchor = self.left_win
    or self.right_win
    or self.left_header_win
    or vim.api.nvim_get_current_win()
  if not (anchor and vim.api.nvim_win_is_valid(anchor)) then
    return false
  end

  panel_mod.open_windows(self, anchor)
  if opts.select_current_file then
    panel_mod.attach(self, {
      initial_selection = self.file_queue_index or self.file_queue.index or 1,
      no_initial_selection = false,
    })
  else
    panel_mod.attach(self)
  end
  self:map_panel_toggle()
  self:resize_layout()
  panel_mod.focus_nav(self)
  if self.file_queue and #(self.file_queue.entries or {}) > 1 then
    self:prefetch_queue_neighbors(self.file_queue_index or self.file_queue.index or 1)
  end
  return true
end

function Session:focus_commit_panel_for_current_file()
  if not has_panel_queue(self.file_queue) then
    nvim.notify_info("file panel is only available for multi-file diff sessions")
    return false
  end
  local index = self.file_queue_index or self.file_queue.index or 1
  if self.panel
      and self.panel.visible
      and self.panel.nav_win
      and vim.api.nvim_win_is_valid(self.panel.nav_win) then
    panel_mod.render(self, index)
    panel_mod.focus_nav(self)
    return true
  end
  return self:show_commit_panel({ select_current_file = true })
end

-- The toggle key also hides the panel while focused in it (as in merge).
-- Panel buffers can be created after setup_keymaps, so show_commit_panel
-- re-runs this.
function Session:map_panel_toggle()
  local key = config_mod.section(self.config, "git", "panel", "keys").toggle_panel
  local panel = self.panel
  if not (key and panel and has_panel_queue(self.file_queue)) then
    return
  end
  for _, buf in ipairs({ panel.nav_buf, panel.commit_buf }) do
    if buf and vim.api.nvim_buf_is_valid(buf) then
      self:set_buffer_keymap("n", buf, key, function()
        self:toggle_commit_panel()
      end, keyhelp.opts(buf, "Panel", "Hide the commit panel", { nowait = true, noremap = true, silent = true }))
    end
  end
end

function Session:hide_commit_panel()
  if not self.panel then
    return false
  end
  local current = vim.api.nvim_get_current_win()
  local in_panel = current == self.panel.nav_win or current == self.panel.commit_win
  panel_mod.close(self)
  self:resize_layout()
  if in_panel then
    local target = self.last_source_win
    if not (target and vim.api.nvim_win_is_valid(target)) then
      target = self.right_win
    end
    if target and vim.api.nvim_win_is_valid(target) then
      pcall(vim.api.nvim_set_current_win, target)
    end
  end
  return true
end

-- The log a review was opened from, docked along the bottom of its tab.
function Session:show_log_dock()
  local walk = self.file_queue and self.file_queue.log_walk
  local browser = walk and walk.browser
  if not browser or browser.disposed then
    nvim.notify_info("the Git log this review came from is closed")
    return false
  end
  local log_view = require("diffbandit.util.log_view")
  local commit = walk.commits[walk.index]
  self.log_dock = log_view.dock(browser, commit and commit.hash)
  walk.dock_hidden = false
  self:resize_layout()
  return self.log_dock ~= nil
end

function Session:hide_log_dock()
  local walk = self.file_queue and self.file_queue.log_walk
  local dock = self.log_dock
  self.log_dock = nil
  if walk then
    -- Remembered as the walk steps, so the next commit opens without it.
    walk.dock_hidden = true
  end
  if not (walk and walk.browser and dock) then
    return false
  end
  local current = vim.api.nvim_get_current_win()
  local in_dock = current == dock.win or current == dock.details_win
  require("diffbandit.util.log_view").undock(walk.browser, self.tabpage)
  self:resize_layout()
  if in_dock then
    self:focus_source()
  end
  return true
end

function Session:focus_log_dock()
  local dock = self.log_dock
  if not (dock and dock.win and vim.api.nvim_win_is_valid(dock.win)) then
    if not self:show_log_dock() then
      return false
    end
    dock = self.log_dock
  end
  pcall(vim.api.nvim_set_current_win, dock.win)
  return true
end

-- Back to the diff pane last used (the right pane at first).
function Session:focus_source()
  local target = self.last_source_win
  if not (target and vim.api.nvim_win_is_valid(target)) then
    target = self.right_win
  end
  if target and vim.api.nvim_win_is_valid(target) then
    pcall(vim.api.nvim_set_current_win, target)
    return true
  end
  return false
end

--- Scroll the diff half a page ("down" or "up") without focusing it, `count`
--- times, like <C-d>/<C-u> in the pane. The pane last used (the right one by
--- default, the left when the right is empty) scrolls; the scroll lock moves
--- the other through WinScrolled. The count repeats the scroll rather than
--- going to <C-d>, which would keep it in the pane's 'scroll' option.
function Session:scroll_diff(direction, count)
  local target = self.last_source_win
  if not (target and vim.api.nvim_win_is_valid(target)) then
    target = self.right_win
  end
  if target == self.right_win and self.left_win and vim.api.nvim_win_is_valid(self.left_win)
      and self.right_buf and vim.api.nvim_buf_is_valid(self.right_buf)
      and vim.api.nvim_buf_line_count(self.right_buf) <= 1
      and vim.api.nvim_buf_get_lines(self.right_buf, 0, 1, false)[1] == "" then
    target = self.left_win
  end
  if not (target and vim.api.nvim_win_is_valid(target)) then
    return false
  end
  local key = direction == "up" and "\21" or "\4"
  local times = math.max(1, tonumber(count) or 1)
  pcall(vim.api.nvim_win_call, target, function()
    for _ = 1, times do
      pcall(vim.cmd, "normal! " .. key)
    end
  end)
  return true
end

function Session:toggle_log_dock()
  local dock = self.log_dock
  if dock and dock.win and vim.api.nvim_win_is_valid(dock.win) then
    return self:hide_log_dock()
  end
  return self:show_log_dock()
end

function Session:toggle_commit_panel()
  if self.panel
      and self.panel.visible
      and self.panel.nav_win
      and vim.api.nvim_win_is_valid(self.panel.nav_win) then
    return self:hide_commit_panel()
  end
  return self:show_commit_panel()
end

function Session:confirm_file_boundary(direction)
  local queue = self.file_queue
  if not queue then
    return false
  end

  local current = self.file_queue_index or 1
  local step = direction == "next" and 1 or -1
  local target = current + step
  local count = #(queue.entries or {})
  if target < 1 or target > count then
    self:reset_pending_file_boundary()
    local label = direction == "next" and "last" or "first"
    nvim.notify_info("already at " .. label .. " changed file")
    return true
  end

  local pending = self.pending_file_boundary
  local confirm = config_mod.section(self.config, "navigation").confirm_file_boundary ~= false
  if not confirm or (pending and pending.direction == direction and pending.file_index == current) then
    self:reset_pending_file_boundary()
    self:goto_queue_file(target, "top")
    return true
  end

  self.pending_file_boundary = {
    direction = direction,
    file_index = current,
  }

  if direction == "next" then
    nvim.notify_info("end of this file; press ]c again for next changed file")
  else
    nvim.notify_info("start of this file; press [c again for previous changed file")
  end
  return true
end

function Session:prompt_next_file()
  local navigation = self.config.navigation or {}
  local prompt = navigation.prompt_message or "Open next diff file?"

  vim.ui.select({ "Yes", "No" }, { prompt = prompt }, function(choice)
    if choice == "Yes" then
      if type(navigation.on_request_next_file) == "function" then
        local ok, err = pcall(navigation.on_request_next_file, self)
        if not ok then
          nvim.notify_error(err)
        end
      else
        nvim.notify_info("no next file handler configured")
      end
    end
  end)
end

-- Record where the cursor sits in every pane after DiffBandit placed it (a
-- jump, a file load, a document edge). While the focused pane's cursor is
-- still there, ]c/[c step from the active hunk: a pure add or delete parks
-- one pane's cursor on the line above the hunk, so the cursor alone would
-- jump to the same hunk again.
function Session:note_chunk_anchor()
  local rows = {}
  for _, win in ipairs({ self.left_win, self.right_win, self.left_num_win, self.right_num_win, self.connector_win }) do
    if win and vim.api.nvim_win_is_valid(win) then
      rows[win] = vim.api.nvim_win_get_cursor(win)[1]
    end
  end
  self.chunk_anchor = { view = self.view, rows = rows }
end

local function cursor_at_chunk_anchor(self)
  local anchor = self.chunk_anchor
  if not (anchor and anchor.view == self.view) then
    return false
  end
  local win = vim.api.nvim_get_current_win()
  local ok, cursor = pcall(vim.api.nvim_win_get_cursor, win)
  return ok and anchor.rows[win] == cursor[1]
end

-- Once the cursor has moved off the last hunk jumped to, ]c/[c go to the
-- next/previous hunk from the cursor, like Vim's own ]c/[c: [c inside a hunk
-- returns to its top first. Returns the target index (0 or #chunks + 1 when
-- there is none that way), or nil to step from the active hunk.
local function chunk_target_from_cursor(self, direction)
  if self.hunk_jump_from_active or cursor_at_chunk_anchor(self) then
    return nil
  end
  local row = actions.display_row_at_cursor(self)
  if not row then
    return nil
  end
  local chunks = self.view.chunks
  if direction == "next" then
    for index, chunk in ipairs(chunks) do
      if chunk.display_start > row then
        return index
      end
    end
    return #chunks + 1
  end
  for index = #chunks, 1, -1 do
    if chunks[index].display_start < row then
      return index
    end
  end
  return 0
end

function Session:goto_next_chunk()
  if self.image_diff and self.image_diff.active then
    self.image_diff:step_region(1)
    return
  end
  if #self.view.chunks == 0 then
    return
  end
  local target = chunk_target_from_cursor(self, "next")
  if target and target <= #self.view.chunks then
    self:goto_chunk(target)
    return
  end
  if not target and self.chunk_not_reached and actions.chunk_index_at_cursor(self) ~= self.current_chunk then
    self:goto_chunk(self.current_chunk)
    return
  end
  if target or self.current_chunk >= #self.view.chunks then
    if self:confirm_file_boundary("next") then
      return
    end
    self:prompt_next_file()
    return
  end
  self:goto_chunk(self.current_chunk + 1)
end

function Session:goto_prev_chunk()
  if self.image_diff and self.image_diff.active then
    self.image_diff:step_region(-1)
    return
  end
  if #self.view.chunks == 0 then
    return
  end
  local target = chunk_target_from_cursor(self, "prev")
  if target and target >= 1 then
    self:goto_chunk(target)
    return
  end
  if target or self.current_chunk <= 1 then
    if self:confirm_file_boundary("prev") then
      return
    end
    nvim.notify_info("already at first change")
    return
  end
  self:goto_chunk(self.current_chunk - 1)
end

local function notify_action_result(ok, err)
  if not ok and err then
    nvim.notify_info(err)
  end
  return ok, err
end

function Session:toggle_image_diff(force_on)
  if not self.image_diff then
    return false
  end
  return self.image_diff:toggle_visual(force_on)
end

function Session:set_image_mode(mode)
  if not self.image_diff then
    return false
  end
  return self.image_diff:set_mode(mode)
end

function Session:after_git_action(ok)
  -- Set by undoing an action on a file that had left the queue.
  local undo_return = self.undo_return
  self.undo_return = nil
  if not (ok and self.file_queue and (self.panel or undo_return)) then
    return
  end
  local entry = queue_host.current_entry(self)
  local path = undo_return and undo_return.path or (entry and entry.path)
  self:refresh_git_queue(path, {
    keep_loaded_file = not undo_return,
    stay_on = undo_return and entry and entry.path or nil,
    fallback_index = self.file_queue_index,
  })

  local shown = queue_host.current_entry(self)
  local on_path = shown and path and (shown.path == path or shown.old_path == path)
  if undo_return and on_path and undo_return.chunk then
    self:goto_chunk(undo_return.chunk)
  end
  if path and (undo_return or not on_path) then
    -- The pane shows another buffer now, so edits made from here count from it.
    actions.mark_undo_position(self, path)
  end
end

-- Each wrapper runs the action, notifies on failure, and refreshes the panel queue.
for method, action in pairs({
  toggle_stage_hunk = "toggle_stage",
  stage_hunk = "stage",
  unstage_hunk = "unstage",
  discard_hunk = "discard",
  apply_left_hunk = "apply_left",
  apply_right_hunk = "apply_right",
  apply_left_others = "apply_left_others",
  apply_right_others = "apply_right_others",
  apply_left_range = "apply_left_range",
  apply_right_range = "apply_right_range",
  undo_action = "undo",
}) do
  Session[method] = function(self, ...)
    self:materialize_editable_buffers()
    self:after_git_action(notify_action_result(actions[action](self, ...)))
  end
end

local function buffer_has_undo(bufnr)
  if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then
    return false
  end
  local ok, tree = pcall(vim.api.nvim_buf_call, bufnr, vim.fn.undotree)
  return ok and type(tree) == "table" and tonumber(tree.seq_cur or 0) > 0
end

local function buffer_undo_seq(bufnr)
  if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then
    return nil
  end
  local ok, tree = pcall(vim.api.nvim_buf_call, bufnr, vim.fn.undotree)
  if not (ok and type(tree) == "table") then
    return nil
  end
  return tonumber(tree.seq_cur or 0) or 0
end

function Session:undo_edit_or_action()
  local side = vim.api.nvim_get_current_buf() == self.left_buf and "left" or "right"
  local source = self[side]
  local bufnr = self[side .. "_buf"]
  if source and source.editable and vim.api.nvim_get_current_buf() == bufnr then
    local undo_seq = buffer_undo_seq(bufnr)
    local action_entry = actions.latest_undo(self)
    if action_entry
        and undo_seq ~= nil
        and action_entry.right_undo_seq == undo_seq
        and action_entry.right_undo_buf == self.right_buf then
      self:undo_action()
      return
    end
    if buffer_has_undo(bufnr) then
      local before_tick = vim.api.nvim_buf_get_changedtick(bufnr)
      local ok = pcall(vim.cmd, "silent undo")
      if ok and vim.api.nvim_buf_get_changedtick(bufnr) ~= before_tick then
        -- Record post-undo tick before re-diff so the TextChanged that follows
        -- undo is a no-op; a later real edit advances the tick and is not swallowed.
        self.suppress_editable_textchanged_ticks = self.suppress_editable_textchanged_ticks or {}
        self.suppress_editable_textchanged_ticks[side] = vim.api.nvim_buf_get_changedtick(bufnr)
        self:refresh_editable_side(side)
        return
      end
    elseif not self.file_queue then
      pcall(vim.cmd, "undo")
      return
    end
  end
  self:undo_action()
end

function Session:fold_windows()
  return { left = self.left_win, right = self.right_win }
end

function Session:fold_settings()
  local cfg = diff_fold.config(self.config)
  return {
    context = self.fold_context ~= nil and self.fold_context or cfg.context,
    min_lines = cfg.min_lines,
  }
end

function Session:apply_folds(opts)
  if self.disposed then
    return
  end
  if not self.fold_unchanged then
    self:clear_folds()
    return
  end
  local settings = self:fold_settings()
  local groups = diff_fold.compute_pairs(self.view, {
    context = settings.context,
    min_lines = settings.min_lines,
    left_count = #(self.left and self.left.lines or {}),
    right_count = #(self.right and self.right.lines or {}),
  })
  local states = diff_fold.initial_states(groups, opts)
  self.syncing_folds = true
  diff_fold.apply_window(self.left_win, groups, "left", states, {
    hide_vert = self.left and self.left.editable and self.overview_enabled,
  })
  diff_fold.apply_window(self.right_win, groups, "right", states, {
    hide_vert = self.overview_enabled,
  })
  self.fold_groups = groups
  self.fold_group_states = states
  rowmap.invalidate(self.left_win)
  rowmap.invalidate(self.right_win)
  self.syncing_folds = false
  diff_fold.watch(self, self:fold_windows())
end

function Session:clear_folds()
  if self.disposed then
    return
  end
  self.syncing_folds = true
  diff_fold.unwatch(self)
  diff_fold.clear_window(self.left_win, {
    hide_vert = self.left and self.left.editable and self.overview_enabled,
  })
  diff_fold.clear_window(self.right_win, {
    hide_vert = self.overview_enabled,
  })
  self.fold_groups = {}
  self.fold_group_states = {}
  rowmap.invalidate(self.left_win)
  rowmap.invalidate(self.right_win)
  self.syncing_folds = false
end

function Session:sync_folds_from(win)
  if self.disposed or self.syncing_folds or not self.fold_unchanged then
    return false
  end
  local side = (win == self.left_win and "left") or (win == self.right_win and "right") or nil
  if not side then
    return false
  end
  self.syncing_folds = true
  local changed, turned_off = diff_fold.sync_from_window(
    win,
    side,
    self:fold_windows(),
    self.fold_groups,
    self.fold_group_states
  )
  self.syncing_folds = false
  if turned_off then
    self:set_fold_unchanged(false)
    return true
  end
  if changed then
    rowmap.invalidate(self.left_win)
    rowmap.invalidate(self.right_win)
    self:invalidate_render_caches()
    self:render()
    self:sync_gutter_viewports()
    self:note_pane_views()
    self:render_status_headers()
    return true
  end
  return false
end

function Session:set_fold_unchanged(enabled, opts)
  if self.disposed then
    return false
  end
  opts = opts or {}
  if opts.context ~= nil then
    self.fold_context = math.max(0, math.floor(tonumber(opts.context) or 0))
  end
  local focused_win = vim.api.nvim_get_current_win()
  local anchor_win = (focused_win == self.left_win or focused_win == self.right_win) and focused_win
    or (self.last_source_win and vim.api.nvim_win_is_valid(self.last_source_win) and self.last_source_win)
    or self.right_win
  local anchor_side = anchor_win == self.left_win and "left" or "right"
  local anchor_cursor = anchor_win and vim.api.nvim_win_is_valid(anchor_win)
    and vim.api.nvim_win_get_cursor(anchor_win) or { 1, 0 }
  local left_map_before, right_map_before = self:row_maps({ stale_ok = true })
  local anchor_map_before = anchor_side == "left" and left_map_before or right_map_before
  local anchor_topline_before = anchor_win and get_win_view_topline(anchor_win) or 1
  local screen_offset = math.max(0,
    anchor_map_before:first_row(anchor_cursor[1]) - anchor_map_before:first_row(anchor_topline_before))

  self.fold_unchanged = enabled == true
  self:invalidate_render_caches()
  if self.fold_unchanged then
    session_render.ensure_source_text(self)
    self:apply_folds()
  else
    self:clear_folds()
  end

  self:precompute_connector_core_width()
  self:render()

  -- Keep both panes aligned on the anchor line at the same screen offset so
  -- toggling folds on/off does not jump the reviewer away from their spot.
  local left_map, right_map = self:row_maps()
  local anchor_line = anchor_cursor[1]
  local other_side = anchor_side == "left" and "right" or "left"
  local other_line = view_builder.counterpart_row(self.view.line_meta, anchor_side, anchor_line)
  local other_total = other_side == "left" and #(self.view.left or {}) or #(self.view.right or {})
  other_line = math.min(math.max(1, other_line), math.max(1, other_total))

  local anchor_map = anchor_side == "left" and left_map or right_map
  local other_map = anchor_side == "left" and right_map or left_map
  local anchor_topline = anchor_map:line_at_row(math.max(1, anchor_map:first_row(anchor_line) - screen_offset))
  local other_topline = other_map:line_at_row(math.max(1, other_map:first_row(other_line) - screen_offset))

  if anchor_side == "left" then
    self:set_viewport_toplines_preserve_cursors(anchor_topline, other_topline, anchor_cursor, other_line)
  else
    self:set_viewport_toplines_preserve_cursors(other_topline, anchor_topline, other_line, anchor_cursor)
  end
  if focused_win and vim.api.nvim_win_is_valid(focused_win) and focused_win ~= vim.api.nvim_get_current_win() then
    pcall(vim.api.nvim_set_current_win, focused_win)
  end
  self:render_status_headers()
  self:render_overviews()
  return true
end

function Session:toggle_fold_unchanged()
  return self:set_fold_unchanged(not self.fold_unchanged)
end

function Session:active_moved_block()
  if self.detect_moved == false or not self.moves or #self.moves == 0 then
    return nil
  end
  local idx = self.move_index
  if not idx then
    return nil
  end
  local cur_win = vim.api.nvim_get_current_win()
  if cur_win == self.left_win and vim.api.nvim_win_is_valid(self.left_win) then
    local line = vim.api.nvim_win_get_cursor(self.left_win)[1]
    if idx.left_map[line] then
      return idx.left_map[line], "left"
    end
  elseif cur_win == self.right_win and vim.api.nvim_win_is_valid(self.right_win) then
    local line = vim.api.nvim_win_get_cursor(self.right_win)[1]
    if idx.right_map[line] then
      return idx.right_map[line], "right"
    end
  end
  if self.current_chunk and self.current_chunk > 0 then
    for _, m in ipairs(self.moves) do
      if m.left_hunk == self.current_chunk then
        return m, "left"
      elseif m.right_hunk == self.current_chunk then
        return m, "right"
      end
    end
  end
  -- From Commit Panel (or before pressing ]c), fall back to the first moved block
  -- so gm / gM work immediately without requiring a separate hunk jump first.
  if cur_win ~= self.left_win and cur_win ~= self.right_win then
    return self.moves[1], "left"
  end
  return nil
end

function Session:active_move_id()
  if self.detect_moved == false or not self.moves or #self.moves == 0 then
    return nil
  end
  if self.aligned_move then
    return self.aligned_move
  end
  local m = self:active_moved_block()
  return m and m.id or nil
end

function Session:jump_moved_peer()
  local m, side = self:active_moved_block()
  if not m then
    vim.notify("DiffBandit: cursor is not on a moved block", vim.log.levels.INFO)
    return false
  end
  self.aligned_move = nil
  local target_side = side == "left" and "right" or "left"
  local target_win = target_side == "left" and self.left_win or self.right_win
  local target_line = target_side == "left" and m.left.start or m.right.start
  local target_hunk = target_side == "left" and m.left_hunk or m.right_hunk
  if not (target_win and vim.api.nvim_win_is_valid(target_win)) then
    return false
  end
  self.current_chunk = target_hunk or self.current_chunk
  pcall(vim.api.nvim_set_current_win, target_win)
  local line_count = vim.api.nvim_buf_line_count(vim.api.nvim_win_get_buf(target_win))
  local clamped = math.max(1, math.min(line_count, target_line))
  pcall(vim.api.nvim_win_set_cursor, target_win, { clamped, 0 })
  local top = math.max(1, clamped - 3)
  set_win_view_topline(target_win, top)
  self:render()
  local note = m.exact and (m.indent_only and "indent" or "exact")
    or (m.edit_count == 1 and "1 edit" or (tostring(m.edit_count) .. " edits"))
  vim.notify(string.format(
    "DiffBandit: moved #%d -> %s:%d (%s)",
    m.id, target_side == "left" and "L" or "R", clamped, note
  ), vim.log.levels.INFO)
  return true
end

function Session:toggle_align_moved()
  if self.aligned_move then
    self.aligned_move = nil
    if self.current_chunk and self.current_chunk > 0 then
      pcall(self.goto_chunk, self, self.current_chunk)
    else
      self:render()
    end
    vim.notify("DiffBandit: restored normal scroll alignment", vim.log.levels.INFO)
    return false
  end
  local m = self:active_moved_block()
  if not m then
    vim.notify("DiffBandit: cursor is not on a moved block", vim.log.levels.INFO)
    return false
  end
  self.aligned_move = m.id
  local l_top = math.max(1, m.left.start - 2)
  local r_top = math.max(1, m.right.start - 2)
  self:set_viewport_toplines_preserve_cursors(l_top, r_top, { m.left.start, 0 }, { m.right.start, 0 })
  self:render()
  local note = m.exact and (m.indent_only and "indent" or "exact")
    or (m.edit_count == 1 and "1 edit" or (tostring(m.edit_count) .. " edits"))
  vim.notify(string.format(
    "DiffBandit: aligned move #%d (L:%d <-> R:%d, %s) — gM or ]c to restore",
    m.id, m.left.start, m.right.start, note
  ), vim.log.levels.INFO)
  return true
end

function Session:set_moved_blocks(enabled)
  self.detect_moved = enabled == true
  if not self.detect_moved then
    self.aligned_move = nil
  end
  self:invalidate_render_caches()
  self:render()
  vim.notify(string.format(
    "DiffBandit: moved-block detection %s (%d moved)",
    self.detect_moved and "ON" or "OFF",
    #(self.moves or {})
  ), vim.log.levels.INFO)
  return self.detect_moved
end

function Session:toggle_moved_blocks()
  return self:set_moved_blocks(self.detect_moved == false)
end

function Session:set_structured_view(enabled)
  if not self.structured_available or not self.structured_path or not self._raw_sources then
    vim.notify("DiffBandit: structured view is not available for this file type", vim.log.levels.INFO)
    return false
  end
  self.structured_overrides = self.structured_overrides or {}
  self.structured_overrides[self.structured_path] = enabled == true
  self:replace_sources(self._raw_sources)
  if self.structured_active then
    vim.notify(
      "DiffBandit: Smart structured view (" .. (self.structured_summary or "active") .. ") — press x for raw",
      vim.log.levels.INFO
    )
  elseif enabled then
    vim.notify("DiffBandit: could not parse structured view — showing raw diff", vim.log.levels.WARN)
  else
    vim.notify("DiffBandit: raw editable diff — press x for Smart structured view", vim.log.levels.INFO)
  end
  return self.structured_active == true
end

function Session:toggle_structured_view()
  return self:set_structured_view(not self.structured_active)
end

return Session
