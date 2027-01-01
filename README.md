<p align="center">
  <img src="docs/assets/logo.png" alt="DiffBandit logo" width="160">
</p>

<h1 align="center">diffbandit.nvim</h1>

<p align="center">
  <a href="https://github.com/CoreyKaylor/diffbandit.nvim/actions/workflows/ci.yml"><img src="https://github.com/CoreyKaylor/diffbandit.nvim/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
</p>

DiffBandit is a Neovim diff viewer built around a more natural comparison
model: the source document keeps its original shape and line numbers, the
destination document keeps its own shape and line numbers, and a compact
connector gutter draws the relationship between them.

Instead of inserting visual diff noise into either document or stretching rows
to force alignment, DiffBandit preserves each side as the editor would normally
show it. The middle gutter carries the explanation: additions, deletions,
changes, scroll-clipped regions, and merge relationships are routed between the
documents without distorting either one.

## Features

- Three-part diff layout with left content, connector gutter, and right content.
- Scroll lock: scrolling one pane scrolls the other through the diff, holding at
  an added or deleted block's origin (`ui.scroll_lock = false` scrolls each pane
  on its own). Scrolling sideways shows the same columns in both panes
  (`ui.horizontal_scroll_lock = false` turns that off). Line-number panes follow
  their source panes.
- Native `'wrap'` (and virtual lines) in the source panes: line numbers, bands, and
  connectors follow wrapped rows, including `'smoothscroll'`.
- Fold unchanged lines (`gzf` / `:DiffBandit fold` / `ui.fold.enabled = true`) in
  both 2-way diffs and 3-way merges, keeping configurable context around each
  hunk with paired `za`/`zo`/`zc`/`zR`/`zM` across panes.
- Connector routes for additions, deletions, changes, mixed hunks, and
  scroll-clipped regions.
- Smooth bezier connector ribbons in terminals that support the Kitty graphics
  protocol (Ghostty, Kitty, Rex, …), detected automatically with a fallback to
  the cell renderer everywhere else.
- **Visual Image Diffing** when Kitty graphics are enabled (files, folders,
  Git, jj, hg, Commit Panel, Commit Log, GitHub PR Reviews, and binary image
  merge conflict picker): 5 interactive modes — **Side-by-Side (`1`)**,
  **Swipe Curtain (`2`)**, **Onion Skin & Flicker/Auto-Blink (`3`)**,
  **Perceptual Pixel Diff / Heatmap (`4`)** with navigable **Image Hunks
  (`]c`/`[c`)**, and **Difference `|A−B|` with Gain Boost (`5`)**, plus
  synchronized zoom/pan, transparency backdrop cycling (`K`), Pixel Inspector
  loupe (`i`), default-visual SVG with `x` toggle to XML/Hex, built-in
  zero-dependency PNG/BMP decoding, async CLI fallback (`magick`/`ffmpeg`/
  `sips`/`resvg`/`rsvg-convert`), and optional Rust FFI ABI v3 acceleration.
- **Moved-Block Detection** (pure LuaJIT + Rust ABI v4): detects exact,
  indentation-normalized, and fuzzy **moved-with-edits** blocks (highlighting
  only the tweaked tokens inside moved code), renders subtle translucent
  inactive / bold active violet Bezier cross-ribbons, inline origin/destination
  badges (`↳ R:220 (1 edit)`), instant peer jump (`gm`), temporary
  side-by-side alignment (`gM`), and live toggle (`gzm` / `:DiffBandit move`).
- **Structured Data & Lockfile Diff (`x` Smart ↔ Raw toggle)**: lockfiles
  (`Cargo.lock`, `package-lock.json`, `pnpm-lock.yaml`, `yarn.lock`,
  `uv.lock`, `poetry.lock`, `go.sum`) default to a grouped **Dependency Delta
  View** (`[MAJOR]` / `[minor]` / `[patch]` / `[+new]` / `⚠ hash/source
  changed`), while `JSON`/`JSONC`/`TOML`/`YAML`/`CSV`/`TSV` default to raw
  editable diff and toggle into canonical key-sorted / column-aligned Smart
  View via `x` or `:DiffBandit structured`.
- Editable right-side target buffers for file, buffer, and Git worktree diffs,
  with normal Neovim writes, undo, syntax, LSP diagnostics, and completion.
- Read-only source panes keep filetype-driven syntax highlighting without
  showing source-side diagnostics.
- Git queue navigation for changed files with `]f` and `[f`.
- A Git log browser (`:DiffBandit log`) with Kitty cubic-bezier commit graph
  (and pure-Lua 4-way box-drawing DAG fallback), live `/` fuzzy filter, `--all`
  toggle (`a`), each commit's age, refs, and lines added/removed, detail pane,
  cherry-pick (`y`), revert (`v`), safe Soft/Mixed/Hard reset (`X`), and
  interactive rebase (`i`).
- Full-width **Branches & Divergence** (`:DiffBandit branches` / `B`) and
  **Stashes** (`:DiffBandit stashes` / `S`, including `-u` untracked files)
  workspaces with embedded Bezier fork diagrams, fuzzy filtering, and clean
  single-workbench-tab switching (`C`/`L`/`B`/`S`/`O`).
- **Visual Interactive Rebase Planner** (`:DiffBandit rebase`, `i` in Log,
  `r` in Branches): oldest-to-newest visual plan with `[pick  ]`/`[reword]`/
  `[squash]`/`[fixup ]`/`[drop  ]` pills, `╰─▲` fold connectors, inline
  commit-message editor, live `Before → After` preview, `--autostash` toggle,
  and a **Guided Conflict Recovery Banner** in the commit panel (`gc` Continue,
  `gs` Skip, `ga` Abort).
- **Git Reflog Time Machine** (`:DiffBandit reflog` / `O`): visual timeline
  with action badges, live `Delta vs current HEAD` inspector, `<CR>` diff
  recovery, non-destructive rescue branch (`b`), cherry-pick (`y`), and
  Soft/Mixed/Hard restore (`r`).
- **GitHub Pull Request Browser & Review Workbench** (`:DiffBandit pr [number]`,
  powered by the `gh` CLI in 100% pure Lua): zero working-tree disruption,
  filterable PR browser with live preview, GitHub-synced Viewed checkboxes
  (`v`/`V`), 3 diff scopes (`Full PR` / `Single Commit` / `Since Last Review`),
  Bezier-safe inline thread pills, Thread Drawer, Thread Inbox (`T`), PR
  Overview (`P`), CI Checks + failed Actions log viewer (`X`), multi-line
  comments (`c`) & ```` ```suggestion ```` blocks (`s`) staged locally, unsent-draft
  exit guard, and atomic review submission (`S`).
- Walk a Git log (or one file's history) commit by commit with `]r` and `[r`.
- Read-only Git workflow review for branch comparisons, commit logs, commit
  changes, and guarded branch checkout.
- Hunk staging, unstaging, discard/apply actions, and undo.
- Optional Git commit panel with file staging, amend mode, commit message entry,
  and live diff preview.
- Merge conflict group in the commit panel with a local/result/remote resolver,
  editable result pane with editor integrations, gutter-guided accept actions,
  and resolve-on-write staging.
- Native [Jujutsu (jj)](https://github.com/jj-vcs/jj) support: the same
  review, hunk staging (squash workflow into `@-`), commit panel, revset log
  (`:`) with change actions (`n`/`e`/`d`/`s`/`r`/`b`/`y`/`v`/`D`/`u`),
  bookmarks workspace, **Operation Log Time Machine** (`:DiffBandit ops` / `O`),
  and conflict resolution, plus `bin/diffbandit` as jj's merge and diff editor.
- Scoped [Mercurial (hg)](https://www.mercurial-scm.org/) support: automatic
  `.hg` workspace detection, working-copy diffs, file-level commit panel
  selection & amend, log / commit DAG with `hg graft` (`y`) and `hg backout`
  (`v`), branches/bookmarks browser, and 3-way merge conflict resolution
  (`hg resolve`).
- Optional native Rust core acceleration via [`diffbandit`](https://github.com/CoreyKaylor/diffbandit)
  (`libdiffbandit_ffi`) for diffing, word emphasis, simple merge resolution,
  pixel minimaps, and commit/fork graphs, with an automatic 100% pure-Lua
  fallback whenever the native library is not installed.
- Recursive folder comparison with efficient external digest checks and child
  file diffs that return to the folder view.
- One-column overview gutters that show changed regions proportionally across
  each document.
- Binary file support through a read-only hex comparison view.
- Theme-friendly semantic colors derived from the active colorscheme, with
  optional overrides.
- Plain Unicode defaults with optional Nerd Font-style icon overrides.

## Requirements

- Neovim 0.10 or newer.
- Git for `:DiffBandit git`, `:DiffBandit current`, hunk actions, and the
  commit panel.
- tmux only for the optional real-terminal smoke test.
- Nerd Fonts are optional.
- Image connectors need Neovim 0.12+ (`nvim_ui_send`), `termguicolors`, and a
  terminal with Kitty graphics + Unicode placeholder support. LuaJIT `ffi` and
  the system `libz` are used when present for speed and compression.

## Rendering

Connectors draw as smooth, anti-aliased bezier ribbons (modelled on IntelliJ's
diff divider) in terminals with the Kitty graphics protocol and Unicode
placeholders:

- Ghostty
- Kitty
- Rex
- anything based on libghostty

Detection is automatic (Neovim 0.12+), also inside tmux 3.3+ with
`allow-passthrough` enabled ([tmux](#tmux)). Everywhere else, including
iTerm2, Terminal.app, and Zellij, the cell renderer draws the same routes with
Unicode glyphs.
Details and options: [Image connectors](#image-connectors-kitty-graphics).

## Installation

With `lazy.nvim`:

```lua
{
    "CoreyKaylor/diffbandit.nvim",
    -- Optional: fetch the ~250 KB prebuilt Rust core (pure Lua works without this)
    build = ":DiffBandit native install",
    cmd = { "DiffBandit", "DiffBanditLaunch" },
    opts = {},
}
```

## Demo

Recorded in Ghostty, so connectors render as bezier ribbons (see
[Rendering](#rendering)).

<h3>Diff view and connector routes</h3>

Chunk navigation with `]c`, then scrolling one pane with the scroll lock off
(`ui.scroll_lock = false`): the ribbons re-project against the moving viewport
while the other document holds still.

<img src="docs/demo/ghostty/01-diff.keyframe.gif" alt="Two-way diff with connector gutter, chunk navigation, and one pane scrolling with the scroll lock off" width="860">

<h3>The right pane is a real document</h3>

The destination side is an ordinary editable buffer with the language server
attached — completion, diagnostics, and undo all work, and the diff recomputes
underneath the edit.

<img src="docs/demo/ghostty/02-editable-lsp.keyframe.gif" alt="Editing the right pane of a diff with LSP completion and diagnostics" width="860">

<h3>Merge conflicts</h3>

Local, result, and remote side by side, each side reshaping the same code
differently. `]c` walks the changes; `>>`, `<<`, and `gb` take local, remote, or
both per conflict; `gA` applies the non-conflicting changes; `gs`/`gS` resolve
simple conflicts, where both sides changed the same lines but not the same words;
`:w` resolves and stages.

<img src="docs/demo/ghostty/06-merge-geometry.keyframe.gif" alt="Three-way merge taking local, remote, and both sides per conflict, then applying non-conflicting changes" width="860">

<h3>Commit panel</h3>

Changed files with a live diff preview, `<Space>` to stage, and a commit message
buffer that commits on write.

<img src="docs/demo/ghostty/04-commit-panel.keyframe.gif" alt="Commit panel staging files and writing a commit" width="860">

<h3>Folder diff</h3>

Compare two trees, walk the changed entries, and drill into a file diff that
returns to the tree on `q`.

<img src="docs/demo/ghostty/05-folder-diff.keyframe.gif" alt="Recursive folder diff with drill-down into a changed file" width="860">

## Quick Start

All commands live under `:DiffBandit <subcommand>` with full tab completion
(run `:DiffBandit help` for a quick summary, or bare `:DiffBandit` to open the
Git workflow menu). Legacy `:DiffBandit*` commands remain available as
deprecated aliases that print their exact `:DiffBandit ...` replacement once
per session (`deprecation_warnings = false` in `setup()` silences them).

Compare two files:

```vim
:DiffBandit diff path/to/left path/to/right
```

Compare two loaded buffers by buffer number:

```vim
:DiffBandit buffers 3 7
```

Open an existing two-window Neovim diff (for example, from `nvim -d`,
`:diffsplit`, or `:diffthis`):

```vim
:DiffBandit from-diff
```

DiffBandit opens a new tab with the original editable buffers, including
unsaved text. Read-only buffers are shown as snapshots. Press `q` to
return to the native diff, or `:w` in an editable pane to save that file.

Compare the current buffer, unsaved edits included, with the file on disk
(like `:DiffOrig`; no version control needed). The disk side is read again
whenever the buffer is written, so `:w` empties the diff:

```vim
:DiffBandit orig
```

Compare two folders recursively:

```vim
:DiffBandit folder path/to/left-folder path/to/right-folder
```

Open the current repository's changed files:

```vim
:DiffBandit git
```

Open the current file as a Git diff:

```vim
:DiffBandit current
```

Toggle the Git commit panel:

```vim
:DiffBandit commit
```

Open Git workflow helpers:

```vim
:DiffBandit menu
:DiffBandit log --all --max-count 50
:DiffBandit branches
:DiffBandit stashes
:DiffBandit rebase main
:DiffBandit reflog
:DiffBandit ops
:DiffBandit pr
:DiffBandit pr 42
:DiffBandit show HEAD
:DiffBandit compare main feature
:DiffBandit checkout feature
```

Resolve a Git conflict:

```vim
:DiffBandit merge path/to/conflicted-file
:DiffBandit merge                          " the current buffer's file
```

Close the DiffBandit view in the current tab (same as `q`):

```vim
:DiffBandit close
```

## Editor Integration

DiffBandit uses real editable buffers for the right-side target in file,
buffer, and Git worktree diffs. Editing that pane behaves like editing the file
directly: insert-mode completion, LSP diagnostics, suggestions, syntax
highlighting, native undo, and `:w` all apply to the target buffer. When a
target file is already open elsewhere, DiffBandit reuses that buffer so edits
made in the diff view stay synchronized with the existing buffer.

Read-only source panes are syntax-aware but intentionally do not attach LSP
diagnostics. The left side of two-way diffs and the local/remote sides of merge
views keep their filetype and syntax highlighting, while warnings and
completion remain focused on the editable target/result pane.

## Git Modes

`:DiffBandit git` accepts common diff scopes:

```vim
:DiffBandit git                 " all changes, including staged and unstaged
:DiffBandit git --staged        " staged changes only
:DiffBandit git --cached        " alias for --staged
:DiffBandit git --all           " staged and unstaged changes
:DiffBandit git --current       " current file scope
:DiffBandit git --base main     " compare against a base revision
:DiffBandit git --rev main..HEAD
:DiffBandit git --rev main...HEAD " against the merge base of main and HEAD
:DiffBandit git --no-untracked
:DiffBandit git -- -- pathspec
```

By default, Git diffs use `all` mode and include untracked files.

## Git Workflow Helpers

DiffBandit also exposes common review workflows:

```vim
:DiffBandit menu                 " choose common Git actions (same as bare :DiffBandit)
:DiffBandit log                  " browse recent commits (Bezier DAG + fuzzy filter)
:DiffBandit log --all -- -- lua  " browse history scoped to a pathspec
:DiffBandit branches             " full-width Branches & Origin/Divergence workspace
:DiffBandit stashes              " full-width Stashes workspace (tracked + untracked)
:DiffBandit rebase [base]        " Visual Interactive Rebase Planner
:DiffBandit reflog               " Git Reflog Time Machine (auto-routes to jj Ops in jj)
:DiffBandit ops                  " Jujutsu Operation Log Time Machine
:DiffBandit pr [number]          " GitHub PR Browser or direct PR review (via gh)
:DiffBandit show HEAD            " review files changed by one commit
:DiffBandit compare main feature " compare branches or refs
:DiffBandit compare main feature --direct
:DiffBandit checkout feature
```

Commit and branch review views are read-only Git queues. They reuse normal file
and hunk navigation (`]f`/`[f`, `]c`/`[c`) but disable staging, discard, apply,
and commit actions. Branch comparison defaults to a merge-base comparison; use
`--direct` for an exact ref-to-ref comparison.

The log (`:DiffBandit log`) lists each commit's hash, age, author, lines
added and removed, refs (branches, tags, `HEAD`), and subject. The counts load
in the background, so long logs show immediately. A detail pane beside the
list shows the commit under the cursor: full hash, refs, author and committer,
the whole message, and the files it changes with their line counts. `p`
toggles the pane (logs narrower than `git.log.details_min_columns` open
without it), `<CR>` in the list reviews the commit, and `<CR>` on a file in
the pane reviews the commit starting at that file. `R` refreshes.

A commit review opened from the log (`:DiffBandit log`, or "Show Current File
History" in the menu) can walk the log without going back to it: `]r` opens the
next (older) commit and `[r` the previous (newer) one, in place, staying on the
same file when the commit touches it. The log's cursor follows along.

The review takes the log's place and keeps it docked along its bottom, so you
can browse commits beside the diff in one tab. `<CR>` on a commit closes the log
where you opened it and opens the review with the cursor still on that log row
(in the dock); from then on moving the cursor in the dock swaps the review to
the commit under it. The dock's detail pane shows the commit, so the review's
side panel shows only its files. `q` in the review (the diff, the panel or the
dock) closes the review and the log together. The diff keys work from the dock too: `]c`/`[c`,
`]f`/`[f`, `]d`/`[d`, `]s` and `]r`/`[r` act on the review while the cursor
stays in the log. Focus leaves the log only when you ask: `<Tab>` goes to the
diff and `C` to the commit panel; `L` from either comes back (reopening a
hidden dock). `<CR>` on a file in the dock's detail pane opens the commit at
that file. `gzg` hides the dock and shows it again; a hidden dock stays hidden
as you walk. Set `git.log.follow = false`
to swap commits only on `<CR>`, and `git.log.dock = false` to turn the dock
off (the log then stays open where it was, and reviews open in their own tab).

From the commit panel or any workspace tab, switch cleanly inside a single
workbench tab using `C` (Changes panel), `L` (Log), `B` (Branches / Bookmarks),
`S` (Stashes / jj Ops), and `O` (Reflog / Operation Log Time Machine):

- **Branches & Divergence (`:DiffBandit branches` / `B`)**: lists local and
  remote branches with merge-base origin, ahead/behind divergence, an embedded
  Kitty cubic-bezier fork graph (with pure-Lua box-drawing fallback), and
  changed files. Supports `<CR>` compare diff, `<Space>` checkout, `n` new
  branch, `m` merge, `r` rebase (interactive planner or standard), `d`/`D`
  delete, `f`/`p`/`P` remote fetch/pull/push, and `/` fuzzy filter.
- **Stashes (`:DiffBandit stashes` / `S`)**: lists stashes with metadata and
  both tracked and untracked (`-u`) changed files, `<CR>` diff preview, `a`
  apply, `p` pop, `d` drop, `n`/`Z` create stash, and `/` fuzzy filter.
- **Visual Interactive Rebase Planner (`:DiffBandit rebase`, `i` in Log, `r`
  in Branches)**: edits the oldest-to-newest commit plan with `p` pick, `r`
  reword, `s` squash, `f` fixup, `d` drop, `e` inline commit-message editor,
  `J`/`K` reorder, `A` `--autostash` toggle, live `Before → After` Resulting
  History preview, and `x` confirm & execute. If a rebase, cherry-pick, or
  revert hits conflicts, the commit panel displays a **Guided Conflict Recovery
  Banner** with `gc` Continue, `gs` Skip, and `ga` Abort.
- **Git Reflog Time Machine (`:DiffBandit reflog` / `O`)**: displays
  `git reflog` with color-coded `[RESET   ]`/`[REBASE  ]`/`[AMEND   ]`/
  `[COMMIT  ]` pills and a live `Delta vs current HEAD` inspector. Press `<CR>`
  to diff `HEAD..HEAD@{N}`, `b` to create a non-destructive rescue branch, `y`
  to cherry-pick a lost commit, or `r`/`X` for Soft/Mixed/Hard restore.

## Standalone Launcher

`bin/diffbandit` opens DiffBandit for the repository in the current directory,
lazygit-style: one nvim with every changed file in the panel, where selecting a
file opens its diff. `q` quits, as does closing the last DiffBandit view.

```sh
ln -s /path/to/diffbandit.nvim/bin/diffbandit ~/.local/bin/diffbandit
ln -s /path/to/diffbandit.nvim/bin/diffbandit ~/.local/bin/git-diffbandit  # enables `git diffbandit`
```

Arguments follow `git diff`:

```sh
diffbandit                    # working tree changes, with the commit panel
diffbandit --cached           # staged changes
diffbandit main               # working tree compared with main
diffbandit main feature       # read-only review, also main..feature
diffbandit main...feature     # review against the merge base
diffbandit show HEAD          # review a single commit
diffbandit main -- lua/       # pathspecs, relative to the current directory
```

Subcommands:

```sh
diffbandit compare            # the whole branch, committed or not, against its merge base
                              # with the default branch (origin/HEAD, else main/master)
diffbandit compare develop    # ... against the merge base with develop
diffbandit compare --direct main   # against main itself
diffbandit compare --unpushed # only what the upstream does not have yet
diffbandit compare main feature    # read-only review, same as main...feature
diffbandit log -n 50 -- lua/  # commit log browser; Enter reviews a commit
diffbandit stash 1            # review stash@{1}
```

`compare` keeps the commit panel and the editable working tree. Hunk staging
there stages only the pending part of a hunk; committed changes cannot be
staged. A subcommand wins over a branch or path with the same name
(`diffbandit -- log` means the path). Closing a review opened from the log
returns to the log; `q` in the last open view quits.

The launcher starts nvim with your normal config, so diffbandit.nvim must be
installed there. It runs `:DiffBanditLaunch`, so a lazy-loaded plugin should
list that command among its load triggers. Set `DIFFBANDIT_NVIM_APPNAME` to use
a dedicated config (`NVIM_APPNAME`) or `DIFFBANDIT_NVIM` to pick the nvim
executable.

### External merge and diff tool

The same script can be called with file or folder paths, outside any
repository. This is how git and jj use it as an external tool:

```sh
diffbandit diff LEFT RIGHT     # read-only folder or file diff
diffbandit edit LEFT RIGHT     # editable folder/file diff: edit the right side in place
diffbandit merge BASE LEFT RIGHT OUTPUT [--path P]  # 3-way merge; :w resolves
```

A branch or path named `merge`, `edit`, or `diff` needs a leading `--`
(`diffbandit -- diff`). `merge` writes `OUTPUT` when you `:w` the result.
Quitting without resolving exits non-zero, so the conflict is kept. In `edit`,
you edit the right side through hunk apply actions or by hand, and `:w` saves
each file. `:cq` aborts the operation.

Git:

```sh
git config --global mergetool.diffbandit.cmd 'diffbandit merge "$BASE" "$LOCAL" "$REMOTE" "$MERGED" --path "$MERGED"'
git config --global mergetool.diffbandit.trustExitCode true
git config --global difftool.diffbandit.cmd 'diffbandit diff "$LOCAL" "$REMOTE"'
```

### Lazygit diff renderer (and ANSI pager)

`bin/diffbandit` also runs as a fast, headless ANSI diff renderer (`nvim -l`,
no user config loaded) for [Lazygit](https://github.com/jesseduffield/lazygit)
— the same way you configure `delta` (`stdinFilter`) or `difftastic`
(`extDiff`) — as well as `git diff | diffbandit pager` (matching the native
Rust `diffbandit pager` / `diffbandit ext-diff` CLI flags and layout):

- **`diffbandit pager`**: reads a unified diff from `stdin` (including `git show`
  headers, diffstats, and multi-file patches) and renders DiffBandit's
  compact no-filler side-by-side layout with anti-aliased **Kitty graphics
  Bezier ribbons** (automatically enabled in Rex, Ghostty, and Kitty via
  Unicode placeholders, falling back to Unicode cell connectors elsewhere),
  within-file **moved-block detection** (violet ribbons), word-level emphasis,
  and Treesitter syntax highlighting synced to your Neovim colorscheme.
- **`diffbandit ext-diff`**: implements Git's `GIT_EXTERNAL_DIFF` interface,
  diffing full left and right files directly with DiffBandit's smart-align
  engine, automatic **Smart Dependency Delta** views for lockfiles
  (`Cargo.lock`, `package-lock.json`, `pnpm-lock.yaml`, `yarn.lock`, `uv.lock`,
  `poetry.lock`, `go.sum`), Kitty **visual image diffs** for PNG/BMP/JPEG/WebP,
  and unchanged-line folding (`--context N` or `--full`).
- **`diffbandit sync-theme`**: refreshes the cached pager palette from your
  active Neovim colorscheme (also refreshed automatically whenever DiffBandit
  runs inside Neovim — and automatically picked up by the standalone native
  Rust `diffbandit pager` binary too).

Make sure `bin/diffbandit` (or the standalone Rust `diffbandit` binary) is on
`PATH`, then add it to `~/.config/lazygit/config.yml`:

```yaml
# Lazygit v0.64+ (`|` in Lazygit cycles between renderers)
git:
  diffRenderers:
    # Delta-style stdin filter (DiffBandit compact ribbon layout)
    - type: stdinFilter
      name: diffbandit
      colorArg: never
      command: diffbandit pager --{{colorScheme}} --width={{width}}

    # Optional: external diff mode (full-file diff, lockfile Smart Diff, visual image diffs)
    - type: extDiff
      name: diffbandit ext-diff
      command: diffbandit ext-diff --{{colorScheme}} --width={{width}} --context={{diffContext}}
```

For older Lazygit versions (`< v0.64`):

```yaml
git:
  pagers:
    - colorArg: never
      pager: diffbandit pager --dark
    # or:
    # - externalDiffCommand: diffbandit ext-diff --dark
```

Common flags for `pager` and `ext-diff`:

- `--dark` / `--light` — color palette (matches Lazygit's `--{{colorScheme}}`)
- `--width N` / `-w N` — output width in columns (falls back to `$COLUMNS`, then `120`)
- `--renderer=auto|kitty|cells` (or `--kitty` / `--cells`) — auto-detect Kitty
  graphics Bezier ribbons (default), force Kitty graphics, or use Unicode cells
- `--context N` / `-U N` / `--full` — context lines around hunks or full-file
  view in `ext-diff`
- `--smart` / `--no-smart` — force or disable structured & lockfile Smart Diff
  (default: auto for lockfiles)
- `--moves` / `--no-moves` — enable/disable within-file moved-block detection
  (default: on)
- `--no-syntax` — disable syntax highlighting
- `--no-color` / `--color=always|auto|never` — control ANSI color output
- `--tab-width N` — tab expansion width (default `4`)
- `--ignore-whitespace` / `-b` — ignore whitespace differences

For jj, see [Jujutsu (jj)](#jujutsu-jj) below.

## Jujutsu (jj)

In a jj workspace (colocated or not), every Git command, the launcher, and the
panel switch to the jj backend automatically. Set `vcs.prefer = "git"` to
force Git in a colocated repo. Revisions accept any jj revset.

| DiffBandit | jj |
|---|---|
| unstaged view (default) | `@-` → `@` (what `jj diff` shows) |
| staged view (`--cached`) | `@--` → `@-` |
| all view | `@--` → `@` when a staging change exists (or `@-` → `@` otherwise), with stage indicators |
| stage hunk / file | move it from `@` into the staging change `@-` (`@`'s content is unchanged) |
| unstage hunk / file | move it from `@-` back into `@` |
| discard | restore the file in `@` from `@-` |
| commit (`:w` in the panel) | describe the staging change `@-` (without leaving an empty commit under `@`). With nothing staged, all of `@` is committed. Without a staging change, `jj commit` |
| amend | stage into and re-describe the commit `@-` |
| conflicts | `jj resolve --list` entries open in the merge resolver; `:w` writes the working copy |
| checkout | `jj new <rev>` (`e` in Log/Bookmarks runs `jj edit` and auto-opens 3-way merge on conflicts) |
| log (`L`) | `:` custom revset (`all()`, `mutable()`, `conflicts()`, `trunk()..@`), `n` new/insert/merge, `e` edit, `d` describe, `s` squash, `r` rebase (`-b`/`-s`/`-r`), `b` set bookmark, `y` duplicate, `v` revert, `D` abandon, `u` `jj undo` |
| bookmarks (`B`) | Local & remote bookmarks with divergence vs `trunk()` (falling back to local `main`/`master`), `<Space>` new, `e` edit, `m` move/set to `@`/`@-`, `M` merge `@ + bookmark`, `r` rebase, `t` track, `D` forget, `u` `jj undo` |
| operation log (`:DiffBandit ops` / `O` / `S`) | Full `jj op log` + syntax-colored `jj op show` inspector, `/` filter, `<CR>`/`r` `jj op restore`, `u` `jj undo` |

This is the jj "squash workflow". The staging change is an undescribed,
mutable `@-`, and `@` is your scratch space. If `@-` is a described commit (for
example right after `jj commit` or a previous DiffBandit commit), your first
stage creates an empty staging change under `@` (`jj new --insert-before @`),
so an existing commit is never changed by accident, and committing describes it
in place without leaving a trailing empty commit. To change an existing commit,
turn on amend: it abandons any empty staging change under `@`, stages straight
into `@-`, and `:w` rewrites its description. `jj.default_mode = "all"` opens
the all view instead.

To use diffbandit as jj's merge and diff editor (`jj resolve`, `jj split`,
`jj squash -i`, `jj commit -i`), add this to `~/.config/jj/config.toml`:

```toml
[merge-tools.diffbandit]
program = "diffbandit"   # bin/diffbandit on PATH
merge-args = ["merge", "$base", "$left", "$right", "$output", "--path", "$path"]
edit-args = ["edit", "$left", "$right"]
diff-args = ["diff", "$left", "$right"]
merge-tool-edits-conflict-markers = false

[ui]
merge-editor = "diffbandit"
diff-editor = "diffbandit"
```

Current limits:
- Conflicts with more than two sides, or that involve a deletion, are left to
  `jj resolve`.
- When `@` is a merge commit, the review lists only its conflicts.

## Mercurial (hg)

In a Mercurial repository (`.hg` directory with `hg` on `PATH`), DiffBandit
automatically routes the review, commit panel, log, branches/bookmarks, and
3-way merge views to the Mercurial backend. Set `vcs.prefer = "hg"` to force it.

Supported in Mercurial workspaces:
- **Working-copy & revision diffs** (`:DiffBandit diff`, `commit`, `show`, `compare`)
  with rename tracking (`hg status -C`).
- **Commit panel** with file-level selection (`<Space>` selects files for the
  next `hg commit`, automatically running `hg add` on selected untracked files;
  `:w` commits selected files or all tracked changes if none are selected;
  amend via `hg commit --amend`), worktree discard (`hg revert`), untracked
  file deletion, and `.hgignore` append.
- **Commit Log & DAG** (`:DiffBandit log`) with commit detail inspector,
  `hg graft` (`y`), and `hg backout` (`v`).
- **Branches & Bookmarks** (`:DiffBandit branches`) with `hg update`,
  `hg bookmark`, `hg merge`, `hg pull`, and `hg push`.
- **3-way merge conflicts**: `hg resolve --list` entries open the 3-way merge
  view using `ancestor(p1(), p2())`, `p1()`, and `p2()`; saving writes the
  working tree and runs `hg resolve -m`.

Current limits:
- Hunk-level staging is not supported in Mercurial (since `hg` has no Git-style
  index); discarding individual hunks back into the working tree works normally.
- Git-only workspaces (`stashes`, `reflog`, interactive `rebase`) are disabled.

## Default Keys

Press `g?` in any DiffBandit window to see its keys. The list comes from
the window's live mappings, so it reflects your remaps, and it explains the
compact diff header and the panel's staged symbols. Headers show a `g? help`
hint; set `navigation.help_key = false` to turn both off. Every mapping also
has a `DiffBandit: ...` description, so which-key and `:map` list them.

Inside a diff view:

| Key | Action |
| --- | --- |
| `]c` | Next hunk |
| `[c` | Previous hunk |
| `]f` | Next changed file in a Git queue |
| `[f` | Previous changed file in a Git queue |
| `]r` | Next (older) commit in a review opened from the log |
| `[r` | Previous (newer) commit in a review opened from the log |
| `gzg` | Show or hide the log docked in a review opened from it |
| `L` | Focus the docked log (from the diff or commit panel) |
| `[d` | Align both panes to the top of the documents |
| `]d` | Align both panes to the bottom of the documents |
| `]s` | Snap the other pane to the cursor line |
| `gf` | Open the file in a new tab at the cursor line; a Git or jj review opens the working-tree file at the matching line (`navigation.open_file_key`, `navigation.open_file_cmd`) |
| `C` | Open or focus the commit panel for the current Git file |
| `gzp` | Show or hide the commit panel |
| `gzf` | Toggle folding unchanged lines (`ui.fold.toggle_key`; `za`/`zo`/`zc`/`zR`/`zM` mirror across panes) |
| `<Space>` | Toggle stage for the active Git hunk (`actions.keys.toggle_stage`) |
| `>>` | Apply the left side to the right target |
| `<<` | Apply the right side to the left target |
| `>>` / `<<` in Visual mode | Editable diffs: apply every hunk the selection touches |
| `g>` | Editable diffs: apply the left side to every other hunk, keeping only the one under the cursor (`jj squash -i`, `jj split`) |
| `g<` | Editable left side: apply the right side to every other hunk |
| `u` | Undo the last DiffBandit hunk action |
| `q` | Close the current DiffBandit view (`navigation.close_key`) |
| `g?` | Show the keys of the current window (`navigation.help_key`) |

At a file boundary, `]c` and `[c` first notify that the next press will move to
the next or previous file. This keeps hunk navigation deliberate while still
making multi-file Git review quick. Set `navigation.confirm_file_boundary` to
`false` to move on the first press instead.

## Folder Diff

Open a read-only recursive folder comparison with:

```vim
:DiffBandit folder path/to/left path/to/right
```

DiffBandit scans both folder trees, aligns matching relative paths, and compares
same-size files with an external digest command such as `md5sum`, `md5`, or
`shasum`. File contents are not read into Lua during folder comparison; the
ordinary text or hex diff is loaded only when you open a file row.

Default folder keys:

| Key | Action |
| --- | --- |
| `<CR>` / `o` | Open the selected file pair, or toggle a directory |
| `]c` / `[c` | Next or previous visible difference |
| `<Space>` / `za` | Expand or collapse the selected directory |
| `zR` / `zM` | Expand or collapse all directories |
| `s` | Change the status filter |
| `R` | Refresh the folder comparison |
| `q` | Close the folder diff |
| `<<` | Editable folders only: make the right file or directory match the left |
| `u` | Editable folders only: undo the last `<<` |

In an editable folder diff (`diffbandit edit`, which `jj split` and
`jj squash -i` open), `<<` on a row takes the left side for the whole entry: a
file only on the right is removed, one only on the left is restored, and a
changed one is reset to the left version. On a directory it does this for
everything inside. Under `jj split` that moves the entry out of the first
commit without opening it.

Inside a file opened from it, `>>` drops one hunk from the right side. To pick
a single hunk out of many, put the cursor on it and press `g>`: every other
hunk takes the left side in one undo step, so only that hunk is squashed or
split out. To drop a run of hunks instead, select their lines and press `>>`:
every hunk the selection touches takes the left side, also in one undo step.

When a file row is opened, it appears as a child DiffBandit file diff. Pressing
`q` in that child diff returns to the original folder comparison with the row
selection restored.

## Commit Panel

Open the panel with `:DiffBandit commit`, or press `C` from a Git diff
opened by `:DiffBandit git`.

Set `git.show_staging_controls = false` to hide the commit editor, staging
indicators and staging shortcuts. The file list and commit details stay visible.
This changes only the UI. Explicit staging commands, discard and file deletion
remain available. Saving a resolved Git conflict still stages the resolution.

The file open in the diff is marked with a bar and a highlighted row
(`DiffBanditPanelCurrent`, `DiffBanditPanelCurrentMarker`) that follows `]f`/`[f`
and every other file switch, and focusing the panel puts the cursor on it.

| Key | Action |
| --- | --- |
| `j` / `k` | Move through changed files and preview the selected file |
| `<CR>` | Focus the diff for the selected file |
| `]c` / `[c` | Navigate hunks in the selected file preview |
| `J` / `K` | Scroll the previewed diff half a page down or up, keeping the cursor in the panel (a count scrolls that many half pages; `git.panel.keys.scroll_diff_down` / `scroll_diff_up`) |
| `<Space>` | Toggle staged state for the selected file |
| `a` | Open file actions for the selected file |
| `gf` | Open the selected file in a new tab at the active hunk (the first, or the one `]c`/`[c` moved to) |
| `cc` | Focus the commit message window |
| `<Space>` in the commit message window | Toggle amend mode (`git.panel.keys.toggle_amend`; a key other than `<Space>` and the file stage key also works in the file list) |
| `:w` in the commit message window | Commit staged changes |
| `R` | Refresh the panel |
| `gzp` | Hide the panel, keeping the diff open |
| `q` | Close the whole view (diff, merge resolver, or standalone panel) |

`q` closes the view the same way from the panel and the diff panes, as does
`:DiffBandit close`. An unfinished commit message is kept: closing the view
saves it for the repository, and the next commit panel opened there restores
it. Committing clears it.

Moving the panel selection between a merge conflict and a changed file swaps
the view in place, in the same tab.

The panel validates empty commit messages and missing staged changes before
committing, and rejects commits while merge conflicts remain unresolved. In
amend mode, the panel compares against the previous commit so the file state
reflects what the amended commit would contain.

File actions include staging, unstaging, discarding unstaged tracked changes,
restoring deleted tracked files, deleting untracked files, and adding useful
`.gitignore` patterns for untracked files.

## Merge Conflicts

Conflict files appear in a `Merge Conflicts` group above normal changes in the
commit panel. Selecting a conflict opens a three-pane resolver:

- left: local/current Git stage (`ours`), read-only
- center: editable result, initialized from the base stage
- right: remote/incoming Git stage (`theirs`), read-only

Default merge keys:

| Key | Action |
| --- | --- |
| `]c` / `[c` | Next or previous conflict |
| `>>` | Accept local/current into the result |
| `<<` | Accept remote/incoming into the result |
| `gb` | Accept both sides, local then remote |
| `gA` | Apply non-conflicting changes from both sides |
| `gs` | Resolve the conflict at the cursor if it is simple |
| `gS` | Resolve every simple conflict in the file |
| `]s` | Snap the other two panes to the cursor line |
| `gzp` | Toggle the commit panel |
| `gzh` | Toggle the left (local) pane |
| `gzl` | Toggle the right (remote) pane |
| `gza` | Show all hidden panes and the panel |
| `gzf` | Toggle folding unchanged lines across all three panes |
| `:w` in the result pane | Write the result and mark the file resolved with `git add` |

Hiding panes gives the remaining panes the reclaimed width — useful for
focusing on the editable result when screen space is tight. The center result
pane is always visible.

A conflict is simple when both sides changed the same lines but their
word-level edits don't collide, like IntelliJ's "Resolve simple conflicts":

```text
base:   foo(a, b)
local:  foo(a, b, c)
remote: bar(a, b)
result: bar(a, b, c)
```

`gs` resolves the conflict at the cursor and `gS` every simple conflict in the
file. Edits collide when they overlap, touch, or only whitespace separates them;
a second pass ignores whitespace, so one side's reindent doesn't block the other
side's real change (`merge.simple_resolve.ignore_whitespace = false` turns that
pass off). Conflicts already accepted or edited by hand are left alone, the
result header counts the auto-resolved ones, one `u` reverts a whole `gS`, and
nothing is staged until `:w`. `merge.auto_resolve_simple = true` runs `gS` when
a conflict file opens, and `merge.auto_apply_non_conflicting = true` runs `gA`.

DiffBandit warns when conflict stages have mixed line endings, but it does not
normalize them automatically.

## Hunk Actions

Git hunk actions operate on the active hunk in the right-side document pane:

- `<Space>` stages an unstaged hunk or unstages an already staged hunk in `all`
  mode.
- `>>` applies the left side of the hunk to the right target.
- `<<` applies the right side of the hunk to the left target.
- `u` undoes DiffBandit apply/stage actions in reverse order for the current
  file.

Staged hunks show an indicator next to the right-side line numbers. The default
symbols are plain Unicode squares so the UI remains usable without a patched
font.

## Binary Files

Binary files render as a read-only hex diff by default. Configure the hex view
with:

```lua
require("diffbandit").setup({
  ui = {
    hex = {
      enabled = true,
      bytes_per_row = 16,
      max_bytes = 65536,
      show_ascii = true,
      show_offsets = true,
    },
  },
})
```

Set `ui.hex.enabled = false` to show a compact binary-file notice instead.

## Configuration

Default setup:

```lua
require("diffbandit").setup()
```

Example with common customizations:

```lua
require("diffbandit").setup({
  diff = {
      ignore_whitespace = false,
  },
  navigation = {
    initial_focus = "right",
    align_on_jump = true,
    align_strategy = "change_top",
    hunk_keys = {
      next = "]c",
      prev = "[c",
    },
    document_keys = {
      top = "[d",
      bottom = "]d",
    },
    snap_key = "]s",
    -- Close key shared across views (diff, log, branches, stashes, reflog,
    -- ops, rebase, PR browser, popups) and default for panel/folder/merge.
    close_key = "q",
    help_key = "g?",
    open_file_key = "gf",
    open_file_cmd = "tabedit",
  },
  vcs = {
    prefer = "auto", -- "auto" (jj / hg / git), "git", "jj", or "hg"
  },
  jj = {
    default_mode = "unstaged", -- or "all"
  },
  git = {
    show_staging_controls = true,
    default_mode = "all",
    include_untracked = true,
    find_renames = true,
    file_keys = {
      next = "]f",
      prev = "[f",
    },
    log_keys = {
      next = "]r", -- older commit in the log
      prev = "[r", -- newer commit in the log
      toggle_dock = "gzg", -- show or hide the docked log
      focus_dock = "L",    -- focus the docked log
    },
    log = {
      details = true,            -- detail pane beside the log
      details_width = 0.4,       -- fraction of the log window it takes
      details_min_columns = 100, -- narrower logs open without it
      dock = true,               -- reviews replace the log and dock it below
      dock_height = 12,
      follow = true,             -- moving in the dock opens that commit
      follow_debounce_ms = 150,
      keys = {
        toggle_details = "p",
        refresh = "R",
        focus_diff = "<Tab>", -- in a review's dock: back to the diff
        focus_panel = "C",    -- in a review's dock: the commit panel
      },
    },
    panel = {
      width = 42,
      commit_height = 10,
      preview_on_cursor = true,
      view = "list", -- or "tree"; toggle in the panel with `t`
      tree = {
        indent = 2,
        icons = { open = "▾", closed = "▸" },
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
        close = "q",
        scroll_diff_down = "J", -- scroll the previewed diff from the panel
        scroll_diff_up = "K",
      },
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
    },
  },
  ui = {
    -- Connector core width. Defaults fix the gutter at 9 columns
    -- (min == max). Raise connector_max_width to allow once-per-document
    -- pressure expansion; set both equal for a different fixed width.
    connector_width = 9,
    connector_max_width = 9,
    scroll_debounce_ms = 16,
    -- Scrolling one source pane scrolls the other through the diff; it holds
    -- at an added/deleted block's origin. false scrolls each pane on its own.
    scroll_lock = true,
    -- Scrolling one source pane sideways shows the same columns in the other.
    horizontal_scroll_lock = true,
    -- Fold unchanged lines outside hunks in diff and 3-way merge views.
    fold = {
      enabled = false,
      context = 3,
      min_lines = 3,
      toggle_key = "gzf",
    },
    -- "auto" | "kitty" | "cells" (see Image connectors below).
    connector_renderer = "auto",
    kitty = {
      transmission = "auto", -- "auto" | "file" | "direct"
      compress = true,
      probe_timeout_ms = 300,
      passthrough = "auto", -- "auto" | "tmux" | "none"
      tmux_terminals = nil, -- terminals trusted behind tmux (default Ghostty, Kitty)
      tmux_passthrough_all = true, -- see tmux below
      max_image_px = 4000000,
      cell_px = nil, -- { w, h } override; measured via the tty, else a 20x40 (HiDPI) estimate
      divider_width = 1.45, -- curve width in line heights (IntelliJ's 24px divider)
      insertion_line = { thickness = 1 / 18, offset = 1 / 18 }, -- matches the terminal underline
      image_colorspace = "auto", -- "srgb" | "display-p3" (auto: P3 for Ghostty on macOS)
    },
    split_blend = 0.3,
    overview = {
      enabled = true,
      width = 1,
      cursor = true,
    },
    status = {
      enabled = true,
      icons = "auto",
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
  actions = {
    keys = {
      toggle_stage = "<Space>",
      apply_left = ">>",
      apply_right = "<<",
      apply_left_others = "g>",
      apply_right_others = "g<",
      undo = "u",
    },
    staged_indicator = {
      unstaged = "□",
      staged = "▣",
    },
  },
})
```

Theme colors are derived from the active colorscheme's diff highlight groups.
Use `ui.theme.colors` for semantic color overrides, or `ui.theme.highlights` to
override specific `DiffBandit*` highlight groups.

Transparent colorschemes (a `Normal` group with no background) keep the panes
and gutters see-through with no extra configuration: context rows, gutters,
splits, panels and status strips paint no background, while the
add/delete/change bands stay opaque. The bands are still blended against a
background color. Without one, DiffBandit picks a neutral dark or light color
based on `'background'`; set `ui.theme.background` (hex or a color name) to your
terminal's background to tune the bands to it exactly. `ui.theme.transparent = true` forces
see-through panes on an opaque theme, and `false` paints `ui.theme.background`
(or the fallback) instead.

### Live reload

Diffs and the commit panel can follow changes made outside Neovim, such as a
formatter, a coding agent, or `git add` in another terminal. It is off by
default:

```lua
require("diffbandit").setup({
  live_reload = {
    enabled = true,
    debounce_ms = 100,           -- quiet time after a file event
    fallback_interval_ms = 5000, -- see below; 0 disables it
  },
})
```

- It covers two-file diffs, `:DiffBandit orig`, working-tree diffs in Git, jj and
  hg, and the commit panel. Merge, folder, log, branch, revision and PR views
  are refreshed by hand as before.
- A buffer without unsaved edits is re-read, whatever `'autoread'` says, and
  `u` undoes the re-read, also in files longer than `'undoreload'`. **A buffer
  with unsaved edits is never touched**; you get a message instead, and the
  file is read once the edits are undone.
- Reloads wait until you have paused typing and scrolling, and only the current
  tab is watched. Repository scans for Git run in the background.
- On Linux, file events cannot cover a whole directory tree, so a check every
  `fallback_interval_ms` finds changes in directories that are not watched.
- In a jj repository, a change to a file that is not in the list yet snapshots
  the working copy, as any `jj` command does, and that records an operation.
  Where file events miss the change, it appears after the next `jj` command or
  `R`.
- If the repository cannot be read several times in a row, you get a message and
  scans stop until something changes again.
- In very large jj and hg repositories a reload can pause Neovim, like `R`.

### Image connectors (Kitty graphics)

With `ui.connector_renderer = "auto"` (the default), DiffBandit probes the
terminal for the [Kitty graphics protocol](https://sw.kovidgoyal.net/kitty/graphics-protocol/)
when a diff opens. It sends a capability query followed by a device-attributes
sentinel, so detection does not depend on terminal names (tmux is the
exception, see [tmux](#tmux)). When the terminal answers, each connector is drawn as an anti-aliased image of filled bezier
ribbons between the two panes, modelled on IntelliJ's diff divider. The curve
also replaces the wedge glyphs in the number-pane edge columns. Otherwise the
cell renderer draws the connector with glyphs and underlines. Its number panes
and core still read as one gutter: a one-column float over each separator
between them continues the core's bands and underlines, so routes run straight
into the triangles and wedges. The separators between each document and its
number pane keep their line on plain rows and take the band color (or the
insertion underline) where a band crosses, so bands run unbroken from one
document to the other.

- The image is shown through Unicode placeholder cells in a small, static,
  non-focusable float laid over the gutter from one wedge column to the other.
  The float covers the window separators, so ribbons run unbroken from the
  number panes through the connector. Its text never changes while scrolling:
  only the image does. It follows splits and resizes and closes with its pane.
- The separators between each number pane and its document keep their line on
  context rows. On band rows they take the band color, and on an insertion
  point they carry the origin row's underline, so every band and insertion
  line runs unbroken from one document to the other.
- Sizing follows IntelliJ's side-by-side divider (24px beside a ~16.5px
  line, so about 1.45 line heights). The connector core shrinks to the fewest
  cells that hold a curve that wide. The band runs flat across the number-pane
  edge columns and curves only in the middle, using IntelliJ's control points
  (30%/70%) and 1px strokes. Insertion lines match the terminal underline
  they continue (`ui.kitty.insertion_line`, in line-height fractions). `ui.kitty.divider_width`
  (in line heights) makes it wider. Unlike IntelliJ, the active chunk keeps an
  outline.
- Ghostty on macOS shows image pixels as Display P3 but converts text colors
  from sRGB, so the same color would look more saturated in the curve than in
  the panes. `ui.kitty.image_colorspace = "auto"` converts the ribbon palette
  for Ghostty on macOS. Set `"srgb"` if your Ghostty uses
  `window-colorspace = display-p3`.
- The cell size is measured from the tty (or tmux). Without it (common over
  SSH), images use a 20x40 HiDPI estimate scaled down by the terminal. Set
  `ui.kitty.cell_px` to match your font exactly.
- Repaints ride the same debounced viewport path as the cell renderer. The rail
  solver is skipped entirely, and an image is re-sent only when the ribbon
  geometry, size, or theme changes.
- Images go through a temp file when the terminal can read one (local), and as
  zlib-compressed chunked data otherwise (SSH, remote multiplexers).
- `"kitty"` forces the image renderer and `"cells"` disables it. You can also
  set `vim.g.diffbandit_connector_renderer` or
  `DIFFBANDIT_CONNECTOR_RENDERER`.
- If the terminal rejects an image later, every open view falls back to cells.
- Zellij (0.45) has no Unicode placeholder support, so it uses the cell
  renderer. Ribbons will be detected once it adds them (zellij-org/zellij#5531).
- Neovim instances sharing one terminal (e.g. tmux panes) use separate image
  ids. Closing a view deletes only its own images.

#### tmux

Ribbons work inside tmux 3.3+ when the terminal running tmux supports them
(tested with Ghostty and tmux 3.8). Add this to `~/.tmux.conf`, then reload it
and reattach, because tmux applies `terminal-features` only when a client
attaches:

```tmux
set -g allow-passthrough on
set -as terminal-features ',xterm-ghostty:RGB'   # ',xterm-kitty:RGB' for Kitty
set -g focus-events on   # recommended: ribbons are re-sent when you return
```

- tmux does not pass the terminal's answer back, so detection asks tmux
  instead. Ghostty and Kitty are recognised; add other terminals with
  `ui.kitty.tmux_terminals`.
- tmux drops images sent while a pane is hidden, so DiffBandit sets
  `allow-passthrough all` on its own pane and restores it on exit (unless you
  changed it meanwhile). Opt out with `ui.kitty.tmux_passthrough_all = false`.
- Images can still be lost while no client shows the session (switched away,
  detached). They are re-sent when Neovim's pane regains focus, so keep focus
  events on. Without them, DiffBandit re-sends on a later key press, which can
  miss a switch made within a fraction of a second of typing.
- Reattaching from a terminal without graphics switches to cells until you
  return.
- Limitations: tmux does not pass terminal errors back, so a rejected image
  cannot trigger the fallback to cells. Every client attached to the session
  must support Kitty graphics. Nested tmux and screen are not supported.

If ribbons do not appear, `:lua print(require("diffbandit.kitty.detect").status())`
shows the reason:

| Reason | Fix |
| --- | --- |
| `probe timed out` | the terminal has not answered the graphics query; a late answer still switches to ribbons |
| `tmux allow-passthrough is off` | `set -g allow-passthrough on`, then press a key in Neovim |
| `tmux client lacks the RGB feature` | add the `terminal-features` line above and reattach |
| `… is not a known Kitty graphics terminal` | add it to `ui.kitty.tmux_terminals` |
| `tmux … is too old` | upgrade to tmux 3.3+ |
| wrong ribbon size or offset | set `ui.kitty.cell_px = { w, h }` |

`DIFFBANDIT_PERF=1` adds `kitty curves/raster/transmit` stage timings to the
render log. `tools/bench_kitty.lua` compares repaint cost against the cell
renderer.

### vim-fugitive

DiffBandit's views follow `:Git mergetool`, `:Git difftool`, and `:Gclog` quickfix
lists, and its Git commands work from fugitive's buffers. See
`:help diffbandit-fugitive`. To open DiffBandit from fugitive's own commands:

```lua
require("diffbandit").setup({
  fugitive = {
    auto_open = true, -- or { mergetool = true, difftool = true, dd = true }
  },
})
```

### Diff matching & optional native Rust core

Change blocks are computed by a port of the diff engine behind IntelliJ IDEA's
viewer (Apache 2.0, from `intellij-community`): whitespace-agnostic primary
matching that ignores "unimportant" lines (braces, blanks) so they cannot drag
the alignment, boundary sliding toward empty lines, exact re-alignment of
whitespace-equal lines, and word-driven sub-block splitting and intra-line
emphasis. Block boundaries match IntelliJ's output exactly (verified against
the real engine on a large corpus). `diff.ignore_whitespace = true` selects the
whitespace-ignoring comparison policy (whitespace-only changes disappear from
the diff).

When the companion native Rust library (`libdiffbandit_ffi` from
[`diffbandit`](https://github.com/CoreyKaylor/diffbandit)) is installed or
pointed to via `DIFFBANDIT_FFI_LIB`, `diffbandit.nvim` automatically uses it
over LuaJIT FFI to accelerate line/word diffing, simple 3-way conflict
resolution, Kitty ribbon & pixel minimap rasterization, and commit/fork DAG
layout.

Install or inspect the optional prebuilt native library at any time:

- `:DiffBandit native install` — downloads the compact (`~436–505 KB`) prebuilt
  `libdiffbandit_ffi` archive for your platform from GitHub Releases, verifies
  its SHA-256 checksum and C ABI version, and installs it into `<plugin>/lib/`
  (or `stdpath("data")/diffbandit/lib/` if the plugin directory is read-only).
  Pass `--force` (or `:DiffBandit! native install`) to force reinstall, a tag
  name (e.g. `v0.3.0`), or `--source` to compile from a local/sibling
  `diffbandit` checkout with `cargo`.
- `:DiffBandit native status` — shows the active backend (`rust` or `lua`),
  resolved library path, and ABI version.

Whenever the native library is absent (or `DIFFBANDIT_NATIVE=0` /
`vim.g.diffbandit_native = false` is set), every feature — including Kitty
bezier ribbons, graphs, workspaces, and merges — falls back seamlessly to 100%
pure Lua.

## Lua API

In a two-file view the right pane is the real file buffer: `>>` copies the
current hunk into it as an ordinary edit, `u` undoes it and `:w` saves.
With `editable_left = true` the left pane is the real file buffer too, and
`<<` copies the current right hunk into it. Each action changes only its
target buffer; unsaved buffers survive closing the view. If a file changes on
disk after it was read, hunk actions into it stop until you reload it (`:e`),
or [live reload](#live-reload) does so for you.
Diffing a file against itself keeps the left side read-only. The option is off
by default and does not change Git diff sessions.

```lua
local diffbandit = require("diffbandit")

diffbandit.setup({})
diffbandit.files("left.txt", "right.txt")
diffbandit.files("source.txt", "live.txt", { editable_left = true }) -- opt-in two-way file editing
diffbandit.buffers(left_bufnr, right_bufnr, { editable_left = true }) -- opt-in two-way buffer editing
diffbandit.orig(bufnr)                     -- buffer vs. the file on disk (0 = current)
diffbandit.folder_diff("left-dir", "right-dir")
diffbandit.git({ mode = "all" })
diffbandit.git_file(nil, { mode = "all" })
diffbandit.git_menu({})
diffbandit.git_log({ all = true, max_count = 50 })
diffbandit.git_branches({})
diffbandit.git_stashes({})
diffbandit.git_rebase("main", {})
diffbandit.git_reflog({})
diffbandit.jj_ops({})
diffbandit.git_commit("HEAD")
diffbandit.git_compare("main", "feature")
diffbandit.git_compare_branches({})
diffbandit.git_checkout("feature")
diffbandit.merge("path/to/conflicted-file")
diffbandit.merge_files({ base = "B", left = "L", right = "R", output = "O" }) -- external 3-way merge
diffbandit.commit_panel({})
diffbandit.git_panel({})             -- working-tree changes, panel open on the first file
diffbandit.launch({ "main...HEAD" }) -- what bin/diffbandit runs (git diff-style args)
diffbandit.install_native({})        -- download (or `{ from_source = true }`) prebuilt libdiffbandit_ffi
diffbandit.uninstall_native()        -- remove managed native lib and fall back to pure Lua
diffbandit.native_status()           -- inspect active backend (`rust` / `lua`), path, and ABI version

-- Predicates. `is_running()` is the current tab (2-way, merge, or folder).
-- Tabpage ids and bufnrs are both integers, so overloads take a table:
if diffbandit.is_running() then end                          -- current tab
if diffbandit.has_session() then end                         -- same, named
if diffbandit.is_running({ tab = tabpage }) then end         -- that tab
if diffbandit.has_any_session() then end                     -- any tab
if diffbandit.is_running({ any = true }) then end            -- same
if diffbandit.owns_buffer(bufnr) then end                    -- session/panel owns buf
if diffbandit.is_running({ buf = bufnr }) then end           -- same
if diffbandit.is_running({ panel = true }) then end          -- current tab, include commit_panel
if diffbandit.is_running({ any = true, panel = true }) then end

-- Session snapshot getters (fresh, curated copies; never live state).
diffbandit.get_session()               -- current-tab snapshot, or nil
diffbandit.get_session(tabpage)        -- that tab
diffbandit.get_sessions()              -- all live sessions, sorted by tabpage
diffbandit.get_session_files()         -- { file_index, file_count, files }, or nil
diffbandit.goto_file(path)             -- current-tab queue: jump to the matching entry
diffbandit.goto_file(tabpage, path)    -- that tab
```

Hunk actions are also exposed as Lua functions:

```lua
diffbandit.toggle_stage_hunk()
diffbandit.stage_hunk()
diffbandit.unstage_hunk()
diffbandit.discard_hunk()
diffbandit.apply_left_hunk()
diffbandit.apply_right_hunk()
diffbandit.undo()
```

### Events

DiffBandit emits `User` autocmds that other plugins can react to:

- `DiffBanditSessionOpen` — a diff, merge, or folder session opened
- `DiffBanditSessionClose` — a session closed
- `DiffBanditFileChanged` — the active file changed in a queue-backed session
- `DiffBanditQueueChanged` — the file queue changed

Each event carries a documented `data` table. See `:help diffbandit-events`
for the full reference and a subscription example.

## Testing

Run everything (unit specs and integration tests, in parallel):

```bash
nvim -l tests/run_all.lua
```

The first run fetches [mini.test](https://github.com/nvim-mini/mini.test)
into `deps/` (`tests/deps.sh`). `DIFFBANDIT_TESTS=scroll,git` runs only the
matching jobs; `DIFFBANDIT_JOBS=N` sets the worker count.

Some cases need [jj](https://github.com/jj-vcs/jj) or
[lua-language-server](https://github.com/LuaLS/lua-language-server) on
`PATH` and skip without them. Skipped cases are listed in the summary; with
`CI` set, or `DIFFBANDIT_NO_SKIP=1`, a skip fails the run.

The integration tests (`tests/integration/test_*.lua`) drive headless child
Neovim instances and read the drawn screen cell by cell, including colors, so
they verify connector geometry, backgrounds, underline spans, Git actions,
commit panel behavior, binary diffs, and scrolling behavior without a
terminal. `tests/smoke/tmux.sh` repeats one check in a real TUI under tmux.

## Acknowledgments

Huge thanks to [JetBrains](https://www.jetbrains.com/) for open-sourcing the
diff engine that powers IntelliJ IDEA and the rest of their IDEs
([`intellij-community`](https://github.com/JetBrains/intellij-community),
Apache 2.0). DiffBandit ports that line- and word-level comparison pipeline to
Lua so change blocks, boundary sliding, and intraline emphasis match what the
IDE shows.

The project is heavily inspired by the side-by-side diff experience in JetBrains
IDEs: documents that keep their own shape and line numbers, a middle corridor
that explains the relationship, and routing that stays readable as you scroll.
A terminal is a different medium — fixed cells, no freeform canvas — but the
goal has been to keep as much of that behavior as the medium allows,
not to flatten it into a traditional unified or forced-alignment view.

See [Diff matching](#diff-matching--optional-native-rust-core) for the technical mapping to the upstream
engine.

## License

diffbandit.nvim is licensed under the Apache License, Version 2.0. See
[`LICENSE`](LICENSE).
