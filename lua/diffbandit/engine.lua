-- Public, editor-agnostic IntelliJ diff & 3-way simple merge engine API.
--
-- Automatically accelerates via `libdiffbandit_ffi` (Rust) when installed and
-- transparently falls back to the built-in pure-Lua port otherwise.
--
-- Intended for reuse by other Neovim plugins (e.g. vcsigns.nvim, sign/gutter
-- providers, PR reviewers, AI diff tools) with zero Git/jj/UI coupling.

local native = require("diffbandit.native")
local diff_mod = require("diffbandit.diff")
local smart_align = require("diffbandit.diff.smart_align")
local simple_resolve = require("diffbandit.merge.simple_resolve")

local M = {}

--- Active engine implementation: `"rust"` (LuaJIT FFI) or `"lua"` (pure fallback).
function M.backend()
  return native.backend()
end

--- Detailed native acceleration capability summary (all gracefully fall back to Lua).
function M.capabilities()
  local has_native = native.available()
  return {
    backend = has_native and "rust" or "lua",
    diff = has_native,
    merge_resolve = has_native,
    kitty_ribbons = has_native,
    kitty_minimap = has_native,
    commit_graph = has_native,
    zlib = has_native,
    display_p3 = has_native,
  }
end

--- Fast line-only IntelliJ diff (no word-diff or intra-line emphasis spans).
--- Ideal for real-time gutter/sign plugins running on every buffer edit.
---
--- `left_lines`, `right_lines`: 1-based arrays of line strings.
--- `opts`: `{ ignore_whitespace = bool? }`.
--- Returns an array of 0-based half-open `{ start1, end1, start2, end2 }` ranges.
function M.compare_lines(left_lines, right_lines, opts)
  left_lines = left_lines or {}
  right_lines = right_lines or {}
  opts = opts or {}
  local api = native.get()
  if api then
    local ranges = api.compare_lines(left_lines, right_lines, opts)
    if ranges then
      return ranges
    end
  end
  return smart_align.compare_lines(left_lines, right_lines, opts)
end

--- Full IntelliJ line + word sub-block diff over raw stored texts.
--- Returns `hunks, err` (1-based hunk coordinates, `sub_hunks`, `inner_spans`, `eol_change`).
function M.compute_hunks(left_text, right_text, opts)
  return diff_mod.compute_hunks(left_text, right_text, opts)
end

--- Full IntelliJ line + word sub-block diff over pre-split line arrays.
--- `eol`: optional `{ left = bool, right = bool }` (default: both true).
function M.compute_hunks_from_lines(left_lines, right_lines, opts, eol)
  return diff_mod.compute_hunks_from_lines(left_lines, right_lines, opts, eol)
end

--- Intra-line word/punctuation emphasis spans for a pair of single lines.
function M.changed_spans(left_line, right_line)
  return diff_mod.changed_spans(left_line, right_line)
end

--- IntelliJ `MergeResolveUtil.tryResolve`: attempt word-level 3-way simple
--- conflict resolution on `(left, base, right)` texts.
--- Returns the resolved string, or `nil` when a real conflict remains.
function M.resolve_simple(left, base, right, opts)
  return simple_resolve.resolve_text(left, base, right, opts)
end

--- Line-array variant of `resolve_simple(base_lines, local_lines, remote_lines, opts)`.
function M.resolve_simple_lines(base_lines, local_lines, remote_lines, opts)
  return simple_resolve.resolve_lines(base_lines, local_lines, remote_lines, opts)
end

return M
