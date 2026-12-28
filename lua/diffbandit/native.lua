-- Optional LuaJIT FFI loader for the native Rust `libdiffbandit_ffi` core.
--
-- When available, accelerates IntelliJ line/word diffing, simple 3-way conflict
-- resolution, and Kitty bezier ribbon rasterization/compression with zero API
-- differences from the pure-Lua fallback.
--
-- Discovery order:
--   1. `vim.env.DIFFBANDIT_FFI_LIB` or `vim.g.diffbandit_ffi_lib`
--   2. `<plugin_root>/lib/libdiffbandit_ffi.<ext>`
--   3. `stdpath("data")/diffbandit/lib/libdiffbandit_ffi.<ext>`
--   4. `<plugin_root>/target/release/libdiffbandit_ffi.<ext>`
--   5. `<plugin_root>/../diffbandit/target/release/libdiffbandit_ffi.<ext>` (sibling dev workspace)
--   6. System library path (`diffbandit_ffi`)
--
-- Set `vim.env.DIFFBANDIT_NATIVE = "0"` or `vim.g.diffbandit_native = false` to
-- force the pure-Lua implementation.

local M = {}

local MIN_ABI_VERSION = 2
local ABI_VERSION = 4

local cdef_installed = false
local cached_loaded = false
local cached_api = nil
local cached_path = nil
local cached_abi = nil

local function lib_filename()
  if vim.fn.has("mac") == 1 then
    return "libdiffbandit_ffi.dylib"
  elseif vim.fn.has("win32") == 1 then
    return "diffbandit_ffi.dll"
  end
  return "libdiffbandit_ffi.so"
end

local function plugin_root()
  local source = debug.getinfo(1, "S").source
  if type(source) ~= "string" or source:sub(1, 1) ~= "@" then
    return nil
  end
  local path = source:sub(2)
  local uv = vim.uv or vim.loop
  if uv and uv.fs_realpath then
    path = uv.fs_realpath(path) or path
  end
  -- .../lua/diffbandit/native.lua -> plugin root
  return vim.fn.fnamemodify(path, ":p:h:h:h")
end

local function disabled()
  if vim.env.DIFFBANDIT_NATIVE == "0" or vim.env.DIFFBANDIT_NATIVE == "false" then
    return true
  end
  if vim.g.diffbandit_native == false then
    return true
  end
  return false
end

local function install_cdef(ffi)
  if cdef_installed then
    return
  end
  ffi.cdef([[
typedef struct {
    const uint8_t *ptr;
    size_t len;
} DbSlice;

typedef struct {
    uint32_t start1;
    uint32_t end1;
    uint32_t start2;
    uint32_t end2;
} DbRange;

typedef struct {
    const DbRange *ranges;
    size_t len;
} DbRangesResult;

typedef struct {
    uint32_t kind;
    uint32_t left_start;
    uint32_t left_count;
    uint32_t right_start;
    uint32_t right_count;
} DbSubHunk;

typedef struct {
    uint32_t line;
    uint32_t start;
    uint32_t end;
} DbLineSpanEntry;

typedef struct {
    uint32_t line;
    uint32_t col;
} DbAddStartEntry;

typedef struct {
    uint32_t index;
    uint32_t kind;
    uint32_t left_start;
    uint32_t left_count;
    uint32_t right_start;
    uint32_t right_count;
    uint32_t sub_hunks_offset;
    uint32_t sub_hunks_len;
    uint32_t left_spans_offset;
    uint32_t left_spans_len;
    uint32_t right_spans_offset;
    uint32_t right_spans_len;
    uint32_t add_starts_offset;
    uint32_t add_starts_len;
    uint8_t has_inner_spans;
    uint8_t eol_change;
    uint16_t _pad;
} DbHunk;

typedef struct {
    const DbHunk *hunks;
    size_t hunks_len;
    const DbSubHunk *sub_hunks;
    size_t sub_hunks_len;
    const DbLineSpanEntry *left_spans;
    size_t left_spans_len;
    const DbLineSpanEntry *right_spans;
    size_t right_spans_len;
    const DbAddStartEntry *add_starts;
    size_t add_starts_len;
} DbDiffResult;

typedef struct {
    uint32_t start;
    uint32_t end;
} DbSpan;

typedef struct {
    const DbSpan *left;
    size_t left_len;
    const DbSpan *right_changes;
    size_t right_changes_len;
    uint32_t prefix_len;
    uint32_t right_len;
    uint32_t change_end;
    uint32_t add_start;
    uint8_t has_add_start;
    uint8_t _pad[3];
} DbChangedSpansResult;

typedef struct {
    const uint8_t *ptr;
    size_t len;
    uint8_t resolved;
    uint8_t _pad[7];
} DbResolveResult;

typedef struct {
    uint8_t r;
    uint8_t g;
    uint8_t b;
    uint8_t _pad;
} DbRgb;

typedef struct {
    uint32_t kind;
    uint32_t chunk;
    double lt;
    double lb;
    double rt;
    double rb;
    uint8_t active;
    uint8_t alpha;
    uint8_t custom_r;
    uint8_t custom_g;
    uint8_t custom_b;
    uint8_t has_custom_rgb;
    uint8_t _pad[2];
} DbRibbon;

typedef struct {
    uint32_t cols;
    uint32_t rows;
    uint32_t cell_w;
    uint32_t cell_h;
    double curve_x0;
    double curve_w;
    double min_px;
    double border_px;
    double ins_thickness;
    double ins_offset;
    DbRgb add_fill;
    DbRgb add_border;
    DbRgb del_fill;
    DbRgb del_border;
    DbRgb chg_fill;
    DbRgb chg_border;
    uint8_t has_add_border;
    uint8_t has_del_border;
    uint8_t has_chg_border;
    uint8_t display_p3;
    uint32_t _pad;
} DbRenderSpec;

typedef struct {
    const uint8_t *ptr;
    size_t len;
    uint32_t width_px;
    uint32_t height_px;
} DbBytesResult;

uint32_t db_abi_version(void);

DbRangesResult *db_compare_lines(
    const DbSlice *left_lines,
    size_t left_count,
    const DbSlice *right_lines,
    size_t right_count,
    bool ignore_whitespace
);
void db_ranges_result_free(DbRangesResult *result);

DbDiffResult *db_compute_hunks(
    const uint8_t *left_ptr,
    size_t left_len,
    const uint8_t *right_ptr,
    size_t right_len,
    bool ignore_whitespace
);

DbDiffResult *db_compute_hunks_from_lines(
    const DbSlice *left_lines,
    size_t left_count,
    const DbSlice *right_lines,
    size_t right_count,
    bool ignore_whitespace,
    bool eol_left,
    bool eol_right
);
void db_diff_result_free(DbDiffResult *result);

DbChangedSpansResult *db_changed_spans(
    const uint8_t *left_ptr,
    size_t left_len,
    const uint8_t *right_ptr,
    size_t right_len
);
void db_changed_spans_free(DbChangedSpansResult *result);

DbResolveResult *db_merge_resolve_text(
    const uint8_t *left_ptr,
    size_t left_len,
    const uint8_t *base_ptr,
    size_t base_len,
    const uint8_t *right_ptr,
    size_t right_len,
    bool ignore_whitespace
);
void db_resolve_result_free(DbResolveResult *result);

DbRgb db_srgb_to_display_p3(DbRgb rgb);

DbBytesResult *db_render_ribbons_rgba(
    const DbRibbon *ribbons,
    size_t ribbons_len,
    const DbRenderSpec *spec
);

DbBytesResult *db_render_ribbons_kitty(
    const DbRibbon *ribbons,
    size_t ribbons_len,
    const DbRenderSpec *spec,
    uint32_t image_id,
    bool compress,
    bool tmux_wrap
);

DbBytesResult *db_zlib_compress(const uint8_t *ptr, size_t len);
void db_bytes_result_free(DbBytesResult *result);

typedef struct {
    uint32_t kind;
    uint32_t start_line;
    uint32_t line_count;
    uint8_t active;
    uint8_t _pad[3];
} DbMinimapMark;

typedef struct {
    uint32_t cols;
    uint32_t rows;
    uint32_t cell_w;
    uint32_t cell_h;
    uint32_t total_lines;
    uint32_t cursor_line;
    double viewport_top;
    double viewport_lines;
    DbRgb track_bg;
    DbRgb add;
    DbRgb delete_;
    DbRgb change;
    DbRgb active_border;
    DbRgb viewport_fill;
    DbRgb viewport_border;
    DbRgb cursor;
    uint8_t has_track_bg;
    uint8_t display_p3;
    uint8_t _pad[2];
} DbMinimapSpec;

DbBytesResult *db_render_minimap_rgba(
    const DbMinimapMark *marks,
    size_t marks_len,
    const DbMinimapSpec *spec
);
uint32_t db_minimap_line_for_pixel_y(uint32_t py, uint32_t height_px, uint32_t total_lines);

typedef struct {
    DbSlice hash;
    const DbSlice *parents;
    size_t parents_len;
    uint8_t is_head;
    uint8_t _pad[7];
} DbGraphCommit;

typedef struct {
    uint32_t cols;
    uint32_t rows;
    uint32_t cell_w;
    uint32_t cell_h;
    uint32_t start_row;
    uint32_t selected_row;
    DbRgb bg;
    DbRgb selected_bg;
    DbRgb head_core;
    DbRgb lane_colors[8];
    uint8_t display_p3;
    uint8_t _pad[3];
} DbGraphRenderSpec;

typedef struct {
    const uint8_t *text_ptr;
    size_t text_len;
    const uint8_t *cell_colors;
    size_t cell_colors_len;
    uint32_t lane;
    uint32_t color;
    uint8_t is_head;
    uint8_t is_merge;
    uint8_t _pad[2];
} DbGraphCellsRow;

typedef struct {
    uint32_t max_lanes;
    uint32_t _pad;
    const DbGraphCellsRow *rows;
    size_t rows_len;
} DbGraphCellsResult;

DbBytesResult *db_render_graph_rgba(
    const DbGraphCommit *commits,
    size_t commits_len,
    const DbGraphRenderSpec *spec
);

DbGraphCellsResult *db_render_graph_cells(
    const DbGraphCommit *commits,
    size_t commits_len,
    uint32_t cols
);
void db_graph_cells_result_free(DbGraphCellsResult *result);

typedef struct {
    uint32_t index;
    uint32_t kind;
    uint32_t left_start;
    uint32_t left_count;
    uint32_t right_start;
    uint32_t right_count;
} DbSimpleHunk;

uint32_t db_pressure_core_width(
    const DbSimpleHunk *hunks,
    size_t hunks_len,
    uint32_t min_width,
    uint32_t max_width,
    uint32_t viewport_rows
);

/* --- ABI v3: Visual Image Diffing (Kitty Graphics) --- */
typedef struct DbImage DbImage;
typedef struct DbImageDiffResult DbImageDiffResult;

typedef struct {
    uint32_t width;
    uint32_t height;
    uint32_t orig_width;
    uint32_t orig_height;
    uint32_t format;
    uint8_t  has_alpha;
    uint8_t  _pad[3];
} DbImageInfo;

typedef struct {
    uint8_t r;
    uint8_t g;
    uint8_t b;
    uint8_t a;
} DbRgba;

typedef struct {
    uint32_t x;
    uint32_t y;
    uint32_t w;
    uint32_t h;
    uint32_t changed_pixels;
    float    max_delta;
} DbImageRect;

typedef struct {
    uint64_t changed_pixels;
    uint64_t total_pixels;
    double   changed_ratio;
    double   mae;
    double   psnr;
    uint32_t canvas_w;
    uint32_t canvas_h;
    uint8_t  size_mismatch;
    uint8_t  identical;
    uint8_t  _pad[2];
    const DbImageRect *regions;
    size_t   regions_len;
} DbImageDiffSummary;

typedef struct {
    float    threshold;
    uint8_t  ignore_antialiasing;
    uint8_t  anchor;
    uint16_t cluster_radius_px;
    uint32_t max_regions;
} DbImageDiffSpec;

typedef struct {
    uint32_t cols;
    uint32_t rows;
    uint32_t cell_w;
    uint32_t cell_h;
    uint32_t mode;
    float    split_pos;
    uint8_t  swipe_vertical;
    uint8_t  flicker_side;
    uint8_t  diff_style;
    uint8_t  backdrop;
    float    onion_alpha;
    float    subtract_gain;
    uint8_t  anchor;
    uint8_t  show_boxes;
    uint8_t  show_loupe;
    uint8_t  display_p3;
    float    zoom;
    float    pan_x;
    float    pan_y;
    uint32_t active_region;
    uint32_t loupe_x;
    uint32_t loupe_y;
    DbRgb    theme_bg;
    DbRgb    divider_color;
    DbRgb    add_color;
    DbRgb    delete_color;
    DbRgb    change_color;
    DbRgb    active_box_color;
    DbRgb    inactive_box_color;
    DbRgb    loupe_color;
} DbImageComposeSpec;

DbImage *db_image_decode_bytes(
    const uint8_t *ptr,
    size_t len,
    uint32_t format_hint,
    uint32_t max_dim
);
DbImage *db_image_decode_file(
    const uint8_t *path_ptr,
    size_t path_len,
    uint32_t max_dim
);
DbImage *db_image_from_rgba(
    const uint8_t *rgba_ptr,
    size_t rgba_len,
    uint32_t width,
    uint32_t height,
    uint32_t orig_width,
    uint32_t orig_height,
    uint32_t format_code,
    bool has_alpha
);
DbImageInfo db_image_info(const DbImage *img);
DbRgba      db_image_pixel_at(const DbImage *img, uint32_t x, uint32_t y);
void        db_image_free(DbImage *img);

DbImageDiffResult *db_image_analyze_diff(
    const DbImage *left,
    const DbImage *right,
    const DbImageDiffSpec *spec
);
DbImageDiffSummary db_image_diff_summary(const DbImageDiffResult *diff);
void               db_image_diff_free(DbImageDiffResult *diff);

DbBytesResult *db_image_compose_rgba(
    const DbImage *left,
    const DbImage *right,
    const DbImageDiffResult *diff,
    const DbImageComposeSpec *spec
);
DbBytesResult *db_image_compose_kitty(
    const DbImage *left,
    const DbImage *right,
    const DbImageDiffResult *diff,
    const DbImageComposeSpec *spec,
    uint32_t image_id,
    bool compress,
    bool tmux_wrap
);

/* ABI v4: Moved-Block Detection */
typedef struct {
    uint32_t min_lines;
    uint32_t min_non_trivial;
    uint8_t ignore_indent;
    uint8_t detect_fuzzy;
    uint8_t _pad[2];
    float fuzzy_threshold;
} DbMoveOptions;

typedef struct {
    uint32_t id;
    uint32_t left_hunk;
    uint32_t right_hunk;
    uint32_t left_start;
    uint32_t left_count;
    uint32_t right_start;
    uint32_t right_count;
    uint8_t exact;
    uint8_t indent_only;
    uint8_t _pad[2];
    float similarity;
    uint32_t edit_count;
    uint32_t left_spans_offset;
    uint32_t left_spans_len;
    uint32_t right_spans_offset;
    uint32_t right_spans_len;
} DbMovedBlock;

typedef struct {
    const DbMovedBlock *moves;
    size_t moves_len;
    const DbLineSpanEntry *left_spans;
    size_t left_spans_len;
    const DbLineSpanEntry *right_spans;
    size_t right_spans_len;
} DbMovesResult;

DbMovesResult *db_detect_moved_blocks(
    const uint8_t *left_ptr,
    size_t left_len,
    const uint8_t *right_ptr,
    size_t right_len,
    bool ignore_whitespace,
    const DbMoveOptions *opts
);
void db_moves_result_free(DbMovesResult *result);

typedef struct {
    const uint8_t *left_ptr;
    size_t left_len;
    const uint8_t *right_ptr;
    size_t right_len;
    const uint8_t *summary_ptr;
    size_t summary_len;
    uint32_t format_code;
    uint32_t reordered_hidden;
    uint8_t default_smart;
    uint8_t ok;
    uint8_t _pad[2];
} DbStructuredResult;

DbStructuredResult *db_project_structured(
    const uint8_t *path_ptr,
    size_t path_len,
    const uint8_t *left_ptr,
    size_t left_len,
    const uint8_t *right_ptr,
    size_t right_len
);
void db_structured_result_free(DbStructuredResult *result);

/* ABI v4: Binary Detection & Hex Dump */
typedef struct {
    uint32_t bytes_per_row;
    uint64_t max_bytes;
    uint64_t total_bytes;
    uint8_t  show_ascii;
    uint8_t  show_offsets;
    uint8_t  _pad[6];
} DbHexOptions;

typedef struct {
    const DbSlice *lines;
    size_t         lines_len;
    const DbSlice *display_numbers;
    size_t         display_numbers_len;
    const uint8_t *text_ptr;
    size_t         text_len;
    uint32_t       display_number_width;
    uint8_t        truncated;
    uint8_t        _pad[3];
    uint64_t       total_bytes;
    uint64_t       visible_bytes;
} DbHexDumpResult;

bool db_is_binary(const uint8_t *ptr, size_t len);
DbHexDumpResult *db_hex_dump(const uint8_t *ptr, size_t len, const DbHexOptions *opts);
void db_hex_dump_free(DbHexDumpResult *result);

/* ABI v4: Recursive Folder Comparison */
typedef struct {
    const DbSlice *include;
    size_t         include_len;
    const DbSlice *exclude;
    size_t         exclude_len;
    uint8_t        compare_contents;
    uint8_t        _pad[7];
} DbFolderOptions;

typedef struct {
    uint8_t  present;
    uint8_t  has_error;
    uint8_t  has_link_target;
    uint8_t  _pad;
    uint32_t kind;
    uint64_t size;
    int64_t  mtime_secs;
    uint32_t mtime_nanos;
    uint32_t _pad2;
    DbSlice  path;
    DbSlice  link_target;
    DbSlice  error;
} DbFolderSide;

typedef struct {
    DbSlice      rel;
    DbSlice      name;
    DbSlice      parent;
    uint32_t     depth;
    uint32_t     kind;
    uint32_t     direct_status;
    uint32_t     status;
    uint32_t     diff_count;
    uint32_t     pending_count;
    uint32_t     child_count;
    uint8_t      sibling_last;
    uint8_t      _pad[3];
    DbFolderSide left;
    DbFolderSide right;
} DbFolderRow;

typedef struct {
    const DbFolderRow *rows;
    size_t             rows_len;
    uint64_t           left_file_count;
    uint64_t           right_file_count;
    DbSlice            error;
    uint8_t            ok;
    uint8_t            _pad[7];
} DbFolderResult;

DbFolderResult *db_folder_compare(
    const uint8_t *left_ptr,
    size_t left_len,
    const uint8_t *right_ptr,
    size_t right_len,
    const DbFolderOptions *opts
);
void db_folder_result_free(DbFolderResult *result);

/* ABI v4: Unchanged-Line Fold Computation */
typedef struct {
    uint32_t id;
    uint32_t left_start;
    uint32_t left_end;
    uint32_t right_start;
    uint32_t right_end;
    uint32_t count;
} DbFoldPair;

typedef struct {
    const DbFoldPair *pairs;
    size_t            len;
} DbFoldPairsResult;

typedef struct {
    uint32_t id;
    uint32_t local_start;
    uint32_t local_end;
    uint32_t result_start;
    uint32_t result_end;
    uint32_t remote_start;
    uint32_t remote_end;
    uint32_t count;
} DbFoldTriple;

typedef struct {
    const DbFoldTriple *triples;
    size_t              len;
} DbFoldTriplesResult;

DbFoldPairsResult *db_compute_fold_pairs(
    const DbSimpleHunk *hunks,
    size_t hunks_len,
    uint32_t left_count,
    uint32_t right_count,
    uint32_t context,
    uint32_t min_lines
);
void db_fold_pairs_result_free(DbFoldPairsResult *result);

DbFoldTriplesResult *db_compute_fold_triples(
    const DbSimpleHunk *left_hunks,
    size_t left_hunks_len,
    const DbSimpleHunk *right_hunks,
    size_t right_hunks_len,
    uint32_t local_count,
    uint32_t result_count,
    uint32_t remote_count,
    uint32_t context,
    uint32_t min_lines
);
void db_fold_triples_result_free(DbFoldTriplesResult *result);

/* ABI v4: Unified Diff Parser */
typedef struct {
    uint32_t left_start;
    uint32_t left_count;
    uint32_t right_start;
    uint32_t right_count;
    DbSlice  heading;
    uint32_t left_lines_offset;
    uint32_t left_lines_len;
    uint32_t right_lines_offset;
    uint32_t right_lines_len;
    uint8_t  left_eol;
    uint8_t  right_eol;
    uint8_t  _pad[2];
} DbUnifiedHunk;

typedef struct {
    uint32_t kind;
    uint32_t status;
    DbSlice  old_path;
    DbSlice  new_path;
    DbSlice  old_mode;
    DbSlice  new_mode;
    DbSlice  binary_notice;
    uint32_t lines_offset;
    uint32_t lines_len;
    uint32_t hunks_offset;
    uint32_t hunks_len;
    uint8_t  binary;
    uint8_t  has_similarity;
    uint8_t  similarity;
    uint8_t  _pad;
} DbUnifiedBlock;

typedef struct {
    const DbUnifiedBlock *blocks;
    size_t                blocks_len;
    const DbUnifiedHunk  *hunks;
    size_t                hunks_len;
    const DbSlice        *lines;
    size_t                lines_len;
} DbUnifiedResult;

DbUnifiedResult *db_parse_unified_diff(const uint8_t *ptr, size_t len);
void db_unified_result_free(DbUnifiedResult *result);
]])
  cdef_installed = true
end

local KIND_NAMES = {
  [0] = "add",
  [1] = "delete",
  [2] = "change",
}

local function unpack_diff_result(lib, res)
  if res == nil then
    return nil, "diffbandit_ffi returned null"
  end

  local hunks = {}
  local hcount = tonumber(res.hunks_len)
  for i = 0, hcount - 1 do
    local ch = res.hunks[i]
    local h = {
      index = tonumber(ch.index),
      type = KIND_NAMES[tonumber(ch.kind)] or "change",
      left = { start = tonumber(ch.left_start), count = tonumber(ch.left_count) },
      right = { start = tonumber(ch.right_start), count = tonumber(ch.right_count) },
    }
    if ch.eol_change ~= 0 then
      h.eol_change = true
    end

    local sub_len = tonumber(ch.sub_hunks_len)
    if sub_len > 0 then
      local subs = {}
      local sub_off = tonumber(ch.sub_hunks_offset)
      for j = 0, sub_len - 1 do
        local s = res.sub_hunks[sub_off + j]
        subs[j + 1] = {
          type = KIND_NAMES[tonumber(s.kind)] or "change",
          left = { start = tonumber(s.left_start), count = tonumber(s.left_count) },
          right = { start = tonumber(s.right_start), count = tonumber(s.right_count) },
        }
      end
      h.sub_hunks = subs
      h.merged = true
    end

    if ch.has_inner_spans ~= 0 then
      local inner = { left = {}, right = {}, add_start = {} }
      local ls_off, ls_len = tonumber(ch.left_spans_offset), tonumber(ch.left_spans_len)
      for j = 0, ls_len - 1 do
        local e = res.left_spans[ls_off + j]
        local line = tonumber(e.line)
        local list = inner.left[line]
        if not list then
          list = {}
          inner.left[line] = list
        end
        list[#list + 1] = { tonumber(e.start), tonumber(e["end"]) }
      end
      local rs_off, rs_len = tonumber(ch.right_spans_offset), tonumber(ch.right_spans_len)
      for j = 0, rs_len - 1 do
        local e = res.right_spans[rs_off + j]
        local line = tonumber(e.line)
        local list = inner.right[line]
        if not list then
          list = {}
          inner.right[line] = list
        end
        list[#list + 1] = { tonumber(e.start), tonumber(e["end"]) }
      end
      local as_off, as_len = tonumber(ch.add_starts_offset), tonumber(ch.add_starts_len)
      for j = 0, as_len - 1 do
        local e = res.add_starts[as_off + j]
        inner.add_start[tonumber(e.line)] = tonumber(e.col)
      end
      h.inner_spans = inner
    end

    hunks[i + 1] = h
  end

  lib.db_diff_result_free(res)
  return hunks, nil
end

local function build_api(ffi, lib, abi)
  local api = { abi_version = abi or ABI_VERSION }

  local function pack_slices(lines)
    local n = #(lines or {})
    if n == 0 then
      return nil, 0
    end
    local arr = ffi.new("DbSlice[?]", n)
    for i = 1, n do
      local s = lines[i] or ""
      arr[i - 1].ptr = s
      arr[i - 1].len = #s
    end
    return arr, n
  end

  function api.compare_lines(left_lines, right_lines, opts)
    local s1, n1 = pack_slices(left_lines)
    local s2, n2 = pack_slices(right_lines)
    local iw = (opts and opts.ignore_whitespace) == true
    local res = lib.db_compare_lines(s1, n1, s2, n2, iw)
    if res == nil then
      return nil, "diffbandit_ffi returned null"
    end
    local out = {}
    for i = 0, tonumber(res.len) - 1 do
      local r = res.ranges[i]
      out[i + 1] = {
        start1 = tonumber(r.start1),
        end1 = tonumber(r.end1),
        start2 = tonumber(r.start2),
        end2 = tonumber(r.end2),
      }
    end
    lib.db_ranges_result_free(res)
    return out, nil
  end

  function api.compute_hunks(left_text, right_text, opts)
    left_text = left_text or ""
    right_text = right_text or ""
    local iw = (opts and opts.ignore_whitespace) == true
    local res = lib.db_compute_hunks(left_text, #left_text, right_text, #right_text, iw)
    return unpack_diff_result(lib, res)
  end

  function api.compute_hunks_from_lines(left_lines, right_lines, opts, eol)
    local s1, n1 = pack_slices(left_lines)
    local s2, n2 = pack_slices(right_lines)
    local iw = (opts and opts.ignore_whitespace) == true
    local eol_left = not eol or eol.left ~= false
    local eol_right = not eol or eol.right ~= false
    local res = lib.db_compute_hunks_from_lines(s1, n1, s2, n2, iw, eol_left, eol_right)
    return unpack_diff_result(lib, res)
  end

  function api.changed_spans(left_line, right_line)
    left_line = left_line or ""
    right_line = right_line or ""
    local res = lib.db_changed_spans(left_line, #left_line, right_line, #right_line)
    if res == nil then
      return nil
    end
    local left_spans = {}
    for i = 0, tonumber(res.left_len) - 1 do
      left_spans[i + 1] = { tonumber(res.left[i].start), tonumber(res.left[i]["end"]) }
    end
    local right_changes = {}
    for i = 0, tonumber(res.right_changes_len) - 1 do
      right_changes[i + 1] = {
        tonumber(res.right_changes[i].start),
        tonumber(res.right_changes[i]["end"]),
      }
    end
    local out = {
      left = left_spans,
      right_changes = right_changes,
      prefix_len = tonumber(res.prefix_len),
      right_len = tonumber(res.right_len),
      change_end = tonumber(res.change_end),
      add_start = res.has_add_start ~= 0 and tonumber(res.add_start) or nil,
    }
    lib.db_changed_spans_free(res)
    return out
  end

  function api.resolve_text(left, base, right, opts)
    left = left or ""
    base = base or ""
    right = right or ""
    local iw = not opts or opts.ignore_whitespace ~= false
    local res = lib.db_merge_resolve_text(left, #left, base, #base, right, #right, iw)
    if res == nil then
      return nil
    end
    local out = nil
    if res.resolved ~= 0 then
      out = ffi.string(res.ptr, res.len)
    end
    lib.db_resolve_result_free(res)
    return out
  end

  function api.srgb_to_display_p3(rgb)
    local c = ffi.new("DbRgb", { rgb[1], rgb[2], rgb[3], 0 })
    local out = lib.db_srgb_to_display_p3(c)
    return { tonumber(out.r), tonumber(out.g), tonumber(out.b) }
  end

  local function pack_ribbons(ribbons, palette)
    local KIND_CODE = { add = 0, delete = 1, change = 2, move = 3 }
    local n = #(ribbons or {})
    local arr = n > 0 and ffi.new("DbRibbon[?]", n) or nil
    local move_fill = palette and palette.move and palette.move.fill or nil
    for i = 1, n do
      local r = ribbons[i]
      arr[i - 1].kind = KIND_CODE[r.kind] or 2
      arr[i - 1].chunk = r.chunk or 0
      arr[i - 1].lt = r.lt
      arr[i - 1].lb = r.lb
      arr[i - 1].rt = r.rt
      arr[i - 1].rb = r.rb
      arr[i - 1].active = r.active and 1 or 0
      if r.alpha and r.alpha < 0.999 then
        arr[i - 1].alpha = math.max(1, math.min(255, math.floor(r.alpha * 255 + 0.5)))
      else
        arr[i - 1].alpha = 0
      end
      if r.kind == "move" and move_fill then
        arr[i - 1].custom_r = move_fill[1]
        arr[i - 1].custom_g = move_fill[2]
        arr[i - 1].custom_b = move_fill[3]
        arr[i - 1].has_custom_rgb = 1
      end
    end
    return arr, n
  end

  function api.render_ribbons_rgba(ribbons, spec)
    local p = spec.palette or {}
    local arr, n = pack_ribbons(ribbons, p)
    local il = spec.insertion_line or {}
    local cs = ffi.new("DbRenderSpec")
    cs.cols = spec.cols or 0
    cs.rows = spec.rows or 0
    cs.cell_w = spec.cell_w or 0
    cs.cell_h = spec.cell_h or 0
    cs.curve_x0 = spec.curve_x0 or -1.0
    cs.curve_w = spec.curve_w or 0.0
    cs.min_px = spec.min_px or 0.0
    cs.border_px = spec.border_px or 0.0
    cs.ins_thickness = il.thickness or 0.0
    cs.ins_offset = il.offset ~= nil and il.offset or -1.0
    local function set_color(dst, rgb)
      if rgb then
        dst.r, dst.g, dst.b = rgb[1], rgb[2], rgb[3]
      end
    end
    if p.add then
      set_color(cs.add_fill, p.add.fill)
      if p.add.border then
        set_color(cs.add_border, p.add.border)
        cs.has_add_border = 1
      end
    end
    if p.delete then
      set_color(cs.del_fill, p.delete.fill)
      if p.delete.border then
        set_color(cs.del_border, p.delete.border)
        cs.has_del_border = 1
      end
    end
    if p.change then
      set_color(cs.chg_fill, p.change.fill)
      if p.change.border then
        set_color(cs.chg_border, p.change.border)
        cs.has_chg_border = 1
      end
    end
    cs.display_p3 = spec.display_p3 and 1 or 0
    local res = lib.db_render_ribbons_rgba(arr, n, cs)
    if res == nil then
      return "", 0, 0
    end
    local bytes = ffi.string(res.ptr, res.len)
    local w, h = tonumber(res.width_px), tonumber(res.height_px)
    lib.db_bytes_result_free(res)
    return bytes, w, h
  end

  function api.zlib_compress(data)
    data = data or ""
    local res = lib.db_zlib_compress(data, #data)
    if res == nil then
      return nil
    end
    local out = ffi.string(res.ptr, res.len)
    lib.db_bytes_result_free(res)
    return out
  end

  local function set_rgb(dst, rgb)
    if rgb then
      dst.r, dst.g, dst.b = rgb[1], rgb[2], rgb[3]
    end
  end

  function api.render_ribbons_kitty(ribbons, spec, image_id, compress, tmux_wrap)
    local p = spec.palette or {}
    local arr, n = pack_ribbons(ribbons, p)
    local il = spec.insertion_line or {}
    local cs = ffi.new("DbRenderSpec")
    cs.cols = spec.cols or 0
    cs.rows = spec.rows or 0
    cs.cell_w = spec.cell_w or 0
    cs.cell_h = spec.cell_h or 0
    cs.curve_x0 = spec.curve_x0 or -1.0
    cs.curve_w = spec.curve_w or 0.0
    cs.min_px = spec.min_px or 0.0
    cs.border_px = spec.border_px or 0.0
    cs.ins_thickness = il.thickness or 0.0
    cs.ins_offset = il.offset ~= nil and il.offset or -1.0
    if p.add then
      set_rgb(cs.add_fill, p.add.fill)
      if p.add.border then
        set_rgb(cs.add_border, p.add.border)
        cs.has_add_border = 1
      end
    end
    if p.delete then
      set_rgb(cs.del_fill, p.delete.fill)
      if p.delete.border then
        set_rgb(cs.del_border, p.delete.border)
        cs.has_del_border = 1
      end
    end
    if p.change then
      set_rgb(cs.chg_fill, p.change.fill)
      if p.change.border then
        set_rgb(cs.chg_border, p.change.border)
        cs.has_chg_border = 1
      end
    end
    cs.display_p3 = spec.display_p3 and 1 or 0
    local res = lib.db_render_ribbons_kitty(
      arr,
      n,
      cs,
      image_id or 1,
      compress ~= false,
      tmux_wrap == true
    )
    if res == nil then
      return "", 0, 0
    end
    local wire = ffi.string(res.ptr, res.len)
    local w, h = tonumber(res.width_px), tonumber(res.height_px)
    lib.db_bytes_result_free(res)
    return wire, w, h
  end

  function api.render_minimap_rgba(marks, spec)
    local KIND_CODE = { add = 0, delete = 1, change = 2 }
    local n = #(marks or {})
    local arr = n > 0 and ffi.new("DbMinimapMark[?]", n) or nil
    for i = 1, n do
      local m = marks[i]
      arr[i - 1].kind = KIND_CODE[m.kind] or 2
      arr[i - 1].start_line = m.start_line or m.line or 1
      arr[i - 1].line_count = m.line_count or 1
      arr[i - 1].active = (m.active or m.current) and 1 or 0
    end
    local pal = spec.palette or {}
    local cs = ffi.new("DbMinimapSpec")
    cs.cols = spec.cols or 1
    cs.rows = spec.rows or 1
    cs.cell_w = spec.cell_w or 10
    cs.cell_h = spec.cell_h or 20
    cs.total_lines = math.max(1, spec.total_lines or 1)
    cs.cursor_line = spec.cursor_line or 0
    cs.viewport_top = spec.viewport_top or 1.0
    cs.viewport_lines = spec.viewport_lines or 1.0
    if pal.track_bg then
      set_rgb(cs.track_bg, pal.track_bg)
      cs.has_track_bg = 1
    end
    set_rgb(cs.add, pal.add)
    set_rgb(cs.delete_, pal.delete)
    set_rgb(cs.change, pal.change)
    set_rgb(cs.active_border, pal.active_border)
    set_rgb(cs.viewport_fill, pal.viewport_fill)
    set_rgb(cs.viewport_border, pal.viewport_border)
    set_rgb(cs.cursor, pal.cursor)
    cs.display_p3 = spec.display_p3 and 1 or 0
    local res = lib.db_render_minimap_rgba(arr, n, cs)
    if res == nil then
      return "", 0, 0
    end
    local bytes = ffi.string(res.ptr, res.len)
    local w, h = tonumber(res.width_px), tonumber(res.height_px)
    lib.db_bytes_result_free(res)
    return bytes, w, h
  end

  function api.minimap_line_for_pixel_y(py, height_px, total_lines)
    return tonumber(lib.db_minimap_line_for_pixel_y(py or 0, height_px or 1, total_lines or 1))
  end

  local function pack_graph_commits(commits)
    local n = #(commits or {})
    if n == 0 then
      return nil, 0, nil
    end
    local arr = ffi.new("DbGraphCommit[?]", n)
    -- Keep parent arrays and strings alive for the duration of the FFI call.
    local keep = {}
    for i = 1, n do
      local c = commits[i]
      local h = c.hash or ""
      keep[#keep + 1] = h
      arr[i - 1].hash.ptr = h
      arr[i - 1].hash.len = #h
      local parents = c.parents or {}
      local pn = #parents
      if pn > 0 then
        local parr = ffi.new("DbSlice[?]", pn)
        for j = 1, pn do
          local p = parents[j] or ""
          keep[#keep + 1] = p
          parr[j - 1].ptr = p
          parr[j - 1].len = #p
        end
        keep[#keep + 1] = parr
        arr[i - 1].parents = parr
        arr[i - 1].parents_len = pn
      else
        arr[i - 1].parents = nil
        arr[i - 1].parents_len = 0
      end
      local is_head = c.is_head == true
      if not is_head and type(c.refs) == "table" then
        for _, r in ipairs(c.refs) do
          if r == "HEAD" or (type(r) == "string" and r:match("^HEAD %-> ")) then
            is_head = true
            break
          end
        end
      end
      arr[i - 1].is_head = is_head and 1 or 0
    end
    return arr, n, keep
  end

  function api.render_graph_rgba(commits, spec)
    local arr, n, _keep = pack_graph_commits(commits)
    if n == 0 then
      return "", 0, 0
    end
    local pal = spec.palette or {}
    local cs = ffi.new("DbGraphRenderSpec")
    cs.cols = spec.cols or 4
    cs.rows = spec.rows or 1
    cs.cell_w = spec.cell_w or 10
    cs.cell_h = spec.cell_h or 20
    cs.start_row = spec.start_row or 0
    cs.selected_row = spec.selected_row ~= nil and spec.selected_row or 0xFFFFFFFF
    set_rgb(cs.bg, pal.bg)
    set_rgb(cs.selected_bg, pal.selected_bg)
    set_rgb(cs.head_core, pal.head_core)
    local lanes = pal.lane_colors or {}
    for i = 0, 7 do
      set_rgb(cs.lane_colors[i], lanes[i + 1])
    end
    cs.display_p3 = spec.display_p3 and 1 or 0
    local res = lib.db_render_graph_rgba(arr, n, cs)
    if res == nil then
      return "", 0, 0
    end
    local bytes = ffi.string(res.ptr, res.len)
    local w, h = tonumber(res.width_px), tonumber(res.height_px)
    lib.db_bytes_result_free(res)
    return bytes, w, h
  end

  function api.render_graph_cells(commits, cols)
    local arr, n, _keep = pack_graph_commits(commits)
    if n == 0 then
      return { max_lanes = 1, rows = {} }
    end
    local res = lib.db_render_graph_cells(arr, n, cols or 0)
    if res == nil then
      return nil
    end
    local rows = {}
    local count = tonumber(res.rows_len)
    for i = 0, count - 1 do
      local r = res.rows[i]
      local text = ffi.string(r.text_ptr, r.text_len)
      local c_len = tonumber(r.cell_colors_len)
      local colors = {}
      for j = 0, c_len - 1 do
        colors[j + 1] = tonumber(r.cell_colors[j])
      end
      rows[i + 1] = {
        text = text,
        cell_colors = colors,
        lane = tonumber(r.lane),
        color = tonumber(r.color),
        is_head = r.is_head ~= 0,
        is_merge = r.is_merge ~= 0,
      }
    end
    local out = {
      max_lanes = tonumber(res.max_lanes),
      rows = rows,
    }
    lib.db_graph_cells_result_free(res)
    return out
  end

  function api.pressure_core_width(hunks, min_width, max_width, viewport_rows)
    local KIND_CODE = { add = 0, delete = 1, change = 2 }
    local n = #(hunks or {})
    local arr = n > 0 and ffi.new("DbSimpleHunk[?]", n) or nil
    for i = 1, n do
      local h = hunks[i]
      arr[i - 1].index = h.index or i
      arr[i - 1].kind = KIND_CODE[h.type or h.kind] or 2
      arr[i - 1].left_start = (h.left and h.left.start) or 0
      arr[i - 1].left_count = (h.left and h.left.count) or 0
      arr[i - 1].right_start = (h.right and h.right.start) or 0
      arr[i - 1].right_count = (h.right and h.right.count) or 0
    end
    return tonumber(lib.db_pressure_core_width(
      arr,
      n,
      min_width or 3,
      max_width or 24,
      viewport_rows or 0
    ))
  end

  if (abi or 0) >= 3 then
    local IMG_FORMAT_CODES = {
      unknown = 0, png = 1, jpeg = 2, jpg = 2, webp = 3, gif = 4,
      bmp = 5, ico = 6, tiff = 7, tif = 7, qoi = 8, tga = 9,
      avif = 10, svg = 11, raw_rgba = 12,
    }
    local IMG_FORMAT_NAMES = {
      [0] = "unknown", [1] = "png", [2] = "jpeg", [3] = "webp", [4] = "gif",
      [5] = "bmp", [6] = "ico", [7] = "tiff", [8] = "qoi", [9] = "tga",
      [10] = "avif", [11] = "svg", [12] = "raw_rgba",
    }
    local MODE_CODES = { ["side-by-side"] = 0, side = 0, swipe = 1, onion = 2, diff = 3, subtract = 4 }
    local BACKDROP_CODES = { ["checker-dark"] = 0, ["checker-light"] = 1, black = 2, white = 3, theme = 4 }
    local ANCHOR_CODES = { ["top-left"] = 0, center = 1, scale = 2 }

    local function wrap_image(ptr)
      if ptr == nil then
        return nil
      end
      local gc_ptr = ffi.gc(ptr, lib.db_image_free)
      local info = lib.db_image_info(gc_ptr)
      local handle = {
        _native_ptr = gc_ptr,
        width = tonumber(info.width),
        height = tonumber(info.height),
        orig_width = tonumber(info.orig_width),
        orig_height = tonumber(info.orig_height),
        format = IMG_FORMAT_NAMES[tonumber(info.format)] or "unknown",
        has_alpha = info.has_alpha ~= 0,
        byte_size = tonumber(info.width) * tonumber(info.height) * 4,
      }
      function handle:pixel_at(x, y)
        if not self._native_ptr then
          return 0, 0, 0, 0
        end
        local px = lib.db_image_pixel_at(self._native_ptr, x or 0, y or 0)
        return tonumber(px.r), tonumber(px.g), tonumber(px.b), tonumber(px.a)
      end
      function handle:free()
        if self._native_ptr then
          local p = self._native_ptr
          self._native_ptr = nil
          ffi.gc(p, nil)
          lib.db_image_free(p)
        end
      end
      return handle
    end

    function api.image_decode_bytes(bytes, format_hint, max_dim)
      if type(bytes) ~= "string" or #bytes == 0 then
        return nil
      end
      local code = type(format_hint) == "number" and format_hint
        or IMG_FORMAT_CODES[(tostring(format_hint or "")):lower()] or 0
      return wrap_image(lib.db_image_decode_bytes(bytes, #bytes, code, max_dim or 0))
    end

    function api.image_decode_file(path, max_dim)
      if type(path) ~= "string" or #path == 0 then
        return nil
      end
      return wrap_image(lib.db_image_decode_file(path, #path, max_dim or 0))
    end

    function api.image_from_rgba(rgba_ptr, rgba_len, width, height, opts)
      opts = opts or {}
      if not rgba_ptr or (rgba_len or 0) <= 0 then
        return nil
      end
      local code = type(opts.format) == "number" and opts.format
        or IMG_FORMAT_CODES[(tostring(opts.format or "")):lower()] or 12
      return wrap_image(lib.db_image_from_rgba(
        rgba_ptr,
        rgba_len,
        width or 0,
        height or 0,
        opts.orig_width or width or 0,
        opts.orig_height or height or 0,
        code,
        opts.has_alpha ~= false
      ))
    end

    function api.image_analyze_diff(left, right, spec)
      spec = spec or {}
      local ds = ffi.new("DbImageDiffSpec")
      ds.threshold = tonumber(spec.threshold) or 0.05
      ds.ignore_antialiasing = spec.ignore_antialiasing ~= false and 1 or 0
      ds.anchor = ANCHOR_CODES[spec.anchor or "top-left"] or 0
      ds.cluster_radius_px = tonumber(spec.cluster_radius_px) or 12
      ds.max_regions = tonumber(spec.max_regions) or 64
      local lp = left and left._native_ptr or nil
      local rp = right and right._native_ptr or nil
      local ptr = lib.db_image_analyze_diff(lp, rp, ds)
      if ptr == nil then
        return nil
      end
      local gc_ptr = ffi.gc(ptr, lib.db_image_diff_free)
      local sum = lib.db_image_diff_summary(gc_ptr)
      local regions = {}
      for i = 0, tonumber(sum.regions_len) - 1 do
        local r = sum.regions[i]
        regions[i + 1] = {
          x = tonumber(r.x),
          y = tonumber(r.y),
          w = tonumber(r.w),
          h = tonumber(r.h),
          changed_pixels = tonumber(r.changed_pixels),
          max_delta = tonumber(r.max_delta),
        }
      end
      local res = {
        _native_ptr = gc_ptr,
        changed_pixels = tonumber(sum.changed_pixels),
        total_pixels = tonumber(sum.total_pixels),
        changed_ratio = tonumber(sum.changed_ratio),
        mae = tonumber(sum.mae),
        psnr = tonumber(sum.psnr),
        canvas_w = tonumber(sum.canvas_w),
        canvas_h = tonumber(sum.canvas_h),
        size_mismatch = sum.size_mismatch ~= 0,
        identical = sum.identical ~= 0,
        regions = regions,
      }
      function res:free()
        if self._native_ptr then
          local p = self._native_ptr
          self._native_ptr = nil
          ffi.gc(p, nil)
          lib.db_image_diff_free(p)
        end
      end
      return res
    end

    local function fill_compose_spec(spec)
      local cs = ffi.new("DbImageComposeSpec")
      cs.cols = spec.cols or 1
      cs.rows = spec.rows or 1
      cs.cell_w = spec.cell_w or 10
      cs.cell_h = spec.cell_h or 20
      cs.mode = MODE_CODES[spec.mode or "side-by-side"] or 0
      cs.split_pos = tonumber(spec.split_pos) or 0.5
      cs.swipe_vertical = spec.swipe_vertical and 1 or 0
      cs.flicker_side = tonumber(spec.flicker_side) or 0
      cs.diff_style = (spec.diff_style == "heatmap") and 1 or 0
      cs.backdrop = BACKDROP_CODES[spec.backdrop or "checker-dark"] or 0
      cs.onion_alpha = tonumber(spec.onion_alpha) or 0.5
      cs.subtract_gain = tonumber(spec.subtract_gain) or 4.0
      cs.anchor = ANCHOR_CODES[spec.anchor or "top-left"] or 0
      cs.show_boxes = spec.show_boxes and 1 or 0
      cs.show_loupe = spec.show_loupe and 1 or 0
      cs.display_p3 = spec.display_p3 and 1 or 0
      cs.zoom = tonumber(spec.zoom) or 0.0
      cs.pan_x = tonumber(spec.pan_x) or 0.5
      cs.pan_y = tonumber(spec.pan_y) or 0.5
      cs.active_region = spec.active_region and (spec.active_region - 1) or 0xFFFFFFFF
      cs.loupe_x = tonumber(spec.loupe_x) or 0
      cs.loupe_y = tonumber(spec.loupe_y) or 0
      local pal = spec.palette or {}
      set_rgb(cs.theme_bg, pal.theme_bg)
      set_rgb(cs.divider_color, pal.divider_color)
      set_rgb(cs.add_color, pal.add_color)
      set_rgb(cs.delete_color, pal.delete_color)
      set_rgb(cs.change_color, pal.change_color)
      set_rgb(cs.active_box_color, pal.active_box_color)
      set_rgb(cs.inactive_box_color, pal.inactive_box_color)
      set_rgb(cs.loupe_color, pal.loupe_color)
      return cs
    end

    function api.image_compose_rgba(left, right, diff, spec)
      local cs = fill_compose_spec(spec or {})
      local res = lib.db_image_compose_rgba(
        left and left._native_ptr or nil,
        right and right._native_ptr or nil,
        diff and diff._native_ptr or nil,
        cs
      )
      if res == nil then
        return "", 0, 0
      end
      local bytes = ffi.string(res.ptr, res.len)
      local w, h = tonumber(res.width_px), tonumber(res.height_px)
      lib.db_bytes_result_free(res)
      return bytes, w, h
    end

    function api.image_compose_kitty(left, right, diff, spec, image_id, compress, tmux_wrap)
      local cs = fill_compose_spec(spec or {})
      local res = lib.db_image_compose_kitty(
        left and left._native_ptr or nil,
        right and right._native_ptr or nil,
        diff and diff._native_ptr or nil,
        cs,
        image_id or 1,
        compress ~= false,
        tmux_wrap == true
      )
      if res == nil then
        return "", 0, 0
      end
      local wire = ffi.string(res.ptr, res.len)
      local w, h = tonumber(res.width_px), tonumber(res.height_px)
      lib.db_bytes_result_free(res)
      return wire, w, h
    end
  end

  if (abi or 0) >= 4 then
    function api.detect_moved_blocks(left_text, right_text, ignore_whitespace, opts)
      left_text = left_text or ""
      right_text = right_text or ""
      opts = opts or {}
      local cs = ffi.new("DbMoveOptions")
      cs.min_lines = math.max(2, tonumber(opts.min_lines) or 3)
      cs.min_non_trivial = math.max(1, tonumber(opts.min_non_trivial) or 2)
      cs.ignore_indent = opts.ignore_indent ~= false and 1 or 0
      cs.detect_fuzzy = (opts.detect_fuzzy ~= false and opts.fuzzy ~= false) and 1 or 0
      cs.fuzzy_threshold = tonumber(opts.fuzzy_threshold) or 0.80
      local res = lib.db_detect_moved_blocks(
        left_text,
        #left_text,
        right_text,
        #right_text,
        ignore_whitespace == true,
        cs
      )
      if res == nil then
        return nil
      end
      local out = {}
      local count = tonumber(res.moves_len)
      for i = 0, count - 1 do
        local m = res.moves[i]
        local inner = nil
        local ls_len = tonumber(m.left_spans_len)
        local rs_len = tonumber(m.right_spans_len)
        if ls_len > 0 or rs_len > 0 then
          local ls_map, rs_map = {}, {}
          local ls_off = tonumber(m.left_spans_offset)
          for j = 0, ls_len - 1 do
            local e = res.left_spans[ls_off + j]
            local ln = tonumber(e.line)
            ls_map[ln] = ls_map[ln] or {}
            ls_map[ln][#ls_map[ln] + 1] = { tonumber(e.start), tonumber(e["end"]) }
          end
          local rs_off = tonumber(m.right_spans_offset)
          for j = 0, rs_len - 1 do
            local e = res.right_spans[rs_off + j]
            local ln = tonumber(e.line)
            rs_map[ln] = rs_map[ln] or {}
            rs_map[ln][#rs_map[ln] + 1] = { tonumber(e.start), tonumber(e["end"]) }
          end
          inner = { left = ls_map, right = rs_map }
        end
        out[i + 1] = {
          id = tonumber(m.id),
          left_hunk = tonumber(m.left_hunk),
          right_hunk = tonumber(m.right_hunk),
          left = { start = tonumber(m.left_start), count = tonumber(m.left_count) },
          right = { start = tonumber(m.right_start), count = tonumber(m.right_count) },
          exact = m.exact ~= 0,
          indent_only = m.indent_only ~= 0,
          similarity = tonumber(m.similarity),
          edit_count = tonumber(m.edit_count),
          inner_spans = inner,
        }
      end
      lib.db_moves_result_free(res)
      return out
    end

    function api.project_structured(path, left_text, right_text)
      path = path or ""
      left_text = left_text or ""
      right_text = right_text or ""
      local res = lib.db_project_structured(
        path,
        #path,
        left_text,
        #left_text,
        right_text,
        #right_text
      )
      if res == nil then
        return nil
      end
      local out = {
        left_text = ffi.string(res.left_ptr, res.left_len),
        right_text = ffi.string(res.right_ptr, res.right_len),
        summary = ffi.string(res.summary_ptr, res.summary_len),
        format_code = tonumber(res.format_code),
        reordered_hidden = tonumber(res.reordered_hidden),
        default_smart = res.default_smart ~= 0,
      }
      lib.db_structured_result_free(res)
      return out
    end

    local function has_sym(name)
      local ok = pcall(function()
        return lib[name]
      end)
      return ok
    end

    local function read_slice(s)
      if s.len == 0 or s.ptr == nil then
        return nil
      end
      return ffi.string(s.ptr, s.len)
    end

    if has_sym("db_is_binary") and has_sym("db_hex_dump") then
      function api.is_binary(text)
        if not text or #text == 0 then
          return false
        end
        return lib.db_is_binary(text, #text)
      end

      function api.hex_dump(text, opts)
        text = text or ""
        opts = opts or {}
        local co = ffi.new("DbHexOptions")
        co.bytes_per_row = tonumber(opts.bytes_per_row) or 16
        if opts.max_bytes == nil then
          co.max_bytes = 0xFFFFFFFFFFFFFFFFULL
        else
          co.max_bytes = tonumber(opts.max_bytes) or 0
        end
        co.total_bytes = tonumber(opts.total_bytes) or 0
        co.show_ascii = opts.show_ascii == false and 0 or 1
        co.show_offsets = opts.show_offsets == false and 0 or 1
        local res = lib.db_hex_dump(text, #text, co)
        if res == nil then
          return nil
        end
        local lines = {}
        local lcount = tonumber(res.lines_len)
        for i = 0, lcount - 1 do
          local s = res.lines[i]
          lines[i + 1] = s.len > 0 and ffi.string(s.ptr, s.len) or ""
        end
        local out = {
          lines = lines,
          text = res.text_len > 0 and ffi.string(res.text_ptr, res.text_len) or "",
          total_bytes = tonumber(res.total_bytes),
          visible_bytes = tonumber(res.visible_bytes),
          truncated = res.truncated ~= 0,
        }
        if opts.show_offsets ~= false then
          local nums = {}
          local ncount = tonumber(res.display_numbers_len)
          for i = 0, ncount - 1 do
            local s = res.display_numbers[i]
            nums[i + 1] = s.len > 0 and ffi.string(s.ptr, s.len) or ""
          end
          out.display_numbers = nums
          out.display_number_width = tonumber(res.display_number_width)
        end
        lib.db_hex_dump_free(res)
        return out
      end
    end

    if has_sym("db_folder_compare") then
      local FOLDER_KINDS = { [0] = "file", [1] = "directory", [2] = "link", [3] = "unknown" }
      local FOLDER_STATUSES = {
        [0] = "same",
        [1] = "pending",
        [2] = "different",
        [3] = "type_mismatch",
        [4] = "left_only",
        [5] = "right_only",
        [6] = "error",
      }

      local function unpack_folder_side(side, rel)
        if side.present == 0 then
          return nil
        end
        local kind = FOLDER_KINDS[tonumber(side.kind)] or "unknown"
        local err = side.has_error ~= 0 and read_slice(side.error) or nil
        return {
          rel = rel,
          path = read_slice(side.path) or "",
          kind = kind,
          link_target = side.has_link_target ~= 0 and read_slice(side.link_target) or nil,
          error = err,
          stat = {
            type = kind,
            size = tonumber(side.size),
            mtime = {
              sec = tonumber(side.mtime_secs),
              nsec = tonumber(side.mtime_nanos),
            },
          },
        }
      end

      function api.folder_compare(left_root, right_root, opts)
        left_root = left_root or ""
        right_root = right_root or ""
        opts = opts or {}
        local co = ffi.new("DbFolderOptions")
        local inc_arr, inc_len = pack_slices(opts.include)
        local exc_arr, exc_len = pack_slices(opts.exclude)
        co.include = inc_arr
        co.include_len = inc_len
        co.exclude = exc_arr
        co.exclude_len = exc_len
        co.compare_contents = opts.compare_contents == false and 0 or 1

        local res = lib.db_folder_compare(left_root, #left_root, right_root, #right_root, co)
        if res == nil then
          return nil, "db_folder_compare returned null"
        end
        if res.ok == 0 then
          local err = read_slice(res.error) or "folder compare failed"
          lib.db_folder_result_free(res)
          return nil, err
        end
        local rows = {}
        local by_rel = {}
        local left_entries = {}
        local right_entries = {}
        local rcount = tonumber(res.rows_len)
        for i = 0, rcount - 1 do
          local r = res.rows[i]
          local rel = read_slice(r.rel) or ""
          local left = unpack_folder_side(r.left, rel)
          local right = unpack_folder_side(r.right, rel)
          if left then
            left_entries[rel] = left
          end
          if right then
            right_entries[rel] = right
          end
          local row = {
            rel = rel,
            name = read_slice(r.name) or "",
            depth = tonumber(r.depth),
            parent = read_slice(r.parent),
            left = left,
            right = right,
            kind = FOLDER_KINDS[tonumber(r.kind)] or "unknown",
            direct_status = FOLDER_STATUSES[tonumber(r.direct_status)] or "same",
            status = FOLDER_STATUSES[tonumber(r.status)] or "same",
            diff_count = tonumber(r.diff_count),
            pending_count = tonumber(r.pending_count),
            child_count = tonumber(r.child_count),
            sibling_last = r.sibling_last ~= 0,
          }
          rows[i + 1] = row
          by_rel[rel] = row
        end
        local out = {
          rows = rows,
          by_rel = by_rel,
          left_entries = left_entries,
          right_entries = right_entries,
          left_file_count = tonumber(res.left_file_count),
          right_file_count = tonumber(res.right_file_count),
        }
        lib.db_folder_result_free(res)
        return out, nil
      end
    end

    if has_sym("db_compute_fold_pairs") and has_sym("db_compute_fold_triples") then
      local function pack_simple_hunks(hunks, swap_sides)
        local KIND_CODE = { add = 0, delete = 1, change = 2 }
        local n = #(hunks or {})
        local arr = n > 0 and ffi.new("DbSimpleHunk[?]", n) or nil
        for i = 1, n do
          local h = hunks[i]
          local l = h.left or {}
          local r = h.right or {}
          local k = h.type or h.kind
          if swap_sides then
            l, r = r, l
            if k == "add" then
              k = "delete"
            elseif k == "delete" then
              k = "add"
            end
          end
          arr[i - 1].index = h.index or i
          arr[i - 1].kind = KIND_CODE[k] or 2
          arr[i - 1].left_start = l.start or 0
          arr[i - 1].left_count = l.count or 0
          arr[i - 1].right_start = r.start or 0
          arr[i - 1].right_count = r.count or 0
        end
        return arr, n
      end

      function api.compute_fold_pairs(hunks, left_count, right_count, opts)
        opts = opts or {}
        local arr, n = pack_simple_hunks(hunks, false)
        local context = math.max(0, math.floor(tonumber(opts.context) or 3))
        local min_lines = math.max(2, math.floor(tonumber(opts.min_lines) or 3))
        local res = lib.db_compute_fold_pairs(arr, n, left_count or 0, right_count or 0, context, min_lines)
        if res == nil then
          return nil
        end
        local out = {}
        local count = tonumber(res.len)
        for i = 0, count - 1 do
          local p = res.pairs[i]
          out[i + 1] = {
            id = tonumber(p.id),
            left = { start = tonumber(p.left_start), finish = tonumber(p.left_end) },
            right = { start = tonumber(p.right_start), finish = tonumber(p.right_end) },
            count = tonumber(p.count),
          }
        end
        lib.db_fold_pairs_result_free(res)
        return out
      end

      function api.compute_fold_triples(local_hunks, remote_hunks, local_count, result_count, remote_count, opts)
        opts = opts or {}
        -- `local_result_view` maps left=local, right=result (matches Rust).
        -- `result_remote_view` in Lua maps left=remote, right=result -> swap to RESULT(left) vs REMOTE(right).
        local larr, ln = pack_simple_hunks(local_hunks, false)
        local rarr, rn = pack_simple_hunks(remote_hunks, true)
        local context = math.max(0, math.floor(tonumber(opts.context) or 3))
        local min_lines = math.max(2, math.floor(tonumber(opts.min_lines) or 3))
        local res = lib.db_compute_fold_triples(
          larr,
          ln,
          rarr,
          rn,
          local_count or 0,
          result_count or 0,
          remote_count or 0,
          context,
          min_lines
        )
        if res == nil then
          return nil
        end
        local out = {}
        local count = tonumber(res.len)
        for i = 0, count - 1 do
          local t = res.triples[i]
          out[i + 1] = {
            id = tonumber(t.id),
            ["local"] = { start = tonumber(t.local_start), finish = tonumber(t.local_end) },
            result = { start = tonumber(t.result_start), finish = tonumber(t.result_end) },
            remote = { start = tonumber(t.remote_start), finish = tonumber(t.remote_end) },
            count = tonumber(t.count),
          }
        end
        lib.db_fold_triples_result_free(res)
        return out
      end
    end

    if has_sym("db_parse_unified_diff") then
      local UNIFIED_STATUS = {
        [0] = "modified",
        [1] = "added",
        [2] = "deleted",
        [3] = "renamed",
        [4] = "copied",
      }

      function api.parse_unified_diff(input)
        input = input or ""
        local res = lib.db_parse_unified_diff(input, #input)
        if res == nil then
          return nil
        end
        local function read_lines(off, len)
          local out = {}
          for j = 0, len - 1 do
            local s = res.lines[off + j]
            out[j + 1] = s.len > 0 and ffi.string(s.ptr, s.len) or ""
          end
          return out
        end
        local blocks = {}
        local bcount = tonumber(res.blocks_len)
        for i = 0, bcount - 1 do
          local b = res.blocks[i]
          local k = tonumber(b.kind)
          if k == 0 then
            blocks[i + 1] = {
              kind = "preamble",
              lines = read_lines(tonumber(b.lines_offset), tonumber(b.lines_len)),
            }
          elseif k == 2 then
            blocks[i + 1] = {
              kind = "raw_file",
              header = read_slice(b.old_path) or "",
              path = read_slice(b.new_path) or "",
              lines = read_lines(tonumber(b.lines_offset), tonumber(b.lines_len)),
            }
          else
            local hunks = {}
            local hoff = tonumber(b.hunks_offset)
            local hlen = tonumber(b.hunks_len)
            for j = 0, hlen - 1 do
              local h = res.hunks[hoff + j]
              hunks[j + 1] = {
                left_start = tonumber(h.left_start),
                left_count = tonumber(h.left_count),
                right_start = tonumber(h.right_start),
                right_count = tonumber(h.right_count),
                heading = read_slice(h.heading),
                left_lines = read_lines(tonumber(h.left_lines_offset), tonumber(h.left_lines_len)),
                right_lines = read_lines(tonumber(h.right_lines_offset), tonumber(h.right_lines_len)),
                left_eol = h.left_eol ~= 0,
                right_eol = h.right_eol ~= 0,
              }
            end
            blocks[i + 1] = {
              kind = "file",
              old_path = read_slice(b.old_path),
              new_path = read_slice(b.new_path),
              status = UNIFIED_STATUS[tonumber(b.status)] or "modified",
              old_mode = read_slice(b.old_mode),
              new_mode = read_slice(b.new_mode),
              similarity = b.has_similarity ~= 0 and tonumber(b.similarity) or nil,
              binary = b.binary ~= 0,
              binary_notice = read_slice(b.binary_notice),
              meta = {},
              hunks = hunks,
            }
          end
        end
        lib.db_unified_result_free(res)
        return blocks
      end
    end
  end

  return api
end

local function candidate_paths()
  local list = {}
  local function add(p)
    if type(p) == "string" and p ~= "" then
      list[#list + 1] = p
    end
  end
  add(vim.env.DIFFBANDIT_FFI_LIB)
  add(vim.g.diffbandit_ffi_lib)

  local fname = lib_filename()
  local root = plugin_root()
  if root then
    add(root .. "/lib/" .. fname)
  end
  local data_dir = vim.fn.stdpath("data")
  if type(data_dir) == "string" and data_dir ~= "" then
    add(data_dir .. "/diffbandit/lib/" .. fname)
  end
  if root then
    add(root .. "/target/release/" .. fname)
    add(vim.fn.fnamemodify(root .. "/../diffbandit/target/release/" .. fname, ":p"))
  end
  return list
end

local function try_load()
  if disabled() then
    return nil, nil
  end
  local ok_ffi, ffi = pcall(require, "ffi")
  if not ok_ffi then
    return nil, nil
  end
  install_cdef(ffi)

  local uv = vim.uv or vim.loop
  for _, path in ipairs(candidate_paths()) do
    if uv.fs_stat(path) then
      local ok_lib, lib = pcall(ffi.load, path)
      if ok_lib and lib then
        local ok_abi, abi = pcall(function()
          return tonumber(lib.db_abi_version())
        end)
        if ok_abi and abi >= MIN_ABI_VERSION and abi <= ABI_VERSION then
          return build_api(ffi, lib, abi), path, abi
        end
      end
    end
  end

  local ok_sys, lib = pcall(ffi.load, "diffbandit_ffi")
  if ok_sys and lib then
    local ok_abi, abi = pcall(function()
      return tonumber(lib.db_abi_version())
    end)
    if ok_abi and abi >= MIN_ABI_VERSION and abi <= ABI_VERSION then
      return build_api(ffi, lib, abi), "diffbandit_ffi", abi
    end
  end
  return nil, nil, nil
end

--- Return the loaded native FFI API table, or nil when unavailable/disabled.
function M.get()
  if not cached_loaded then
    cached_api, cached_path, cached_abi = try_load()
    cached_loaded = true
  end
  return cached_api
end

function M.available()
  return M.get() ~= nil
end

function M.path()
  M.get()
  return cached_path
end

function M.backend()
  return M.available() and "rust" or "lua"
end

--- Force re-probing (useful in tests toggling `vim.g.diffbandit_native`).
function M.reset()
  cached_loaded = false
  cached_api = nil
  cached_path = nil
  cached_abi = nil
end

--- Download (or build with `{ from_source = true }`) and install `libdiffbandit_ffi`.
function M.install(opts)
  return require("diffbandit.native_install").install(opts)
end

--- Remove any managed `libdiffbandit_ffi` binary and fall back to pure Lua.
function M.uninstall(opts)
  return require("diffbandit.native_install").uninstall(opts)
end

--- Return structured status for the native FFI backend and installer defaults.
function M.status()
  local installer = require("diffbandit.native_install")
  local target_info, target_err = installer.detect_target()
  local available = M.available()
  return {
    backend = available and "rust" or "lua",
    available = available,
    disabled = disabled(),
    path = cached_path,
    abi_version = cached_abi or ABI_VERSION,
    image_native = cached_api ~= nil and cached_api.image_decode_bytes ~= nil,
    moved_native = cached_api ~= nil and cached_api.detect_moved_blocks ~= nil,
    structured_native = cached_api ~= nil and cached_api.project_structured ~= nil,
    hex_native = cached_api ~= nil and cached_api.hex_dump ~= nil,
    folder_native = cached_api ~= nil and cached_api.folder_compare ~= nil,
    fold_native = cached_api ~= nil and cached_api.compute_fold_pairs ~= nil,
    unified_native = cached_api ~= nil and cached_api.parse_unified_diff ~= nil,
    default_version = installer.DEFAULT_VERSION,
    target = target_info and target_info.target or nil,
    target_err = target_err,
  }
end

return M
