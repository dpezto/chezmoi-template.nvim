# chezmoi-template.nvim

Neovim plugin that makes chezmoi source files editable natively: treesitter
injection of the target language into `*.tmpl` gotmpl buffers, format through
the template, live preview, diagnostics, blink completion, and transparent
encryption.

## Commands

- `make test`: headless nvim suite (`tests/run.lua`). Run before every commit.
- `make smoke`: end to end in a throwaway chezmoi env. Needs `chezmoi` on PATH,
  gpg optional. Not in CI.
- `stylua lua plugin tests`: format. CI runs `stylua --check lua plugin tests`
  (config in `stylua.toml`).
- `COVERAGE=1 make test` writes `luacov.stats.out` (luacov must be on
  `LUA_PATH`, config in `.luacov`).

## Tests

Behavior a user can hit gets a test that fails without the change. Codecov is
informational: its PR comment lists uncovered patch lines, so cover the ones
that are real behavior. Defensive guards and unreachable branches may stay
uncovered; say why in the PR.

## Architecture

- `plugin/chezmoi-template.lua`: guards `vim.g.loaded_chezmoi_template`, calls
  `setup(vim.g.chezmoi_template or {})` once.
- `lua/chezmoi-template/init.lua`: config plus a three-stage load. `setup()`
  merges opts; `_register()` adds filetype detection, the `inject-chezmoi!`
  directive, and light triggers; `_activate()` requires the modules and creates
  the real autocmds on the first template open or `:Chezmoi*` command.
- `resolve.lua`: every chezmoi CLI call and its caching (source dir, target
  path, managed set, data). `is_managed` is a source-dir prefix check.
- `inject.lua`: the `inject-chezmoi!` directive and `seed_buffer`.
- `commands.lua`: user commands, apply on save, notify on open, redirect, preview.
- `format.lua`, `blink.lua`, `icons.lua`, `diagnostics.lua`, `encryption.lua`,
  `picker.lua`, `health.lua`: feature modules, each with `setup()`.

## Rules

- Every chezmoi call goes through `resolve.lua`. Feature modules never spawn
  `chezmoi`, so caching and invalidation stay in one place.
- Registration stays cheap; heavy work belongs in `_activate()`. Exception: the
  `inject-chezmoi!` directive registers in `_register()`, or plugins parsing
  gotmpl trees before activation hit `E5108: No handler for inject-chezmoi!`.
- Tests fake `chezmoi` at the `vim.system` boundary (CLI stub block in
  `tests/run.lua`); CI has no real binary. New CLI-touching code adds a stub
  reply and an assertion there.
- Autocmds pass `ev.file` or `ctx.file` to `is_managed`, never
  `nvim_buf_get_name`, which resolves symlinks (`/tmp` to `/private/tmp` on
  macOS) and stops matching chezmoi's source-dir paths.
- Windows: `vim.fs.normalize` both sides before comparing or `:match`-ing any
  path; a raw `ev.file` is backslashed. Path assertions in tests go through
  the `bufname()` helper. CI runs on `windows-latest`, and UNC and backslash
  cases are gated behind `has("win32")`.
- Minimum Neovim 0.10. Without `chezmoi`, degrade to plain gotmpl highlighting
  with no errors.
- Commits and PR titles follow Conventional Commits (CI checks titles);
  release-please (`release-type: simple`) computes versions.
- `after/queries/gotmpl/matchup.scm` is mirrored in vim-matchup PR #446. Keep
  both in sync until it lands upstream.
