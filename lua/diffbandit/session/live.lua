-- The diff session's side of live reload (see host/live.lua): re-read the
-- files on screen, and adopt a file list scanned in the background.
local diff_document = require("diffbandit.diff.document")
local document = require("diffbandit.util.document")
local events = require("diffbandit.events")
local git = require("diffbandit.vcs")
local keep_view = require("diffbandit.session.keep_view")
local nvim = require("diffbandit.util.nvim")
local panel_mod = require("diffbandit.panel")
local process = require("diffbandit.util.process")
local queue_host = require("diffbandit.host.queue")
local text = require("diffbandit.util.text")

local M = {}

local uv = vim.uv or vim.loop
local SIDES = { "left", "right" }

-- The sources as loaded; Smart View puts projected ones on screen.
local function raw_sources(session)
  return session._raw_sources or { left = session.left, right = session.right }
end

local function source_path(source)
  if not source then
    return nil
  end
  return source.editable and source.editable.path or source.disk_path
end

local function loaded_buffer(source)
  local bufnr = source and source.editable and source.editable.bufnr
  if bufnr and vim.api.nvim_buf_is_loaded(bufnr) and vim.bo[bufnr].buftype == "" then
    return bufnr
  end
  return nil
end

local function stat_key(path)
  return process.stat_key(uv.fs_stat(path))
end

-- Whether the buffer has edits that would be lost from the screen.
local function unsaved(source)
  local bufnr = loaded_buffer(source)
  return bufnr ~= nil and vim.bo[bufnr].modified
end

-- Whether the source shows its file as it is on disk now.
local function matches_disk(source)
  local path = source_path(source)
  local bufnr = loaded_buffer(source)
  local value = source.text
  if bufnr then
    local lines = document.buffer_lines(bufnr)
    value = text.encode(lines, text.buffer_format(bufnr, lines))
  end
  return value ~= nil and value == document.disk_text(path)
end

-- Same text, same staged state, and the same kind of pane. Images and binary
-- files can change without changing the text that stands for them.
local function same_sources(session, a, b)
  for _, side in ipairs(SIDES) do
    local old, new = a[side], b[side]
    if (old.editable == nil) ~= (new.editable == nil) or old.label ~= new.label
        or old.image_bytes ~= new.image_bytes or old.hex_total_bytes ~= new.hex_total_bytes then
      return false
    end
  end
  local old, new = a.left.git_stage_blobs, b.left.git_stage_blobs
  if (old and old.head) ~= (new and new.head) or (old and old.index) ~= (new and new.index) then
    return false
  end
  return diff_document.identity_key(a, session.config) == diff_document.identity_key(b, session.config)
end

-- Show newly read sources where the user is. Returns whether anything changed.
local function show_sources(session, sources)
  local shown = raw_sources(session)
  for _, side in ipairs(SIDES) do
    local old, new = shown[side].editable, sources[side].editable
    local edited = unsaved(shown[side])
    if old and new and old.path == new.path then
      if not edited then
        -- The buffer does not know: Smart View may show this side without it.
        old.disk_snapshot = new.disk_snapshot or (old.disk_snapshot and new.loaded_text) or old.disk_snapshot
        old.loaded_text = new.loaded_text or old.loaded_text
      end
    elseif edited then
      -- These sources have no place for the buffer with the edits.
      return false
    end
  end
  if same_sources(session, shown, sources) then
    shown.left.git_stage_blobs = sources.left.git_stage_blobs
    return false
  end
  for _, side in ipairs(SIDES) do
    local old, new = shown[side].editable, sources[side].editable
    if old and new and old.path == new.path then
      -- Keep what is known about the buffer, such as who created it.
      sources[side].editable = old
    end
  end
  local ok, err = session:replace_sources(sources, {
    preserve_view = true,
    view_before = keep_view.capture(session),
    chunk_position = "preserve",
    preferred_chunk = session.current_chunk,
    chunk_from_cursor = true,
    defer_editable = session:has_deferred_editable(),
  })
  if not ok then
    nvim.notify_error(tostring(err))
    return false
  end
  if session.local_review and not session.pr_review then
    session.local_review:paint_inline_comments()
  end
  return true
end

-- Re-read a buffer without unsaved edits. 'autoread' makes :checktime do so
-- without a prompt; the buffer's own setting comes back afterwards. A buffer
-- opened before its file existed needs :edit, because :checktime would ask.
local function reread_buffer(session, bufnr, created)
  local had_local = vim.api.nvim_get_option_value("autoread", { buf = bufnr })
  local own = vim.api.nvim_buf_call(bufnr, function()
    return vim.api.nvim_eval("&l:autoread")
  end)
  vim.api.nvim_set_option_value("autoread", true, { buf = bufnr })
  local view_before = keep_view.capture(session)
  -- Neovim puts the cursor and scroll position back after BufReadPost, so the
  -- re-diff its handler asks for has to wait until the read is over.
  session.live_rereading = {}
  -- Keep undo for files of any length.
  local undoreload = vim.o.undoreload
  vim.o.undoreload = -1
  local ok, err
  if created then
    ok, err = pcall(vim.api.nvim_buf_call, bufnr, function()
      vim.cmd("silent keepalt keepjumps edit")
    end)
  else
    ok, err = pcall(vim.cmd, "silent checktime " .. bufnr)
  end
  vim.o.undoreload = undoreload
  local refresh = session.live_rereading
  session.live_rereading = nil
  if vim.api.nvim_buf_is_valid(bufnr) then
    if own == -1 then
      vim.api.nvim_buf_call(bufnr, function()
        -- :setlocal would copy the global value into the buffer.
        vim.cmd("set autoread<")
      end)
    else
      vim.api.nvim_set_option_value("autoread", had_local, { buf = bufnr })
    end
  end
  if not ok then
    error(err, 0)
  end
  if refresh.side and not session.disposed then
    session:refresh_editable_side(refresh.side, view_before)
  end
end

-- seen: the file was checked before, so a new stat means it was written.
local function note_unsaved(source, seen)
  local known = source.editable.disk_snapshot or source.editable.loaded_text
  if known == nil and not seen or known ~= nil and known == document.disk_text(source.editable.path) then
    return
  end
  nvim.notify_info(string.format("%s changed on disk; your unsaved edits were kept",
    vim.fn.fnamemodify(source.editable.path, ":~:.")))
end

local function entry_signature(entry)
  return entry and (tostring(entry.path) .. "\0" .. tostring(entry.old_path)) or nil
end

local function index_of(queue, entry)
  for index, candidate in ipairs(queue.entries or {}) do
    if entry and candidate.path == entry.path then
      return index
    end
  end
  for index, candidate in ipairs(queue.entries or {}) do
    if entry and candidate.old_path and candidate.old_path == entry.path then
      return index
    end
  end
  return nil
end

local function has_unsaved_edits(session)
  local raw = raw_sources(session)
  return unsaved(raw.left) or unsaved(raw.right)
end

-- Whether the entry still has a pane for the edited buffer of `current`.
local function keeps_buffer(entry, current)
  return entry.path == current.path and entry.status ~= "D" and entry.status ~= "U" and entry.status ~= "T"
end

-- Load a queue entry again and show it if it differs from the screen.
local function reload_entry(session, index)
  local queue = session.file_queue
  if not queue or type(queue.load) ~= "function" or not (queue.entries or {})[index] then
    return nil
  end
  if queue.source_cache then
    queue.source_cache[index] = nil
  end
  local loaded = queue.load(index)
  if not (loaded and loaded.left and loaded.right) then
    return nil
  end
  local changed = show_sources(session, loaded)
  if not changed and queue.source_cache then
    local shown = raw_sources(session)
    queue.source_cache[index] = { left = shown.left, right = shown.right, entry = loaded.entry, index = index }
  end
  return true
end

function M.install(Session)
  function Session:live_files()
    local raw = raw_sources(self)
    local paths = {}
    for _, side in ipairs(SIDES) do
      local path = source_path(raw[side])
      if path and path ~= "" then
        paths[#paths + 1] = path
      end
    end
    return paths
  end

  function Session:live_files_changed()
    local raw = raw_sources(self)
    self.live_stats = self.live_stats or {}
    for _, side in ipairs(SIDES) do
      local path = source_path(raw[side])
      if path and path ~= "" then
        local key = stat_key(path)
        if self.live_stats[path] == nil and matches_disk(raw[side]) then
          -- A file that just came on screen, and is current.
          self.live_stats[path] = key
        elseif self.live_stats[path] ~= key then
          return true
        end
      end
    end
    return false
  end

  function Session:live_reload_files()
    local raw = raw_sources(self)
    local previous = self.live_stats or {}
    local stats = {}
    local reload, readerless = false, false
    for _, side in ipairs(SIDES) do
      local source = raw[side]
      local path = source_path(source)
      if path then
        stats[path] = stat_key(path)
        if stats[path] ~= previous[path] then
          local bufnr = loaded_buffer(source)
          if unsaved(source) then
            note_unsaved(source, previous[path] ~= nil)
          elseif bufnr and stats[path] ~= "-" then
            local editable = source.editable
            local created = previous[path] == "-"
              or previous[path] == nil and not (editable.disk_snapshot or editable.loaded_text)
            reread_buffer(self, bufnr, created)
            source.missing_on_disk = nil
          end
          -- A pane that is not the file's own buffer needs its source read again.
          if not (bufnr and bufnr == self[side .. "_buf"]) then
            reload = true
            readerless = readerless or not (source.reread or source.reload)
          end
        end
      end
    end
    self.live_stats = stats
    if not reload or self.disposed then
      return
    end

    if readerless and reload_entry(self, self.file_queue_index or 1) then
      return
    end
    raw = raw_sources(self)
    local next_sources = { left = raw.left, right = raw.right }
    for _, side in ipairs(SIDES) do
      local source = raw[side]
      local read = source.reread or source.reload
      if read then
        local fresh = read()
        if fresh then
          -- Names a custom queue gave this side.
          fresh.label = source.label
          fresh.ref_label = fresh.ref_label or source.ref_label
          fresh.filetype = fresh.filetype or source.filetype
          next_sources[side] = fresh
        end
      elseif loaded_buffer(source) and loaded_buffer(source) ~= self[side .. "_buf"] then
        next_sources[side] = document.refresh_source_from_editable(vim.tbl_extend("force", {}, source))
      end
    end
    show_sources(self, next_sources)
    local queue = self.file_queue
    local index = self.file_queue_index or 1
    if queue and queue.source_cache and queue.source_cache[index] then
      -- Coming back to this file must not bring the old text back.
      raw = raw_sources(self)
      queue.source_cache[index] = { left = raw.left, right = raw.right }
    end
  end

  function Session:live_apply_queue(scan)
    local old_queue = self.file_queue
    local current = queue_host.current_entry(self)
    local queue, err = scan.build()
    if not queue and not git.is_no_changes(err) then
      return "retry"
    end

    local index = queue and index_of(queue, current)
    if current and has_unsaved_edits(self) and not (index and keeps_buffer(queue.entries[index], current)) then
      -- Following the file would take the edits off the screen.
      return "wait"
    end

    if not queue then
      local was_empty = #(old_queue.entries or {}) == 0
      queue = vim.tbl_extend("force", {}, old_queue, { entries = {}, source_cache = {} })
      panel_mod.adopt_live_queue(self, queue, 1, scan.operation)
      if was_empty then
        return nil
      end
      self:show_no_changes()
      events.emit("DiffBanditQueueChanged", events.queue_data(self))
      return nil
    end

    local target = index or math.max(1, math.min(self.file_queue_index or 1, #queue.entries))
    local list_changed = panel_mod.adopt_live_queue(self, queue, target, scan.operation)
    local moved = not index or entry_signature(current) ~= entry_signature(queue.entries[target])
    if not index then
      self:goto_queue_file(target, "top", {
        preserve_focus = true,
        skip_panel_render = true,
        defer_editable = self:has_deferred_editable(),
      })
    end
    if list_changed then
      events.emit("DiffBanditQueueChanged", events.queue_data(self))
    end
    if not index then
      return nil
    end
    -- The file's position in the list, even when its text is the same.
    self:render_status_headers()

    -- The panes follow in their own event-loop turn, after another look at
    -- the input. The file list is already right for the keys in between.
    return function()
      if self.file_queue ~= queue then
        return
      end
      if reload_entry(self, self.file_queue_index or target) then
        if not raw_sources(self).left.git_stage_blobs then
          self:refresh_staged_markers()
        end
        if moved then
          self:sync_emitted_file(queue_host.current_entry(self))
        end
        self:prefetch_queue_neighbors(self.file_queue_index or target)
      end
    end
  end
end

return M
