local source_mod = require("diffbandit.util.source")
local text = require("diffbandit.util.text")

local M = {}

local unloaded_own_buffers = {}

local function realpath(path)
  if not path or path == "" then
    return nil
  end
  local uv = vim.uv or vim.loop
  return uv.fs_realpath(path)
end

-- Absolute in either path style, independent of the host OS: "/x" (POSIX),
-- "C:\x" / "C:/x" (Windows drive) and "\\server\share" / "//server/share" (UNC).
function M.is_absolute_path(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  return path:sub(1, 1) == "/" or path:find("^%a:[/\\]") ~= nil or path:find("^\\\\") ~= nil
end

function M.normalize_path(path)
  if not path or path == "" then
    return nil
  end
  return realpath(path) or vim.fn.fnamemodify(path, ":p")
end

function M.find_loaded_buffer(path)
  local normalized = M.normalize_path(path)
  if not normalized then
    return nil
  end
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) then
      local name = vim.api.nvim_buf_get_name(bufnr)
      local buftype = vim.api.nvim_get_option_value("buftype", { buf = bufnr })
      local buffer_path = M.normalize_path(name)
      if buftype == "" and name ~= "" and buffer_path == normalized then
        return bufnr
      end
    end
  end
  return nil
end

--- Buffer lines with the empty-buffer convention: a single empty string
--- (nvim's empty buffer) is treated as zero lines.
function M.buffer_lines(bufnr)
  if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then
    return {}
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  if #lines == 1 and lines[1] == "" then
    return {}
  end
  return lines
end

function M.source_from_buffer(bufnr, label, metadata)
  local lines = M.buffer_lines(bufnr)
  local path = vim.api.nvim_buf_get_name(bufnr)
  local filetype = vim.api.nvim_get_option_value("filetype", { buf = bufnr })
  local source = source_mod.from_lines(lines, path ~= "" and path or nil,
    label or (path ~= "" and path or string.format("buffer:%d", bufnr)), metadata,
    text.buffer_format(bufnr, lines))
  source.filetype = filetype ~= "" and filetype or source.filetype
  return source
end

function M.disk_text(path)
  local file = io.open(path, "rb")
  if not file then
    return nil
  end
  local contents = file:read("*a")
  file:close()
  return contents
end

-- The disk text the buffer was last read from or written to. Hunk actions
-- refuse to land on a buffer whose file changed on disk since then.
function M.update_disk_snapshot(editable)
  if editable and editable.path then
    editable.disk_snapshot = M.disk_text(editable.path)
  end
end

local function undo_tree(bufnr)
  local ok, tree = pcall(vim.api.nvim_buf_call, bufnr, vim.fn.undotree)
  if ok and type(tree) == "table" then
    return tree
  end
  return nil
end

local function eol_state(bufnr)
  return {
    endofline = vim.api.nvim_get_option_value("endofline", { buf = bufnr }),
    fixendofline = vim.api.nvim_get_option_value("fixendofline", { buf = bufnr }),
  }
end

local function set_eol_state(bufnr, wanted)
  for name, value in pairs(wanted) do
    if vim.api.nvim_get_option_value(name, { buf = bufnr }) ~= value then
      vim.api.nvim_set_option_value(name, value, { buf = bufnr })
    end
  end
end

-- 'endofline' and 'fixendofline' are not part of undo history. A hunk action
-- that changes them records the undo state it created, so undo/redo of that
-- text change can bring the options along (see sync_eol_state).
function M.set_eol_state_for_change(editable, bufnr, wanted)
  local before = eol_state(bufnr)
  local tree = undo_tree(bufnr)
  set_eol_state(bufnr, wanted)
  if not (editable and tree and tree.seq_cur) then
    return
  end
  editable.eol_changes = editable.eol_changes or {}
  table.insert(editable.eol_changes, { seq = tree.seq_cur, before = before, after = eol_state(bufnr) })
end

-- Make the buffer's end-of-line options match the undo state it is in. A
-- recorded change is in effect when its undo entry is on the current branch
-- (top level of undotree().entries) at or before seq_cur.
function M.sync_eol_state(editable, bufnr)
  local changes = editable and editable.eol_changes
  if not (changes and #changes > 0 and bufnr and vim.api.nvim_buf_is_valid(bufnr)) then
    return
  end
  local tree = undo_tree(bufnr)
  if not tree then
    return
  end
  local on_branch = {}
  for _, entry in ipairs(tree.entries or {}) do
    on_branch[entry.seq] = true
  end
  local seq_cur = tonumber(tree.seq_cur) or 0
  -- Undo newest first so each change restores what it replaced, then
  -- re-apply the ones still in effect oldest first.
  for index = #changes, 1, -1 do
    local change = changes[index]
    if not (on_branch[change.seq] and change.seq <= seq_cur) then
      set_eol_state(bufnr, change.before)
    end
  end
  for _, change in ipairs(changes) do
    if on_branch[change.seq] and change.seq <= seq_cur then
      set_eol_state(bufnr, change.after)
    end
  end
end

function M.source_from_file_or_buffer(path, label, metadata, fallback_reader)
  local bufnr = M.find_loaded_buffer(path)
  if bufnr then
    local source = M.source_from_buffer(bufnr, label, metadata)
    source.editable = vim.tbl_extend("force", {}, source.editable or {}, {
      target = ((metadata or {}).editable or {}).target or "file",
      bufnr = bufnr,
      path = M.normalize_path(path) or path,
      disk_snapshot = M.disk_text(path),
    })
    return source, nil
  end
  if fallback_reader then
    local source, err = fallback_reader()
    if source and not (source.binary_hidden or source.binary_hex or source.git_binary_hidden or source.git_binary_hex) then
      source.editable = vim.tbl_extend("force", {}, source.editable or {}, {
        target = ((metadata or {}).editable or {}).target or "file",
        path = M.normalize_path(path) or path,
        disk_snapshot = M.disk_text(path),
      })
    end
    return source, err
  end
  return nil, "no source reader for " .. tostring(path)
end

function M.acquire_buffer(editable)
  if not editable then
    return nil, nil
  end

  -- A buffer cleanup_created_buffer unloaded is still valid but empty; it
  -- falls through to be loaded again below.
  if editable.bufnr and vim.api.nvim_buf_is_loaded(editable.bufnr) then
    return editable.bufnr, false
  end

  local path = editable.path
  if not path or path == "" then
    return nil, "editable source has no path"
  end

  local existing = M.find_loaded_buffer(path)
  if existing then
    editable.bufnr = existing
    return existing, false
  end

  -- A buffer that exists but is unloaded belongs to someone else (a quickfix
  -- entry, the argument list), unless it is one this module unloaded earlier.
  local existed = vim.fn.bufexists(path) == 1
  local bufnr = vim.fn.bufadd(path)
  if not bufnr or bufnr == 0 then
    return nil, "unable to create buffer for " .. tostring(path)
  end
  pcall(vim.api.nvim_set_option_value, "swapfile", false, { buf = bufnr })
  -- Loading the buffer emits the ':edit'-style file-info message
  -- ("path" [noeol] N lines, M bytes); long paths wrap the cmdline and
  -- block the queue advance behind a hit-enter prompt. Silence it.
  vim.cmd(string.format("silent call bufload(%d)", bufnr))
  if not vim.api.nvim_buf_is_loaded(bufnr) then
    return nil, "unable to load buffer for " .. tostring(path)
  end
  pcall(vim.api.nvim_set_option_value, "buflisted", true, { buf = bufnr })
  editable.bufnr = bufnr
  if existed and not unloaded_own_buffers[bufnr] then
    return bufnr, false
  end
  unloaded_own_buffers[bufnr] = nil
  editable.created_by_diffbandit = true
  return bufnr, true
end

function M.refresh_source_from_editable(source)
  local editable = source and source.editable
  local bufnr = editable and editable.bufnr
  if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then
    return source
  end
  source.lines = M.buffer_lines(bufnr)
  local format = text.buffer_format(bufnr, source.lines)
  source.text = text.encode(source.lines, format)
  source.eol = format.eol
  source.line_ending = format.line_ending
  source.bom = format.bom
  local filetype = vim.api.nvim_get_option_value("filetype", { buf = bufnr })
  if filetype and filetype ~= "" then
    source.filetype = filetype
  end
  return source
end

local function config_matches_filetype(config, filetype)
  local filetypes = config and config.filetypes
  if type(filetypes) ~= "table" then
    return true
  end
  return vim.tbl_contains(filetypes, filetype)
end

local function start_builtin_lsp_configs(bufnr, filetype)
  if not (vim.lsp and type(vim.lsp.get_configs) == "function" and type(vim.lsp.start) == "function") then
    return
  end
  local ok, configs = pcall(vim.lsp.get_configs)
  if not ok or type(configs) ~= "table" then
    return
  end
  for _, config in pairs(configs) do
    if type(config) == "table"
        and config.name
        and config_matches_filetype(config, filetype)
        and (type(vim.lsp.is_enabled) ~= "function" or vim.lsp.is_enabled(config.name)) then
      local copy = vim.deepcopy(config)
      local function start_config()
        pcall(vim.lsp.start, copy, {
          bufnr = bufnr,
          reuse_client = copy.reuse_client,
          silent = true,
          _root_markers = copy.root_markers,
        })
      end
      if type(copy.root_dir) == "function" then
        local root_fn = copy.root_dir
        copy.root_dir = nil
        local ok_root, root_dir = pcall(root_fn, bufnr, function(resolved_root_dir)
          copy.root_dir = resolved_root_dir
          vim.schedule(start_config)
        end)
        if ok_root and type(root_dir) == "string" then
          copy.root_dir = root_dir
          start_config()
        end
      else
        start_config()
      end
    end
  end
end

local function set_filetype_if_needed(bufnr, filetype)
  local current = vim.api.nvim_get_option_value("filetype", { buf = bufnr })
  if (not current or current == "") and filetype and filetype ~= "" then
    pcall(vim.api.nvim_set_option_value, "filetype", filetype, { buf = bufnr })
    current = filetype
  end
  return current
end

local function disable_buffer_diagnostics(bufnr)
  if not (vim.diagnostic and bufnr and vim.api.nvim_buf_is_valid(bufnr)) then
    return
  end
  if type(vim.diagnostic.enable) == "function" then
    pcall(vim.diagnostic.enable, false, { bufnr = bufnr })
  elseif type(vim.diagnostic.disable) == "function" then
    pcall(vim.diagnostic.disable, bufnr)
  end
  -- reset() fires DiagnosticChanged even for a buffer without diagnostics,
  -- and the runtime's statusline handler answers with a flushing redraw:
  -- the half-built layout would reach the screen mid-open (and on every file
  -- switch). Fresh panes have nothing to clear.
  if type(vim.diagnostic.reset) == "function" then
    local ok, existing = pcall(vim.diagnostic.get, bufnr)
    if not ok or (type(existing) == "table" and #existing > 0) then
      pcall(vim.diagnostic.reset, nil, bufnr)
    end
  end
end

local warmed_syntax = {}

--- Pre-load the Treesitter parser and compiled highlights query for `filetype`
--- during background prefetch so the first preview of that filetype doesn't
--- stall compiling queries synchronously.
function M.warm_syntax(filetype)
  if type(filetype) ~= "string" or filetype == "" or warmed_syntax[filetype] then
    return
  end
  warmed_syntax[filetype] = true
  local ts = vim.treesitter
  if not ts then
    return
  end
  local lang = ts.language and ts.language.get_lang and ts.language.get_lang(filetype) or filetype
  if not lang or lang == "" then
    return
  end
  if ts.language and ts.language.add and pcall(ts.language.add, lang) then
    if ts.query and ts.query.get then
      pcall(ts.query.get, lang, "highlights")
      pcall(ts.query.get, lang, "injections")
    end
  end
end

local function set_filetype_silent(bufnr, filetype)
  if vim.api.nvim_get_option_value("filetype", { buf = bufnr }) == filetype then
    return
  end
  local saved = vim.o.eventignore
  vim.o.eventignore = "FileType"
  pcall(vim.api.nvim_set_option_value, "filetype", filetype, { buf = bufnr })
  vim.o.eventignore = saved
end

local function set_nofile_syntax(bufnr, filetype)
  filetype = filetype or ""
  local current = vim.api.nvim_get_option_value("filetype", { buf = bufnr })
  local ts = vim.treesitter
  local ts_active = ts and ts.highlighter and ts.highlighter.active and ts.highlighter.active[bufnr] ~= nil
  if current == filetype and (filetype == "" or ts_active or vim.api.nvim_get_option_value("syntax", { buf = bufnr }) == filetype) then
    return
  end
  if filetype == "" then
    if ts and ts.stop then
      pcall(ts.stop, bufnr)
    end
    set_filetype_silent(bufnr, "")
    pcall(vim.api.nvim_set_option_value, "syntax", "", { buf = bufnr })
    return
  end
  local lang = ts and ts.language and ts.language.get_lang and ts.language.get_lang(filetype) or filetype
  if lang and ts and ts.start and pcall(ts.start, bufnr, lang) then
    warmed_syntax[filetype] = true
    set_filetype_silent(bufnr, filetype)
    return
  end
  if ts and ts.stop then
    pcall(ts.stop, bufnr)
  end
  set_filetype_silent(bufnr, filetype)
  pcall(vim.api.nvim_set_option_value, "syntax", filetype, { buf = bufnr })
end

function M.ensure_syntax_features(bufnr, filetype)
  if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then
    return
  end
  if vim.api.nvim_get_option_value("buftype", { buf = bufnr }) == "nofile" then
    set_nofile_syntax(bufnr, filetype)
  else
    set_filetype_if_needed(bufnr, filetype)
  end
  disable_buffer_diagnostics(bufnr)
end

function M.ensure_language_features(bufnr, filetype)
  if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then
    return
  end
  if vim.api.nvim_get_option_value("buftype", { buf = bufnr }) ~= "" then
    return
  end

  local current = set_filetype_if_needed(bufnr, filetype)
  if not current or current == "" then
    return
  end

  start_builtin_lsp_configs(bufnr, current)

  if vim.fn.exists(":LspStart") == 2 then
    pcall(vim.api.nvim_buf_call, bufnr, function()
      pcall(vim.cmd, "LspStart")
    end)
  end
end

function M.cleanup_created_buffer(editable, opts)
  opts = opts or {}
  local bufnr = editable and editable.bufnr
  if not (editable and editable.created_by_diffbandit and bufnr and vim.api.nvim_buf_is_valid(bufnr)) then
    return
  end
  if vim.api.nvim_get_option_value("modified", { buf = bufnr }) then
    if opts.discard_if_unchanged
        and editable.initial_changedtick
        and vim.api.nvim_buf_get_changedtick(bufnr) == editable.initial_changedtick then
      pcall(vim.api.nvim_set_option_value, "modified", false, { buf = bufnr })
    else
      pcall(vim.api.nvim_set_option_value, "bufhidden", "hide", { buf = bufnr })
      return
    end
  end
  if vim.api.nvim_get_option_value("modified", { buf = bufnr }) then
    pcall(vim.api.nvim_set_option_value, "bufhidden", "hide", { buf = bufnr })
    return
  end
  -- Unload rather than wipe: quickfix entries made since (in any list) point at
  -- this buffer number, and :cnext fails with E92 once it is gone.
  if pcall(vim.api.nvim_buf_delete, bufnr, { unload = true }) then
    unloaded_own_buffers[bufnr] = true
    pcall(vim.api.nvim_set_option_value, "buflisted", false, { buf = bufnr })
  end
end

return M
