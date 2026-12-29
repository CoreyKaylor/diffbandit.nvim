-- Local diff review comments and agent-friendly export (`diffbandit.review`).
do
  local review_mod = require("diffbandit.review")
  local diffbandit = require("diffbandit")
  local commands = require("diffbandit.commands")

  -- 1. Pure formatters: Rich Markdown (with nested backticks & old/deleted side),
  -- Compact Markdown, and JSON.
  local lr = review_mod.new(nil, { scope_label = "working tree" })
  lr.body = "Please address these edge cases."
  lr:add_comment("src/auth.rs", "RIGHT", 42, 44, "Empty token should return 401.", false, {
    { line = 42, text = "if token.is_empty() {" },
    { line = 43, text = "    return Ok(None);" },
    { line = 44, text = "}" },
  })
  lr:add_comment("src/auth.rs", "LEFT", nil, 10, "Why was rate-limit removed?", false, {
    { line = 10, text = "check_rate_limit(req)?;" },
  })
  lr:add_comment("README.md", "RIGHT", nil, 5, "Fix typo.", false, {
    { line = 5, text = "```bash" },
  })

  local md = lr:format_export("markdown")
  assert_true(md:find("## Review Summary\n\nPlease address these edge cases.", 1, true) ~= nil, "markdown summary")
  assert_true(md:find("### src/auth.rs", 1, true) ~= nil, "markdown file heading")
  assert_true(md:find("#### `src/auth.rs:L10` (old/deleted)", 1, true) ~= nil, "markdown LEFT side tag")
  assert_true(md:find("#### `src/auth.rs:L42-L44`\n```rust\n42 | if token.is_empty() {", 1, true) ~= nil, "markdown snippet with rust fence")
  assert_true(md:find("````markdown\n5 | ```bash\n````", 1, true) ~= nil, "markdown widens backtick fence")

  local compact = lr:format_export("compact")
  assert_true(compact:find("- `src/auth.rs:L10` (old/deleted): Why was rate-limit removed?", 1, true) ~= nil, "compact LEFT line")
  assert_true(compact:find("- `src/auth.rs:L42-L44`: Empty token should return 401.", 1, true) ~= nil, "compact range line")

  local json_str = lr:format_export("json")
  local parsed = vim.json.decode(json_str)
  assert_eq(parsed.scope, "working tree", "json scope")
  assert_eq(parsed.summary, "Please address these edge cases.", "json summary")
  assert_eq(#parsed.comments, 3, "json comment count")
  assert_eq(parsed.comments[1].start_line, 42, "json start_line")
  assert_eq(parsed.comments[1].line, 44, "json line")
  assert_eq(parsed.comments[2].side, "LEFT", "json LEFT side")

  local pr_md = review_mod.format_staged_pr_review(42, {
    body = "LGTM with nits",
    comments = {
      { path = "a.lua", side = "RIGHT", line = 7, body = "Rename var" },
    },
  }, "markdown")
  assert_true(pr_md:find("LGTM with nits", 1, true) ~= nil, "staged PR export includes summary")
  assert_true(pr_md:find("`a.lua:L7`", 1, true) ~= nil, "staged PR export includes location")

  -- 2. Command completion for `:DiffBandit review`.
  local top_comp = commands.complete("r", "DiffBandit r", #"DiffBandit r")
  assert_eq(vim.tbl_contains(top_comp, "review"), true, ":DiffBandit completes review")
  local sub_comp = commands.complete("", "DiffBandit review ", #"DiffBandit review ")
  assert_eq(vim.tbl_contains(sub_comp, "export"), true, ":DiffBandit review completes export")
  assert_eq(vim.tbl_contains(sub_comp, "copy"), true, ":DiffBandit review completes copy")
  local fmt_comp = commands.complete("", "DiffBandit review copy ", #"DiffBandit review copy ")
  assert_eq(vim.tbl_contains(fmt_comp, "json"), true, ":DiffBandit review copy completes formats")

  -- 3. End-to-end DiffBandit session with local review comments, EOL extmarks,
  -- copy, file write, edit/delete, and close guard.
  local dir = vim.fn.tempname() .. "_diffbandit_local_review_spec"
  vim.fn.mkdir(dir, "p")
  local left_file = dir .. "/old.lua"
  local right_file = dir .. "/new.lua"
  vim.fn.writefile({
    "local function check(x)",
    "  return x ~= nil",
    "end",
  }, left_file)
  vim.fn.writefile({
    "local function check(x)",
    "  if x == '' then",
    "    return true",
    "  end",
    "  return x ~= nil",
    "end",
  }, right_file)

  local session, err = diffbandit.files(left_file, right_file)
  assert(session ~= nil, "opened diff session: " .. tostring(err))
  assert(session.local_review ~= nil, "local_review attached automatically")

  local rev = session.local_review
  local c1 = rev:add_comment(right_file, "RIGHT", 2, 3, "Empty string should return false", false, {
    { line = 2, text = "  if x == '' then" },
    { line = 3, text = "    return true" },
  })
  assert(c1 ~= nil, "added local comment")
  assert_eq(rev:has_unexported_work(), true, "marks review dirty after adding comment")
  assert_eq(rev:sidebar_badge(right_file), "✎1", "sidebar badge reflects count")

  -- Verify Bezier-safe EOL extmarks (never virt_lines).
  local marks = vim.api.nvim_buf_get_extmarks(session.right_buf, review_mod.NS, 0, -1, { details = true })
  assert_eq(#marks, 1, "one inline extmark painted on right buffer")
  assert_eq(marks[1][2], 2, "extmark anchored on 0-based line 2 (1-based line 3)")
  assert_eq(marks[1][4].virt_text_pos, "eol", "extmark uses eol virt_text only")
  assert_eq(marks[1][4].virt_lines, nil, "extmark never inserts virt_lines")

  -- Open drawer, inbox (pre-positioned on matching comment!), and export modal cleanly.
  local c2 = rev:add_comment(right_file, "RIGHT", nil, 5, "Second comment on line 5", false, {
    { line = 5, text = "  return x ~= nil" },
  })
  assert(c2 ~= nil, "added second local comment")

  vim.api.nvim_set_current_win(session.right_win)
  vim.api.nvim_win_set_cursor(session.right_win, { 5, 0 })
  local ibuf, iwin = rev:open_inbox()
  assert(ibuf ~= nil and iwin ~= nil, "comment inbox opened")
  assert_eq(vim.api.nvim_win_get_cursor(iwin)[1], 2, "inbox opens on comment matching cursor line")
  pcall(vim.api.nvim_win_close, iwin, true)

  -- Suggestion composer widens fence when code contains triple backticks.
  local sbuf, swin = rev:open_composer("suggestion", {
    path = "README.md",
    side = "RIGHT",
    start_line = 5,
    line = 7,
    lines = { "```bash", "cargo test", "```" },
    code_context = {
      { line = 5, text = "```bash" },
      { line = 6, text = "cargo test" },
      { line = 7, text = "```" },
    },
  })
  local slines = vim.api.nvim_buf_get_lines(sbuf, 0, -1, false)
  assert_eq(slines[1], "````suggestion", "suggestion composer widens fence for nested backticks")
  assert_eq(slines[3], "cargo test", "suggestion composer includes full selected block")
  pcall(vim.api.nvim_win_close, swin, true)

  vim.api.nvim_set_current_win(session.right_win)
  vim.api.nvim_win_set_cursor(session.right_win, { 3, 0 })
  local dbuf, dwin = rev:open_drawer()
  assert(dbuf ~= nil and dwin ~= nil, "comment drawer opened on commented line")
  pcall(vim.api.nvim_win_close, dwin, true)

  local ebuf, ewin = rev:open_export_modal()
  assert(ebuf ~= nil and ewin ~= nil, "export modal opened")
  local elines = table.concat(vim.api.nvim_buf_get_lines(ebuf, 0, -1, false), "\n")
  assert_true(elines:find("[1:Markdown]", 1, true) ~= nil, "export modal shows format bar")
  assert_true(elines:find("Empty string should return false", 1, true) ~= nil, "export modal renders live preview")
  pcall(vim.api.nvim_win_close, ewin, true)

  -- Update comment, quick-copy, and write to file.
  assert_eq(rev:update_comment(c1.id, "Empty string must return false!"), true, "updated comment")
  assert_eq(rev:has_unexported_work(), true, "update marks dirty again")

  local copied = rev:quick_copy("markdown")
  assert_true(copied:find("Empty string must return false!", 1, true) ~= nil, "quick_copy formats updated comment")
  assert_eq(rev:has_unexported_work(), false, "quick_copy clears dirty_since_export")
  assert_eq(vim.fn.getreg('"'), copied, "copied text stored in register")

  local out_path = dir .. "/agent_feedback.md"
  local written, werr = rev:write_to_file(out_path, copied)
  assert_eq(werr, nil, "write_to_file succeeded")
  assert_eq(written, out_path, "wrote to expected path")
  local disk = table.concat(vim.fn.readfile(out_path), "\n")
  assert_true(disk:find("Empty string must return false!", 1, true) ~= nil, "disk export matches")

  -- Since already exported, confirm_close allows closing without prompt.
  assert_eq(rev:confirm_close(), true, "confirm_close succeeds when already exported")
  session:close()

  vim.fn.delete(dir, "rf")
end
