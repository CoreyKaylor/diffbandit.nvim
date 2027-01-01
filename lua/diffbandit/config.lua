local M = {}

local defaults = {
  -- Warn once per session when invoking deprecated :DiffBandit* commands.
  deprecation_warnings = true,
  -- Follow files and the repository as they change outside Neovim, in diffs and
  -- the commit panel. Buffers with unsaved edits are never re-read.
  live_reload = {
    enabled = false,
    -- Quiet time after a file event before checking what changed.
    debounce_ms = 100,
    -- Extra check where file events cannot cover the whole repository (Linux)
    -- or are unavailable. 0 disables it.
    fallback_interval_ms = 5000,
  },
  diff = {
    ignore_whitespace = false,
    -- Within-file moved-block detection (exact, indent-normalized, and
    -- fuzzy move-with-minor-edits highlighting only the tweaked tokens).
    moved_blocks = {
      enabled = true,
      min_lines = 3,
      min_non_trivial = 2,
      ignore_indent = true,
      fuzzy = true,
      fuzzy_threshold = 0.80,
      inactive_ribbon_alpha = 0.24,
      jump_key = "gm",
      align_key = "gM",
      toggle_key = "gzm",
    },
    -- Structured data & lockfile Smart View <-> Raw Diff (`x` toggle).
    -- Lockfiles default to Smart Dependency Delta View ("auto");
    -- JSON/JSONC/TOML/YAML/CSV/TSV default to raw editable diff ("manual").
    structured = {
      lockfiles = "auto",
      data = "manual",
      max_bytes = 10 * 1024 * 1024,
      toggle_key = "x",
    },
  },
  ui = {
    -- Fixed core by default: min == max. Raise connector_max_width to allow
    -- once-per-document pressure expansion (legacy behaviour).
    connector_width = 9,
    connector_max_width = 9,
    -- When true, paint wedges as Powerline extra symbols (U+E0B8–E0BE) so
    -- xterm.js/VHS fills the cell. Demo/recording only — normal use keeps
    -- Unicode geometric wedges (U+25E2–25E5). Also: vim.g.diffbandit_cell_wedges
    -- or DIFFBANDIT_CELL_WEDGES=1.
    cell_wedges = false,
    right_number_padding = 2,
    scroll_debounce_ms = 16,
    -- Scrolling one source pane scrolls the other through the diff: together
    -- across unchanged text, holding at the origin of an added or deleted
    -- block. false scrolls each pane on its own.
    scroll_lock = true,
    -- Scrolling one source pane sideways (zl, zh, the cursor past the edge)
    -- shows the same columns in the other. false scrolls each on its own.
    horizontal_scroll_lock = true,
    -- Fold unchanged lines outside hunks (compact mode) in diff and merge views.
    fold = {
      -- Fold unchanged lines by default when opening diffs/merges.
      enabled = false,
      -- Unchanged context lines kept above and below each hunk.
      context = 3,
      -- Minimum consecutive foldable lines required to collapse into a fold.
      min_lines = 3,
      -- Keymap to toggle folding unchanged lines (false or "" disables).
      toggle_key = "gzf",
    },
    -- Full re-diff after editable right-pane edits (separate from scroll).
    edit_refresh_debounce_ms = 150,
    -- Wall-clock budget for the connector rail solver per repaint; on expiry
    -- it degrades to the bounded plan (routes hidden with recorded reasons)
    -- instead of hanging on pathological dense projections. 0 disables.
    -- One shared deadline covers the initial plan plus width retries.
    route_plan_budget_ms = 25,
    -- Connector renderer. "auto" probes the terminal for the Kitty graphics
    -- protocol (Ghostty, Kitty, Rex, …) and draws smooth bezier ribbons as an
    -- image when supported, falling back to cell glyphs otherwise. "kitty"
    -- forces the image renderer; "cells" always uses glyphs. Also:
    -- vim.g.diffbandit_connector_renderer or DIFFBANDIT_CONNECTOR_RENDERER.
    connector_renderer = "auto",
    kitty = {
      -- "auto" uses temp files when the terminal can read them (local),
      -- else chunked direct transmission (SSH / remote multiplexers).
      transmission = "auto",
      -- zlib-compress direct transmissions (o=z) when libz is available.
      compress = true,
      -- In-band probe timeout. Inside tmux detection queries tmux instead
      -- (bounded by max(probe_timeout_ms, 500)).
      probe_timeout_ms = 300,
      -- Graphics transport: "auto" (tmux DCS passthrough when $TMUX is
      -- set), "tmux" (always wrap), or "none" (never wrap).
      passthrough = "auto",
      -- Outer terminals trusted behind tmux (tmux cannot relay the probe
      -- reply), matched against the client's XTVERSION / TERM. Replaces the
      -- default list when set, e.g. { "ghostty", "kitty", "rex" }.
      tmux_terminals = nil,
      -- With tmux allow-passthrough "on", images written while the pane is
      -- hidden are silently dropped. Raise it to "all" for Neovim's own pane
      -- only (restored on exit; a pane set to "off" is left alone).
      tmux_passthrough_all = true,
      -- Pixel cap per connector image; larger viewports render at reduced
      -- resolution and the terminal scales them up.
      max_image_px = 4000000,
      -- { w, h } cell size override in pixels (default: measured).
      cell_px = nil,
      -- Curve width in line heights (IntelliJ's 24px divider ≈ 1.45 lines).
      -- The connector core shrinks to the fewest cells that hold it.
      divider_width = 1.45,
      -- Insertion line (add/delete taper end) in line-height fractions,
      -- matched to the terminal underline it continues: thickness, and the
      -- gap between its bottom and the row boundary. Tune per font.
      insertion_line = { thickness = 1 / 18, offset = 1 / 18 },
      -- Colour space of image pixels: "auto" (Display P3 for Ghostty on
      -- macOS, which shows image pixels unconverted but converts text from
      -- sRGB), "srgb", or "display-p3".
      image_colorspace = "auto",
    },
    -- Optional render stage timing (also enabled by DIFFBANDIT_PERF=1).
    -- When log is true (or env set), paints slower than budget_warn_ms are
    -- reported via vim.notify; values live on session._last_render_perf.
    perf = {
      enabled = false,
      log = false,
      budget_warn_ms = 8,
    },
    split_blend = 0.3,
    status = {
      enabled = true,
      icons = "auto",
      icon_overrides = {},
    },
    overview = {
      enabled = true,
      width = 1,
      cursor = true,
      -- Yield the built-in overview sidecars to purrview.nvim when installed
      -- and its diffbandit integration is enabled. Set false to keep
      -- DiffBandit's own overview even when purrview.nvim is loaded.
      purrview = true,
      -- CursorMoved overview repaint (marks already cached; cursor glyph moves).
      debounce_ms = 32,
    },
    hex = {
      enabled = true,
      bytes_per_row = 16,
      max_bytes = 65536,
      show_ascii = true,
      show_offsets = true,
    },
    image = {
      -- Automatically render visual image diffs when Kitty graphics are active.
      enabled = true,
      -- Initial comparison mode: "side-by-side" | "swipe" | "onion" | "diff" | "subtract".
      default_mode = "side-by-side",
      -- SVG handling: "auto" (visual render by default, x/gI toggles XML),
      -- "toggle" (XML diff by default, gI/x toggles visual), or "off".
      svg = "auto",
      -- Transparency backdrop: "auto" | "checker-dark" | "checker-light" | "black" | "white" | "theme".
      backdrop = "auto",
      -- YIQ perceptual diff sensitivity (0.0 .. 1.0; 0.05 matches pixelmatch).
      diff_threshold = 0.05,
      -- Suppress anti-aliasing edge pixels in Perceptual Pixel Diff mode.
      ignore_antialiasing = true,
      -- Pixel diff coloring: "mask" (semantic) | "heatmap" (delta magnitude).
      diff_style = "mask",
      -- Draw diff-region ("Image Hunk") bounding boxes.
      show_boxes = true,
      -- Auto-flicker comparator interval in ms (`B`).
      blink_interval_ms = 500,
      -- Dimension mismatch alignment: "top-left" | "center" | "scale".
      anchor = "top-left",
      -- Maximum image file size to read into the visual diff pipeline (bytes).
      max_file_bytes = 25 * 1024 * 1024,
      -- Downsample decoded cached images if either edge exceeds this many px.
      max_decode_dim = 4096,
      -- Viewport pixel budget for Kitty image transmission.
      max_image_px = 8000000,
      -- Memory budget (MB) for the decoded RGBA LRU cache.
      cache_mb = 64,
      -- Decoder preference: "auto" | "rust" | "builtin" | "magick" | "ffmpeg" | "sips".
      decoder = "auto",
      -- Show the compact telemetry/mode footer bar below the image canvas.
      hud = true,
      keys = {
        toggle_hex = "x",
        toggle_svg = "gI",
        next_mode = "m",
        prev_mode = "M",
        flicker = "b",
        auto_blink = "B",
        backdrop = "K",
        boxes = "o",
        loupe = "i",
        anchor = "a",
        gain = "G",
      },
    },
    theme = {
      auto_refresh = true,
      background = nil, -- reference bg for blending when Normal has none (e.g. "#1e1e2e")
      transparent = nil, -- nil: detect from Normal; true/false forces see-through panes
      semantic_blend = 0.3,
      change_emphasis_strength = 0.16,
      min_background_delta = 0.08,
      colors = {
        add = nil,
        delete = nil,
        change = nil,
        change_emphasis = nil,
      },
      highlights = {},
    },
  },
  navigation = {
    align_on_jump = true,
    jump_context = 0,
    align_strategy = "change_top",
    initial_focus = "right",
    -- Hunk jumps in the diff view and from the commit panel. They step from
    -- the cursor once it has moved off the last hunk jumped to.
    hunk_keys = {
      next = "]c",
      prev = "[c",
    },
    -- In a multi-file review, a hunk jump past the last (first) hunk only
    -- notifies, and a second jump opens the next (previous) changed file.
    -- Set to false to open it on the first jump.
    confirm_file_boundary = true,
    document_keys = {
      top = "[d",
      bottom = "]d",
    },
    snap_key = "]s",
    -- Close key shared across DiffBandit views (diff, log, branches, stashes,
    -- reflog, ops, rebase, PR browser, and popups) and default for panel,
    -- folder, and merge views unless overridden via their own `keys.close`.
    -- Set to false or "" to disable.
    close_key = "q",
    help_key = "g?",
    -- Open the file in a new tab: from the diff at the cursor line, from the
    -- commit panel at the active hunk. A review opens the working-tree file.
    open_file_key = "gf",
    open_file_cmd = "tabedit",
    prompt_message = "Reached final change in this diff. Open next file with changes?",
    on_request_next_file = nil,
  },
  -- Local diff review comments with agent-friendly Markdown / Compact / JSON
  -- export (clipboard or file). Active in every non-PR diff session.
  review = {
    enabled = true,
    default_format = "markdown", -- "markdown" | "compact" | "json"
    default_export_path = nil, -- defaults to .diffbandit-review.md / .json
    register = "+",
    keys = {
      comment = "gn",
      suggest = "gN",
      inspect = "gK",
      inbox = "T",
      export = "gR",
      yank = "gy",
      next_comment = "]t",
      prev_comment = "[t",
    },
  },
  vcs = {
    -- "auto": detects .jj (when jj is installed), .hg (when hg is installed),
    -- or git. "git" / "jj" / "hg" force a backend.
    prefer = "auto",
  },
  jj = {
    -- Initial review mode in jj repos: "unstaged" (@- -> @, like `jj diff`)
    -- or "all" (@-- -> @, with stage indicators for hunks already in @-).
    default_mode = "unstaged",
  },
  fugitive = {
    -- Open DiffBandit from vim-fugitive's own commands. true enables every flow;
    -- a table picks: { mergetool = true, difftool = true, dd = true }.
    auto_open = false,
  },
  git = {
    show_staging_controls = true,
    default_mode = "all",
    default_scope = "repo",
    binary_view = "hex",
    use_buffer = true,
    include_untracked = true,
    find_renames = true,
    find_copies = false,
    file_keys = {
      next = "]f",
      prev = "[f",
    },
    -- Step a commit review opened from the log to its neighbors.
    log_keys = {
      next = "]r", -- older (down the log)
      prev = "[r", -- newer (up the log)
      -- Show or hide the log docked along the bottom of the review.
      toggle_dock = "gzg",
      -- From the diff or the commit panel, focus the docked log.
      focus_dock = "L",
    },
    -- The log browser (:DiffBanditGitLog).
    log = {
      -- A pane beside the log showing the commit under the cursor: full
      -- message, author/committer, refs, and its files with line counts.
      details = true,
      -- Fraction of the log window the detail pane takes.
      details_width = 0.4,
      -- Narrower log windows open without the pane (toggle it with the key).
      details_min_columns = 100,
      -- A review opened from the log takes its place, docking the log along
      -- its bottom so you can browse commits beside the diff (gzg hides it).
      dock = true,
      dock_height = 12,
      -- Moving the cursor in the dock opens the commit under it.
      follow = true,
      follow_debounce_ms = 150,
      keys = {
        toggle_details = "p",
        refresh = "R",
        toggle_all = "a",
        filter = "/",
        cherry_pick = "y",
        revert = "v",
        reset = "X",
        interactive_rebase = "i",
        open_branches = "B",
        open_stashes = "S",
        -- In a review's dock: back to the diff, or to the commit panel.
        focus_diff = "<Tab>",
        focus_panel = "C",
      },
    },
    panel = {
      width = 42,
      commit_height = 10,
      preview_on_cursor = true,
      preview_debounce_ms = 50,
      focus_on_open = "panel",
      icons = "auto",
      -- "list" (flat, with parent folder hint) or "tree" (nested folders).
      view = "list",
      tree = {
        indent = 2,
        icons = { open = "▾", closed = "▸" },
      },
      staged_indicator = {
        unstaged = "□",
        partial = "◧",
        staged = "▣",
      },
      keys = {
        toggle_stage = "<Space>",
        focus_diff = "<CR>",
        focus_panel = "C",
        focus_commit = "cc",
        file_actions = "a",
        toggle_amend = "<Space>",
        toggle_view = "t",
        toggle_dir = "za",
        refresh = "R",
        toggle_panel = "gzp",
        close = "q",
        -- Scroll the previewed diff half a page without leaving the panel
        -- (a count scrolls that many half pages). The scroll lock moves the
        -- other pane.
        scroll_diff_down = "J",
        scroll_diff_up = "K",
        open_log = "L",
        open_branches = "B",
        open_stashes = "S",
        stash_push = "Z",
      },
    },
  },
  folder = {
    gutter_width = 7,
    columns = {
      size = true,
      modified = true,
    },
    compare = {
      mode = "digest",
      backend = "auto",
      batch_size = 64,
      max_concurrency = 2,
      debounce_ms = 50,
    },
    filters = {
      include = {},
      exclude = {},
    },
    keys = {
      open = "<CR>",
      alternate_open = "o",
      toggle_expand = "<Space>",
      alternate_toggle_expand = "za",
      expand_all = "zR",
      collapse_all = "zM",
      next_diff = "]c",
      prev_diff = "[c",
      refresh = "R",
      filter = "s",
      close = "q",
      -- Only mapped when the right folder is editable (`diffbandit edit`).
      take_left = "<<",
      undo = "u",
    },
  },
  actions = {
    keys = {
      toggle_stage = "<Space>",
      apply_left = ">>",
      apply_right = "<<",
      -- Editable diffs (jj split / squash -i): keep only the hunk under the
      -- cursor by taking the other side for every other hunk.
      apply_left_others = "g>",
      apply_right_others = "g<",
      undo = "u",
    },
    staged_indicator = {
      unstaged = "□",
      staged = "▣",
    },
  },
  merge = {
    result_initial_content = "base",
    auto_apply_non_conflicting = false,
    auto_resolve_simple = false,
    simple_resolve = {
      ignore_whitespace = true,
    },
    resolve_on_write = true,
    line_endings = {
      warn = true,
    },
    keys = {
      next_conflict = "]c",
      prev_conflict = "[c",
      accept_local = ">>",
      accept_remote = "<<",
      accept_both = "gb",
      apply_non_conflicting = "gA",
      resolve_simple = "gs",
      resolve_all_simple = "gS",
      focus_panel = "C",
      snap = "]s",
      toggle_panel = "gzp",
      toggle_local = "gzh",
      toggle_remote = "gzl",
      show_all = "gza",
      close = "q",
    },
  },
}

function M.defaults()
  return vim.deepcopy(defaults)
end

-- Walk nested config keys, tolerating nil tables along the way:
-- config.section(cfg, "ui", "status") == (((cfg or {}).ui or {}).status or {})
function M.section(cfg, ...)
  local node = cfg
  for _, key in ipairs({ ... }) do
    node = (node or {})[key]
  end
  return node or {}
end

-- Resolve a view's close key. An explicit view-level override wins (including
-- `false` or `""` to leave it unmapped); otherwise fall back to
-- `navigation.close_key` (defaulting to "q" only when cfg omits navigation).
function M.close_key(cfg, override)
  if override ~= nil then
    return (override and override ~= "") and override or nil
  end
  local nav = M.section(cfg, "navigation")
  if nav.close_key == nil then
    return defaults.navigation.close_key
  end
  return (nav.close_key and nav.close_key ~= "") and nav.close_key or nil
end

function M.staging_enabled(config)
  return M.section(config, "git").show_staging_controls ~= false
end

function M.apply(user)
  if not user then
    return M.defaults()
  end
  local merged = vim.tbl_deep_extend("force", M.defaults(), user)
  -- When the caller customizes `navigation.close_key`, propagate it to
  -- per-view `keys.close` defaults unless the caller explicitly set one.
  local user_nav = type(user.navigation) == "table" and user.navigation or nil
  if user_nav and user_nav.close_key ~= nil then
    local close_key = user_nav.close_key
    if M.section(user, "git", "panel", "keys").close == nil then
      merged.git.panel.keys.close = close_key
    end
    if M.section(user, "folder", "keys").close == nil then
      merged.folder.keys.close = close_key
    end
    if M.section(user, "merge", "keys").close == nil then
      merged.merge.keys.close = close_key
    end
  end
  return merged
end

return M
