local config_mod = require("diffbandit.config")
local M = {}

local plain_icons = {
  app = "DiffBandit",
  git = "Git",
  file = "file",
  hunk = "hunk",
  staged = "staged",
}

local nerd_icons = {
  app = "󰕚 DiffBandit",
  git = "󰊢",
  file = "󰈙",
  hunk = "󰡏",
  staged = "󰄬",
}

local function status_config(config)
  return config_mod.section(config, "ui", "status")
end

local ui = require("diffbandit.util.ui")

local function icons_for(config)
  local status = status_config(config)
  local use_nerd = ui.use_nerd_icons(status.icons or "auto")
  local base = vim.deepcopy(use_nerd and nerd_icons or plain_icons)
  return vim.tbl_extend("force", base, status.icon_overrides or {})
end

local function source_path(source)
  if not source then
    return ""
  end
  return source.git_relpath or source.display_path or source.label or source.path or ""
end

local function source_ref(source)
  if not source then
    return "source"
  end
  if source.ref_label then
    return source.ref_label
  end
  if source.git_state == "untracked" then
    return "not tracked"
  end
  if source.git_state == "deleted" then
    return "deleted"
  end
  if source.git_target == "absent" then
    return "absent"
  end
  if source.git_ref and source.git_ref ~= "" then
    return source.git_ref
  end
  if source.git_target == "head" then
    return "HEAD"
  end
  if source.git_target == "index" then
    return "index"
  end
  if source.git_target == "worktree" then
    if source.label and source.label:find("%(buffer%)") then
      return "buffer"
    end
    return "working tree"
  end
  if source.git_target == "rev" then
    return "revision"
  end
  if source.path then
    return "file"
  end
  return "buffer"
end

local function entry_status(session)
  local queue = session and session.file_queue
  if not queue or queue.kind ~= "git" then
    return nil
  end
  local entry = queue.entries and queue.entries[session.file_queue_index or queue.index or 1]
  if not entry then
    return nil
  end
  return entry.raw_status or entry.status
end

local function entry_detail(session)
  local queue = session and session.file_queue
  if not queue or queue.kind ~= "git" then
    return nil
  end
  local entry = queue.entries and queue.entries[session.file_queue_index or queue.index or 1]
  if not entry or not entry.old_path or not entry.path then
    return nil
  end
  return entry.old_path .. " -> " .. entry.path
end

local function count_staged_chunks(session)
  local count = 0
  for _, staged in pairs(session.staged_chunk_states or {}) do
    if staged then
      count = count + 1
    end
  end
  return count
end

local function hunk_position(session)
  if session and session.image_diff and session.image_diff.active then
    return session.image_diff:region_status()
  end
  local total = #(session.view and session.view.chunks or {})
  if total == 0 then
    return "0/0"
  end
  local current = tonumber(session.current_chunk) or 0
  if current < 1 or current > total then
    return "-/" .. tostring(total)
  end
  return tostring(current) .. "/" .. tostring(total)
end

local function file_position(session)
  local queue = session and session.file_queue
  if not queue then
    return nil
  end
  local total = #(queue.entries or {})
  if total == 0 then
    return "0/0"
  end
  return tostring(session.file_queue_index or queue.index or 1) .. "/" .. tostring(total)
end

local function compact_mode(mode)
  if mode == "unstaged" then
    return "unstg"
  elseif mode == "staged" then
    return "stg"
  end
  return mode
end

function M.enabled(config)
  return status_config(config).enabled ~= false
end

local LINE_ENDING_LABELS = { lf = "LF", crlf = "CRLF", mixed = "mixed line endings" }

-- Line endings and a byte order mark are not diffed (lines are compared
-- without them), so a change of either is named in both headers instead.
local function format_tags(left, right, session)
  local left_parts, right_parts = {}, {}
  local image_format = require("diffbandit.image.format")
  if left and left.image_meta then
    local dims = image_format.format_dims(left.image_meta)
    local sz = left.image_meta.bytes_size and image_format.format_size(left.image_meta.bytes_size) or nil
    left_parts[#left_parts + 1] = sz and (dims .. " · " .. sz) or dims
  end
  if right and right.image_meta then
    local dims = image_format.format_dims(right.image_meta)
    local sz = right.image_meta.bytes_size and image_format.format_size(right.image_meta.bytes_size) or nil
    right_parts[#right_parts + 1] = sz and (dims .. " · " .. sz) or dims
  end
  if session and session.structured_active then
    right_parts[#right_parts + 1] = "smart: " .. (session.structured_summary or "structured") .. " · x:raw"
  elseif session and session.structured_available then
    right_parts[#right_parts + 1] = "x:smart"
  end
  local l, r = left.line_ending, right.line_ending
  if l and r and l ~= r then
    left_parts[#left_parts + 1] = LINE_ENDING_LABELS[l]
    right_parts[#right_parts + 1] = LINE_ENDING_LABELS[r]
  end
  if (left.bom == true) ~= (right.bom == true) then
    left_parts[#left_parts + 1] = left.bom and "BOM" or "no BOM"
    right_parts[#right_parts + 1] = right.bom and "BOM" or "no BOM"
  end
  return #left_parts > 0 and ("[" .. table.concat(left_parts, ", ") .. "]") or nil,
    #right_parts > 0 and ("[" .. table.concat(right_parts, ", ") .. "]") or nil
end

function M.build(session)
  local icons = icons_for(session and session.config or {})
  local left = session and session.left or {}
  local right = session and session.right or {}
  local is_git = session and session.file_queue and session.file_queue.kind == "git"
  local left_tag, right_tag = format_tags(left, right, session)

  local left_text = table.concat({
    source_ref(left),
    source_path(left),
    left_tag,
  }, "  ")
  local right_text = table.concat({
    source_ref(right),
    source_path(right),
    right_tag,
  }, "  ")

  local center_parts = { icons.app }
  local center_compact
  local fold_tag = (session and session.fold_unchanged) and "folded" or nil
  if is_git then
    local mode = ((session.file_queue or {}).opts or {}).mode or "git"
    local file_pos = file_position(session) or "0/0"
    local hunk_pos = hunk_position(session)
    local status = entry_status(session)
    local detail = entry_detail(session)
    local staged
    if config_mod.staging_enabled(session.config) then
      staged = tostring(count_staged_chunks(session)) .. "/" .. tostring(#(session.view and session.view.chunks or {}))
    end
    local vcs_name = (session.file_queue or {}).vcs
    center_parts[#center_parts + 1] = icons.git .. ":" .. (vcs_name and vcs_name ~= "git" and (vcs_name .. " ") or "") .. mode
    center_parts[#center_parts + 1] = icons.file .. " " .. file_pos
    center_parts[#center_parts + 1] = icons.hunk .. " " .. hunk_pos
    if status and status ~= "" then
      center_parts[#center_parts + 1] = status
    end
    if detail and detail ~= "" then
      center_parts[#center_parts + 1] = detail
    end
    if staged then
      center_parts[#center_parts + 1] = icons.staged .. " " .. staged
    end
    if fold_tag then
      center_parts[#center_parts + 1] = fold_tag
    end

    local compact_parts = {
      compact_mode(mode),
      file_pos,
      "h" .. hunk_pos,
    }
    if status and status ~= "" then
      compact_parts[#compact_parts + 1] = status
    end
    if staged and staged ~= "" then
      compact_parts[#compact_parts + 1] = staged
    end
    if fold_tag and fold_tag ~= "" then
      compact_parts[#compact_parts + 1] = fold_tag
    end
    center_compact = table.concat(compact_parts, " ")
  elseif session and session.file_queue and session.file_queue.kind == "custom" then
    local review = ((session.file_queue.opts or {}).review or {})
    local file_pos = file_position(session) or "0/0"
    local hunk_pos = hunk_position(session)
    local status = entry_status(session)
    if review.title and review.title ~= "" then
      center_parts[#center_parts + 1] = review.title
    end
    center_parts[#center_parts + 1] = icons.file .. " " .. file_pos
    center_parts[#center_parts + 1] = icons.hunk .. " " .. hunk_pos
    if status and status ~= "" then
      center_parts[#center_parts + 1] = status
    end
    if fold_tag then
      center_parts[#center_parts + 1] = fold_tag
    end
    local compact_parts = {
      file_pos,
      "h" .. hunk_pos,
    }
    if status and status ~= "" then
      compact_parts[#compact_parts + 1] = status
    end
    if fold_tag and fold_tag ~= "" then
      compact_parts[#compact_parts + 1] = fold_tag
    end
    center_compact = table.concat(compact_parts, " ")
  else
    local hunk_pos = hunk_position(session)
    center_parts[#center_parts + 1] = icons.hunk .. " " .. hunk_pos
    if fold_tag then
      center_parts[#center_parts + 1] = fold_tag
    end
    center_compact = fold_tag and ("h" .. hunk_pos .. " " .. fold_tag) or ("h" .. hunk_pos)
  end

  return {
    left = left_text,
    center = table.concat(center_parts, "  "),
    center_compact = center_compact,
    right = right_text,
  }
end

M._private = {
  icons_for = icons_for,
}

return M
