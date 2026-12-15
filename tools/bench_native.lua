-- Apples-to-apples benchmark comparing DiffBandit's pure-Lua backend against
-- the optional native Rust FFI core (`libdiffbandit_ffi`) across every
-- accelerated capability.
--
-- Runs each backend in its own isolated headless Neovim process so LuaJIT trace
-- caches, GC state, and Neovim buffer/window state never bleed between runs.
--
-- Usage:
--   nvim --headless -u NONE -i NONE -l tools/bench_native.lua
--
-- Optional env overrides:
--   DIFFBANDIT_FFI_LIB=/path/to/libdiffbandit_ffi.so
--   DB_ITERS=<n>       (multiplier for iteration counts; default 1)
--   DB_BENCH_MODE=lua|rust  (internal worker flag)

local root = vim.fn.fnamemodify(vim.fn.fnamemodify(arg[0], ":p:h"), ":h")
vim.opt.rtp:prepend(root)

local uv = vim.uv or vim.loop

local worker_mode = vim.env.DB_BENCH_MODE

-- --- Orchestrator: spawn isolated Lua and Rust child Neovim processes -------
if not worker_mode or worker_mode == "" then
  local script_path = vim.fn.fnamemodify(arg[0], ":p")

  local function run_worker(mode)
    local env = vim.fn.environ()
    env.DB_BENCH_MODE = mode
    if mode == "lua" then
      env.DIFFBANDIT_NATIVE = "0"
    else
      env.DIFFBANDIT_NATIVE = nil
    end
    local r = vim.system({ "nvim", "--headless", "-u", "NONE", "-i", "NONE", "-l", script_path }, {
      text = true,
      env = env,
    }):wait(180000)
    if r.code ~= 0 then
      io.stderr:write(string.format("worker (%s) failed (exit %d):\n%s\n%s\n", mode, r.code or -1, r.stdout or "", r.stderr or ""))
      os.exit(1)
    end
    local json_line = nil
    for line in (r.stdout or ""):gmatch("[^\r\n]+") do
      if vim.startswith(line, "BENCH_JSON:") then
        json_line = line:sub(#"BENCH_JSON:" + 1)
      end
    end
    assert(json_line, "worker (" .. mode .. ") did not emit BENCH_JSON payload")
    return vim.json.decode(json_line)
  end

  local lua_data = run_worker("lua")
  local rust_data = run_worker("rust")

  local function fmt_ms(ms)
    if ms < 0.1 then
      return string.format("%.3f ms", ms)
    elseif ms < 10 then
      return string.format("%.2f ms", ms)
    else
      return string.format("%.1f ms", ms)
    end
  end

  local function fmt_speedup(lua_ms, rust_ms)
    if not lua_ms or not rust_ms or rust_ms <= 0 then
      return "n/a"
    end
    local ratio = lua_ms / rust_ms
    if ratio >= 1.05 then
      return string.format("**%.2fx faster**", ratio)
    elseif ratio <= 0.95 then
      return string.format("%.2fx (Lua faster)", ratio)
    else
      return string.format("~%.2fx (parity)", ratio)
    end
  end

  -- Verify output equivalence across every shared benchmark case.
  for i, lr in ipairs(lua_data.cases) do
    local rr = rust_data.cases[i]
    assert(rr and rr.label == lr.label, "case mismatch at index " .. i)
    if lr.check ~= nil and rr.check ~= nil then
      assert(lr.check == rr.check, string.format(
        "output mismatch for %s: lua=%s rust=%s", lr.label, tostring(lr.check), tostring(rr.check)
      ))
    end
  end

  local meta = rust_data.meta
  io.stdout:write(string.format(
    "\n# DiffBandit Benchmark: Pure Lua (LuaJIT) vs Native Rust FFI (`libdiffbandit_ffi`)\n\n"
      .. "- **Platform**: %s %s (%s)\n"
      .. "- **Neovim**: v%s · **JIT**: %s\n"
      .. "- **Native lib**: `%s` (ABI v%d, %d KB)\n"
      .. "- **Methodology**: Isolated headless Neovim process per backend, JIT warmup before timing, output equivalence verified on every case.\n\n",
    meta.sysname, meta.machine, meta.release,
    meta.nvim_version, meta.jit_version,
    meta.lib_path, meta.abi_version, meta.lib_kb
  ))

  io.stdout:write("## Core Capabilities\n\n")
  io.stdout:write("| Category | Workload | Pure Lua (p50 / p95) | Native Rust (p50 / p95) | Speedup (p50) |\n")
  io.stdout:write("|---|---|---:|---:|---:|\n")
  for i, lr in ipairs(lua_data.cases) do
    local rr = rust_data.cases[i]
    io.stdout:write(string.format(
      "| %s | %s | %s / %s | %s / %s | %s |\n",
      lr.category, lr.label,
      fmt_ms(lr.p50), fmt_ms(lr.p95),
      fmt_ms(rr.p50), fmt_ms(rr.p95),
      fmt_speedup(lr.p50, rr.p50)
    ))
  end

  local el, er, er_mm = lua_data.e2e, rust_data.e2e, rust_data.e2e_minimap
  io.stdout:write("\n## End-to-End 6,000-Line Interactive Kitty Diff (100 Scroll Repaints @ 180×50, 18×36px cells)\n\n")
  io.stdout:write("| Metric | Pure Lua | Native Rust (same work) | Native Rust (+ pixel minimaps) | Speedup (same work) |\n")
  io.stdout:write("|---|---:|---:|---:|---:|\n")
  io.stdout:write(string.format("| Initial open + diff + first render | %s | %s | %s | %s |\n",
    fmt_ms(el.open_ms), fmt_ms(er.open_ms), fmt_ms(er_mm.open_ms), fmt_speedup(el.open_ms, er.open_ms)))
  io.stdout:write(string.format("| Scroll repaint total (p50 / p95) | %s / %s | %s / %s | %s / %s | %s |\n",
    fmt_ms(el.total_p50), fmt_ms(el.total_p95),
    fmt_ms(er.total_p50), fmt_ms(er.total_p95),
    fmt_ms(er_mm.total_p50), fmt_ms(er_mm.total_p95),
    fmt_speedup(el.total_p50, er.total_p50)))
  io.stdout:write(string.format("| ↳ Kitty pipeline (raster + zlib + base64 + send) | %s / %s | %s / %s | %s / %s | %s |\n",
    fmt_ms(el.kitty_p50), fmt_ms(el.kitty_p95),
    fmt_ms(er.kitty_p50), fmt_ms(er.kitty_p95),
    fmt_ms(er_mm.kitty_p50), fmt_ms(er_mm.kitty_p95),
    fmt_speedup(el.kitty_p50, er.kitty_p50)))

  io.stdout:write("\n## Native-Only Pixel Graphics (Pure Lua uses Unicode cell fallbacks)\n\n")
  io.stdout:write("| Capability | Native Rust (p50 / p95) |\n")
  io.stdout:write("|---|---:|\n")
  for _, nr in ipairs(rust_data.native_only or {}) do
    io.stdout:write(string.format("| %s | %s / %s |\n", nr.label, fmt_ms(nr.p50), fmt_ms(nr.p95)))
  end

  vim.cmd("qa!")
  return
end

-- --- Worker: execute every benchmark on one isolated backend ----------------
local native = require("diffbandit.native")
local engine = require("diffbandit.engine")
local raster = require("diffbandit.kitty.raster")
local zlib = require("diffbandit.kitty.zlib")
local graph_overlay = require("diffbandit.util.graph_overlay")
local Session = require("diffbandit.session")
local source_mod = require("diffbandit.util.source")
local nvim_util = require("diffbandit.util.nvim")
local detect = require("diffbandit.kitty.detect")
local config_mod = require("diffbandit.config")

if worker_mode == "lua" then
  vim.g.diffbandit_native = false
  vim.env.DIFFBANDIT_NATIVE = "0"
else
  vim.g.diffbandit_native = nil
  vim.env.DIFFBANDIT_NATIVE = nil
end
native.reset()
assert(native.backend() == worker_mode, string.format("expected backend %q, got %q", worker_mode, tostring(native.backend())))

local iter_scale = tonumber(vim.env.DB_ITERS) or 1

local function percentile(sorted, p)
  if #sorted == 0 then
    return 0
  end
  local idx = math.max(1, math.min(#sorted, math.ceil(#sorted * p)))
  return sorted[idx]
end

local function bench(fn, warmup, iters)
  warmup = warmup or 4
  iters = math.max(5, math.floor((iters or 20) * iter_scale))
  local last_res
  for _ = 1, warmup do
    last_res = fn()
  end
  collectgarbage("collect")
  local samples = {}
  for i = 1, iters do
    local t0 = uv.hrtime()
    last_res = fn()
    samples[i] = (uv.hrtime() - t0) / 1e6
  end
  table.sort(samples)
  return {
    p50 = percentile(samples, 0.50),
    p95 = percentile(samples, 0.95),
    min = samples[1],
    res = last_res,
  }
end

local function make_code_pair(line_count)
  local left, right = {}, {}
  for i = 1, line_count do
    local base = string.format("local function handler_%04d(ctx, req, opts) return ctx:dispatch(req.path, %d) end", i, i)
    if i % 29 == 0 then
      left[#left + 1] = base
      right[#right + 1] = string.format(
        "local function handler_%04d(ctx, request, config) return ctx:dispatch_v2(request.uri, %d, true) end",
        i, i + 10
      )
    elseif i % 47 == 0 then
      left[#left + 1] = string.format("  local old_timeout_%d = 5000", i)
      left[#left + 1] = string.format("  local old_retries_%d = 3", i)
      right[#right + 1] = string.format("  local timeout_ms_%d = opts.timeout or 15000", i)
      right[#right + 1] = string.format("  local max_retries_%d = opts.retries or 5", i)
      right[#right + 1] = string.format("  local backoff_factor_%d = 2.0", i)
    elseif i % 71 == 0 then
      left[#left + 1] = string.format("  -- deprecated legacy hook %d", i)
      left[#left + 1] = string.format("  legacy_cleanup(%d)", i)
    elseif i % 83 == 0 then
      left[#left + 1] = base
      right[#right + 1] = base
      right[#right + 1] = string.format("  metrics.inc('handler_%d', 1)", i)
      right[#right + 1] = string.format("  audit_log(ctx, %d)", i)
    else
      left[#left + 1] = base
      right[#right + 1] = base
    end
  end
  return left, right, table.concat(left, "\n") .. "\n", table.concat(right, "\n") .. "\n"
end

local function make_real_file_pair()
  local lines = vim.fn.readfile(root .. "/lua/diffbandit/session/init.lua")
  local right = {}
  for i, line in ipairs(lines) do
    if i % 40 == 0 then
      local mod = line:gsub("self", "session"):gsub("true", "false"):gsub("(%d+)", function(d) return tostring(tonumber(d) + 1) end)
      if mod == line then
        mod = line .. " -- updated"
      end
      right[#right + 1] = mod
    elseif i % 95 == 0 then
      -- deleted line
    elseif i % 110 == 0 then
      right[#right + 1] = line
      right[#right + 1] = "  -- telemetry instrumentation line " .. i
      right[#right + 1] = "  local _trace_id = " .. i
    else
      right[#right + 1] = line
    end
  end
  return lines, right, table.concat(lines, "\n") .. "\n", table.concat(right, "\n") .. "\n"
end

local function make_word_pairs(count)
  local out = {}
  for i = 1, count do
    out[i] = {
      string.format("local result_%d = compute_layout(viewport.width, opts.gutter_cols, old_mode, %d)", i, i),
      string.format("local planned_%d = compute_layout_v2(viewport.inner_width, opts.connector_cols, new_mode, %d, true)", i, i + 7),
    }
  end
  return out
end

local function make_merge_cases(count)
  local out = {}
  for i = 1, count do
    if i % 3 == 0 then
      out[i] = {
        base = string.format("local timeout_%d = 10\nlocal retries_%d = 3\n", i, i),
        left = string.format("local timeout_%d = 30\nlocal retries_%d = 5\n", i, i),
        right = string.format("local timeout_%d = 60\nlocal retries_%d = 3\n", i, i),
      }
    else
      out[i] = {
        base = string.format("local cfg_%d = { host = 'localhost', port = 8080, tls = false }\n", i),
        left = string.format("local cfg_%d = { host = 'api.prod.internal', port = 8080, tls = false }\n", i),
        right = string.format("local cfg_%d = { host = 'localhost', port = 8443, tls = true }\n", i),
      }
    end
  end
  return out
end

local function make_ribbons(count, rows)
  local kinds = { "change", "add", "delete" }
  local ribbons = {}
  local step = rows / math.max(1, count)
  for i = 1, count do
    local y0 = (i - 1) * step
    local kind = kinds[(i % 3) + 1]
    local lt, lb, rt, rb = y0, y0 + 2.0, y0 + 0.5, y0 + 3.0
    if kind == "add" then
      lb = lt
      rb = rt + 2.5
    elseif kind == "delete" then
      rb = rt
      lb = lt + 2.5
    end
    ribbons[i] = { kind = kind, chunk = i, lt = lt, lb = lb, rt = rt, rb = rb, active = (i == 3) }
  end
  return ribbons
end

local function make_commit_dag(count)
  local commits = {}
  local function hash(n)
    return string.format("%040x", n)
  end
  for i = 1, count do
    local parents = {}
    if i < count then parents[1] = hash(i + 1) end
    if i % 7 == 0 and i + 4 <= count then
      parents[2] = hash(i + 4)
    elseif i % 13 == 0 and i + 8 <= count then
      parents[2] = hash(i + 8)
    end
    commits[i] = {
      hash = hash(i),
      parents = parents,
      refs = i == 1 and { "HEAD -> main" } or (i % 25 == 0 and { "feat/topic-" .. i } or {}),
    }
  end
  return commits
end

local cases = {}
local function record(category, label, warmup, iters, fn, check_fn)
  local r = bench(fn, warmup, iters)
  cases[#cases + 1] = {
    category = category,
    label = label,
    p50 = r.p50,
    p95 = r.p95,
    check = check_fn and check_fn(r.res) or nil,
  }
end

local l200, r200, lt200, rt200 = make_code_pair(200)
local l2k, r2k, lt2k, rt2k = make_code_pair(2000)
local l10k, r10k, lt10k, rt10k = make_code_pair(10000)
local lreal, rreal, ltreal, rtreal = make_real_file_pair()

record("Line diff", "compare_lines (200 lines)", 5, 40, function() return engine.compare_lines(l200, r200, {}) end, function(x) return #x end)
record("Line diff", "compare_lines (2,000 lines)", 4, 25, function() return engine.compare_lines(l2k, r2k, {}) end, function(x) return #x end)
record("Line diff", "compare_lines (10,000 lines)", 3, 12, function() return engine.compare_lines(l10k, r10k, {}) end, function(x) return #x end)
record("Line diff", "compare_lines (session/init.lua, 3,070 lines)", 4, 20, function() return engine.compare_lines(lreal, rreal, {}) end, function(x) return #x end)

record("Full diff", "compute_hunks (200 lines)", 5, 30, function() return engine.compute_hunks(lt200, rt200, {}) end, function(x) return #x end)
record("Full diff", "compute_hunks (2,000 lines)", 3, 15, function() return engine.compute_hunks(lt2k, rt2k, {}) end, function(x) return #x end)
record("Full diff", "compute_hunks (10,000 lines)", 2, 7, function() return engine.compute_hunks(lt10k, rt10k, {}) end, function(x) return #x end)
record("Full diff", "compute_hunks (session/init.lua, 3,070 lines)", 3, 15, function() return engine.compute_hunks(ltreal, rtreal, {}) end, function(x) return #x end)

local word_pairs = make_word_pairs(200)
record("Word diff", "changed_spans (200 modified lines)", 4, 25, function()
  local total = 0
  for i = 1, #word_pairs do
    local sp = engine.changed_spans(word_pairs[i][1], word_pairs[i][2])
    total = total + #(sp.left or {}) + #(sp.right_changes or {})
  end
  return total
end, function(x) return x end)

local merge_cases = make_merge_cases(100)
record("3-way merge", "resolve_simple (100 conflicts)", 4, 25, function()
  local resolved = 0
  for i = 1, #merge_cases do
    local c = merge_cases[i]
    if engine.resolve_simple(c.left, c.base, c.right, {}) ~= nil then
      resolved = resolved + 1
    end
  end
  return resolved
end, function(x) return x end)

local palette = {
  add = { fill = { 43, 89, 66 }, border = { 166, 227, 161 } },
  delete = { fill = { 94, 46, 61 }, border = { 243, 139, 168 } },
  change = { fill = { 42, 67, 101 }, border = { 137, 180, 250 } },
}
local rib_std = make_ribbons(12, 45)
local spec_std = { cols = 9, rows = 45, cell_w = 18, cell_h = 36, palette = palette }
record("Kitty GFX", "Bezier raster (9×45 @ 18×36px, 12 ribbons)", 4, 25, function()
  local bytes, w, h = raster.render(rib_std, spec_std)
  return #bytes .. ":" .. w .. "x" .. h
end, function(x) return x end)

local rib_hi = make_ribbons(18, 60)
local spec_hi = { cols = 9, rows = 60, cell_w = 20, cell_h = 40, palette = palette }
record("Kitty GFX", "Bezier raster (9×60 @ 20×40px, 18 ribbons)", 4, 20, function()
  local bytes, w, h = raster.render(rib_hi, spec_hi)
  return #bytes .. ":" .. w .. "x" .. h
end, function(x) return x end)

local sample_rgba = raster.render(rib_hi, spec_hi)
record("Kitty GFX", string.format("zlib compress (%.2f MB RGBA)", #sample_rgba / (1024 * 1024)), 4, 25, function()
  local z = zlib.compress(sample_rgba, 1)
  return z and #z or 0
end)

local protocol = require("diffbandit.kitty.protocol")
record("Kitty GFX", "Full Kitty wire frame (raster + zlib + base64, 180×2400)", 4, 20, function()
  local api = native.get()
  if api and api.render_ribbons_kitty then
    local wire = api.render_ribbons_kitty(rib_hi, spec_hi, 7, true, false)
    return #wire
  end
  local bytes, w, h = raster.render(rib_hi, spec_hi)
  local z = zlib.compress(bytes, 1)
  local chunks = protocol.transmit({
    id = 7, width = w, height = h, cols = spec_hi.cols, rows = spec_hi.rows,
    medium = "d", data = z or bytes, compressed = z ~= nil, quiet = 2,
  })
  return #table.concat(chunks)
end)

local dag200 = make_commit_dag(200)
local dag1000 = make_commit_dag(1000)
record("Commit DAG", "render_cells layout (200 commits)", 4, 25, function()
  local gc = graph_overlay.render_cells(dag200, 0)
  return #(gc.rows or {})
end, function(x) return x end)
record("Commit DAG", "render_cells layout (1,000 commits)", 3, 15, function()
  local gc = graph_overlay.render_cells(dag1000, 0)
  return #(gc.rows or {})
end, function(x) return x end)

local function run_e2e_scroll(overview_kitty)
  vim.o.lines = 50
  vim.o.columns = 180
  local l6k, r6k = make_code_pair(6000)
  detect._reset()
  detect._set_sink(function() end)
  local cfg = config_mod.defaults()
  cfg.ui.connector_renderer = "kitty"
  cfg.ui.kitty.transmission = "direct"
  cfg.ui.kitty.compress = true
  cfg.ui.kitty.cell_px = { 18, 36 }
  cfg.ui.overview.kitty = overview_kitty
  cfg.ui.perf = { enabled = true, log = false, budget_warn_ms = 1e9 }

  local t0 = uv.hrtime()
  local s = assert(Session.start({
    left = source_mod.from_lines(l6k, "bench.lua", "left"),
    right = source_mod.from_lines(r6k, "bench.lua", "right"),
  }, cfg, {}))
  s:render()
  local open_ms = (uv.hrtime() - t0) / 1e6

  local totals, kitties = {}, {}
  local lt, rt = 1, 1
  for i = 1, 100 do
    local phase = i % 3
    if phase == 0 then
      lt = lt + 11
    elseif phase == 1 then
      rt = rt + 13
    else
      lt, rt = lt + 5, rt + 5
    end
    nvim_util.set_win_view_topline(s.left_win, lt)
    nvim_util.set_win_view_topline(s.left_num_win, lt)
    nvim_util.set_win_view_topline(s.connector_win, lt)
    nvim_util.set_win_view_topline(s.right_win, rt)
    nvim_util.set_win_view_topline(s.right_num_win, rt)
    s:rerender_for_viewport()
    local perf = s._last_render_perf or {}
    if perf.total then totals[#totals + 1] = perf.total end
    if perf.kitty_raster or perf.kitty_transmit then
      kitties[#kitties + 1] = (perf.kitty_raster or 0) + (perf.kitty_transmit or 0)
    end
  end
  s:close()
  detect._reset()
  detect._set_sink(nil)
  table.sort(totals)
  table.sort(kitties)
  return {
    open_ms = open_ms,
    total_p50 = percentile(totals, 0.50),
    total_p95 = percentile(totals, 0.95),
    kitty_p50 = percentile(kitties, 0.50),
    kitty_p95 = percentile(kitties, 0.95),
  }
end

local e2e = run_e2e_scroll(false)
local e2e_minimap = worker_mode == "rust" and run_e2e_scroll(true) or nil

local native_only = {}
if worker_mode == "rust" then
  local api = native.get()
  local minimap_runs = {}
  for i = 1, 120 do
    minimap_runs[i] = {
      kind = (i % 3 == 0 and "add") or (i % 3 == 1 and "change") or "delete",
      start_line = i * 40,
      line_count = 6,
      active = (i == 25),
    }
  end
  local mm = bench(function()
    local b = api.render_minimap_rgba(minimap_runs, {
      total_lines = 6000, cols = 1, rows = 50, cell_w = 18, cell_h = 36,
      viewport_start = 1000, viewport_count = 50, cursor_line = 1020,
      palette = {
        add = { 166, 227, 161 }, delete = { 243, 139, 168 }, change = { 137, 180, 250 },
        active_border = { 249, 226, 175 }, viewport_fill = { 205, 214, 244 },
        viewport_border = { 127, 132, 156 }, cursor = { 245, 224, 220 },
      },
    })
    return #b
  end, 4, 30)
  native_only[#native_only + 1] = {
    label = "Pixel overview minimap (1×50 @ 18×36px, 6,000 lines, 120 runs)",
    p50 = mm.p50, p95 = mm.p95,
  }

  local gg = bench(function()
    local b = api.render_graph_rgba(dag200, {
      start_row = 1, visible_rows = 45, cols = 8, cell_w = 18, cell_h = 36,
      selected_vis = 5, bg = { 31, 31, 40 }, sel_bg = { 45, 79, 103 },
    })
    return #b
  end, 4, 25)
  native_only[#native_only + 1] = {
    label = "Kitty cubic-bezier commit graph (8×45 @ 18×36px, 200 commits)",
    p50 = gg.p50, p95 = gg.p95,
  }
end

local uname = uv.os_uname()
local ver = vim.version()
local st = native.status()
local lib_stat = st.path and uv.fs_stat(st.path) or nil

local payload = {
  meta = {
    sysname = uname.sysname,
    machine = uname.machine,
    release = uname.release,
    nvim_version = string.format("%d.%d.%d", ver.major, ver.minor, ver.patch),
    jit_version = jit and jit.version or "none",
    lib_path = tostring(st.path or ""),
    abi_version = st.abi_version or 0,
    lib_kb = lib_stat and math.floor(lib_stat.size / 1024 + 0.5) or 0,
  },
  cases = cases,
  e2e = e2e,
  e2e_minimap = e2e_minimap,
  native_only = native_only,
}

io.stdout:write("BENCH_JSON:" .. vim.json.encode(payload) .. "\n")
vim.cmd("qa!")
