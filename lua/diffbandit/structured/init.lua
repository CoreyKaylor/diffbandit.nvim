-- Structured Data & Lockfile Diff subsystem.
--
-- Lockfiles default to Smart Dependency Delta View (`x` toggles to raw);
-- JSON/JSONC/TOML/YAML/CSV/TSV default to raw editable diff (`x` toggles to
-- Smart Structured View). Automatically delegates to Rust ABI v4
-- (`db_project_structured`) when available, falling back to pure LuaJIT.

local native = require("diffbandit.native")
local lockfile = require("diffbandit.structured.lockfile")
local data = require("diffbandit.structured.data")

local M = {}

local LOCKFILE_NAMES = {
  ["Cargo.lock"] = "cargo_lock",
  ["uv.lock"] = "uv_lock",
  ["poetry.lock"] = "poetry_lock",
  ["package-lock.json"] = "package_lock",
  ["npm-shrinkwrap.json"] = "package_lock",
  ["pnpm-lock.yaml"] = "pnpm_lock",
  ["yarn.lock"] = "yarn_lock",
  ["go.sum"] = "go_sum",
}

local DATA_EXTS = {
  json = "json",
  jsonc = "jsonc",
  toml = "toml",
  yaml = "yaml",
  yml = "yaml",
  csv = "csv",
  tsv = "tsv",
}

local FORMAT_LABELS = {
  cargo_lock = "Cargo.lock",
  uv_lock = "uv.lock",
  poetry_lock = "poetry.lock",
  package_lock = "package-lock.json",
  pnpm_lock = "pnpm-lock.yaml",
  yarn_lock = "yarn.lock",
  go_sum = "go.sum",
  json = "json",
  jsonc = "jsonc",
  toml = "toml",
  yaml = "yaml",
  csv = "csv",
  tsv = "tsv",
}

function M.detect_format(path)
  if type(path) ~= "string" or path == "" then
    return nil
  end
  local base = path:match("([^/\\]+)$") or path
  if LOCKFILE_NAMES[base] then
    return LOCKFILE_NAMES[base]
  end
  local ext = base:match("%.([^%.]+)$")
  if ext then
    return DATA_EXTS[ext:lower()]
  end
  return nil
end

function M.format_label(fmt)
  return FORMAT_LABELS[fmt] or fmt
end

function M.is_lockfile(fmt)
  return fmt == "cargo_lock" or fmt == "uv_lock" or fmt == "poetry_lock"
    or fmt == "package_lock" or fmt == "pnpm_lock" or fmt == "yarn_lock"
    or fmt == "go_sum"
end

function M.config(cfg)
  local sc = (cfg and cfg.diff and cfg.diff.structured) or {}
  return {
    lockfiles = sc.lockfiles or "auto", -- "auto" | "manual" | "off"
    data = sc.data or "manual",         -- "manual" | "auto" | "off"
    max_bytes = tonumber(sc.max_bytes) or (10 * 1024 * 1024),
    toggle_key = sc.toggle_key ~= nil and sc.toggle_key or "x",
  }
end

function M.default_smart_for(path, cfg)
  local fmt = M.detect_format(path)
  if not fmt then
    return false, nil
  end
  local sc = M.config(cfg)
  if M.is_lockfile(fmt) then
    return sc.lockfiles == "auto", fmt
  end
  return sc.data == "auto", fmt
end

function M.project(path, left_text, right_text, cfg)
  local fmt = M.detect_format(path)
  if not fmt then
    return nil
  end
  local sc = M.config(cfg)
  left_text = left_text or ""
  right_text = right_text or ""
  if #left_text > sc.max_bytes or #right_text > sc.max_bytes then
    return nil
  end

  local api = native.get()
  if api and api.project_structured then
    local res = api.project_structured(path, left_text, right_text)
    if res then
      res.format = fmt
      return res
    end
  end

  local label = FORMAT_LABELS[fmt] or fmt
  local lo, ro, summary, reordered = nil, nil, nil, 0
  if fmt == "cargo_lock" or fmt == "uv_lock" or fmt == "poetry_lock" then
    local l = lockfile.parse_toml_lockfile(left_text)
    local r = lockfile.parse_toml_lockfile(right_text)
    if not next(l) and not next(r) then return nil end
    lo, ro, summary = lockfile.format_diff(label, l, r)
  elseif fmt == "package_lock" then
    local l = lockfile.parse_package_lock_json(left_text)
    local r = lockfile.parse_package_lock_json(right_text)
    if not l or not r then return nil end
    lo, ro, summary = lockfile.format_diff(label, l, r)
  elseif fmt == "pnpm_lock" then
    local l = lockfile.parse_pnpm_lock_yaml(left_text)
    local r = lockfile.parse_pnpm_lock_yaml(right_text)
    if not next(l) and not next(r) then return nil end
    lo, ro, summary = lockfile.format_diff(label, l, r)
  elseif fmt == "yarn_lock" then
    local l = lockfile.parse_yarn_lock(left_text)
    local r = lockfile.parse_yarn_lock(right_text)
    if not next(l) and not next(r) then return nil end
    lo, ro, summary = lockfile.format_diff(label, l, r)
  elseif fmt == "go_sum" then
    local l = lockfile.parse_go_sum(left_text)
    local r = lockfile.parse_go_sum(right_text)
    if not next(l) and not next(r) then return nil end
    lo, ro, summary = lockfile.format_diff(label, l, r)
  elseif fmt == "json" then
    lo, ro, summary, reordered = data.project_json(left_text, right_text, false)
  elseif fmt == "jsonc" then
    lo, ro, summary, reordered = data.project_json(left_text, right_text, true)
  elseif fmt == "toml" then
    lo, ro, summary, reordered = data.project_toml(left_text, right_text)
  elseif fmt == "yaml" then
    lo, ro, summary, reordered = data.project_yaml(left_text, right_text)
  elseif fmt == "csv" then
    lo, ro, summary, reordered = data.project_csv(left_text, right_text, false)
  elseif fmt == "tsv" then
    lo, ro, summary, reordered = data.project_csv(left_text, right_text, true)
  end

  if not lo or not ro then
    return nil
  end
  return {
    format = fmt,
    left_text = lo,
    right_text = ro,
    summary = summary,
    reordered_hidden = reordered or 0,
    default_smart = M.is_lockfile(fmt),
  }
end

return M
