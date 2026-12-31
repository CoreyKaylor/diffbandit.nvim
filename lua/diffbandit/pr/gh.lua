-- Pure-Lua GitHub Pull Request backend powered strictly by the `gh` CLI
-- (and local `git` for non-disruptive object access). Zero native/FFI
-- dependencies; respects `DIFFBANDIT_GH_BIN` for deterministic testing.
local M = {}

M.FILTERS = {
  { id = "review_requested", label = "Review Req" },
  { id = "open", label = "Open" },
  { id = "mine", label = "Mine" },
  { id = "drafts", label = "Drafts" },
  { id = "closed", label = "Closed" },
}

local function gh_bin()
  local override = vim.env.DIFFBANDIT_GH_BIN
  if override and override ~= "" then
    return override
  end
  return "gh"
end

M.gh_bin = gh_bin

local function run_cmd(argv, opts)
  opts = opts or {}
  local ok, obj_or_err = pcall(function()
    local sys_opts = { text = opts.text ~= false }
    if opts.cwd and opts.cwd ~= "" then
      sys_opts.cwd = opts.cwd
    end
    if opts.stdin ~= nil then
      sys_opts.stdin = opts.stdin
    end
    return vim.system(argv, sys_opts):wait(opts.timeout or 30000)
  end)
  if not ok then
    local msg = tostring(obj_or_err)
    if argv[1] == gh_bin() and (msg:find("ENOENT", 1, true) or msg:find("not executable", 1, true)) then
      return nil, "GitHub CLI (`gh`) not found on PATH — install from https://cli.github.com and run `gh auth login`"
    end
    return nil, msg
  end
  local obj = obj_or_err
  if obj.code ~= 0 then
    local stderr = vim.trim(obj.stderr or "")
    local stdout = vim.trim(obj.stdout or "")
    local detail = stderr ~= "" and stderr or stdout
    if detail == "" then
      detail = string.format("command `%s` exited with code %d", table.concat(argv, " "), obj.code or -1)
    end
    return nil, detail
  end
  return obj.stdout or "", nil
end

local function run_gh(cwd, args, opts)
  local argv = { gh_bin() }
  for _, a in ipairs(args) do
    argv[#argv + 1] = a
  end
  local call_opts = vim.tbl_extend("force", {}, opts or {}, { cwd = cwd })
  return run_cmd(argv, call_opts)
end

local function json_decode(raw)
  local ok, val = pcall(vim.json.decode, raw or "")
  if not ok then
    return nil, "failed to parse JSON from gh: " .. tostring(val)
  end
  return val, nil
end

local function json_null(v)
  return v == nil or v == vim.NIL
end

local function str_or(v, default)
  if json_null(v) then
    return default
  end
  return tostring(v)
end

local function num_or(v, default)
  if json_null(v) then
    return default
  end
  return tonumber(v) or default
end

-- Pure-Lua base64 decode fallback (Neovim 0.10+ also has vim.base64.decode).
local B64_MAP = {}
do
  local chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  for i = 1, #chars do
    B64_MAP[chars:byte(i)] = i - 1
  end
end

function M.decode_base64(input)
  local cleaned = (input or ""):gsub("%s+", "")
  if vim.base64 and type(vim.base64.decode) == "function" then
    local ok, decoded = pcall(vim.base64.decode, cleaned)
    if ok then
      return decoded, nil
    end
  end
  local out = {}
  local i = 1
  local len = #cleaned
  while i <= len do
    local a = B64_MAP[cleaned:byte(i)]
    local b = B64_MAP[cleaned:byte(i + 1)]
    local c_byte = cleaned:byte(i + 2)
    local d_byte = cleaned:byte(i + 3)
    if not a or not b then
      return nil, "invalid base64 payload"
    end
    local c = c_byte and c_byte ~= 61 and B64_MAP[c_byte] or nil
    local d = d_byte and d_byte ~= 61 and B64_MAP[d_byte] or nil
    local n = a * 262144 + b * 4096 + (c or 0) * 64 + (d or 0)
    out[#out + 1] = string.char(math.floor(n / 65536) % 256)
    if c then
      out[#out + 1] = string.char(math.floor(n / 256) % 256)
    end
    if d then
      out[#out + 1] = string.char(n % 256)
    end
    i = i + 4
  end
  return table.concat(out), nil
end

function M.detect_repo(cwd)
  local out, err = run_gh(cwd, { "repo", "view", "--json", "nameWithOwner" })
  if not out then
    return nil, err
  end
  local data, jerr = json_decode(out)
  if not data then
    return nil, jerr
  end
  local nwo = str_or(data.nameWithOwner, "")
  local owner, name = nwo:match("^([^/]+)/([^/]+)$")
  if not owner or not name then
    return nil, "could not resolve GitHub owner/repo from `gh repo view`"
  end
  return { owner = owner, name = name, full_name = nwo }, nil
end

local function normalize_check_state(status, conclusion)
  local conc = (conclusion or ""):upper()
  local stat = (status or ""):upper()
  if conc == "SUCCESS" or conc == "NEUTRAL" or conc == "SKIPPED" then
    return "pass"
  elseif conc == "FAILURE" or conc == "TIMED_OUT" or conc == "ACTION_REQUIRED" or conc == "STARTUP_FAILURE" then
    return "fail"
  elseif conc == "CANCELLED" or conc == "STALE" then
    return "neutral"
  elseif stat == "IN_PROGRESS" or stat == "QUEUED" or stat == "PENDING" or stat == "WAITING" or stat == "REQUESTED" then
    return "pending"
  elseif stat == "SUCCESS" then
    return "pass"
  elseif stat == "FAILURE" or stat == "ERROR" then
    return "fail"
  end
  return "pending"
end

local function extract_run_id_from_url(url)
  if not url or url == "" then
    return nil
  end
  local id = url:match("/actions/runs/(%d+)")
  return id and tonumber(id) or nil
end

local function summarize_checks(checks)
  local summary = { total = #(checks or {}), passed = 0, failed = 0, pending = 0, state = "none", failed_names = {} }
  for _, c in ipairs(checks or {}) do
    if c.state == "pass" then
      summary.passed = summary.passed + 1
    elseif c.state == "fail" then
      summary.failed = summary.failed + 1
      summary.failed_names[#summary.failed_names + 1] = c.name
    elseif c.state == "pending" then
      summary.pending = summary.pending + 1
    end
  end
  if summary.failed > 0 then
    summary.state = "fail"
  elseif summary.pending > 0 then
    summary.state = "pending"
  elseif summary.passed > 0 then
    summary.state = "pass"
  end
  return summary
end

M.summarize_checks = summarize_checks

local function parse_rollup_checks(nodes)
  local checks = {}
  for _, raw in ipairs(nodes or {}) do
    if type(raw) == "table" then
      local typename = str_or(raw.__typename, "")
      local name, status, conclusion, url, run_id, workflow
      if typename == "StatusContext" then
        name = str_or(raw.context, "status")
        status = str_or(raw.state, "")
        conclusion = status
        url = str_or(raw.targetUrl, nil)
      else
        name = str_or(raw.name, str_or(raw.context, "check"))
        status = str_or(raw.status, str_or(raw.state, ""))
        conclusion = str_or(raw.conclusion, "")
        url = str_or(raw.detailsUrl, str_or(raw.targetUrl, nil))
        local suite = not json_null(raw.checkSuite) and raw.checkSuite or nil
        local wfr = suite and not json_null(suite.workflowRun) and suite.workflowRun or nil
        if wfr then
          run_id = num_or(wfr.databaseId, nil)
          if not json_null(wfr.workflow) then
            workflow = str_or(wfr.workflow.name, nil)
          end
        end
      end
      run_id = run_id or extract_run_id_from_url(url)
      checks[#checks + 1] = {
        name = name,
        workflow = workflow,
        status = status,
        conclusion = conclusion,
        state = normalize_check_state(status, conclusion),
        url = url,
        run_id = run_id,
      }
    end
  end
  return checks
end

function M.list_prs(cwd, filter)
  filter = filter or "open"
  local args = {
    "pr", "list",
    "--limit", "50",
    "--json", "number,title,state,isDraft,author,headRefName,baseRefName,headRefOid,baseRefOid,additions,deletions,changedFiles,reviewDecision,updatedAt,url,labels,body,statusCheckRollup",
  }
  if filter == "review_requested" then
    vim.list_extend(args, { "--state", "open", "--search", "review-requested:@me" })
  elseif filter == "open" then
    vim.list_extend(args, { "--state", "open" })
  elseif filter == "mine" then
    vim.list_extend(args, { "--state", "open", "--author", "@me" })
  elseif filter == "drafts" then
    vim.list_extend(args, { "--state", "open", "--draft" })
  elseif filter == "closed" then
    vim.list_extend(args, { "--state", "closed" })
  end

  local out, err = run_gh(cwd, args)
  if not out then
    return nil, err
  end
  local raw_list, jerr = json_decode(out)
  if not raw_list then
    return nil, jerr
  end
  local prs = {}
  for _, item in ipairs(raw_list or {}) do
    local labels = {}
    for _, l in ipairs(not json_null(item.labels) and item.labels or {}) do
      local n = str_or(l.name, "")
      if n ~= "" then
        labels[#labels + 1] = n
      end
    end
    local checks = parse_rollup_checks(not json_null(item.statusCheckRollup) and item.statusCheckRollup or {})
    prs[#prs + 1] = {
      number = num_or(item.number, 0),
      title = str_or(item.title, ""),
      state = str_or(item.state, "OPEN"),
      is_draft = item.isDraft == true,
      author = not json_null(item.author) and str_or(item.author.login, "ghost") or "ghost",
      head_ref = str_or(item.headRefName, ""),
      base_ref = str_or(item.baseRefName, ""),
      head_oid = str_or(item.headRefOid, ""),
      base_oid = str_or(item.baseRefOid, ""),
      additions = num_or(item.additions, 0),
      deletions = num_or(item.deletions, 0),
      changed_files = num_or(item.changedFiles, 0),
      review_decision = str_or(item.reviewDecision, nil),
      updated_at = str_or(item.updatedAt, ""),
      url = str_or(item.url, ""),
      labels = labels,
      body = str_or(item.body, ""),
      checks = checks,
      ci = summarize_checks(checks),
    }
  end
  return prs, nil
end

local PR_DETAILS_QUERY = [[
query($owner: String!, $repo: String!, $number: Int!) {
  viewer { login }
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      id
      number
      title
      body
      state
      isDraft
      url
      updatedAt
      additions
      deletions
      changedFiles
      reviewDecision
      baseRefName
      baseRefOid
      headRefName
      headRefOid
      author { login }
      labels(first: 20) { nodes { name } }
      commits(first: 100) {
        nodes {
          commit {
            oid
            abbreviatedOid
            messageHeadline
            committedDate
            author { name user { login } }
          }
        }
      }
      files(first: 100) {
        nodes {
          path
          additions
          deletions
          changeType
          viewerViewedState
        }
      }
      reviews(first: 50) {
        nodes {
          id
          state
          body
          submittedAt
          author { login }
          commit { oid }
        }
      }
      comments(first: 50) {
        nodes {
          id
          body
          createdAt
          author { login }
        }
      }
      reviewThreads(first: 100) {
        nodes {
          id
          isResolved
          isOutdated
          path
          line
          originalLine
          startLine
          originalStartLine
          diffSide
          comments(first: 30) {
            nodes {
              id
              databaseId
              body
              createdAt
              authorAssociation
              diffHunk
              isMinimized
              author { login }
            }
          }
        }
      }
      latestCommit: commits(last: 1) {
        nodes {
          commit {
            statusCheckRollup {
              state
              contexts(first: 50) {
                nodes {
                  __typename
                  ... on CheckRun {
                    name
                    status
                    conclusion
                    detailsUrl
                    checkSuite { workflowRun { databaseId workflow { name } } }
                  }
                  ... on StatusContext {
                    context
                    state
                    targetUrl
                  }
                }
              }
            }
          }
        }
      }
    }
  }
}
]]

function M.fetch_pr_details(cwd, owner, repo, number)
  local out, err = run_gh(cwd, {
    "api", "graphql",
    "-f", "query=" .. PR_DETAILS_QUERY,
    "-f", "owner=" .. owner,
    "-f", "repo=" .. repo,
    "-F", "number=" .. tostring(number),
  })
  if not out then
    return nil, err
  end
  local payload, jerr = json_decode(out)
  if not payload then
    return nil, jerr
  end
  if payload.errors and #payload.errors > 0 then
    local msgs = {}
    for _, e in ipairs(payload.errors) do
      msgs[#msgs + 1] = str_or(e.message, "GraphQL error")
    end
    return nil, table.concat(msgs, "; ")
  end
  local data = payload.data or {}
  local viewer = not json_null(data.viewer) and str_or(data.viewer.login, "") or ""
  local pr = not json_null(data.repository) and not json_null(data.repository.pullRequest)
    and data.repository.pullRequest or nil
  if not pr then
    return nil, string.format("Pull request #%s not found in %s/%s", tostring(number), owner, repo)
  end

  local labels = {}
  for _, l in ipairs((not json_null(pr.labels) and pr.labels.nodes) or {}) do
    local n = str_or(l.name, "")
    if n ~= "" then
      labels[#labels + 1] = n
    end
  end

  local commits = {}
  for _, node in ipairs((not json_null(pr.commits) and pr.commits.nodes) or {}) do
    local c = not json_null(node.commit) and node.commit or nil
    if c then
      local author_obj = not json_null(c.author) and c.author or {}
      local login = not json_null(author_obj.user) and str_or(author_obj.user.login, nil) or nil
      commits[#commits + 1] = {
        oid = str_or(c.oid, ""),
        short_oid = str_or(c.abbreviatedOid, str_or(c.oid, ""):sub(1, 7)),
        subject = str_or(c.messageHeadline, ""),
        date = str_or(c.committedDate, ""),
        author = login or str_or(author_obj.name, "unknown"),
      }
    end
  end

  local files = {}
  local viewed_map = {}
  for _, f in ipairs((not json_null(pr.files) and pr.files.nodes) or {}) do
    local path = str_or(f.path, "")
    local vs = str_or(f.viewerViewedState, "UNVIEWED")
    files[#files + 1] = {
      path = path,
      additions = num_or(f.additions, 0),
      deletions = num_or(f.deletions, 0),
      change_type = str_or(f.changeType, "MODIFIED"),
      viewed_state = vs,
    }
    viewed_map[path] = vs
  end

  local reviews = {}
  local last_viewer_review_oid = nil
  for _, r in ipairs((not json_null(pr.reviews) and pr.reviews.nodes) or {}) do
    local author = not json_null(r.author) and str_or(r.author.login, "ghost") or "ghost"
    local commit_oid = not json_null(r.commit) and str_or(r.commit.oid, nil) or nil
    reviews[#reviews + 1] = {
      id = str_or(r.id, ""),
      state = str_or(r.state, "COMMENTED"),
      body = str_or(r.body, ""),
      submitted_at = str_or(r.submittedAt, ""),
      author = author,
      commit_oid = commit_oid,
    }
    if viewer ~= "" and author == viewer and commit_oid and commit_oid ~= "" then
      last_viewer_review_oid = commit_oid
    end
  end

  local comments = {}
  for _, cm in ipairs((not json_null(pr.comments) and pr.comments.nodes) or {}) do
    comments[#comments + 1] = {
      id = str_or(cm.id, ""),
      body = str_or(cm.body, ""),
      created_at = str_or(cm.createdAt, ""),
      author = not json_null(cm.author) and str_or(cm.author.login, "ghost") or "ghost",
    }
  end

  local threads = {}
  for _, th in ipairs((not json_null(pr.reviewThreads) and pr.reviewThreads.nodes) or {}) do
    local tcomments = {}
    for _, tc in ipairs((not json_null(th.comments) and th.comments.nodes) or {}) do
      tcomments[#tcomments + 1] = {
        id = str_or(tc.id, ""),
        database_id = num_or(tc.databaseId, nil),
        body = str_or(tc.body, ""),
        created_at = str_or(tc.createdAt, ""),
        author = not json_null(tc.author) and str_or(tc.author.login, "ghost") or "ghost",
        author_association = str_or(tc.authorAssociation, ""),
        diff_hunk = str_or(tc.diffHunk, ""),
        is_minimized = tc.isMinimized == true,
      }
    end
    local line = num_or(th.line, nil) or num_or(th.originalLine, nil)
    local start_line = num_or(th.startLine, nil) or num_or(th.originalStartLine, nil)
    threads[#threads + 1] = {
      id = str_or(th.id, ""),
      is_resolved = th.isResolved == true,
      is_outdated = th.isOutdated == true,
      path = str_or(th.path, ""),
      line = line,
      start_line = start_line,
      side = str_or(th.diffSide, "RIGHT"):upper(),
      comments = tcomments,
    }
  end

  local check_nodes = {}
  local latest = not json_null(pr.latestCommit) and pr.latestCommit.nodes or {}
  if latest[1] and not json_null(latest[1].commit) and not json_null(latest[1].commit.statusCheckRollup) then
    local contexts = latest[1].commit.statusCheckRollup.contexts
    if not json_null(contexts) and contexts.nodes then
      check_nodes = contexts.nodes
    end
  end
  local checks = parse_rollup_checks(check_nodes)

  return {
    owner = owner,
    repo = repo,
    viewer = viewer,
    id = str_or(pr.id, ""),
    number = num_or(pr.number, number),
    title = str_or(pr.title, ""),
    body = str_or(pr.body, ""),
    state = str_or(pr.state, "OPEN"),
    is_draft = pr.isDraft == true,
    url = str_or(pr.url, ""),
    updated_at = str_or(pr.updatedAt, ""),
    additions = num_or(pr.additions, 0),
    deletions = num_or(pr.deletions, 0),
    changed_files = num_or(pr.changedFiles, #files),
    review_decision = str_or(pr.reviewDecision, nil),
    base_ref = str_or(pr.baseRefName, "main"),
    base_oid = str_or(pr.baseRefOid, ""),
    head_ref = str_or(pr.headRefName, ""),
    head_oid = str_or(pr.headRefOid, ""),
    author = not json_null(pr.author) and str_or(pr.author.login, "ghost") or "ghost",
    labels = labels,
    commits = commits,
    files = files,
    viewed_map = viewed_map,
    reviews = reviews,
    last_viewer_review_oid = last_viewer_review_oid,
    comments = comments,
    threads = threads,
    checks = checks,
    ci = summarize_checks(checks),
  }, nil
end

local function git_has_object(root, oid)
  if not root or not oid or oid == "" then
    return false
  end
  local out = run_cmd({ "git", "-C", root, "cat-file", "-e", oid .. "^{commit}" })
  return out ~= nil
end

-- Ensure PR commits exist in local git object store WITHOUT touching the
-- checked-out branch or working tree.
function M.ensure_pr_objects_local(root, base_ref, base_oid, head_oid, number)
  if not root or root == "" then
    return false
  end
  local need_head = head_oid and head_oid ~= "" and not git_has_object(root, head_oid)
  local need_base = base_oid and base_oid ~= "" and not git_has_object(root, base_oid)
  if need_head and number then
    run_cmd({ "git", "-C", root, "fetch", "--no-tags", "origin", string.format("pull/%d/head", number) })
  end
  if need_base and base_ref and base_ref ~= "" then
    run_cmd({ "git", "-C", root, "fetch", "--no-tags", "origin", base_ref })
  end
  return git_has_object(root, head_oid) and git_has_object(root, base_oid)
end

function M.commit_parent(root, oid)
  if not root or not oid or oid == "" then
    return nil
  end
  local out = run_cmd({ "git", "-C", root, "rev-parse", "--verify", oid .. "^" })
  if out then
    return vim.trim(out)
  end
  return nil
end

function M.diff_file_entries(root, left_oid, right_oid)
  if not root or not right_oid or right_oid == "" then
    return nil, "missing revision"
  end
  local argv
  if left_oid and left_oid ~= "" then
    argv = { "git", "-C", root, "diff", "--name-status", "--find-renames", left_oid, right_oid }
  else
    argv = { "git", "-C", root, "diff-tree", "--no-commit-id", "--name-status", "-r", "--root", right_oid }
  end
  local out, err = run_cmd(argv)
  if not out then
    return nil, err
  end
  local entries = {}
  for line in out:gmatch("[^\r\n]+") do
    local code, p1, p2 = line:match("^([A-Z]%d*)\t([^\t]+)\t?(.*)$")
    if code and p1 then
      local c = code:sub(1, 1)
      if (c == "R" or c == "C") and p2 and p2 ~= "" then
        entries[#entries + 1] = { path = p2, old_path = p1, status = c }
      else
        entries[#entries + 1] = { path = p1, status = c }
      end
    end
  end
  return entries, nil
end

-- Read file blob at `oid:path` from local git, falling back to `gh api`
-- base64 contents endpoint when local objects aren't available.
function M.read_blob(root, owner, repo, oid, path)
  if not oid or oid == "" or not path or path == "" then
    return nil, nil
  end
  if root and root ~= "" then
    local spec = oid .. ":" .. path
    local out = run_cmd({ "git", "-C", root, "show", spec }, { text = false })
    if out ~= nil then
      out = require("diffbandit.git").maybe_smudge_lfs(root, spec, out)
      return out, nil
    end
  end
  if owner and repo then
    local endpoint = string.format("repos/%s/%s/contents/%s?ref=%s", owner, repo, path, oid)
    local out, err = run_gh(root, { "api", endpoint })
    if not out then
      -- 404 means file didn't exist on this side (added/deleted).
      if tostring(err):find("404", 1, true) then
        return nil, nil
      end
      return nil, err
    end
    local obj = json_decode(out)
    if obj and type(obj.content) == "string" then
      return M.decode_base64(obj.content)
    end
  end
  return nil, nil
end

function M.set_file_viewed(cwd, pr_node_id, path, viewed)
  local op = viewed and "markFileAsViewed" or "unmarkFileAsViewed"
  local mutation = string.format(
    "mutation($id: ID!, $path: String!) { %s(input: {pullRequestId: $id, path: $path}) { pullRequest { id } } }",
    op
  )
  local out, err = run_gh(cwd, {
    "api", "graphql",
    "-f", "query=" .. mutation,
    "-f", "id=" .. pr_node_id,
    "-f", "path=" .. path,
  })
  if not out then
    return false, err
  end
  return true, nil
end

function M.set_thread_resolved(cwd, thread_id, resolved)
  local op = resolved and "resolveReviewThread" or "unresolveReviewThread"
  local mutation = string.format(
    "mutation($threadId: ID!) { %s(input: {threadId: $threadId}) { thread { id isResolved } } }",
    op
  )
  local out, err = run_gh(cwd, {
    "api", "graphql",
    "-f", "query=" .. mutation,
    "-f", "threadId=" .. thread_id,
  })
  if not out then
    return false, err
  end
  return true, nil
end

function M.add_pr_comment(cwd, number, body)
  local out, err = run_gh(cwd, { "pr", "comment", tostring(number), "--body-file", "-" }, { stdin = body })
  if not out then
    return false, err
  end
  return true, nil
end

function M.reply_to_thread(cwd, thread_id, body)
  local mutation = "mutation($threadId: ID!, $body: String!) { addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: $threadId, body: $body}) { comment { id } } }"
  local out, err = run_gh(cwd, {
    "api", "graphql",
    "-f", "query=" .. mutation,
    "-f", "threadId=" .. thread_id,
    "-f", "body=" .. body,
  })
  if not out then
    return false, err
  end
  return true, nil
end

-- Build the GitHub REST review payload (pure, unit-testable).
function M.build_review_payload(commit_oid, event, body, comments)
  local formatted = {}
  for _, c in ipairs(comments or {}) do
    local item = {
      path = c.path,
      line = c.line,
      side = (c.side or "RIGHT"):upper(),
      body = c.body,
    }
    -- GitHub REST API rejects start_line == line; only emit for multi-line ranges.
    if c.start_line and c.start_line < c.line then
      item.start_line = c.start_line
      item.start_side = item.side
    end
    formatted[#formatted + 1] = item
  end
  local payload = {
    commit_id = commit_oid,
    event = (event or "COMMENT"):upper(),
    body = body or "",
  }
  if #formatted > 0 then
    payload.comments = formatted
  end
  return payload
end

-- Submit staged inline comments + review summary atomically via REST, and
-- staged thread replies via GraphQL.
function M.submit_staged_review(cwd, owner, repo, number, commit_oid, staged)
  staged = staged or {}
  local event = (staged.event or "COMMENT"):upper()
  local body = vim.trim(staged.body or "")
  local comments = staged.comments or {}
  local replies = staged.replies or {}

  local need_rest = (#comments > 0) or (body ~= "") or (event ~= "COMMENT")
  if need_rest then
    local payload = M.build_review_payload(commit_oid, event, body, comments)
    local encoded = vim.json.encode(payload)
    local endpoint = string.format("repos/%s/%s/pulls/%d/reviews", owner, repo, number)
    local out, err = run_gh(cwd, {
      "api", endpoint,
      "--method", "POST",
      "-H", "Accept: application/vnd.github+json",
      "--input", "-",
    }, { stdin = encoded })
    if not out then
      return false, err
    end
  end

  for _, r in ipairs(replies) do
    local ok, err = M.reply_to_thread(cwd, r.thread_id, r.body)
    if not ok then
      return false, "review submitted, but thread reply failed: " .. tostring(err)
    end
  end

  return true, nil
end

-- Clean GitHub Actions `job\tstep\t<ISO-timestamp> ` prefixes for readability.
function M.clean_actions_log_line(line)
  local stripped = line:gsub("^[^\t]*\t[^\t]*\t", "")
  stripped = stripped:gsub("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d%.?%d*Z%s?", "")
  return stripped
end

function M.clean_actions_log_lines(raw)
  local lines = {}
  for line in (raw or ""):gmatch("([^\r\n]*)\r?\n?") do
    if line ~= "" or #lines > 0 then
      lines[#lines + 1] = M.clean_actions_log_line(line)
    end
  end
  while #lines > 0 and lines[#lines] == "" do
    lines[#lines] = nil
  end
  return lines
end

function M.find_ci_failure_line(lines)
  for idx, line in ipairs(lines or {}) do
    if line:find("##[error]", 1, true)
        or line:find("FAILED", 1, true)
        or line:find("panicked at", 1, true)
        or line:find("error[E", 1, true)
        or line:find("FAIL:", 1, true) then
      return idx
    end
  end
  return 1
end

function M.fetch_failed_check_log(cwd, run_id)
  if not run_id then
    return nil, "no GitHub Actions workflow run ID available for this check"
  end
  local out, err = run_gh(cwd, { "run", "view", tostring(run_id), "--log-failed" })
  if not out then
    return nil, err
  end
  local lines = M.clean_actions_log_lines(out)
  if #lines == 0 then
    return { "(no failed log output returned)" }, 1
  end
  return lines, M.find_ci_failure_line(lines)
end

function M.checkout_pr(cwd, number)
  local out, err = run_gh(cwd, { "pr", "checkout", tostring(number) })
  if not out then
    return false, err
  end
  return true, nil
end

function M.open_in_browser(cwd, number)
  local out, err = run_gh(cwd, { "pr", "view", tostring(number), "--web" })
  if not out then
    return false, err
  end
  return true, nil
end

return M
