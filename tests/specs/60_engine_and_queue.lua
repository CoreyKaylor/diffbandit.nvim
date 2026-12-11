-- Suite: public engine API (diffbandit.engine) and custom-source queue viewer (diffbandit.open_queue)

do
  local diffbandit = require("diffbandit")
  local engine = require("diffbandit.engine")
  local native = require("diffbandit.native")

  assert_eq(diffbandit.engine, engine, "diffbandit.engine aliases require('diffbandit.engine')")

  local function run_engine_suite()
    local old_lines = {
      "local function greet(name)",
      "  local msg = 'hello ' .. name",
      "  print(msg)",
      "  return msg",
      "end",
    }
    local new_lines = {
      "local function greet(name, loud)",
      "  local msg = 'hello ' .. name",
      "  if loud then msg = msg:upper() end",
      "  print(msg)",
      "  return msg",
      "end",
    }
    local old_text = table.concat(old_lines, "\n") .. "\n"
    local new_text = table.concat(new_lines, "\n") .. "\n"

    local ranges = engine.compare_lines(old_lines, new_lines)
    assert_eq(#ranges, 2, "compare_lines detects 2 changed ranges")
    assert_eq(ranges[1].start1, 0, "first range start1")
    assert_eq(ranges[1].end1, 1, "first range end1")
    assert_eq(ranges[1].start2, 0, "first range start2")
    assert_eq(ranges[1].end2, 1, "first range end2")
    assert_eq(ranges[2].start1, 2, "second range start1")
    assert_eq(ranges[2].end1, 2, "second range end1 (pure insertion)")
    assert_eq(ranges[2].start2, 2, "second range start2")
    assert_eq(ranges[2].end2, 3, "second range end2")

    local hunks = engine.compute_hunks(old_text, new_text, { word_diff = true })
    assert_eq(#hunks, 2, "compute_hunks detects 2 hunks")
    assert_eq(hunks[1].kind, "change", "first hunk is a change")
    assert_eq(hunks[2].kind, "add", "second hunk is an add")
    assert_eq(type(hunks[1].word_changes), "table", "word_diff populates word_changes")

    local hunks_from_lines = engine.compute_hunks_from_lines(old_lines, new_lines, { word_diff = true })
    assert_eq(vim.deep_equal(hunks, hunks_from_lines), true, "compute_hunks and compute_hunks_from_lines match")

    local spans = engine.changed_spans("  local x = 1", "  local x = 2", {
      ignore_whitespace = false,
      word_diff = true,
    })
    assert_eq(#spans.left > 0 and #spans.right > 0, true, "changed_spans returns intra-line spans")

    local clean = engine.resolve_simple("a\nb\nc\n", "A\nb\nc\n", "a\nb\nC\n")
    assert_eq(clean.resolved, true, "non-overlapping 3-way merge resolves cleanly")
    assert_eq(clean.text, "A\nb\nC\n", "resolved 3-way merge text matches")

    local clean_lines = engine.resolve_simple_lines({ "a", "b", "c" }, { "A", "b", "c" }, { "a", "b", "C" })
    assert_eq(clean_lines.resolved, true, "resolve_simple_lines resolves cleanly")
    assert_eq(vim.deep_equal(clean_lines.lines, { "A", "b", "C" }), true, "resolve_simple_lines output matches")

    local conflict = engine.resolve_simple("a\nb\nc\n", "a\nX\nc\n", "a\nY\nc\n")
    assert_eq(conflict.resolved, false, "conflicting 3-way merge reports unresolved")

    return {
      ranges = ranges,
      hunks = hunks,
      spans = spans,
      clean = clean,
      conflict = conflict,
    }
  end

  -- Always exercise the pure-Lua backend.
  local saved_native_flag = vim.g.diffbandit_native
  vim.g.diffbandit_native = false
  native.reset()
  assert_eq(engine.backend(), "lua", "engine.backend() reports 'lua' when native is disabled")
  local lua_results = run_engine_suite()

  -- When the native library is available in this test environment, verify exact parity.
  vim.g.diffbandit_native = saved_native_flag
  native.reset()
  if engine.backend() == "rust" then
    local rust_results = run_engine_suite()
    assert_eq(vim.deep_equal(rust_results.ranges, lua_results.ranges), true, "Rust/Lua compare_lines parity")
    assert_eq(vim.deep_equal(rust_results.hunks, lua_results.hunks), true, "Rust/Lua compute_hunks parity")
    assert_eq(vim.deep_equal(rust_results.spans, lua_results.spans), true, "Rust/Lua changed_spans parity")
    assert_eq(vim.deep_equal(rust_results.clean, lua_results.clean), true, "Rust/Lua resolve_simple clean parity")
    assert_eq(rust_results.conflict.resolved, lua_results.conflict.resolved, "Rust/Lua resolve_simple conflict parity")
  end
end

do
  local diffbandit = require("diffbandit")
  local panel_mod = require("diffbandit.panel")

  -- Validation errors
  local bad1, err1 = diffbandit.open_queue(nil)
  assert_eq(bad1, nil, "open_queue rejects nil spec")
  assert_ne(err1, nil, "open_queue returns error message for nil spec")

  local bad2, err2 = diffbandit.open_queue({ files = {}, load = function() end })
  assert_eq(bad2, nil, "open_queue rejects empty files list")
  assert_ne(err2, nil, "open_queue returns error message for empty files")

  local bad3, err3 = diffbandit.open_queue({ files = { "a.lua" } })
  assert_eq(bad3, nil, "open_queue rejects missing load callback")
  assert_ne(err3, nil, "open_queue returns error message for missing load")

  -- Non-git temporary directory to prove zero git coupling.
  local tmpdir = vim.fn.tempname() .. "_diffbandit_custom_queue"
  vim.fn.mkdir(tmpdir, "p")
  local alpha_path = tmpdir .. "/alpha.lua"
  local beta_path = tmpdir .. "/beta.lua"
  vim.fn.writefile({ "local a = 2", "return a" }, alpha_path)
  vim.fn.writefile({ "local b = 20", "return b" }, beta_path)

  -- Pre-load beta.lua into a Neovim buffer with an unsaved edit to confirm live buffer reuse.
  vim.cmd.tabnew()
  local origin_tab = vim.api.nvim_get_current_tabpage()
  local beta_buf = vim.fn.bufadd(beta_path)
  vim.fn.bufload(beta_buf)
  vim.api.nvim_buf_set_lines(beta_buf, 0, -1, false, { "local b = 99 -- unsaved", "return b" })

  local queue_events = {}
  local augroup = vim.api.nvim_create_augroup("DiffBanditCustomQueueTest", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = augroup,
    pattern = "DiffBanditQueueChanged",
    callback = function(ev)
      queue_events[#queue_events + 1] = ev.data
    end,
  })

  local load_calls = 0
  local refresh_calls = 0
  local current_files = {
    { path = "alpha.lua", status = "M" },
    { path = "beta.lua", status = "M" },
    { path = "deleted.lua", status = "D" },
  }

  local session, open_err = diffbandit.open_queue({
    title = "HG Review",
    subtitle = "rev 42",
    vcs = "hg",
    root = tmpdir,
    files = current_files,
    index = "beta.lua",
    load = function(entry)
      load_calls = load_calls + 1
      if entry.path == "alpha.lua" then
        return {
          left = { text = "local a = 1\nreturn a\n", ref_label = "rev 42" },
          right = "disk",
        }
      elseif entry.path == "beta.lua" then
        return {
          left = { lines = { "local b = 10", "return b" }, ref_label = "rev 42" },
          right = "disk",
        }
      else
        return {
          left = { text = "old line\n", ref_label = "rev 42" },
          right = nil,
        }
      end
    end,
    on_refresh = function()
      refresh_calls = refresh_calls + 1
      return {
        { path = "alpha.lua", status = "M" },
        { path = "beta.lua", status = "M" },
      }
    end,
  })

  assert_eq(open_err, nil, "open_queue opens cleanly without a git repo")
  assert_ne(session, nil, "open_queue returns a live session")

  local snap = assert(diffbandit.get_session())
  assert_eq(snap.vcs, "hg", "custom queue exposes caller-supplied vcs label")
  assert_eq(snap.file_index, 2, "index='beta.lua' selects entry 2")
  assert_eq(snap.file_count, 3, "file_count reflects custom queue entries")
  assert_eq(snap.right_buf, beta_buf, "live 'disk' side reuses the already-loaded buffer")
  assert_eq(snap.is_right_editable, true, "'disk' right side is editable by default")
  assert_eq(snap.is_left_editable, false, "snapshot left side is read-only")
  assert_eq(vim.api.nvim_buf_get_lines(session.right_buf, 0, 1, false)[1], "local b = 99 -- unsaved",
    "unsaved edits in the live buffer are visible immediately")

  -- Panel opens automatically for multi-file queues and toggles cleanly.
  assert_eq(panel_mod.is_open(session), true, "file panel opens by default when #files > 1")
  assert_eq(diffbandit.commit_panel(), true, "commit_panel() toggles panel on custom queue")
  assert_eq(panel_mod.is_open(session), false, "panel hides on toggle")
  assert_eq(session:focus_commit_panel_for_current_file(), true, "focus_commit_panel_for_current_file re-opens panel")
  assert_eq(panel_mod.is_open(session), true, "panel is open again")

  -- Edit the live right buffer and persist to disk with :write.
  vim.api.nvim_buf_set_lines(session.right_buf, 0, -1, false, { "local b = 123", "return b" })
  vim.api.nvim_buf_call(session.right_buf, function()
    vim.cmd("silent write")
  end)
  assert_eq(vim.fn.readfile(beta_path)[1], "local b = 123", "edits on 'disk' pane save directly to disk")

  -- Queue navigation and goto_file work with relative and absolute paths.
  assert_eq(diffbandit.goto_file("alpha.lua"), true, "goto_file jumps by relative path")
  assert_eq(diffbandit.get_session_files().file_index, 1, "file_index updated to 1")
  assert_eq(diffbandit.goto_file(beta_path), true, "goto_file jumps by absolute path normalized against root")
  assert_eq(diffbandit.get_session_files().file_index, 2, "file_index updated to 2")
  assert_eq(session:goto_next_file(), true, "goto_next_file steps to entry 3 (nil right side)")
  assert_eq(diffbandit.get_session_files().file_index, 3, "file_index updated to 3")

  -- Custom refresh updates entries, clears cache, and emits DiffBanditQueueChanged.
  assert_eq(panel_mod.refresh_git_queue(session), true, "refresh_git_queue runs custom on_refresh")
  assert_eq(refresh_calls, 1, "on_refresh callback was invoked")
  assert_eq(diffbandit.get_session_files().file_count, 2, "queue entries updated after refresh")
  assert_eq(#queue_events, 1, "DiffBanditQueueChanged emitted on custom refresh")

  -- Close session cleanly.
  assert_eq(diffbandit.close(), true, "close() disposes custom queue session")
  assert_eq(vim.api.nvim_get_current_tabpage(), origin_tab, "close() returns to origin tab")

  -- Read-only mode + explicit buffer side.
  local scratch_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(scratch_buf, 0, -1, false, { "scratch line" })
  local ro_session = assert(diffbandit.open_queue({
    root = tmpdir,
    read_only = true,
    files = { "alpha.lua" },
    load = function()
      return {
        left = { bufnr = scratch_buf, editable = false, label = "scratch" },
        right = "disk",
      }
    end,
  }))
  local ro_snap = assert(diffbandit.get_session())
  assert_eq(ro_snap.is_right_editable, false, "read_only=true keeps 'disk' side non-editable")
  assert_eq(panel_mod.is_open(ro_session), false, "single-file custom queue keeps panel closed by default")
  diffbandit.close()

  pcall(vim.api.nvim_del_augroup_by_id, augroup)
  pcall(vim.api.nvim_buf_delete, beta_buf, { force = true })
  pcall(vim.api.nvim_buf_delete, scratch_buf, { force = true })
  pcall(vim.cmd, "tabclose")
  vim.fn.delete(tmpdir, "rf")
end
