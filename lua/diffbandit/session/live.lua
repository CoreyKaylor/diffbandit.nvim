-- The diff session's side of live reload (see host/live.lua): re-read the
-- files on screen, and adopt a file list scanned in the background.
local diff_document = require("diffbandit.diff.document")
local document = require("diffbandit.util.document")
local events = require("diffbandit.events")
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
      -- A loaded buffer that still holds older text keeps its snapshot, which
      -- is what makes hunk actions refuse to write that text.
      if not edited and (not loaded_buffer(shown[side]) or matches_disk(shown[side])) then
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

local function has_item(list, item)
  return ("," .. list .. ","):find("," .. item .. ",", 1, true) ~= nil
end

-- Whether the file changed line endings, byte order mark or encoding.
-- :checktime reads it the way the buffer was read before, and the next :write
-- would bring the old format back.
local function format_changed(bufnr, path)
  local raw = document.disk_text(path)
  local bo = vim.bo[bufnr]
  if not raw or bo.binary then
    return false
  end
  local _, format = text.decode(raw)
  if format.line_ending then
    local wanted = format.line_ending == "crlf" and "dos" or "unix"
    if bo.fileformat ~= wanted and has_item(vim.o.fileformats, wanted) then
      return true
    end
  end
  local utf8 = bo.fileencoding == "" or bo.fileencoding == "utf-8"
  if utf8 and format.bom ~= bo.bomb then
    return true
  end
  return raw:find("[\128-\255]") ~= nil and text.is_utf8(raw) ~= utf8
    and (utf8 or has_item(vim.o.fileencodings, "utf-8"))
end

-- Re-read a buffer without unsaved edits. 'autoread' makes :checktime do so
-- without a prompt; the buffer's own setting comes back afterwards. With
-- `edit`, :edit is used instead. It reads the file as if for the first time,
-- but makes language servers and Treesitter start over.
-- Returns whether the buffer was read.
local function reread_buffer(session, bufnr, edit)
  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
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
  if edit then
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
      vim.api.nvim_set_option_value("autoread", own == 1, { buf = bufnr })
    end
  end
  if not ok then
    error(err, 0)
  end
  if refresh.side and not session.disposed then
    session:refresh_editable_side(refresh.side, view_before)
  end
  return vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_get_changedtick(bufnr) ~= tick
end

-- Bring the buffer of a source up to date with its file. `created` is set when
-- the buffer was opened before its file existed, where :checktime would ask.
local function update_buffer(session, source, bufnr, created)
  local editable = source.editable
  local read = reread_buffer(session, bufnr, created or format_changed(bufnr, editable.path))
  if not read and not session.disposed and not matches_disk(source)
      and editable.disk_snapshot ~= document.disk_text(editable.path) then
    -- Neovim noticed this change earlier, while the buffer had unsaved edits,
    -- and :checktime does not look at the same change twice.
    read = reread_buffer(session, bufnr, true)
  end
  if read then
    -- Smart View shows a side without its buffer, so nothing else does this.
    document.update_disk_snapshot(editable)
  end
  source.missing_on_disk = nil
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
  -- A rename that was undone.
  for index, candidate in ipairs(queue.entries or {}) do
    if entry and entry.old_path and entry.status ~= "C" and candidate.path == entry.old_path then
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
        local pane = side .. ":" .. path
        if self.live_stats[pane] == nil and matches_disk(raw[side]) then
          -- A file that just came on screen, and is current.
          self.live_stats[pane] = key
        elseif self.live_stats[pane] ~= key
            and not (unsaved(raw[side]) and self.live_skipped and self.live_skipped[pane] == key) then
          return true
        end
      end
    end
    return false
  end

  function Session:live_reload_files()
    local raw = raw_sources(self)
    local previous = self.live_stats or {}
    -- Changes not read because of unsaved edits. live_stats stays behind for
    -- these, so that the file is read once the edits are gone.
    local skipped = self.live_skipped or {}
    self.live_skipped = skipped
    local stats = {}
    local reload, readerless = false, false
    for _, side in ipairs(SIDES) do
      local source = raw[side]
      local path = source_path(source)
      if path then
        local pane = side .. ":" .. path
        local key, before = stat_key(path), previous[pane]
        local edited = unsaved(source)
        stats[pane] = key
        if edited and key ~= before then
          stats[pane] = before
        end
        if key ~= before and not (edited and skipped[pane] == key) then
          local bufnr = loaded_buffer(source)
          if edited then
            note_unsaved(source, before ~= nil or skipped[pane] ~= nil)
            skipped[pane] = key
          else
            skipped[pane] = nil
            if bufnr and key ~= "-" then
              local editable = source.editable
              update_buffer(self, source, bufnr,
                before == "-" or before == nil and not (editable.disk_snapshot or editable.loaded_text))
            end
          end
          -- A pane that is not the file's own buffer needs its source read again.
          if not (bufnr and bufnr == self[side .. "_buf"]) then
            reload = true
            readerless = readerless or not source.reload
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
      if source.reload then
        local fresh = source.reload()
        if fresh then
          -- Names a custom queue gave this side.
          fresh.label = source.label
          if source.read_only then
            fresh.read_only, fresh.editable = true, nil
          end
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

  function Session:live_apply_queue(queue)
    local current = queue_host.current_entry(self)
    local index = index_of(queue, current)
    if current and has_unsaved_edits(self) and not (index and keeps_buffer(queue.entries[index], current)) then
      -- Following the file would take the edits off the screen.
      return "wait"
    end

    if #queue.entries == 0 then
      if panel_mod.adopt_live_queue(self, queue, 1) then
        self:show_no_changes()
        events.emit("DiffBanditQueueChanged", events.queue_data(self))
      end
      return nil
    end

    if index then
      -- The panes show the current entry until the second step, so what may be
      -- done with them stays the same until then. Loading decides again.
      local entry = queue.entries[index]
      if entry.actions_enabled == nil and not entry.classified then
        entry.actions_enabled = current.actions_enabled
        entry.actions_disabled_reason = current.actions_disabled_reason
      end
    end

    local target = index or math.max(1, math.min(self.file_queue_index or 1, #queue.entries))
    local list_changed = panel_mod.adopt_live_queue(self, queue, target)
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
        self:sync_emitted_file(queue_host.current_entry(self))
        self:prefetch_queue_neighbors(self.file_queue_index or target)
      end
    end
  end
end

return M
