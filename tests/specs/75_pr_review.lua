-- GitHub PR Browser & Interactive Review Workbench (`:DiffBandit pr [NUMBER]`).
-- Pure-Lua `gh` backend (tested via DIFFBANDIT_GH_BIN mock script + temp git repo).
do
  local gh = require("diffbandit.pr.gh")
  local diffbandit = require("diffbandit")
  local commands = require("diffbandit.commands")
  local uv = vim.uv or vim.loop

  -- 1. Pure helpers: base64, REST review payload, Actions log cleaning.
  local decoded, berr = gh.decode_base64("SGVsbG8sIERpZmZCYW5kaXQhCg==")
  assert_eq(berr, nil, "base64 decode succeeds")
  assert_eq(decoded, "Hello, DiffBandit!\n", "base64 payload matches")

  local payload = gh.build_review_payload("abc1234", "request_changes", "Please fix", {
    { path = "a.rs", side = "right", start_line = 10, line = 10, body = "single line" },
    { path = "b.rs", side = "RIGHT", start_line = 4, line = 7, body = "multi line" },
  })
  assert_eq(payload.event, "REQUEST_CHANGES", "review event uppercased")
  assert_eq(payload.commit_id, "abc1234", "commit_id preserved")
  assert_eq(#payload.comments, 2, "two review comments encoded")
  assert_eq(payload.comments[1].start_line, nil, "single-line comment omits start_line")
  assert_eq(payload.comments[1].start_side, nil, "single-line comment omits start_side")
  assert_eq(payload.comments[2].start_line, 4, "multi-line comment includes start_line")
  assert_eq(payload.comments[2].start_side, "RIGHT", "multi-line comment includes start_side")

  local cleaned = gh.clean_actions_log_lines(
    "unit\tSet up\t2026-12-15T10:00:01.000Z booting\n" ..
    "unit\tRun tests\t2026-12-15T10:00:02.123Z test_guard ... FAILED\n" ..
    "unit\tRun tests\t2026-12-15T10:00:02.200Z ##[error]exit 101\n"
  )
  assert_eq(cleaned[1], "booting", "strips job/step/timestamp prefix")
  assert_eq(cleaned[2], "test_guard ... FAILED", "preserves failure message")
  assert_eq(gh.find_ci_failure_line(cleaned), 2, "auto-scrolls to first FAILED line")

  -- 2. Command completion includes `pr` and its filter flags.
  local top_comp = commands.complete("p", "DiffBandit p", #"DiffBandit p")
  assert_eq(vim.tbl_contains(top_comp, "pr"), true, ":DiffBandit completes pr")
  local pr_flags = commands.complete("--", "DiffBandit pr --", #"DiffBandit pr --")
  assert_eq(vim.tbl_contains(pr_flags, "--review-requested"), true, ":DiffBandit pr completes filter flags")

  -- 3. End-to-end PR Browser + PR Review with real temp git repo & mock `gh`.
  if vim.fn.has("unix") == 1 then
    local dir = vim.fn.tempname() .. "_diffbandit_pr_spec"
    vim.fn.mkdir(dir .. "/src", "p")

    local function git_run(args)
      local argv = { "git", "-C", dir }
      for _, a in ipairs(args) do
        argv[#argv + 1] = a
      end
      local r = vim.system(argv, {
        text = true,
        env = { GIT_CONFIG_GLOBAL = "/dev/null", GIT_CONFIG_NOSYSTEM = "1" },
      }):wait(10000)
      assert(r.code == 0, "git failed: " .. tostring(r.stderr))
      return vim.trim(r.stdout or "")
    end

    git_run({ "init", "-b", "main" })
    git_run({ "config", "user.name", "Tester" })
    git_run({ "config", "user.email", "tester@example.com" })
    git_run({ "config", "commit.gpgsign", "false" })

    vim.fn.writefile({
      "fn handle(req: &str) -> usize {",
      "    let len = req.len();",
      "    len",
      "}",
    }, dir .. "/src/server.rs")
    vim.fn.writefile({ "# Demo" }, dir .. "/README.md")
    git_run({ "add", "." })
    git_run({ "commit", "-m", "initial" })
    local base_oid = git_run({ "rev-parse", "HEAD" })

    git_run({ "checkout", "-b", "feat/pr-42" })
    vim.fn.writefile({
      "fn handle(req: &str) -> usize {",
      "    if req.is_empty() {",
      "        return 0;",
      "    }",
      "    req.trim().len()",
      "}",
    }, dir .. "/src/server.rs")
    git_run({ "add", "src/server.rs" })
    git_run({ "commit", "-m", "feat: guard empty requests" })
    local c1_oid = git_run({ "rev-parse", "HEAD" })

    vim.fn.writefile({ "# Demo", "", "Documents empty request guard." }, dir .. "/README.md")
    git_run({ "add", "README.md" })
    git_run({ "commit", "-m", "docs: document empty guard" })
    local head_oid = git_run({ "rev-parse", "HEAD" })

    -- Return to main with dirty local WIP file to prove ZERO worktree disruption.
    git_run({ "checkout", "main" })
    vim.fn.writefile({ "keep untouched" }, dir .. "/local_wip.txt")

    local gh_log = dir .. "/gh_calls.log"
    local review_out = dir .. "/submitted_review.json"
    local gh_script = dir .. "/mock_gh.sh"
    local script = string.format([=[#!/usr/bin/env bash
set -euo pipefail
echo "GH: $*" >> %q
if [[ "${1:-}" == "repo" && "${2:-}" == "view" ]]; then
  echo '{"nameWithOwner":"acme/demo"}'
  exit 0
fi
if [[ "${1:-}" == "pr" && "${2:-}" == "list" ]]; then
  cat <<'EOF'
[
  {
    "number": 42,
    "title": "Guard empty requests",
    "state": "OPEN",
    "isDraft": false,
    "author": {"login": "alice"},
    "headRefName": "feat/pr-42",
    "baseRefName": "main",
    "headRefOid": %q,
    "baseRefOid": %q,
    "additions": 6,
    "deletions": 1,
    "changedFiles": 2,
    "reviewDecision": "REVIEW_REQUIRED",
    "updatedAt": "2026-12-15T12:00:00Z",
    "url": "https://github.com/acme/demo/pull/42",
    "labels": [{"name": "bugfix"}],
    "body": "Adds empty guard.",
    "statusCheckRollup": [
      {"name": "clippy", "status": "COMPLETED", "conclusion": "SUCCESS", "detailsUrl": "https://github.com/acme/demo/actions/runs/55511/job/1"},
      {"name": "unit-tests", "status": "COMPLETED", "conclusion": "FAILURE", "detailsUrl": "https://github.com/acme/demo/actions/runs/55511/job/2"}
    ]
  }
]
EOF
  exit 0
fi
if [[ "${1:-}" == "run" && "${2:-}" == "view" ]]; then
  printf "unit-tests\tRun\t2026-12-15T12:00:00Z setup\nunit-tests\tRun\t2026-12-15T12:00:01Z test_empty_guard ... FAILED\n"
  exit 0
fi
if [[ "${1:-}" == "api" && "${2:-}" == "graphql" ]]; then
  ALL="$*"
  if [[ "$ALL" == *"markFileAsViewed"* ]]; then
    echo '{"data":{"markFileAsViewed":{"pullRequest":{"id":"PR_42"}}}}'
    exit 0
  fi
  if [[ "$ALL" == *"unmarkFileAsViewed"* ]]; then
    echo '{"data":{"unmarkFileAsViewed":{"pullRequest":{"id":"PR_42"}}}}'
    exit 0
  fi
  if [[ "$ALL" == *"resolveReviewThread"* ]]; then
    echo '{"data":{"resolveReviewThread":{"thread":{"id":"T_1","isResolved":true}}}}'
    exit 0
  fi
  if [[ "$ALL" == *"addPullRequestReviewThreadReply"* ]]; then
    echo "REPLY_SENT" >> %q
    echo '{"data":{"addPullRequestReviewThreadReply":{"comment":{"id":"RC_NEW"}}}}'
    exit 0
  fi
  cat <<'EOF'
{
  "data": {
    "viewer": {"login": "corey"},
    "repository": {
      "pullRequest": {
        "id": "PR_42",
        "number": 42,
        "title": "Guard empty requests",
        "body": "Adds empty request guard.",
        "state": "OPEN",
        "isDraft": false,
        "url": "https://github.com/acme/demo/pull/42",
        "updatedAt": "2026-12-15T12:00:00Z",
        "additions": 6,
        "deletions": 1,
        "changedFiles": 2,
        "reviewDecision": "REVIEW_REQUIRED",
        "baseRefName": "main",
        "baseRefOid": %q,
        "headRefName": "feat/pr-42",
        "headRefOid": %q,
        "author": {"login": "alice"},
        "labels": {"nodes": [{"name": "bugfix"}]},
        "commits": {"nodes": [
          {"commit": {"oid": %q, "abbreviatedOid": %q, "messageHeadline": "feat: guard empty requests", "committedDate": "2026-12-15T10:00:00Z", "author": {"name": "Alice", "user": {"login": "alice"}}}},
          {"commit": {"oid": %q, "abbreviatedOid": %q, "messageHeadline": "docs: document empty guard", "committedDate": "2026-12-15T11:30:00Z", "author": {"name": "Alice", "user": {"login": "alice"}}}}
        ]},
        "files": {"nodes": [
          {"path": "README.md", "additions": 2, "deletions": 0, "changeType": "MODIFIED", "viewerViewedState": "UNVIEWED"},
          {"path": "src/server.rs", "additions": 4, "deletions": 1, "changeType": "MODIFIED", "viewerViewedState": "UNVIEWED"}
        ]},
        "reviews": {"nodes": [
          {"id": "REV_1", "state": "COMMENTED", "body": "Initial pass", "submittedAt": "2026-12-15T10:30:00Z", "author": {"login": "corey"}, "commit": {"oid": %q}}
        ]},
        "comments": {"nodes": [
          {"id": "TC_1", "body": "Ready for review!", "createdAt": "2026-12-15T11:45:00Z", "author": {"login": "alice"}}
        ]},
        "reviewThreads": {"nodes": [
          {
            "id": "T_1",
            "isResolved": false,
            "isOutdated": false,
            "path": "src/server.rs",
            "line": 2,
            "originalLine": 2,
            "startLine": null,
            "originalStartLine": null,
            "diffSide": "RIGHT",
            "comments": {"nodes": [
              {"id": "RC_1", "databaseId": 101, "body": "Trim before checking is_empty?", "createdAt": "2026-12-15T10:31:00Z", "authorAssociation": "OWNER", "diffHunk": "", "isMinimized": false, "author": {"login": "corey"}}
            ]}
          }
        ]},
        "latestCommit": {"nodes": [
          {"commit": {"statusCheckRollup": {"state": "FAILURE", "contexts": {"nodes": [
            {"__typename": "CheckRun", "name": "clippy", "status": "COMPLETED", "conclusion": "SUCCESS", "detailsUrl": "https://github.com/acme/demo/actions/runs/55511/job/1", "checkSuite": {"workflowRun": {"databaseId": 55511, "workflow": {"name": "CI"}}}},
            {"__typename": "CheckRun", "name": "unit-tests", "status": "COMPLETED", "conclusion": "FAILURE", "detailsUrl": "https://github.com/acme/demo/actions/runs/55511/job/2", "checkSuite": {"workflowRun": {"databaseId": 55511, "workflow": {"name": "CI"}}}}
          ]}}}}
        ]}
      }
    }
  }
}
EOF
  exit 0
fi
if [[ "${1:-}" == "api" && "${2:-}" == *"/pulls/42/reviews" ]]; then
  cat > %q
  echo '{"id": 999}'
  exit 0
fi
echo '{}'
]=], gh_log, head_oid, base_oid, gh_log, base_oid, head_oid, c1_oid, c1_oid:sub(1, 7), head_oid, head_oid:sub(1, 7), c1_oid, review_out)

    vim.fn.writefile(vim.split(script, "\n", { plain = true }), gh_script)
    uv.fs_chmod(gh_script, 493) -- 0755

    local prev_gh = vim.env.DIFFBANDIT_GH_BIN
    vim.env.DIFFBANDIT_GH_BIN = gh_script

    local ok, err = pcall(function()
      -- 3a. Open PR Browser workspace.
      local browser, b_err = diffbandit.git_prs({ root = dir })
      assert(browser, "PR browser opens: " .. tostring(b_err))
      assert_eq(browser.kind, "prs", "browser view kind is prs")
      assert_eq(#browser.visible_prs, 1, "browser lists PR #42")
      assert_eq(browser.visible_prs[1].number, 42, "PR number 42")

      -- 3b. Open PR #42 Review Mode directly.
      local session, s_err = diffbandit.git_pr(42, { root = dir, preferred_path = "src/server.rs" })
      assert(session, "PR review session opens: " .. tostring(s_err))
      local review = session.pr_review
      assert(review ~= nil, "session has pr_review controller attached")
      assert_eq(review:current_path(), "src/server.rs", "opens at preferred_path src/server.rs")

      -- Verify ZERO working-tree disruption.
      assert_eq(git_run({ "rev-parse", "--abbrev-ref", "HEAD" }), "main", "branch remains on main")
      assert_eq(vim.fn.readfile(dir .. "/local_wip.txt")[1], "keep untouched", "local WIP untouched")

      -- 3c. Bezier-safe inline thread EOL extmark painted on line 2 (zero virt_lines).
      local pr_ns = vim.api.nvim_get_namespaces()["DiffBanditPrThreads"]
      local marks = vim.api.nvim_buf_get_extmarks(session.right_buf, pr_ns, 0, -1, { details = true })
      assert_eq(#marks >= 1, true, "inline thread extmark painted on right_buf")
      assert_eq(marks[1][2], 1, "extmark is on 0-based line 1 (L2)")
      assert_eq(marks[1][4].virt_lines, nil, "never inserts virt_lines (Bezier-safe)")
      assert_eq(marks[1][4].virt_text_pos, "eol", "renders pill at EOL")

      -- 3d. Scope cycling: Full PR -> Single Commit -> Since Last Review -> Full PR.
      assert_eq(review.scope_kind, "full", "starts in full PR scope")
      review:cycle_scope()
      assert_eq(review.scope_kind, "commit", "cycles to single commit scope")
      review:cycle_scope()
      assert_eq(review.scope_kind, "since_last_review", "cycles to since_last_review scope")
      assert_eq(#session.file_queue.entries, 1, "since_last_review shows only README.md")
      assert_eq(session.file_queue.entries[1].path, "README.md", "since_last_review file is README.md")
      review:cycle_scope()
      assert_eq(review.scope_kind, "full", "cycles back to full PR scope")

      -- 3e. Viewed state toggle & sidebar badge.
      assert_eq(review:viewed_state_for("src/server.rs"), "UNVIEWED", "initially unviewed")
      assert_eq(review:toggle_viewed("src/server.rs"), true, "marks file viewed via gh")
      assert_eq(review:viewed_state_for("src/server.rs"), "VIEWED", "viewed state updated")

      -- 3f. Stage inline comments (single-line + multi-line) and a reply locally; verify exit guard & refresh preservation.
      review:stage_comment("src/server.rs", "RIGHT", 2, 2, "Check trim() first")
      review:stage_comment("src/server.rs", "RIGHT", 2, 4, "```suggestion\n    if req.trim().is_empty() {\n        return 0;\n    }\n```")
      review:stage_reply("T_1", "src/server.rs", 2, "Agreed!")
      assert_eq(review:staged_count(), 3, "3 locally staged drafts")
      assert_eq(review:has_unsent_drafts(), true, "unsent drafts guard active")

      review:refresh()
      assert_eq(review:staged_count(), 3, "refresh preserves locally staged drafts")

      -- 3g. Jump PR-wide to thread & verify CI failed log helper.
      assert_eq(review:jump_thread(1), true, "PR-wide thread jump succeeds")
      local log_lines, focus_line = gh.fetch_failed_check_log(dir, 55511)
      assert(log_lines and #log_lines >= 2, "fetched failed CI log")
      assert_eq(focus_line, 2, "auto-scrolled to FAILED line")

      -- 3h. Atomic review submission sends single REST review + GraphQL reply.
      review.staged.event = "REQUEST_CHANGES"
      review.staged.body = "One small trim fix needed."
      local sub_ok, sub_err = gh.submit_staged_review(
        dir, review.details.owner, review.details.repo, 42, review.details.head_oid, review.staged
      )
      assert_eq(sub_ok, true, "atomic submit succeeds: " .. tostring(sub_err))

      local submitted = vim.json.decode(table.concat(vim.fn.readfile(review_out), "\n"))
      assert_eq(submitted.event, "REQUEST_CHANGES", "REST review event sent")
      assert_eq(submitted.body, "One small trim fix needed.", "REST review body sent")
      assert_eq(#submitted.comments, 2, "both inline comments sent atomically")
      assert_eq(submitted.comments[1].start_line, nil, "single-line omits start_line")
      assert_eq(submitted.comments[2].start_line, 2, "multi-line sends start_line=2")
      assert_eq(submitted.comments[2].line, 4, "multi-line sends line=4")

      local calls_text = table.concat(vim.fn.readfile(gh_log), "\n")
      assert_eq(calls_text:find("REPLY_SENT", 1, true) ~= nil, true, "GraphQL reply mutation sent")

      -- Clean up session & browser.
      review.force_closing = true
      session:close()
      browser:close()

      -- 3i. PR browser respects navigation.close_key (e.g. <C-c>).
      local pr_view_mod = require("diffbandit.pr.view")
      local custom_cfg = require("diffbandit.config").apply({ navigation = { close_key = "<C-c>" } })
      local cbrowser, cberr = pr_view_mod.open(custom_cfg, { root = dir, filter = "open" }, {})
      assert(cbrowser, "custom close_key PR browser opened: " .. tostring(cberr))
      local q_map, cc_map
      vim.api.nvim_buf_call(cbrowser.list_buf, function()
        local m1 = vim.fn.maparg("q", "n", false, true)
        q_map = m1.buffer == 1 and m1 or nil
        local m2 = vim.fn.maparg("<C-c>", "n", false, true)
        cc_map = m2.buffer == 1 and m2 or nil
      end)
      assert_eq(q_map, nil, "PR browser frees q when close_key is <C-c>")
      assert_eq(type(cc_map and cc_map.callback), "function", "PR browser binds custom close_key")
      cc_map.callback()
      assert_eq(cbrowser:is_open(), false, "PR browser custom close_key closes view")
    end)

    vim.env.DIFFBANDIT_GH_BIN = prev_gh
    vim.fn.delete(dir, "rf")
    if not ok then
      error(err)
    end
  end
end
