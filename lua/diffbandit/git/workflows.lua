local git = require("diffbandit.vcs")
local nvim = require("diffbandit.util.nvim")
local log_view = require("diffbandit.util.log_view")
local branches_view = require("diffbandit.util.branches_view")
local stashes_view = require("diffbandit.util.stashes_view")
local ops_view = require("diffbandit.util.ops_view")
local reflog_view = require("diffbandit.util.reflog_view")
local rebase_view = require("diffbandit.util.rebase_view")

local M = {}

function M.open_log(config, opts, callbacks)
  return log_view.open(config, opts, callbacks)
end

function M.open_branches(config, opts, callbacks)
  return branches_view.open(config, opts, callbacks)
end

function M.open_stashes(config, opts, callbacks)
  return stashes_view.open(config, opts, callbacks)
end

function M.open_ops(config, opts, callbacks)
  return ops_view.open(config, opts, callbacks)
end

function M.open_reflog(config, opts, callbacks)
  return reflog_view.open(config, opts, callbacks)
end

function M.open_rebase(config, opts, callbacks)
  return rebase_view.open(config, opts, callbacks)
end

function M.select_branch(root, prompt, callback, opts)
  opts = opts or {}
  local branches, err = git.list_branches(root)
  if not branches then
    nvim.notify_error(tostring(err))
    return
  end
  if opts.local_only then
    local local_branches = {}
    for _, branch in ipairs(branches) do
      if not branch.remote then
        local_branches[#local_branches + 1] = branch
      end
    end
    branches = local_branches
  end
  vim.ui.select(branches, {
    prompt = prompt or "DiffBandit branch",
    format_item = function(branch)
      return (branch.current and "* " or "  ") .. branch.name
    end,
  }, function(branch)
    if branch then
      callback(branch.name, branch)
    end
  end)
end

function M.open_menu(root, callbacks)
  callbacks = callbacks or {}
  local caps = git.capabilities(root)
  local actions = {
    { label = "Local Changes / Commit Panel", id = "changes" },
    { label = "Branches & Divergence", id = "branches" },
  }
  if caps.stashes then
    actions[#actions + 1] = { label = "Stashes", id = "stashes" }
  end
  if caps.kind == "git" then
    actions[#actions + 1] = { label = "Pull Requests (gh)", id = "prs" }
  end
  if caps.reflog or caps.ops then
    actions[#actions + 1] = {
      label = caps.ops and "Operation Log / Time Machine" or "Reflog / Time Machine",
      id = "reflog",
    }
  end
  if caps.interactive_rebase then
    actions[#actions + 1] = { label = "Interactive Rebase Planner", id = "rebase" }
  end
  actions[#actions + 1] = { label = "Show Log", id = "log" }
  actions[#actions + 1] = { label = "Show Current File History", id = "file_log" }
  actions[#actions + 1] = { label = "Compare Branches", id = "compare" }
  actions[#actions + 1] = { label = "Checkout Branch", id = "checkout" }
  vim.ui.select(actions, {
    prompt = "DiffBandit " .. (caps.label or "Git"),
    format_item = function(action)
      return action.label
    end,
  }, function(action)
    if not action then
      return
    end
    if action.id == "changes" and callbacks.changes then
      callbacks.changes({ root = root })
    elseif action.id == "branches" and callbacks.branches then
      callbacks.branches({ root = root })
    elseif action.id == "stashes" and callbacks.stashes then
      callbacks.stashes({ root = root })
    elseif action.id == "prs" and callbacks.prs then
      callbacks.prs({ root = root })
    elseif action.id == "reflog" and callbacks.reflog then
      callbacks.reflog({ root = root })
    elseif action.id == "rebase" and callbacks.rebase then
      callbacks.rebase({ root = root })
    elseif action.id == "compare" and callbacks.compare then
      callbacks.compare({ root = root })
    elseif action.id == "log" and callbacks.log then
      callbacks.log({ root = root, all = true })
    elseif action.id == "file_log" and callbacks.file_log then
      callbacks.file_log({ root = root, scope = "current" })
    elseif action.id == "checkout" and callbacks.checkout then
      callbacks.checkout({ root = root })
    end
  end)
end

return M
