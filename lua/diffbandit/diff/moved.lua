-- Within-file moved-block detection (exact, indentation-normalized, and
-- fuzzy move-with-minor-edits).
--
-- Pure-LuaJIT mirror of `crates/diffbandit-diff/src/moved.rs`; delegates to
-- `libdiffbandit_ffi` ABI v4 (`db_detect_moved_blocks`) when available.

local native = require("diffbandit.native")

local M = {}

local MAX_FUZZY_SPAN_LINES = 500
local MAX_FUZZY_SEGMENTS = 64

local function normalize_line(line, ignore_indent)
  if ignore_indent then
    return (line:gsub("^%s+", ""):gsub("%s+$", ""))
  end
  return (line:gsub("%s+$", ""))
end

local function is_non_trivial(norm)
  return #norm >= 4 and norm:find("[%w]") ~= nil
end

local function build_candidate(lines, hunk_index, side, ignore_indent)
  if not side or (side.count or 0) <= 0 or (side.start or 0) <= 0 then
    return nil
  end
  local s = side.start
  local e = math.min(#lines, s + side.count - 1)
  if e < s then
    return nil
  end
  local norm, nt = {}, {}
  for i = s, e do
    local n = normalize_line(lines[i] or "", ignore_indent)
    local k = i - s + 1
    norm[k] = n
    nt[k] = is_non_trivial(n)
  end
  return {
    hunk_index = hunk_index,
    start_line = s,
    norm = norm,
    non_trivial = nt,
  }
end

local function extract_candidates(left_lines, right_lines, hunks, opts)
  local min_l = math.max(1, opts.min_lines)
  local del_cands, add_cands = {}, {}
  for _, h in ipairs(hunks or {}) do
    local kind = h.type or h.kind
    if kind == "delete" then
      if (h.left and h.left.count or 0) >= min_l then
        local c = build_candidate(left_lines, h.index, h.left, opts.ignore_indent)
        if c then del_cands[#del_cands + 1] = c end
      end
    elseif kind == "add" then
      if (h.right and h.right.count or 0) >= min_l then
        local c = build_candidate(right_lines, h.index, h.right, opts.ignore_indent)
        if c then add_cands[#add_cands + 1] = c end
      end
    elseif kind == "change" then
      if (h.left and h.left.count or 0) >= min_l then
        local c = build_candidate(left_lines, h.index, h.left, opts.ignore_indent)
        if c then del_cands[#del_cands + 1] = c end
      end
      if (h.right and h.right.count or 0) >= min_l then
        local c = build_candidate(right_lines, h.index, h.right, opts.ignore_indent)
        if c then add_cands[#add_cands + 1] = c end
      end
    end
  end
  return del_cands, add_cands
end

local function find_best_exact_run(del_cands, add_cands, used_del, used_add, add_index, min_lines, min_nt)
  local best = nil
  for dc_idx, dc in ipairs(del_cands) do
    local dlen = #dc.norm
    local doff = 1
    while doff + min_lines - 1 <= dlen do
      if not used_del[dc_idx][doff] then
        local line = dc.norm[doff]
        if line ~= "" then
          local hits = add_index[line]
          if hits then
            for _, hit in ipairs(hits) do
              local ac_idx, aoff = hit[1], hit[2]
              local ac = add_cands[ac_idx]
              local l_line = dc.start_line + doff - 1
              local r_line = ac.start_line + aoff - 1
              local same_hunk_unmoved = dc.hunk_index == ac.hunk_index and math.abs(l_line - r_line) < min_lines
              if not same_hunk_unmoved and not used_add[ac_idx][aoff] then
                local interior = doff > 1 and aoff > 1
                  and not used_del[dc_idx][doff - 1]
                  and not used_add[ac_idx][aoff - 1]
                  and dc.norm[doff - 1] ~= ""
                  and dc.norm[doff - 1] == ac.norm[aoff - 1]
                if not interior then
                  local max_ext = math.min(dlen - doff + 1, #ac.norm - aoff + 1)
                  if max_ext >= min_lines then
                    local len = 0
                    while len < max_ext
                        and not used_del[dc_idx][doff + len]
                        and not used_add[ac_idx][aoff + len]
                        and dc.norm[doff + len] == ac.norm[aoff + len] do
                      len = len + 1
                    end
                    while len > 0 and dc.norm[doff + len - 1] == "" do
                      len = len - 1
                    end
                    if len >= min_lines then
                      local nt = 0
                      for k = 0, len - 1 do
                        if dc.non_trivial[doff + k] then
                          nt = nt + 1
                        end
                      end
                      if nt >= min_nt then
                        local dist = math.abs((dc.start_line + doff - 1) - (ac.start_line + aoff - 1))
                        local better = false
                        if not best then
                          better = true
                        elseif nt ~= best.non_trivial then
                          better = nt > best.non_trivial
                        elseif len ~= best.len then
                          better = len > best.len
                        else
                          better = dist < best.dist
                        end
                        if better then
                          best = {
                            dc = dc_idx,
                            doff = doff,
                            ac = ac_idx,
                            aoff = aoff,
                            len = len,
                            non_trivial = nt,
                            dist = dist,
                          }
                        end
                      end
                    end
                  end
                end
              end
            end
          end
        end
      end
      doff = doff + 1
    end
  end
  return best
end

local function collect_unused_segments(cands, used, min_lines, min_nt)
  local out = {}
  for ci, c in ipairs(cands) do
    local i, n = 1, #c.norm
    while i <= n do
      while i <= n and (used[ci][i] or c.norm[i] == "") do
        i = i + 1
      end
      local start = i
      while i <= n and not used[ci][i] do
        i = i + 1
      end
      local finish = i - 1
      while finish >= start and c.norm[finish] == "" do
        finish = finish - 1
      end
      local len = finish - start + 1
      if len >= min_lines and len <= MAX_FUZZY_SPAN_LINES then
        local bag, nt = {}, 0
        for k = start, finish do
          if c.non_trivial[k] then
            nt = nt + 1
            local key = c.norm[k]
            bag[key] = (bag[key] or 0) + 1
          end
        end
        if nt >= min_nt then
          out[#out + 1] = {
            cand_idx = ci,
            hunk_index = c.hunk_index,
            off = start,
            len = len,
            start_line = c.start_line + start - 1,
            bag = bag,
            nt_count = nt,
          }
        end
      end
    end
  end
  if #out > MAX_FUZZY_SEGMENTS then
    table.sort(out, function(a, b) return a.nt_count > b.nt_count end)
    while #out > MAX_FUZZY_SEGMENTS do
      out[#out] = nil
    end
  end
  return out
end

local function bag_dice(a, b)
  local denom = a.nt_count + b.nt_count
  if denom == 0 then
    return 0
  end
  local shared = 0
  for k, ca in pairs(a.bag) do
    local cb = b.bag[k]
    if cb then
      shared = shared + math.min(ca, cb)
    end
  end
  return (2 * shared) / denom
end

local function evaluate_fuzzy_pair(left_lines, right_lines, del_cands, dseg, aseg, di, ai, opts, skip_dice)
  if dseg.hunk_index == aseg.hunk_index
      and math.abs(dseg.start_line - aseg.start_line) < opts.min_lines then
    return nil
  end
  local min_l = math.min(dseg.len, aseg.len)
  local max_l = math.max(dseg.len, aseg.len)
  if max_l == 0 or (min_l / max_l) < 0.65 then
    return nil
  end
  if not skip_dice then
    local dice = bag_dice(dseg, aseg)
    if dice < math.min(0.55, opts.fuzzy_threshold * 0.65) then
      return nil
    end
  end

  local l_slice, r_slice = {}, {}
  for k = 0, dseg.len - 1 do
    l_slice[k + 1] = left_lines[dseg.start_line + k] or ""
  end
  for k = 0, aseg.len - 1 do
    r_slice[k + 1] = right_lines[aseg.start_line + k] or ""
  end

  local diff_mod = require("diffbandit.diff")
  local sub_hunks = diff_mod.compute_hunks_from_lines(l_slice, r_slice, {
    ignore_whitespace = opts.ignore_indent,
  })

  local changed_l = {}
  local edit_count = 0
  local weighted_matched = 0.0
  local left_spans, right_spans = {}, {}

  for _, sh in ipairs(sub_hunks) do
    local kind = sh.type or sh.kind
    if kind == "delete" then
      edit_count = edit_count + sh.left.count
      for k = 0, sh.left.count - 1 do
        local rel = sh.left.start + k
        if rel <= dseg.len then
          changed_l[rel] = true
          local llen = #(l_slice[rel] or "")
          if llen > 0 then
            left_spans[dseg.start_line + rel - 1] = { { 1, llen } }
          end
        end
      end
    elseif kind == "add" then
      edit_count = edit_count + sh.right.count
      for k = 0, sh.right.count - 1 do
        local rel = sh.right.start + k
        if rel <= aseg.len then
          local rlen = #(r_slice[rel] or "")
          if rlen > 0 then
            right_spans[aseg.start_line + rel - 1] = { { 1, rlen } }
          end
        end
      end
    elseif kind == "change" then
      edit_count = edit_count + math.max(sh.left.count, sh.right.count)
      for k = 0, sh.left.count - 1 do
        local rel = sh.left.start + k
        if rel <= dseg.len then
          changed_l[rel] = true
        end
      end
      local sp = sh.inner_spans
      if sp then
        for local_l, list in pairs(sp.left or {}) do
          local abs_l = dseg.start_line + local_l - 1
          left_spans[abs_l] = left_spans[abs_l] or {}
          for _, s in ipairs(list) do
            left_spans[abs_l][#left_spans[abs_l] + 1] = { s[1], s[2] }
          end
        end
        for local_r, list in pairs(sp.right or {}) do
          local abs_r = aseg.start_line + local_r - 1
          right_spans[abs_r] = right_spans[abs_r] or {}
          for _, s in ipairs(list) do
            right_spans[abs_r][#right_spans[abs_r] + 1] = { s[1], s[2] }
          end
        end
        local pair_n = math.min(sh.left.count, sh.right.count)
        for k = 0, pair_n - 1 do
          local rl = sh.left.start + k
          local rr = sh.right.start + k
          local tot = math.max(#(l_slice[rl] or ""):gsub("^%s+", ""):gsub("%s+$", ""),
            #(r_slice[rr] or ""):gsub("^%s+", ""):gsub("%s+$", ""))
          if tot > 0 then
            local chg_l, chg_r = 0, 0
            for _, s in ipairs((sp.left and sp.left[rl]) or {}) do
              chg_l = chg_l + math.max(0, s[2] - s[1] + 1)
            end
            for _, s in ipairs((sp.right and sp.right[rr]) or {}) do
              chg_r = chg_r + math.max(0, s[2] - s[1] + 1)
            end
            local chg = math.min(tot, math.max(chg_l, chg_r))
            weighted_matched = weighted_matched + (tot - chg) / tot
          end
        end
      else
        for k = 0, sh.left.count - 1 do
          local rel = sh.left.start + k
          local llen = #(l_slice[rel] or "")
          if llen > 0 then
            left_spans[dseg.start_line + rel - 1] = { { 1, llen } }
          end
        end
        for k = 0, sh.right.count - 1 do
          local rel = sh.right.start + k
          local rlen = #(r_slice[rel] or "")
          if rlen > 0 then
            right_spans[aseg.start_line + rel - 1] = { { 1, rlen } }
          end
        end
      end
    end
  end

  local dc = del_cands[dseg.cand_idx]
  local unchanged_l, matched_nt = 0, 0
  for k = 1, dseg.len do
    if not changed_l[k] then
      unchanged_l = unchanged_l + 1
      if dc.non_trivial[dseg.off + k - 1] then
        matched_nt = matched_nt + 1
      end
    end
  end
  if matched_nt < math.max(2, opts.min_non_trivial) then
    return nil
  end
  local sim = math.min(0.999, (unchanged_l + weighted_matched) / max_l)
  if (not skip_dice and sim < opts.fuzzy_threshold) or edit_count == 0 then
    return nil
  end
  return {
    di = di,
    ai = ai,
    similarity = sim,
    edit_count = edit_count,
    inner_spans = { left = left_spans, right = right_spans },
    matched_nt = matched_nt,
    dist = math.abs(dseg.start_line - aseg.start_line),
  }
end

function M.normalize_opts(cfg)
  local mb = (cfg and cfg.diff and cfg.diff.moved_blocks) or cfg or {}
  return {
    enabled = mb.enabled ~= false,
    min_lines = math.max(2, tonumber(mb.min_lines) or 3),
    min_non_trivial = math.max(1, tonumber(mb.min_non_trivial) or 2),
    ignore_indent = mb.ignore_indent ~= false,
    detect_fuzzy = mb.fuzzy ~= false and mb.detect_fuzzy ~= false,
    fuzzy_threshold = tonumber(mb.fuzzy_threshold) or 0.80,
    inactive_ribbon_alpha = tonumber(mb.inactive_ribbon_alpha) or 0.24,
  }
end

--- Detect moved blocks between `left_lines` and `right_lines` given `hunks`.
--- Automatically uses Rust FFI ABI v4 when loaded and `left_text`/`right_text`
--- are provided, falling back to pure LuaJIT seamlessly.
function M.detect(left_lines, right_lines, hunks, opts, raw_texts)
  opts = M.normalize_opts(opts)
  if not opts.enabled or not hunks or #hunks < 2 then
    return {}
  end

  if raw_texts and raw_texts.left_text ~= nil and raw_texts.right_text ~= nil then
    local api = native.get()
    if api and api.detect_moved_blocks then
      local res = api.detect_moved_blocks(
        raw_texts.left_text,
        raw_texts.right_text,
        raw_texts.ignore_whitespace == true,
        opts
      )
      if res then
        return res
      end
    end
  end

  local del_cands, add_cands = extract_candidates(left_lines, right_lines, hunks, opts)
  if #del_cands == 0 or #add_cands == 0 then
    return {}
  end

  local used_del, used_add = {}, {}
  for i = 1, #del_cands do used_del[i] = {} end
  for i = 1, #add_cands do used_add[i] = {} end

  local add_index = {}
  for ac_idx, ac in ipairs(add_cands) do
    for aoff, line in ipairs(ac.norm) do
      if line ~= "" then
        local list = add_index[line]
        if not list then
          list = {}
          add_index[line] = list
        end
        list[#list + 1] = { ac_idx, aoff }
      end
    end
  end

  local exact_entries = {}
  while true do
    local run = find_best_exact_run(
      del_cands, add_cands, used_del, used_add, add_index, opts.min_lines, opts.min_non_trivial
    )
    if not run then
      break
    end
    for k = 0, run.len - 1 do
      used_del[run.dc][run.doff + k] = true
      used_add[run.ac][run.aoff + k] = true
    end
    exact_entries[#exact_entries + 1] = run
  end

  table.sort(exact_entries, function(a, b)
    if a.dc ~= b.dc then return a.dc < b.dc end
    if a.ac ~= b.ac then return a.ac < b.ac end
    if a.doff ~= b.doff then return a.doff < b.doff end
    return a.aoff < b.aoff
  end)

  local coalesced = {}
  for _, e in ipairs(exact_entries) do
    local merged = false
    if opts.detect_fuzzy and #coalesced > 0 then
      local prev = coalesced[#coalesced]
      if prev.dc == e.dc and prev.ac == e.ac
          and e.doff >= prev.doff + prev.dlen
          and e.aoff >= prev.aoff + prev.alen then
        local gap_d = e.doff - (prev.doff + prev.dlen)
        local gap_a = e.aoff - (prev.aoff + prev.alen)
        if gap_d <= 3 and gap_a <= 3 then
          for k = prev.doff + prev.dlen, e.doff - 1 do used_del[prev.dc][k] = true end
          for k = prev.aoff + prev.alen, e.aoff - 1 do used_add[prev.ac][k] = true end
          prev.dlen = (e.doff + e.len) - prev.doff
          prev.alen = (e.aoff + e.len) - prev.aoff
          merged = true
        end
      end
    end
    if not merged then
      coalesced[#coalesced + 1] = {
        dc = e.dc, doff = e.doff, dlen = e.len,
        ac = e.ac, aoff = e.aoff, alen = e.len,
      }
    end
  end

  if opts.detect_fuzzy then
    for _, item in ipairs(coalesced) do
      local dc, ac = item.dc, item.ac
      local dc_norm, ac_norm = del_cands[dc].norm, add_cands[ac].norm
      while true do
        local expanded = false
        for gap = 1, 2 do
          if item.doff > gap + 1 and item.aoff > gap + 1 then
            local ok_u = true
            for k = 1, gap + 1 do
              if used_del[dc][item.doff - k] or used_add[ac][item.aoff - k] then
                ok_u = false
                break
              end
            end
            if ok_u
                and dc_norm[item.doff - gap - 1] ~= ""
                and dc_norm[item.doff - gap - 1] == ac_norm[item.aoff - gap - 1] then
              for k = 1, gap + 1 do
                used_del[dc][item.doff - k] = true
                used_add[ac][item.aoff - k] = true
              end
              item.doff = item.doff - (gap + 1)
              item.dlen = item.dlen + (gap + 1)
              item.aoff = item.aoff - (gap + 1)
              item.alen = item.alen + (gap + 1)
              expanded = true
              break
            end
          end
        end
        if not expanded then break end
      end
      while true do
        local expanded = false
        for gap = 1, 2 do
          local dend = item.doff + item.dlen
          local aend = item.aoff + item.alen
          if dend + gap <= #dc_norm and aend + gap <= #ac_norm then
            local ok_u = true
            for k = 0, gap do
              if used_del[dc][dend + k] or used_add[ac][aend + k] then
                ok_u = false
                break
              end
            end
            if ok_u and dc_norm[dend + gap] ~= "" and dc_norm[dend + gap] == ac_norm[aend + gap] then
              for k = 0, gap do
                used_del[dc][dend + k] = true
                used_add[ac][aend + k] = true
              end
              item.dlen = item.dlen + (gap + 1)
              item.alen = item.alen + (gap + 1)
              expanded = true
              break
            end
          end
        end
        if not expanded then break end
      end
    end
  end

  local moves = {}
  for _, item in ipairs(coalesced) do
    local dc, ac = del_cands[item.dc], add_cands[item.ac]
    local l_start = dc.start_line + item.doff - 1
    local r_start = ac.start_line + item.aoff - 1
    local norm_eq = item.dlen == item.alen
    if norm_eq then
      for k = 0, item.dlen - 1 do
        if dc.norm[item.doff + k] ~= ac.norm[item.aoff + k] then
          norm_eq = false
          break
        end
      end
    end
    if norm_eq then
      local raw_eq = true
      for k = 0, item.dlen - 1 do
        if left_lines[l_start + k] ~= right_lines[r_start + k] then
          raw_eq = false
          break
        end
      end
      moves[#moves + 1] = {
        id = 0,
        left_hunk = dc.hunk_index,
        right_hunk = ac.hunk_index,
        left = { start = l_start, count = item.dlen },
        right = { start = r_start, count = item.alen },
        exact = true,
        indent_only = not raw_eq,
        similarity = 1.0,
        edit_count = 0,
        inner_spans = nil,
      }
    else
      local dseg = {
        cand_idx = item.dc, hunk_index = dc.hunk_index, off = item.doff,
        len = item.dlen, start_line = l_start, bag = {}, nt_count = item.dlen,
      }
      local aseg = {
        cand_idx = item.ac, hunk_index = ac.hunk_index, off = item.aoff,
        len = item.alen, start_line = r_start, bag = {}, nt_count = item.alen,
      }
      local m = evaluate_fuzzy_pair(left_lines, right_lines, del_cands, dseg, aseg, 0, 0, opts, true)
      if m then
        moves[#moves + 1] = {
          id = 0,
          left_hunk = dc.hunk_index,
          right_hunk = ac.hunk_index,
          left = { start = l_start, count = item.dlen },
          right = { start = r_start, count = item.alen },
          exact = false,
          indent_only = false,
          similarity = m.similarity,
          edit_count = m.edit_count,
          inner_spans = m.inner_spans,
        }
      end
    end
  end

  if opts.detect_fuzzy then
    local fmin = math.max(4, opts.min_lines)
    local del_segs = collect_unused_segments(del_cands, used_del, fmin, opts.min_non_trivial)
    local add_segs = collect_unused_segments(add_cands, used_add, fmin, opts.min_non_trivial)
    if #del_segs > 0 and #add_segs > 0 then
      local pairs_found = {}
      for di, dseg in ipairs(del_segs) do
        for ai, aseg in ipairs(add_segs) do
          local m = evaluate_fuzzy_pair(left_lines, right_lines, del_cands, dseg, aseg, di, ai, opts, false)
          if m then
            pairs_found[#pairs_found + 1] = m
          end
        end
      end
      table.sort(pairs_found, function(a, b)
        if a.similarity ~= b.similarity then return a.similarity > b.similarity end
        if a.matched_nt ~= b.matched_nt then return a.matched_nt > b.matched_nt end
        return a.dist < b.dist
      end)
      local used_ds, used_as = {}, {}
      for _, m in ipairs(pairs_found) do
        if not used_ds[m.di] and not used_as[m.ai] then
          used_ds[m.di], used_as[m.ai] = true, true
          local dseg, aseg = del_segs[m.di], add_segs[m.ai]
          moves[#moves + 1] = {
            id = 0,
            left_hunk = dseg.hunk_index,
            right_hunk = aseg.hunk_index,
            left = { start = dseg.start_line, count = dseg.len },
            right = { start = aseg.start_line, count = aseg.len },
            exact = false,
            indent_only = false,
            similarity = m.similarity,
            edit_count = m.edit_count,
            inner_spans = m.inner_spans,
          }
        end
      end
    end
  end

  table.sort(moves, function(a, b)
    if a.left.start ~= b.left.start then return a.left.start < b.left.start end
    return a.right.start < b.right.start
  end)
  for i, m in ipairs(moves) do
    m.id = i
  end
  return moves
end

--- Build O(1) line lookup tables for rendering & cursor queries.
function M.index(moves)
  local left_map, right_map, by_id = {}, {}, {}
  for _, m in ipairs(moves or {}) do
    by_id[m.id] = m
    for line = m.left.start, m.left.start + m.left.count - 1 do
      left_map[line] = m
    end
    for line = m.right.start, m.right.start + m.right.count - 1 do
      right_map[line] = m
    end
  end
  return { left_map = left_map, right_map = right_map, by_id = by_id }
end

return M
