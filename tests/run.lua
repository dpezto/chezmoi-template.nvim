local format = require("chezmoi-template.format")
local diagnostics = require("chezmoi-template.diagnostics")
local blink = require("chezmoi-template.blink")
local resolve = require("chezmoi-template.resolve")
local uv = vim.uv or vim.loop

local failures = 0

local function eq(name, got, want)
  if not vim.deep_equal(got, want) then
    failures = failures + 1
    print(("FAIL %s\n  want: %s\n  got:  %s"):format(name, vim.inspect(want), vim.inspect(got)))
  else
    print("ok   " .. name)
  end
end

local function wait_for(pred, ms)
  return vim.wait(ms or 1000, pred)
end

-- Drain two nested vim.schedule hops (sufficient for stubbed sync-callback chains).
local function flush()
  local done = false
  vim.schedule(function()
    vim.schedule(function()
      done = true
    end)
  end)
  wait_for(function()
    return done
  end)
end

local function make_buf(name, opts)
  opts = opts or {}
  local b = vim.api.nvim_create_buf(opts.listed == true, opts.listed ~= true)
  if name then
    vim.api.nvim_buf_set_name(b, name)
  end
  if opts.ft then
    vim.bo[b].filetype = opts.ft
  end
  if opts.target_ft then
    vim.b[b].chezmoi_target_ft = opts.target_ft
  end
  if opts.lines then
    vim.api.nvim_buf_set_lines(b, 0, -1, false, opts.lines)
  end
  if opts.current then
    vim.api.nvim_set_current_buf(b)
  end
  return b
end

local function write_bytes(path, data)
  local f = assert(io.open(path, "wb"))
  f:write(data)
  f:close()
end

local function read_bytes(path)
  local f = assert(io.open(path, "rb"))
  local d = f:read("*a")
  f:close()
  return d
end

local function with_file(path, data, fn)
  write_bytes(path, data)
  local ok, err = pcall(fn, path)
  os.remove(path)
  if not ok then
    error(err, 0)
  end
end

-- ==== Format tests ====================================================

local function run_format(input, opts)
  opts = opts or {}
  local buf = make_buf(opts.name, { target_ft = opts.ft })
  _G.conform_reject = opts.reject
  _G.conform_transform = opts.transform
  _G.conform_none = opts.none
  _G.captured_masked, _G.captured_name = nil, nil
  local got_err, got_out, done
  format.formatter.format(nil, { buf = buf }, input, function(err, out)
    got_err, got_out, done = err, out, true
  end)
  wait_for(function()
    return done
  end, 5000)
  _G.conform_reject, _G.conform_transform, _G.conform_none = nil, nil, nil
  vim.api.nvim_buf_delete(buf, { force = true })
  assert(done, "formatter did not finish")
  return got_err, got_out
end

-- nil `expected` means round-trip identical to `input`.
local function fmt_case(name, ft, input, expected, opts)
  opts = opts or {}
  opts.ft = ft
  local err, out = run_format(input, opts)
  assert(not err, ("%s: formatter error: %s"):format(name, tostring(err)))
  eq(name, out, expected or input)
  if opts.check_masked then
    local merr = opts.check_masked(_G.captured_masked)
    if merr then
      failures = failures + 1
      print("FAIL " .. name .. " (masked): " .. merr)
    end
  end
end

fmt_case("zsh nested if/range", "zsh", {
  '{{- if eq .chezmoi.os "darwin" }}',
  "{{- range .paths }}",
  'export PATH="{{ . }}:$PATH"',
  "{{- end }}",
  "{{- else }}",
  "echo other",
  "{{- end }}",
}, {
  '{{- if eq .chezmoi.os "darwin" }}',
  "{{-   range .paths }}",
  'export PATH="{{ . }}:$PATH"',
  "{{-   end }}",
  "{{- else }}",
  "echo other",
  "{{- end }}",
})

fmt_case("toml inline value", "toml", { "[data]", "hostname = {{ .chezmoi.hostname | quote }}" }, nil, {
  check_masked = function(masked)
    for _, l in ipairs(masked) do
      if l:match("^hostname") and not l:match('= "') then
        return "inline placeholder after = is not quoted: " .. l
      end
    end
  end,
})

fmt_case(
  "json whole-line directive",
  "json",
  {
    "{",
    "{{- if .work }}",
    '  "email": {{ .work_email | quote }},',
    "{{- end }}",
    '  "name": "x"',
    "}",
  },
  nil,
  {
    check_masked = function(masked)
      for _, l in ipairs(masked) do
        if l:match("CHEZMOI_TMPL_%d+$") and not l:match("^%s*//") then
          return "whole-line placeholder is not a // comment: " .. l
        end
      end
    end,
  }
)

fmt_case(
  "html block comment placeholder",
  "html",
  {
    "<html>",
    "{{- if .fancy }}",
    "<body>hi</body>",
    "{{- end }}",
    "</html>",
  },
  nil,
  {
    check_masked = function(masked)
      for _, l in ipairs(masked) do
        if l:find("<!--", 1, true) and not l:find("-->", 1, true) then
          return "unclosed comment placeholder: " .. l
        end
      end
    end,
  }
)

fmt_case(
  "sentinel collision",
  "sh",
  { 'echo "CHEZMOI_TMPL_1"', "{{- if .x }}", 'echo "CHEZMOI_TMPL_2 stays"', "{{- end }}" }
)

fmt_case("directive indent depths", "sh", {
  "{{- $os := .chezmoi.os }}",
  "{{- range $name, $spec := .apps }}",
  '{{- $roles := get $spec "role" }}',
  '{{- if kindIs "string" $roles }}{{ $roles = list $roles }}{{ end }}',
  "{{- if .ok }}",
  '{{- $via := get $spec "via" }}',
  "{{- else if .other }}",
  '{{- $via := "apt" }}',
  "{{- end }}",
  "{{- end }}",
}, {
  "{{- $os := .chezmoi.os }}",
  "{{- range $name, $spec := .apps }}",
  '{{-   $roles := get $spec "role" }}',
  '{{-   if kindIs "string" $roles }}{{ $roles = list $roles }}{{ end }}',
  "{{-   if .ok }}",
  '{{-     $via := get $spec "via" }}',
  "{{-   else if .other }}",
  '{{-     $via := "apt" }}',
  "{{-   end }}",
  "{{- end }}",
})

fmt_case("multi-line span", "sh", { "{{- /* header comment", "       spanning lines */}}", "echo hi" })

fmt_case("toml inline key fragment", "toml", { "[data]", "is_{{ $r }} = {{ has $r $roles }}" }, nil, {
  check_masked = function(masked)
    for _, l in ipairs(masked) do
      if l:match('^is_"') then
        return "key-position placeholder was quoted: " .. l
      end
    end
  end,
})

fmt_case(
  "coarse fallback on unmaskable lines",
  "toml",
  {
    "[d]",
    "{{ if .on }}k = 1{{ end }}",
    "k = {{ .x }}suffix",
  },
  nil,
  {
    reject = function(masked)
      for _, l in ipairs(masked) do
        if l:match("CHEZMOI_TMPL_%d+_%d+") then
          return true
        end
      end
    end,
    check_masked = function(masked)
      for i = 2, 3 do
        if not masked[i]:match("^#%s*CHEZMOI_TMPL_%d+$") then
          return "line " .. i .. " is not a whole-line comment placeholder: " .. masked[i]
        end
      end
    end,
  }
)

do
  local input = { "[user]", "  name = {{ .name }}" }
  local err, out = run_format(input, { ft = "gitconfig", none = true })
  eq("no formatter returns input untouched", { err, out, _G.captured_masked }, { nil, input, nil })

  local err2 = run_format({ "[d]", "k = {{ .x }}" }, {
    ft = "toml",
    reject = function()
      return true
    end,
  })
  eq("both passes rejected reports an error", err2 ~= nil, true)
end

fmt_case("nested quoted braces", "toml", {
  "[merge]",
  'args = ["-d", "{{ "{{ .Destination }}" }}", "{{ "{{ .Source }}" }}"]',
})
fmt_case("unterminated trailing action", "toml", { "[d]", "k = {{ .a }} {{ .b" })
fmt_case("gotmpl target passes through", "gotmpl", { "{{- if .x }}", "whatever   spacing", "{{- end }}" })

local function map_lines(fn)
  return function(masked)
    return vim.tbl_map(fn, masked)
  end
end

fmt_case("requoted token restored", "lua", { "local host = {{ .hostname | quote }}" }, nil, {
  transform = map_lines(function(l)
    return (l:gsub('"', "'"))
  end),
})
fmt_case("unquoted token falls back to coarse", "lua", { "local host = {{ .hostname | quote }}" }, nil, {
  transform = map_lines(function(l)
    return (l:gsub('"', ""))
  end),
})
fmt_case("multi-line span interior verbatim", "sh", { "{{- $x := `a", "b` }}", "echo hi" }, {
  "  {{- $x := `a",
  "b` }}",
  "  echo hi",
}, {
  transform = map_lines(function(l)
    return "  " .. l
  end),
})
fmt_case("token followed by digits", "toml", { "[d]", 'k = "v{{ .n }}2"' })

do
  local err, out = run_format({ "{{- if .x }}", "echo hi", "{{- end }}" }, {
    ft = "sh",
    transform = function(masked)
      return vim.tbl_filter(function(l)
        return not l:find("CHEZMOI_TMPL_", 1, true)
      end, masked)
    end,
  })
  eq("dropped placeholders report an error", err ~= nil and out == nil, true)
end

-- ==== Pure-function & pre-activation tests ============================

-- Bootstrap watches `*` for plain managed files alongside `*.tmpl`.
do
  local pats, star_cb = {}, nil
  for _, a in ipairs(vim.api.nvim_get_autocmds({ event = "BufReadPre", group = "chezmoi-template.bootstrap" })) do
    pats[a.pattern] = true
    if a.pattern == "*" then
      star_cb = a.callback
    end
  end
  eq("bootstrap watches * and *.tmpl", { pats["*"], pats["*.tmpl"] }, { true, true })
  local ct0 = require("chezmoi-template")
  star_cb({ file = "/definitely/not/a/chezmoi/source/foo.lua", buf = 0 })
  eq("managed-file trigger ignores paths outside source dir", ct0._activated, nil)
  star_cb({ file = vim.fs.normalize(vim.fn.getcwd()) .. "/tests/dot_zshrc.tmpl", buf = 0 })
  eq("managed-file trigger activates on managed file", ct0._activated, true)
  ct0._activated, ct0._registered = nil, false
  ct0._register()
end

-- Scratch buffer naming, compound json.jsonc ft, collision cleanup, unseeded ft.
do
  local tmp = vim.fs.normalize(vim.fn.tempname())
  run_format(
    { "{", "{{- if .x }}", '  "a": 1', "{{- end }}", "}" },
    { ft = "json", name = tmp .. "/settings.json.tmpl" }
  )
  eq("json scratch renamed to .jsonc", (_G.captured_name or ""):match("%.jsonc$") ~= nil, true)
  run_format(
    { "{", "{{- if .x }}", '  "a": 1', "{{- end }}", "}" },
    { ft = "json", name = tmp .. "/dot_prettierrc.tmpl" }
  )
  eq("suffixless json target gains .jsonc", (_G.captured_name or ""):match("prettierrc%.jsonc$") ~= nil, true)
  eq("json scratch filetype is json.jsonc", _G.captured_ft, "json.jsonc")
  run_format({ "a: 1" }, { ft = "yaml", name = tmp .. "/config.yaml.tmpl.age" })
  eq("scratch strips .age before .tmpl", vim.fs.normalize(_G.captured_name or ""):match("/config%.yaml$") ~= nil, true)

  local holder = make_buf(tmp .. "/dot_busy")
  local nbufs = #vim.api.nvim_list_bufs()
  local err = run_format({ "echo hi" }, { ft = "sh", name = tmp .. "/dot_busy.tmpl" })
  eq(
    "scratch name collision reports error and leaks no buffer",
    { err ~= nil, #vim.api.nvim_list_bufs() },
    { true, nbufs }
  )
  vim.api.nvim_buf_delete(holder, { force = true })

  run_format({ "{{- if .x }}", "echo hi", "{{- end }}" }, { name = "/tmp/chezmoi-src/dot_profile.tmpl" })
  local masked = false
  for _, l in ipairs(_G.captured_masked or {}) do
    masked = masked or l:match("^#%s*CHEZMOI_TMPL_") ~= nil
  end
  eq("format resolves ft from name when unseeded", masked, true)
end

-- diagnostics.parse
eq(
  "diagnostics parse line:col",
  diagnostics.parse('chezmoi: template: default:12:3: executing "default" at <.foo>: map has no entry for key "foo"'),
  {
    lnum = 11,
    col = 2,
    message = 'executing "default" at <.foo>: map has no entry for key "foo"',
    severity = vim.diagnostic.severity.ERROR,
    source = "chezmoi",
  }
)
eq(
  "diagnostics parse line only",
  diagnostics.parse("chezmoi: template: default:7: unexpected EOF"),
  { lnum = 6, col = 0, message = "unexpected EOF", severity = vim.diagnostic.severity.ERROR, source = "chezmoi" }
)
eq("diagnostics parse positionless", diagnostics.parse("chezmoi: some other failure").lnum, 0)

-- blink completions, masking, flattening, cache copy safety
do
  local buf = make_buf(nil, { ft = "gotmpl", current = true })
  local src = blink.new()
  local function scan(lines, row, col)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.api.nvim_win_set_cursor(0, { row, col })
    local items
    src:get_completions(nil, function(res)
      items = res.items
    end)
    local has_if, has_fn, any_snip = false, false, false
    for _, it in ipairs(items) do
      if it.insertTextFormat == 2 then
        any_snip = true
        if it.label == "if" and it.insertText:find("{{- end }}", 1, true) then
          has_if = true
        end
      end
      if it.label == "includeTemplate" then
        has_fn = true
      end
    end
    return { items = items, snippet = has_if, fn = has_fn, any_snippet = any_snip }
  end

  eq("blink outside {{ }} offers block snippets", scan({ "" }, 1, 0).snippet, true)
  local cmd = scan({ "{{ inclu }}" }, 1, 8)
  eq("blink command position offers functions, no snippets", { cmd.fn, cmd.any_snippet }, { true, false })
  local field = scan({ "{{ .che }}" }, 1, 7)
  eq("blink field position offers no functions/snippets", { field.fn, field.any_snippet }, { false, false })

  local ok_p, parser = pcall(vim.treesitter.get_parser, buf, "gotmpl")
  if ok_p and parser then
    local ml = scan({ "{{", ".che", "}}" }, 2, 4)
    eq("blink multiline action is field position", { ml.fn, ml.any_snippet }, { false, false })
    eq("blink suppresses completion inside string literals", #scan({ '{{ template "na" }}' }, 1, 14).items, 0)
  end

  local first = scan({ "" }, 1, 0).items
  first[1].score_offset = 99
  eq("blink items are copies of the cache", scan({ "" }, 1, 0).items[1].score_offset, nil)
  vim.api.nvim_buf_delete(buf, { force = true })
end

eq("blink mask secretish keys", {
  blink.masked(".github.token"),
  blink.masked(".age.recipients"),
  blink.masked(".chezmoi.hostname"),
  blink.masked(".work.api_url"),
}, { true, false, false, true })
eq("blink flatten", blink.flatten({ chezmoi = { hostname = "k", os = "darwin" }, roles = { "base" } }), {
  { path = ".chezmoi.hostname", value = "k" },
  { path = ".chezmoi.os", value = "darwin" },
  { path = ".roles", value = { "base" } },
})
eq("blink flatten sorts across nested maps", blink.flatten({ b = { z = 1, a = 2 }, a = { y = { x = 3 } }, c = 4 }), {
  { path = ".a.y.x", value = 3 },
  { path = ".b.a", value = 2 },
  { path = ".b.z", value = 1 },
  { path = ".c", value = 4 },
})

-- resolve_path attribute stripping
local resolve_cases = {
  { "attributes", "private_dot_zshrc.tmpl", ".zshrc" },
  { "nested + encrypted", "/src/exact_dot_config/encrypted_private_secrets.json.age", "/src/.config/secrets.json" },
  { "relative stays relative", "dot_config/foo.toml.tmpl", ".config/foo.toml" },
  { "drive-letter root", "C:/src/private_dot_zshrc.tmpl", "C:/src/.zshrc" },
  { "script once+after", ".chezmoiscripts/run_once_after_installer.sh.tmpl", ".chezmoiscripts/installer.sh" },
  { "script onchange+before", "run_onchange_before_setup.sh", "setup.sh" },
  { "script bare before", "run_before_init.sh", "init.sh" },
  { "before_ not attr on plain files", "before_notes.txt", "before_notes.txt" },
  { "external_ dir", "external_dot_oh-my-zsh/plugins.zsh", ".oh-my-zsh/plugins.zsh" },
  { ".literal stops suffix parsing", "dot_config.tmpl.literal", ".config.tmpl" },
  { "symlink_", "symlink_dot_foo", ".foo" },
  { "create_", "create_dot_bar", ".bar" },
  { "modify_", "modify_dot_baz.tmpl", ".baz" },
  { "remove_", "remove_dot_qux", ".qux" },
  { "literal_ keeps rest verbatim", "literal_dot_quux", "dot_quux" },
  { "prefix before literal_ strips", "private_literal_dot_q", "dot_q" },
}
if vim.fn.has("win32") == 1 then
  resolve_cases[#resolve_cases + 1] = { "backslashes normalize", "C:\\src\\dot_zshrc.tmpl", "C:/src/.zshrc" }
  resolve_cases[#resolve_cases + 1] =
    { "UNC root preserved", "\\\\server\\share\\dot_config\\foo.toml.tmpl", "//server/share/.config/foo.toml" }
end
for _, c in ipairs(resolve_cases) do
  eq("resolve_path " .. c[1], resolve.resolve_path(c[2]), c[3])
end
eq("invalidate clears without error", pcall(resolve.invalidate), true)

-- ==== CLI-stubbed integration tests ===================================

local CWD = vim.fs.normalize(vim.fn.getcwd())
local SRC = CWD .. "/tests" -- source_dir configured in minimal_init

local function bufname(buf)
  return vim.fs.normalize(vim.api.nvim_buf_get_name(buf or 0))
end

local fake, spawns, sent, stdin = {}, {}, {}, {}
local real_system = vim.system
---@diagnostic disable-next-line: duplicate-set-field
vim.system = function(cmd, opts, cb)
  if cmd[1] ~= "chezmoi" then
    return real_system(cmd, opts, cb)
  end
  local key = cmd[2]
  spawns[key] = (spawns[key] or 0) + 1
  sent[key] = cmd
  stdin[key] = opts and opts.stdin
  local ret = vim.deepcopy(fake[key] or { code = 1, stdout = "", stderr = "no fake for " .. key })
  if ret.delay_ms then
    uv.sleep(ret.delay_ms)
    ret.delay_ms = nil
  end
  if cb then
    cb(ret)
  end
  return {
    wait = function()
      return ret
    end,
  }
end
resolve.has_chezmoi = function()
  return true
end

local function with_fake(overrides, fn)
  local prev = {}
  for k, v in pairs(overrides) do
    prev[k] = fake[k] == nil and vim.NIL or fake[k]
    if v == vim.NIL then
      fake[k] = nil
    else
      fake[k] = v
    end
  end
  resolve.invalidate()
  local ok, err = pcall(fn)
  for k, v in pairs(prev) do
    if v == vim.NIL then
      fake[k] = nil
    else
      fake[k] = v
    end
  end
  resolve.invalidate()
  if not ok then
    error(err, 0)
  end
end

local notes = {}
---@diagnostic disable-next-line: duplicate-set-field
vim.notify = function(msg, level)
  notes[#notes + 1] = { msg = msg, level = level }
end
local function has_note(pat)
  for _, n in ipairs(notes) do
    if n.msg:find(pat, 1, true) then
      return true
    end
  end
  return false
end
local function clear_notes()
  for i = #notes, 1, -1 do
    notes[i] = nil
  end
end

local function preview_dest()
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b):match("^chezmoi%-preview://") then
      return b
    end
  end
end

-- resolve: target_path caching and source-state filtering
fake["target-path"] = { code = 0, stdout = SRC .. "/.zshrc\n" }
eq("target_path trims stdout", resolve.target_path(SRC .. "/dot_zshrc.tmpl"), SRC .. "/.zshrc")
local tp_spawns = spawns["target-path"]
resolve.target_path(SRC .. "/dot_zshrc.tmpl")
eq("target_path cached (no respawn)", spawns["target-path"], tp_spawns)

for _, special in ipairs({
  "/.chezmoi.toml.tmpl",
  "/.chezmoiignore.tmpl",
  "/.chezmoiexternal.toml",
  "/.chezmoidata/machines.yaml",
  "/.chezmoiscripts/run_once_after_installer.sh.tmpl",
  "/.chezmoitemplates/log.sh",
  "/.git/COMMIT_EDITMSG",
}) do
  eq("target_path nil for " .. special, resolve.target_path(SRC .. special), nil)
end
eq("target_path never spawned for source state", spawns["target-path"], tp_spawns)
eq("target_path cached entry still resolves", resolve.target_path(SRC .. "/dot_zshrc.tmpl"), SRC .. "/.zshrc")

-- resolve: async deployed_target, coalescing, invalidation, cd safety, source_set
with_fake({
  managed = { code = 0, stdout = SRC .. "/dot_zshrc2.tmpl\n" },
  ["target-path"] = { code = 0, stdout = SRC .. "/.zshrc2\n" },
}, function()
  local function await_deployed(path)
    local done, got = false, "unset"
    resolve.deployed_target(path, function(t)
      got, done = t, true
    end)
    wait_for(function()
      return done
    end)
    return got
  end

  local m0 = spawns["managed"] or 0
  eq("target_path resolves without spawning managed", resolve.target_path(SRC .. "/dot_zshrc2.tmpl"), SRC .. "/.zshrc2")
  eq("target_path spawns no managed", spawns["managed"] or 0, m0)

  local t0 = spawns["target-path"]
  eq("deployed_target nil for undeployed source file", await_deployed(SRC .. "/README.md"), nil)
  eq("cold undeployed miss spawns managed once", spawns["managed"], m0 + 1)
  eq("managed passes --refresh-externals=never", vim.tbl_contains(sent["managed"], "--refresh-externals=never"), true)
  eq("undeployed file never asks target-path", spawns["target-path"], t0)
  eq("undeployed verdict cached (no respawn)", await_deployed(SRC .. "/README.md"), nil)
  eq("undeployed cache hits without respawn", spawns["managed"], m0 + 1)

  eq("listed source file resolves", await_deployed(SRC .. "/dot_zshrc2.tmpl"), SRC .. "/.zshrc2")
  eq("warm hit spawns no managed", spawns["managed"], m0 + 1)

  -- warm-cache miss refetches once so a freshly added file resolves
  local m1 = spawns["managed"]
  fake["managed"] = { code = 0, stdout = SRC .. "/dot_zshrc2.tmpl\n" .. SRC .. "/dot_added.tmpl\n" }
  fake["target-path"] = { code = 0, stdout = SRC .. "/.added\n" }
  eq("warm miss refetches and resolves newly added file", await_deployed(SRC .. "/dot_added.tmpl"), SRC .. "/.added")
  eq("warm miss refetched once", spawns["managed"], m1 + 1)

  -- concurrent callers coalesce onto one in-flight spawn
  resolve.invalidate()
  local m2, r1, r2, d1, d2 = spawns["managed"], nil, nil, false, false
  resolve.deployed_target(SRC .. "/dot_zshrc2.tmpl", function(t)
    r1, d1 = t, true
  end)
  resolve.deployed_target(SRC .. "/dot_added.tmpl", function(t)
    r2, d2 = t, true
  end)
  wait_for(function()
    return d1 and d2
  end)
  eq(
    "concurrent deployed_target coalesces to one spawn",
    { spawns["managed"], r1, r2 },
    { m2 + 1, SRC .. "/.zshrc2", SRC .. "/.added" }
  )

  -- invalidate() mid-flight re-dispatches pending waiters on the current generation
  resolve.invalidate()
  fake["managed"] = { code = 0, stdout = "" }
  local stale_got, stale_done = "unset", false
  resolve.deployed_target(SRC .. "/dot_zshrc2.tmpl", function(t)
    stale_got, stale_done = t, true
  end)
  resolve.invalidate()
  fake["managed"] = { code = 0, stdout = SRC .. "/dot_zshrc2.tmpl\n" }
  wait_for(function()
    return stale_done
  end)
  eq("in-flight invalidation resolves original waiter on current gen", stale_got, SRC .. "/.zshrc2")

  -- a joiner missing an earlier listing refetches once; concurrent misses coalesce
  resolve.invalidate()
  fake["managed"] = { code = 0, stdout = SRC .. "/dot_zshrc2.tmpl\n" }
  local j1, j2, jd1, jd2 = nil, nil, false, false
  resolve.deployed_target(SRC .. "/dot_zshrc2.tmpl", function(t)
    j1, jd1 = t, true
  end)
  resolve.deployed_target(SRC .. "/dot_added.tmpl", function(t)
    j2, jd2 = t, true
  end)
  fake["managed"] = { code = 0, stdout = SRC .. "/dot_zshrc2.tmpl\n" .. SRC .. "/dot_added.tmpl\n" }
  wait_for(function()
    return jd1 and jd2
  end)
  eq("joiner missing initial listing refetches and resolves", { j1, j2 }, { SRC .. "/.zshrc2", SRC .. "/.added" })

  resolve.invalidate()
  fake["managed"] = { code = 0, stdout = SRC .. "/dot_zshrc2.tmpl\n" }
  local m_batch, bdone = spawns["managed"], 0
  for i = 1, 5 do
    resolve.deployed_target(SRC .. "/ignored_" .. i .. ".txt", function()
      bdone = bdone + 1
    end)
  end
  wait_for(function()
    return bdone == 5
  end)
  eq("5 concurrent cold misses spawn at most 2 listings", spawns["managed"] - m_batch <= 2, true)

  -- a throwing waiter does not drop sibling waiters
  resolve.invalidate()
  fake["managed"] = { code = 0, stdout = SRC .. "/dot_zshrc2.tmpl\n" .. SRC .. "/dot_added.tmpl\n" }
  local w_got, w_done = nil, false
  clear_notes()
  resolve.deployed_target(SRC .. "/dot_zshrc2.tmpl", function()
    error("waiter boom")
  end)
  resolve.deployed_target(SRC .. "/dot_added.tmpl", function(t)
    w_got, w_done = t, true
  end)
  wait_for(function()
    return w_done and has_note("waiter boom")
  end)
  eq("waiter error isolated from sibling waiter", { w_got, has_note("waiter boom") }, { SRC .. "/.added", true })

  -- relative path captured at request time survives mid-flight :cd
  resolve.invalidate()
  vim.cmd("cd " .. vim.fn.fnameescape(SRC))
  local cd_got, cd_done = nil, false
  fake["managed"] = { code = 0, stdout = SRC .. "/dot_cdcheck.tmpl\n" }
  fake["target-path"] = { code = 0, stdout = SRC .. "/.cdcheck\n" }
  resolve.deployed_target("dot_cdcheck.tmpl", function(t)
    cd_got, cd_done = t, true
  end)
  vim.cmd("cd " .. vim.fn.fnameescape(CWD))
  wait_for(function()
    return cd_done
  end)
  eq(
    "relative deployed_target survives mid-flight cd",
    { cd_got, sent["target-path"][3] },
    { SRC .. "/.cdcheck", SRC .. "/dot_cdcheck.tmpl" }
  )

  -- source state short-circuits; managed failure falls back; sync source_set works
  local m3 = spawns["managed"]
  eq(
    "deployed_target nil for source state",
    { await_deployed(SRC .. "/.chezmoi.toml.tmpl"), spawns["managed"] },
    { nil, m3 }
  )
  resolve.invalidate()
  fake["managed"] = { code = 1, stdout = "", stderr = "unsupported" }
  eq("managed failure falls back to target_path", await_deployed(SRC .. "/dot_zshrc2.tmpl"), SRC .. "/.zshrc2")
  resolve.invalidate()
  fake["managed"] = { code = 0, stdout = SRC .. "/dot_zshrc2.tmpl\n" }
  eq("source_set returns normalized source paths", resolve.source_set()[SRC .. "/dot_zshrc2.tmpl"], true)
end)

-- resolve without source dir / without chezmoi / data / managed_set / seed
do
  local real_source_dir, real_has = resolve.source_dir, resolve.has_chezmoi
  resolve.source_dir = function()
    return nil
  end
  eq("is_source_state false without source dir", resolve.is_source_state(SRC .. "/.chezmoi.toml.tmpl"), false)
  resolve.source_dir = real_source_dir

  resolve.has_chezmoi = function()
    return false
  end
  local called, got = false, "unset"
  resolve.warnings(function(w)
    called, got = true, w
  end)
  resolve.has_chezmoi = real_has
  eq("warnings yields nil without chezmoi", { called, got }, { true, nil })
end

with_fake({ data = { code = 0, stdout = '{"chezmoi":{"os":"darwin"},"email":"e@x"}' } }, function()
  eq("data decodes json", resolve.data().chezmoi.os, "darwin")
  fake["data"] = { code = 0, stdout = "not json" }
  eq("data cached across calls", resolve.data().email, "e@x")
  resolve.invalidate()
  eq("data invalid json -> nil", resolve.data(), nil)
end)

with_fake({ managed = { code = 0, stdout = "/home/u/.zshrc\n/home/u/.config/foo.toml\n" } }, function()
  eq("managed_set O(1) lookup", resolve.managed_set()["/home/u/.zshrc"], true)
  eq("is_managed inside/outside source dir", {
    resolve.is_managed(SRC .. "/dot_zshrc.tmpl"),
    resolve.is_managed("/etc/passwd"),
  }, { true, false })
end)

do
  local b = make_buf()
  resolve.seed(b, "sh")
  eq("seed records target ft", vim.b[b].chezmoi_target_ft, "sh")
  resolve.seed(b, "lua")
  eq("seed records lang when parser exists", vim.b[b].chezmoi_target_lang, "lua")
  eq(
    "target_ft match and unknown",
    { resolve.target_ft("/x/.zshrc"), resolve.target_ft("/x/no-ft-here-xyz") },
    { "zsh", nil }
  )
  vim.api.nvim_buf_delete(b, { force = true })
end

-- icons
package.preload["mini.icons"] = function()
  return {
    get = function(_, name)
      return name, "TestHl", false
    end,
  }
end
require("mini.icons")
local icons = require("chezmoi-template.icons")
eq("icons.attach wraps mini.icons", icons.attach(), true)
eq("wrapped mi.get resolves source and passes plain", {
  require("mini.icons").get("file", "private_dot_zshrc.tmpl"),
  (require("mini.icons").get("file", "plain.txt")),
}, { ".zshrc", "plain.txt" })
eq("icons.get resolves chezmoi and ignores plain", {
  icons.get("dot_gitconfig.tmpl"),
  icons.get("/x/plain.txt"),
}, { ".gitconfig", nil })

-- inject.seed_buffer
with_fake({ ["target-path"] = { code = 1, stdout = "" } }, function()
  local inject = require("chezmoi-template.inject")
  local m0 = spawns["managed"] or 0
  local b, b2, b3 = make_buf(), make_buf(), make_buf()
  inject.seed_buffer(b, SRC .. "/dot_profile.tmpl")
  inject.seed_buffer(b2, SRC .. "/.chezmoiignore.tmpl")
  inject.seed_buffer(b3, "/outside/dot_x.tmpl")
  eq("seed_buffer fallback, .chezmoiignore, and unmanaged", {
    vim.b[b].chezmoi_target_ft,
    vim.b[b2].chezmoi_target_ft,
    vim.b[b3].chezmoi_target_ft,
    spawns["managed"] or 0,
  }, { "sh", "gitignore", nil, m0 })
end)

-- Activate full plugin for command/autocmd/encryption/picker tests.
local ct = require("chezmoi-template")
ct.config.encryption.enabled = true
ct.config.encryption.exclude = { "skipme" }
ct.config.notify_on_open = true
ct.config.redirect = true
ct.config.preview.debounce = 15
ct._activate()
eq("activate is idempotent", ct._activate(), nil)
require("chezmoi-template.commands").setup()
require("chezmoi-template.encryption").setup()
vim.api.nvim_exec_autocmds("FocusGained", {})

-- :Chezmoi target, :Chezmoi apply, apply-on-save, VimLeavePre, diagnostics
fake["managed"] = { code = 0, stdout = SRC .. "/dot_zshrc.tmpl\n" }
fake["apply"] = { code = 0, stdout = "" }
resolve.invalidate()
local tb = make_buf(SRC .. "/dot_zshrc.tmpl", { listed = true, ft = "gotmpl", current = true })

clear_notes()
vim.cmd("Chezmoi target")
wait_for(function()
  return has_note(".zshrc")
end)
eq("Chezmoi target notifies target path", has_note(".zshrc"), true)

clear_notes()
vim.cmd("Chezmoi apply")
wait_for(function()
  return has_note("applied")
end)
eq("Chezmoi apply notifies applied target", has_note("applied"), true)

do
  local ub = make_buf("/outside/not-chezmoi.txt", { listed = true, current = true })
  clear_notes()
  vim.cmd("Chezmoi target")
  local wt = has_note("no chezmoi target")
  clear_notes()
  vim.cmd("Chezmoi apply")
  eq("Chezmoi target/apply warn on unmanaged buffer", { wt, has_note("no chezmoi target") }, { true, true })
  vim.api.nvim_set_current_buf(tb)
  vim.api.nvim_buf_delete(ub, { force = true })
end

-- apply-on-save + diagnostics + cold-cache VimLeavePre drain
fake["execute-template"] = { code = 1, stderr = "chezmoi: template: default:2:5: boom" }
clear_notes()
vim.api.nvim_exec_autocmds("BufWritePost", { buffer = tb })
wait_for(function()
  return #vim.diagnostic.get(tb) > 0 and has_note("applied")
end)
eq("apply-on-save and diagnostic on write", { has_note("applied"), vim.diagnostic.get(tb)[1].lnum }, { true, 1 })
fake["execute-template"] = { code = 0, stdout = "" }
vim.api.nvim_exec_autocmds("BufWritePost", { buffer = tb })
wait_for(function()
  return #vim.diagnostic.get(tb) == 0
end)
eq("clean render clears diagnostics", #vim.diagnostic.get(tb), 0)

do
  resolve.invalidate()
  local a0 = spawns["apply"]
  vim.api.nvim_exec_autocmds("BufWritePost", { buffer = tb })
  vim.api.nvim_exec_autocmds("VimLeavePre", {})
  eq("VimLeavePre drains cold-cache apply-on-save", spawns["apply"], a0 + 1)
end

-- Source-state save warnings: deduplicated until cleared and returned; never applies
do
  local sb = make_buf(SRC .. "/.chezmoi.toml.tmpl")
  local warn_ret = {
    code = 0,
    stdout = "",
    stderr = "chezmoi: warning: config file template has changed, run chezmoi init to regenerate config file\n",
  }
  fake["status"] = warn_ret
  clear_notes()
  local a0 = spawns["apply"]
  vim.api.nvim_exec_autocmds("BufWritePost", { buffer = sb })
  wait_for(function()
    return has_note("run chezmoi init")
  end)
  eq("source-state save surfaces stripped warning and skips apply", {
    has_note("config file template has changed"),
    has_note("chezmoi: warning:"),
    spawns["apply"],
  }, { true, false, a0 })

  clear_notes()
  vim.api.nvim_exec_autocmds("BufWritePost", { buffer = sb })
  flush()
  eq("standing warning reported once", #notes, 0)

  fake["status"] = { code = 0, stdout = "MM .zshrc\n", stderr = "" }
  clear_notes()
  vim.api.nvim_exec_autocmds("BufWritePost", { buffer = sb })
  flush()
  eq("clean status stays quiet", #notes, 0)

  fake["status"] = warn_ret
  clear_notes()
  vim.api.nvim_exec_autocmds("BufWritePost", { buffer = sb })
  wait_for(function()
    return has_note("run chezmoi init")
  end)
  eq("warning re-arms after clearing", has_note("run chezmoi init"), true)
end

-- Undeployed repo file save is silent and never applies
do
  local ub = make_buf(SRC .. "/README.md")
  clear_notes()
  local a0 = spawns["apply"]
  vim.api.nvim_exec_autocmds("BufWritePost", { buffer = ub })
  flush()
  eq("undeployed repo file save does not apply and is silent", { spawns["apply"], #notes }, { a0, 0 })
end

-- notify_on_open fires once per buffer
clear_notes()
vim.api.nvim_exec_autocmds("BufReadPost", { buffer = tb })
local first_note = has_note("applies on save")
clear_notes()
vim.api.nvim_exec_autocmds("BufReadPost", { buffer = tb })
eq("notify_on_open fires once", { first_note, has_note("applies on save") }, { true, false })

-- :Chezmoi preview: render, live updates, unchanged skip, error retention,
-- .chezmoitemplates/ trigger, toggle, reopen, split orientation, non-template guard
do
  resolve.seed(tb, "zsh")
  fake["execute-template"] = { code = 0, stdout = "rendered ok\n" }
  vim.api.nvim_set_current_buf(tb)
  vim.cmd("Chezmoi preview")
  local dest = preview_dest()
  wait_for(function()
    return vim.api.nvim_buf_get_lines(dest, 0, -1, false)[1] == "rendered ok"
  end)
  eq("preview renders with target ft in vertical split", {
    vim.api.nvim_buf_get_lines(dest, 0, -1, false),
    vim.bo[dest].filetype,
    vim.fn.winlayout()[1],
  }, { { "rendered ok" }, "zsh", "row" })

  fake["execute-template"] = { code = 0, stdout = "re-rendered\n" }
  vim.api.nvim_buf_set_lines(tb, 0, -1, false, { "{{ .edit }}" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = tb })
  wait_for(function()
    return vim.api.nvim_buf_get_lines(dest, 0, -1, false)[1] == "re-rendered"
  end)
  eq("preview re-renders live on text change", vim.api.nvim_buf_get_lines(dest, 0, -1, false), { "re-rendered" })

  -- unchanged output skips buffer rewrite (changedtick stays put)
  local dtick = vim.api.nvim_buf_get_changedtick(dest)
  local e0 = spawns["execute-template"]
  vim.api.nvim_buf_set_lines(tb, 0, -1, false, { "{{ .edit }} -- same output" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = tb })
  wait_for(function()
    return spawns["execute-template"] > e0
  end)
  flush()
  eq("preview skips rewrite when output unchanged", vim.api.nvim_buf_get_changedtick(dest), dtick)

  -- invalid template keeps last valid output
  e0 = spawns["execute-template"]
  fake["execute-template"] = { code = 1, stderr = "chezmoi: template: bad" }
  vim.api.nvim_buf_set_lines(tb, 0, -1, false, { "{{ if }}" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = tb })
  wait_for(function()
    return spawns["execute-template"] > e0
  end)
  flush()
  eq("preview keeps last valid render on error", vim.api.nvim_buf_get_lines(dest, 0, -1, false), { "re-rendered" })

  -- .chezmoitemplates/ write triggers re-render; unrelated writes do not
  fake["execute-template"] = { code = 0, stdout = "from template\n" }
  vim.api.nvim_exec_autocmds("BufWritePost", { pattern = SRC .. "/.chezmoitemplates/part.tmpl" })
  wait_for(function()
    return vim.api.nvim_buf_get_lines(dest, 0, -1, false)[1] == "from template"
  end)
  eq("template write re-renders preview", vim.api.nvim_buf_get_lines(dest, 0, -1, false), { "from template" })

  local otick = vim.api.nvim_buf_get_changedtick(dest)
  fake["execute-template"] = { code = 0, stdout = "unrelated\n" }
  vim.api.nvim_exec_autocmds("BufWritePost", { pattern = SRC .. "/dot_elsewhere.tmpl" })
  flush()
  eq("write outside .chezmoitemplates leaves preview alone", vim.api.nvim_buf_get_changedtick(dest), otick)

  vim.api.nvim_set_current_buf(tb)
  vim.cmd("Chezmoi preview")
  eq("preview toggles closed", vim.api.nvim_buf_is_valid(dest), false)

  fake["execute-template"] = { code = 0, stdout = "orphaned\n" }
  vim.api.nvim_exec_autocmds("BufWritePost", { pattern = SRC .. "/.chezmoitemplates/part.tmpl" })
  eq("template watcher survives closed preview", vim.api.nvim_buf_is_valid(dest), false)

  vim.api.nvim_set_current_buf(tb)
  vim.cmd("Chezmoi preview")
  local reopened = preview_dest()
  fake["execute-template"] = { code = 0, stdout = "still live\n" }
  vim.api.nvim_buf_set_lines(tb, 0, -1, false, { "{{ .again }}" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = tb })
  wait_for(function()
    return vim.api.nvim_buf_get_lines(reopened, 0, -1, false)[1] == "still live"
  end)
  eq("reopened preview keeps live updates", vim.api.nvim_buf_get_lines(reopened, 0, -1, false), { "still live" })
  vim.cmd("Chezmoi preview")

  ct.config.preview.split = "horizontal"
  fake["execute-template"] = { code = 0, stdout = "rendered ok\n" }
  vim.cmd("Chezmoi preview")
  eq("preview split honors horizontal", vim.fn.winlayout()[1], "col")
  vim.cmd("Chezmoi preview")
  ct.config.preview.split = "vertical"

  clear_notes()
  local plain = make_buf(nil, { listed = true, current = true })
  vim.cmd("Chezmoi preview")
  eq("preview refuses non-template buffers", has_note("not a chezmoi template buffer"), true)
  vim.api.nvim_buf_delete(plain, { force = true })
end

-- Preview render serialization and source-wipe teardown
do
  local commands = require("chezmoi-template.commands")
  local real_exec, held = resolve.execute_template, {}
  resolve.execute_template = function(_, cb)
    held[#held + 1] = cb
  end
  vim.api.nvim_set_current_buf(tb)
  vim.cmd("Chezmoi preview")
  local dest = preview_dest()
  local part = make_buf(SRC .. "/.chezmoitemplates/serial.tmpl")
  vim.api.nvim_exec_autocmds("BufWritePost", { buffer = part })
  eq("render queued while one is in flight", #held, 1)
  held[1]({ code = 0, stdout = "older\n" })
  wait_for(function()
    return #held == 2
  end)
  eq("queued render runs once first lands", #held, 2)
  held[2]({ code = 0, stdout = "newer\n" })
  wait_for(function()
    return vim.api.nvim_buf_get_lines(dest, 0, -1, false)[1] == "newer"
  end)
  eq("preview settles on newest render", vim.api.nvim_buf_get_lines(dest, 0, -1, false), { "newer" })
  resolve.execute_template = real_exec
  vim.cmd("Chezmoi preview")

  local wsrc = make_buf(SRC .. "/dot_wiped.tmpl", { listed = true, ft = "gotmpl", current = true })
  fake["execute-template"] = { code = 0, stdout = "x\n" }
  vim.cmd("Chezmoi preview")
  eq("preview open before source is wiped", commands.preview_is_open(wsrc), true)
  vim.api.nvim_buf_delete(wsrc, { force = true })
  eq("wiping source tears preview down", commands.preview_is_open(wsrc), false)
  eq(
    "template write after source gone does not error",
    pcall(vim.api.nvim_exec_autocmds, "BufWritePost", { buffer = part }),
    true
  )
  local orphan = preview_dest()
  if orphan then
    vim.api.nvim_buf_delete(orphan, { force = true })
  end
  vim.api.nvim_buf_delete(part, { force = true })
end

-- diagnostics: superseded check dropped; non-*.tmpl gotmpl buffers checked
do
  local real_exec, held = resolve.execute_template, {}
  resolve.execute_template = function(_, cb)
    held[#held + 1] = cb
  end
  local db = make_buf()
  diagnostics.check(db)
  diagnostics.check(db)
  held[2]({ code = 0, stdout = "" })
  held[1]({ code = 1, stderr = "chezmoi: template: default:1: stale" })
  flush()
  eq("superseded check cannot restore its error", #vim.diagnostic.get(db), 0)
  resolve.execute_template = real_exec

  local eb = make_buf(SRC .. "/encrypted_diag.tmpl.age", { ft = "gotmpl" })
  with_fake({ ["execute-template"] = { code = 1, stderr = "chezmoi: template: default:1: boom" } }, function()
    vim.api.nvim_exec_autocmds("BufWritePost", { buffer = eb })
    wait_for(function()
      return #vim.diagnostic.get(eb) > 0
    end)
    eq("diagnostics check gotmpl buffers not named *.tmpl", #vim.diagnostic.get(eb), 1)
  end)
end

-- Config file template renders with --init; no other template gets it
do
  local function used_init()
    return sent["execute-template"] and vim.tbl_contains(sent["execute-template"], "--init")
  end
  local function on_write(name)
    local b = make_buf(name, { ft = "gotmpl" })
    sent["execute-template"] = nil
    vim.api.nvim_exec_autocmds("BufWritePost", { buffer = b })
    vim.api.nvim_buf_delete(b, { force = true })
    return used_init()
  end
  local function on_preview(name)
    local b = make_buf(name, { ft = "gotmpl", current = true })
    sent["execute-template"] = nil
    vim.cmd("Chezmoi preview")
    local flag = used_init()
    vim.cmd("Chezmoi preview")
    vim.api.nvim_buf_delete(b, { force = true })
    return flag
  end

  for _, c in ipairs({
    { "config template diagnostics use --init", on_write, SRC .. "/.chezmoi.yaml.tmpl", true },
    { "ordinary template diagnostics skip --init", on_write, SRC .. "/dot_init.tmpl", false },
    { "other special files skip --init", on_write, SRC .. "/.chezmoiexternal.toml.tmpl", false },
    { "unsupported config format skips --init", on_write, SRC .. "/.chezmoi.ini.tmpl", false },
    { "partials skip --init", on_write, SRC .. "/.chezmoitemplates/.chezmoi.toml.tmpl", false },
    { "config template preview uses --init", on_preview, SRC .. "/.chezmoi.json.tmpl", true },
    { "ordinary template preview skips --init", on_preview, SRC .. "/dot_initp.tmpl", false },
    { "config template outside source dir skips --init", on_preview, SRC .. "x/.chezmoi.toml.tmpl", false },
  }) do
    eq(c[1], c[2](c[3]), c[4])
  end
  eq("is_config_template nil -> false", resolve.is_config_template(nil), false)
  sent["execute-template"] = nil
  resolve.execute_template("{{ .chezmoi.os }}", function() end)
  eq("2-arg execute_template skips --init", used_init(), false)

  -- renaming a previewed buffer to the config template switches to --init
  local rb = make_buf(SRC .. "/dot_rename_preview.tmpl", { ft = "gotmpl", current = true })
  sent["execute-template"] = nil
  vim.cmd("Chezmoi preview")
  eq("preview before rename skips --init", used_init(), false)
  flush()
  vim.api.nvim_buf_set_name(rb, SRC .. "/.chezmoi.yaml.tmpl")
  local part = make_buf(SRC .. "/.chezmoitemplates/rename_trigger.tmpl")
  sent["execute-template"] = nil
  vim.api.nvim_exec_autocmds("BufWritePost", { buffer = part })
  eq("preview after rename uses --init", used_init(), true)
  vim.cmd("Chezmoi preview")
  vim.api.nvim_buf_delete(part, { force = true })
  vim.api.nvim_buf_delete(rb, { force = true })

  -- nonzero exit with empty stderr surfaces exit code diagnostic
  with_fake({ ["execute-template"] = { code = 1, stdout = "", stderr = "" } }, function()
    local eb = make_buf(SRC .. "/.chezmoi.yaml.tmpl", { ft = "gotmpl" })
    vim.api.nvim_exec_autocmds("BufWritePost", { buffer = eb })
    wait_for(function()
      return #vim.diagnostic.get(eb) > 0
    end)
    local d = vim.diagnostic.get(eb)
    eq("empty-stderr failure reports exit code", { #d, d[1].message:find("code 1", 1, true) ~= nil }, { 1, true })
    vim.api.nvim_buf_delete(eb, { force = true })
  end)

  local real_source_dir = resolve.source_dir
  resolve.source_dir = function()
    return nil
  end
  eq("no source dir means no --init", on_preview(SRC .. "/.chezmoi.yml.tmpl"), false)
  if vim.fn.has("win32") == 0 then
    local link = vim.fn.tempname()
    assert(uv.fs_symlink(SRC, link))
    resolve.source_dir = function()
      return link .. "/"
    end
    eq("symlinked source dir uses --init", {
      on_preview(SRC .. "/.chezmoi.jsonc.tmpl"),
      on_write(SRC .. "/.chezmoi.jsonc.tmpl"),
    }, { true, true })
    os.remove(link)
  end
  resolve.source_dir = real_source_dir
end

-- :Chezmoi! apply without chezmoi binary reports error instead of throwing
do
  local real_has = resolve.has_chezmoi
  resolve.has_chezmoi = function()
    return false
  end
  clear_notes()
  local ok = pcall(vim.cmd, "Chezmoi! apply")
  resolve.has_chezmoi = real_has
  eq("apply without chezmoi reports error cleanly", { ok, has_note("chezmoi executable not found") }, { true, true })
end

-- includeexpr + buffer-local keymaps + which-key integration
do
  local commands = require("chezmoi-template.commands")
  vim.fn.mkdir(SRC .. "/.chezmoitemplates/sub", "p")
  write_bytes(SRC .. "/.chezmoitemplates/part.tmpl", "hi\n")

  eq("includeexpr resolves template, ignores unknown/dir", {
    commands.includeexpr("part.tmpl"),
    commands.includeexpr("nope.tmpl"),
    commands.includeexpr("sub"),
  }, { SRC .. "/.chezmoitemplates/part.tmpl", "nope.tmpl", "sub" })

  local real_source_dir = resolve.source_dir
  resolve.source_dir = function()
    return nil
  end
  eq("includeexpr no-op without source dir", commands.includeexpr("part.tmpl"), "part.tmpl")
  resolve.source_dir = real_source_dir

  local ib = make_buf(SRC .. "/dot_include.tmpl", { listed = true })
  local ub = make_buf(CWD .. "/chezmoi-test-outside.tmpl", { listed = true })
  local kb = make_buf(SRC .. "/dot_keep.tmpl", { listed = true })
  vim.bo[kb].includeexpr = "MyOwn(v:fname)"
  for _, b in ipairs({ ib, ub, kb }) do
    vim.api.nvim_exec_autocmds("BufReadPost", { buffer = b })
  end
  eq("includeexpr attached only to managed buffers without clobbering", {
    vim.bo[ib].includeexpr:find("commands", 1, true) ~= nil,
    #vim.api.nvim_buf_get_keymap(ib, "n"),
    vim.bo[ub].includeexpr,
    vim.bo[kb].includeexpr,
  }, { true, 0, "", "MyOwn(v:fname)" })

  ct.config.keymaps.enabled, ct.config.keymaps.prefix = true, ",z"
  local wk_spec
  package.loaded["which-key"] = {
    add = function(s)
      wk_spec = s
    end,
  }
  local wb = make_buf(SRC .. "/dot_wk.tmpl", { listed = true, ft = "gotmpl", current = true })
  vim.api.nvim_exec_autocmds("BufReadPost", { buffer = wb })
  local maps = {}
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(wb, "n")) do
    maps[m.lhs] = m.rhs
  end
  eq(
    "keymaps + which-key group defaults",
    {
      maps[",zp"],
      vim.tbl_count(maps),
      wk_spec[1].group,
      wk_spec[1].icon.icon,
      wk_spec[3].icon ~= nil and wk_spec[6].icon ~= nil,
      wk_spec[2].buffer,
      wk_spec[3].desc,
      wk_spec[2].desc(),
      wk_spec[2].icon().color,
    },
    { "<Cmd>Chezmoi preview<CR>", 6, "chezmoi", vim.fn.nr2char(0xf015) .. " ", true, wb, "Apply", "Preview", "yellow" }
  )

  fake["execute-template"] = { code = 0, stdout = "wk\n" }
  resolve.seed(wb, "zsh")
  vim.cmd("Chezmoi preview")
  eq("preview open state in API and which-key", {
    commands.preview_is_open(wb),
    commands.preview_is_open(),
    wk_spec[2].desc(),
    wk_spec[2].icon().color,
  }, { true, true, "Close Preview", "green" })
  vim.cmd("Chezmoi preview")
  eq("preview_is_open false once closed", commands.preview_is_open(wb), false)

  ct.config.keymaps.icon = "@"
  local ob2 = make_buf(SRC .. "/dot_wk2.tmpl", { listed = true })
  vim.api.nvim_exec_autocmds("BufReadPost", { buffer = ob2 })
  eq("keymaps.icon overrides group glyph", wk_spec[1].icon.icon, "@")

  ct.config.keymaps.icon, ct.config.keymaps.enabled, ct.config.keymaps.prefix = nil, false, "<localleader>c"
  package.loaded["which-key"] = nil
  vim.fn.delete(SRC .. "/.chezmoitemplates", "rf")
end

-- preview.diff: in-place marks, backoff, live=false, diff=false, ignored/failed, cross-tab winbar
with_file(CWD .. "/chezmoi-test-diffme", "one\ntwo\nthree\n", function(deployed)
  with_fake({
    ["target-path"] = { code = 0, stdout = deployed .. "\n" },
    managed = { code = 0, stdout = SRC .. "/dot_chezmoi-test-diffme.tmpl\n" },
  }, function()
    local db = make_buf(SRC .. "/dot_chezmoi-test-diffme.tmpl", { listed = true, ft = "gotmpl", current = true })
    resolve.seed(db, "zsh")
    local ns = vim.api.nvim_create_namespace("chezmoi-template.preview-diff")
    local function marks(buf)
      return vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
    end

    ct.config.preview.diff = true
    vim.cmd("silent! only")
    fake["execute-template"] = { code = 0, stdout = "one\nCHANGED\nthree\nfour\n" }
    vim.cmd("Chezmoi preview")
    local dest = preview_dest()
    wait_for(function()
      return #marks(dest) > 0
    end)
    local added, virt = {}, nil
    for _, m in ipairs(marks(dest)) do
      if m[4].line_hl_group == "DiffAdd" then
        added[#added + 1] = m[2]
      end
      virt = virt or m[4].virt_lines
    end
    table.sort(added)
    eq("preview.diff marks additions, deletions, and winbar in one split", {
      #vim.api.nvim_tabpage_list_wins(0),
      vim.api.nvim_get_current_buf(),
      added,
      #marks(dest),
      virt and virt[1][1][1],
      virt and virt[1][1][2],
      vim.wo[vim.fn.bufwinid(dest)].winbar:find("vs deployed", 1, true) ~= nil,
    }, { 2, db, { 1, 3 }, 3, "two", "DiffDelete", true })

    -- marks clear once deployed file matches render
    write_bytes(deployed, "one\nCHANGED\nthree\nfour\n")
    vim.api.nvim_buf_set_lines(db, 0, -1, false, { "{{ .x }}" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = db })
    wait_for(function()
      return #marks(dest) == 0
    end)
    eq("marks clear once deployed file catches up", #marks(dest), 0)
    vim.cmd("Chezmoi preview")

    -- slow render backs off to on-write and stays in winbar
    clear_notes()
    ct.config.preview.slow_ms = 20
    fake["execute-template"] = { code = 0, stdout = "slow\n", delay_ms = 40 }
    vim.cmd("silent! only")
    vim.api.nvim_set_current_buf(db)
    vim.cmd("Chezmoi preview")
    dest = preview_dest()
    wait_for(function()
      return has_note("live preview paused")
    end)
    eq("slow render pauses live updates and labels winbar", {
      has_note("live preview paused"),
      vim.wo[vim.fn.bufwinid(dest)].winbar:find("on write", 1, true) ~= nil,
    }, { true, true })
    vim.cmd("Chezmoi preview")
    ct.config.preview.slow_ms = 500

    -- preview.live = false labels winbar from the start
    ct.config.preview.live = false
    vim.api.nvim_set_current_buf(db)
    vim.cmd("Chezmoi preview")
    eq(
      "preview.live off labelled in winbar",
      vim.wo[vim.fn.bufwinid(preview_dest())].winbar:find("on write", 1, true) ~= nil,
      true
    )
    vim.cmd("Chezmoi preview")
    ct.config.preview.live = true

    -- preview.diff = false marks nothing and leaves winbar bare
    ct.config.preview.diff = false
    vim.api.nvim_set_current_buf(db)
    fake["execute-template"] = { code = 0, stdout = "totally\ndifferent\n" }
    vim.cmd("Chezmoi preview")
    dest = preview_dest()
    flush()
    eq("preview.diff off unmarked and bare winbar", { #marks(dest), vim.wo[vim.fn.bufwinid(dest)].winbar }, { 0, "" })
    vim.cmd("Chezmoi preview")

    -- targetless, ignored, and failed-listing templates render unmarked
    ct.config.preview.diff = true
    local ig = make_buf(SRC .. "/README.md.tmpl", { listed = true, ft = "gotmpl", current = true })
    fake["execute-template"] = { code = 0, stdout = "completely\ndifferent\n" }
    for _, case in ipairs({
      { "targetless template", { code = 1, stdout = "" }, { code = 0, stdout = "" } },
      { "ignored template", { code = 0, stdout = deployed .. "\n" }, { code = 0, stdout = "" } },
      { "failed managed listing", { code = 0, stdout = deployed .. "\n" }, { code = 1, stdout = "", stderr = "dup" } },
    }) do
      fake["target-path"], fake["managed"] = case[2], case[3]
      resolve.invalidate()
      vim.cmd("Chezmoi preview")
      dest = preview_dest()
      wait_for(function()
        return vim.api.nvim_buf_get_lines(dest, 0, 1, false)[1] == "completely"
      end)
      flush()
      eq(case[1] .. " preview unmarked", { #marks(dest), vim.wo[vim.fn.bufwinid(dest)].winbar }, { 0, "" })
      vim.cmd("Chezmoi preview")
    end
    vim.api.nvim_buf_delete(ig, { force = true })

    -- switching tabs while deployed_target is pending still updates winbar
    fake["target-path"] = { code = 0, stdout = deployed .. "\n" }
    fake["managed"] = { code = 0, stdout = SRC .. "/dot_chezmoi-test-diffme.tmpl\n" }
    resolve.invalidate()
    vim.cmd("silent! only")
    vim.api.nvim_set_current_buf(db)
    fake["execute-template"] = { code = 0, stdout = "one\nCHANGED\nthree\n" }
    vim.cmd("Chezmoi preview")
    dest = preview_dest()
    vim.cmd("tabnew")
    wait_for(function()
      return #marks(dest) > 0
    end)
    vim.cmd("tabclose")
    eq(
      "preview diff winbar updates across tabs",
      vim.wo[vim.fn.bufwinid(dest)].winbar:find("vs deployed", 1, true) ~= nil,
      true
    )
    vim.cmd("Chezmoi preview")
    ct.config.preview.diff = false
  end)
end)

-- redirect, :Chezmoi! target guards, background targets, cold-start bootstrap
do
  local deployed = CWD .. "/chezmoi-test-deployed"
  with_fake({
    managed = { code = 0, stdout = deployed .. "\n" },
    ["source-path"] = { code = 0, stdout = SRC .. "/dot_chezmoi-test-deployed\n" },
  }, function()
    local rb = make_buf(deployed, { listed = true, current = true })
    clear_notes()
    vim.api.nvim_exec_autocmds("BufReadPost", { buffer = rb })
    wait_for(function()
      return has_note("redirected to source")
    end)
    eq("redirect jumps to source and wipes target", {
      has_note("redirected to source"),
      bufname(0):find("dot_chezmoi%-test%-deployed$") ~= nil,
      vim.api.nvim_buf_is_valid(rb),
    }, { true, true, false })

    with_file(deployed, "deployed\n", function()
      fake["target-path"] = { code = 0, stdout = deployed .. "\n" }
      fake["managed"] = { code = 0, stdout = deployed .. "\n" .. SRC .. "/dot_chezmoi-test-deployed\n" }
      resolve.invalidate()
      clear_notes()
      vim.cmd("Chezmoi! target")
      wait_for(function()
        return bufname(0) == deployed
      end)
      flush()
      eq(
        "Chezmoi! target opens deployed without bouncing back",
        { bufname(0), has_note("redirected to source") },
        { deployed, false }
      )
      vim.api.nvim_buf_delete(0, { force = true })

      -- switched window notifies instead of clobbering
      local other = make_buf(SRC .. "/dot_chezmoi-test-other", { listed = true })
      local src_buf = vim.fn.bufnr(SRC .. "/dot_chezmoi-test-deployed")
      vim.cmd("silent! only")
      vim.api.nvim_set_current_buf(src_buf)
      resolve.invalidate()
      clear_notes()
      vim.cmd("Chezmoi! target")
      vim.cmd("vsplit")
      vim.api.nvim_set_current_buf(other)
      wait_for(function()
        return has_note("chezmoi-test-deployed")
      end)
      eq("Chezmoi! target notifies when window changed", {
        vim.api.nvim_get_current_buf(),
        has_note("chezmoi-test-deployed"),
      }, { other, true })
      vim.cmd("silent! only")

      -- E37 under nohidden reports error and resets opening_target
      local prev_hidden = vim.o.hidden
      vim.o.hidden = false
      vim.api.nvim_set_current_buf(src_buf)
      vim.bo[src_buf].modified = true
      clear_notes()
      vim.cmd("Chezmoi! target")
      wait_for(function()
        return has_note("E37")
      end)
      eq("Chezmoi! target reports E37 under nohidden", has_note("E37"), true)
      vim.bo[src_buf].modified, vim.o.hidden = false, prev_hidden

      local rb2 = make_buf(deployed, { listed = true, current = true })
      clear_notes()
      vim.api.nvim_exec_autocmds("BufReadPost", { buffer = rb2 })
      wait_for(function()
        return has_note("redirected to source")
      end)
      eq("redirect still works after E37", has_note("redirected to source"), true)
      vim.api.nvim_buf_delete(other, { force = true })
      vim.api.nvim_buf_delete(src_buf, { force = true })
    end)

    -- background target buffer (no window) is left alone
    local hidden = CWD .. "/chezmoi-test-hidden"
    fake["managed"] = { code = 0, stdout = hidden .. "\n" }
    resolve.invalidate()
    local hb = make_buf(hidden, { listed = true })
    clear_notes()
    vim.api.nvim_exec_autocmds("BufReadPost", { buffer = hb })
    flush()
    eq(
      "background target buffer not redirected",
      { has_note("redirected to source"), vim.api.nvim_buf_is_valid(hb) },
      { false, true }
    )
    vim.api.nvim_buf_delete(hb, { force = true })
  end)

  -- cold-start bootstrap with redirect enabled
  ct._registered, ct._activated = false, false
  ct._register()
  vim.api.nvim_exec_autocmds("BufReadPre", { buffer = make_buf() })
  eq("unnamed buffer does not activate", ct._activated, false)

  local cold = CWD .. "/chezmoi-test-cold"
  with_fake({
    managed = { code = 0, stdout = cold .. "\n" },
    ["source-path"] = { code = 0, stdout = SRC .. "/dot_chezmoi-test-cold\n" },
  }, function()
    local cb = make_buf(cold, { listed = true, current = true })
    clear_notes()
    vim.api.nvim_exec_autocmds("BufReadPre", { buffer = cb })
    eq("deployed file activates plugin on redirect", ct._activated, true)
    vim.api.nvim_exec_autocmds("BufReadPost", { buffer = cb })
    wait_for(function()
      return has_note("redirected to source")
    end)
    eq("cold-start redirect lands on source and wipes target", {
      bufname(0):find("dot_chezmoi%-test%-cold$") ~= nil,
      vim.api.nvim_buf_is_valid(cb),
    }, { true, false })
  end)
end

clear_notes()
vim.api.nvim_set_current_buf(tb)
vim.cmd("Chezmoi source")
eq("Chezmoi source inside source dir notifies", has_note("already in the chezmoi source directory"), true)

-- picker: build, walk, _seed_preview, select, unknown backend, 4 plugin backends, decrypted previews
do
  local picker = require("chezmoi-template.picker")
  local rels = { "dot_zshrc.tmpl", ".chezmoi.toml.tmpl", ".git/config", ".chezmoidata.yaml", ".chezmoiignore" }
  local built = picker.build(rels, SRC .. "/", { display = "target", exclude = picker.DEFAULT_EXCLUDE })
  eq("picker.build hides internals and joins abs path", {
    built[1] and built[1].display,
    built[2] and built[2].display,
    built[2] and built[2].abs,
    built[3],
  }, { ".chezmoiignore", ".zshrc", SRC .. "/dot_zshrc.tmpl", nil })
  eq(
    "picker.build source display",
    picker.build({ "dot_zshrc.tmpl" }, SRC .. "/", { display = "source", exclude = {} })[1].display,
    "dot_zshrc.tmpl"
  )
  local coll = picker.build({ "dot_foo", "dot_foo.tmpl" }, SRC .. "/", { display = "target", exclude = {} })
  eq("picker.build disambiguates collisions", { coll[1].display, coll[2].display }, { ".foo", ".foo (dot_foo.tmpl)" })

  vim.fn.mkdir(SRC .. "/pick_walk/.git", "p")
  write_bytes(SRC .. "/pick_walk/dot_walkme.tmpl", "hi\n")
  write_bytes(SRC .. "/pick_walk/.git/config", "x\n")
  local walked = picker.walk(SRC .. "/")
  eq("picker.walk finds files and prunes .git", {
    vim.tbl_contains(walked, "pick_walk/dot_walkme.tmpl"),
    vim.tbl_contains(walked, "pick_walk/.git/config"),
  }, { true, false })
  vim.fn.delete(SRC .. "/pick_walk", "rf")

  with_fake({ ["target-path"] = { code = 1, stdout = "" } }, function()
    local pv = make_buf(nil, { target_ft = "stale" })
    picker._seed_preview(pv, SRC .. "/dot_profile.tmpl")
    local seeded = vim.b[pv].chezmoi_target_ft
    picker._seed_preview(pv, "/outside/dot_x.tmpl")
    eq("seed_preview seeds and clears stale vars", { seeded, vim.b[pv].chezmoi_target_ft }, { "sh", nil })
  end)

  local lp = make_buf(nil, { lines = { "local x = 1" } })
  vim.treesitter.start(lp, "lua")
  picker._seed_preview(lp, SRC .. "/dot_config/init.lua")
  local hl_plain = vim.treesitter.highlighter.active[lp]
  picker._seed_preview(lp, SRC .. "/dot_config/init.lua.tmpl")
  local hl_tmpl = vim.treesitter.highlighter.active[lp]
  eq("seed_preview keeps plain lang and restarts templates", {
    hl_plain and hl_plain.tree:lang(),
    hl_tmpl == nil or hl_tmpl.tree:lang() == "gotmpl",
  }, { "lua", true })

  with_file(SRC .. "/dot_pick_me.tmpl", "# hi\n", function(pick_me)
    ct.config.picker = "select"
    local real_select = vim.ui.select
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.ui.select = function(items, _, cb)
      for _, it in ipairs(items) do
        if it.display == ".pick_me" then
          return cb(it)
        end
      end
      cb(nil)
    end
    vim.cmd("Chezmoi pick")
    eq("select backend edits picked source", bufname(), pick_me)
    vim.ui.select = real_select

    clear_notes()
    ct.config.picker = "nope"
    vim.cmd("Chezmoi pick")
    eq("unknown picker backend errors", has_note("unknown picker"), true)

    local picked = {}
    local function preload(mod, val)
      package.preload[mod] = function()
        return val
      end
    end
    preload("snacks", {
      picker = {
        pick = function(o)
          picked.snacks = o
        end,
      },
      util = {
        icon = function(name)
          return "N:" .. name, "NameHl"
        end,
      },
    })
    preload("snacks.picker.preview", { file = function() end })
    preload("telescope.pickers", {
      new = function(_, opts)
        return {
          find = function()
            picked.telescope = opts
          end,
        }
      end,
    })
    preload("telescope.finders", {
      new_table = function(o)
        return o
      end,
    })
    preload("telescope.previewers", {
      new_buffer_previewer = function(o)
        return o
      end,
    })
    preload(
      "telescope.config",
      { values = { generic_sorter = function() end, buffer_previewer_maker = function() end } }
    )
    preload("fzf-lua", {
      fzf_exec = function(lines, o)
        picked.fzf = { lines = lines, opts = o }
      end,
    })
    preload("fzf-lua.previewer.builtin", {
      buffer_or_file = {
        extend = function()
          return { super = { new = function() end, preview_buf_post = function() end } }
        end,
      },
    })
    preload("mini.pick", {
      start = function(o)
        picked.mini = o
      end,
      default_preview = function() end,
    })

    local function by_display(items, key)
      for _, it in ipairs(items) do
        if it[key] == ".pick_me" then
          return it
        end
      end
    end

    ct.config.picker = "snacks"
    vim.cmd("Chezmoi pick")
    local sitem = by_display(picked.snacks.items, "text")
    eq("snacks entries and icons", {
      sitem.text,
      sitem.file,
      picked.snacks.format(sitem)[1][1],
      picked.snacks.format({ text = "run.lua", file = SRC .. "/run.lua" })[1][1],
    }, { ".pick_me", pick_me, SRC .. "/.pick_me ", "N:run.lua " })

    ct.config.picker = "telescope"
    vim.cmd("Chezmoi pick")
    local tentry
    for _, e in ipairs(picked.telescope.finder.results) do
      if e.display == ".pick_me" then
        tentry = picked.telescope.finder.entry_maker(e)
      end
    end
    eq("telescope entry maps display to source", { tentry.display, tentry.path }, { ".pick_me", pick_me })

    ct.config.picker = "fzf-lua"
    vim.cmd("Chezmoi pick")
    picked.fzf.opts.actions["default"]({ ".pick_me" })
    eq(
      "fzf-lua lines and default action",
      { vim.tbl_contains(picked.fzf.lines, ".pick_me"), bufname() },
      { true, pick_me }
    )

    ct.config.picker = "mini"
    vim.cmd("Chezmoi pick")
    local mitem = by_display(picked.mini.source.items, "text")
    eq("mini entry maps display to source", { mitem.text, mitem.path }, { ".pick_me", pick_me })

    -- exclude stacking and exclude = false
    with_file(SRC .. "/.chezmoiroot", "x", function()
      local function displays()
        local out = {}
        for _, it in ipairs(picked.snacks.items) do
          out[it.text] = true
        end
        return out
      end
      ct.config.picker = { backend = "snacks", exclude = { "pick_me" } }
      vim.cmd("Chezmoi pick")
      local shown = displays()
      eq("user exclude stacks with defaults", { shown[".pick_me"], shown[".chezmoiroot"] }, { nil, nil })
      ct.config.picker = { backend = "snacks", exclude = false }
      vim.cmd("Chezmoi pick")
      shown = displays()
      eq("exclude = false shows everything", { shown[".pick_me"], shown[".chezmoiroot"] }, { true, true })
    end)

    -- decrypted previews across all 4 backends + once-per-session cache
    with_file(SRC .. "/enc_pick.tmpl.age", "CIPHERTEXT", function(enc_pick)
      with_fake({
        ["target-path"] = { code = 0, stdout = SRC .. "/.zshrc\n" },
        decrypt = { code = 0, stdout = "secret {{ .x }}\n" },
        managed = { code = 0, stdout = enc_pick .. "\n" },
      }, function()
        local d0 = spawns["decrypt"] or 0
        local pv1, pv2, pv3, pv4 = make_buf(), make_buf(), make_buf(), make_buf()

        ct.config.picker = "snacks"
        vim.cmd("Chezmoi pick")
        picked.snacks.preview({ buf = pv1, item = { file = enc_pick } })
        picked.snacks.preview({ buf = pv1, item = { file = enc_pick } })
        eq("snacks decrypted preview and session cache", {
          vim.api.nvim_buf_get_lines(pv1, 0, -1, false),
          vim.bo[pv1].filetype,
          vim.b[pv1].chezmoi_target_ft,
          spawns["decrypt"],
        }, { { "secret {{ .x }}" }, "gotmpl", "zsh", d0 + 1 })

        ct.config.picker = "telescope"
        vim.cmd("Chezmoi pick")
        local eentry, pentry
        for _, e in ipairs(picked.telescope.finder.results) do
          if e.abs == enc_pick then
            eentry = picked.telescope.finder.entry_maker(e)
          elseif e.abs == pick_me then
            pentry = picked.telescope.finder.entry_maker(e)
          end
        end
        picked.telescope.previewer.define_preview({ state = { bufnr = pv2 } }, eentry)
        local made = false
        require("telescope.config").values.buffer_previewer_maker = function()
          made = true
        end
        picked.telescope.previewer.define_preview({ state = { bufnr = pv2 } }, pentry)
        eq("telescope decrypted preview and plain fallthrough", {
          vim.api.nvim_buf_get_lines(pv2, 0, -1, false),
          made,
        }, { { "secret {{ .x }}" }, true })

        ct.config.picker = "fzf-lua"
        vim.cmd("Chezmoi pick")
        picked.fzf.opts.previewer.preview_buf_post({ preview_bufnr = pv3 }, { path = enc_pick })
        eq("fzf-lua preview decrypts", vim.api.nvim_buf_get_lines(pv3, 0, -1, false), { "secret {{ .x }}" })

        ct.config.picker = "mini"
        vim.cmd("Chezmoi pick")
        picked.mini.source.preview(pv4, { path = enc_pick })
        eq("mini preview decrypts", vim.api.nvim_buf_get_lines(pv4, 0, -1, false), { "secret {{ .x }}" })

        for _, b in ipairs({ pv1, pv2, pv3, pv4 }) do
          vim.api.nvim_buf_delete(b, { force = true })
        end
      end)
    end)

    ct.config.picker = nil
    local pb2 = vim.fn.bufnr(pick_me)
    if pb2 ~= -1 then
      vim.api.nvim_buf_delete(pb2, { force = true })
    end
  end)
end

-- encryption: _activate safety, roundtrip, exclude, write safety, late setup, encryption.text
do
  local before = #vim.api.nvim_get_autocmds({ group = "chezmoi-template.encryption" })
  ct._activated = false
  ct._activate()
  eq(
    "activate leaves encryption augroup intact",
    #vim.api.nvim_get_autocmds({ group = "chezmoi-template.encryption" }),
    before
  )

  with_file(SRC .. "/enc_roundtrip.age", "BINARYGARBAGE", function(age)
    fake["decrypt"] = { code = 0, stdout = "s3cret line\n" }
    vim.cmd.edit(vim.fn.fnameescape(age))
    local eb = vim.api.nvim_get_current_buf()
    eq("encrypted read decrypts with no swapfile", {
      vim.api.nvim_buf_get_lines(eb, 0, -1, false),
      vim.bo[eb].swapfile,
      vim.bo[eb].modified,
    }, { { "s3cret line" }, false, false })
    fake["encrypt"] = { code = 0, stdout = "ENCRYPTED-BLOB" }
    vim.api.nvim_buf_set_lines(eb, 0, -1, false, { "changed" })
    vim.cmd.write()
    eq(
      "encrypted write updates disk and clears modified",
      { read_bytes(age), vim.bo[eb].modified },
      { "ENCRYPTED-BLOB", false }
    )
    vim.api.nvim_buf_delete(eb, { force = true })
  end)

  with_file(SRC .. "/skipme.age", "PLAIN", function(skip)
    vim.cmd.edit(vim.fn.fnameescape(skip))
    local sb = vim.api.nvim_get_current_buf()
    eq("excluded *.age opens raw", vim.api.nvim_buf_get_lines(sb, 0, -1, false), { "PLAIN" })
    vim.api.nvim_buf_delete(sb, { force = true })
  end)

  with_file(SRC .. "/enc_safety.age", "CIPHERTEXT", function(age)
    fake["decrypt"] = { code = 1, stdout = "", stderr = "no identity" }
    fake["encrypt"] = { code = 0, stdout = "DOUBLE-ENCRYPTED" }
    vim.cmd.edit(vim.fn.fnameescape(age))
    local b = vim.api.nvim_get_current_buf()
    local range = SRC .. "/enc_range.age"
    eq("undecrypted buffer refuses save and range write", {
      pcall(vim.cmd.write),
      read_bytes(age),
      (pcall(vim.cmd, "1write " .. vim.fn.fnameescape(range))),
    }, { false, "CIPHERTEXT", false })

    fake["decrypt"] = { code = 0, stdout = "plain\n" }
    vim.cmd("edit!")
    local n = #vim.api.nvim_get_autocmds({ group = "chezmoi-template.encryption", buffer = b })
    vim.cmd("edit!")
    eq("reload decrypts without stacking handlers", {
      #vim.api.nvim_get_autocmds({ group = "chezmoi-template.encryption", buffer = b }),
      vim.api.nvim_buf_get_lines(b, 0, -1, false),
    }, { n, { "plain" } })

    vim.api.nvim_buf_set_lines(b, 0, -1, false, { "edited", "two lines, so :1write is partial" })
    fake["encrypt"] = { code = 1, stdout = "", stderr = "no recipients" }
    clear_notes()
    eq("failed encrypt aborts write and keeps buffer/disk intact", {
      pcall(vim.cmd.write),
      has_note("no recipients"),
      vim.bo[b].modified,
      read_bytes(age),
    }, { false, true, true, "CIPHERTEXT" })

    fake["encrypt"] = { code = 0, stdout = "ENCRYPTED" }
    eq("partial write and append refused", {
      pcall(vim.cmd, "1write!"),
      pcall(vim.cmd, "write >>"),
      read_bytes(age),
    }, { false, false, "CIPHERTEXT" })

    vim.cmd("1write " .. vim.fn.fnameescape(range))
    eq("range write to another file encrypts only range", {
      read_bytes(range),
      stdin["encrypt"],
      vim.bo[b].modified,
    }, { "ENCRYPTED", "edited\n", true })
    os.remove(range)

    fake["encrypt"] = { code = 1, stdout = "", stderr = "no recipients" }
    clear_notes()
    eq("failed range encrypt writes nothing", {
      pcall(vim.cmd, "1write " .. vim.fn.fnameescape(range)),
      has_note("no recipients"),
      (uv.fs_stat(range)),
    }, { false, true, nil })

    fake["encrypt"] = { code = 0, stdout = "ENCRYPTED" }
    uv.fs_chmod(age, 384)
    vim.cmd.write()
    eq("encrypted write replaces atomically with no temp file", {
      read_bytes(age),
      (uv.fs_stat(SRC .. "/.enc_safety.age.tmp")),
    }, { "ENCRYPTED", nil })
    if vim.fn.has("win32") == 0 then
      eq("encrypted write keeps file mode", uv.fs_stat(age).mode % 512, 384)
    end
    vim.api.nvim_buf_delete(b, { force = true })
  end)

  local new = SRC .. "/enc_new.age"
  vim.cmd.edit(vim.fn.fnameescape(new))
  local nb = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(nb, 0, -1, false, { "fresh secret" })
  vim.cmd.write()
  eq(
    "new encrypted file has no swapfile and writes encrypted",
    { vim.bo[nb].swapfile, read_bytes(new) },
    { false, "ENCRYPTED" }
  )
  vim.api.nvim_buf_delete(nb, { force = true })
  os.remove(new)

  vim.cmd.edit(vim.fn.fnameescape(SRC .. "/skipme_new.age"))
  local pb = vim.api.nvim_get_current_buf()
  eq(
    "excluded new *.age gets no handler",
    #vim.api.nvim_get_autocmds({ group = "chezmoi-template.encryption", buffer = pb }),
    0
  )
  vim.api.nvim_buf_delete(pb, { force = true })

  -- two-call setup order: bootstrap setup({}) then lazy.nvim setup({ encryption = { enabled = true } })
  ct.config.encryption.enabled, ct._registered = false, nil
  pcall(vim.api.nvim_del_augroup_by_name, "chezmoi-template.encryption")
  ct.setup({})
  ct.setup({ encryption = { enabled = true } })
  local ok_e, aus = pcall(vim.api.nvim_get_autocmds, { group = "chezmoi-template.encryption" })
  eq("setup after registration arms encryption", ok_e and #aus > 0, true)
  with_file(SRC .. "/enc_late_arm.age", "CIPHERTEXT", function(age)
    fake["decrypt"] = { code = 0, stdout = "armed late\n" }
    vim.cmd.edit(vim.fn.fnameescape(age))
    local lb = vim.api.nvim_get_current_buf()
    eq("*.age decrypts when opts enabled it", vim.api.nvim_buf_get_lines(lb, 0, -1, false), { "armed late" })
    vim.api.nvim_buf_delete(lb, { force = true })
  end)
  pcall(vim.api.nvim_del_augroup_by_name, "chezmoi-template.bootstrap")
  require("chezmoi-template.commands").setup()

  local enc = require("chezmoi-template.encryption")
  ct.config.encryption.exclude = { "skipme" }
  fake["decrypt"] = { code = 0, stdout = "plain\n" }
  eq("encryption.text eligibility", {
    enc.text(SRC .. "/t.age"),
    enc.text(SRC .. "/t.txt"),
    enc.text("/outside/t.age"),
    enc.text(SRC .. "/skipme.age"),
  }, { "plain\n", nil, nil, nil })
  fake["decrypt"] = { code = 1, stderr = "boom" }
  eq("encryption.text nil on failure", enc.text(SRC .. "/t.age"), nil)
  ct.config.encryption.enabled = false
  eq("encryption.text nil while disabled", enc.text(SRC .. "/t.age"), nil)
  ct.config.encryption.enabled = true
end

-- inject autocmds: *.tmpl, partials, plain sources (all without spawning `managed`)
with_fake({ ["target-path"] = { code = 1, stdout = "" } }, function()
  local m0 = spawns["managed"] or 0
  with_file(SRC .. "/dot_seed_check.json.tmpl", '{ "os": "{{ .chezmoi.os }}" }\n', function(tmpl)
    vim.cmd.edit(vim.fn.fnameescape(tmpl))
    local b = vim.api.nvim_get_current_buf()
    eq("*.tmpl seeds ft as gotmpl without managed", {
      vim.b[b].chezmoi_target_ft,
      vim.bo[b].filetype,
      spawns["managed"] or 0,
    }, { "json", "gotmpl", m0 })
    vim.api.nvim_buf_delete(b, { force = true })
  end)

  vim.fn.mkdir(SRC .. "/.chezmoitemplates", "p")
  with_file(SRC .. "/.chezmoitemplates/greeting.json", "{}\n", function(partial)
    vim.cmd.edit(vim.fn.fnameescape(partial))
    local pb = vim.api.nvim_get_current_buf()
    eq("partials seed ft and force gotmpl", { vim.b[pb].chezmoi_target_ft, vim.bo[pb].filetype }, { "json", "gotmpl" })
    vim.api.nvim_buf_delete(pb, { force = true })
  end)
  vim.fn.delete(SRC .. "/.chezmoitemplates", "d")

  with_file(SRC .. "/dot_plain_check", "# plain\nexport PLAIN=1\n", function(plain)
    vim.cmd.edit(vim.fn.fnameescape(plain))
    local b = vim.api.nvim_get_current_buf()
    eq("plain file without target keeps ft and skips managed", {
      vim.bo[b].filetype ~= "zsh",
      spawns["managed"] or 0,
    }, { true, m0 })
    vim.api.nvim_buf_delete(b, { force = true })

    with_fake({ ["target-path"] = { code = 0, stdout = SRC .. "/.zshrc\n" } }, function()
      vim.cmd.edit(vim.fn.fnameescape(plain))
      b = vim.api.nvim_get_current_buf()
      eq("plain managed file typed as target without managed", {
        vim.bo[b].filetype,
        vim.b[b].chezmoi_target_ft,
        spawns["managed"] or 0,
      }, { "zsh", "zsh", m0 })
      vim.api.nvim_buf_delete(b, { force = true })
    end)
  end)

  ct.config.inject.exclude = { "dot_config/excluded" }
  local xb, yb = make_buf(), make_buf()
  require("chezmoi-template.inject").seed_buffer(xb, SRC .. "/private_dot_config/excluded.json.tmpl")
  ct.config.inject.exclude = { "excluded%.json%.tmpl" }
  require("chezmoi-template.inject").seed_buffer(yb, SRC .. "/dot_included.json.tmpl")
  eq("inject.exclude skips matches and seeds others", {
    vim.b[xb].chezmoi_target_lang,
    vim.b[xb].chezmoi_target_ft,
    vim.b[yb].chezmoi_target_ft,
  }, { nil, nil, "json" })
  ct.config.inject.exclude = {}
end)

-- inject-chezmoi! directive + has_parser
do
  local b = make_buf(nil, { lines = { "export A=1", '{{ if eq .chezmoi.os "darwin" }}', "brew", "{{ end }}" } })
  vim.b[b].chezmoi_target_lang = "lua"
  local ok_p, parser = pcall(vim.treesitter.get_parser, b, "gotmpl")
  if ok_p and parser then
    parser:parse(true)
    eq("directive injects seeded language", vim.tbl_contains(vim.tbl_keys(parser:children()), "lua"), true)
  end

  local handler
  local real_add = vim.treesitter.query.add_directive
  vim.treesitter.query.add_directive = function(name, fn, opts)
    if name == "inject-chezmoi!" then
      handler = fn
    end
    return real_add(name, fn, opts)
  end
  require("chezmoi-template.inject").register_directive()
  vim.treesitter.query.add_directive = real_add

  local function injected(name, lang)
    local buf = make_buf(name)
    vim.b[buf].chezmoi_target_lang = lang
    local md = {}
    handler(nil, nil, buf, nil, md)
    vim.api.nvim_buf_delete(buf, { force = true })
    return md["injection.language"]
  end

  eq("directive seeded, fallback, missing parser, gotmpl", {
    injected("/x/seeded_a.tmpl", "lua"),
    injected("/x/dot_fallback.lua.tmpl"),
    injected("/x/seeded_b.tmpl", "no_such_lang_xyz"),
    injected("/x/literal_demo.tmpl"),
  }, { "lua", "lua", nil, nil })
  ct.config.inject.exclude = { "skip_inject" }
  eq("directive honors inject.exclude", injected("/x/skip_inject.lua.tmpl"), nil)
  ct.config.inject.exclude, ct.config.inject.enabled = {}, false
  eq("directive honors inject.enabled", injected("/x/disabled.lua.tmpl", "lua"), nil)
  ct.config.inject.enabled = true
  eq(
    "has_parser bundled vs missing",
    { resolve.has_parser("lua"), resolve.has_parser("no_such_lang_xyz") },
    { true, false }
  )
end

-- health, apply.force, public list() and edit()
do
  local reports, real_health = {}, vim.health
  vim.health = setmetatable({}, {
    __index = function(_, k)
      return function(msg)
        reports[#reports + 1] = k .. ": " .. tostring(msg)
      end
    end,
  })
  require("chezmoi-template.health").check()
  vim.health = real_health
  eq("health reports run", { #reports >= 4, reports[2]:find("chezmoi executable", 1, true) ~= nil }, { true, true })
end

with_fake({
  apply = { code = 0, stdout = "" },
  ["target-path"] = { code = 0, stdout = SRC .. "/.force\n" },
  managed = { code = 0, stdout = SRC .. "/dot_force.tmpl\n" },
}, function()
  local fb = make_buf(SRC .. "/dot_force.tmpl", { listed = true, current = true })
  ct.config.apply.force = true
  clear_notes()
  vim.cmd("Chezmoi apply")
  wait_for(function()
    return has_note("applied")
  end)
  eq("apply.force passes --force", vim.tbl_contains(sent["apply"], "--force"), true)
  ct.config.apply.force = false
  vim.api.nvim_buf_delete(fb, { force = true })
end)

with_fake({
  managed = { code = 0, stdout = "/home/u/.zshrc\n/home/u/.gitconfig\n" },
  ["source-path"] = { code = 0, stdout = SRC .. "/dot_zshrc.tmpl\n" .. SRC .. "/dot_gitconfig\n" },
}, function()
  local files = ct.list()
  eq("ct.list pairs targets with sources in order", files, {
    { source = SRC .. "/dot_zshrc.tmpl", target = "/home/u/.zshrc" },
    { source = SRC .. "/dot_gitconfig", target = "/home/u/.gitconfig" },
  })
  fake["source-path"] = { code = 0, stdout = SRC .. "/dot_gitconfig.tmpl\n" }
  ct.edit("~/.gitconfig")
  eq("ct.edit opens resolved source", bufname(), SRC .. "/dot_gitconfig.tmpl")
end)

-- Last in file: _register arms encryption even when disabled, leaving *.age raw.
do
  pcall(vim.api.nvim_del_augroup_by_name, "chezmoi-template.encryption")
  ct.config.encryption.enabled, ct._registered = false, false
  ct._register()
  local ok_e, aus = pcall(vim.api.nvim_get_autocmds, { group = "chezmoi-template.encryption" })
  eq("_register wires encryption regardless of flag", ok_e and #aus > 0, true)
  with_file(SRC .. "/enc_disabled.age", "CIPHERTEXT", function(off)
    fake["decrypt"] = { code = 0, stdout = "must not appear\n" }
    vim.cmd.edit(vim.fn.fnameescape(off))
    local ob = vim.api.nvim_get_current_buf()
    eq("*.age opens raw while encryption is disabled", vim.api.nvim_buf_get_lines(ob, 0, -1, false), { "CIPHERTEXT" })
    vim.api.nvim_buf_delete(ob, { force = true })
  end)
end

if os.getenv("COVERAGE") then
  require("luacov.runner").shutdown()
end

if failures > 0 then
  error(failures .. " test case(s) failed")
end
print("all tests passed")
