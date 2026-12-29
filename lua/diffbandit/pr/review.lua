-- Interactive GitHub Pull Request Review Mode for DiffBandit:
-- Wraps a standard DiffBandit read-only review Session (keeping full Kitty
-- Bezier connectors, cell fallback, minimaps, syntax highlighting, and word
-- diffs intact) with GitHub-synced Viewed state, 3 diff scopes, Bezier-safe
-- EOL inline thread pills, locally staged comments/suggestions/replies, and
-- floating modals (Composer, Thread Drawer, Inbox, Overview, CI Checks & Logs,
-- Atomic Submit Review, and Unsent-Draft Exit Guard).
local config_mod = require("diffbandit.config")
local gh = require("diffbandit.pr.gh")
local hex = require("diffbandit.util.hex")
local nvim = require("diffbandit.util.nvim")
local ui = require("diffbandit.util.ui")
local source_mod = require("diffbandit.util.source")
local keyhelp = require("diffbandit.util.keyhelp")
local graph_overlay = require("diffbandit.util.graph_overlay")

local M = {}

local PR_THREAD_NS = vim.api.nvim_create_namespace("DiffBanditPrThreads")
local MODAL_NS = vim.api.nvim_create_namespace("DiffBanditPrModal")
local line_builder = graph_overlay.line_builder

local function short_oid(oid)
  if not oid or oid == "" then
    return ""
  end
  return oid:sub(1, 7)
end

local function snippet(text, max_len)
  max_len = max_len or 48
  local first = vim.trim((text or ""):match("^[^\r\n]*") or "")
  return ui.truncate_dotted(first, max_len)
end

local function change_type_to_status(ct)
  local u = (ct or ""):upper()
  if u == "ADDED" then
    return "A"
  elseif u == "DELETED" then
    return "D"
  elseif u == "RENAMED" then
    return "R"
  end
  return "M"
end

local function open_float(title, lines, marks, opts)
  opts = opts or {}
  local editable = opts.editable == true
  local width = opts.width or math.min(math.max(64, math.floor(vim.o.columns * 0.72)), math.max(40, vim.o.columns - 6))
  local height = opts.height or math.min(math.max(12, #(lines or {}) + 2), math.max(8, vim.o.lines - 6))

  local buf = vim.api.nvim_create_buf(false, true)
  nvim.set_buffer_options(buf, {
    buftype = "nofile",
    bufhidden = "wipe",
    swapfile = false,
    modifiable = true,
    filetype = opts.filetype or "diffbandit-pr-modal",
  })
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines or { "" })
  if marks and #marks > 0 then
    for _, m in ipairs(marks) do
      pcall(vim.api.nvim_buf_add_highlight, buf, MODAL_NS, m[4], m[1], m[2], m[3])
    end
  end
  if not editable then
    nvim.set_buffer_options(buf, { modifiable = false })
  end

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = math.max(1, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(1, math.floor((vim.o.columns - width) / 2)),
    width = width,
    height = height,
    style = "minimal",
    border = "rounded",
    title = " " .. tostring(title) .. " ",
    title_pos = "center",
    footer = opts.footer and (" " .. opts.footer .. " ") or nil,
    footer_pos = opts.footer and "center" or nil,
    zindex = 260,
  })
  pcall(vim.api.nvim_set_option_value, "cursorline", not editable, { win = win })
  pcall(vim.api.nvim_set_option_value, "wrap", opts.wrap ~= false, { win = win })
  pcall(vim.api.nvim_set_option_value, "linebreak", true, { win = win })

  local function close()
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
  end

  if not editable then
    local close_lhs
    if opts.close_key == nil then
      close_lhs = "q"
    elseif opts.close_key and opts.close_key ~= "" then
      close_lhs = opts.close_key
    end
    for _, lhs in ipairs({ "<Esc>", close_lhs or "" }) do
      if lhs ~= "" then
        vim.keymap.set("n", lhs, close, { buffer = buf, nowait = true, silent = true })
      end
    end
  end
  return buf, win, close
end

local PrReview = {}
PrReview.__index = PrReview

function M.new(root, details, opts)
  opts = opts or {}
  local self = setmetatable({
    root = root,
    details = details,
    scope_kind = "full", -- "full" | "commit" | "since_last_review"
    commit_idx = math.max(1, #(details.commits or {})),
    filter_unviewed = false,
    filter_threads = false,
    hide_resolved = false,
    staged = {
      event = "COMMENT",
      body = "",
      comments = {},
      replies = {},
      next_id = 1,
    },
    session = nil,
    augroup = nil,
    hex_opts = opts.hex_opts or {},
    force_closing = false,
  }, PrReview)
  return self
end

function PrReview:close_key()
  return config_mod.close_key(self.session and self.session.config or nil)
end

function PrReview:staged_count()
  return #self.staged.comments + #self.staged.replies
end

function PrReview:has_unsent_drafts()
  return self:staged_count() > 0 or vim.trim(self.staged.body or "") ~= ""
end

function PrReview:stage_comment(path, side, start_line, line, body)
  body = vim.trim(body or "")
  if body == "" then
    return nil
  end
  local id = self.staged.next_id
  self.staged.next_id = id + 1
  local entry = {
    id = id,
    path = path,
    side = (side or "RIGHT"):upper(),
    start_line = (start_line and start_line < line) and start_line or nil,
    line = line,
    body = body,
  }
  self.staged.comments[#self.staged.comments + 1] = entry
  self:sync_ui()
  return entry
end

function PrReview:stage_reply(thread_id, path, line, body)
  body = vim.trim(body or "")
  if body == "" then
    return nil
  end
  local id = self.staged.next_id
  self.staged.next_id = id + 1
  local entry = {
    id = id,
    thread_id = thread_id,
    path = path,
    line = line,
    body = body,
  }
  self.staged.replies[#self.staged.replies + 1] = entry
  self:sync_ui()
  return entry
end

function PrReview:delete_staged_comment(id)
  for idx, c in ipairs(self.staged.comments) do
    if c.id == id then
      table.remove(self.staged.comments, idx)
      self:sync_ui()
      return true
    end
  end
  return false
end

function PrReview:delete_staged_reply(id)
  for idx, r in ipairs(self.staged.replies) do
    if r.id == id then
      table.remove(self.staged.replies, idx)
      self:sync_ui()
      return true
    end
  end
  return false
end

function PrReview:unresolved_count(path)
  local count = 0
  for _, th in ipairs(self.details.threads or {}) do
    if not th.is_resolved and (not path or th.path == path) then
      count = count + 1
    end
  end
  return count
end

function PrReview:draft_count(path)
  local count = 0
  for _, c in ipairs(self.staged.comments) do
    if not path or c.path == path then
      count = count + 1
    end
  end
  for _, r in ipairs(self.staged.replies) do
    if not path or r.path == path then
      count = count + 1
    end
  end
  return count
end

function PrReview:viewed_counts()
  local viewed, total = 0, #(self.details.files or {})
  for _, f in ipairs(self.details.files or {}) do
    if f.viewed_state == "VIEWED" then
      viewed = viewed + 1
    end
  end
  return viewed, total
end

function PrReview:viewed_state_for(path)
  return (self.details.viewed_map and self.details.viewed_map[path]) or "UNVIEWED"
end

function PrReview:can_since_last_review()
  local oid = self.details.last_viewer_review_oid
  return oid ~= nil and oid ~= "" and oid ~= self.details.head_oid
end

function PrReview:scope_descriptor()
  local d = self.details
  if self.scope_kind == "commit" and #(d.commits or {}) > 0 then
    local idx = math.max(1, math.min(self.commit_idx, #d.commits))
    local c = d.commits[idx]
    local parent = gh.commit_parent(self.root, c.oid) or ""
    return {
      label = string.format("Commit %d/%d (%s)", idx, #d.commits, c.short_oid),
      left_oid = parent,
      right_oid = c.oid,
      left_header = parent ~= "" and ("PARENT " .. short_oid(parent)) or "EMPTY",
      right_header = string.format("COMMIT %d/%d (%s)", idx, #d.commits, c.short_oid),
      subject = c.subject,
    }
  elseif self.scope_kind == "since_last_review" and self:can_since_last_review() then
    local prev = d.last_viewer_review_oid
    return {
      label = "Since Last Review (" .. short_oid(prev) .. "→" .. short_oid(d.head_oid) .. ")",
      left_oid = prev,
      right_oid = d.head_oid,
      left_header = "LAST REVIEW (" .. short_oid(prev) .. ")",
      right_header = "HEAD " .. d.head_ref .. " (" .. short_oid(d.head_oid) .. ")",
    }
  end
  return {
    label = "Full PR (" .. d.base_ref .. " → " .. d.head_ref .. ")",
    left_oid = d.base_oid,
    right_oid = d.head_oid,
    left_header = "BASE " .. d.base_ref .. " (" .. short_oid(d.base_oid) .. ")",
    right_header = "HEAD " .. d.head_ref .. " (" .. short_oid(d.head_oid) .. ")",
  }
end

function PrReview:sidebar_badge(path)
  local vs = self:viewed_state_for(path)
  local check = vs == "VIEWED" and "[✓]" or (vs == "DISMISSED" and "[!]" or "[ ]")
  local open_th = self:unresolved_count(path)
  local drafts = self:draft_count(path)
  local right_parts = {}
  if open_th > 0 then
    right_parts[#right_parts + 1] = "◆" .. tostring(open_th)
  end
  if drafts > 0 then
    right_parts[#right_parts + 1] = "✎" .. tostring(drafts)
  end
  return check, vs, table.concat(right_parts, " ")
end

function PrReview:progress_card_lines()
  local d = self.details
  local sc = self:scope_descriptor()
  local viewed, total = self:viewed_counts()
  local open_th = self:unresolved_count()
  local drafts = self:staged_count()
  local ci = d.ci or { total = 0, failed = 0, pending = 0, passed = 0 }
  local ci_str = ci.total == 0 and "CI: none"
    or (ci.failed > 0 and string.format("CI: ✗ %d/%d failed", ci.failed, ci.total)
      or (ci.pending > 0 and string.format("CI: ◐ %d/%d pending", ci.pending, ci.total)
        or string.format("CI: ✓ %d/%d passed", ci.passed, ci.total)))

  local filters = {}
  if self.filter_unviewed then
    filters[#filters + 1] = "unviewed"
  end
  if self.filter_threads then
    filters[#filters + 1] = "threads"
  end
  if self.hide_resolved then
    filters[#filters + 1] = "hide-resolved"
  end

  local lines = {
    string.format("PR #%d · %s", d.number, ui.truncate_dotted(d.title or "", 30)),
    "Scope: " .. ui.truncate_dotted(sc.label, 33),
    string.format("Viewed: %d/%d · ◆%d open · ✎%d staged", viewed, total, open_th, drafts),
    ci_str .. (#filters > 0 and (" · [" .. table.concat(filters, ",") .. "]") or ""),
    "",
    "v:viewed V:next m:scope ]t:thread",
    "c:comment s:suggest T:inbox P:info",
    "X:checks S:submit R:reload gx:web",
  }
  return lines
end

function PrReview:build_queue(preferred_path)
  local d = self.details
  local sc = self:scope_descriptor()
  local raw_entries = {}

  if self.scope_kind == "full" then
    for _, f in ipairs(d.files or {}) do
      raw_entries[#raw_entries + 1] = {
        path = f.path,
        status = change_type_to_status(f.change_type),
        additions = f.additions,
        deletions = f.deletions,
      }
    end
  else
    local scoped = gh.diff_file_entries(self.root, sc.left_oid, sc.right_oid) or {}
    for _, e in ipairs(scoped) do
      raw_entries[#raw_entries + 1] = {
        path = e.path,
        old_path = e.old_path,
        status = e.status or "M",
      }
    end
  end

  -- Apply sidebar filters (u: unviewed-only, t: threads-only)
  local entries = {}
  for _, e in ipairs(raw_entries) do
    local keep = true
    if self.filter_unviewed and self:viewed_state_for(e.path) == "VIEWED" then
      keep = false
    end
    if keep and self.filter_threads and self:unresolved_count(e.path) == 0 and self:draft_count(e.path) == 0 then
      keep = false
    end
    if keep then
      entries[#entries + 1] = e
    end
  end

  local index = 1
  if preferred_path then
    for idx, e in ipairs(entries) do
      if e.path == preferred_path then
        index = idx
        break
      end
    end
  end

  local cache = {}
  local review = self
  local function make_source(raw_bytes, path, label, empty_reason)
    if raw_bytes == nil then
      return source_mod.from_text("", path, label .. " · " .. path, {
        ref_label = label,
        git_relpath = path,
        empty_reason = empty_reason,
      })
    end
    if hex.is_binary(raw_bytes) then
      local dump = hex.dump(raw_bytes, review.hex_opts)
      local image_format = require("diffbandit.image.format")
      local cfg = require("diffbandit.state").get_config()
      local img_meta = image_format.enabled(cfg) and image_format.parse_header(raw_bytes, path, #raw_bytes) or nil
      return {
        path = path,
        label = label .. " · " .. path,
        ref_label = label,
        git_relpath = path,
        lines = dump.lines,
        text = dump.text,
        filetype = "diffbandit-hex",
        display_numbers = dump.display_numbers,
        display_number_width = dump.display_number_width,
        git_binary_hex = true,
        git_readonly_reason = "binary hex view is read-only",
        image_meta = img_meta,
        image_bytes = img_meta and raw_bytes or nil,
      }
    end
    local src = source_mod.from_text(raw_bytes, path, label .. " · " .. path, {
      ref_label = label,
      git_relpath = path,
    })
    local image_format = require("diffbandit.image.format")
    local cfg = require("diffbandit.state").get_config()
    if image_format.enabled(cfg) and image_format.svg_mode(cfg) ~= "off"
        and (image_format.is_svg_path(path) or image_format.detect_bytes(raw_bytes) == "svg") then
      local img_meta = image_format.parse_header(raw_bytes, path, #raw_bytes)
      if img_meta and img_meta.is_svg then
        src.image_meta = img_meta
        src.image_bytes = raw_bytes
      end
    end
    return src
  end

  local queue = {
    kind = "git",
    root = self.root,
    entries = entries,
    index = math.min(index, math.max(1, #entries)),
    opts = {
      read_only = true,
      review_kind = "pr",
      pr_number = d.number,
      base = sc.left_oid,
      target = sc.right_oid,
      title = string.format("PR #%d: %s", d.number, d.title or ""),
      subtitle = sc.label,
      author = "@" .. (d.author or "ghost"),
    },
    load = function(idx)
      local entry = entries[idx]
      if not entry then
        return nil, "no PR file at index " .. tostring(idx)
      end
      if cache[idx] then
        return cache[idx], nil
      end
      local left_path = entry.old_path or entry.path
      local left_raw = sc.left_oid ~= "" and gh.read_blob(review.root, d.owner, d.repo, sc.left_oid, left_path) or nil
      local right_raw = sc.right_oid ~= "" and gh.read_blob(review.root, d.owner, d.repo, sc.right_oid, entry.path) or nil
      local loaded = {
        entry = entry,
        left = make_source(left_raw, left_path, sc.left_header, "File added in this scope"),
        right = make_source(right_raw, entry.path, sc.right_header, "File deleted in this scope"),
      }
      cache[idx] = loaded
      return loaded, nil
    end,
    clear_cache = function()
      cache = {}
    end,
  }
  return queue
end

function PrReview:current_path()
  local s = self.session
  if not s or not s.file_queue or not s.file_queue.entries then
    return nil
  end
  local entry = s.file_queue.entries[s.file_queue_index or s.file_queue.index or 1]
  return entry and entry.path or nil
end

function PrReview:threads_on(path, side, line)
  local out = {}
  for _, th in ipairs(self.details.threads or {}) do
    if th.path == path and (not self.hide_resolved or not th.is_resolved) then
      local th_side = (th.side or "RIGHT"):upper()
      if (not side or th_side == side) and th.line then
        local start_l = th.start_line or th.line
        if not line or (line >= start_l and line <= th.line) then
          out[#out + 1] = th
        end
      end
    end
  end
  return out
end

function PrReview:drafts_on(path, side, line)
  local out = {}
  for _, c in ipairs(self.staged.comments) do
    if c.path == path and (not side or c.side == side) then
      local start_l = c.start_line or c.line
      if not line or (line >= start_l and line <= c.line) then
        out[#out + 1] = c
      end
    end
  end
  return out
end

function PrReview:replies_for_thread(thread_id)
  local out = {}
  for _, r in ipairs(self.staged.replies) do
    if r.thread_id == thread_id then
      out[#out + 1] = r
    end
  end
  return out
end

-- Bezier-safe inline thread indicators: paints EOL virtual text only (NEVER
-- virt_lines) so source line counts and Kitty Bezier ribbons stay 100% aligned.
function PrReview:paint_inline_threads()
  local s = self.session
  if not s or s.disposed then
    return
  end
  local path = self:current_path()
  local function paint_side(buf, side)
    if not buf or not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    vim.api.nvim_buf_clear_namespace(buf, PR_THREAD_NS, 0, -1)
    if not path then
      return
    end
    local line_count = vim.api.nvim_buf_line_count(buf)
    local by_line = {}
    for _, th in ipairs(self.details.threads or {}) do
      if th.path == path and (th.side or "RIGHT"):upper() == side and th.line then
        if not (self.hide_resolved and th.is_resolved) then
          local l = math.max(1, math.min(th.line, line_count))
          by_line[l] = by_line[l] or { threads = {}, drafts = {} }
          by_line[l].threads[#by_line[l].threads + 1] = th
        end
      end
    end
    for _, c in ipairs(self.staged.comments) do
      if c.path == path and c.side == side and c.line then
        local l = math.max(1, math.min(c.line, line_count))
        by_line[l] = by_line[l] or { threads = {}, drafts = {} }
        by_line[l].drafts[#by_line[l].drafts + 1] = c
      end
    end

    for l, group in pairs(by_line) do
      local chunks = {}
      local open_threads, resolved_threads = {}, {}
      for _, th in ipairs(group.threads) do
        if th.is_resolved then
          resolved_threads[#resolved_threads + 1] = th
        else
          open_threads[#open_threads + 1] = th
        end
      end
      if #open_threads > 0 then
        local first_th = open_threads[1]
        local first_c = first_th.comments and first_th.comments[1]
        local count_comments = 0
        local reply_drafts = 0
        for _, th in ipairs(open_threads) do
          count_comments = count_comments + #(th.comments or {})
          reply_drafts = reply_drafts + #self:replies_for_thread(th.id)
        end
        local text = string.format(
          "   ● ◆%d @%s: \"%s\"",
          count_comments,
          first_c and first_c.author or "reviewer",
          snippet(first_c and first_c.body or "", 36)
        )
        if reply_drafts > 0 then
          text = text .. string.format(" (+✎%d)", reply_drafts)
        end
        chunks[#chunks + 1] = { text, "DiffBanditLogRemoved" }
      elseif #resolved_threads > 0 then
        chunks[#chunks + 1] = {
          string.format("   ✓ resolved (%d)", #resolved_threads),
          "DiffBanditMutedText",
        }
      end
      if #group.drafts > 0 then
        local d0 = group.drafts[1]
        local range_tag = d0.start_line and string.format("L%d-%d ", d0.start_line, d0.line) or ""
        chunks[#chunks + 1] = {
          string.format("   ✎ %sdraft: \"%s\"", range_tag, snippet(d0.body, 32)),
          "DiffBanditLogAdded",
        }
      end
      if #chunks > 0 then
        pcall(vim.api.nvim_buf_set_extmark, buf, PR_THREAD_NS, l - 1, 0, {
          virt_text = chunks,
          virt_text_pos = "eol",
          priority = 180,
        })
      end
    end
  end

  paint_side(s.left_buf, "LEFT")
  paint_side(s.right_buf, "RIGHT")
end

function PrReview:sync_ui()
  local s = self.session
  if not s or s.disposed then
    return
  end
  self:paint_inline_threads()
  local panel = require("diffbandit.panel")
  if s.panel then
    panel.render_nav(s, s.file_queue_index)
    panel.render_commit(s)
  end
end

function PrReview:rebuild_queue(preferred_path)
  local s = self.session
  if not s or s.disposed then
    return false
  end
  local cur_path = preferred_path or self:current_path()
  local new_queue = self:build_queue(cur_path)
  if #new_queue.entries == 0 then
    nvim.notify_info("No files match the active PR scope/filter", "DiffBandit pr")
    return false
  end
  s.file_queue = new_queue
  s.file_queue_index = new_queue.index
  local ok = s:goto_queue_file(new_queue.index, "top")
  self:sync_ui()
  return ok ~= false
end

function PrReview:cycle_scope()
  local order = { "full" }
  if #(self.details.commits or {}) > 0 then
    order[#order + 1] = "commit"
  end
  if self:can_since_last_review() then
    order[#order + 1] = "since_last_review"
  end
  local next_kind = order[1]
  for i, k in ipairs(order) do
    if k == self.scope_kind then
      next_kind = order[(i % #order) + 1]
      break
    end
  end
  self.scope_kind = next_kind
  if not self:rebuild_queue() and next_kind ~= "full" then
    self.scope_kind = "full"
    self:rebuild_queue()
  end
  nvim.notify_info("PR scope: " .. self:scope_descriptor().label, "DiffBandit pr")
end

function PrReview:step_commit(delta)
  local commits = self.details.commits or {}
  if #commits == 0 then
    nvim.notify_info("No commits in PR", "DiffBandit pr")
    return
  end
  self.scope_kind = "commit"
  self.commit_idx = ((self.commit_idx - 1 + delta) % #commits) + 1
  self:rebuild_queue()
  local sc = self:scope_descriptor()
  nvim.notify_info(sc.label .. (sc.subject and (" — " .. sc.subject) or ""), "DiffBandit pr")
end

function PrReview:toggle_unviewed_filter()
  self.filter_unviewed = not self.filter_unviewed
  if not self:rebuild_queue() then
    self.filter_unviewed = not self.filter_unviewed
  end
end

function PrReview:toggle_threads_filter()
  self.filter_threads = not self.filter_threads
  if not self:rebuild_queue() then
    self.filter_threads = not self.filter_threads
  end
end

function PrReview:toggle_hide_resolved()
  self.hide_resolved = not self.hide_resolved
  self:sync_ui()
  nvim.notify_info(self.hide_resolved and "Hiding resolved threads" or "Showing resolved threads", "DiffBandit pr")
end

function PrReview:toggle_viewed(path)
  path = path or self:current_path()
  if not path then
    return false
  end
  local next_viewed = self:viewed_state_for(path) ~= "VIEWED"
  local ok, err = gh.set_file_viewed(self.root, self.details.id, path, next_viewed)
  if not ok then
    nvim.notify_error(tostring(err), "DiffBandit pr")
    return false
  end
  local new_state = next_viewed and "VIEWED" or "UNVIEWED"
  self.details.viewed_map[path] = new_state
  for _, f in ipairs(self.details.files or {}) do
    if f.path == path then
      f.viewed_state = new_state
    end
  end
  if self.filter_unviewed and next_viewed then
    self:rebuild_queue()
  else
    self:sync_ui()
  end
  nvim.notify_info(string.format("%s marked %s", path, next_viewed and "viewed" or "unviewed"), "DiffBandit pr")
  return true
end

function PrReview:mark_viewed_and_next()
  local path = self:current_path()
  if not path then
    return
  end
  if self:viewed_state_for(path) ~= "VIEWED" then
    if not self:toggle_viewed(path) then
      return
    end
  end
  local s = self.session
  local entries = (s and s.file_queue and s.file_queue.entries) or {}
  local cur = (s and s.file_queue_index) or 1
  for step = 1, #entries do
    local idx = ((cur - 1 + step) % #entries) + 1
    if self:viewed_state_for(entries[idx].path) ~= "VIEWED" then
      s:goto_queue_file(idx, "top")
      self:sync_ui()
      return
    end
  end
  nvim.notify_info("All PR files viewed!", "DiffBandit pr")
end

function PrReview:jump_to_location(path, side, line)
  local s = self.session
  if not s or s.disposed then
    return false
  end
  local entries = (s.file_queue and s.file_queue.entries) or {}
  local target_idx = nil
  for idx, e in ipairs(entries) do
    if e.path == path then
      target_idx = idx
      break
    end
  end
  if not target_idx then
    -- Reset filters/scope if target file isn't in the filtered list
    self.filter_unviewed = false
    self.filter_threads = false
    self.scope_kind = "full"
    self:rebuild_queue(path)
    entries = (s.file_queue and s.file_queue.entries) or {}
    for idx, e in ipairs(entries) do
      if e.path == path then
        target_idx = idx
        break
      end
    end
  end
  if not target_idx then
    return false
  end
  if s.file_queue_index ~= target_idx then
    s:goto_queue_file(target_idx, "top")
  end
  local win = ((side or "RIGHT"):upper() == "LEFT") and s.left_win or s.right_win
  local buf = ((side or "RIGHT"):upper() == "LEFT") and s.left_buf or s.right_buf
  if win and vim.api.nvim_win_is_valid(win) and buf and vim.api.nvim_buf_is_valid(buf) then
    local max_l = math.max(1, vim.api.nvim_buf_line_count(buf))
    local clamped = math.max(1, math.min(line or 1, max_l))
    pcall(vim.api.nvim_set_current_win, win)
    pcall(vim.api.nvim_win_set_cursor, win, { clamped, 0 })
    pcall(vim.cmd, "normal! zz")
  end
  self:paint_inline_threads()
  return true
end

function PrReview:jump_thread(delta)
  local targets = {}
  local entries = (self.session and self.session.file_queue and self.session.file_queue.entries) or {}
  local file_order = {}
  for idx, e in ipairs(entries) do
    file_order[e.path] = idx
  end
  for _, th in ipairs(self.details.threads or {}) do
    if not th.is_resolved and th.line then
      targets[#targets + 1] = {
        path = th.path,
        side = (th.side or "RIGHT"):upper(),
        line = th.line,
        order = file_order[th.path] or 9999,
      }
    end
  end
  for _, c in ipairs(self.staged.comments) do
    targets[#targets + 1] = {
      path = c.path,
      side = c.side,
      line = c.line,
      order = file_order[c.path] or 9999,
    }
  end
  if #targets == 0 then
    nvim.notify_info("No unresolved threads or staged drafts", "DiffBandit pr")
    return false
  end
  table.sort(targets, function(a, b)
    if a.order ~= b.order then
      return a.order < b.order
    end
    if a.line ~= b.line then
      return a.line < b.line
    end
    return a.side < b.side
  end)

  local cur_path = self:current_path()
  local cur_order = cur_path and file_order[cur_path] or 0
  local cur_win = vim.api.nvim_get_current_win()
  local cur_line = vim.api.nvim_win_is_valid(cur_win) and vim.api.nvim_win_get_cursor(cur_win)[1] or 0

  local pick = nil
  if delta >= 0 then
    for _, t in ipairs(targets) do
      if t.order > cur_order or (t.order == cur_order and t.line > cur_line) then
        pick = t
        break
      end
    end
    pick = pick or targets[1]
  else
    for i = #targets, 1, -1 do
      local t = targets[i]
      if t.order < cur_order or (t.order == cur_order and t.line < cur_line) then
        pick = t
        break
      end
    end
    pick = pick or targets[#targets]
  end
  return self:jump_to_location(pick.path, pick.side, pick.line)
end

function PrReview:refresh()
  local d = self.details
  local fresh, err = gh.fetch_pr_details(self.root, d.owner, d.repo, d.number)
  if not fresh then
    nvim.notify_error(tostring(err), "DiffBandit pr")
    return false
  end
  self.details = fresh
  self:rebuild_queue()
  nvim.notify_info(
    string.format("Refreshed PR #%d (%d staged drafts preserved)", d.number, self:staged_count()),
    "DiffBandit pr"
  )
  return true
end

function PrReview:cursor_context(visual_range)
  local s = self.session
  local path = self:current_path()
  if not s or not path then
    return nil
  end
  local win = vim.api.nvim_get_current_win()
  local side = (win == s.left_win) and "LEFT" or "RIGHT"
  local buf = (side == "LEFT") and s.left_buf or s.right_buf
  local start_line, end_line
  if visual_range then
    start_line, end_line = visual_range[1], visual_range[2]
  else
    local l = (win == s.left_win or win == s.right_win) and vim.api.nvim_win_get_cursor(win)[1] or 1
    start_line, end_line = l, l
  end
  if start_line > end_line then
    start_line, end_line = end_line, start_line
  end
  local lines = {}
  if buf and vim.api.nvim_buf_is_valid(buf) then
    lines = vim.api.nvim_buf_get_lines(buf, start_line - 1, end_line, false)
  end
  return { path = path, side = side, start_line = start_line, line = end_line, lines = lines }
end

function PrReview:open_composer(kind, opts)
  opts = opts or {}
  local title, initial_lines
  if kind == "comment" then
    local loc = opts.start_line and opts.start_line < opts.line
      and string.format("%s:%s L%d-%d", opts.path, opts.side, opts.start_line, opts.line)
      or string.format("%s:%s L%d", opts.path, opts.side, opts.line)
    title = "Stage Review Comment · " .. loc
    initial_lines = { "" }
  elseif kind == "suggestion" then
    local loc = opts.start_line and opts.start_line < opts.line
      and string.format("%s L%d-%d", opts.path, opts.start_line, opts.line)
      or string.format("%s L%d", opts.path, opts.line)
    title = "Stage Code Suggestion · " .. loc
    initial_lines = { "```suggestion" }
    for _, l in ipairs(opts.lines or { "" }) do
      initial_lines[#initial_lines + 1] = l
    end
    initial_lines[#initial_lines + 1] = "```"
  elseif kind == "reply" then
    title = string.format("Stage Reply · %s L%d", opts.path or "", opts.line or 1)
    initial_lines = { "" }
  else
    title = string.format("Add PR #%d Conversation Comment", self.details.number)
    initial_lines = { "" }
  end

  local close_key = self:close_key()
  local cancel_hint = close_key and (close_key .. " / Esc") or "Esc"
  local buf, win, close = open_float(title, initial_lines, nil, {
    editable = true,
    height = math.max(8, math.min(18, #initial_lines + 6)),
    filetype = "markdown",
    footer = "Ctrl-s: save/stage · " .. cancel_hint .. " (normal): cancel",
  })

  local function save()
    local body = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
    if body == "" then
      nvim.notify_warn("Comment body is empty", "DiffBandit pr")
      return
    end
    close()
    if kind == "comment" or kind == "suggestion" then
      self:stage_comment(opts.path, opts.side, opts.start_line, opts.line, body)
      nvim.notify_info(string.format("Staged inline comment (%d total; press S to submit)", self:staged_count()), "DiffBandit pr")
    elseif kind == "reply" then
      self:stage_reply(opts.thread_id, opts.path, opts.line, body)
      nvim.notify_info(string.format("Staged thread reply (%d total; press S to submit)", self:staged_count()), "DiffBandit pr")
      if type(opts.on_done) == "function" then
        opts.on_done()
      end
    else
      local ok, err = gh.add_pr_comment(self.root, self.details.number, body)
      if not ok then
        nvim.notify_error(tostring(err), "DiffBandit pr")
      else
        nvim.notify_info(string.format("Posted comment on PR #%d", self.details.number), "DiffBandit pr")
        self:refresh()
      end
    end
  end

  for _, mode in ipairs({ "n", "i" }) do
    vim.keymap.set(mode, "<C-s>", save, { buffer = buf, nowait = true, silent = true })
  end
  if close_key then
    vim.keymap.set("n", close_key, close, { buffer = buf, nowait = true, silent = true })
  end
  vim.keymap.set("n", "<Esc>", close, { buffer = buf, nowait = true, silent = true })

  if kind == "suggestion" and vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_win_set_cursor, win, { math.min(2, #initial_lines), 0 })
  end
  return buf, win
end

function PrReview:open_thread_drawer()
  local ctx = self:cursor_context()
  if not ctx then
    return nil
  end
  local threads = self:threads_on(ctx.path, ctx.side, ctx.line)
  local drafts = self:drafts_on(ctx.path, ctx.side, ctx.line)
  if #threads == 0 and #drafts == 0 then
    nvim.notify_info("No threads or drafts on this line (press c to comment, s to suggest)", "DiffBandit pr")
    return nil
  end

  local lines, marks = {}, {}
  local function push(lb)
    lines[#lines + 1] = lb.text()
    for _, m in ipairs(lb.marks) do
      marks[#marks + 1] = { #lines - 1, m[1], m[2], m[3] }
    end
  end

  local primary_thread = threads[1]
  for idx, th in ipairs(threads) do
    if idx > 1 then
      lines[#lines + 1] = ""
    end
    local hdr = line_builder()
    hdr.add(th.is_resolved and "✓ RESOLVED  " or "● UNRESOLVED  ", th.is_resolved and "DiffBanditMutedText" or "DiffBanditLogRemoved")
    hdr.add(string.format("%s:%s L%d", th.path, th.side, th.line or 1), "DiffBanditStatusAccent")
    if th.is_outdated then
      hdr.add("  [outdated]", "DiffBanditMutedText")
    end
    push(hdr)

    for _, cm in ipairs(th.comments or {}) do
      local ch = line_builder()
      ch.add("  @" .. (cm.author or "ghost"), "DiffBanditAccentText")
      if cm.created_at and cm.created_at ~= "" then
        ch.add("  " .. cm.created_at:sub(1, 16):gsub("T", " "), "DiffBanditMutedText")
      end
      push(ch)
      for raw in ((cm.body or "") .. "\n"):gmatch("([^\r\n]*)\r?\n") do
        local bl = line_builder()
        bl.add("    " .. raw)
        push(bl)
      end
    end

    for _, rep in ipairs(self:replies_for_thread(th.id)) do
      local rh = line_builder()
      rh.add("  ✎ STAGED REPLY (local draft)", "DiffBanditLogAdded")
      push(rh)
      for raw in ((rep.body or "") .. "\n"):gmatch("([^\r\n]*)\r?\n") do
        local bl = line_builder()
        bl.add("    " .. raw, "DiffBanditLogAdded")
        push(bl)
      end
    end
  end

  for _, d in ipairs(drafts) do
    if #lines > 0 then
      lines[#lines + 1] = ""
    end
    local dh = line_builder()
    local range_s = d.start_line and string.format("L%d-%d", d.start_line, d.line) or string.format("L%d", d.line)
    dh.add("✎ STAGED DRAFT  ", "DiffBanditLogAdded")
    dh.add(string.format("%s:%s %s", d.path, d.side, range_s), "DiffBanditStatusAccent")
    push(dh)
    for raw in ((d.body or "") .. "\n"):gmatch("([^\r\n]*)\r?\n") do
      local bl = line_builder()
      bl.add("    " .. raw)
      push(bl)
    end
  end

  local footer_parts = {}
  if primary_thread then
    footer_parts[#footer_parts + 1] = "a:reply"
    footer_parts[#footer_parts + 1] = primary_thread.is_resolved and "r:unresolve" or "r:resolve"
  end
  if #drafts > 0 or (primary_thread and #self:replies_for_thread(primary_thread.id) > 0) then
    footer_parts[#footer_parts + 1] = "d:delete draft"
  end
  local close_key = self:close_key()
  footer_parts[#footer_parts + 1] = close_key and (close_key .. ":close") or "Esc:close"

  local buf, win, close = open_float(
    string.format("Thread Drawer · %s L%d", ctx.path, ctx.line),
    lines,
    marks,
    { footer = table.concat(footer_parts, " · "), close_key = close_key or false }
  )

  if primary_thread then
    vim.keymap.set("n", "a", function()
      close()
      self:open_composer("reply", {
        thread_id = primary_thread.id,
        path = primary_thread.path,
        line = primary_thread.line,
      })
    end, { buffer = buf, nowait = true, silent = true })

    vim.keymap.set("n", "r", function()
      local next_res = not primary_thread.is_resolved
      local ok, err = gh.set_thread_resolved(self.root, primary_thread.id, next_res)
      if not ok then
        nvim.notify_error(tostring(err), "DiffBandit pr")
        return
      end
      primary_thread.is_resolved = next_res
      self:sync_ui()
      close()
      nvim.notify_info(next_res and "Thread resolved" or "Thread reopened", "DiffBandit pr")
    end, { buffer = buf, nowait = true, silent = true })
  end

  vim.keymap.set("n", "d", function()
    if #drafts > 0 then
      self:delete_staged_comment(drafts[#drafts].id)
      close()
      nvim.notify_info("Deleted staged comment draft", "DiffBandit pr")
    elseif primary_thread then
      local reps = self:replies_for_thread(primary_thread.id)
      if #reps > 0 then
        self:delete_staged_reply(reps[#reps].id)
        close()
        nvim.notify_info("Deleted staged reply draft", "DiffBandit pr")
      end
    end
  end, { buffer = buf, nowait = true, silent = true })

  return buf, win
end

function PrReview:open_thread_inbox()
  local items = {}
  for _, th in ipairs(self.details.threads or {}) do
    if not (self.hide_resolved and th.is_resolved) then
      local c0 = th.comments and th.comments[1]
      items[#items + 1] = {
        kind = "thread",
        thread = th,
        path = th.path,
        side = (th.side or "RIGHT"):upper(),
        line = th.line or 1,
        resolved = th.is_resolved,
        author = c0 and c0.author or "reviewer",
        body = c0 and c0.body or "",
        count = #(th.comments or {}),
      }
    end
  end
  for _, c in ipairs(self.staged.comments) do
    items[#items + 1] = {
      kind = "draft_comment",
      draft = c,
      path = c.path,
      side = c.side,
      line = c.line,
      resolved = false,
      author = "draft",
      body = c.body,
      count = 1,
    }
  end
  for _, r in ipairs(self.staged.replies) do
    items[#items + 1] = {
      kind = "draft_reply",
      reply = r,
      path = r.path,
      side = "RIGHT",
      line = r.line or 1,
      resolved = false,
      author = "draft reply",
      body = r.body,
      count = 1,
    }
  end

  local lines, marks, row_map = {}, {}, {}
  if #items == 0 then
    lines[1] = "  No review threads or staged drafts."
    marks[1] = { 0, 0, #lines[1], "DiffBanditMutedText" }
  else
    for _, item in ipairs(items) do
      local lb = line_builder()
      if item.kind == "thread" then
        lb.add(item.resolved and " ✓ " or " ● ", item.resolved and "DiffBanditMutedText" or "DiffBanditLogRemoved")
      else
        lb.add(" ✎ ", "DiffBanditLogAdded")
      end
      lb.add(string.format("%s:L%d", item.path or "", item.line or 1), "DiffBanditStatusAccent")
      lb.add("  @" .. item.author .. ": ", "DiffBanditMutedText")
      lb.add(snippet(item.body, 52))
      lines[#lines + 1] = lb.text()
      for _, m in ipairs(lb.marks) do
        marks[#marks + 1] = { #lines - 1, m[1], m[2], m[3] }
      end
      row_map[#lines] = item
    end
  end

  local close_key = self:close_key()
  local close_hint = close_key and (close_key .. ":close") or "Esc:close"
  local buf, win, close = open_float(
    string.format("PR #%d Thread Inbox (%d)", self.details.number, #items),
    lines,
    marks,
    {
      footer = "Enter:jump · r:resolve/unresolve · d:delete draft · H:toggle resolved · " .. close_hint,
      wrap = false,
      close_key = close_key or false,
    }
  )

  vim.keymap.set("n", "<CR>", function()
    local row = vim.api.nvim_win_get_cursor(win)[1]
    local item = row_map[row]
    if not item then
      return
    end
    close()
    self:jump_to_location(item.path, item.side, item.line)
  end, { buffer = buf, nowait = true, silent = true })

  vim.keymap.set("n", "r", function()
    local row = vim.api.nvim_win_get_cursor(win)[1]
    local item = row_map[row]
    if not item or item.kind ~= "thread" then
      return
    end
    local next_res = not item.thread.is_resolved
    local ok, err = gh.set_thread_resolved(self.root, item.thread.id, next_res)
    if not ok then
      nvim.notify_error(tostring(err), "DiffBandit pr")
      return
    end
    item.thread.is_resolved = next_res
    self:sync_ui()
    close()
    self:open_thread_inbox()
  end, { buffer = buf, nowait = true, silent = true })

  vim.keymap.set("n", "d", function()
    local row = vim.api.nvim_win_get_cursor(win)[1]
    local item = row_map[row]
    if not item then
      return
    end
    if item.kind == "draft_comment" then
      self:delete_staged_comment(item.draft.id)
      close()
      self:open_thread_inbox()
    elseif item.kind == "draft_reply" then
      self:delete_staged_reply(item.reply.id)
      close()
      self:open_thread_inbox()
    end
  end, { buffer = buf, nowait = true, silent = true })

  vim.keymap.set("n", "H", function()
    self:toggle_hide_resolved()
    close()
    self:open_thread_inbox()
  end, { buffer = buf, nowait = true, silent = true })

  return buf, win
end

function PrReview:open_overview()
  local d = self.details
  local lines, marks = {}, {}
  local function push(lb)
    lines[#lines + 1] = lb.text()
    for _, m in ipairs(lb.marks) do
      marks[#marks + 1] = { #lines - 1, m[1], m[2], m[3] }
    end
  end

  local t = line_builder()
  t.add(string.format("#%d %s", d.number, d.title or ""), "DiffBanditAccentText")
  push(t)

  local sub = line_builder()
  sub.add(d.head_ref .. " → " .. d.base_ref, "DiffBanditLogRef")
  sub.add("  by @" .. (d.author or "ghost"), "DiffBanditStatusAccent")
  sub.add(string.format("  +%d/-%d  (%d commits)", d.additions or 0, d.deletions or 0, #(d.commits or {})), "DiffBanditMutedText")
  push(sub)

  lines[#lines + 1] = ""
  local dh = line_builder()
  dh.add("Description", "DiffBanditStatusAccent")
  push(dh)
  local body = vim.trim(d.body or "")
  if body == "" then
    local empty = line_builder()
    empty.add("  (no description)", "DiffBanditMutedText")
    push(empty)
  else
    for raw in (body .. "\n"):gmatch("([^\r\n]*)\r?\n") do
      local bl = line_builder()
      bl.add("  " .. raw)
      push(bl)
    end
  end

  if #(d.reviews or {}) > 0 then
    lines[#lines + 1] = ""
    local rh = line_builder()
    rh.add(string.format("Reviews (%d)", #d.reviews), "DiffBanditStatusAccent")
    push(rh)
    for _, r in ipairs(d.reviews) do
      local rl = line_builder()
      local shl = r.state == "APPROVED" and "DiffBanditLogAdded"
        or (r.state == "CHANGES_REQUESTED" and "DiffBanditLogRemoved" or "DiffBanditLogChanged")
      rl.add("  [" .. (r.state or "COMMENTED") .. "] ", shl)
      rl.add("@" .. (r.author or "ghost"), "DiffBanditAccentText")
      if r.body and vim.trim(r.body) ~= "" then
        rl.add("  " .. snippet(r.body, 64))
      end
      push(rl)
    end
  end

  if #(d.comments or {}) > 0 then
    lines[#lines + 1] = ""
    local ch = line_builder()
    ch.add(string.format("Conversation (%d)", #d.comments), "DiffBanditStatusAccent")
    push(ch)
    for _, cm in ipairs(d.comments) do
      local cl = line_builder()
      cl.add("  @" .. (cm.author or "ghost"), "DiffBanditAccentText")
      if cm.created_at and cm.created_at ~= "" then
        cl.add("  " .. cm.created_at:sub(1, 16):gsub("T", " "), "DiffBanditMutedText")
      end
      push(cl)
      for raw in ((cm.body or "") .. "\n"):gmatch("([^\r\n]*)\r?\n") do
        local bl = line_builder()
        bl.add("    " .. raw)
        push(bl)
      end
    end
  end

  local close_key = self:close_key()
  local close_hint = close_key and (close_key .. ":close") or "Esc:close"
  local buf, win, close = open_float(
    string.format("PR #%d Overview", d.number),
    lines,
    marks,
    { footer = "c:add PR comment · gx:open in browser · " .. close_hint, close_key = close_key or false }
  )

  vim.keymap.set("n", "c", function()
    close()
    self:open_composer("pr_comment", {})
  end, { buffer = buf, nowait = true, silent = true })

  vim.keymap.set("n", "gx", function()
    local ok, err = gh.open_in_browser(self.root, d.number)
    if not ok then
      nvim.notify_error(tostring(err), "DiffBandit pr")
    end
  end, { buffer = buf, nowait = true, silent = true })

  return buf, win
end

function PrReview:open_checks()
  local checks = self.details.checks or {}
  local lines, marks, row_map = {}, {}, {}

  if #checks == 0 then
    lines[1] = "  No CI checks reported for this PR."
    marks[1] = { 0, 0, #lines[1], "DiffBanditMutedText" }
  else
    for _, c in ipairs(checks) do
      local lb = line_builder()
      local icon, ihl = "◐", "DiffBanditLogChanged"
      if c.state == "pass" then
        icon, ihl = "✓", "DiffBanditLogAdded"
      elseif c.state == "fail" then
        icon, ihl = "✗", "DiffBanditLogRemoved"
      end
      lb.add(" " .. icon .. " ", ihl)
      lb.add(c.name or "check", "DiffBanditAccentText")
      if c.workflow and c.workflow ~= "" then
        lb.add("  [" .. c.workflow .. "]", "DiffBanditMutedText")
      end
      local status_str = (c.conclusion and c.conclusion ~= "") and c.conclusion or (c.status or "")
      if status_str ~= "" then
        lb.add("  " .. status_str:lower(), ihl)
      end
      if c.state == "fail" and c.run_id then
        lb.add("  [Enter: view failed log]", "DiffBanditMutedText")
      end
      lines[#lines + 1] = lb.text()
      for _, m in ipairs(lb.marks) do
        marks[#marks + 1] = { #lines - 1, m[1], m[2], m[3] }
      end
      row_map[#lines] = c
    end
  end

  local close_key = self:close_key()
  local close_hint = close_key and (close_key .. ":close") or "Esc:close"
  local buf, win, close = open_float(
    string.format("PR #%d CI Checks (%d)", self.details.number, #checks),
    lines,
    marks,
    { footer = "Enter:view failed Actions log · " .. close_hint, wrap = false, close_key = close_key or false }
  )

  vim.keymap.set("n", "<CR>", function()
    local row = vim.api.nvim_win_get_cursor(win)[1]
    local c = row_map[row]
    if not c then
      return
    end
    if not c.run_id then
      nvim.notify_info("No Actions workflow run ID available for " .. tostring(c.name), "DiffBandit pr")
      return
    end
    local log_lines, focus_line = gh.fetch_failed_check_log(self.root, c.run_id)
    if not log_lines then
      nvim.notify_error(tostring(focus_line), "DiffBandit pr")
      return
    end
    close()
    local lmarks = {}
    for idx, l in ipairs(log_lines) do
      if l:find("##[error]", 1, true) or l:find("FAILED", 1, true) or l:find("panicked at", 1, true) or l:find("error[E", 1, true) then
        lmarks[#lmarks + 1] = { idx - 1, 0, #l, "DiffBanditLogRemoved" }
      end
    end
    local log_close_hint = close_key and (close_key .. " / Esc: close log") or "Esc: close log"
    local _, lwin = open_float(
      string.format("CI Failed Log · %s (run #%d)", c.name, c.run_id),
      log_lines,
      lmarks,
      {
        width = math.max(72, math.floor(vim.o.columns * 0.85)),
        height = math.max(16, math.floor(vim.o.lines * 0.78)),
        footer = log_close_hint,
        wrap = false,
        close_key = close_key or false,
      }
    )
    if focus_line and focus_line > 1 and vim.api.nvim_win_is_valid(lwin) then
      pcall(vim.api.nvim_win_set_cursor, lwin, { math.min(focus_line, #log_lines), 0 })
      pcall(vim.cmd, "normal! zz")
    end
  end, { buffer = buf, nowait = true, silent = true })

  return buf, win
end

function PrReview:open_submit_modal()
  local events = { "COMMENT", "APPROVE", "REQUEST_CHANGES" }
  local event_idx = 1
  for i, e in ipairs(events) do
    if e == self.staged.event then
      event_idx = i
      break
    end
  end

  local initial = {}
  if self.staged.body and self.staged.body ~= "" then
    for l in (self.staged.body .. "\n"):gmatch("([^\r\n]*)\r?\n") do
      initial[#initial + 1] = l
    end
  else
    initial[1] = ""
  end

  local function build_title()
    local pills = {}
    for i, e in ipairs(events) do
      pills[#pills + 1] = i == event_idx and ("[" .. e .. "]") or e
    end
    return string.format(
      "Submit PR #%d Review · %s · %d comments, %d replies",
      self.details.number,
      table.concat(pills, " | "),
      #self.staged.comments,
      #self.staged.replies
    )
  end

  local close_key = self:close_key()
  local cancel_hint = close_key and (close_key .. " / Esc") or "Esc"
  local buf, win, close = open_float(build_title(), initial, nil, {
    editable = true,
    height = 12,
    filetype = "markdown",
    footer = "Ctrl-s: submit · Ctrl-y: copy · Tab/1-3 (normal): event · " .. cancel_hint .. " (normal): cancel",
  })

  local function update_title()
    self.staged.event = events[event_idx]
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_set_config, win, { title = " " .. build_title() .. " ", title_pos = "center" })
    end
  end

  local function save_body_state()
    if vim.api.nvim_buf_is_valid(buf) then
      self.staged.body = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
    end
  end

  local function do_submit()
    save_body_state()
    self.staged.event = events[event_idx]
    if #self.staged.comments == 0 and #self.staged.replies == 0
        and self.staged.body == "" and self.staged.event == "COMMENT" then
      nvim.notify_warn("Nothing staged to submit (write a summary, switch to APPROVE/REQUEST_CHANGES, or stage comments)", "DiffBandit pr")
      return
    end
    close()
    local ok, err = gh.submit_staged_review(
      self.root,
      self.details.owner,
      self.details.repo,
      self.details.number,
      self.details.head_oid,
      self.staged
    )
    if not ok then
      nvim.notify_error(tostring(err), "DiffBandit pr")
      return
    end
    local submitted_comments = #self.staged.comments
    local submitted_replies = #self.staged.replies
    local submitted_event = self.staged.event
    self.staged = { event = "COMMENT", body = "", comments = {}, replies = {}, next_id = 1 }
    nvim.notify_info(
      string.format("Submitted %s review (%d comments, %d replies)", submitted_event, submitted_comments, submitted_replies),
      "DiffBandit pr"
    )
    self:refresh()
  end

  for _, mode in ipairs({ "n", "i" }) do
    vim.keymap.set(mode, "<C-s>", do_submit, { buffer = buf, nowait = true, silent = true })
    vim.keymap.set(mode, "<C-y>", function()
      save_body_state()
      local review_mod = require("diffbandit.review")
      local text = review_mod.format_staged_pr_review(self.details.number, self.staged, "markdown")
      if vim.trim(text) == "" then
        nvim.notify_warn("No staged PR comments or summary to copy", "DiffBandit pr")
        return
      end
      local ok = pcall(vim.fn.setreg, "+", text)
      pcall(vim.fn.setreg, '"', text)
      nvim.notify_info(
        string.format(
          "Copied %d staged PR comment%s to register %s",
          #self.staged.comments,
          #self.staged.comments == 1 and "" or "s",
          ok and "+" or '"'
        ),
        "DiffBandit pr"
      )
    end, { buffer = buf, nowait = true, silent = true })
  end
  vim.keymap.set("n", "<Tab>", function()
    event_idx = (event_idx % #events) + 1
    update_title()
  end, { buffer = buf, nowait = true, silent = true })
  for idx = 1, #events do
    vim.keymap.set("n", tostring(idx), function()
      event_idx = idx
      update_title()
    end, { buffer = buf, nowait = true, silent = true })
  end
  for _, lhs in ipairs({ "<Esc>", close_key or "" }) do
    if lhs ~= "" then
      vim.keymap.set("n", lhs, function()
        save_body_state()
        close()
      end, { buffer = buf, nowait = true, silent = true })
    end
  end

  return buf, win
end

function PrReview:confirm_close()
  if self.force_closing or not self:has_unsent_drafts() then
    return true
  end
  local msg = string.format(
    "PR #%d has %d unsent staged review draft(s). What would you like to do?",
    self.details.number,
    math.max(1, self:staged_count())
  )
  local choice = vim.fn.confirm(msg, "&Submit review\n&Discard drafts & close\n&Cancel", 3)
  if choice == 1 then
    vim.schedule(function()
      self:open_submit_modal()
    end)
    return false
  elseif choice == 2 then
    self.force_closing = true
    return true
  end
  return false
end

function PrReview:bind_diff_keys(session)
  local function map(buf, mode, lhs, fn, desc)
    if not buf or not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    vim.keymap.set(mode, lhs, fn, keyhelp.opts(buf, "PR Review", desc, {
      buffer = buf,
      nowait = true,
      silent = true,
    }))
  end

  local function visual_range()
    local s_line = vim.fn.line("v")
    local e_line = vim.fn.line(".")
    local esc = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
    vim.api.nvim_feedkeys(esc, "nx", false)
    return { math.min(s_line, e_line), math.max(s_line, e_line) }
  end

  for _, buf in ipairs({ session.left_buf, session.right_buf }) do
    map(buf, "n", "c", function()
      local ctx = self:cursor_context()
      if ctx then
        self:open_composer("comment", ctx)
      end
    end, "Stage inline PR comment on current line")
    map(buf, "x", "c", function()
      local ctx = self:cursor_context(visual_range())
      if ctx then
        self:open_composer("comment", ctx)
      end
    end, "Stage multi-line PR comment on visual selection")
    map(buf, "n", "s", function()
      local ctx = self:cursor_context()
      if ctx then
        self:open_composer("suggestion", ctx)
      end
    end, "Stage code suggestion on current line")
    map(buf, "x", "s", function()
      local ctx = self:cursor_context(visual_range())
      if ctx then
        self:open_composer("suggestion", ctx)
      end
    end, "Stage code suggestion on visual selection")
    map(buf, "n", "<CR>", function() self:open_thread_drawer() end, "Open thread drawer for current line")
    map(buf, "n", "K", function() self:open_thread_drawer() end, "Open thread drawer for current line")
    map(buf, "n", "]t", function() self:jump_thread(1) end, "Next unresolved PR thread (PR-wide)")
    map(buf, "n", "[t", function() self:jump_thread(-1) end, "Previous unresolved PR thread (PR-wide)")
    map(buf, "n", "v", function() self:toggle_viewed() end, "Toggle Viewed state for current PR file")
    map(buf, "n", "m", function() self:cycle_scope() end, "Cycle PR diff scope (Full / Commit / Since Last Review)")
    map(buf, "n", "]m", function() self:step_commit(1) end, "Next PR commit (Single Commit scope)")
    map(buf, "n", "[m", function() self:step_commit(-1) end, "Previous PR commit (Single Commit scope)")
    map(buf, "n", "H", function() self:toggle_hide_resolved() end, "Toggle hiding resolved PR threads")
    map(buf, "n", "T", function() self:open_thread_inbox() end, "Open PR-wide Thread Inbox")
    map(buf, "n", "P", function() self:open_overview() end, "Open PR Overview & Conversation")
    map(buf, "n", "X", function() self:open_checks() end, "Open PR CI Checks & Failed Log Viewer")
    map(buf, "n", "S", function() self:open_submit_modal() end, "Open Submit Review modal")
    map(buf, "n", "R", function() self:refresh() end, "Refresh PR data (preserves staged drafts)")
    map(buf, "n", "gx", function()
      local ok, err = gh.open_in_browser(self.root, self.details.number)
      if not ok then
        nvim.notify_error(tostring(err), "DiffBandit pr")
      end
    end, "Open PR in browser")
  end
end

function PrReview:bind_panel_keys(session)
  local panel = session.panel
  if not panel or not panel.nav_buf or not vim.api.nvim_buf_is_valid(panel.nav_buf) then
    return
  end
  local function map(buf, lhs, fn, desc)
    if not buf or not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    vim.keymap.set("n", lhs, fn, keyhelp.opts(buf, "PR Review", desc, {
      buffer = buf,
      nowait = true,
      silent = true,
    }))
  end

  for _, buf in ipairs({ panel.nav_buf, panel.commit_buf }) do
    map(buf, "v", function() self:toggle_viewed() end, "Toggle Viewed state for selected PR file")
    map(buf, "V", function() self:mark_viewed_and_next() end, "Mark file Viewed and jump to next unviewed file")
    map(buf, "u", function() self:toggle_unviewed_filter() end, "Filter PR sidebar to unviewed files only")
    map(buf, "t", function() self:toggle_threads_filter() end, "Filter PR sidebar to files with threads/drafts")
    map(buf, "m", function() self:cycle_scope() end, "Cycle PR diff scope (Full / Commit / Since Last Review)")
    map(buf, "]m", function() self:step_commit(1) end, "Next PR commit")
    map(buf, "[m", function() self:step_commit(-1) end, "Previous PR commit")
    map(buf, "]t", function() self:jump_thread(1) end, "Next unresolved PR thread (PR-wide)")
    map(buf, "[t", function() self:jump_thread(-1) end, "Previous unresolved PR thread (PR-wide)")
    map(buf, "H", function() self:toggle_hide_resolved() end, "Toggle hiding resolved PR threads")
    map(buf, "T", function() self:open_thread_inbox() end, "Open PR-wide Thread Inbox")
    map(buf, "P", function() self:open_overview() end, "Open PR Overview & Conversation")
    map(buf, "X", function() self:open_checks() end, "Open PR CI Checks & Failed Log Viewer")
    map(buf, "S", function() self:open_submit_modal() end, "Open Submit Review modal")
    map(buf, "R", function() self:refresh() end, "Refresh PR data (preserves staged drafts)")
    map(buf, "gx", function()
      local ok, err = gh.open_in_browser(self.root, self.details.number)
      if not ok then
        nvim.notify_error(tostring(err), "DiffBandit pr")
      end
    end, "Open PR in browser")
  end
end

function PrReview:attach(session)
  self.session = session
  session.local_review = nil
  session.pr_review = self
  session.before_close = function()
    return self:confirm_close()
  end

  self:bind_diff_keys(session)
  self:bind_panel_keys(session)
  self:sync_ui()

  local grp = vim.api.nvim_create_augroup("DiffBanditPrReview" .. tostring(session.id), { clear = true })
  self.augroup = grp
  vim.api.nvim_create_autocmd("User", {
    group = grp,
    pattern = "DiffBanditFileChanged",
    callback = function()
      if session.disposed then
        pcall(vim.api.nvim_del_augroup_by_id, grp)
        return
      end
      self:bind_diff_keys(session)
      self:paint_inline_threads()
    end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = grp,
    pattern = "DiffBanditSessionClose",
    callback = function()
      if session.disposed then
        pcall(vim.api.nvim_del_augroup_by_id, grp)
      end
    end,
  })
end

return M
