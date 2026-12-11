-- Path/filetype resolution for chezmoi source files.
-- Pure name resolution (attribute stripping) needs no CLI; deploy-target lookups
-- go through the chezmoi binary and are cached so each file costs one spawn.
local M = {}

function M.has_chezmoi()
  return vim.fn.executable("chezmoi") == 1
end

-- The one place chezmoi is spawned (feature modules must not call vim.system
-- for chezmoi directly). opts goes to vim.system verbatim — pass {} for raw
-- bytes (encryption round-trips), { text = true } for text output. Async when
-- cb is given; sync callers chain :wait().
function M.chezmoi(args, opts, cb)
  local cmd = { "chezmoi" }
  vim.list_extend(cmd, args)
  return vim.system(cmd, opts, cb)
end

-- Strip chezmoi source-state attribute prefixes/suffixes from a path, returning
-- the deployed target path (e.g. private_dot_zshrc.tmpl -> .zshrc). Pure string
-- transform: works without the chezmoi binary and on paths outside the source dir.
function M.resolve_path(name)
  -- normalize converts `\` to `/` on Windows. The path root must survive as a
  -- prefix, not be attribute-stripped as a path component: a drive letter
  -- ("C:/"), a UNC share ("//server/share"), or the POSIX root ("/"). The
  -- drive/UNC matches can't hit a normal Unix path (those begin with "/"), so
  -- this needs no has("win32") gate and stays exercised on the Linux/macOS CI.
  name = vim.fs.normalize(name)
  -- The prefix must end in "/" so `prefix .. concat(parts, "/")` keeps the
  -- separator (gmatch drops the leading slash of the remainder). "C:/" and "/"
  -- already do; the UNC root is captured with its trailing slash for the same
  -- reason (a bare "//server/share" with no file under it is not a real source
  -- path — source_dir always has a trailing slash).
  local prefix = name:match("^%a:/") -- C:/…
    or name:match("^//[^/]+/[^/]+/") -- //server/share/ (UNC root)
    or (name:sub(1, 1) == "/" and "/") -- POSIX root
    or ""
  local parts = {}
  for part in name:sub(#prefix + 1):gmatch("[^/]+") do
    -- literal_ ends attribute parsing: strip it and take the rest verbatim
    -- (chezmoi does NOT interpret dot_/.tmpl/etc. after it — literal_dot_x -> dot_x).
    local literal = false
    local changed = true
    while changed do
      changed = false
      if part:match("^literal_") then
        part = part:sub(#"literal_" + 1)
        literal = true
        break
      end
      -- scripts: run_[once_|onchange_][before_|after_]name. before_/after_ are
      -- attributes only in this position — a regular file named before_x.txt
      -- keeps its name.
      local script = part:match("^run_once_(.+)") or part:match("^run_onchange_(.+)") or part:match("^run_(.+)")
      if script then
        part = script:gsub("^before_", ""):gsub("^after_", "")
        changed = true
      end
      local new_part = part
        :gsub("^private_", "")
        :gsub("^readonly_", "")
        :gsub("^executable_", "")
        :gsub("^create_", "")
        :gsub("^modify_", "")
        :gsub("^remove_", "")
        :gsub("^symlink_", "")
        :gsub("^encrypted_", "")
        :gsub("^exact_", "")
        :gsub("^external_", "")
        :gsub("^empty_", "")
      if new_part ~= part then
        part = new_part
        changed = true
      end
    end
    if not literal then
      part = part:gsub("^dot_", ".")
      -- a .literal suffix stops suffix parsing: foo.tmpl.literal -> foo.tmpl
      local lit = part:gsub("%.literal$", "")
      if lit ~= part then
        part = lit
      else
        part = part:gsub("%.age$", ""):gsub("%.asc$", ""):gsub("%.tmpl$", "")
      end
    end
    table.insert(parts, part)
  end
  return prefix .. table.concat(parts, "/")
end

-- false = resolution failed (distinct from "not resolved yet")
---@type string|false
local source_cache = "unset"

function M.source_dir()
  if source_cache ~= "unset" then
    return source_cache or nil
  end
  local dir = require("chezmoi-template").config.source_dir
  if not dir then
    if not M.has_chezmoi() then
      source_cache = false
      return nil
    end
    local ret = M.chezmoi({ "source-path" }, { text = true }):wait()
    if ret.code ~= 0 then
      source_cache = false
      return nil
    end
    dir = vim.trim(ret.stdout)
  end
  dir = vim.fs.normalize(vim.fn.expand(dir))
  if dir:sub(-1) ~= "/" then
    dir = dir .. "/"
  end
  source_cache = dir
  return dir
end

function M.is_managed(filepath)
  local dir = M.source_dir()
  if not dir then
    return false
  end
  -- fnamemodify(:p) makes a relative buffer name absolute (and expands ~) —
  -- vim.fs.normalize alone leaves a relative path relative, which would fail
  -- this prefix check.
  local normalized = vim.fs.normalize(vim.fn.fnamemodify(filepath, ":p"))
  return normalized:sub(1, #dir) == dir
end

local target_cache = {}

-- True for a source-dir entry chezmoi does not deploy: anything whose path
-- relative to the source dir has a dot-prefixed component. That is chezmoi's
-- own rule — `.chezmoi.<fmt>.tmpl`, `.chezmoiignore`, `.chezmoidata/`,
-- `.chezmoiscripts/`, `.chezmoitemplates/` are source state, and every other
-- dot entry (`.git/`, `.github/`) is skipped outright. Needed because
-- `chezmoi target-path` answers for them anyway: it echoes a plausible
-- $HOME/<name> and exits 0, so callers hand that to `chezmoi apply` and get
-- "not managed".
function M.is_source_state(file)
  local dir = M.source_dir()
  if not dir then
    return false
  end
  local abs = vim.fs.normalize(vim.fn.fnamemodify(file, ":p"))
  if abs:sub(1, #dir) ~= dir then
    return false
  end
  for component in vim.gsplit(abs:sub(#dir + 1), "/", { plain = true }) do
    if component:sub(1, 1) == "." then
      return true
    end
  end
  return false
end

-- Config file template formats chezmoi recognizes during `chezmoi init`.
local CONFIG_FORMATS = { json = true, jsonc = true, toml = true, yaml = true, yml = true }

-- True for the config file template, `.chezmoi.<format>.tmpl` at the root of
-- the source dir. Symlinks are resolved on both sides: a buffer name is already
-- resolved, while the configured or reported source dir need not be.
function M.is_config_template(file)
  local dir = M.source_dir()
  if not dir or not file then
    return false
  end
  local ext = vim.fs.basename(vim.fs.normalize(file)):match("^%.chezmoi%.(%w+)%.tmpl$")
  if not CONFIG_FORMATS[ext] then
    return false
  end
  local function real(path)
    path = vim.fs.normalize(path)
    return vim.fs.normalize((vim.uv or vim.loop).fs_realpath(path) or path)
  end
  return real(vim.fs.dirname(vim.fs.normalize(vim.fn.fnamemodify(file, ":p")))) == real(dir)
end

-- Deployed target path for a source file via `chezmoi target-path`.
-- Returns nil for files with no deploy target (.chezmoitemplates/ partials,
-- special files) or when chezmoi is unavailable. Does not consult
-- `chezmoi managed` (which unpacks every archive external and can block for
-- seconds); callers that must skip undeployed source files use
-- deployed_target() asynchronously.
function M.target_path(file)
  local abs = vim.fs.normalize(vim.fn.fnamemodify(file, ":p"))
  local cached = target_cache[abs]
  if cached ~= nil then
    return cached or nil
  end
  if M.is_source_state(abs) then
    target_cache[abs] = false
    return nil
  end
  if not M.has_chezmoi() then
    return nil
  end
  local ret = M.chezmoi({ "target-path", abs }, { text = true }):wait()
  local target = ret.code == 0 and vim.trim(ret.stdout) or false
  target_cache[abs] = target
  return target or nil
end

-- Warnings chezmoi reports about the current state, e.g. "config file template
-- has changed, run chezmoi init to regenerate config file" after the config
-- template is edited. chezmoi tracks that itself (it hashes the template into
-- its persistent state), so the condition is read from `chezmoi status` stderr
-- rather than recomputed here. Async only: cb receives the warning lines with
-- the "chezmoi: warning:" prefix stripped, or nil when there are none.
function M.warnings(cb)
  if not M.has_chezmoi() then
    return cb(nil)
  end
  M.chezmoi({ "status" }, { text = true }, function(ret)
    local lines = {}
    for line in (ret.stderr or ""):gmatch("[^\r\n]+") do
      local warning = line:match("^chezmoi:%s*warning:%s*(.+)$")
      if warning then
        lines[#lines + 1] = warning
      end
    end
    cb(#lines > 0 and lines or nil)
  end)
end

-- Filetype for a target path.
-- 1. Lua vim.filetype.match covers almost everything.
-- 2. Fallback scratch buffer + :doautocmd BufRead for Vimscript ftdetect globs;
--    real lines are loaded so bigfile-style plugins don't see a 1-line huge file.
function M.target_ft(target)
  local ft = vim.filetype.match({ filename = target })
  if ft and ft ~= "" then
    return ft
  end
  local scratch = vim.api.nvim_create_buf(false, true)
  local escaped = vim.fn.fnameescape(target)
  vim.api.nvim_buf_call(scratch, function()
    vim.cmd("silent! file " .. escaped)
    if vim.fn.filereadable(target) == 1 then
      local lines = vim.fn.readfile(target)
      vim.api.nvim_buf_set_lines(scratch, 0, -1, false, lines)
    end
    vim.cmd("silent! doautocmd BufRead " .. escaped)
  end)
  ft = vim.bo[scratch].filetype
  vim.api.nvim_buf_delete(scratch, { force = true })
  if ft ~= "" then
    return ft
  end
end

local function parse_managed_set(stdout)
  local set = {}
  for line in stdout:gmatch("[^\n]+") do
    set[vim.fs.normalize(line)] = true
  end
  return set
end

-- One `chezmoi managed` spawn -> set of normalized paths, or nil on failure
-- (missing binary, old chezmoi without the path style, no config).
-- --refresh-externals=never prevents network fetches when externals expire.
local function managed_listing(style)
  if not M.has_chezmoi() then
    return nil
  end
  local ret = M.chezmoi(
    { "managed", "--refresh-externals=never", "--path-style", style, "--include", "files" },
    { text = true }
  )
    :wait()
  if ret.code ~= 0 then
    return nil
  end
  return parse_managed_set(ret.stdout)
end

-- Absolute target paths of all managed files (single spawn; O(1) lookups).
local managed_cache

function M.managed_set()
  if not managed_cache then
    managed_cache = managed_listing("absolute") or {}
  end
  return managed_cache
end

-- Absolute *source* paths of all managed files. Returns nil when the listing
-- is unavailable.
---@type table|false|nil
local source_set_cache
local source_set_seq = 0
local source_set_cache_seq = 0

function M.source_set()
  if source_set_cache == nil then
    source_set_seq = source_set_seq + 1
    source_set_cache = managed_listing("source-absolute") or false
    source_set_cache_seq = source_set_seq
  end
  return source_set_cache or nil
end

-- Async state for source_set_cache: coalesces concurrent callers onto one
-- in-flight `chezmoi managed` spawn and re-dispatches waiters on the current
-- generation if invalidate() runs while a listing is in flight.
---@type fun(set: table|nil, seq: integer)[]|nil
local source_set_waiters
local source_set_gen = 0
-- Source files confirmed absent from a fresh `chezmoi managed` listing;
-- cleared on invalidate() so newly-added files resolve.
local undeployed_cache = {}

local function call_waiter(fn, set, seq)
  local ok, err = pcall(fn, set, seq)
  if not ok then
    vim.schedule(function()
      vim.notify(tostring(err), vim.log.levels.ERROR)
    end)
  end
end

local function source_set_async(cb, force)
  if not force and source_set_cache ~= nil then
    return call_waiter(cb, source_set_cache or nil, source_set_cache_seq)
  end
  if source_set_waiters then
    source_set_waiters[#source_set_waiters + 1] = cb
    return
  end
  if force then
    source_set_cache = nil
  end
  local waiters = { cb }
  source_set_waiters = waiters
  local gen = source_set_gen
  source_set_seq = source_set_seq + 1
  local seq = source_set_seq
  M.chezmoi(
    { "managed", "--refresh-externals=never", "--path-style", "source-absolute", "--include", "files" },
    { text = true },
    function(ret)
      vim.schedule(function()
        if source_set_gen ~= gen then
          for _, fn in ipairs(waiters) do
            source_set_async(fn, false)
          end
          return
        end
        local val = ret.code == 0 and parse_managed_set(ret.stdout) or false
        source_set_cache = val
        source_set_cache_seq = seq
        source_set_waiters = nil
        for _, fn in ipairs(waiters) do
          call_waiter(fn, val or nil, seq)
        end
      end)
    end
  )
end

-- Deployed target path for a source file, verified asynchronously against
-- `chezmoi managed` so undeployed source files (e.g. a source-root README.md
-- in .chezmoiignore) resolve to nil without blocking the editor. A miss on a
-- listing started before this request refetches once so freshly added files
-- still resolve. With opts.strict = true, a failed managed listing yields nil
-- rather than falling back to target_path().
function M.deployed_target(file, cb, opts)
  if M.is_source_state(file) or not M.has_chezmoi() then
    return cb(nil)
  end
  local abs = vim.fs.normalize(vim.fn.fnamemodify(file, ":p"))
  if undeployed_cache[abs] then
    return cb(nil)
  end
  local req_seq = source_set_seq
  local strict = opts and opts.strict
  local function on_set(set, seq)
    if not set then
      if strict then
        return cb(nil)
      end
      return cb(M.target_path(abs))
    end
    if not set[abs] then
      if seq <= req_seq then
        return source_set_async(on_set, true)
      end
      undeployed_cache[abs] = true
      return cb(nil)
    end
    cb(M.target_path(abs))
  end
  source_set_async(on_set, false)
end

-- Ordered array of normalized paths for a managed listing style, or nil.
local function managed_array(style)
  if not M.has_chezmoi() then
    return nil
  end
  local ret = M.chezmoi(
    { "managed", "--refresh-externals=never", "--path-style", style, "--include", "files" },
    { text = true }
  )
    :wait()
  if ret.code ~= 0 then
    return nil
  end
  local arr = {}
  for line in ret.stdout:gmatch("[^\n]+") do
    arr[#arr + 1] = vim.fs.normalize(line)
  end
  return arr
end

-- Public: all managed files as { source = <abs>, target = <abs> } pairs.
-- `managed` sorts the two path-styles by different keys, so they can't be
-- zipped by index; instead resolve every target's source in one
-- `source-path <t1> <t2> …` spawn, which emits sources in argument order.
-- Uncached (rare call).
function M.list()
  local targets = managed_array("absolute")
  if not targets or #targets == 0 then
    return {}
  end
  -- ponytail: all targets in one argv; fine for normal repos, could hit ARG_MAX
  -- with thousands of long paths — batch if that ever bites.
  local cmd = { "source-path" }
  vim.list_extend(cmd, targets)
  local ret = M.chezmoi(cmd, { text = true }):wait()
  if ret.code ~= 0 then
    return {}
  end
  local sources = {}
  for line in ret.stdout:gmatch("[^\n]+") do
    sources[#sources + 1] = vim.fs.normalize(line)
  end
  local out = {}
  for i, target in ipairs(targets) do
    out[i] = { source = sources[i], target = target }
  end
  return out
end

-- Source path for a deploy target via `chezmoi source-path`, or nil.
function M.source_path(target)
  if not M.has_chezmoi() then
    return nil
  end
  local ret = M.chezmoi({ "source-path", target }, { text = true }):wait()
  if ret.code ~= 0 then
    return nil
  end
  -- normalize to forward slashes, consistent with every other path this module returns
  return vim.fs.normalize(vim.trim(ret.stdout))
end

-- Hard ceiling on a single render — a template stuck on an unauthenticated
-- secret-manager call must not hang the editor's callbacks forever.
-- (config.preview.slow_ms handles merely-slow renders well before this.)
local RENDER_TIMEOUT_MS = 10000

-- Render template text through `chezmoi execute-template` (async).
-- cb receives the vim.system result ({code, stdout, stderr}).
-- file is the template's source path. The config file template gets --init,
-- without which init functions such as writeToStdout are undefined.
function M.execute_template(text, cb, file)
  if not M.has_chezmoi() then
    return cb({ code = 1, stdout = "", stderr = "chezmoi executable not found" })
  end
  local args = { "execute-template" }
  if file and M.is_config_template(file) then
    args[#args + 1] = "--init"
  end
  M.chezmoi(args, { stdin = text, text = true, timeout = RENDER_TIMEOUT_MS }, cb)
end

-- Template data (`chezmoi data`), cached per session.
local data_cache

function M.data()
  if data_cache ~= nil then
    return data_cache or nil
  end
  data_cache = false
  if M.has_chezmoi() then
    local ret = M.chezmoi({ "data", "--format", "json" }, { text = true }):wait()
    if ret.code == 0 then
      local ok, decoded = pcall(vim.json.decode, ret.stdout)
      if ok and type(decoded) == "table" then
        data_cache = decoded
      end
    end
  end
  return data_cache or nil
end

-- Drop caches that go stale when chezmoi state changes outside Neovim
-- (`chezmoi add`/`forget` in a shell, data edits). Positive target-path
-- mappings survive — they don't change for existing files; negative ones are
-- dropped so newly-added files resolve. Wired to FocusGained in setup().
function M.invalidate()
  managed_cache = nil
  source_set_cache = nil
  source_set_waiters = nil
  source_set_gen = source_set_gen + 1
  undeployed_cache = {}
  data_cache = nil
  for file, target in pairs(target_cache) do
    if target == false then
      target_cache[file] = nil
    end
  end
end

-- language.add throws for a missing parser on Neovim 0.10 but returns
-- nil, err from 0.11 on, so a successful pcall alone does not mean it loaded.
local ADD_RETURNS = vim.fn.has("nvim-0.11") == 1

function M.has_parser(lang)
  local ok, loaded = pcall(vim.treesitter.language.add, lang)
  return ok and (loaded == true or not ADD_RETURNS)
end

-- Record the target filetype/language on the buffer for the inject-chezmoi!
-- directive and the conform formatter to read.
function M.seed(buf, ft)
  if not ft or ft == "" then
    return
  end
  vim.b[buf].chezmoi_target_ft = ft
  if ft ~= "gotmpl" then
    local lang = vim.treesitter.language.get_lang(ft) or ft
    if M.has_parser(lang) then
      vim.b[buf].chezmoi_target_lang = lang
    end
  end
end

return M
