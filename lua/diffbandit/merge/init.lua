local diff_pair = require("diffbandit.diff.pair")
local git = require("diffbandit.git")
local vcs = require("diffbandit.vcs")
local merge_model = require("diffbandit.merge.model")
local simple_resolve = require("diffbandit.merge.simple_resolve")
local nvim = require("diffbandit.util.nvim")
local pending = require("diffbandit.util.pending")
local keymaps = require("diffbandit.util.keymaps")
local keyhelp = require("diffbandit.util.keyhelp")
local layout = require("diffbandit.util.layout")
local smooth_scroll = require("diffbandit.util.smooth_scroll")
local winbar = require("diffbandit.util.winbar")
local document = require("diffbandit.util.document")
local pair_renderer = require("diffbandit.merge.pair_renderer")
local panel_mod = require("diffbandit.panel")
local queue_host = require("diffbandit.host.queue")
local quickfix = require("diffbandit.host.quickfix")
local render_host = require("diffbandit.session.render_host")
local source_mod = require("diffbandit.util.source")
local state = require("diffbandit.state")
local text = require("diffbandit.util.text")
local ui = require("diffbandit.util.ui")
local view_builder = require("diffbandit.diff.view")
local connector_width = require("diffbandit.connector.width")
local config_mod = require("diffbandit.config")
local kitty = require("diffbandit.kitty")
local events = require("diffbandit.events")
local diff_fold = require("diffbandit.diff.fold")
local hex = require("diffbandit.util.hex")
local image_format = require("diffbandit.image.format")
local image_mod = require("diffbandit.image")

local Merge = {}
Merge.__index = Merge

local logical_buffer_lines = document.buffer_lines

local make_buffer = nvim.make_buffer
local set_win_width = nvim.set_window_width
local set_win_height = nvim.set_window_height
local set_win_view_topline = nvim.set_win_view_topline
local get_win_view_topline = nvim.get_win_view_topline
local rowmap = require("diffbandit.util.rowmap")

-- Screen-row topline of a content pane: what its gutters scroll to (equal
-- to the topline unless lines above it wrap).
local function gutter_row(win)
  return rowmap.topline_row(win, rowmap.get(win, { stale_ok = true }))
end
local get_win_width = nvim.get_window_width
local get_win_height = nvim.get_window_height
local set_win_options = nvim.set_window_options

local function source_label(path, suffix)
  return string.format("%s (%s)", path or "[conflict]", suffix)
end

local function can_use_real_result_buffer(path)
  return document.find_loaded_buffer(path) ~= nil or vim.fn.filereadable(path) == 1
end

local function lines_equal(a, b)
  if #a ~= #b then
    return false
  end
  for index = 1, #a do
    if a[index] ~= b[index] then
      return false
    end
  end
  return true
end

-- The merge writes base text into the user's real file buffer while it runs.
-- A buffer that was already open (fugitive's quickfix jump, the user's own
-- edit) is snapshotted here so an untouched merge can put it back; stacked
-- sessions on one buffer share the first snapshot, the only one holding the
-- user's text. Buffers DiffBandit loaded itself are deleted on release instead.
local result_claims = {}

local function claim_result_buffer(editable, buf)
  editable.saved_bufhidden = vim.api.nvim_get_option_value("bufhidden", { buf = buf })
  -- The session owns this buffer until released: leaving its window (a
  -- quickfix jump under 'nohidden') must neither unload it nor raise E37.
  vim.api.nvim_set_option_value("bufhidden", "hide", { buf = buf })
  if editable.created_by_diffbandit then
    return
  end
  editable.claimed = true
  local claim = result_claims[buf]
  if claim then
    claim.holders = claim.holders + 1
    return
  end
  local cursors = {}
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    cursors[win] = vim.api.nvim_win_get_cursor(win)
  end
  result_claims[buf] = {
    holders = 1,
    lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false),
    modified = vim.api.nvim_get_option_value("modified", { buf = buf }),
    cursors = cursors,
  }
end

-- Replace a whole buffer without letting marks and quickfix entries collapse
-- onto the deleted range: :lockmarks is command-scoped, so the lines travel
-- through this slot to a command run under it.
local locked_replacement

function Merge._apply_locked_replacement()
  local replacement = locked_replacement
  locked_replacement = nil
  vim.api.nvim_buf_set_lines(replacement.buf, 0, -1, false, replacement.lines)
end

local function replace_lines_keeping_marks(buf, lines)
  locked_replacement = { buf = buf, lines = lines }
  vim.cmd("lockmarks lua require('diffbandit.merge')._apply_locked_replacement()")
end

-- status (see Merge:result_status) says what the buffer holds now: only an
-- "untouched" merge goes back to the snapshot. Edits and resolved text stay.
local function release_result_buffer(editable, buf, status)
  if not editable or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local claim = editable.claimed and result_claims[buf]
  if claim then
    claim.holders = claim.holders - 1
    if claim.holders <= 0 then
      result_claims[buf] = nil
      if status == "untouched" then
        pcall(vim.api.nvim_set_option_value, "modifiable", true, { buf = buf })
        replace_lines_keeping_marks(buf, claim.lines)
        vim.api.nvim_set_option_value("modified", claim.modified, { buf = buf })
        for win, cursor in pairs(claim.cursors) do
          if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
            pcall(vim.api.nvim_win_set_cursor, win, cursor)
          end
        end
      end
    end
  elseif status == "untouched" then
    pcall(vim.api.nvim_set_option_value, "modified", false, { buf = buf })
  end
  -- Unsaved edits must survive the buffer leaving its last window.
  if status ~= "edited" and editable.saved_bufhidden then
    pcall(vim.api.nvim_set_option_value, "bufhidden", editable.saved_bufhidden, { buf = buf })
  end
  document.cleanup_created_buffer(editable, { discard_if_unchanged = true })
end

-- Per-file session state kept for a file left with unsaved edits, so coming
-- back to it (a panel selection, a quickfix jump) resumes instead of resetting
-- the result to base.
local DRAFT_FIELDS = {
  "base_lines",
  "local_lines",
  "remote_lines",
  "has_local",
  "has_remote",
  "delete_result",
  "result_lines",
  "conflicts",
  "non_conflicting",
  "local_hunks",
  "remote_hunks",
  "current_conflict",
  "line_ending_warning",
  "merge_context",
  "result_editable",
  "result_buf",
  "result_initial_lines",
  "resolved_lines",
  "simple_resolved",
}

-- A merge host decides where the three sides came from and what resolving
-- means. The git host reads index stages, writes the worktree, and runs
-- `git add`; the file host (jj/git mergetool) writes an output file only.
function Merge.git_host()
  return {
    kind = "git",
    context = function(root)
      return git.merge_context(root)
    end,
    result_path = function(root, path)
      return git.abs_path(root, path)
    end,
    resolve = function(session, value)
      local ok, write_err = git.write_worktree(session.root, session.path, value, false)
      if not ok then
        return false, write_err
      end
      local args = value == nil and { "add", "-A", "--", session.path } or { "add", "--", session.path }
      local _, add_err = git.git_output(session.root, args)
      if add_err then
        return false, add_err
      end
      return true
    end,
    after_resolve = function(session)
      session:refresh_git_queue(session.path)
    end,
  }
end

-- opts: { output, labels = { left, right, base, operation }, on_resolve(value) }
function Merge.file_host(opts)
  opts = opts or {}
  local labels = opts.labels or {}
  return {
    kind = "file",
    context = function()
      return {
        current = labels.left or "left",
        incoming = labels.right or "right",
        operation = labels.operation or "merge",
      }
    end,
    -- The output is a tool-owned temp file: always edit a scratch result.
    result_path = function()
      return nil
    end,
    resolve = function(session, value)
      if value == nil then
        return false, "this merge tool cannot delete the result; resolve to content instead"
      end
      local fd = io.open(opts.output, "wb")
      if not fd then
        return false, "unable to write " .. tostring(opts.output)
      end
      fd:write(value)
      fd:close()
      session.resolved = true
      if type(opts.on_resolve) == "function" then
        opts.on_resolve(value)
      end
      return true
    end,
  }
end

function Merge.data_from_texts(root, path, texts, config)
  local base_text = texts.base or ""
  local local_text = texts.local_text or ""
  local remote_text = texts.remote or ""
  local is_binary_image = false
  if image_format.enabled(config) then
    local l_bin = hex.is_binary(local_text) and image_format.parse_header(local_text, path, #local_text) ~= nil
    local r_bin = hex.is_binary(remote_text) and image_format.parse_header(remote_text, path, #remote_text) ~= nil
    local b_bin = hex.is_binary(base_text) and image_format.parse_header(base_text, path, #base_text) ~= nil
    is_binary_image = l_bin or r_bin or b_bin
  end
  local base_lines = is_binary_image and { "[DiffBandit: binary image conflict]" } or text.split_lines(base_text)
  local local_lines = is_binary_image and { "[DiffBandit: local binary image]" } or text.split_lines(local_text)
  local remote_lines = is_binary_image and { "[DiffBandit: remote binary image]" } or text.split_lines(remote_text)
  local conflicts, non_conflicting, local_hunks, remote_hunks =
    merge_model.build_regions(base_lines, local_lines, remote_lines, config or {})
  return {
    root = root,
    path = path,
    base_text = base_text,
    local_text = local_text,
    remote_text = remote_text,
    is_binary_image = is_binary_image,
    has_local = texts.has_local ~= false,
    has_remote = texts.has_remote ~= false,
    base_lines = base_lines,
    local_lines = local_lines,
    remote_lines = remote_lines,
    result_lines = vim.deepcopy(base_lines),
    conflicts = conflicts,
    non_conflicting = non_conflicting,
    local_hunks = local_hunks,
    remote_hunks = remote_hunks,
    line_ending_warning = is_binary_image and nil or merge_model.line_ending_warning({
      base = base_text,
      local_text = local_text,
      remote = remote_text,
    }),
  }, nil
end

function Merge.load(root, path, config)
  local stages, err = vcs.conflict_stages(root, path)
  if not stages then
    return nil, err
  end
  local data = Merge.data_from_texts(root, path, stages, config)
  data.labels = stages.labels
  return data
end

-- The backend's own merge host when it has one (jj), else git's.
function Merge.host_for_root(root)
  local backend = root and vcs.for_root(root)
  if backend and type(backend.merge_host) == "function" then
    return backend.merge_host()
  end
  return Merge.git_host()
end

local function read_file_text(path, what)
  if not path or path == "" then
    return nil, "missing " .. what .. " path"
  end
  if vim.fn.filereadable(path) ~= 1 then
    -- jj and git pass an empty/missing file for an absent side.
    return "", nil, false
  end
  local fd = io.open(path, "rb")
  if not fd then
    return nil, "unable to read " .. what .. ": " .. path
  end
  local value = fd:read("*a") or ""
  fd:close()
  return value, nil, true
end

-- File-based three-way merge (jj ui.merge-editor, git mergetool).
-- opts: { base, left, right, output, path?, labels?, on_resolve? }
function Merge.start_files(opts, config, start_opts)
  opts = opts or {}
  config = config or state.get_config()
  if not opts.output or opts.output == "" then
    return nil, "missing output path"
  end
  local texts = {}
  local err, present
  texts.base, err = read_file_text(opts.base, "base")
  if not texts.base then
    return nil, err
  end
  texts.local_text, err, present = read_file_text(opts.left, "left")
  if not texts.local_text then
    return nil, err
  end
  texts.has_local = present
  texts.remote, err, present = read_file_text(opts.right, "right")
  if not texts.remote then
    return nil, err
  end
  texts.has_remote = present
  local display_path = opts.path or vim.fn.fnamemodify(opts.output, ":t")
  local uv = vim.uv or vim.loop
  local data = Merge.data_from_texts(uv.cwd(), display_path, texts, config)
  return Merge.start(data, config, vim.tbl_extend("force", start_opts or {}, {
    host = Merge.file_host(opts),
  }))
end

function Merge.start(data, config, opts)
  opts = opts or {}
  local self = setmetatable({}, Merge)
  self.config = config or state.get_config()
  self.id = state.next_session_id()
  self.kind = "merge"
  self.ns = vim.api.nvim_create_namespace("DiffBanditMerge" .. tostring(self.id))
  self.result_left_ns = vim.api.nvim_create_namespace("DiffBanditMergeResultLeft" .. tostring(self.id))
  self.result_right_ns = vim.api.nvim_create_namespace("DiffBanditMergeResultRight" .. tostring(self.id))
  self.active_ns = vim.api.nvim_create_namespace("DiffBanditMergeActive" .. tostring(self.id))
  self.header_ns = vim.api.nvim_create_namespace("DiffBanditMergeHeader" .. tostring(self.id))
  self.root = data.root
  self.path = data.path
  self.is_binary_image = data.is_binary_image == true
  self.base_raw_bytes = data.base_text
  self.local_raw_bytes = data.local_text
  self.remote_raw_bytes = data.remote_text
  self.image_conflict_picked = nil
  self.image_conflict_bytes = nil
  self.base_lines = data.base_lines or {}
  self.local_lines = data.local_lines or {}
  self.remote_lines = data.remote_lines or {}
  self.has_local = data.has_local ~= false
  self.has_remote = data.has_remote ~= false
  self.delete_result = false
  self.result_lines = data.result_lines or vim.deepcopy(self.base_lines)
  self.conflicts = data.conflicts or {}
  self.non_conflicting = data.non_conflicting or {}
  self.local_hunks = data.local_hunks or {}
  self.remote_hunks = data.remote_hunks or {}
  self.current_conflict = #self.conflicts > 0 and 1 or 0
  -- Resolutions the magic wand wrote, by cluster key (see simple_resolve).
  self.simple_resolved = {}
  self.selected_pair_hunk = nil
  self.line_ending_warning = data.line_ending_warning
  self.host = opts.host or Merge.host_for_root(data.root)
  self.file_queue = opts.queue
  self.file_queue_index = opts.queue_index or (opts.queue and opts.queue.index)
  self.right_win = nil
  self.panel_enabled = opts.panel == true
  self.panel_initial_selection = opts.panel_initial_selection
  self.panel_message_lines = opts.panel_message_lines
  self.panel_amend = opts.panel_amend == true
  self.disposed = false
  if self.is_binary_image then
    self.image_diff = image_mod.new(self, self.config, {
      conflict_mode = true,
      on_pick = function(side)
        self:pick_image_conflict(side)
      end,
    })
  end
  -- Optional Kitty graphics connectors (one image per pair, see
  -- pair_renderer). A late "auto" probe answer or a runtime terminal error
  -- flips both pairs by rebuilding them.
  kitty.attach(self, {
    on_change = function()
      if not self.disposed then
        if self.image_diff then
          self:sync_image_conflict_sources()
          self:clear_keymaps()
          self:setup_keymaps()
        end
        self:render({ force_pair_rebuild = true })
      end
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
      for _, pair in ipairs({ self.local_result_session, self.result_remote_session }) do
        if pair then
          pair.last_viewport_render_key = nil
        end
      end
      self:render({ force_viewport = true })
    end,
  })
  -- Visibility toggles for focus mode ("local" is a Lua keyword, hence _pane
  -- suffixes). The result pane is never hideable; panel visibility is also
  -- mirrored in self.panel.visible by panel_mod.
  self.hidden = { panel = false, local_pane = false, remote_pane = false }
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
  self.status_enabled = config_mod.section(self.config, "ui", "status").enabled ~= false
  self.merge_context = self.host.context(self.root, data)
  self.connector_width = kitty.min_core_width(self)

  local ft = source_mod.detect_filetype(self.path)
  local result_path = self.host.result_path(self.root, self.path)
  if not self.is_binary_image and result_path and can_use_real_result_buffer(result_path) then
    self.result_editable = {
      target = "merge-result",
      path = document.normalize_path(result_path) or result_path,
    }
  end
  -- Pane, gutter, and header buffers must survive their windows: visibility
  -- toggles close windows without ending the session, so bufhidden="wipe"
  -- (the make_buffer default) would destroy buffers the session still owns.
  -- Merge:close deletes them explicitly.
  self.local_buf = make_buffer(source_label(self.path, "local"), self.local_lines, {
    modifiable = false,
    filetype = ft,
    bufhidden = "hide",
  })
  local result_buf, result_err
  if self.result_editable then
    result_buf, result_err = document.acquire_buffer(self.result_editable)
  end
  if result_buf then
    self.result_buf = result_buf
    vim.api.nvim_set_option_value("modifiable", true, { buf = self.result_buf })
    if ft and ft ~= "" then
      pcall(vim.api.nvim_set_option_value, "filetype", ft, { buf = self.result_buf })
    end
    claim_result_buffer(self.result_editable, self.result_buf)
    self:set_result_buffer_lines(self.result_lines, { keep_marks = true })
    self.result_editable.initial_changedtick = vim.api.nvim_buf_get_changedtick(self.result_buf)
  else
    if result_err then
      nvim.notify_warn(tostring(result_err))
    end
    self.result_editable = nil
    self.result_buf = make_buffer("diffbandit-merge-result-" .. tostring(self.id) .. ":" .. self.path, self.result_lines, {
      buftype = "acwrite",
      modifiable = true,
      filetype = ft,
    })
  end
  self.drafts = {}
  self.result_initial_lines = logical_buffer_lines(self.result_buf)
  self.resolved_lines = nil
  self.remote_buf = make_buffer(source_label(self.path, "remote"), self.remote_lines, {
    modifiable = false,
    filetype = ft,
    bufhidden = "hide",
  })
  local function make_gutter_buffer()
    local buf = make_buffer(nil, {}, { modifiable = false, bufhidden = "hide" })
    smooth_scroll.disable_chrome(buf)
    return buf
  end
  self.local_num_buf = make_gutter_buffer()
  self.local_result_connector_buf = make_gutter_buffer()
  self.result_left_num_buf = make_gutter_buffer()
  self.result_right_num_buf = make_gutter_buffer()
  self.result_remote_connector_buf = make_gutter_buffer()
  self.remote_num_buf = make_gutter_buffer()
  self.local_header_buf = self.status_enabled and make_gutter_buffer() or nil
  self.result_header_buf = self.status_enabled and make_gutter_buffer() or nil
  self.remote_header_buf = self.status_enabled and make_gutter_buffer() or nil

  nvim.open_tab()
  self.tabpage = vim.api.nvim_get_current_tabpage()
  if self.panel_enabled then
    local show_staging = config_mod.staging_enabled(self.config)
    self.panel = {
      nav_buf = make_buffer(nil, {}, { modifiable = false, bufhidden = "hide" }),
      nav_only = not show_staging,
      message_lines = self.panel_message_lines or { "" },
      amend = self.panel_amend == true,
      visible = true,
    }
    if show_staging then
      self.panel.commit_buf = make_buffer("diffbandit-commit-" .. tostring(self.id), {}, {
        buftype = "acwrite",
        bufhidden = "hide",
      })
    end
    self.panel.nav_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(self.panel.nav_win, self.panel.nav_buf)
    if self.status_enabled then
      self.local_header_win = vim.api.nvim_open_win(self.local_header_buf, false, {
        split = "right",
        win = self.panel.nav_win,
      })
    else
      self.local_win = vim.api.nvim_open_win(self.local_buf, false, {
        split = "right",
        win = self.panel.nav_win,
      })
    end
  else
    if self.status_enabled then
      self.local_header_win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(self.local_header_win, self.local_header_buf)
    else
      self.local_win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(self.local_win, self.local_buf)
    end
  end

  if self.status_enabled then
    self.local_win = vim.api.nvim_open_win(self.local_buf, false, {
      split = "below",
      win = self.local_header_win,
    })
    self.result_header_win = vim.api.nvim_open_win(self.result_header_buf, false, {
      split = "right",
      win = self.local_header_win,
    })
    self.remote_header_win = vim.api.nvim_open_win(self.remote_header_buf, false, {
      split = "right",
      win = self.result_header_win,
    })
  end

  self.result_win = vim.api.nvim_open_win(self.result_buf, false, {
    split = "right",
    win = self.local_win,
  })
  self.remote_win = vim.api.nvim_open_win(self.remote_buf, false, {
    split = "right",
    win = self.result_win,
  })

  local function open_gutter(buf, anchor_win, width)
    return layout.open_unfocusable_win(buf, anchor_win, { width = width })
  end

  local num_width = ui.digits_of(math.max(#self.local_lines, #self.result_lines, #self.remote_lines))
  self.number_width = num_width
  local num_pane_width = ui.number_pane_width(num_width)
  self.local_num_win = open_gutter(self.local_num_buf, self.local_win, num_pane_width)
  self.local_result_connector_win = open_gutter(self.local_result_connector_buf, self.local_num_win, self.connector_width)
  self.result_left_num_win = open_gutter(self.result_left_num_buf, self.local_result_connector_win, num_pane_width)
  self.result_right_num_win = open_gutter(self.result_right_num_buf, self.result_win, num_pane_width)
  self.result_remote_connector_win = open_gutter(self.result_remote_connector_buf, self.result_right_num_win, self.connector_width)
  self.remote_num_win = open_gutter(self.remote_num_buf, self.result_remote_connector_win, num_pane_width)

  self.right_win = self.result_win
  document.ensure_syntax_features(self.local_buf, ft)
  document.ensure_syntax_features(self.remote_buf, ft)
  if self.result_editable then
    document.ensure_language_features(self.result_buf, ft)
  end
  if self.panel_enabled then
    local panel_config = config_mod.section(self.config, "git", "panel")
    if not self.panel.nav_only then
      self.panel.commit_win = vim.api.nvim_open_win(self.panel.commit_buf, false, {
        split = "below",
        win = self.panel.nav_win,
        height = panel_config.commit_height or 10,
      })
    end
    set_win_width(self.panel.nav_win, panel_config.width or 42)
    set_win_width(self.panel.commit_win, panel_config.width or 42)
  end
  self:configure_windows()
  if self.image_diff then
    self:sync_image_conflict_sources()
  end
  self:setup_autocmds()
  self:setup_keymaps()
  self:render()
  if not self.is_binary_image then
    self:run_auto_resolve()
  end
  if self.panel_enabled then
    panel_mod.attach(self, {
      initial_selection = self.panel_initial_selection,
      no_initial_selection = not self.panel_initial_selection,
    })
  end
  if self.panel_enabled and self.panel and self.panel.nav_win then
    vim.api.nvim_set_current_win(self.panel.nav_win)
  else
    vim.api.nvim_set_current_win(self.result_win)
  end
  state.register(self)
  events.emit("DiffBanditSessionOpen", events.snapshot(self))
  return self, nil
end

function Merge.start_for_path(path, opts, config)
  opts = opts or {}
  config = config or state.get_config()
  local start = path or vim.api.nvim_buf_get_name(0) or vim.loop.cwd()
  local root, root_err = vcs.find_root(start)
  if not root then
    return nil, root_err
  end
  local rel = vcs.relpath(root, path or git.current_file())
  if not rel or rel == "" then
    return nil, "no conflict path provided"
  end
  local data, data_err = Merge.load(root, rel, config)
  if not data then
    return nil, data_err
  end
  return Merge.start(data, config, opts)
end

-- The windows whose rows line up under a winbar (see util/winbar).
function Merge:winbar_spec()
  return {
    content = { self.local_win, self.result_win, self.remote_win },
    gutters = {
      self.local_num_win,
      self.local_result_connector_win,
      self.result_left_num_win,
      self.result_right_num_win,
      self.result_remote_connector_win,
      self.remote_num_win,
    },
    headers = { self.local_header_win, self.result_header_win, self.remote_header_win },
  }
end

-- Window options and widths. Options are per (window, buffer) and are the
-- user's to change afterwards (':set wrap' in a pane), so they are applied
-- only when windows open or buffers swap in; re-renders and foreign splits
-- re-run layout_windows alone.
function Merge:configure_windows()
  self:apply_window_options()
  self:layout_windows()
end

function Merge:apply_window_options()
  for _, win in ipairs({ self.local_win, self.result_win, self.remote_win }) do
    if win and vim.api.nvim_win_is_valid(win) then
      local is_result = win == self.result_win
      set_win_options(win, layout.win_opts.source(nil, {
        signcolumn = is_result and "auto" or "no",
        foldcolumn = "0",
      }))
    end
  end
  -- The separators between each number pane and its connector core are
  -- bridged by the connector renderer, not drawn.
  local bridged = {
    [self.local_num_win or -1] = true,
    [self.local_result_connector_win or -1] = true,
    [self.result_right_num_win or -1] = true,
    [self.result_remote_connector_win or -1] = true,
  }
  for _, win in ipairs({
    self.local_num_win,
    self.local_result_connector_win,
    self.result_left_num_win,
    self.result_right_num_win,
    self.result_remote_connector_win,
    self.remote_num_win,
  }) do
    if win and vim.api.nvim_win_is_valid(win) then
      set_win_options(win, layout.win_opts.gutter(nil, bridged[win] == true))
    end
  end
  for _, win in ipairs({ self.local_header_win, self.result_header_win, self.remote_header_win }) do
    if win and vim.api.nvim_win_is_valid(win) then
      set_win_options(win, layout.win_opts.header())
    end
  end
  if self.panel then
    local is_review = self.panel.mode == "review"
      or (((self.file_queue or {}).opts or {}).read_only == true)
    if self.panel.nav_win and vim.api.nvim_win_is_valid(self.panel.nav_win) then
      set_win_options(self.panel.nav_win, layout.win_opts.panel())
    end
    if self.panel.commit_win and vim.api.nvim_win_is_valid(self.panel.commit_win) then
      set_win_options(self.panel.commit_win, layout.win_opts.panel_commit(is_review))
    end
  end
end

function Merge:layout_windows()
  for _, win in ipairs({ self.local_header_win, self.result_header_win, self.remote_header_win }) do
    if win and vim.api.nvim_win_is_valid(win) then
      set_win_height(win, 1)
    end
  end
  local num_pane_width = ui.number_pane_width(self.number_width or 1)
  local core_width = self.connector_width or connector_width.minimum(self.config)
  set_win_width(self.local_num_win, num_pane_width)
  set_win_width(self.local_result_connector_win, core_width)
  set_win_width(self.result_left_num_win, num_pane_width)
  set_win_width(self.result_right_num_win, num_pane_width)
  set_win_width(self.result_remote_connector_win, core_width)
  set_win_width(self.remote_num_win, num_pane_width)
  -- Divide the columns budget among the visible content panes only; each
  -- hidden side takes its two number panes and connector with it, and the
  -- panel width only counts while the panel windows are actually open.
  local hidden = self.hidden or {}
  local local_visible = not hidden.local_pane
  local remote_visible = not hidden.remote_pane
  local visible_panes = 1 + (local_visible and 1 or 0) + (remote_visible and 1 or 0)
  local side_gutter_width = (num_pane_width * 2) + core_width
  local content_width = math.max(15, math.floor((self:owned_columns()
    - (panel_mod.is_open(self) and (config_mod.section(self.config, "git", "panel").width or 42) or 0)
    - (local_visible and side_gutter_width or 0)
    - (remote_visible and side_gutter_width or 0)) / visible_panes))
  set_win_width(self.local_win, content_width)
  set_win_width(self.result_win, content_width)
  set_win_width(self.remote_win, content_width)
  if self.status_enabled then
    set_win_width(self.local_header_win, content_width)
    set_win_width(self.result_header_win,
      content_width + (local_visible and ((num_pane_width * 2) + core_width) or 0))
    set_win_width(self.remote_header_win,
      content_width + (remote_visible and (num_pane_width + core_width) or 0))
  end
  winbar.align(self:winbar_spec())
  if self.panel then
    local panel_config = config_mod.section(self.config, "git", "panel")
    for _, win in ipairs({ self.panel.nav_win, self.panel.commit_win }) do
      if win and vim.api.nvim_win_is_valid(win) then
        set_win_width(win, panel_config.width or 42)
      end
    end
    set_win_height(self.panel.commit_win, panel_config.commit_height or 10)
  end
  self.foreign_layout_key = layout.foreign_layout_key(self.tabpage, self:owned_windows())
end

-- The content row's windows, left to right (hidden sides are nil/closed).
function Merge:body_windows()
  local wins = {}
  for _, win in ipairs({
    self.local_win or false,
    self.local_num_win or false,
    self.local_result_connector_win or false,
    self.result_left_num_win or false,
    self.result_win or false,
    self.result_right_num_win or false,
    self.result_remote_connector_win or false,
    self.remote_num_win or false,
    self.remote_win or false,
  }) do
    if win and vim.api.nvim_win_is_valid(win) then
      wins[#wins + 1] = win
    end
  end
  return wins
end

-- Split windows this merge view lays out: the content row, its headers, and
-- the attached commit panel.
function Merge:owned_windows()
  local wins = self:body_windows()
  local panel = self.panel or {}
  for _, win in ipairs({
    self.local_header_win or false,
    self.result_header_win or false,
    self.remote_header_win or false,
    panel.nav_win or false,
    panel.commit_win or false,
  }) do
    if win and vim.api.nvim_win_is_valid(win) then
      wins[#wins + 1] = win
    end
  end
  return wins
end

-- Columns the merge view occupies (content row plus the panel column), not
-- the editor width: a foreign split such as a file tree keeps its own
-- columns.
function Merge:owned_columns()
  local body = self:body_windows()
  if #body == 0 then
    return vim.o.columns
  end
  local total = #body - 1
  for _, win in ipairs(body) do
    total = total + vim.api.nvim_win_get_width(win)
  end
  local nav = self.panel and self.panel.nav_win
  if panel_mod.is_open(self) and nav and vim.api.nvim_win_is_valid(nav) then
    total = total + vim.api.nvim_win_get_width(nav) + 1
  end
  return total
end

function Merge:setup_autocmds()
  self.augroup = vim.api.nvim_create_augroup("DiffBanditMerge" .. tostring(self.id), { clear = true })
  self.last_content_win = self.result_win
  self.syncing_scroll = false
  local function semantic_target_for_gutter(win, previous)
    if win == self.local_num_win
        or win == self.local_result_connector_win
        or win == self.result_left_num_win then
      if previous == self.local_win then
        return self.result_win
      end
      if previous == self.result_win then
        return self.local_win
      end
    elseif win == self.result_right_num_win
        or win == self.result_remote_connector_win
        or win == self.remote_num_win then
      if previous == self.result_win then
        return self.remote_win
      end
      if previous == self.remote_win then
        return self.result_win
      end
    end
    return previous
  end
  vim.api.nvim_create_autocmd("BufWriteCmd", {
    group = self.augroup,
    buffer = self.result_buf,
    callback = function()
      self:resolve()
    end,
  })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = self.augroup,
    buffer = self.result_buf,
    callback = function()
      if self.result_buffer_update_depth and self.result_buffer_update_depth > 0 then
        return
      end
      self:request_render()
    end,
  })
  if self.result_editable then
    vim.api.nvim_create_autocmd("BufEnter", {
      group = self.augroup,
      buffer = self.result_buf,
      callback = function()
        if self.disposed then
          return
        end
        document.ensure_language_features(self.result_buf, source_mod.detect_filetype(self.path))
      end,
    })
  end
  local function is_merge_helper_win(win)
    return win == self.local_num_win
      or win == self.local_result_connector_win
      or win == self.result_left_num_win
      or win == self.result_right_num_win
      or win == self.result_remote_connector_win
      or win == self.remote_num_win
      or win == self.local_header_win
      or win == self.result_header_win
      or win == self.remote_header_win
  end
  vim.api.nvim_create_autocmd("WinEnter", {
    group = self.augroup,
    callback = function()
      if self.disposed then
        return
      end
      local win = vim.api.nvim_get_current_win()
      if win == self.local_win or win == self.result_win or win == self.remote_win then
        if win == self.result_win and self.result_editable then
          document.ensure_language_features(self.result_buf, source_mod.detect_filetype(self.path))
        end
        self.last_content_win = win
        return
      end
      if is_merge_helper_win(win) then
        local prev_win = vim.fn.win_getid(vim.fn.winnr("#"))
        vim.schedule(function()
          if self.disposed or vim.api.nvim_get_current_win() ~= win then
            return
          end
          local fallback = semantic_target_for_gutter(win, self.last_content_win)
          if not (fallback and vim.api.nvim_win_is_valid(fallback)) then
            fallback = self.result_win
          end
          local target = layout.redirect_helper_target(win, prev_win, is_merge_helper_win, fallback)
          if not (target and vim.api.nvim_win_is_valid(target)) then
            target = fallback
          end
          if target and vim.api.nvim_win_is_valid(target) then
            pcall(vim.api.nvim_set_current_win, target)
          end
        end)
      end
    end,
  })
  -- LSP configs commonly install buffer-local diagnostic maps ([d/]d) from
  -- LspAttach handlers; those fire after the merge claimed the real result
  -- buffer and would shadow the document-navigation maps. Re-assert ours
  -- after the handlers have run. BufEnter covers queue hops that swap the
  -- result/source buffers under plugins that bind from a scheduled attach.
  local function reassert_merge_maps(args)
    if self.disposed then
      return
    end
    if args.buf == self.local_buf or args.buf == self.result_buf or args.buf == self.remote_buf then
      keymaps.reassert_later(self, { args.buf })
    end
  end
  vim.api.nvim_create_autocmd("LspAttach", {
    group = self.augroup,
    callback = reassert_merge_maps,
  })
  vim.api.nvim_create_autocmd("BufEnter", {
    group = self.augroup,
    callback = reassert_merge_maps,
  })
  -- Breadcrumb plugins set a pane's winbar lazily; keep the gutters on the
  -- same bar row.
  winbar.watch(self, function()
    return self:winbar_spec()
  end, function()
    self:sync_gutter_viewports()
    self:render()
  end)
  -- Wrapped heights follow pane width and wrap-related options; the view
  -- key carries each pane's row-map version, so a render picks them up.
  vim.api.nvim_create_autocmd("OptionSet", {
    group = self.augroup,
    pattern = rowmap.HEIGHT_OPTIONS,
    callback = function()
      if not self.disposed then
        self:request_render()
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
    group = self.augroup,
    callback = function()
      if self.disposed then
        return
      end
      -- A foreign split (file tree, quickfix, …) opening or closing, or the
      -- editor resizing, hands columns to an adjacent merge window; lay the
      -- widths out again (see Session's handler).
      ui.schedule_once(self, "foreign_layout_scheduled", function()
        if vim.api.nvim_get_current_tabpage() == self.tabpage
            and layout.foreign_layout_key(self.tabpage, self:owned_windows()) ~= self.foreign_layout_key then
          self:layout_windows()
        end
      end, 0)
      self:request_render()
    end,
  })
  -- The three content panes scroll independently (no scroll lock yet);
  -- DiffBandit owns gutter synchronization, so gutters and headers stay out
  -- of a user's 'scrollbind'.
  local function is_gutter_win(win)
    return win == self.local_num_win
      or win == self.local_result_connector_win
      or win == self.result_left_num_win
      or win == self.result_right_num_win
      or win == self.result_remote_connector_win
      or win == self.remote_num_win
  end
  layout.keep_helpers_unbound(self.augroup, function(win)
    return is_gutter_win(win)
      or win == self.local_header_win
      or win == self.result_header_win
      or win == self.remote_header_win
  end)
  vim.api.nvim_create_autocmd("WinScrolled", {
    group = self.augroup,
    callback = function(event)
      if self.disposed or self.syncing_scroll then
        return
      end
      -- Any window in the event, not only <amatch> (its first): one scroll
      -- moves every 'scrollbind' window at once.
      for _, win in ipairs(nvim.scrolled_wins(event)) do
        if win == self.local_win
            or win == self.result_win
            or win == self.remote_win
            or is_gutter_win(win) then
          self:sync_gutter_viewports()
          self:request_render()
          return
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd("TabClosed", {
    group = self.augroup,
    callback = function(args)
      if tonumber(args.file) == self.tabpage then
        self:close(true)
      end
    end,
  })
  -- Quickfix entries (fugitive's) describe git index stages. File-host merges
  -- edit one tool-owned file, and jj has no index: nothing to follow.
  if self.host.kind == "git" then
    quickfix.watch(self, self.augroup, {
      panes = function()
        return self:pane_buffers()
      end,
      follow = function(entry, items, idx)
        self:follow_quickfix_entry(entry, items, idx)
      end,
    })
  end
end

-- Snap every number pane and connector window to its owning content pane's
-- topline. The result pane owns both of its sidecar number panes; each
-- connector follows its outer pane, matching set_viewports.
function Merge:sync_gutter_viewports()
  if self.disposed then
    return
  end
  self.syncing_scroll = true
  local local_topline = gutter_row(self.local_win)
  local result_topline = gutter_row(self.result_win)
  local remote_topline = gutter_row(self.remote_win)
  set_win_view_topline(self.local_num_win, local_topline)
  set_win_view_topline(self.local_result_connector_win, local_topline)
  set_win_view_topline(self.result_left_num_win, result_topline)
  set_win_view_topline(self.result_right_num_win, result_topline)
  set_win_view_topline(self.result_remote_connector_win, remote_topline)
  set_win_view_topline(self.remote_num_win, remote_topline)
  self.syncing_scroll = false
end

-- Visibility toggles: hiding closes a pane's window group (content window,
-- header, and the gutters owned by its diff pair) while every buffer, both
-- diff-pair models, and the session survive; showing recreates the splits in
-- the same order Merge.start uses. The result pane is never hideable.
local pane_window_fields = {
  local_pane = {
    "local_header_win",
    "local_win",
    "local_num_win",
    "local_result_connector_win",
    "result_left_num_win",
  },
  remote_pane = {
    "remote_header_win",
    "remote_win",
    "remote_num_win",
    "result_remote_connector_win",
    "result_right_num_win",
  },
}

function Merge:focus_result_if_current_in(wins)
  local current = vim.api.nvim_get_current_win()
  for _, win in ipairs(wins) do
    if win == current then
      if self.result_win and vim.api.nvim_win_is_valid(self.result_win) then
        vim.api.nvim_set_current_win(self.result_win)
      end
      return
    end
  end
end

function Merge:hide_pane(side)
  local key = side .. "_pane"
  if self.hidden[key] then
    return
  end
  local fields = pane_window_fields[key]
  local group = {}
  for _, field in ipairs(fields) do
    group[#group + 1] = self[field]
  end
  self:focus_result_if_current_in(group)
  if self.last_content_win == self[side .. "_win"] then
    self.last_content_win = self.result_win
  end
  -- The hidden side's renderer will not run again until the pane is shown;
  -- clear its highlights out of the shared result buffer so they don't go
  -- stale against future result edits.
  local session_field = side == "local" and "local_result_session" or "result_remote_session"
  local renderer = self[session_field]
  if renderer and self.result_buf and vim.api.nvim_buf_is_valid(self.result_buf) then
    for _, ns in ipairs({ renderer.ns, renderer.active_ns, renderer.path_ns }) do
      pcall(vim.api.nvim_buf_clear_namespace, self.result_buf, ns, 0, -1)
    end
  end
  self[session_field] = nil
  for _, field in ipairs(fields) do
    local win = self[field]
    if win and vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    self[field] = nil
  end
  self.hidden[key] = true
  self:configure_windows()
  self:render({ force_pair_rebuild = true })
end

function Merge:show_pane(side)
  local key = side .. "_pane"
  if not self.hidden[key] then
    return
  end
  if not (self.result_win and vim.api.nvim_win_is_valid(self.result_win)) then
    return
  end
  local num_pane_width = ui.number_pane_width(self.number_width or 1)
  local core_width = self.connector_width or connector_width.minimum(self.config)
  local function open_gutter(buf, anchor_win, width)
    return layout.open_unfocusable_win(buf, anchor_win, { width = width })
  end
  if side == "local" then
    self.local_win = vim.api.nvim_open_win(self.local_buf, false, {
      split = "left",
      win = self.result_win,
    })
    if self.status_enabled and self.result_header_win and vim.api.nvim_win_is_valid(self.result_header_win) then
      self.local_header_win = vim.api.nvim_open_win(self.local_header_buf, false, {
        split = "left",
        win = self.result_header_win,
      })
    end
    self.local_num_win = open_gutter(self.local_num_buf, self.local_win, num_pane_width)
    self.local_result_connector_win = open_gutter(self.local_result_connector_buf, self.local_num_win, core_width)
    self.result_left_num_win = open_gutter(self.result_left_num_buf, self.local_result_connector_win, num_pane_width)
  else
    self.result_right_num_win = open_gutter(self.result_right_num_buf, self.result_win, num_pane_width)
    self.result_remote_connector_win = open_gutter(self.result_remote_connector_buf, self.result_right_num_win, core_width)
    self.remote_num_win = open_gutter(self.remote_num_buf, self.result_remote_connector_win, num_pane_width)
    self.remote_win = vim.api.nvim_open_win(self.remote_buf, false, {
      split = "right",
      win = self.remote_num_win,
    })
    if self.status_enabled and self.result_header_win and vim.api.nvim_win_is_valid(self.result_header_win) then
      self.remote_header_win = vim.api.nvim_open_win(self.remote_header_buf, false, {
        split = "right",
        win = self.result_header_win,
      })
    end
  end
  self.hidden[key] = false
  self:configure_windows()
  self:render({ force_pair_rebuild = true })
  self:sync_gutter_viewports()
end

function Merge:toggle_pane(side)
  if self.hidden[side .. "_pane"] then
    self:show_pane(side)
  else
    self:hide_pane(side)
  end
end

function Merge:open_panel_windows()
  local panel_config = config_mod.section(self.config, "git", "panel")
  local width = panel_config.width or 42
  local height = panel_config.commit_height or 10
  -- The panel column spans the full tab height (including the header row),
  -- like at startup — split at the tabpage root, not inside a content row.
  local nav_win
  vim.api.nvim_win_call(self.result_win, function()
    vim.cmd("noautocmd topleft vertical split")
    nav_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(nav_win, self.panel.nav_buf)
  end)
  local commit_win
  if not self.panel.nav_only then
    commit_win = vim.api.nvim_open_win(self.panel.commit_buf, false, {
      split = "below",
      win = nav_win,
      height = height,
    })
  end
  self.panel.nav_win = nav_win
  self.panel.commit_win = commit_win
  self.panel.visible = true
  local is_review = self.panel.mode == "review"
    or (((self.file_queue or {}).opts or {}).read_only == true)
  set_win_options(nav_win, layout.win_opts.panel())
  set_win_width(nav_win, width)
  set_win_options(commit_win, layout.win_opts.panel_commit(is_review))
  set_win_width(commit_win, width)
  set_win_height(commit_win, height)
end

function Merge:toggle_panel_visibility()
  if not (self.panel_enabled and self.panel) then
    nvim.notify_info("no commit panel in this merge session")
    return
  end
  if panel_mod.is_open(self) then
    self:focus_result_if_current_in({ self.panel.nav_win, self.panel.commit_win })
    panel_mod.close(self)
    self.hidden.panel = true
  else
    self:open_panel_windows()
    self.hidden.panel = false
    panel_mod.render(self, self.file_queue_index)
  end
  self:configure_windows()
  self:render({ force_viewport = true })
end

function Merge:show_all()
  if self.panel_enabled and self.panel and not panel_mod.is_open(self) then
    self:toggle_panel_visibility()
  end
  if self.hidden.local_pane then
    self:show_pane("local")
  end
  if self.hidden.remote_pane then
    self:show_pane("remote")
  end
end

function Merge:request_render()
  local previous = self.render_timer
  self.render_timer = nil
  if previous then
    previous:stop()
    if not previous:is_closing() then
      previous:close()
    end
  end
  pending.done(self.render_timer_token)
  local delay = tonumber(config_mod.section(self.config, "ui").scroll_debounce_ms) or 16
  local timer = vim.uv and vim.uv.new_timer() or vim.loop.new_timer()
  local token = pending.begin("merge_render")
  self.render_timer = timer
  self.render_timer_token = token
  timer:start(delay, 0, function()
    timer:stop()
    if not timer:is_closing() then
      timer:close()
    end
    vim.schedule(function()
      pending.done(token)
      if self.render_timer == timer then
        self.render_timer = nil
      end
      if not self.disposed then
        self:render()
      end
    end)
  end)
end

function Merge:render_view_key(result_tick)
  return table.concat({
    tostring(result_tick or (self.result_buf and vim.api.nvim_buf_get_changedtick(self.result_buf)) or 0),
    tostring(get_win_view_topline(self.local_win)),
    tostring(get_win_view_topline(self.result_win)),
    tostring(get_win_view_topline(self.remote_win)),
    -- Wrapped-row geometry (rebuilt maps mean new gutter rows).
    rowmap.version_of(self.local_win),
    rowmap.version_of(self.result_win),
    rowmap.version_of(self.remote_win),
    tostring(get_win_width(self.local_win)),
    tostring(get_win_width(self.result_win)),
    tostring(get_win_width(self.remote_win)),
    tostring(get_win_width(self.local_result_connector_win)),
    tostring(get_win_width(self.result_remote_connector_win)),
    tostring(get_win_height(self.local_win)),
    tostring(get_win_height(self.result_win)),
    tostring(get_win_height(self.remote_win)),
    tostring(self.connector_width or 0),
    -- Hidden windows report width/topline as 0/1, which can collide with a
    -- narrow visible layout — key visibility explicitly.
    tostring((self.hidden or {}).local_pane or false),
    tostring((self.hidden or {}).remote_pane or false),
    tostring(panel_mod.is_open(self)),
  }, ":")
end

-- opts.keep_marks: the text is being swapped in rather than edited (see
-- replace_lines_keeping_marks).
function Merge:set_result_buffer_lines(lines, opts)
  self.result_buffer_update_depth = (self.result_buffer_update_depth or 0) + 1
  local ok, err
  if opts and opts.keep_marks then
    ok, err = pcall(replace_lines_keeping_marks, self.result_buf, lines or {})
  else
    ok, err = pcall(vim.api.nvim_buf_set_lines, self.result_buf, 0, -1, false, lines or {})
  end
  self.result_buffer_update_depth = math.max(0, (self.result_buffer_update_depth or 1) - 1)
  if not ok then
    error(err)
  end
end

function Merge:set_buffer_keymap(mode, buf, lhs, rhs, opts)
  keymaps.set(self, mode, buf, lhs, rhs, opts)
end

function Merge:clear_keymaps()
  keymaps.clear(self)
end

function Merge:setup_keymaps()
  local keys = config_mod.section(self.config, "merge", "keys")
  local document_keys = config_mod.section(self.config, "navigation", "document_keys")
  local help_key = config_mod.section(self.config, "navigation").help_key
  local fold_cfg = diff_fold.config(self.config)
  -- section/desc label the mapping for the help window (util/keyhelp).
  local function map(buf, lhs, rhs, section, desc)
    self:set_buffer_keymap("n", buf, lhs, rhs,
      keyhelp.opts(buf, section, desc, { nowait = true, noremap = true, silent = true }))
  end
  for _, buf in ipairs({ self.local_buf, self.result_buf, self.remote_buf }) do
    map(buf, help_key, function() self:show_key_help() end, "General", "Show this key help")
    map(buf, keys.close, function() self:close() end, "General", "Close this view")
    map(buf, keys.next_conflict, function() self:goto_next_hunk() end, "Merge", "Next conflict")
    map(buf, keys.prev_conflict, function() self:goto_prev_hunk() end, "Merge", "Previous conflict")
    map(buf, keys.accept_local, function() self:accept("local") end, "Merge", "Accept local (ours) into the result")
    map(buf, keys.accept_remote, function() self:accept("remote") end, "Merge", "Accept remote (theirs) into the result")
    map(buf, keys.accept_both, function() self:accept("both") end, "Merge", "Accept both, local then remote")
    map(buf, keys.apply_non_conflicting, function() self:apply_non_conflicting() end,
      "Merge", "Apply every non-conflicting change")
    map(buf, keys.resolve_simple, function() self:resolve_simple_conflicts() end,
      "Merge", "Resolve the conflict at the cursor if it is simple")
    map(buf, keys.resolve_all_simple, function() self:resolve_simple_conflicts({ all = true }) end,
      "Merge", "Resolve every simple conflict in the file")
    map(buf, keys.focus_panel, function() self:focus_commit_panel_for_current_file() end,
      "Panel", "Open or focus the commit panel")
    map(buf, document_keys.top, function() self:goto_document_edge("top") end,
      "Navigation", "Align the panes to the top")
    map(buf, document_keys.bottom, function() self:goto_document_edge("bottom") end,
      "Navigation", "Align the panes to the bottom")
    map(buf, keys.snap, function() self:snap_to_cursor() end,
      "Navigation", "Line up the other panes with the cursor line")
  end
  -- Visibility toggles also work from the panel buffers, so the panel can be
  -- hidden while focused in it and panes re-shown from anywhere.
  local toggle_bufs = { self.local_buf, self.result_buf, self.remote_buf }
  if self.panel then
    toggle_bufs[#toggle_bufs + 1] = self.panel.nav_buf
    toggle_bufs[#toggle_bufs + 1] = self.panel.commit_buf
  end
  for _, buf in ipairs(toggle_bufs) do
    if buf and vim.api.nvim_buf_is_valid(buf) then
      map(buf, keys.toggle_panel, function() self:toggle_panel_visibility() end,
        "Layout", "Show or hide the commit panel")
      map(buf, keys.toggle_local, function() self:toggle_pane("local") end,
        "Layout", "Show or hide the local (left) pane")
      map(buf, keys.toggle_remote, function() self:toggle_pane("remote") end,
        "Layout", "Show or hide the remote (right) pane")
      map(buf, keys.show_all, function() self:show_all() end,
        "Layout", "Show every hidden pane and the panel")
      if fold_cfg.toggle_key then
        map(buf, fold_cfg.toggle_key, function() self:toggle_fold_unchanged() end,
          "View", "Toggle folding unchanged lines")
      end
    end
  end
  -- Synchronously mirror native fold commands across all three merge panes
  -- when unchanged-line folding is active.
  local fold_map_opts = { nowait = true, noremap = true, silent = true }
  local fold_keys = {
    { "za", "Toggle the unchanged-line fold under the cursor (all panes)" },
    { "zo", "Open the unchanged-line fold under the cursor (all panes)" },
    { "zc", "Close the unchanged-line fold under the cursor (all panes)" },
    { "zO", "Open all folds under the cursor (all panes)" },
    { "zC", "Close all folds under the cursor (all panes)" },
    { "zR", "Open all unchanged-line folds (all panes)" },
    { "zM", "Close all unchanged-line folds (all panes)" },
  }
  for _, buf in ipairs({ self.local_buf, self.result_buf, self.remote_buf }) do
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
      end, keyhelp.opts(buf, "Folding", desc, fold_map_opts))
    end
  end
  if self.image_diff then
    self.image_diff:bind_keymaps({ self.local_buf, self.result_buf, self.remote_buf }, function(mode, buf, lhs, rhs, map_opts)
      self:set_buffer_keymap(mode, buf, lhs, rhs, map_opts)
    end)
    if self.panel and self.panel.nav_buf then
      self.image_diff:sync_panel_keymaps(self.panel.nav_buf)
    end
  end
  keymaps.reassert_later(self, { self.local_buf, self.result_buf, self.remote_buf })
end

function Merge:show_key_help()
  keyhelp.open(vim.api.nvim_get_current_buf(), {
    title = "Merge",
    notes = {
      {
        title = "Result",
        rows = {
          { keys = ":w", desc = "Write the result and mark the file resolved" },
        },
      },
    },
    help_key = config_mod.section(self.config, "navigation").help_key,
    close_key = config_mod.close_key(self.config, config_mod.section(self.config, "merge", "keys").close) or false,
  })
end

function Merge:status_text()
  local conflict_text
  if #self.conflicts == 0 then
    conflict_text = "no conflicts"
  elseif self.current_conflict > 0 then
    conflict_text = string.format("conflict %d/%d", self.current_conflict, #self.conflicts)
  else
    conflict_text = string.format("%d conflicts", #self.conflicts)
  end
  local auto_resolved = self:auto_resolved_count()
  if auto_resolved > 0 then
    conflict_text = conflict_text .. string.format("  %d auto-resolved", auto_resolved)
  end
  if self.line_ending_warning and config_mod.section(self.config, "merge", "line_endings").warn ~= false then
    conflict_text = conflict_text .. "  " .. self.line_ending_warning
  end
  if self.fold_unchanged then
    conflict_text = conflict_text .. "  folded"
  end
  return conflict_text
end

local function modified_text(buf)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return "unknown"
  end
  return vim.api.nvim_get_option_value("modified", { buf = buf }) and "modified" or "saved"
end

function Merge:build_status_lines()
  local context = self.merge_context or {}
  local local_label = context.current or "current"
  local remote_label = context.incoming or "incoming"
  local operation = context.operation or "merge"
  local result_parts = {
    "merge result",
    self:status_text(),
    modified_text(self.result_buf),
  }
  return {
    left = table.concat({ "local/current", local_label, self.path or "" }, "  "),
    result = table.concat(result_parts, "  "),
    result_action = self:selection_summary(),
    remote = table.concat({ "remote/incoming", operation .. " " .. remote_label, self.path or "" }, "  "),
  }
end

function Merge:render_headers()
  if not self.status_enabled then
    return
  end
  -- Hidden panes take their header window with them; render whichever
  -- headers still have a live window.
  local function header_width(win)
    return win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_width(win) or nil
  end
  local local_width = header_width(self.local_header_win)
  local result_width = header_width(self.result_header_win)
  local remote_width = header_width(self.remote_header_win)
  if not (local_width or result_width or remote_width) then
    return
  end
  local lines = self:build_status_lines()
  self.status_lines = {
    left = lines.left,
    center = lines.result,
    right = lines.remote,
  }
  if local_width then
    ui.set_header_line(self.local_header_buf, self.header_ns, lines.left, local_width)
  end
  if result_width then
    ui.set_header_line_with_right(
      self.result_header_buf,
      self.header_ns,
      lines.result,
      lines.result_action,
      result_width
    )
  end
  if remote_width then
    ui.set_header_line_with_right(
      self.remote_header_buf,
      self.header_ns,
      lines.remote,
      keyhelp.hint(config_mod.section(self.config, "navigation").help_key),
      remote_width
    )
  end
end

local function clear_range_hl(buf, ns, start_row, count)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return
  end
  count = math.max(0, count or 0)
  if count == 0 then
    return
  end
  start_row = math.max(1, start_row or 1)
  local finish_row = math.min(vim.api.nvim_buf_line_count(buf), start_row + count - 1)
  if finish_row >= start_row then
    vim.api.nvim_buf_clear_namespace(buf, ns, start_row - 1, finish_row)
  end
end

local function anchor_row_for_zero_range(buf, start_row)
  local line_count = 1
  if buf and vim.api.nvim_buf_is_valid(buf) then
    line_count = math.max(1, vim.api.nvim_buf_line_count(buf))
  end
  return math.max(0, math.min(line_count - 1, (start_row or 1) - 1))
end

local function set_zero_range_marker(buf, ns, row, col, hl, text)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return
  end
  local opts = {
    virt_text = { { text or " ", hl } },
    priority = 9000,
  }
  if (col or 0) > 0 then
    opts.virt_text_win_col = col
  else
    opts.virt_text_pos = "overlay"
  end
  pcall(vim.api.nvim_buf_set_extmark, buf, ns, row, 0, opts)
end

local function set_zero_range_top_line(buf, ns, row, width, hl)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return
  end
  width = math.max(1, width or 1)
  pcall(vim.api.nvim_buf_set_extmark, buf, ns, row, 0, {
    virt_text = { { string.rep("▔", width), hl } },
    virt_text_pos = "overlay",
    priority = 8990,
  })
end

local function result_count_for_render(region, result_lines)
  if #(result_lines or {}) == 0 then
    return 0
  end
  return math.max(0, (region or {}).result_count or 0)
end

local function source_for_pair(lines, path, label, filetype, metadata)
  local source = source_mod.from_lines(lines or {}, path, label, metadata)
  source.filetype = filetype
  return source
end

function Merge:render_zero_range_delete_overlay(row, sides)
  sides = sides or {}
  local hidden = self.hidden or {}
  sides = {
    left = sides.left and not hidden.local_pane or false,
    right = sides.right and not hidden.remote_pane or false,
  }
  row = math.max(0, row or 0)
  local number_pane_width = ui.number_pane_width(self.number_width or 1)
  local connector_width = math.max(1, self.connector_width or 1)
  local result_width = self.result_win and vim.api.nvim_win_is_valid(self.result_win)
    and vim.api.nvim_win_get_width(self.result_win)
    or 1

  set_zero_range_top_line(
    self.result_buf,
    self.active_ns,
    row,
    result_width,
    "DiffBanditConnectorExpansionDelete"
  )

  if sides.left then
    set_zero_range_top_line(
      self.local_result_connector_buf,
      self.active_ns,
      row,
      connector_width,
      "DiffBanditConnectorExpansionDelete"
    )
    set_zero_range_marker(
      self.local_num_buf,
      self.active_ns,
      row,
      number_pane_width - 1,
      "DiffBanditConnectorExpansionDelete",
      render_host.map_display_glyph("◤", {
        cell_wedges = render_host.cell_wedges_enabled(self.config),
      })
    )
  end

  if sides.right then
    set_zero_range_top_line(
      self.result_remote_connector_buf,
      self.active_ns,
      row,
      connector_width,
      "DiffBanditConnectorExpansionDelete"
    )
    set_zero_range_marker(
      self.remote_num_buf,
      self.active_ns,
      row,
      0,
      "DiffBanditConnectorExpansionDelete",
      render_host.map_display_glyph("◥", {
        cell_wedges = render_host.cell_wedges_enabled(self.config),
      })
    )
  end
end

function Merge:render_pair_zero_delete_overlays()
  -- Only meaningful while the result document is empty. Once the result has
  -- content, the pair renderers already mark zero-range deletes with their
  -- standard delete routes (outer-row wedges plus the origin underline on the
  -- result boundary row), and a full-width ▔ overlay would sit on top of — and
  -- hide — a real result row.
  if #(self.result_lines or {}) > 0 then
    return
  end
  for _, hunk in ipairs(((self.local_result_pair or {}).hunks) or {}) do
    if hunk.type == "delete" and hunk.right.count == 0 and hunk.left.count > 0 and hunk.left.start == 1 then
      self:render_zero_range_delete_overlay(anchor_row_for_zero_range(self.result_buf, hunk.right.start), {
        left = true,
      })
    end
  end
  for _, hunk in ipairs(((self.result_remote_pair or {}).hunks) or {}) do
    if hunk.type == "delete" and hunk.right.count == 0 and hunk.left.count > 0 and hunk.left.start == 1 then
      self:render_zero_range_delete_overlay(anchor_row_for_zero_range(self.result_buf, hunk.right.start), {
        right = true,
      })
    end
  end
end

function Merge:clear_merge_overlays()
  for _, buf in ipairs({
    self.result_buf,
    self.local_num_buf,
    self.remote_num_buf,
    self.result_left_num_buf,
    self.result_right_num_buf,
    self.local_result_connector_buf,
    self.result_remote_connector_buf,
  }) do
    if buf and vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_clear_namespace(buf, self.active_ns, 0, -1)
    end
  end
end

function Merge:render_merge_overlays()
  self:clear_merge_overlays()
  for _, region in ipairs(self.conflicts or {}) do
    local render_count = result_count_for_render(region, self.result_lines)
    if render_count > 0 then
      clear_range_hl(self.result_buf, self.active_ns, region.result_start, render_count)
    elseif #(self.result_lines or {}) == 0 then
      -- Zero-range regions inside a non-empty result are covered by the pair
      -- renderers' delete routes; the ▔ overlay is reserved for the empty
      -- result document, where there is no content row it could obscure.
      local row = anchor_row_for_zero_range(self.result_buf, region.result_start)
      self:render_zero_range_delete_overlay(row, {
        left = true,
        right = true,
      })
    end
  end
  self:render_pair_zero_delete_overlays()
end

function Merge:render(opts)
  opts = opts or {}
  if self.image_diff and self.image_diff.active then
    self:render_headers()
    self.image_diff:render()
    return true
  end
  local result_tick = self.result_buf and vim.api.nvim_buf_get_changedtick(self.result_buf) or 0
  local next_result_lines = logical_buffer_lines(self.result_buf)
  -- Ticks alone cannot key reuse: switching merge files replaces the result
  -- buffer, and a fresh buffer's changedtick easily collides with the
  -- recorded one while the pair sessions still hold the deleted buffer.
  -- A hidden side keeps its pair model but has no renderer session; only
  -- visible sides need one for the fast path.
  local local_visible = not (self.hidden or {}).local_pane
  local remote_visible = not (self.hidden or {}).remote_pane
  local can_reuse_pairs = not opts.force_pair_rebuild
    and (not local_visible or self.local_result_session)
    and (not remote_visible or self.result_remote_session)
    and self.local_result_pair
    and self.result_remote_pair
    and self.rendered_result_buf == self.result_buf
    and self.rendered_result_tick == result_tick

  if can_reuse_pairs then
    local view_key = self:render_view_key(result_tick)
    -- row_space_dirty: a pair's paint re-wrapped a pane (render_host
    -- row_space_shifted); the key already holds the re-measured maps.
    if self.rendered_view_key ~= view_key or opts.force_viewport == true or self.row_space_dirty then
      self.row_space_dirty = false
      self.result_lines = next_result_lines
      self:rerender_pair_viewports()
      self:render_merge_overlays()
      self.rendered_view_key = self:render_view_key(result_tick)
    end
    self:render_headers()
    return true
  end

  local preserved_open_intervals = nil
  local preserved_cursor_line = nil
  if self.fold_unchanged and self.rendered_result_buf == self.result_buf and #(self.fold_groups or {}) > 0 then
    preserved_open_intervals = diff_fold.capture_open_intervals(self.result_win, self.fold_groups, "result")
    if self.result_win and vim.api.nvim_win_is_valid(self.result_win) then
      local ok_cur, cur = pcall(vim.api.nvim_win_get_cursor, self.result_win)
      preserved_cursor_line = ok_cur and cur and cur[1] or nil
    end
  end

  self.row_space_dirty = false
  self.result_lines = next_result_lines
  self.number_width = ui.digits_of(math.max(#self.local_lines, #self.result_lines, #self.remote_lines))
  local left_pair, left_err = diff_pair.build(self.local_lines, self.result_lines, self.config)
  local right_pair, right_err = diff_pair.build(self.remote_lines, self.result_lines, self.config)
  if not left_pair or not right_pair then
    nvim.notify_error(tostring(left_err or right_err or "unable to render merge"))
    return
  end
  self.local_result_pair = left_pair
  self.result_remote_pair = right_pair

  if self.fold_unchanged then
    local fold_opts
    if preserved_open_intervals or preserved_cursor_line then
      fold_opts = {
        side = "result",
        open_intervals = preserved_open_intervals,
        keep_unfolded_line = preserved_cursor_line,
      }
    end
    self:apply_folds(fold_opts)
  elseif #(self.fold_groups or {}) > 0 then
    self:clear_folds()
  end

  local ft = source_mod.detect_filetype(self.path)
  local local_source = source_for_pair(self.local_lines, self.path, source_label(self.path, "local"), ft, {
    display_number_width = self.number_width,
    empty_reason = self.has_local and nil or "Deleted file",
    git_state = self.has_local and "present" or "deleted",
    git_target = self.has_local and "merge-local" or "absent",
    git_ref = "local/current",
    git_relpath = self.path,
  })
  local result_source_left = source_for_pair(self.result_lines, self.path, source_label(self.path, "result"), ft, {
    display_number_width = self.number_width,
    git_target = "merge-result",
    git_ref = "merge result",
    git_relpath = self.path,
  })
  local result_source_right = source_for_pair(self.result_lines, self.path, source_label(self.path, "result"), ft, {
    display_number_width = self.number_width,
    git_target = "merge-result",
    git_ref = "merge result",
    git_relpath = self.path,
  })
  local remote_source = source_for_pair(self.remote_lines, self.path, source_label(self.path, "remote"), ft, {
    display_number_width = self.number_width,
    empty_reason = self.has_remote and nil or "Deleted file",
    git_state = self.has_remote and "present" or "deleted",
    git_target = self.has_remote and "merge-remote" or "absent",
    git_ref = "remote/incoming",
    git_relpath = self.path,
  })

  local local_result = local_visible and pair_renderer.from_pair(self, "LocalResult", left_pair, local_source, result_source_left, {
    left = self.local_buf,
    left_num = self.local_num_buf,
    connector = self.local_result_connector_buf,
    right_num = self.result_left_num_buf,
    right = self.result_buf,
  }, {
    left = self.local_win,
    left_num = self.local_num_win,
    connector = self.local_result_connector_win,
    right_num = self.result_left_num_win,
    right = self.result_win,
  }, {
    preserve_left_buffer_lines = true,
    preserve_right_buffer_lines = true,
    suppress_right_context_highlights = true,
    shared_result_right = true,
  }) or nil

  local result_remote = remote_visible and pair_renderer.from_pair(self, "RemoteResult", right_pair, remote_source, result_source_right, {
    left = self.remote_buf,
    left_num = self.remote_num_buf,
    connector = self.result_remote_connector_buf,
    right_num = self.result_right_num_buf,
    right = self.result_buf,
  }, {
    left = self.remote_win,
    left_num = self.remote_num_win,
    connector = self.result_remote_connector_win,
    right_num = self.result_right_num_win,
    right = self.result_win,
  }, {
    preserve_left_buffer_lines = true,
    preserve_right_buffer_lines = true,
    suppress_right_context_highlights = true,
    shared_result_right = true,
    mirror_connector_sides = true,
  }) or nil

  self.local_result_session = local_result
  self.result_remote_session = result_remote
  self.connector_width = math.max(
    local_result and local_result.connector_core_width or 0,
    result_remote and result_remote.connector_core_width or 0,
    kitty.min_core_width(self)
  )
  if local_result then
    local_result.connector_core_width = self.connector_width
  end
  if result_remote then
    result_remote.connector_core_width = self.connector_width
  end
  self:layout_windows()

  -- Pair construction already cleared the host latch (merge_host assigned
  -- before invalidate). Belt-and-suspenders for any residual timer gen.
  render_host.clear_idle_recovery_state(self)

  -- One shared remaining-ms bag for both pair *solves* (not one full budget
  -- each). Mint is lazy at first solver consumption; release after each plan
  -- phase freezes leftover ms so paint between pairs does not drain the
  -- sibling. Stamp the same bag before each render.
  local shared_budget = ui.route_plan_budget_share(
    config_mod.section(self.config, "ui").route_plan_budget_ms)
  if result_remote then
    result_remote.route_plan_deadline = shared_budget
    result_remote.merge_host = self
    result_remote:render()
  end
  if local_result then
    local_result.route_plan_deadline = shared_budget
    local_result.merge_host = self
    local_result:render()
  end
  pcall(vim.api.nvim_set_option_value, "modifiable", true, { buf = self.result_buf })

  self:render_merge_overlays()
  self.rendered_result_tick = result_tick
  self.rendered_result_buf = self.result_buf
  self.rendered_view_key = self:render_view_key(result_tick)
  self:render_headers()
  return true
end

function Merge:goto_conflict(index)
  if #self.conflicts == 0 then
    nvim.notify_info("no merge conflicts in this file")
    return false
  end
  index = math.max(1, math.min(index, #self.conflicts))
  self.current_conflict = index
  local region = self.conflicts[index]
  local row = math.max(1, region.result_start or 1)
  if self.result_win and vim.api.nvim_win_is_valid(self.result_win) then
    vim.api.nvim_set_current_win(self.result_win)
    pcall(vim.api.nvim_win_set_cursor, self.result_win, { row, 0 })
    pcall(vim.api.nvim_win_call, self.result_win, function()
      vim.cmd("normal! zt")
    end)
  end
  self:render()
  return true
end

function Merge:goto_next_conflict()
  if self.current_conflict <= 0 then
    return self:goto_conflict(1)
  end
  return self:goto_conflict(math.min(#self.conflicts, self.current_conflict + 1))
end

function Merge:goto_prev_conflict()
  if self.current_conflict <= 0 then
    return self:goto_conflict(1)
  end
  return self:goto_conflict(math.max(1, self.current_conflict - 1))
end

local function hunk_range_for_side(hunk, side)
  local range = side == "right" and hunk.right or hunk.left
  local start = math.max(1, range.start or 1)
  local count = math.max(0, range.count or 0)
  local finish = count > 0 and (start + count - 1) or start
  return start, finish, count
end

local function hunk_lines(lines, range)
  local result = {}
  local start = range and range.start or 1
  local count = range and range.count or 0
  for index = start, start + count - 1 do
    result[#result + 1] = lines[index] or ""
  end
  return result
end

local function range_text(hunk, side)
  local start, finish, count = hunk_range_for_side(hunk, side)
  if count == 0 then
    return "@" .. tostring(start)
  end
  if start == finish then
    return tostring(start)
  end
  return tostring(start) .. "-" .. tostring(finish)
end

function Merge:pair_context_for_side(side)
  if side == "remote" then
    return {
      side = "remote",
      pair = self.result_remote_pair,
      source_lines = self.remote_lines,
      source_win = self.remote_win,
      source_buf = self.remote_buf,
    }
  end
  return {
    side = "local",
    pair = self.local_result_pair,
    source_lines = self.local_lines,
    source_win = self.local_win,
    source_buf = self.local_buf,
  }
end

function Merge:cursor_row_for_pair(ctx)
  local win = vim.api.nvim_get_current_win()
  if win == self.result_win then
    return vim.api.nvim_win_get_cursor(self.result_win)[1], "right"
  end
  if win == ctx.source_win then
    return vim.api.nvim_win_get_cursor(ctx.source_win)[1], "left"
  end
  if self.last_content_win == self.result_win and self.result_win and vim.api.nvim_win_is_valid(self.result_win) then
    return vim.api.nvim_win_get_cursor(self.result_win)[1], "right"
  end
  if ctx.source_win and vim.api.nvim_win_is_valid(ctx.source_win) then
    return vim.api.nvim_win_get_cursor(ctx.source_win)[1], "left"
  end
  return 1, "left"
end

function Merge:all_pair_hunks()
  local grouped = {}
  local order = {}
  for _, side in ipairs({ "local", "remote" }) do
    local ctx = self:pair_context_for_side(side)
    for index, hunk in ipairs((ctx.pair and ctx.pair.hunks) or {}) do
      local result_start, _, result_count = hunk_range_for_side(hunk, "right")
      local source_start = hunk_range_for_side(hunk, "left")
      local key = tostring(result_start) .. ":" .. tostring(result_count)
      local item = grouped[key]
      if not item then
        item = {
          key = key,
          result_start = result_start,
          result_count = result_count,
          source_start = source_start,
        }
        grouped[key] = item
        order[#order + 1] = item
      else
        item.source_start = math.min(item.source_start or source_start, source_start)
      end
      item[side .. "_index"] = index
      item[side .. "_hunk"] = hunk
    end
  end
  for _, item in ipairs(order) do
    if item.local_hunk and item.remote_hunk then
      item.side = "both"
      item.index = item.local_index
      item.hunk = item.local_hunk
    elseif item.remote_hunk then
      item.side = "remote"
      item.index = item.remote_index
      item.hunk = item.remote_hunk
    else
      item.side = "local"
      item.index = item.local_index
      item.hunk = item.local_hunk
    end
  end
  table.sort(order, function(left, right)
    if left.result_start ~= right.result_start then
      return left.result_start < right.result_start
    end
    if left.source_start ~= right.source_start then
      return left.source_start < right.source_start
    end
    return (left.index or 0) < (right.index or 0)
  end)
  return order
end

function Merge:selected_item()
  local selected = self.selected_pair_hunk
  if not selected then
    return nil
  end
  if selected.key then
    for _, item in ipairs(self:all_pair_hunks()) do
      if item.key == selected.key then
        return item
      end
    end
  end
  return nil
end

function Merge:selection_summary()
  local item = self:selected_item()
  if not item then
    return ""
  end
  local result = "R" .. range_text(item.hunk, "right")
  if item.local_hunk and item.remote_hunk then
    return string.format(">> L%s  << I%s  -> %s", range_text(item.local_hunk, "left"),
      range_text(item.remote_hunk, "left"), result)
  end
  if item.remote_hunk then
    return string.format("<< I%s -> %s", range_text(item.remote_hunk, "left"), result)
  end
  return string.format(">> L%s -> %s", range_text(item.local_hunk, "left"), result)
end

function Merge:hunk_index_at_row(ctx, row, range_side)
  local hunks = (ctx.pair and ctx.pair.hunks) or {}
  for index, hunk in ipairs(hunks) do
    local start, finish = hunk_range_for_side(hunk, range_side)
    if row >= start and row <= finish then
      return index
    end
  end
  return nil
end

-- Note: view_builder.counterpart_row is the anchored generalization of this
-- scan and a candidate future replacement; this version keeps a positional
-- quirk (filler-right rows feed next_source regardless of position) that
-- align_hunk_item_viewports anchoring depends on.
function Merge:source_row_for_result_row(side, result_row)
  local ctx = self:pair_context_for_side(side)
  local view = ctx.pair and ctx.pair.view
  result_row = math.max(1, result_row or 1)
  local prior_source
  local next_source
  for _, meta in ipairs((view and view.line_meta) or {}) do
    if meta.left_index then
      if meta.right_index and meta.right_index <= result_row then
        prior_source = meta.left_index
      elseif meta.right_index and meta.right_index > result_row then
        next_source = next_source or meta.left_index
      elseif not meta.right_index and not next_source then
        next_source = meta.left_index
      end
    end
  end
  return prior_source or next_source or result_row
end

function Merge:set_viewports(local_topline, result_topline, remote_topline, opts)
  smooth_scroll.sync_scroll_wins({ self.local_win, self.result_win, self.remote_win }, function()
    set_win_view_topline(self.local_win, local_topline, opts)
    set_win_view_topline(self.result_win, result_topline, opts)
    set_win_view_topline(self.remote_win, remote_topline, opts)
  end)
  local local_row = gutter_row(self.local_win)
  local result_row = gutter_row(self.result_win)
  local remote_row = gutter_row(self.remote_win)
  set_win_view_topline(self.local_num_win, local_row, opts)
  set_win_view_topline(self.local_result_connector_win, local_row, opts)
  set_win_view_topline(self.result_left_num_win, result_row, opts)
  set_win_view_topline(self.result_right_num_win, result_row, opts)
  set_win_view_topline(self.remote_num_win, remote_row, opts)
  set_win_view_topline(self.result_remote_connector_win, remote_row, opts)
end

function Merge:rerender_pair_viewports(opts)
  opts = opts or {}
  local budget_ms = config_mod.section(self.config, "ui").route_plan_budget_ms
  -- Idle recovery widens to 2× (min 50ms) but still one shared bag across
  -- pairs — two independent bags would stack ~100ms of synchronous stall.
  local share_ms = opts.recovery and ui.route_plan_recovery_budget_ms(budget_ms) or budget_ms
  local shared_budget = ui.route_plan_budget_share(share_ms)
  if self.result_remote_session then
    self.result_remote_session.route_plan_deadline = shared_budget
    self.result_remote_session.merge_host = self
    self.result_remote_session:rerender_for_viewport()
  end
  if self.local_result_session then
    self.local_result_session.route_plan_deadline = shared_budget
    self.local_result_session.merge_host = self
    self.local_result_session:rerender_for_viewport()
  end
  pcall(vim.api.nvim_set_option_value, "modifiable", true, { buf = self.result_buf })
end

function Merge:align_hunk_item_viewports(item)
  local result_row = math.max(1, item.result_start or hunk_range_for_side(item.hunk, "right"))
  local local_anchor = item.local_hunk and hunk_range_for_side(item.local_hunk, "left")
    or self:source_row_for_result_row("local", result_row)
  local remote_anchor = item.remote_hunk and hunk_range_for_side(item.remote_hunk, "left")
    or self:source_row_for_result_row("remote", result_row)
  local navigation = self.config.navigation or {}
  local context = nvim.jump_context(navigation, { self.local_win, self.result_win, self.remote_win })

  local local_cursor = math.min(math.max(1, local_anchor or 1), math.max(1, vim.api.nvim_buf_line_count(self.local_buf)))
  local result_cursor = math.min(result_row, math.max(1, vim.api.nvim_buf_line_count(self.result_buf)))
  local remote_cursor = math.min(math.max(1, remote_anchor or 1), math.max(1, vim.api.nvim_buf_line_count(self.remote_buf)))
  local local_map = rowmap.get(self.local_win, { stale_ok = true })
  local result_map = rowmap.get(self.result_win, { stale_ok = true })
  local remote_map = rowmap.get(self.remote_win, { stale_ok = true })
  local local_topline = local_map:line_at_row(math.max(1, local_map:first_row(local_anchor or 1) - context))
  local result_topline = result_map:line_at_row(math.max(1, result_map:first_row(result_row) - context))
  local remote_topline = remote_map:line_at_row(math.max(1, remote_map:first_row(remote_anchor or 1) - context))

  self:set_viewports(local_topline, result_topline, remote_topline)
  pcall(vim.api.nvim_win_set_cursor, self.local_win, { local_cursor, 0 })
  pcall(vim.api.nvim_win_set_cursor, self.result_win, { result_cursor, 0 })
  pcall(vim.api.nvim_win_set_cursor, self.remote_win, { remote_cursor, 0 })
  -- Cursor placement honors 'scrolloff'; re-apply the aligned toplines afterwards
  -- (the context keeps them outside the margin, so they hold).
  self:set_viewports(local_topline, result_topline, remote_topline, { preserve_cursor = true })
  self:rerender_pair_viewports()
end

-- Snap the two other content panes to the row facing the cursor line in the
-- focused pane, preserving the cursor's screen offset. local<->remote pivots
-- through the shared result pane. Snap is a viewport operation, not
-- navigation — selection and conflict state stay untouched.
function Merge:snap_to_cursor()
  local focused_win = vim.api.nvim_get_current_win()
  local source_win
  if focused_win == self.local_win or focused_win == self.result_win or focused_win == self.remote_win then
    source_win = focused_win
  elseif self.last_content_win and vim.api.nvim_win_is_valid(self.last_content_win) then
    source_win = self.last_content_win
  end
  if not (source_win and vim.api.nvim_win_is_valid(source_win)) then
    return
  end

  local source_cursor = vim.api.nvim_win_get_cursor(source_win)
  local cursor_row = source_cursor[1]
  local topline = get_win_view_topline(source_win)
  local local_map = rowmap.get(self.local_win, { stale_ok = true })
  local result_map = rowmap.get(self.result_win, { stale_ok = true })
  local remote_map = rowmap.get(self.remote_win, { stale_ok = true })
  local source_map = source_win == self.local_win and local_map
    or (source_win == self.remote_win and remote_map or result_map)
  local offset = math.max(0, source_map:first_row(cursor_row) - source_map:first_row(topline))

  local local_meta = (self.local_result_pair and self.local_result_pair.view or {}).line_meta or {}
  local remote_meta = (self.result_remote_pair and self.result_remote_pair.view or {}).line_meta or {}

  -- Pair orientation: local_result_pair is left=local/right=result,
  -- result_remote_pair is left=remote/right=result.
  local local_row, result_row, remote_row
  if source_win == self.result_win then
    result_row = cursor_row
    local_row = view_builder.counterpart_row(local_meta, "right", result_row)
    remote_row = view_builder.counterpart_row(remote_meta, "right", result_row)
  elseif source_win == self.local_win then
    local_row = cursor_row
    result_row = view_builder.counterpart_row(local_meta, "left", local_row)
    remote_row = view_builder.counterpart_row(remote_meta, "right", result_row)
  else
    remote_row = cursor_row
    result_row = view_builder.counterpart_row(remote_meta, "left", remote_row)
    local_row = view_builder.counterpart_row(local_meta, "right", result_row)
  end

  local function clamp(row, buf)
    return math.min(math.max(1, row or 1), math.max(1, vim.api.nvim_buf_line_count(buf)))
  end
  local_row = clamp(local_row, self.local_buf)
  result_row = clamp(result_row, self.result_buf)
  remote_row = clamp(remote_row, self.remote_buf)

  local function topline_for(map, row)
    return map:line_at_row(math.max(1, map:first_row(row) - offset))
  end
  local local_topline = source_win == self.local_win and topline or topline_for(local_map, local_row)
  local result_topline = source_win == self.result_win and topline or topline_for(result_map, result_row)
  local remote_topline = source_win == self.remote_win and topline or topline_for(remote_map, remote_row)

  -- set_viewports parks each pane's cursor on its topline, so the focused
  -- pane's cursor must be restored to its original {row, col} afterwards.
  self:set_viewports(local_topline, result_topline, remote_topline)
  local function pane_cursor(win, row)
    if win == source_win then
      return source_cursor
    end
    return { row, 0 }
  end
  pcall(vim.api.nvim_win_set_cursor, self.local_win, pane_cursor(self.local_win, local_row))
  pcall(vim.api.nvim_win_set_cursor, self.result_win, pane_cursor(self.result_win, result_row))
  pcall(vim.api.nvim_win_set_cursor, self.remote_win, pane_cursor(self.remote_win, remote_row))
  self:set_viewports(local_topline, result_topline, remote_topline, { preserve_cursor = true })
  self:rerender_pair_viewports()
end

function Merge:goto_pair_hunk_item(item)
  if not item then
    return false
  end
  self.selected_pair_hunk = {
    key = item.key,
  }
  local target
  if vim.api.nvim_get_current_win() == self.result_win then
    target = self.result_win
  elseif item.remote_hunk and self.last_content_win == self.remote_win then
    target = self.remote_win
  elseif item.local_hunk then
    target = self.local_win
  elseif item.remote_hunk then
    target = self.remote_win
  end
  self:align_hunk_item_viewports(item)
  if target and vim.api.nvim_win_is_valid(target) then
    pcall(vim.api.nvim_set_current_win, target)
  end
  self:render_headers()
  return true
end

function Merge:goto_document_edge(edge)
  local local_count = math.max(1, vim.api.nvim_buf_line_count(self.local_buf))
  local result_count = math.max(1, vim.api.nvim_buf_line_count(self.result_buf))
  local remote_count = math.max(1, vim.api.nvim_buf_line_count(self.remote_buf))
  local local_height = self.local_win and vim.api.nvim_win_is_valid(self.local_win) and nvim.get_window_height(self.local_win) or 1
  local result_height = self.result_win and vim.api.nvim_win_is_valid(self.result_win) and nvim.get_window_height(self.result_win) or 1
  local remote_height = self.remote_win and vim.api.nvim_win_is_valid(self.remote_win) and nvim.get_window_height(self.remote_win) or 1

  local local_line = edge == "bottom" and local_count or 1
  local result_line = edge == "bottom" and result_count or 1
  local remote_line = edge == "bottom" and remote_count or 1
  local local_map = rowmap.get(self.local_win, { stale_ok = true })
  local result_map = rowmap.get(self.result_win, { stale_ok = true })
  local remote_map = rowmap.get(self.remote_win, { stale_ok = true })
  -- As in Session:goto_document_edge: keep the panes level under 'scrolloff'.
  local local_topline = edge == "bottom"
    and local_map:line_at_row(math.max(1, local_map:total_rows(local_count) - local_height + 1 + nvim.scrolloff_rows(self.local_win))) or 1
  local result_topline = edge == "bottom"
    and result_map:line_at_row(math.max(1, result_map:total_rows(result_count) - result_height + 1 + nvim.scrolloff_rows(self.result_win))) or 1
  local remote_topline = edge == "bottom"
    and remote_map:line_at_row(math.max(1, remote_map:total_rows(remote_count) - remote_height + 1 + nvim.scrolloff_rows(self.remote_win))) or 1

  self.selected_pair_hunk = {
    boundary = edge == "bottom" and "bottom" or "top",
  }
  self.current_conflict = edge == "bottom" and (#self.conflicts + 1) or 0
  pcall(vim.api.nvim_win_set_cursor, self.local_win, { local_line, 0 })
  pcall(vim.api.nvim_win_set_cursor, self.result_win, { result_line, 0 })
  pcall(vim.api.nvim_win_set_cursor, self.remote_win, { remote_line, 0 })
  self:set_viewports(local_topline, result_topline, remote_topline)
  pcall(vim.api.nvim_win_set_cursor, self.local_win, { local_line, 0 })
  pcall(vim.api.nvim_win_set_cursor, self.result_win, { result_line, 0 })
  pcall(vim.api.nvim_win_set_cursor, self.remote_win, { remote_line, 0 })
  self:set_viewports(local_topline, result_topline, remote_topline, { preserve_cursor = true })
  self:rerender_pair_viewports()
  self:render_headers()
end

function Merge:goto_pair_hunk_by_direction(direction)
  local items = self:all_pair_hunks()
  if #items == 0 then
    if #self.conflicts > 0 then
      return direction > 0 and self:goto_next_conflict() or self:goto_prev_conflict()
    end
    nvim.notify_info("no merge changes in this file")
    return false
  end

  local selected = self.selected_pair_hunk
  local selected_rank
  if selected then
    for rank, item in ipairs(items) do
      if selected.key and item.key == selected.key then
        selected_rank = rank
        break
      end
    end
  end

  local target_rank
  if selected and selected.boundary == "top" then
    target_rank = 1
  elseif selected and selected.boundary == "bottom" then
    target_rank = #items
  elseif selected_rank then
    target_rank = math.max(1, math.min(#items, selected_rank + direction))
  else
    local row = self.result_win and vim.api.nvim_win_is_valid(self.result_win) and vim.api.nvim_win_get_cursor(self.result_win)[1] or 1
    if direction > 0 then
      target_rank = #items
      for rank, item in ipairs(items) do
        if item.result_start >= row then
          target_rank = rank
          break
        end
      end
    else
      target_rank = 1
      for rank = #items, 1, -1 do
        if items[rank].result_start <= row then
          target_rank = rank
          break
        end
      end
    end
  end

  local item = items[target_rank]
  return self:goto_pair_hunk_item(item)
end

function Merge:goto_next_chunk()
  return self:goto_pair_hunk_by_direction(1)
end

function Merge:goto_prev_chunk()
  return self:goto_pair_hunk_by_direction(-1)
end

function Merge:goto_next_hunk()
  return self:goto_next_chunk()
end

function Merge:goto_prev_hunk()
  return self:goto_prev_chunk()
end

function Merge:open_merge_file(index, opts)
  opts = opts or {}
  local queue = self.file_queue
  local entry = queue and queue.entries and queue.entries[index]
  if not entry then
    return false
  end
  if entry.status ~= "U" and entry.kind ~= "unmerged" then
    self:clear_keymaps()
    return self:goto_queue_file(index, "top", opts)
  end
  local data, err = Merge.load(queue.root, entry.path, self.config)
  if not data then
    nvim.notify_error(tostring(err))
    return false
  end
  queue_host.set_index(self, index)
  return self:switch_merge_file(data, opts, index)
end

-- What the result buffer holds relative to this file's merge: "resolved" (the
-- text :w wrote), "untouched" (the text the merge started from), or "edited".
function Merge:result_status()
  if not (self.result_buf and vim.api.nvim_buf_is_valid(self.result_buf)) then
    return "gone"
  end
  local lines = logical_buffer_lines(self.result_buf)
  if self.resolved_lines and lines_equal(lines, self.resolved_lines) then
    return "resolved"
  end
  if not self.delete_result and self.result_initial_lines and lines_equal(lines, self.result_initial_lines) then
    return "untouched"
  end
  return "edited"
end

-- Show `data` (from Merge.load) in this session's panes. panel_index is the
-- file's queue index, when it has one.
function Merge:switch_merge_file(data, opts, panel_index)
  opts = opts or {}
  local old_path = self.path
  local old_status = self:result_status()
  local same_file = data.path == old_path
  if not (same_file and old_status ~= "resolved") then
    self:clear_keymaps()
    local fresh = self:load_merge_data(data, old_status)
    self:configure_windows()
    self:setup_autocmds()
    self:setup_keymaps()
    self:render({ force_pair_rebuild = true })
    -- A returning draft already carries whatever the wand did to it.
    if fresh then
      self:run_auto_resolve()
    end
  end
  if self.panel then
    panel_mod.render(self, panel_index or self.file_queue_index)
  end
  if opts.navigate_change == "prev" then
    self:goto_prev_conflict()
  elseif opts.navigate_change == "next" then
    self:goto_next_conflict()
  end
  if opts.preserve_focus and self.panel and self.panel.nav_win and vim.api.nvim_win_is_valid(self.panel.nav_win) then
    vim.api.nvim_set_current_win(self.panel.nav_win)
  end
  return true
end

function Merge:load_merge_data(data, old_status)
  local same_file = data.path == self.path
  local old_result_editable = self.result_editable
  local old_result_buf = self.result_buf
  if old_status == "edited" then
    local stash = {}
    for _, field in ipairs(DRAFT_FIELDS) do
      stash[field] = self[field]
    end
    stash.result_lines = logical_buffer_lines(old_result_buf)
    self.drafts[self.path] = stash
  end
  local draft = self.drafts[data.path]
  self.drafts[data.path] = nil
  if draft and not vim.api.nvim_buf_is_valid(draft.result_buf) then
    draft = nil
  end

  self.root = data.root
  self.path = data.path
  if draft then
    for _, field in ipairs(DRAFT_FIELDS) do
      self[field] = draft[field]
    end
  else
    self.base_lines = data.base_lines or {}
    self.local_lines = data.local_lines or {}
    self.remote_lines = data.remote_lines or {}
    self.has_local = data.has_local ~= false
    self.has_remote = data.has_remote ~= false
    self.delete_result = false
    self.result_lines = data.result_lines or vim.deepcopy(self.base_lines)
    self.conflicts = data.conflicts or {}
    self.non_conflicting = data.non_conflicting or {}
    self.local_hunks = data.local_hunks or {}
    self.remote_hunks = data.remote_hunks or {}
    self.current_conflict = #self.conflicts > 0 and 1 or 0
    self.simple_resolved = {}
    self.line_ending_warning = data.line_ending_warning
    self.merge_context = self.host.context(self.root, data)
  end
  self.auto_resolved_cache = nil

  local ft = source_mod.detect_filetype(self.path)
  -- Re-merging the file already shown keeps its buffer and claim.
  if not draft and not same_file then
    self.result_editable = nil
    local result_path = self.host.result_path(self.root, self.path)
    if result_path and can_use_real_result_buffer(result_path) then
      self.result_editable = {
        target = "merge-result",
        path = document.normalize_path(result_path) or result_path,
      }
    end
    local result_buf, result_err
    if self.result_editable then
      result_buf, result_err = document.acquire_buffer(self.result_editable)
    end
    if result_buf then
      self.result_buf = result_buf
      claim_result_buffer(self.result_editable, self.result_buf)
    else
      -- An acquire failure must still fall back to a scratch result buffer so
      -- the session never keeps rendering into the previous file's buffer.
      if result_err then
        nvim.notify_warn(tostring(result_err))
        self.result_editable = nil
      end
      self.result_buf = make_buffer("diffbandit-merge-result-" .. tostring(self.id) .. ":" .. self.path, {}, {
        buftype = "acwrite",
        modifiable = true,
        filetype = ft,
      })
    end
  end
  if old_status == "edited" and old_result_buf ~= self.result_buf then
    -- The stashed draft lives in this buffer until the session comes back.
    pcall(vim.api.nvim_set_option_value, "bufhidden", "hide", { buf = old_result_buf })
  end
  if self.result_win and vim.api.nvim_win_is_valid(self.result_win) then
    vim.api.nvim_win_set_buf(self.result_win, self.result_buf)
  end
  -- Clean up only after the window shows the new buffer: deleting a buffer
  -- that is still displayed closes its window.
  if old_result_buf ~= self.result_buf then
    self:clear_result_paint_namespaces(old_result_buf)
    if old_status ~= "edited" then
      release_result_buffer(old_result_editable, old_result_buf, old_status)
    end
  end
  -- The outer source buffers are reused across file switches; rename them so
  -- window statuslines follow the newly opened file.
  pcall(vim.api.nvim_buf_set_name, self.local_buf, source_label(self.path, "local"))
  pcall(vim.api.nvim_buf_set_name, self.remote_buf, source_label(self.path, "remote"))
  vim.api.nvim_set_option_value("modifiable", true, { buf = self.local_buf })
  vim.api.nvim_buf_set_lines(self.local_buf, 0, -1, false, self.local_lines)
  vim.api.nvim_set_option_value("modified", false, { buf = self.local_buf })
  vim.api.nvim_set_option_value("modifiable", false, { buf = self.local_buf })
  vim.api.nvim_set_option_value("modifiable", true, { buf = self.result_buf })
  if not draft then
    self:set_result_buffer_lines(self.result_lines, { keep_marks = true })
    if self.result_editable then
      self.result_editable.initial_changedtick = vim.api.nvim_buf_get_changedtick(self.result_buf)
    end
    vim.api.nvim_set_option_value("modified", false, { buf = self.result_buf })
    self.result_initial_lines = logical_buffer_lines(self.result_buf)
    self.resolved_lines = nil
  end
  vim.api.nvim_set_option_value("modifiable", true, { buf = self.remote_buf })
  vim.api.nvim_buf_set_lines(self.remote_buf, 0, -1, false, self.remote_lines)
  vim.api.nvim_set_option_value("modified", false, { buf = self.remote_buf })
  vim.api.nvim_set_option_value("modifiable", false, { buf = self.remote_buf })
  for _, buf in ipairs({ self.local_buf, self.result_buf, self.remote_buf }) do
    if ft and ft ~= "" then
      pcall(vim.api.nvim_set_option_value, "filetype", ft, { buf = buf })
    end
  end
  document.ensure_syntax_features(self.local_buf, ft)
  document.ensure_syntax_features(self.remote_buf, ft)
  if self.result_editable then
    document.ensure_language_features(self.result_buf, ft)
  end
  return draft == nil
end

-- The content and panel windows, each with the buffer it should be showing.
function Merge:pane_buffers()
  local panes = {
    { self.local_win, self.local_buf },
    { self.result_win, self.result_buf },
    { self.remote_win, self.remote_buf },
  }
  if self.panel then
    panes[#panes + 1] = { self.panel.nav_win, self.panel.nav_buf }
    panes[#panes + 1] = { self.panel.commit_win, self.panel.commit_buf }
  end
  return panes
end

function Merge:follow_quickfix_entry(entry, items, idx)
  -- Entries are per hunk: the Nth entry of a file is its Nth conflict. Their
  -- line numbers count conflict-marker lines, which the result does not have.
  local ordinal = 0
  for index = 1, idx do
    if items[index].bufnr == entry.bufnr and items[index].valid == 1 then
      ordinal = ordinal + 1
    end
  end
  local focus = vim.api.nvim_get_current_win()
  local name = vim.api.nvim_buf_get_name(entry.bufnr)
  local rel = name ~= "" and vcs.relpath(self.root, name) or nil
  if quickfix.restore_panes(self:pane_buffers()) then
    self:apply_window_options()
  end
  if rel ~= self.path then
    local data = rel and Merge.load(self.root, rel, self.config)
    if not data then
      self:sync_gutter_viewports()
      nvim.notify_info(string.format("%s has no unresolved conflict", rel or name))
      return
    end
    local queue_index
    for index, queued in ipairs(self.file_queue and self.file_queue.entries or {}) do
      if queued.path == rel then
        queue_index = index
      end
    end
    if queue_index then
      queue_host.set_index(self, queue_index)
    end
    self:switch_merge_file(data, {}, queue_index)
  end
  if #self.conflicts > 0 then
    self:goto_conflict(math.max(ordinal, 1))
  end
  self:sync_gutter_viewports()
  if vim.api.nvim_win_is_valid(focus) then
    vim.api.nvim_set_current_win(focus)
  end
end

function Merge:goto_queue_file(index, chunk_position, opts)
  opts = opts or {}
  local queue = self.file_queue
  local entry = queue and queue.entries and queue.entries[index]
  if not entry then
    return false
  end
  if entry.status == "U" or entry.kind == "unmerged" then
    return self:open_merge_file(index, opts)
  end
  local loaded, err = queue.load(index)
  if not loaded then
    nvim.notify_info(tostring(err or "unable to load changed file"))
    return false
  end
  queue_host.set_index(self, index)
  local Session = require("diffbandit.session")
  local session, start_err = Session.start(loaded, self.config, {
    queue = queue,
    chunk_position = chunk_position or "top",
    panel = true,
    panel_initial_selection = index,
    panel_message_lines = self.panel and self.panel.message_lines,
    panel_amend = self.panel and self.panel.amend == true,
    fold_unchanged = self.fold_unchanged,
    fold_context = self.fold_context,
  })
  if not session then
    nvim.notify_error(tostring(start_err or "unable to open changed file"))
    return false
  end
  state.register(session)
  events.emit("DiffBanditSessionOpen", events.snapshot(session))
  -- Replace this merge view rather than stacking a tab per switch (issue #20).
  self:close()
  if session.tabpage and vim.api.nvim_tabpage_is_valid(session.tabpage) then
    pcall(vim.api.nvim_set_current_tabpage, session.tabpage)
  end
  return true
end

function Merge:refresh_git_queue(preferred_path, refresh_opts)
  refresh_opts = refresh_opts or {}
  return panel_mod.refresh_git_queue(self, {
    preferred_path = preferred_path,
    default_index = refresh_opts.default_index or 1,
    fallback_index = refresh_opts.fallback_index,
    empty_index = 0,
    on_queue = function(session, _, target_index)
      if session.panel then
        panel_mod.render(session, refresh_opts.preserve_panel_selection or target_index, { refresh_stage_states = true })
      end
    end,
  })
end

function Merge:update_region_offsets(start_index, delta)
  if delta == 0 then
    return
  end
  for index = start_index + 1, #self.conflicts do
    self.conflicts[index].result_start = (self.conflicts[index].result_start or 1) + delta
  end
end

function Merge:replace_result_range(start_row, count, replacement)
  local current = logical_buffer_lines(self.result_buf)
  local next_lines = text.replace_range(current, start_row, count, replacement)
  self:set_result_buffer_lines(next_lines)
  self:render()
  return true
end

function Merge:replace_result_region(region_index, replacement)
  local region = self.conflicts[region_index]
  if not region then
    return false
  end
  local current = logical_buffer_lines(self.result_buf)
  local next_lines = text.replace_range(current, region.result_start, region.result_count, replacement)
  self:set_result_buffer_lines(next_lines)
  local delta = #(replacement or {}) - (region.result_count or 0)
  merge_model.resize_region(region, #(replacement or {}))
  self:update_region_offsets(region_index, delta)
  self:render()
  return true
end

function Merge:focused_hunk_for_side(side)
  local selected = self:selected_item()
  if selected and selected[side .. "_hunk"] then
    return self:pair_context_for_side(side), selected[side .. "_hunk"], selected[side .. "_index"]
  end
  local ctx = self:pair_context_for_side(side)
  local row, range_side = self:cursor_row_for_pair(ctx)
  local index = self:hunk_index_at_row(ctx, row, range_side)
  local hunk = index and ctx.pair and ctx.pair.hunks and ctx.pair.hunks[index] or nil
  if not hunk then
    return nil
  end
  return ctx, hunk, index
end

function Merge:accept_pair_hunk(side)
  if side == "both" then
    local selected = self:selected_item()
    if not (selected and selected.local_hunk and selected.remote_hunk) then
      return false
    end
    local replacement = hunk_lines(self.local_lines, selected.local_hunk.left)
    vim.list_extend(replacement, hunk_lines(self.remote_lines, selected.remote_hunk.left))
    self.delete_result = false
    merge_model.track_result_edit(self.conflicts, selected.result_start, selected.result_count or 0, #replacement)
    return self:replace_result_range(selected.result_start, selected.result_count or 0, replacement)
  end

  local ctx, hunk = self:focused_hunk_for_side(side)
  if not (ctx and hunk) then
    return false
  end
  local replacement = hunk_lines(ctx.source_lines, hunk.left)
  self.delete_result = false
  merge_model.track_result_edit(self.conflicts, hunk.right.start, hunk.right.count, #replacement)
  return self:replace_result_range(hunk.right.start, hunk.right.count, replacement)
end

function Merge:accept(side)
  if self.is_binary_image then
    if side == "local" or side == "remote" then
      return self:pick_image_conflict(side)
    end
    nvim.notify_warn("Binary image conflicts only support taking Local (>>) or Remote (<<)")
    return false
  end
  if side == "local" and not self.has_local then
    self.delete_result = true
    self:set_result_buffer_lines({})
    self:render()
    return true
  elseif side == "remote" and not self.has_remote then
    self.delete_result = true
    self:set_result_buffer_lines({})
    self:render()
    return true
  end

  if side == "local" or side == "remote" or side == "both" then
    if self:accept_pair_hunk(side) then
      return true
    end
  end

  if self.current_conflict <= 0 then
    nvim.notify_info("no active conflict")
    return false
  end
  local region = self.conflicts[self.current_conflict]
  local replacement
  if side == "local" then
    self.delete_result = false
    replacement = region.local_replacement or {}
  elseif side == "remote" then
    self.delete_result = false
    replacement = region.remote_replacement or {}
  elseif side == "both" then
    self.delete_result = false
    replacement = vim.deepcopy(region.local_replacement or {})
    vim.list_extend(replacement, region.remote_replacement or {})
  else
    return false
  end
  return self:replace_result_region(self.current_conflict, replacement)
end

function Merge:apply_non_conflicting(opts)
  opts = opts or {}
  -- Base line numbers are stale once a conflict was resolved or the result
  -- edited, so place each hunk against the current result (see model).
  local lines = logical_buffer_lines(self.result_buf)
  local plan = merge_model.plan_non_conflicting(self.base_lines, lines, self.non_conflicting, self.config)
  if #plan.edits == 0 then
    if not opts.quiet then
      nvim.notify_info("no non-conflicting changes left to apply")
    end
    return false
  end
  -- Bottom-to-top, so each edit's rows are still valid when it applies;
  -- conflict regions below it follow the line delta.
  for _, edit in ipairs(plan.edits) do
    lines = text.replace_range(lines, edit.start, edit.count, edit.replacement)
    merge_model.track_result_edit(self.conflicts, edit.start, edit.count, #edit.replacement)
  end
  self:set_result_buffer_lines(lines)
  if not opts.quiet then
    if plan.skipped > 0 then
      nvim.notify_info(string.format("applied non-conflicting changes (%d already in the result)", plan.skipped))
    else
      nvim.notify_info("applied non-conflicting changes")
    end
  end
  self:render()
  return true
end

function Merge:simple_resolve_input()
  return {
    base_lines = self.base_lines,
    local_lines = self.local_lines,
    remote_lines = self.remote_lines,
    local_hunks = self.local_hunks,
    remote_hunks = self.remote_hunks,
    conflicts = self.conflicts,
  }
end

-- The result row the cursor stands for: the cursor itself in the result
-- pane, the facing result row in a side pane.
function Merge:cursor_result_row()
  local win = vim.api.nvim_get_current_win()
  local function cursor_row(w)
    return w and vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_cursor(w)[1] or 1
  end
  if win == self.local_win and self.local_result_pair then
    return view_builder.counterpart_row((self.local_result_pair.view or {}).line_meta or {}, "left", cursor_row(win))
  end
  if win == self.remote_win and self.result_remote_pair then
    return view_builder.counterpart_row((self.result_remote_pair.view or {}).line_meta or {}, "left", cursor_row(win))
  end
  return cursor_row(self.result_win)
end

-- The conflict cluster whose rows in the current result hold `row`; an
-- empty (insertion) region matches the rows on either side of it.
function Merge:cluster_at_result_row(row, result_lines)
  local hunks = simple_resolve.result_hunks(self.base_lines, result_lines, self.config)
  for _, cluster in ipairs(simple_resolve.clusters(self.conflicts)) do
    local where = simple_resolve.locate(hunks, cluster.start, cluster.count)
    local first, count = where.rows_first, where.rows_count
    if count > 0 and row >= first and row < first + count then
      return cluster
    end
    if count == 0 and (row == first - 1 or row == first) then
      return cluster
    end
  end
  return nil
end

--- The magic wand (gs / gS): resolve conflicts where both sides changed the
--- same lines but their word-level edits do not collide. opts.all resolves
--- every simple conflict in the file, otherwise the one at the cursor;
--- opts.quiet skips the messages. Conflicts the result already changed
--- (accepted or edited by hand) are left alone. All edits land in one
--- buffer change, so one `u` reverts them; nothing is staged until :w.
function Merge:resolve_simple_conflicts(opts)
  opts = opts or {}
  local function info(message)
    if not opts.quiet then
      nvim.notify_info(message)
    end
  end
  if #self.conflicts == 0 then
    info("no merge conflicts in this file")
    return false
  end
  local lines = logical_buffer_lines(self.result_buf)
  local only
  if not opts.all then
    local cluster = self:cluster_at_result_row(self:cursor_result_row(), lines)
    if not cluster then
      info("no conflict at the cursor")
      return false
    end
    only = cluster.key
  end
  local plan = simple_resolve.plan(self:simple_resolve_input(), lines, {
    only = only,
    config = self.config,
    ignore_whitespace = config_mod.section(self.config, "merge", "simple_resolve").ignore_whitespace ~= false,
  })
  if #plan.edits == 0 then
    if not opts.all then
      info(plan.touched > 0 and "this conflict was already changed in the result"
        or "this conflict is not simple; resolve it by hand")
    elseif plan.not_simple > 0 then
      info(string.format("no simple conflicts to resolve (%d need a hand resolution)", plan.not_simple))
    else
      info("no unresolved conflicts left")
    end
    return false
  end
  for _, edit in ipairs(plan.edits) do
    lines = text.replace_range(lines, edit.start, edit.count, edit.replacement)
    merge_model.track_result_edit(self.conflicts, edit.start, edit.count, #edit.replacement)
    self.simple_resolved[edit.cluster.key] = edit.replacement
  end
  self.delete_result = false
  self:set_result_buffer_lines(lines)
  if opts.all then
    local left = plan.not_simple > 0 and string.format(", %d need a hand resolution", plan.not_simple) or ""
    info(string.format("resolved %d simple conflict%s%s", #plan.edits, #plan.edits == 1 and "" or "s", left))
  else
    info("resolved a simple conflict")
  end
  self:render()
  return true
end

-- Conflicts whose rows in the result still hold the wand's resolution
-- (an undo or a hand edit takes them out of the count). Cached per result
-- change: the status line renders on every scroll.
function Merge:auto_resolved_count()
  if not next(self.simple_resolved or {}) then
    return 0
  end
  local buf = self.result_buf
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return 0
  end
  local key = tostring(buf) .. ":" .. tostring(vim.api.nvim_buf_get_changedtick(buf))
  local cache = self.auto_resolved_cache
  if cache and cache.key == key then
    return cache.count
  end
  local lines = logical_buffer_lines(buf)
  local hunks = simple_resolve.result_hunks(self.base_lines, lines, self.config)
  local count = 0
  for _, cluster in ipairs(simple_resolve.clusters(self.conflicts)) do
    local resolved = self.simple_resolved[cluster.key]
    if resolved then
      local where = simple_resolve.locate(hunks, cluster.start, cluster.count)
      if where.touched and where.rows_count == #resolved then
        local same = true
        for i, line in ipairs(resolved) do
          if lines[where.rows_first + i - 1] ~= line then
            same = false
            break
          end
        end
        if same then
          count = count + 1
        end
      end
    end
  end
  self.auto_resolved_cache = { key = key, count = count }
  return count
end

-- merge.auto_resolve_simple / merge.auto_apply_non_conflicting: run the
-- wand and gA when a conflict file opens. Simple conflicts go first so a
-- non-conflicting change next to an insertion conflict cannot hold it back.
function Merge:run_auto_resolve()
  local merge_config = config_mod.section(self.config, "merge")
  if merge_config.auto_resolve_simple == true and #self.conflicts > 0 then
    self:resolve_simple_conflicts({ all = true, quiet = true })
  end
  if merge_config.auto_apply_non_conflicting == true and #self.non_conflicting > 0 then
    self:apply_non_conflicting({ quiet = true })
  end
end

function Merge:sync_image_conflict_sources()
  if not self.image_diff then
    return false
  end
  local lmeta = self.has_local and self.local_raw_bytes and #self.local_raw_bytes > 0
    and image_format.parse_header(self.local_raw_bytes, self.path, #self.local_raw_bytes) or nil
  local rmeta = self.has_remote and self.remote_raw_bytes and #self.remote_raw_bytes > 0
    and image_format.parse_header(self.remote_raw_bytes, self.path, #self.remote_raw_bytes) or nil
  local lsrc = lmeta and { path = self.path, label = self.path .. " (local)", image_meta = lmeta, image_bytes = self.local_raw_bytes } or nil
  local rsrc = rmeta and { path = self.path, label = self.path .. " (remote)", image_meta = rmeta, image_bytes = self.remote_raw_bytes } or nil
  return self.image_diff:set_sources(lsrc, rsrc)
end

function Merge:pick_image_conflict(side)
  if not self.is_binary_image then
    return false
  end
  self.image_conflict_picked = side
  if side == "local" then
    self.delete_result = not self.has_local
    self.image_conflict_bytes = self.has_local and self.local_raw_bytes or nil
  else
    self.delete_result = not self.has_remote
    self.image_conflict_bytes = self.has_remote and self.remote_raw_bytes or nil
  end
  if self.result_buf and vim.api.nvim_buf_is_valid(self.result_buf) then
    pcall(vim.api.nvim_set_option_value, "modified", true, { buf = self.result_buf })
  end
  if self.image_diff then
    self.image_diff.conflict_picked = side
  end
  nvim.notify_info(string.format("Selected %s image for %s (:w to resolve & stage)", side:upper(), tostring(self.path)))
  self:render_headers()
  return true
end

function Merge:resolve()
  local value
  if self.is_binary_image then
    if not self.image_conflict_picked then
      nvim.notify_warn("Choose Local (>>) or Remote (<<) before resolving binary image conflict")
      return false
    end
    value = self.delete_result and nil or self.image_conflict_bytes
  elseif not self.delete_result then
    value = text.to_text(logical_buffer_lines(self.result_buf))
  end
  local ok, err = self.host.resolve(self, value)
  if not ok then
    nvim.notify_error(tostring(err))
    return false
  end
  pcall(vim.api.nvim_set_option_value, "modified", false, { buf = self.result_buf })
  self.resolved_lines = logical_buffer_lines(self.result_buf)
  if self.host.after_resolve then
    self.host.after_resolve(self)
  end
  nvim.notify_info("resolved " .. tostring(self.path))
  return true
end

function Merge:focus_commit_panel_for_current_file()
  -- A hidden inline panel is re-shown in place rather than spawning a second,
  -- standalone commit panel.
  if self.panel_enabled and self.panel and not panel_mod.is_open(self) then
    self:toggle_panel_visibility()
  end
  if self.panel
      and self.panel.visible
      and self.panel.nav_win
      and vim.api.nvim_win_is_valid(self.panel.nav_win) then
    panel_mod.render(self, self.file_queue_index)
    panel_mod.focus_nav(self)
    return true
  end
  local init = require("diffbandit")
  return init.commit_panel({ pathspecs = { self.path } })
end

-- Pair paint namespaces live on the shared result buffer (often the user's
-- real file). Clear them when the merge session ends or detaches that buffer
-- so highlights do not survive after q (same class of bug as issue #5).
function Merge:clear_result_paint_namespaces(buf)
  buf = buf or self.result_buf
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return
  end
  local namespaces = { self.active_ns, self.ns }
  for _, renderer in ipairs({ self.local_result_session, self.result_remote_session }) do
    if renderer then
      for _, ns in ipairs({
        renderer.ns,
        renderer.active_ns,
        renderer.path_ns,
        renderer.extmark_ns,
      }) do
        namespaces[#namespaces + 1] = ns
      end
    end
  end
  for _, ns in ipairs(namespaces) do
    if ns then
      pcall(vim.api.nvim_buf_clear_namespace, buf, ns, 0, -1)
    end
  end
end

function Merge:close(from_autocmd)
  if self.disposed then
    return
  end
  panel_mod.save_draft(self)
  local result_status = self:result_status()
  self.disposed = true
  if self.image_diff then
    self.image_diff:dispose()
  end
  smooth_scroll.flush(self.local_buf)
  smooth_scroll.flush(self.result_buf)
  smooth_scroll.flush(self.remote_buf)
  diff_fold.unwatch(self)
  kitty.detach(self)
  self:clear_keymaps()
  if self.augroup then
    pcall(vim.api.nvim_del_augroup_by_id, self.augroup)
  end
  if self.render_timer then
    self.render_timer:stop()
    if not self.render_timer:is_closing() then
      self.render_timer:close()
    end
    self.render_timer = nil
  end
  pending.done(self.render_timer_token)
  self:clear_result_paint_namespaces(self.result_buf)
  release_result_buffer(self.result_editable, self.result_buf, result_status)
  local unsaved = {}
  if result_status == "edited" and self.result_editable then
    unsaved[#unsaved + 1] = self.path
  end
  for path, draft in pairs(self.drafts or {}) do
    release_result_buffer(draft.result_editable, draft.result_buf, "edited")
    if draft.result_editable then
      unsaved[#unsaved + 1] = path
    end
  end
  if #unsaved > 0 then
    table.sort(unsaved)
    nvim.notify_warn("unsaved merge edits kept in the buffers of: " .. table.concat(unsaved, ", ")
      .. " (:w now writes without staging)")
  end
  state.unregister(self.tabpage)
  if not from_autocmd and self.tabpage and vim.api.nvim_tabpage_is_valid(self.tabpage) then
    pcall(vim.api.nvim_set_current_tabpage, self.tabpage)
    pcall(vim.cmd, "tabclose")
  end
  -- Session buffers use bufhidden="hide" so visibility toggles can close
  -- windows without wiping them; delete explicitly (after the tab is gone so
  -- deletion never cascades into window closes) to avoid leaking buffers.
  local session_buffers = {}
  for _, buf in pairs({
    self.local_buf,
    self.remote_buf,
    self.local_num_buf,
    self.local_result_connector_buf,
    self.result_left_num_buf,
    self.result_right_num_buf,
    self.result_remote_connector_buf,
    self.remote_num_buf,
    self.local_header_buf,
    self.result_header_buf,
    self.remote_header_buf,
    self.panel and self.panel.nav_buf or nil,
    self.panel and self.panel.commit_buf or nil,
  }) do
    session_buffers[#session_buffers + 1] = buf
  end
  for _, buf in ipairs(session_buffers) do
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end
  events.emit("DiffBanditSessionClose", events.close_data(self))
end

function Merge:fold_windows()
  return {
    ["local"] = self.local_win,
    result = self.result_win,
    remote = self.remote_win,
  }
end

function Merge:fold_settings()
  local cfg = diff_fold.config(self.config)
  return {
    context = self.fold_context ~= nil and self.fold_context or cfg.context,
    min_lines = cfg.min_lines,
  }
end

function Merge:apply_folds(opts)
  if self.disposed then
    return
  end
  if not self.fold_unchanged then
    self:clear_folds()
    return
  end
  if not (self.local_result_pair and self.result_remote_pair) then
    return
  end
  local settings = self:fold_settings()
  local groups = diff_fold.compute_triples(self.local_result_pair.view, self.result_remote_pair.view, {
    context = settings.context,
    min_lines = settings.min_lines,
    local_count = #(self.local_lines or {}),
    result_count = #(self.result_lines or {}),
    remote_count = #(self.remote_lines or {}),
  })
  local states = diff_fold.initial_states(groups, opts)
  self.syncing_folds = true
  for side, win in pairs(self:fold_windows()) do
    if win and vim.api.nvim_win_is_valid(win) then
      diff_fold.apply_window(win, groups, side, states)
      rowmap.invalidate(win)
    end
  end
  self.fold_groups = groups
  self.fold_group_states = states
  self.syncing_folds = false
  diff_fold.watch(self, self:fold_windows())
end

function Merge:clear_folds()
  if self.disposed then
    return
  end
  self.syncing_folds = true
  diff_fold.unwatch(self)
  for _, win in pairs(self:fold_windows()) do
    if win and vim.api.nvim_win_is_valid(win) then
      diff_fold.clear_window(win)
      rowmap.invalidate(win)
    end
  end
  self.fold_groups = {}
  self.fold_group_states = {}
  self.syncing_folds = false
end

function Merge:sync_folds_from(win)
  if self.disposed or self.syncing_folds or not self.fold_unchanged then
    return false
  end
  local side
  if win == self.local_win then
    side = "local"
  elseif win == self.result_win then
    side = "result"
  elseif win == self.remote_win then
    side = "remote"
  else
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
    for _, w in pairs(self:fold_windows()) do
      if w and vim.api.nvim_win_is_valid(w) then
        rowmap.invalidate(w)
      end
    end
    self:render({ force_viewport = true })
    self:sync_gutter_viewports()
    self:render_headers()
    return true
  end
  return false
end

function Merge:set_fold_unchanged(enabled, opts)
  if self.disposed then
    return false
  end
  opts = opts or {}
  if opts.context ~= nil then
    self.fold_context = math.max(0, math.floor(tonumber(opts.context) or 0))
  end

  local focused_win = vim.api.nvim_get_current_win()
  local anchor_win = (focused_win == self.local_win or focused_win == self.result_win or focused_win == self.remote_win)
    and focused_win
    or (self.last_content_win and vim.api.nvim_win_is_valid(self.last_content_win) and self.last_content_win)
    or self.result_win
  local anchor_cursor = anchor_win and vim.api.nvim_win_is_valid(anchor_win)
    and vim.api.nvim_win_get_cursor(anchor_win) or { 1, 0 }
  local anchor_topline_before = anchor_win and get_win_view_topline(anchor_win) or 1
  local anchor_map_before = rowmap.get(anchor_win, { stale_ok = true })
  local screen_offset = math.max(0,
    anchor_map_before:first_row(anchor_cursor[1]) - anchor_map_before:first_row(anchor_topline_before))

  self.fold_unchanged = enabled == true
  if self.fold_unchanged then
    self:apply_folds()
  else
    self:clear_folds()
  end

  self:render({ force_viewport = true })

  -- Align all three panes on the anchor line at the same screen offset.
  local local_meta = (self.local_result_pair and self.local_result_pair.view or {}).line_meta or {}
  local remote_meta = (self.result_remote_pair and self.result_remote_pair.view or {}).line_meta or {}
  local cursor_row = anchor_cursor[1]
  local local_row, result_row, remote_row
  if anchor_win == self.local_win then
    local_row = cursor_row
    result_row = view_builder.counterpart_row(local_meta, "left", local_row)
    remote_row = view_builder.counterpart_row(remote_meta, "right", result_row)
  elseif anchor_win == self.remote_win then
    remote_row = cursor_row
    result_row = view_builder.counterpart_row(remote_meta, "left", remote_row)
    local_row = view_builder.counterpart_row(local_meta, "right", result_row)
  else
    result_row = cursor_row
    local_row = view_builder.counterpart_row(local_meta, "right", result_row)
    remote_row = view_builder.counterpart_row(remote_meta, "right", result_row)
  end

  local function clamp(row, buf)
    return math.min(math.max(1, row or 1), math.max(1, vim.api.nvim_buf_line_count(buf)))
  end
  local_row = clamp(local_row, self.local_buf)
  result_row = clamp(result_row, self.result_buf)
  remote_row = clamp(remote_row, self.remote_buf)

  local local_map = rowmap.get(self.local_win)
  local result_map = rowmap.get(self.result_win)
  local remote_map = rowmap.get(self.remote_win)
  local local_topline = local_map:line_at_row(math.max(1, local_map:first_row(local_row) - screen_offset))
  local result_topline = result_map:line_at_row(math.max(1, result_map:first_row(result_row) - screen_offset))
  local remote_topline = remote_map:line_at_row(math.max(1, remote_map:first_row(remote_row) - screen_offset))

  self:set_viewports(local_topline, result_topline, remote_topline)
  local function pane_cursor(win, row)
    if win == anchor_win then
      return anchor_cursor
    end
    return { row, 0 }
  end
  pcall(vim.api.nvim_win_set_cursor, self.local_win, pane_cursor(self.local_win, local_row))
  pcall(vim.api.nvim_win_set_cursor, self.result_win, pane_cursor(self.result_win, result_row))
  pcall(vim.api.nvim_win_set_cursor, self.remote_win, pane_cursor(self.remote_win, remote_row))
  self:set_viewports(local_topline, result_topline, remote_topline, { preserve_cursor = true })
  self:rerender_pair_viewports()
  if focused_win and vim.api.nvim_win_is_valid(focused_win) and focused_win ~= vim.api.nvim_get_current_win() then
    pcall(vim.api.nvim_set_current_win, focused_win)
  end
  self:render_headers()
  return true
end

function Merge:toggle_fold_unchanged()
  return self:set_fold_unchanged(not self.fold_unchanged)
end

return Merge
