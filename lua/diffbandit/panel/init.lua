local git = require("diffbandit.vcs")
local nvim = require("diffbandit.util.nvim")
local pending = require("diffbandit.util.pending")
local ui = require("diffbandit.util.ui")
local config_mod = require("diffbandit.config")
local layout = require("diffbandit.util.layout")
local panel_api = require("diffbandit.host.panel_api")
local state = require("diffbandit.state")
local keyhelp = require("diffbandit.util.keyhelp")

local M = {}

-- The open file's row: a bar in the gutter and a line highlight, kept apart
-- from the row highlights so it can move without a re-render.
local current_ns = vim.api.nvim_create_namespace("DiffBanditPanelCurrent")
local CURRENT_MARKER = "▎"

local plain_icons = {
  modified = "M",
  added = "A",
  deleted = "D",
  renamed = "R",
  copied = "C",
  untracked = "?",
  unmerged = "U",
  staged = "S",
  partial = "P",
}

local nerd_icons = {
  modified = "󰏫",
  added = "󰐕",
  deleted = "󰍵",
  renamed = "󰑕",
  copied = "󰆏",
  untracked = "󰋗",
  unmerged = "",
  staged = "󰄬",
  partial = "󰡖",
}

local function panel_config(session)
  return config_mod.section((session or {}).config, "git", "panel")
end

local function icons_for(session)
  local config = panel_config(session)
  return ui.use_nerd_icons(config.icons or "auto") and nerd_icons or plain_icons
end

local function stage_symbol(session, state)
  local indicator = panel_config(session).staged_indicator or {}
  return indicator[state] or indicator.unstaged or "□"
end

local function is_review_panel(session)
  return ((session or {}).panel or {}).mode == "review"
    or (((session or {}).file_queue or {}).opts or {}).read_only == true
end

local function next_stage_state(state)
  if state == "staged" or state == "partial" then
    return "unstaged"
  end
  return "staged"
end

local function filename(path)
  return vim.fn.fnamemodify(path or "", ":t")
end

local function dirname(path)
  local dir = vim.fn.fnamemodify(path or "", ":h")
  if dir == "." then
    return ""
  end
  return dir
end

local function entry_kind(entry)
  if entry.kind and entry.kind ~= "" then
    return entry.kind
  end
  if entry.untracked then
    return "untracked"
  end
  local status = entry.status
  if status == "A" then
    return "added"
  elseif status == "D" then
    return "deleted"
  elseif status == "R" then
    return "renamed"
  elseif status == "C" then
    return "copied"
  elseif status == "U" then
    return "unmerged"
  end
  return "modified"
end

local function status_icon(session, entry)
  return icons_for(session)[entry_kind(entry)] or "M"
end

local function row_for_entry(session, entry, index, width, opts)
  opts = opts or {}
  local indent = opts.indent or ""
  local state = (session.panel and session.panel.stage_states or {})[index] or "unstaged"
  local name = filename(entry.path)
  local parent = dirname(entry.path)
  local pr_review = session and session.pr_review
  local local_review = (not pr_review) and session and session.local_review
  local prefix
  local right_badge = ""
  if pr_review then
    local check, _, badge = pr_review:sidebar_badge(entry.path)
    prefix = string.format("  %s%s %s ", indent, check, status_icon(session, entry))
    right_badge = badge
  elseif entry_kind(entry) == "unmerged" then
    prefix = string.format("  %s! %s ", indent, status_icon(session, entry))
  elseif is_review_panel(session) or not config_mod.staging_enabled(session.config) then
    prefix = string.format("  %s%s ", indent, status_icon(session, entry))
  else
    prefix = string.format("  %s%s %s ", indent, stage_symbol(session, state), status_icon(session, entry))
  end
  if local_review and type(local_review.sidebar_badge) == "function" then
    right_badge = local_review:sidebar_badge(entry.path)
  end
  local base = prefix .. name
  local badge_suffix = right_badge ~= "" and (" " .. right_badge) or ""
  local badge_w = vim.fn.strdisplaywidth(badge_suffix)
  local avail = math.max(12, width - badge_w)
  local parent_width = math.max(0, avail - vim.fn.strdisplaywidth(base) - 1)
  local text
  if parent ~= "" and parent_width > 3 and not opts.hide_parent then
    text = base .. " " .. ui.truncate_dotted(parent, parent_width)
  else
    text = ui.truncate_dotted(base, avail)
  end
  if badge_suffix ~= "" then
    local gap = math.max(1, avail - vim.fn.strdisplaywidth(text))
    text = text .. string.rep(" ", gap) .. right_badge
  end
  return {
    text = text,
    name_col = #prefix,
    name_end_col = math.min(#text, #prefix + #name),
  }
end

local function row_group(entry)
  if entry_kind(entry) == "unmerged" then
    return "Merge Conflicts"
  end
  if entry.untracked then
    return "Unversioned Files"
  end
  return "Changes"
end

local function view_mode(session)
  local panel = (session or {}).panel or {}
  local mode = panel.view or state.panel_view or panel_config(session).view
  if mode == "tree" then
    return "tree"
  end
  return "list"
end

local function file_row(session, item, width, opts)
  local row = row_for_entry(session, item.entry, item.index, width, opts)
  return {
    type = "file",
    entry = item.entry,
    index = item.index,
    depth = opts and opts.depth or 0,
    text = row.text,
    name_col = row.name_col,
    name_end_col = row.name_end_col,
  }
end

local function dir_key(group_name, path)
  return group_name .. ":" .. path
end

-- Build a directory tree from the group's entries, collapsing chains of
-- directories that hold nothing but a single subdirectory ("a/b/c").
local function build_tree(items)
  local root = { dirs = {}, files = {} }
  for _, item in ipairs(items) do
    local node = root
    local parts = vim.split(item.entry.path or "", "/", { plain = true })
    for i = 1, #parts - 1 do
      local part = parts[i]
      node.dirs[part] = node.dirs[part] or { name = part, dirs = {}, files = {} }
      node = node.dirs[part]
    end
    node.files[#node.files + 1] = item
  end

  local function compact(node)
    for name, child in pairs(node.dirs) do
      compact(child)
      local only_child
      local count = 0
      for _, grandchild in pairs(child.dirs) do
        count = count + 1
        only_child = grandchild
      end
      if count == 1 and #child.files == 0 then
        child.name = child.name .. "/" .. only_child.name
        child.dirs = only_child.dirs
        child.files = only_child.files
      end
      node.dirs[name] = child
    end
  end
  compact(root)
  return root
end

-- A node's folders and files in the file queue's order. The queue is sorted by
-- full path and ]f/[f, hunk navigation across files and prefetching all step
-- through it by index, so the tree lists children the same way: a folder sorts
-- as "<name>/", which compares like the full paths beneath it.
local function sorted_children(node)
  local list = {}
  for _, child in pairs(node.dirs) do
    list[#list + 1] = { key = child.name .. "/", dir = child }
  end
  for _, item in ipairs(node.files) do
    list[#list + 1] = { key = filename(item.entry.path), item = item }
  end
  table.sort(list, function(a, b)
    return a.key < b.key
  end)
  return list
end

-- Collapsed tree folders for the session's repository, keyed by
-- "<group>:<dir>". Kept in state so they survive panel rebuilds.
local function collapsed_dirs(session)
  local panel = session.panel
  if panel and panel.collapsed_dirs then
    return panel.collapsed_dirs
  end
  local root = (session.file_queue or {}).root or ""
  state.panel_collapsed_dirs[root] = state.panel_collapsed_dirs[root] or {}
  if panel then
    panel.collapsed_dirs = state.panel_collapsed_dirs[root]
  end
  return state.panel_collapsed_dirs[root]
end

local function append_tree_rows(session, rows, group_name, items, width)
  local collapsed = collapsed_dirs(session)
  local tree_config = panel_config(session).tree or {}
  local indent_width = math.max(1, tonumber(tree_config.indent) or 2)
  local icons = tree_config.icons or {}
  local open_icon = icons.open or "▾"
  local closed_icon = icons.closed or "▸"

  local function walk(node, depth, prefix_path)
    for _, sorted in ipairs(sorted_children(node)) do
      local child = sorted.dir
      if child then
        local path = prefix_path == "" and child.name or (prefix_path .. "/" .. child.name)
        local key = dir_key(group_name, path)
        local is_collapsed = collapsed[key] == true
        local lead = string.rep(" ", 2 + depth * indent_width)
          .. (is_collapsed and closed_icon or open_icon) .. " "
        local label = child.name .. "/"
        rows[#rows + 1] = {
          type = "dir",
          dir = path,
          key = key,
          group = group_name,
          depth = depth,
          collapsed = is_collapsed,
          text = ui.truncate_dotted(lead .. label, width),
          name_col = #lead,
          name_end_col = #lead + #label,
        }
        if not is_collapsed then
          walk(child, depth + 1, path)
        end
      else
        rows[#rows + 1] = file_row(session, sorted.item, width, {
          depth = depth,
          indent = string.rep(" ", depth * indent_width),
          hide_parent = true,
        })
      end
    end
  end

  walk(build_tree(items), 0, "")
end

-- Usable text width of the nav window; falls back to the configured width
-- before the window exists.
local function nav_text_width(session)
  local panel = (session or {}).panel or {}
  local win = panel.nav_win
  if win and vim.api.nvim_win_is_valid(win) then
    local info = vim.fn.getwininfo(win)[1]
    local textoff = info and info.textoff or 0
    return math.max(20, vim.api.nvim_win_get_width(win) - textoff)
  end
  return math.max(20, tonumber(panel_config(session).width) or 42)
end

function M.build_rows(session)
  local queue = session.file_queue or {}
  local entries = queue.entries or {}
  local rows = {}
  local width = nav_text_width(session)
  local tree = view_mode(session) == "tree"
  local groups = {
    { name = "Merge Conflicts", entries = {} },
    { name = "Changes", entries = {} },
    { name = "Unversioned Files", entries = {} },
  }
  for index, entry in ipairs(entries) do
    local group_name = row_group(entry)
    local target
    if group_name == "Merge Conflicts" then
      target = groups[1]
    elseif group_name == "Unversioned Files" then
      target = groups[3]
    else
      target = groups[2]
    end
    target.entries[#target.entries + 1] = { entry = entry, index = index }
  end

  for _, group in ipairs(groups) do
    if #group.entries > 0 then
      rows[#rows + 1] = {
        type = "section",
        text = string.format("▾ %s  %d files", group.name, #group.entries),
        name_col = 0,
      }
      if tree then
        append_tree_rows(session, rows, group.name, group.entries, width)
      else
        for _, item in ipairs(group.entries) do
          rows[#rows + 1] = file_row(session, item, width)
        end
      end
    end
  end

  if not is_review_panel(session) and queue.kind == "git" and queue.root and git.in_progress_operation then
    local op = git.in_progress_operation(queue.root)
    if op then
      local step_str = (op.step and op.total) and string.format(" %d/%d", op.step, op.total) or ""
      local sha_str = op.stopped_sha and (" (" .. op.stopped_sha .. ")") or ""
      local banner_text
      if (op.conflicts or 0) > 0 then
        banner_text = string.format("⚡ %s%s%s · %d %s",
          op.label, step_str, sha_str, op.conflicts, op.conflicts == 1 and "conflict" or "conflicts")
      else
        banner_text = string.format("✓ %s%s ready to continue", op.label, step_str)
      end
      local hint_parts = { "[gc] Continue" }
      if op.can_skip then
        hint_parts[#hint_parts + 1] = "[gs] Skip"
      end
      hint_parts[#hint_parts + 1] = "[ga] Abort"
      if #rows > 0 then
        rows[#rows + 1] = { type = "spacer", text = "", name_col = 0 }
      end
      rows[#rows + 1] = {
        type = "op_banner",
        ready = (op.conflicts or 0) == 0,
        text = ui.truncate_dotted(banner_text, width),
        name_col = 0,
      }
      rows[#rows + 1] = {
        type = "op_hint",
        text = ui.truncate_dotted("  " .. table.concat(hint_parts, "  "), width),
        name_col = 0,
      }
    end
  end

  if #rows == 0 then
    rows[#rows + 1] = { type = "empty", text = "No Git changes" }
  end
  return rows
end

local function selected_row(session)
  local panel = session.panel
  if not panel or not panel.nav_win or not vim.api.nvim_win_is_valid(panel.nav_win) then
    return nil
  end
  local row = vim.api.nvim_win_get_cursor(panel.nav_win)[1]
  return (panel.rows or {})[row], row
end

local function first_file_row(rows)
  for index, row in ipairs(rows or {}) do
    if row.type == "file" then
      return index
    end
  end
  return 1
end

local function clamp_file_index(entries, index)
  local count = #(entries or {})
  if count == 0 then
    return 0
  end
  return math.max(1, math.min(index or 1, count))
end

local function find_file_row(rows, entry_index)
  for row_index, row in ipairs(rows or {}) do
    if row.type == "file" and row.index == entry_index then
      return row_index
    end
  end
  return nil
end

-- When the entry sits inside a collapsed folder, land on that folder's row.
local function find_entry_row(rows, entry_index, entries)
  local row = find_file_row(rows, entry_index)
  if row or not entry_index then
    return row
  end
  local entry = (entries or {})[entry_index]
  local path = entry and entry.path
  if not path then
    return nil
  end
  local group_name = row_group(entry)
  for row_index, candidate in ipairs(rows or {}) do
    if candidate.type == "dir" and candidate.collapsed and candidate.group == group_name
        and path:sub(1, #candidate.dir + 1) == candidate.dir .. "/" then
      return row_index
    end
  end
  return nil
end

-- Expand every collapsed folder above the entry. Returns true if any was.
local function expand_to_entry(session, entry)
  local path = entry and entry.path
  if not path then
    return false
  end
  local collapsed = collapsed_dirs(session)
  local group_name = row_group(entry)
  local changed = false
  local dir = path
  while true do
    dir = dir:match("^(.*)/[^/]*$")
    if not dir then
      break
    end
    local key = dir_key(group_name, dir)
    if collapsed[key] then
      collapsed[key] = nil
      changed = true
    end
  end
  return changed
end

local function first_non_file_row(rows)
  if rows and rows[1] and rows[1].type ~= "file" then
    return 1
  end
  return first_file_row(rows)
end

local function set_nav_cursor(session, row)
  local panel = session.panel
  if not panel or not panel.nav_win or not vim.api.nvim_win_is_valid(panel.nav_win) then
    return
  end
  local line_count = math.max(1, vim.api.nvim_buf_line_count(panel.nav_buf))
  row = math.max(1, math.min(row or 1, line_count))
  local model = panel.rows and panel.rows[row]
  pcall(vim.api.nvim_win_set_cursor, panel.nav_win, { row, model and model.name_col or 0 })
end

-- Mark the row of the file open in the diff (host.file_queue_index). Outside
-- the panel its cursor follows that row too, so focusing the panel lands on
-- the open file; opts.cursor moves it even while the panel is focused.
function M.sync_current(session, opts)
  opts = opts or {}
  local panel = session and session.panel
  if not panel or not panel.nav_buf or not vim.api.nvim_buf_is_valid(panel.nav_buf) then
    return
  end
  vim.api.nvim_buf_clear_namespace(panel.nav_buf, current_ns, 0, -1)
  local index = session.file_queue_index
  local entries = (session.file_queue or {}).entries
  local row = find_file_row(panel.rows, index)
  local opened = index ~= panel.synced_index
  panel.synced_index = index
  if not row and opened and view_mode(session) == "tree" and expand_to_entry(session, entries and entries[index]) then
    -- A different file was opened inside a collapsed folder: reveal it. A
    -- folder collapsed over the file already open stays collapsed.
    M.render_nav(session, index)
    return
  end
  row = row or find_entry_row(panel.rows, index, entries)
  if not row or row > vim.api.nvim_buf_line_count(panel.nav_buf) then
    return
  end
  vim.api.nvim_buf_set_extmark(panel.nav_buf, current_ns, row - 1, 0, {
    line_hl_group = "DiffBanditPanelCurrent",
    virt_text = { { CURRENT_MARKER, "DiffBanditPanelCurrentMarker" } },
    virt_text_pos = "overlay",
    priority = 200,
  })
  local nav_win = panel.nav_win
  if nav_win and vim.api.nvim_win_is_valid(nav_win)
      and (opts.cursor or vim.api.nvim_get_current_win() ~= nav_win) then
    set_nav_cursor(session, row)
  end
end

local function row_highlight(entry)
  local kind = entry_kind(entry or {})
  if kind == "unmerged" then
    return "DiffBanditDelete"
  end
  if kind == "added" or kind == "untracked" then
    return "DiffBanditAdd"
  elseif kind == "deleted" then
    return "DiffBanditDelete"
  end
  return "DiffBanditChangeLeft"
end

local function apply_nav_highlights(session)
  local panel = session.panel
  if not panel or not panel.nav_buf or not vim.api.nvim_buf_is_valid(panel.nav_buf) then
    return
  end
  vim.api.nvim_buf_clear_namespace(panel.nav_buf, session.ns, 0, -1)
  for line, row in ipairs(panel.rows or {}) do
    if row.type == "op_banner" then
      local hl = row.ready and "DiffBanditLogAdded" or "DiffBanditLogRemoved"
      vim.api.nvim_buf_add_highlight(panel.nav_buf, session.ns, hl, line - 1, 0, -1)
    elseif row.type == "op_hint" then
      vim.api.nvim_buf_add_highlight(panel.nav_buf, session.ns, "DiffBanditMutedText", line - 1, 0, -1)
    elseif row.type == "section" then
      vim.api.nvim_buf_add_highlight(panel.nav_buf, session.ns, "DiffBanditStatusAccent", line - 1, 0, -1)
    elseif row.type == "dir" then
      vim.api.nvim_buf_add_highlight(panel.nav_buf, session.ns, "Directory", line - 1, row.name_col or 0, row.name_end_col or -1)
    elseif row.type == "file" then
      local start_col = row.name_col or 0
      local end_col = row.name_end_col or -1
      vim.api.nvim_buf_add_highlight(panel.nav_buf, session.ns, row_highlight(row.entry), line - 1, start_col, end_col)
    end
  end
end

local function commit_message_lines_from_buffer(buf)
  if buf and vim.api.nvim_buf_is_valid(buf) then
    return vim.api.nvim_buf_get_lines(buf, 2, -1, false)
  end
  return { "" }
end

function M.capture_message_lines(session)
  local panel = session.panel or {}
  if panel.commit_buf and vim.api.nvim_buf_is_valid(panel.commit_buf) then
    panel.message_lines = commit_message_lines_from_buffer(panel.commit_buf)
  end
  return panel.message_lines or { "" }
end

local function has_text(lines)
  return vim.trim(table.concat(lines or {}, "\n")) ~= ""
end

local function draft_root(session)
  if is_review_panel(session) then
    return nil
  end
  local queue = (session or {}).file_queue
  return queue and queue.kind == "git" and queue.root or nil
end

-- Remember an unfinished commit message per repository, so closing the view
-- (q, :DiffBanditClose, :tabclose) never throws it away; the next panel
-- opened for that repository restores it. A panel that never rendered its
-- message (and carries none) leaves the saved draft alone, and so does amend
-- mode, whose message is the amended commit's rather than a draft.
function M.save_draft(session)
  local panel = (session or {}).panel
  local root = draft_root(session)
  if not (panel and root) or panel.amend then
    return
  end
  local lines
  if panel.message_initialized and panel.commit_buf and vim.api.nvim_buf_is_valid(panel.commit_buf) then
    lines = commit_message_lines_from_buffer(panel.commit_buf)
  else
    lines = panel.message_lines
    if not has_text(lines) then
      return
    end
  end
  state.commit_drafts[root] = has_text(lines) and vim.deepcopy(lines) or nil
end

function M.clear_amend_opts(opts)
  local clean = vim.tbl_extend("force", {}, opts or {})
  clean.stage_base = nil
  clean.amend_mode = nil
  return clean
end

function M.lines_equal(left, right)
  left = left or {}
  right = right or {}
  if #left ~= #right then
    return false
  end
  for index, line in ipairs(left) do
    if line ~= right[index] then
      return false
    end
  end
  return true
end

function M.refresh_stage_states(session)
  local panel = session.panel
  if not panel then
    return {}
  end
  if is_review_panel(session) or not config_mod.staging_enabled(session.config) then
    panel.stage_states = {}
    return panel.stage_states
  end
  local queue = session.file_queue or {}
  panel.stage_states = git.queue_stage_states(queue)
  return panel.stage_states
end

function M.refresh_git_queue(session, opts)
  opts = opts or {}
  local queue = session.file_queue
  if queue and queue.kind == "custom" then
    local current_entry = queue.entries and queue.entries[session.file_queue_index or queue.index or 1]
    local preferred_path = opts.preferred_path or (current_entry and (current_entry.path or current_entry.old_path))
    if type(queue.refresh) == "function" then
      local ok, err = queue.refresh()
      if ok == false then
        if err then
          nvim.notify_info(tostring(err))
        end
        return false, err
      end
    elseif queue.source_cache then
      queue.source_cache = {}
    end
    local count = #(queue.entries or {})
    local idx = count > 0 and math.max(1, math.min(session.file_queue_index or queue.index or 1, count)) or 0
    if preferred_path and count > 0 then
      for i, entry in ipairs(queue.entries) do
        if entry.path == preferred_path or entry.old_path == preferred_path then
          idx = i
          break
        end
      end
    end
    queue.index = idx
    session.file_queue_index = idx
    if count > 0 and type(session.goto_queue_file) == "function" then
      session:goto_queue_file(idx, "top", { preserve_focus = true })
    end
    if session.panel and opts.render_panel ~= false then
      M.render(session, idx > 0 and idx or nil, { no_initial_selection = idx == 0 })
    end
    local events = require("diffbandit.events")
    events.emit("DiffBanditQueueChanged", events.queue_data(session))
    return true, nil
  end
  if not queue or queue.kind ~= "git" then
    return false, "no Git file queue configured"
  end

  if opts.capture_message ~= false then
    M.capture_message_lines(session)
  end

  local current_entry = queue.entries and queue.entries[session.file_queue_index or queue.index or 1]
  local preferred_path = opts.preferred_path or (current_entry and (current_entry.path or current_entry.old_path))
  local queue_opts = vim.tbl_extend("force", {}, queue.opts or {})
  queue_opts.pathspecs = queue_opts.pathspecs or {}
  local git_config = vim.tbl_extend("force", {}, (session.config or {}).git or {}, {
    hex = config_mod.section(session.config, "ui", "hex"),
  })
  local next_queue, err = git.queue(queue_opts, git_config)
  if not next_queue then
    if not git.is_no_changes(err) then
      nvim.notify_info(tostring(err))
      return false, err
    end
    queue.entries = {}
    queue.index = opts.empty_index or 0
    session.file_queue = queue
    session.file_queue_index = queue.index
    if opts.on_no_changes then
      opts.on_no_changes(session, queue)
    elseif session.panel and opts.render_panel ~= false then
      M.render(session, nil, { no_initial_selection = true, refresh_stage_states = true })
    end
    return true, nil
  end

  local target_index = opts.default_index
  if target_index == nil then
    target_index = next_queue.index or 1
  end
  local found_preferred = false
  if preferred_path then
    for index, entry in ipairs(next_queue.entries or {}) do
      if entry.path == preferred_path or entry.old_path == preferred_path then
        target_index = index
        found_preferred = true
        break
      end
    end
  end
  if preferred_path and not found_preferred and opts.fallback_index then
    target_index = clamp_file_index(next_queue.entries, opts.fallback_index)
  end
  next_queue.index = target_index
  session.file_queue = next_queue
  session.file_queue_index = target_index
  if opts.on_queue then
    opts.on_queue(session, next_queue, target_index)
  elseif session.panel and opts.render_panel ~= false then
    M.render(session, target_index > 0 and target_index or nil, {
      no_initial_selection = target_index == 0,
      refresh_stage_states = true,
    })
  end
  return true, nil
end

local function staged_count(states)
  local count = 0
  for _, state in pairs(states or {}) do
    if state == "staged" or state == "partial" then
      count = count + 1
    end
  end
  return count
end

local function same_entries(a, b)
  a, b = a or {}, b or {}
  if #a ~= #b then
    return false
  end
  for index, entry in ipairs(a) do
    local other = b[index]
    if entry.path ~= other.path or entry.old_path ~= other.old_path
        or entry.status ~= other.status or entry.raw_status ~= other.raw_status then
      return false
    end
  end
  return true
end

-- Adopt a queue that live reload built, without asking the user anything or
-- moving them: the selected row is kept by name, and a commit message being
-- written is left alone. queue.operation names the state of a merge, rebase or
-- the like ("" when there is none, nil when the backend does not say).
-- Returns whether the file list changed.
function M.adopt_live_queue(session, queue, index)
  local previous = session.file_queue or {}
  local changed = not same_entries(previous.entries, queue.entries)
  session.file_queue = queue
  session.file_queue_index = index
  queue.index = index
  queue.normal_opts = previous.normal_opts

  local panel = session.panel
  if not panel then
    return changed
  end
  local before = panel.stage_states or {}
  local states = M.refresh_stage_states(session)
  local banner_changed = false
  local operation = queue.operation
  if operation then
    local shown = false
    for _, row in ipairs(panel.rows or {}) do
      shown = shown or row.type == "op_banner"
    end
    banner_changed = shown ~= (operation ~= "") or (shown and panel.live_operation ~= operation)
    panel.live_operation = operation
  end
  if not changed and not banner_changed and vim.deep_equal(before, states) then
    for _, row in ipairs(panel.rows or {}) do
      if row.type == "file" then
        row.entry = queue.entries[row.index] or row.entry
      end
    end
    return false
  end

  local row, line = selected_row(session)
  local view = line and vim.api.nvim_win_call(panel.nav_win, vim.fn.winsaveview) or nil
  local focused = panel.nav_win == vim.api.nvim_get_current_win()
  M.render_nav(session, nil, { target_row = line })
  if line and (focused or index == 0) then
    for candidate_index, candidate in ipairs(panel.rows) do
      local same = row and candidate.type == row.type and candidate.group == row.group
        and (row.type == "file" and candidate.entry.path == row.entry.path
          or row.type ~= "file" and candidate.key == row.key)
      if same then
        line = candidate_index
        break
      end
    end
    set_nav_cursor(session, line)
  end
  if view then
    vim.api.nvim_win_call(panel.nav_win, function()
      vim.fn.winrestview({ topline = view.topline, leftcol = view.leftcol })
    end)
  end

  if staged_count(before) ~= staged_count(states) then
    if panel.commit_win and panel.commit_win == vim.api.nvim_get_current_win() then
      -- render_commit rewrites the buffer: wait until the user leaves it.
      if not panel.live_commit_autocmd then
        panel.live_commit_autocmd = vim.api.nvim_create_autocmd("WinLeave", {
          buffer = panel.commit_buf,
          once = true,
          callback = function()
            panel.live_commit_autocmd = nil
            vim.schedule(function()
              if not session.disposed then
                M.render_commit(session)
              end
            end)
          end,
        })
      end
    else
      M.render_commit(session)
    end
  end
  return changed
end

local function escape_gitignore_path(path)
  path = tostring(path or ""):gsub("\\", "/")
  path = path:gsub("([%*%?%[%]])", "\\%1")
  if path:sub(1, 1) == "#" or path:sub(1, 1) == "!" then
    path = "\\" .. path
  end
  return path
end

local function ignore_patterns_for(entry)
  local path = entry and entry.path or ""
  if path == "" then
    return {}
  end
  local patterns = {
    { kind = "ignore", pattern = "/" .. escape_gitignore_path(path), label = "Ignore exact path" },
  }
  local name = filename(path)
  local extension = name:match("^.+(%.[^%.%/]+)$")
  if extension and extension ~= "" then
    patterns[#patterns + 1] = {
      kind = "ignore",
      pattern = "*" .. escape_gitignore_path(extension),
      label = "Ignore *" .. extension,
    }
  end
  local parent = dirname(path)
  if parent ~= "" then
    patterns[#patterns + 1] = {
      kind = "ignore",
      pattern = "/" .. escape_gitignore_path(parent) .. "/",
      label = "Ignore " .. parent .. "/",
    }
  end
  return patterns
end

local function file_actions_for_entry(session, entry, state)
  if is_review_panel(session) then
    return {}
  end
  if not entry or not entry.path then
    return {}
  end
  local actions = {}
  local kind = entry_kind(entry)
  local can_stage = kind ~= "unmerged" and config_mod.staging_enabled(session.config)
  if can_stage then
    if state == "staged" or state == "partial" then
      actions[#actions + 1] = { id = "unstage", label = "Unstage file", action = "unstage" }
    else
      actions[#actions + 1] = { id = "stage", label = "Stage file", action = "stage" }
    end
  end
  if entry.untracked then
    actions[#actions + 1] = {
      id = "delete_untracked",
      label = "Delete untracked file",
      action = "delete_untracked",
      confirm = "Delete untracked file " .. tostring(entry.path) .. "?",
    }
    for _, pattern in ipairs(ignore_patterns_for(entry)) do
      actions[#actions + 1] = {
        id = "ignore:" .. pattern.pattern,
        label = pattern.label,
        action = "ignore",
        pattern = pattern.pattern,
      }
    end
    return actions
  end
  if (state == "unstaged" or state == "partial")
      and kind ~= "unmerged"
      and kind ~= "renamed"
      and kind ~= "copied"
      and kind ~= "typechange"
      and entry.actions_enabled ~= false then
    local label = kind == "deleted" and "Restore deleted file" or "Discard unstaged changes"
    actions[#actions + 1] = {
      id = "discard_worktree",
      label = label,
      action = "discard_worktree",
      confirm = label .. " for " .. tostring(entry.path) .. "?",
    }
  end
  return actions
end

function M.file_actions_for_entry(session, entry, state)
  state = state or git.file_stage_state(((session or {}).file_queue or {}).root, entry, ((session or {}).file_queue or {}).opts or {})
  return file_actions_for_entry(session, entry, state)
end

local function find_action(actions, action_id)
  if type(action_id) == "table" then
    return action_id
  end
  for _, action in ipairs(actions or {}) do
    if action.id == action_id or action.action == action_id then
      return action
    end
  end
  return nil
end

local function confirm_file_action(action, opts)
  if opts and opts.confirm == false then
    return true
  end
  if not action or not action.confirm then
    return true
  end
  return vim.fn.confirm("DiffBandit: " .. action.confirm, "&Yes\n&No", 2) == 1
end

local function refresh_after_file_action(session, entry, row_index)
  if type(session.refresh_git_queue) ~= "function" then
    return
  end
  session:refresh_git_queue(entry and entry.path, {
    fallback_index = row_index,
    preserve_panel_selection = row_index,
  })
  M.focus_nav(session)
end

local function execute_file_action(session, row, action, opts)
  opts = opts or {}
  if not row or row.type ~= "file" or not row.entry then
    return false, "no file selected"
  end
  local queue = session.file_queue or {}
  local entry = row.entry
  local ok, err
  if action.action == "stage" then
    ok, err = git.stage_file(queue.root, entry, queue.opts or {})
  elseif action.action == "unstage" then
    ok, err = git.unstage_file(queue.root, entry, queue.opts or {})
  elseif action.action == "discard_worktree" then
    if not confirm_file_action(action, opts) then
      return false, "cancelled"
    end
    ok, err = git.discard_worktree_file(queue.root, entry)
  elseif action.action == "delete_untracked" then
    if not confirm_file_action(action, opts) then
      return false, "cancelled"
    end
    ok, err = git.delete_untracked_file(queue.root, entry)
  elseif action.action == "ignore" then
    ok, err = git.append_gitignore(queue.root, action.pattern)
  else
    return false, "unsupported file action"
  end
  if not ok then
    nvim.notify_info(tostring(err))
    return false, err
  end
  refresh_after_file_action(session, entry, row.index)
  return true, nil
end

function M.run_file_action(session, action_id, opts)
  local row = selected_row(session)
  if not row or row.type ~= "file" then
    nvim.notify_info("no file selected")
    return false, "no file selected"
  end
  local panel = session.panel or {}
  local state = (panel.stage_states or {})[row.index]
    or git.file_stage_state((session.file_queue or {}).root, row.entry, (session.file_queue or {}).opts or {})
  local actions = file_actions_for_entry(session, row.entry, state)
  local action = find_action(actions, action_id)
  if not action then
    nvim.notify_info("file action is not available for " .. tostring(row.entry.path))
    return false, "file action is not available"
  end
  return execute_file_action(session, row, action, opts)
end

function M.review_details(queue)
  local review = ((queue or {}).opts or {}).review or {}
  if review.kind == "commit" then
    local commit = review.commit or {}
    local walk = (queue or {}).log_walk
    return {
      title = (commit.short_hash or review.target or "Commit") .. " " .. (commit.subject or ""),
      subtitle = walk and string.format("Commit %d of %d in the log", walk.index, #walk.commits) or "Commit changes",
      base = review.base,
      target = review.target,
      author = commit.author,
      date = commit.date,
    }
  elseif review.kind == "compare" then
    return {
      title = "Compare " .. tostring(review.requested_base or review.base) .. " with " .. tostring(review.target),
      subtitle = review.direct and "Direct branch comparison" or "Merge-base branch comparison",
      base = review.base,
      target = review.target,
    }
  elseif review.kind == "stash" then
    local st = review.stash or {}
    return {
      title = review.title or (st.reference or "Stash"),
      subtitle = review.subtitle or "Stash changes",
      base = review.base,
      target = review.target,
      author = st.author,
      date = st.date,
    }
  elseif review.kind == "custom" then
    return {
      title = review.title or "Diff review",
      subtitle = review.subtitle,
    }
  end
  return {
    title = "Git review",
  }
end

function M.open_file_actions(session)
  local row = selected_row(session)
  if not row or row.type ~= "file" then
    nvim.notify_info("no file selected")
    return
  end
  local panel = session.panel or {}
  local state = (panel.stage_states or {})[row.index]
    or git.file_stage_state((session.file_queue or {}).root, row.entry, (session.file_queue or {}).opts or {})
  local actions = file_actions_for_entry(session, row.entry, state)
  if #actions == 0 then
    nvim.notify_info("no file actions available for " .. tostring(row.entry.path))
    return
  end
  vim.ui.select(actions, {
    prompt = "DiffBandit file action",
    format_item = function(action)
      return action.label
    end,
  }, function(action)
    if action then
      execute_file_action(session, row, action, {})
    end
  end)
end

-- navigation.open_file_key: open the selected file in a tab of its own, at
-- the active hunk of the diff (the first hunk until ]c moves on). A file the
-- diff is not showing yet is loaded first; a host without a diff (a merge, a
-- standalone panel) opens the working-tree file at the top.
function M.open_file(session)
  local row = selected_row(session)
  if not row or row.type ~= "file" then
    nvim.notify_info("no file selected")
    return false
  end
  if panel_api.has(session, "open_file_at_hunk") and entry_kind(row.entry) ~= "unmerged" then
    if row.index ~= session.file_queue_index then
      local ok, loaded = panel_api.goto_queue_file(session, row.index, "top", { preserve_focus = true })
      if not (ok and loaded) then
        return false
      end
    end
    return session:open_file_at_hunk()
  end
  local root = (session.file_queue or {}).root
  local path = root and (root .. "/" .. row.entry.path) or row.entry.path
  if not (vim.uv or vim.loop).fs_stat(path) then
    nvim.notify_info(tostring(row.entry.path) .. " is not in the working tree")
    return false
  end
  return require("diffbandit.session.open_file").open(session, { path = path, line = 1 })
end

function M.render_nav(session, preferred_entry_index, opts)
  opts = opts or {}
  local panel = session.panel
  if not panel or not panel.nav_buf or not vim.api.nvim_buf_is_valid(panel.nav_buf) then
    return
  end

  panel.stage_states = panel.stage_states or {}
  panel.rows = M.build_rows(session)
  if panel.nav_win and vim.api.nvim_win_is_valid(panel.nav_win) then
    panel.rendered_width = vim.api.nvim_win_get_width(panel.nav_win)
  end
  local lines = {}
  for _, row in ipairs(panel.rows) do
    lines[#lines + 1] = row.text
  end
  nvim.set_buffer_options(panel.nav_buf, { modifiable = true })
  vim.api.nvim_buf_set_lines(panel.nav_buf, 0, -1, false, lines)
  nvim.set_buffer_options(panel.nav_buf, { modifiable = false })
  apply_nav_highlights(session)
  keyhelp.place_hint(panel.nav_buf, session.ns, 0,
    keyhelp.hint(config_mod.section(session.config, "navigation").help_key))

  local target_row
  if opts.no_initial_selection then
    target_row = first_non_file_row(panel.rows)
  else
    local entries = (session.file_queue or {}).entries
    target_row = opts.target_row
      or preferred_entry_index and find_entry_row(panel.rows, preferred_entry_index, entries)
      or find_entry_row(panel.rows, session.file_queue_index, entries)
      or first_file_row(panel.rows)
  end
  set_nav_cursor(session, target_row)
  M.sync_current(session)
end

function M.render_commit(session)
  local panel = session.panel
  if not panel or not panel.commit_buf or not vim.api.nvim_buf_is_valid(panel.commit_buf) then
    return
  end
  if is_review_panel(session) then
    local lines
    if session.pr_review and type(session.pr_review.progress_card_lines) == "function" then
      lines = session.pr_review:progress_card_lines()
    else
      local details = panel.details or {}
      lines = {}
      if details.title and details.title ~= "" then
        lines[#lines + 1] = details.title
      else
        lines[#lines + 1] = "Git review"
      end
      if details.subtitle and details.subtitle ~= "" then
        lines[#lines + 1] = details.subtitle
      end
      if details.base and details.target then
        lines[#lines + 1] = "Range: " .. tostring(details.base) .. " -> " .. tostring(details.target)
      end
      if details.author and details.author ~= "" then
        lines[#lines + 1] = "Author: " .. tostring(details.author)
      end
      if details.date and details.date ~= "" then
        lines[#lines + 1] = "Date: " .. tostring(details.date)
      end
      local help = M.review_help(session)
      if help ~= "" then
        lines[#lines + 1] = ""
        lines[#lines + 1] = help
      end
    end
    nvim.set_buffer_options(panel.commit_buf, { modifiable = true })
    vim.api.nvim_buf_set_lines(panel.commit_buf, 0, -1, false, lines)
    vim.api.nvim_buf_clear_namespace(panel.commit_buf, session.ns, 0, -1)
    vim.api.nvim_buf_add_highlight(panel.commit_buf, session.ns, "DiffBanditStatusAccent", 0, 0, -1)
    pcall(vim.api.nvim_set_option_value, "modified", false, { buf = panel.commit_buf })
    nvim.set_buffer_options(panel.commit_buf, { modifiable = false })
    return
  end
  local amend = panel.amend and "on" or "off"
  local status_line = string.format("Amend: %s    Staged files: %d", amend, staged_count(panel.stage_states))
  local message_label_chunks = { { "Commit message:", "DiffBanditStatus" } }
  if panel.validation_message and panel.validation_message ~= "" then
    message_label_chunks[#message_label_chunks + 1] = {
      "  " .. panel.validation_message,
      "DiffBanditDelete",
    }
  else
    local keys = panel_config(session).keys or {}
    local hint = ":w commit"
    if keys.toggle_amend and keys.toggle_amend ~= "" then
      hint = hint .. "  " .. keys.toggle_amend .. " amend"
    end
    message_label_chunks[#message_label_chunks + 1] = { "  " .. hint, "Comment" }
  end
  if not panel.message_initialized then
    panel.message_initialized = true
    local root = draft_root(session)
    local draft = root and state.commit_drafts[root]
    if draft and not panel.amend and not has_text(panel.message_lines) then
      panel.message_lines = vim.deepcopy(draft)
    end
    if #(panel.message_lines or {}) == 0 then
      panel.message_lines = { "" }
    end
  else
    panel.message_lines = commit_message_lines_from_buffer(panel.commit_buf)
  end
  local lines = panel.message_lines or { "" }
  if #lines == 0 then
    lines = { "" }
  end
  local buffer_lines = { "", "" }
  vim.list_extend(buffer_lines, lines)
  nvim.set_buffer_options(panel.commit_buf, { modifiable = true })
  vim.api.nvim_buf_set_lines(panel.commit_buf, 0, -1, false, buffer_lines)
  vim.api.nvim_buf_clear_namespace(panel.commit_buf, session.ns, 0, -1)
  pcall(vim.api.nvim_buf_set_extmark, panel.commit_buf, session.ns, 0, 0, {
    virt_text = { { status_line, "DiffBanditStatusAccent" } },
    virt_text_pos = "overlay",
    priority = 50,
  })
  pcall(vim.api.nvim_buf_set_extmark, panel.commit_buf, session.ns, 1, 0, {
    virt_text = message_label_chunks,
    virt_text_pos = "overlay",
    priority = 50,
  })
  pcall(vim.api.nvim_set_option_value, "modified", false, { buf = panel.commit_buf })
  nvim.set_buffer_options(panel.commit_buf, { modifiable = true })
end

function M.render(session, preferred_entry_index, opts)
  opts = opts or {}
  if opts.refresh_stage_states then
    M.refresh_stage_states(session)
  end
  M.render_nav(session, preferred_entry_index, opts)
  M.render_commit(session)
end

local function preview_selected(session, opts)
  opts = opts or {}
  local row = selected_row(session)
  if not row or row.type ~= "file" then
    return
  end
  if entry_kind(row.entry) == "unmerged" and panel_api.has(session, "open_merge_file") then
    panel_api.open_merge_file(session, row.index, { preserve_focus = true })
    return
  end
  if row.index == session.file_queue_index then
    return
  end
  panel_api.goto_queue_file(session, row.index, "top", {
    preserve_focus = true,
    skip_panel_render = true,
    defer_editable = opts.defer_editable ~= false,
  })
end

function M.preview_selected(session)
  local config = panel_config(session)
  if config.preview_on_cursor == false then
    return
  end
  local delay = tonumber(config.preview_debounce_ms) or 0
  local panel = session.panel
  if not panel then
    return
  end
  panel.preview_token = (panel.preview_token or 0) + 1
  local token = panel.preview_token
  local pending_token = pending.begin("panel_preview")
  vim.defer_fn(function()
    pending.done(pending_token)
    if session.disposed or not session.panel or session.panel.preview_token ~= token then
      return
    end
    preview_selected(session, { defer_editable = true })
  end, math.max(0, delay))
end

-- The file list's focus_diff key: show the selected file, then focus its diff.
-- With preview_on_cursor the file is usually loaded already; without it this
-- is the only thing that loads it. Loading can hand over to a new host (a
-- standalone panel becomes a diff, a diff becomes a merge), possibly in a new
-- tab, so the diff is focused on whichever host owns the current tab after.
function M.open_selected(session)
  local row = selected_row(session)
  if row and row.type == "file" and row.index ~= session.file_queue_index then
    if session.panel then
      -- Drop any debounced preview still waiting to fire.
      session.panel.preview_token = (session.panel.preview_token or 0) + 1
    end
    preview_selected(session, { defer_editable = false })
    local host = state.sessions[vim.api.nvim_get_current_tabpage()]
    if host and not host.disposed then
      session = host
    end
  end
  M.focus_diff(session)
end

function M.move(session, delta)
  local panel = session.panel
  if not panel or not panel.rows then
    return
  end
  local row, current = selected_row(session)
  current = current or 1
  local function selectable(model)
    return model.type == "file" or model.type == "dir"
  end
  local next_row = row and selectable(row) and (current + delta) or current
  while next_row >= 1 and next_row <= #panel.rows do
    if selectable(panel.rows[next_row]) then
      set_nav_cursor(session, next_row)
      M.preview_selected(session)
      return
    end
    next_row = next_row + delta
  end
end

-- Collapse or expand the folder under the cursor (tree view only). With
-- opts.parent, a file row collapses the folder it sits in.
function M.toggle_dir(session, opts)
  opts = opts or {}
  local panel = session.panel
  local row, row_index = selected_row(session)
  if not panel or not row then
    return false
  end
  if row.type == "file" and opts.parent and (row.depth or 0) > 0 then
    for candidate = row_index - 1, 1, -1 do
      local parent = panel.rows[candidate]
      if parent.type == "dir" and parent.depth == row.depth - 1 then
        row, row_index = parent, candidate
        break
      end
    end
  end
  if row.type ~= "dir" then
    return false
  end
  collapsed_dirs(session)[row.key] = not row.collapsed or nil
  M.render_nav(session, nil, { target_row = row_index })
  return true
end

-- Switch the file list between flat and tree layouts, keeping the selection.
function M.toggle_view(session)
  local panel = session.panel
  if not panel then
    return
  end
  local row = selected_row(session)
  panel.view = view_mode(session) == "tree" and "list" or "tree"
  state.panel_view = panel.view
  local entry_index = row and row.type == "file" and row.index or session.file_queue_index
  M.render_nav(session, entry_index)
end

function M.view_mode(session)
  return view_mode(session)
end

function M.focus_diff(session)
  if type(session.materialize_editable_buffers) == "function" then
    session:materialize_editable_buffers()
  end
  if session.right_win and vim.api.nvim_win_is_valid(session.right_win) then
    vim.api.nvim_set_current_win(session.right_win)
  end
end

function M.focus_nav(session)
  local panel = session.panel
  if panel and panel.nav_win and vim.api.nvim_win_is_valid(panel.nav_win) then
    vim.api.nvim_set_current_win(panel.nav_win)
  end
end

-- True when the host's panel is visible with its windows intact (just the
-- file tree for a nav_only panel).
function M.is_open(host)
  local panel = host and host.panel
  return (panel
    and panel.visible
    and panel.nav_win and vim.api.nvim_win_is_valid(panel.nav_win)
    and (panel.nav_only or (panel.commit_win and vim.api.nvim_win_is_valid(panel.commit_win)))) and true or false
end

-- Open the nav/commit window pair to the left of anchor and apply the shared
-- panel window options. The host provides panel.nav_buf/commit_buf.
function M.open_windows(host, anchor)
  local config = panel_config(host)
  local width = config.width or 42
  local height = config.commit_height or 10
  local nav_win = vim.api.nvim_open_win(host.panel.nav_buf, false, {
    split = "left",
    win = anchor,
    width = width,
  })
  local commit_win
  if not host.panel.nav_only then
    commit_win = vim.api.nvim_open_win(host.panel.commit_buf, false, {
      split = "below",
      win = nav_win,
      height = height,
    })
  end
  host.panel.nav_win = nav_win
  host.panel.commit_win = commit_win
  host.panel.visible = true
  nvim.set_window_options(nav_win, layout.win_opts.panel())
  nvim.set_window_width(nav_win, width)
  if commit_win then
    nvim.set_window_options(commit_win, layout.win_opts.panel_commit(is_review_panel(host)))
    nvim.set_window_width(commit_win, width)
    nvim.set_window_height(commit_win, height)
  end
  return nav_win, commit_win
end

function M.focus_commit(session)
  local panel = session.panel
  if panel and panel.commit_win and vim.api.nvim_win_is_valid(panel.commit_win) then
    vim.api.nvim_set_current_win(panel.commit_win)
    pcall(vim.api.nvim_win_set_cursor, panel.commit_win, { math.min(3, vim.api.nvim_buf_line_count(panel.commit_buf)), 0 })
  elseif panel and panel.nav_only then
    M.focus_nav(session)
  end
end

function M.navigate_change(session, direction)
  if panel_api.has(session, "goto_next_chunk") then
    if direction == "prev" then
      panel_api.goto_prev_chunk(session)
    else
      panel_api.goto_next_chunk(session)
    end
    M.focus_nav(session)
    return
  end

  local row, row_index = selected_row(session)
  if row and row.type ~= "file" and session.panel then
    -- Step over folder and section rows to the nearest file.
    local step = direction == "prev" and -1 or 1
    local rows = session.panel.rows or {}
    local candidate = row_index + step
    while rows[candidate] and rows[candidate].type ~= "file" do
      candidate = candidate + step
    end
    if rows[candidate] then
      set_nav_cursor(session, candidate)
      row = rows[candidate]
    end
  elseif not row then
    M.move(session, direction == "prev" and -1 or 1)
    row = selected_row(session)
  end
  if row and row.type == "file" and panel_api.has(session, "goto_queue_file") then
    if entry_kind(row.entry) == "unmerged" and panel_api.has(session, "open_merge_file") then
      panel_api.open_merge_file(session, row.index, { navigate_change = direction })
      return
    end
    panel_api.goto_queue_file(session, row.index, { navigate_change = direction })
  end
end

function M.navigate_file(session, direction)
  local queue = session and session.file_queue
  if not queue or not panel_api.has(session, "goto_queue_file") then
    return
  end
  local current = session.file_queue_index or queue.index or 1
  local delta = direction == "prev" and -1 or 1
  panel_api.goto_queue_file(session, current + delta, "top", { preserve_focus = true })
end

function M.toggle_stage(session)
  if is_review_panel(session) then
    nvim.notify_info("staging is disabled in read-only Git review views")
    return
  end
  local row, row_index = selected_row(session)
  if not row or row.type ~= "file" then
    return
  end
  if entry_kind(row.entry) == "unmerged" then
    nvim.notify_info("resolve merge conflicts before staging " .. tostring(row.entry.path))
    return
  end
  local queue = session.file_queue or {}
  local panel = session.panel or {}
  panel.stage_states = panel.stage_states or {}
  local previous = panel.stage_states[row.index] or "unstaged"
  panel.stage_states[row.index] = next_stage_state(previous)
  M.render(session, row.index)
  if row_index then
    set_nav_cursor(session, row_index)
  end

  git.toggle_file_stage_async(queue.root, row.entry, queue.opts or {}, previous, function(ok, err)
    if session.disposed then
      return
    end
    if not ok then
      panel.stage_states[row.index] = previous
      M.render(session, row.index)
      nvim.notify_info(tostring(err))
      return
    end
    if panel_api.has(session, "refresh_git_queue") then
      panel_api.refresh_git_queue(session, row.entry.path, { preserve_panel_selection = row.index })
    end
  end)
end

function M.toggle_amend(session)
  if is_review_panel(session) then
    return
  end
  local panel = session.panel
  if not panel then
    return
  end
  if panel_api.has(session, "set_amend_mode") then
    panel_api.set_amend_mode(session, not panel.amend)
  end
end

local function commit_message(session)
  local panel = session.panel or {}
  local lines = commit_message_lines_from_buffer(panel.commit_buf)
  if panel.commit_buf and vim.api.nvim_buf_is_valid(panel.commit_buf) then
    return table.concat(lines, "\n")
  end
  return table.concat(panel.message_lines or {}, "\n")
end

function M.commit(session)
  if is_review_panel(session) then
    nvim.notify_info("commits are disabled in read-only Git review views")
    return false, "read-only Git review view"
  end
  local panel = session.panel or {}
  panel.validation_message = nil
  local ok, err = git.commit((session.file_queue or {}).root, commit_message(session), { amend = panel.amend })
  if not ok then
    panel.validation_message = tostring(err or "commit failed")
    M.render_commit(session)
    nvim.notify_warn(panel.validation_message)
    return false, err
  end
  local root = draft_root(session)
  if root then
    state.commit_drafts[root] = nil
  end
  panel.message_lines = { "" }
  panel.message_initialized = false
  panel.validation_message = nil
  if panel_api.has(session, "clear_amend_mode") then
    panel_api.clear_amend_mode(session)
  else
    panel.amend = false
    panel.amend_loaded = false
  end
  panel_api.refresh_git_queue(session)
  nvim.notify_info("committed changes")
  return true, nil
end

-- Delete a closed host's panel buffers. The commit buffer is an acwrite
-- buffer that is usually modified, so leaving it loaded would make :qa fail
-- with E37; its text is already saved as a draft by save_draft().
function M.delete_buffers(session)
  local panel = (session or {}).panel
  if not panel then
    return
  end
  for _, buf in ipairs({ panel.nav_buf, panel.commit_buf }) do
    if buf and vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_set_option_value, "modified", false, { buf = buf })
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end
end

-- Hide the panel windows. Closing the whole view is the host's close(), which
-- the panel's close key calls directly.
function M.close(session)
  local panel = session.panel
  if not panel then
    return
  end
  for _, win in ipairs({ panel.nav_win, panel.commit_win }) do
    if win and vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
  end
  panel.visible = false
end

-- Staged-state symbols, explained in the help window.
local function staged_indicator_notes(session)
  local indicator = panel_config(session).staged_indicator or {}
  local rows = {}
  for _, item in ipairs({
    { indicator.unstaged, "Not staged" },
    { indicator.partial, "Partly staged" },
    { indicator.staged, "Staged" },
  }) do
    if item[1] and item[1] ~= "" then
      rows[#rows + 1] = { keys = item[1], desc = item[2] }
    end
  end
  return rows
end

function M.show_key_help(session)
  local buf = vim.api.nvim_get_current_buf()
  local panel = session.panel or {}
  local notes = {}
  if buf == panel.commit_buf and not is_review_panel(session) then
    notes[#notes + 1] = {
      title = "Commit",
      rows = { { keys = ":w", desc = "Commit staged changes with this message" } },
    }
  elseif not is_review_panel(session) and config_mod.staging_enabled(session.config) then
    local rows = staged_indicator_notes(session)
    if #rows > 0 then
      notes[#notes + 1] = { title = "File list", rows = rows }
    end
  end
  keyhelp.open(buf, {
    title = buf == panel.commit_buf and not is_review_panel(session) and "Commit message" or "Commit panel",
    notes = notes,
    order = { "General", "Files", "Staging and actions", "Commit" },
    help_key = config_mod.section(session.config, "navigation").help_key,
    close_key = config_mod.close_key(session.config, (panel_config(session).keys or {}).close) or false,
  })
end

-- One-line key summary shown in read-only reviews, built from the
-- configured keys so remaps and disabled keys stay accurate.
function M.review_help(session)
  local keys = panel_config(session).keys or {}
  local file_keys = config_mod.section((session or {}).config, "git", "file_keys")
  local help_key = config_mod.section((session or {}).config, "navigation").help_key
  local parts = {}
  local function add(lhs, label)
    if lhs and lhs ~= "" then
      parts[#parts + 1] = lhs .. " " .. label
    end
  end
  add(keys.focus_diff, "focus diff")
  if session.file_queue and file_keys.next and file_keys.prev then
    add(file_keys.next .. "/" .. file_keys.prev, "files")
  end
  local log_keys = config_mod.section((session or {}).config, "git", "log_keys")
  if session.file_queue and session.file_queue.log_walk and log_keys.next and log_keys.prev then
    add(log_keys.next .. "/" .. log_keys.prev, "commits")
  end
  local hunk_keys = config_mod.section((session or {}).config, "navigation", "hunk_keys")
  if hunk_keys.next and hunk_keys.prev then
    add(hunk_keys.next .. "/" .. hunk_keys.prev, "hunks")
  end
  if panel_api.has(session, "scroll_diff") and keys.scroll_diff_down and keys.scroll_diff_up
      and keys.scroll_diff_down ~= "" and keys.scroll_diff_up ~= "" then
    add(keys.scroll_diff_down .. "/" .. keys.scroll_diff_up, "scroll")
  end
  add(keys.close, "close")
  add(help_key, "help")
  return table.concat(parts, "  ")
end

local function setup_commit_write_command(session)
  local panel = session.panel
  if not panel or not panel.commit_buf or not vim.api.nvim_buf_is_valid(panel.commit_buf) then
    return
  end
  if panel.commit_write_autocmd then
    pcall(vim.api.nvim_del_autocmd, panel.commit_write_autocmd)
    panel.commit_write_autocmd = nil
  end
  panel.commit_write_autocmd = vim.api.nvim_create_autocmd("BufWriteCmd", {
    buffer = panel.commit_buf,
    callback = function()
      M.commit(session)
    end,
  })
end

function M.setup_keymaps(session)
  local panel = session.panel
  if not panel or not panel.nav_buf then
    return
  end
  local keys = panel_config(session).keys or {}
  local file_keys = config_mod.section((session or {}).config, "git", "file_keys")
  local review = is_review_panel(session)
  local show_staging = config_mod.staging_enabled(session.config)
  local has_queue = session.file_queue ~= nil
  local log_keys = config_mod.section((session or {}).config, "git", "log_keys")
  local has_log = review and session.file_queue ~= nil and session.file_queue.log_walk ~= nil
  local function step_log(delta)
    return function()
      require("diffbandit").git_log_step(session, delta)
    end
  end
  local has_vcs_root = session.file_queue ~= nil
    and session.file_queue.kind == "git"
    and session.file_queue.root ~= nil
  local vcs_root = has_vcs_root and session.file_queue.root or nil
  local function open_workspace(method, extra)
    return function()
      local db = require("diffbandit")
      local res, err = db[method](vim.tbl_extend("force", { root = vcs_root }, extra or {}))
      if not res and err then
        nvim.notify_error(tostring(err))
      end
    end
  end
  local function run_operation_action(kind)
    return function()
      if not vcs_root then
        return
      end
      if kind == "abort" then
        local op = git.in_progress_operation and git.in_progress_operation(vcs_root) or nil
        if not op then
          nvim.notify_info("no Git operation in progress")
          return
        end
        local choice = vim.fn.confirm("Abort in-progress " .. op.label .. " and restore previous state?", "&Abort\n&Cancel", 2)
        if choice ~= 1 then
          return
        end
        local ok, msg = git.operation_abort(vcs_root)
        if not ok then
          nvim.notify_error(tostring(msg))
          return
        end
        nvim.notify_info(tostring(msg))
      elseif kind == "skip" then
        local ok, msg, conflicted = git.operation_skip(vcs_root)
        if not ok then
          nvim.notify_error(tostring(msg))
          return
        end
        if conflicted then
          nvim.notify_warn(tostring(msg))
        else
          nvim.notify_info(tostring(msg))
        end
      else
        local ok, msg, conflicted = git.operation_continue(vcs_root)
        if not ok then
          nvim.notify_error(tostring(msg))
          return
        end
        if conflicted then
          nvim.notify_warn(tostring(msg))
        else
          nvim.notify_info(tostring(msg))
        end
      end
      if type(session.refresh_git_queue) == "function" then
        session:refresh_git_queue()
      end
    end
  end
  local function quick_stash()
    if not vcs_root then
      return
    end
    vim.ui.input({ prompt = "Stash message (optional, includes untracked): " }, function(input)
      if input == nil then
        return
      end
      local ok, msg = git.stash_push(vcs_root, { message = input, include_untracked = true })
      if not ok then
        nvim.notify_error(tostring(msg))
        return
      end
      nvim.notify_info(tostring(msg))
      if type(session.refresh_git_queue) == "function" then
        session:refresh_git_queue()
      end
    end)
  end

  local hunk_keys = config_mod.section((session or {}).config, "navigation", "hunk_keys")
  local function navigate_change(direction)
    return function()
      M.navigate_change(session, direction)
    end
  end
  local function navigate_file(direction)
    return function()
      M.navigate_file(session, direction)
    end
  end
  local focus_diff = function()
    M.focus_diff(session)
  end
  local can_scroll = panel_api.has(session, "scroll_diff")
  local can_fold = panel_api.has(session, "toggle_fold_unchanged")
  local fold_toggle_key = require("diffbandit.diff.fold").config(session.config).toggle_key
  local function scroll_diff(direction)
    return function()
      panel_api.scroll_diff(session, direction, vim.v.count1)
    end
  end
  local nav_focus_diff = function()
    if not M.toggle_dir(session) then
      M.open_selected(session)
    end
  end
  local commit = function()
    M.commit(session)
  end
  local toggle_amend = function()
    M.toggle_amend(session)
  end
  local close = function()
    if require("diffbandit.launcher").should_quit_on_close(session.tabpage) then
      pcall(vim.cmd, "confirm qall")
      return
    end
    -- q closes the whole view (diff, merge, or standalone panel), the same
    -- as q in the diff panes and :DiffBanditClose; the toggle_panel key
    -- hides only the panel.
    if panel_api.has(session, "close") then
      panel_api.close(session)
    else
      M.close(session)
    end
  end

  -- lhs = nil/false skips the map (unset config key or failed condition);
  -- when = false skips it explicitly.
  local navigation_keys = config_mod.section((session or {}).config, "navigation")
  local help_key = navigation_keys.help_key
  local show_help = function()
    M.show_key_help(session)
  end
  -- The default amend key belongs to the commit window. In the file list it
  -- would take over a key the user just freed by remapping toggle_stage, so
  -- the list only gets amend when it has a key of its own.
  -- Compared as key codes, since <space>, <Space> and " " are the same key.
  local function key_code(lhs)
    return lhs and vim.api.nvim_replace_termcodes(lhs, true, true, true)
  end
  local amend_code = key_code(keys.toggle_amend)
  local amend_in_list = amend_code ~= key_code(keys.toggle_stage)
    and amend_code ~= key_code(config_mod.defaults().git.panel.keys.toggle_amend)
  local vcs_caps = has_vcs_root and git.capabilities(session.file_queue or vcs_root) or nil

  -- section/desc label each mapping for the help window (util/keyhelp).
  local specs = {
    { buf = "nav", lhs = help_key, fn = show_help, section = "General", desc = "Show this key help" },
    { buf = "nav", lhs = keys.close, fn = close, section = "General", desc = "Close this view" },
    { buf = "nav", lhs = "j", fn = function() M.move(session, 1) end, section = "Files", desc = "Next file (previews it)" },
    { buf = "nav", lhs = "k", fn = function() M.move(session, -1) end, section = "Files", desc = "Previous file (previews it)" },
    { buf = "nav", lhs = keys.focus_diff, fn = nav_focus_diff, section = "Files",
      desc = "Focus the diff of the selected file (toggle a folder in tree view)" },
    { buf = "nav", lhs = navigation_keys.open_file_key, fn = function() M.open_file(session) end,
      section = "Files", desc = "Open the selected file in a new tab at the active hunk" },
    { buf = "nav", lhs = keys.toggle_view, fn = function() M.toggle_view(session) end,
      section = "Files", desc = "Switch the file list between flat and tree views" },
    { buf = "nav", lhs = keys.toggle_dir, fn = function() M.toggle_dir(session, { parent = true }) end,
      section = "Files", desc = "Collapse or expand the folder under the cursor (or holding the file)" },
    { buf = "nav", lhs = file_keys.next, fn = navigate_file("next"), when = has_queue, section = "Files", desc = "Open the next file" },
    { buf = "nav", lhs = file_keys.prev, fn = navigate_file("prev"), when = has_queue, section = "Files", desc = "Open the previous file" },
    { buf = "nav", lhs = log_keys.next, fn = step_log(1), when = has_log, section = "Commits", desc = "Next commit in the log (older)" },
    { buf = "nav", lhs = log_keys.prev, fn = step_log(-1), when = has_log, section = "Commits", desc = "Previous commit in the log (newer)" },
    { buf = "nav", lhs = log_keys.toggle_dock, fn = function() session:toggle_log_dock() end,
      when = has_log and session.file_queue.log_walk.browser ~= nil, section = "Commits", desc = "Show or hide the Git log" },
    { buf = "nav", lhs = log_keys.focus_dock, fn = function() session:focus_log_dock() end,
      when = has_log and session.file_queue.log_walk.browser ~= nil, section = "Commits", desc = "Focus the Git log (opening it if hidden)" },
    { buf = "nav", lhs = hunk_keys.next, fn = navigate_change("next"), section = "Hunks", desc = "Next hunk in the selected file" },
    { buf = "nav", lhs = hunk_keys.prev, fn = navigate_change("prev"), section = "Hunks", desc = "Previous hunk in the selected file" },
    { buf = "nav", lhs = keys.scroll_diff_down, fn = scroll_diff("down"), when = can_scroll,
      section = "Scroll", desc = "Scroll the diff down half a page" },
    { buf = "nav", lhs = keys.scroll_diff_up, fn = scroll_diff("up"), when = can_scroll,
      section = "Scroll", desc = "Scroll the diff up half a page" },
    { buf = "nav", lhs = fold_toggle_key, fn = function() panel_api.toggle_fold_unchanged(session) end,
      when = can_fold and fold_toggle_key ~= nil, section = "View", desc = "Toggle folding unchanged lines" },
    { buf = "nav", lhs = keys.toggle_stage, fn = function() M.toggle_stage(session) end, when = show_staging,
      section = "Staging and actions", desc = "Stage or unstage the selected file" },
    { buf = "nav", lhs = keys.file_actions, fn = function() M.open_file_actions(session) end, when = not review,
      section = "Staging and actions", desc = "File actions (discard, delete, ignore, ...)" },
    { buf = "nav", lhs = keys.focus_commit, fn = function() M.focus_commit(session) end, when = review or show_staging,
      section = "Commit", desc = review and "Focus the review details" or "Write the commit message" },
    { buf = "nav", lhs = keys.commit, fn = commit, when = not review and show_staging,
      section = "Commit", desc = "Commit staged changes" },
    { buf = "nav", lhs = keys.toggle_amend, fn = toggle_amend, when = amend_in_list and not review and show_staging,
      section = "Commit", desc = "Toggle amend mode" },
    { buf = "nav", lhs = keys.refresh, fn = function() session:refresh_git_queue() end, section = "Panel", desc = "Refresh the file list" },
    { buf = "nav", lhs = keys.open_log, fn = open_workspace("git_log", { all = true, tab = true }),
      when = has_vcs_root and not (has_log and session.file_queue.log_walk.browser ~= nil),
      section = "Workspaces", desc = "Open Commit Log workspace" },
    { buf = "nav", lhs = keys.open_branches, fn = open_workspace("git_branches"),
      when = has_vcs_root, section = "Workspaces", desc = "Open Branches workspace" },
    { buf = "nav", lhs = keys.open_stashes, fn = open_workspace("git_stashes"),
      when = has_vcs_root and vcs_caps and (vcs_caps.stashes or vcs_caps.ops), section = "Workspaces", desc = "Open Stashes workspace" },
    { buf = "nav", lhs = "O", fn = open_workspace("git_reflog"),
      when = has_vcs_root and vcs_caps and (vcs_caps.reflog or vcs_caps.ops), section = "Workspaces", desc = "Open Reflog / Operation Log Time Machine" },
    { buf = "nav", lhs = keys.stash_push, fn = quick_stash,
      when = has_vcs_root and vcs_caps and vcs_caps.stashes and not review, section = "Staging and actions", desc = "Stash working-tree changes (with untracked)" },
    { buf = "nav", lhs = "gc", fn = run_operation_action("continue"),
      when = has_vcs_root and not review, section = "Operation", desc = "Continue in-progress rebase / cherry-pick / revert / merge" },
    { buf = "nav", lhs = "gs", fn = run_operation_action("skip"),
      when = has_vcs_root and not review, section = "Operation", desc = "Skip current commit in rebase / cherry-pick / revert" },
    { buf = "nav", lhs = "ga", fn = run_operation_action("abort"),
      when = has_vcs_root and not review, section = "Operation", desc = "Abort in-progress rebase / cherry-pick / revert / merge" },

    { buf = "commit", lhs = help_key, fn = show_help, section = "General", desc = "Show this key help" },
    { buf = "commit", lhs = keys.close, fn = close, when = review, section = "General", desc = "Close this view" },
    { buf = "commit", lhs = keys.focus_diff, fn = focus_diff, when = review, section = "Files", desc = "Focus the diff" },
    { buf = "commit", lhs = file_keys.next, fn = navigate_file("next"), when = review and has_queue, section = "Files", desc = "Open the next file" },
    { buf = "commit", lhs = file_keys.prev, fn = navigate_file("prev"), when = review and has_queue, section = "Files", desc = "Open the previous file" },
    { buf = "commit", lhs = log_keys.next, fn = step_log(1), when = has_log, section = "Commits", desc = "Next commit in the log (older)" },
    { buf = "commit", lhs = log_keys.prev, fn = step_log(-1), when = has_log, section = "Commits", desc = "Previous commit in the log (newer)" },
    { buf = "commit", lhs = hunk_keys.next, fn = navigate_change("next"), when = review, section = "Hunks", desc = "Next hunk" },
    { buf = "commit", lhs = hunk_keys.prev, fn = navigate_change("prev"), when = review, section = "Hunks", desc = "Previous hunk" },
    -- Only in a review, where the commit window is read-only: J would
    -- otherwise join lines of the message being written.
    { buf = "commit", lhs = keys.scroll_diff_down, fn = scroll_diff("down"), when = review and can_scroll,
      section = "Scroll", desc = "Scroll the diff down half a page" },
    { buf = "commit", lhs = keys.scroll_diff_up, fn = scroll_diff("up"), when = review and can_scroll,
      section = "Scroll", desc = "Scroll the diff up half a page" },
    { buf = "commit", lhs = fold_toggle_key, fn = function() panel_api.toggle_fold_unchanged(session) end,
      when = review and can_fold and fold_toggle_key ~= nil, section = "View", desc = "Toggle folding unchanged lines" },

    { buf = "commit", lhs = keys.commit, fn = commit, when = not review, section = "Commit", desc = "Commit staged changes" },
    { buf = "commit", lhs = keys.toggle_amend, fn = toggle_amend, when = not review, section = "Commit", desc = "Toggle amend mode" },
  }

  local buffers = { nav = panel.nav_buf }
  if panel.commit_buf and vim.api.nvim_buf_is_valid(panel.commit_buf) then
    buffers.commit = panel.commit_buf
    if not review then
      setup_commit_write_command(session)
    end
  end

  for _, spec in ipairs(specs) do
    local buf = buffers[spec.buf]
    if buf and spec.lhs and spec.lhs ~= "" and spec.when ~= false then
      vim.keymap.set("n", spec.lhs, spec.fn,
        keyhelp.opts(buf, spec.section, spec.desc, { buffer = buf, nowait = true, noremap = true, silent = true }))
    end
  end
  if session.pr_review and type(session.pr_review.bind_panel_keys) == "function" then
    session.pr_review:bind_panel_keys(session)
  elseif session.local_review and type(session.local_review.bind_panel_keys) == "function" then
    session.local_review:bind_panel_keys(session)
  end
end

-- Re-render rows when the nav window's width changes so truncation tracks it.
local function watch_resize(session)
  local panel = session.panel
  if panel.resize_autocmd then
    pcall(vim.api.nvim_del_autocmd, panel.resize_autocmd)
  end
  panel.resize_autocmd = vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
    callback = function()
      if session.disposed or session.panel ~= panel
          or not (panel.nav_buf and vim.api.nvim_buf_is_valid(panel.nav_buf)) then
        panel.resize_autocmd = nil
        return true
      end
      local win = panel.nav_win
      if not win or not vim.api.nvim_win_is_valid(win) then
        return
      end
      local width = vim.api.nvim_win_get_width(win)
      if width == panel.rendered_width then
        return
      end
      local row, cursor_row = selected_row(session)
      local entry_index = row and row.type == "file" and row.index or nil
      M.render_nav(session, entry_index, { target_row = not entry_index and cursor_row or nil })
    end,
  })
end

function M.attach(session, opts)
  opts = opts or {}
  if not session.panel then
    return
  end
  watch_resize(session)
  session.panel.visible = true
  session.panel.stage_states = {}
  session.panel.rows = {}
  session.panel.message_lines = session.panel.message_lines or { "" }
  M.refresh_stage_states(session)
  M.render(session, opts.initial_selection, { no_initial_selection = opts.no_initial_selection ~= false })
  M.setup_keymaps(session)
  -- Entering the panel puts the cursor on the open file. The panel buffers
  -- can outlive a host, so the latest host to attach owns the autocmd.
  local buf = session.panel.nav_buf
  if buf and vim.api.nvim_buf_is_valid(buf) then
    local group = vim.api.nvim_create_augroup("DiffBanditPanelCurrent" .. buf, { clear = true })
    vim.api.nvim_create_autocmd("WinEnter", {
      group = group,
      buffer = buf,
      callback = function()
        if not session.disposed and session.panel and session.panel.nav_buf == buf then
          M.sync_current(session, { cursor = true })
        end
      end,
    })
  end
end

M._private = {
  build_rows = M.build_rows,
  watch_resize = watch_resize,
}

return M
