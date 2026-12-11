local format = require("chezmoi-template.format")

local failures = 0

local function run_case(name, target_ft, input, expected, check_masked)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.b[buf].chezmoi_target_ft = target_ft
  local result, done
  format.formatter.format(nil, { buf = buf }, input, function(err, out)
    assert(not err, ("%s: formatter error: %s"):format(name, tostring(err)))
    result = out
    done = true
  end)
  vim.wait(5000, function()
    return done
  end)
  assert(done, name .. ": formatter did not finish")

  local ok = #result == #expected
  if ok then
    for i = 1, #expected do
      if result[i] ~= expected[i] then
        ok = false
        break
      end
    end
  end
  if not ok then
    failures = failures + 1
    print("FAIL " .. name)
    for i = 1, math.max(#result, #expected) do
      if result[i] ~= expected[i] then
        print(("  line %d\n    want: [%s]\n    got:  [%s]"):format(i, tostring(expected[i]), tostring(result[i])))
      end
    end
  elseif check_masked then
    local merr = check_masked(_G.captured_masked)
    if merr then
      failures = failures + 1
      print("FAIL " .. name .. " (masked check): " .. merr)
    else
      print("ok   " .. name)
    end
  else
    print("ok   " .. name)
  end
end

-- 1. zsh: nested directives round-trip; interior indent normalized
run_case("zsh nested if/range", "zsh", {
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

-- 2. toml: inline template after `=` masked as a quoted token, restored intact
run_case("toml inline value", "toml", {
  "[data]",
  "hostname = {{ .chezmoi.hostname | quote }}",
}, {
  "[data]",
  "hostname = {{ .chezmoi.hostname | quote }}",
}, function(masked)
  for _, l in ipairs(masked) do
    if l:match("^hostname") and not l:match('= "') then
      return "inline placeholder after = is not quoted: " .. l
    end
  end
end)

-- 3. json target: comment placeholders must be // (jsonc path)
run_case("json whole-line directive", "json", {
  "{",
  "{{- if .work }}",
  '  "email": {{ .work_email | quote }},',
  "{{- end }}",
  '  "name": "x"',
  "}",
}, {
  "{",
  "{{- if .work }}",
  '  "email": {{ .work_email | quote }},',
  "{{- end }}",
  '  "name": "x"',
  "}",
}, function(masked)
  for _, l in ipairs(masked) do
    if l:match("CHEZMOI_TMPL_%d+$") and not l:match("^%s*//") then
      return "whole-line placeholder is not a // comment: " .. l
    end
  end
end)

-- 4. html target: block commentstring — placeholder must be a CLOSED comment
run_case("html block comment placeholder", "html", {
  "<html>",
  "{{- if .fancy }}",
  "<body>hi</body>",
  "{{- end }}",
  "</html>",
}, {
  "<html>",
  "{{- if .fancy }}",
  "<body>hi</body>",
  "{{- end }}",
  "</html>",
}, function(masked)
  for _, l in ipairs(masked) do
    if l:find("<!--", 1, true) and not l:find("-->", 1, true) then
      return "unclosed comment placeholder: " .. l
    end
  end
end)

-- 5. collision: file already contains the sentinel literally
run_case("sentinel collision", "sh", {
  'echo "CHEZMOI_TMPL_1"',
  "{{- if .x }}",
  'echo "CHEZMOI_TMPL_2 stays"',
  "{{- end }}",
}, {
  'echo "CHEZMOI_TMPL_1"',
  "{{- if .x }}",
  'echo "CHEZMOI_TMPL_2 stays"',
  "{{- end }}",
})

-- 6. directive-interior indenter: installer-style block, mispadded input
run_case("directive indent depths", "sh", {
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

-- 7. multi-line action span restored verbatim
run_case("multi-line span", "sh", {
  "{{- /* header comment",
  "       spanning lines */}}",
  "echo hi",
}, {
  "{{- /* header comment",
  "       spanning lines */}}",
  "echo hi",
})

-- 8. toml: a template spliced into a BARE KEY must stay unquoted — quoting it
-- there splits the identifier (`is_"TOKEN" = …`) and taplo rejects the file.
run_case("toml inline key fragment", "toml", {
  "[data]",
  "is_{{ $r }} = {{ has $r $roles }}",
}, {
  "[data]",
  "is_{{ $r }} = {{ has $r $roles }}",
}, function(masked)
  for _, l in ipairs(masked) do
    if l:match('^is_"') then
      return "key-position placeholder was quoted: " .. l
    end
  end
end)

-- 9. coarse fallback: some lines have no valid token form — a control-flow pair
-- wrapping content, or a template glued to a bare word. Rather than failing the
-- whole file, those are re-masked as inert comment placeholders so the rest of
-- the file still formats and the lines themselves round-trip untouched.
_G.conform_reject = function(masked)
  for _, l in ipairs(masked) do
    if l:match("CHEZMOI_TMPL_%d+_%d+") then -- reject any fine (token) masking
      return true
    end
  end
end
run_case("coarse fallback on unmaskable lines", "toml", {
  "[d]",
  "{{ if .on }}k = 1{{ end }}",
  "k = {{ .x }}suffix",
}, {
  "[d]",
  "{{ if .on }}k = 1{{ end }}",
  "k = {{ .x }}suffix",
}, function(masked)
  for i = 2, 3 do
    if not masked[i]:match("^#%s*CHEZMOI_TMPL_%d+$") then
      return "line " .. i .. " is not a whole-line comment placeholder: " .. masked[i]
    end
  end
end)
_G.conform_reject = nil

-- a target with no formatter returns the input untouched, without an error
-- and without running conform (no second, coarse attempt either)
do
  local buf = vim.api.nvim_create_buf(false, true)
  vim.b[buf].chezmoi_target_ft = "gitconfig"
  _G.conform_none = true
  _G.captured_masked = nil
  local input = { "[user]", "  name = {{ .name }}" }
  local got_err, got, done
  format.formatter.format(nil, { buf = buf }, input, function(err, out)
    got_err, got, done = err, out, true
  end)
  vim.wait(5000, function()
    return done
  end)
  _G.conform_none = nil
  local ok = done and got_err == nil and vim.deep_equal(got, input) and _G.captured_masked == nil
  if not ok then
    failures = failures + 1
    print("FAIL no formatter returns the input untouched: " .. vim.inspect({ got_err, got, _G.captured_masked }))
  else
    print("ok   no formatter returns the input untouched")
  end
  vim.api.nvim_buf_delete(buf, { force = true })
end

-- both passes failing still surfaces the error rather than silently mangling
do
  local buf = vim.api.nvim_create_buf(false, true)
  vim.b[buf].chezmoi_target_ft = "toml"
  _G.conform_reject = function()
    return true
  end
  local got_err, done
  format.formatter.format(nil, { buf = buf }, { "[d]", "k = {{ .x }}" }, function(err)
    got_err, done = err, true
  end)
  vim.wait(5000, function()
    return done
  end)
  _G.conform_reject = nil
  if not got_err then
    failures = failures + 1
    print("FAIL both passes rejected still reports an error")
  else
    print("ok   both passes rejected still reports an error")
  end
end

-- 10. an action whose closing }} sits inside a quoted string: the scan must skip
-- the inner }} rather than cutting the span short. chezmoi's own merge config
-- emits exactly this shape, quoting a template that renders another template.
run_case("nested quoted braces", "toml", {
  "[merge]",
  'args = ["-d", "{{ "{{ .Destination }}" }}", "{{ "{{ .Source }}" }}"]',
}, {
  "[merge]",
  'args = ["-d", "{{ "{{ .Destination }}" }}", "{{ "{{ .Source }}" }}"]',
})

-- 11. a half-typed action (no closing }}) on a line that has another complete
-- one: masking must consume to end of line instead of erroring. This is the
-- state of every line mid-keystroke, so it has to degrade quietly.
run_case("unterminated trailing action", "toml", {
  "[d]",
  "k = {{ .a }} {{ .b",
}, {
  "[d]",
  "k = {{ .a }} {{ .b",
})

-- 12. a template with no resolvable target language is passed through untouched
-- rather than formatted as itself
run_case("gotmpl target passes through", "gotmpl", {
  "{{- if .x }}",
  "whatever   spacing",
  "{{- end }}",
}, {
  "{{- if .x }}",
  "whatever   spacing",
  "{{- end }}",
})

-- 13. a formatter that prefers single quotes (StyLua, prettier singleQuote)
-- requotes the masked value; the action must come back, not 'CHEZMOI_TMPL_…'
_G.conform_transform = function(masked)
  return vim.tbl_map(function(l)
    return (l:gsub('"', "'"))
  end, masked)
end
run_case("requoted token restored", "lua", {
  "local host = {{ .hostname | quote }}",
}, {
  "local host = {{ .hostname | quote }}",
})

-- 14. a formatter that drops the mask's quotes entirely: the fine pass cannot
-- tell its token from content, so it falls back to the coarse pass
_G.conform_transform = function(masked)
  return vim.tbl_map(function(l)
    return (l:gsub('"', ""))
  end, masked)
end
run_case("unquoted token falls back to coarse", "lua", {
  "local host = {{ .hostname | quote }}",
}, {
  "local host = {{ .hostname | quote }}",
})

-- 15. interior lines of a multi-line action are part of the action (here a raw
-- string), so the formatter's indent must not reach them
_G.conform_transform = function(masked)
  return vim.tbl_map(function(l)
    return "  " .. l
  end, masked)
end
run_case("multi-line span interior verbatim", "sh", {
  "{{- $x := `a",
  "b` }}",
  "echo hi",
}, {
  "  {{- $x := `a",
  "b` }}",
  "  echo hi",
})
_G.conform_transform = nil

-- 16. a token followed by digits: 1_1 must not swallow them as 1_12
run_case("token followed by digits", "toml", {
  "[d]",
  'k = "v{{ .n }}2"',
}, {
  "[d]",
  'k = "v{{ .n }}2"',
})

-- 17. a formatter that deletes placeholder lines in both passes: an error, never
-- output with the template actions missing
do
  local buf = vim.api.nvim_create_buf(false, true)
  vim.b[buf].chezmoi_target_ft = "sh"
  _G.conform_transform = function(masked)
    return vim.tbl_filter(function(l)
      return not l:find("CHEZMOI_TMPL_", 1, true)
    end, masked)
  end
  local got_err, got_out, done
  format.formatter.format(nil, { buf = buf }, { "{{- if .x }}", "echo hi", "{{- end }}" }, function(err, out)
    got_err, got_out, done = err, out, true
  end)
  vim.wait(5000, function()
    return done
  end)
  _G.conform_transform = nil
  if got_err and not got_out then
    print("ok   dropped placeholders report an error")
  else
    failures = failures + 1
    print("FAIL dropped placeholders report an error: " .. vim.inspect(got_out))
  end
end

-- Pure-function cases -------------------------------------------------------

local function eq(name, got, want)
  if not vim.deep_equal(got, want) then
    failures = failures + 1
    print(("FAIL %s\n  want: %s\n  got:  %s"):format(name, vim.inspect(want), vim.inspect(got)))
  else
    print("ok   " .. name)
  end
end

-- bootstrap (still pre-activation here): most of a chezmoi source dir is plain
-- files, not templates, so activation cannot key off *.tmpl alone — a `*`
-- BufReadPre carries source-dir membership.
do
  local pats = {}
  for _, a in ipairs(vim.api.nvim_get_autocmds({ event = "BufReadPre", group = "chezmoi-template.bootstrap" })) do
    pats[a.pattern] = true
  end
  eq("bootstrap watches every buffer for managed files", pats["*"], true)
  eq("bootstrap still watches templates by name", pats["*.tmpl"], true)

  -- and the trigger itself: every buffer is seen, only managed ones activate
  local cb
  for _, a in ipairs(vim.api.nvim_get_autocmds({ event = "BufReadPre", group = "chezmoi-template.bootstrap" })) do
    if a.pattern == "*" then
      cb = a.callback
    end
  end
  local ct0 = require("chezmoi-template")
  cb({ file = "/definitely/not/a/chezmoi/source/foo.lua", buf = 0 })
  eq("managed-file trigger ignores paths outside the source dir", ct0._activated, nil)
  cb({ file = vim.fs.normalize(vim.fn.getcwd()) .. "/tests/dot_zshrc.tmpl", buf = 0 })
  eq("managed-file trigger activates on a managed file", ct0._activated, true)

  -- put the bootstrap triggers back: activating deleted their augroup, and the
  -- rest of the file expects the plugin to still be waiting for a template
  ct0._activated = nil
  ct0._registered = false
  ct0._register()
end

-- json targets are formatted as jsonc so the // comment placeholders parse; the
-- scratch buffer is renamed accordingly even when the target is plain .json
do
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, vim.fs.normalize(vim.fn.tempname()) .. "/settings.json.tmpl")
  vim.b[buf].chezmoi_target_ft = "json"
  _G.captured_name = nil
  local done
  format.formatter.format(nil, { buf = buf }, { "{", "{{- if .x }}", '  "a": 1', "{{- end }}", "}" }, function()
    done = true
  end)
  vim.wait(5000, function()
    return done
  end)
  eq("json scratch renamed to .jsonc", (_G.captured_name or ""):match("%.jsonc$") ~= nil, true)
end

-- a json target whose deployed name carries no .json suffix at all (.prettierrc,
-- .eslintrc) still has to reach the jsonc formatter, so the extension is appended
do
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, vim.fs.normalize(vim.fn.tempname()) .. "/dot_prettierrc.tmpl")
  vim.b[buf].chezmoi_target_ft = "json"
  _G.captured_name = nil
  local done
  format.formatter.format(nil, { buf = buf }, { "{", "{{- if .x }}", '  "a": 1', "{{- end }}", "}" }, function()
    done = true
  end)
  vim.wait(5000, function()
    return done
  end)
  eq("suffixless json target gains .jsonc", (_G.captured_name or ""):match("prettierrc%.jsonc$") ~= nil, true)
end

-- the json scratch keeps json in its compound filetype, so conform still finds
-- a formatter configured for json alone
eq("json scratch filetype is json.jsonc", _G.captured_ft, "json.jsonc")

-- encryption suffixes are stripped before .tmpl, so the scratch carries the
-- deployed extension filename-driven formatters key on
do
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, vim.fs.normalize(vim.fn.tempname()) .. "/config.yaml.tmpl.age")
  vim.b[buf].chezmoi_target_ft = "yaml"
  _G.captured_name = nil
  local done
  format.formatter.format(nil, { buf = buf }, { "a: 1" }, function()
    done = true
  end)
  vim.wait(5000, function()
    return done
  end)
  eq("scratch strips .age before .tmpl", vim.fs.normalize(_G.captured_name or ""):match("/config%.yaml$") ~= nil, true)
end

-- a second format while the first scratch still holds the name fails cleanly
-- instead of raising E95 and leaking the scratch buffer
do
  local dir = vim.fs.normalize(vim.fn.tempname())
  local holder = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(holder, dir .. "/dot_busy")
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, dir .. "/dot_busy.tmpl")
  vim.b[buf].chezmoi_target_ft = "sh"
  local nbufs = #vim.api.nvim_list_bufs()
  local got_err, done
  format.formatter.format(nil, { buf = buf }, { "echo hi" }, function(err)
    got_err, done = err, true
  end)
  vim.wait(5000, function()
    return done
  end)
  eq("scratch name collision reports an error", got_err ~= nil, true)
  eq("scratch name collision leaks no buffer", #vim.api.nvim_list_bufs(), nbufs)
  vim.api.nvim_buf_delete(holder, { force = true })
  vim.api.nvim_buf_delete(buf, { force = true })
end

local diagnostics = require("chezmoi-template.diagnostics")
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

local blink = require("chezmoi-template.blink")

-- context-aware completions. No gotmpl parser in this env, so ts_where() returns
-- nil and the in_action() line regex drives in/out; after_dot() drives
-- field-vs-command. Probe positional narrowing with the static `includeTemplate`
-- function (data_items is empty here — fake `chezmoi data` isn't wired up yet).
do
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(buf)
  vim.bo[buf].filetype = "gotmpl"
  local src = blink.new()

  local function scan(line, col)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line })
    vim.api.nvim_win_set_cursor(0, { 1, col })
    local items
    src:get_completions(nil, function(res)
      items = res.items
    end)
    local has_if_snippet, has_fn, has_snippet = false, false, false
    for _, it in ipairs(items) do
      if it.insertTextFormat == 2 then
        has_snippet = true
      end
      if it.label == "if" and it.insertTextFormat == 2 and it.insertText:find("{{- end }}", 1, true) then
        has_if_snippet = true
      end
      if it.label == "includeTemplate" then
        has_fn = true
      end
    end
    return { snippet = has_if_snippet, fn = has_fn, any_snippet = has_snippet }
  end

  -- outside any action: block snippets, no functions
  eq("blink outside {{ }} offers block snippets", scan("", 0).snippet, true)

  -- command position (no leading dot): functions offered, no snippets
  local cmd = scan("{{ inclu }}", 8)
  eq("blink command position offers functions, no snippets", { cmd.fn, cmd.any_snippet }, { true, false })

  -- field position (after a dot): data keys only — functions absent, no snippets
  local field = scan("{{ .che }}", 7)
  eq("blink field position offers no functions/snippets", { field.fn, field.any_snippet }, { false, false })

  -- treesitter-only cases (skipped in CI where the gotmpl parser is absent):
  -- multiline actions the line regex can't see, and string-literal suppression.
  local ok_parser, parser = pcall(vim.treesitter.get_parser, buf, "gotmpl")
  if ok_parser and parser then
    -- action spans two lines; cursor is on line 2 after `.che`. The single-line
    -- regex would read this as outside an action (block snippets); treesitter
    -- correctly sees field position.
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "{{", ".che", "}}" })
    vim.api.nvim_win_set_cursor(0, { 2, 4 })
    local ml
    src:get_completions(nil, function(res)
      ml = res.items
    end)
    local ml_fn, ml_snip = false, false
    for _, it in ipairs(ml) do
      if it.label == "includeTemplate" then
        ml_fn = true
      end
      if it.insertTextFormat == 2 then
        ml_snip = true
      end
    end
    eq("blink multiline action is field position", { ml_fn, ml_snip }, { false, false })

    -- cursor inside a string literal: no completions dumped
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '{{ template "na" }}' })
    vim.api.nvim_win_set_cursor(0, { 1, 14 })
    local instr
    src:get_completions(nil, function(res)
      instr = res.items
    end)
    eq("blink suppresses completion inside string literals", #instr, 0)
  end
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

-- blink mutates the items it receives; the cache must not see that
do
  local src = blink.new()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "" })
  local first, second
  src:get_completions(nil, function(res)
    first = res.items
  end)
  first[1].score_offset = 99
  src:get_completions(nil, function(res)
    second = res.items
  end)
  eq("blink items are copies of the cache", second[1].score_offset, nil)
end

local resolve = require("chezmoi-template.resolve")
eq("resolve_path attributes", resolve.resolve_path("private_dot_zshrc.tmpl"), ".zshrc")
eq(
  "resolve_path nested + encrypted",
  resolve.resolve_path("/src/exact_dot_config/encrypted_private_secrets.json.age"),
  "/src/.config/secrets.json"
)
eq("resolve_path relative stays relative", resolve.resolve_path("dot_config/foo.toml.tmpl"), ".config/foo.toml")
-- A drive-letter root is preserved as a prefix, not attribute-stripped. This
-- runs on every OS: "C:/" survives vim.fs.normalize unchanged, and `^%a:/`
-- can't match a normal Unix path, so the branch needs no has("win32") gate.
eq("resolve_path drive-letter root", resolve.resolve_path("C:/src/private_dot_zshrc.tmpl"), "C:/src/.zshrc")
-- Backslash normalization and UNC-root preservation depend on vim.fs.normalize's
-- Windows behavior (converts `\`→`/`, keeps `//server/share`); off-Windows it
-- neither converts backslashes nor keeps `//`. Verified on the Windows CI leg.
if vim.fn.has("win32") == 1 then
  eq("resolve_path backslashes normalize", resolve.resolve_path("C:\\src\\dot_zshrc.tmpl"), "C:/src/.zshrc")
  eq(
    "resolve_path UNC root preserved",
    resolve.resolve_path("\\\\server\\share\\dot_config\\foo.toml.tmpl"),
    "//server/share/.config/foo.toml"
  )
end
-- scripts: run_[once_|onchange_][before_|after_]name — before_/after_ strip
-- only after a run_ prefix, never on regular files
eq(
  "resolve_path script once+after",
  resolve.resolve_path(".chezmoiscripts/run_once_after_installer.sh.tmpl"),
  ".chezmoiscripts/installer.sh"
)
eq("resolve_path script onchange+before", resolve.resolve_path("run_onchange_before_setup.sh"), "setup.sh")
eq("resolve_path script bare before", resolve.resolve_path("run_before_init.sh"), "init.sh")
eq("resolve_path before_ not an attr on plain files", resolve.resolve_path("before_notes.txt"), "before_notes.txt")
eq("resolve_path external_ dir", resolve.resolve_path("external_dot_oh-my-zsh/plugins.zsh"), ".oh-my-zsh/plugins.zsh")
eq("resolve_path .literal stops suffix parsing", resolve.resolve_path("dot_config.tmpl.literal"), ".config.tmpl")
eq("resolve_path symlink_", resolve.resolve_path("symlink_dot_foo"), ".foo")
eq("resolve_path create_", resolve.resolve_path("create_dot_bar"), ".bar")
eq("resolve_path modify_", resolve.resolve_path("modify_dot_baz.tmpl"), ".baz")
eq("resolve_path remove_", resolve.resolve_path("remove_dot_qux"), ".qux")
-- literal_ ends attribute parsing: dot_ stays literal (matches real chezmoi)
eq("resolve_path literal_ keeps rest verbatim", resolve.resolve_path("literal_dot_quux"), "dot_quux")
eq("resolve_path prefix before literal_ still strips", resolve.resolve_path("private_literal_dot_q"), "dot_q")
eq("invalidate clears without error", pcall(resolve.invalidate), true)

-- formatter resolves target ft from the buffer name when unseeded (BufNewFile)
do
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, "/tmp/chezmoi-src/dot_profile.tmpl") -- -> .profile -> sh
  local done
  format.formatter.format(nil, { buf = buf }, { "{{- if .x }}", "echo hi", "{{- end }}" }, function()
    done = true
  end)
  vim.wait(5000, function()
    return done
  end)
  local masked = false
  for _, l in ipairs(_G.captured_masked or {}) do
    if l:match("^#%s*CHEZMOI_TMPL_") then
      masked = true
    end
  end
  eq("format resolves ft from name when unseeded", masked, true)
end

-- ==== CLI-stubbed integration tests ===================================
-- Fake `chezmoi` at the vim.system boundary: canned replies per subcommand.
-- Everything below exercises real plugin behavior (autocmds, user commands,
-- buffers) without the chezmoi binary.

local SRC = vim.fs.normalize(vim.fn.getcwd()) .. "/tests" -- source_dir configured in minimal_init

-- buffer name normalized to forward slashes: nvim_buf_get_name may return
-- backslashes on Windows, but SRC and every resolve.lua path use "/"
local function bufname(buf)
  return vim.fs.normalize(vim.api.nvim_buf_get_name(buf or 0))
end

local fake = {} -- subcommand -> canned vim.system result
local spawns = {} -- subcommand -> call count
local sent = {} -- subcommand -> full cmd array of the last spawn (for flag asserts)
local stdin = {} -- subcommand -> stdin of the last spawn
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
  -- a canned reply can take its time, for the paths that react to a slow spawn
  if ret.delay_ms then
    (vim.uv or vim.loop).sleep(ret.delay_ms)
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

-- resolve: target-path spawn is trimmed and cached
fake["target-path"] = { code = 0, stdout = SRC .. "/.zshrc\n" }
eq("target_path trims stdout", resolve.target_path(SRC .. "/dot_zshrc.tmpl"), SRC .. "/.zshrc")
local tp_spawns = spawns["target-path"]
resolve.target_path(SRC .. "/dot_zshrc.tmpl")
eq("target_path cached (no respawn)", spawns["target-path"], tp_spawns)

-- resolve: chezmoi's own source state has no target. `chezmoi target-path`
-- answers for these anyway (exit 0, $HOME/<name>), and feeding that to
-- `chezmoi apply` fails with "not managed" — so never ask.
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
eq("target_path outside source dir still resolves", resolve.target_path(SRC .. "/dot_zshrc.tmpl"), SRC .. "/.zshrc")

-- resolve: target_path never blocks on `chezmoi managed`; deployed_target
-- verifies membership in `chezmoi managed` asynchronously so undeployed source
-- files (source-root README.md, LICENSE) resolve to nil without blocking the
-- editor. A miss on a warm cache refetches once so newly added files resolve.
do
  local function await_deployed(path)
    local done, got = false, "unset"
    resolve.deployed_target(path, function(t)
      got = t
      done = true
    end)
    vim.wait(1000, function()
      return done
    end)
    return got
  end

  fake["managed"] = { code = 0, stdout = SRC .. "/dot_zshrc2.tmpl\n" }
  resolve.invalidate()
  local m0 = spawns["managed"] or 0
  local t0 = spawns["target-path"]
  -- target_path itself does not touch `chezmoi managed`
  fake["target-path"] = { code = 0, stdout = SRC .. "/.zshrc2\n" }
  eq("target_path resolves without spawning managed", resolve.target_path(SRC .. "/dot_zshrc2.tmpl"), SRC .. "/.zshrc2")
  eq("target_path spawns no managed", spawns["managed"] or 0, m0)

  -- cold cache: one async managed spawn classifies an undeployed file
  t0 = spawns["target-path"]
  eq("deployed_target nil for undeployed source file", await_deployed(SRC .. "/README.md"), nil)
  eq("cold undeployed miss spawns managed once", spawns["managed"], m0 + 1)
  eq("managed passes --refresh-externals=never", vim.tbl_contains(sent["managed"], "--refresh-externals=never"), true)
  eq("undeployed file never asks target-path", spawns["target-path"], t0)
  eq("undeployed verdict cached (no respawn)", await_deployed(SRC .. "/README.md"), nil)
  eq("undeployed cache hits without respawn", spawns["managed"], m0 + 1)

  -- listed file resolves from the warm cache without respawning managed
  eq("listed source file resolves", await_deployed(SRC .. "/dot_zshrc2.tmpl"), SRC .. "/.zshrc2")
  eq("warm hit spawns no managed", spawns["managed"], m0 + 1)

  -- warm-cache miss refetches once so a freshly added file resolves
  local m1 = spawns["managed"]
  fake["managed"] = { code = 0, stdout = SRC .. "/dot_zshrc2.tmpl\n" .. SRC .. "/dot_added.tmpl\n" }
  fake["target-path"] = { code = 0, stdout = SRC .. "/.added\n" }
  eq("warm miss refetches and resolves newly added file", await_deployed(SRC .. "/dot_added.tmpl"), SRC .. "/.added")
  eq("warm miss refetched once", spawns["managed"], m1 + 1)

  -- concurrent callers coalesce onto one in-flight managed spawn
  resolve.invalidate()
  local m2 = spawns["managed"]
  local r1, r2, d1, d2 = nil, nil, false, false
  resolve.deployed_target(SRC .. "/dot_zshrc2.tmpl", function(t)
    r1, d1 = t, true
  end)
  resolve.deployed_target(SRC .. "/dot_added.tmpl", function(t)
    r2, d2 = t, true
  end)
  vim.wait(1000, function()
    return d1 and d2
  end)
  eq("concurrent deployed_target coalesces to one spawn", spawns["managed"], m2 + 1)
  eq("coalesced first caller resolves", r1, SRC .. "/.zshrc2")
  eq("coalesced second caller resolves", r2, SRC .. "/.added")

  -- invalidate() while a fetch is in flight re-dispatches pending waiters on
  -- the current generation so the original caller sees the fresh listing
  resolve.invalidate()
  fake["managed"] = { code = 0, stdout = "" }
  local stale_got, stale_done = "unset", false
  resolve.deployed_target(SRC .. "/dot_zshrc2.tmpl", function(t)
    stale_got, stale_done = t, true
  end)
  resolve.invalidate()
  fake["managed"] = { code = 0, stdout = SRC .. "/dot_zshrc2.tmpl\n" }
  vim.wait(1000, function()
    return stale_done
  end)
  eq("in-flight invalidation resolves original waiter on current gen", stale_got, SRC .. "/.zshrc2")

  -- a caller joining an in-flight listing that misses gets one refetch instead
  -- of caching an undeployed verdict from a listing started before its request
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
  vim.wait(1000, function()
    return jd1 and jd2
  end)
  eq("initiator resolves from initial listing", j1, SRC .. "/.zshrc2")
  eq("joiner missing initial listing refetches and resolves", j2, SRC .. "/.added")

  -- concurrent misses coalesce onto one retry instead of N serial spawns
  resolve.invalidate()
  fake["managed"] = { code = 0, stdout = SRC .. "/dot_zshrc2.tmpl\n" }
  local m_batch = spawns["managed"]
  local bdone = 0
  for i = 1, 5 do
    resolve.deployed_target(SRC .. "/ignored_" .. i .. ".txt", function()
      bdone = bdone + 1
    end)
  end
  vim.wait(1000, function()
    return bdone == 5
  end)
  eq("5 concurrent cold misses spawn at most 2 listings", spawns["managed"] - m_batch <= 2, true)

  -- strict mode returns nil when managed listing fails
  resolve.invalidate()
  fake["managed"] = { code = 1, stdout = "", stderr = "duplicate entry" }
  local s_got, s_done = "unset", false
  resolve.deployed_target(SRC .. "/dot_zshrc2.tmpl", function(t)
    s_got, s_done = t, true
  end, { strict = true })
  vim.wait(1000, function()
    return s_done
  end)
  eq("strict deployed_target yields nil on managed failure", s_got, nil)
  fake["managed"] = { code = 0, stdout = SRC .. "/dot_zshrc2.tmpl\n" .. SRC .. "/dot_added.tmpl\n" }

  -- a throwing waiter does not drop later waiters sharing the same listing
  resolve.invalidate()
  local w_got, w_done = nil, false
  clear_notes()
  resolve.deployed_target(SRC .. "/dot_zshrc2.tmpl", function()
    error("waiter boom")
  end)
  resolve.deployed_target(SRC .. "/dot_added.tmpl", function(t)
    w_got, w_done = t, true
  end)
  vim.wait(1000, function()
    return w_done and has_note("waiter boom")
  end)
  eq("waiter error does not drop sibling waiter", w_got, SRC .. "/.added")
  eq("waiter error is reported", has_note("waiter boom"), true)

  -- a relative path captured at request time survives a mid-flight :cd
  resolve.invalidate()
  local saved_cwd = vim.fn.getcwd()
  vim.cmd("cd " .. vim.fn.fnameescape(SRC))
  local cd_got, cd_done = nil, false
  fake["managed"] = { code = 0, stdout = SRC .. "/dot_cdcheck.tmpl\n" }
  fake["target-path"] = { code = 0, stdout = SRC .. "/.cdcheck\n" }
  resolve.deployed_target("dot_cdcheck.tmpl", function(t)
    cd_got, cd_done = t, true
  end)
  vim.cmd("cd " .. vim.fn.fnameescape(saved_cwd))
  vim.wait(1000, function()
    return cd_done
  end)
  eq("relative deployed_target survives mid-flight cd", cd_got, SRC .. "/.cdcheck")
  eq("target-path received captured absolute path", sent["target-path"][3], SRC .. "/dot_cdcheck.tmpl")

  -- source state short-circuits without spawning; managed failure falls back
  local m3 = spawns["managed"]
  eq("deployed_target nil for source state", await_deployed(SRC .. "/.chezmoi.toml.tmpl"), nil)
  eq("source state skips managed", spawns["managed"], m3)
  resolve.invalidate()
  fake["managed"] = { code = 1, stdout = "", stderr = "unsupported" }
  eq("managed failure falls back to target_path", await_deployed(SRC .. "/dot_zshrc2.tmpl"), SRC .. "/.zshrc2")

  -- sync source_set() still populates and returns the source-absolute set
  resolve.invalidate()
  fake["managed"] = { code = 0, stdout = SRC .. "/dot_zshrc2.tmpl\n" }
  eq("source_set returns normalized source paths", resolve.source_set()[SRC .. "/dot_zshrc2.tmpl"], true)

  fake["target-path"] = { code = 0, stdout = SRC .. "/.zshrc\n" }
end

-- resolve: both source-state entry points degrade quietly when chezmoi is
-- unavailable — no source dir means nothing can be classified, and there is no
-- one to ask for warnings
do
  local real_source_dir = resolve.source_dir
  resolve.source_dir = function()
    return nil
  end
  eq("is_source_state false without a source dir", resolve.is_source_state(SRC .. "/.chezmoi.toml.tmpl"), false)
  resolve.source_dir = real_source_dir

  local real_has = resolve.has_chezmoi
  resolve.has_chezmoi = function()
    return false
  end
  local called, got = false, "unset"
  resolve.warnings(function(w)
    called, got = true, w
  end)
  resolve.has_chezmoi = real_has
  eq("warnings invokes its callback without chezmoi", called, true)
  eq("warnings yields nil without chezmoi", got, nil)
end

-- resolve: data caching + invalidation + broken json
fake["data"] = { code = 0, stdout = '{"chezmoi":{"os":"darwin"},"email":"e@x"}' }
resolve.invalidate()
eq("data decodes chezmoi data json", resolve.data().chezmoi.os, "darwin")
fake["data"] = { code = 0, stdout = "not json" }
eq("data cached across calls", resolve.data().email, "e@x")
resolve.invalidate()
eq("data invalid json -> nil", resolve.data(), nil)

-- resolve: managed set + source-dir membership
fake["managed"] = { code = 0, stdout = "/home/u/.zshrc\n/home/u/.config/foo.toml\n" }
resolve.invalidate()
eq("managed_set O(1) lookup", resolve.managed_set()["/home/u/.zshrc"], true)
eq("is_managed inside source dir", resolve.is_managed(SRC .. "/dot_zshrc.tmpl"), true)
eq("is_managed outside source dir", resolve.is_managed("/etc/passwd"), false)

-- resolve: seed + target_ft (filetype.match path and scratch fallback path)
do
  local b = vim.api.nvim_create_buf(false, true)
  resolve.seed(b, "sh")
  eq("seed records target ft", vim.b[b].chezmoi_target_ft, "sh")
  resolve.seed(b, "lua") -- bundled parser: lang gets recorded too
  eq("seed records lang when parser exists", vim.b[b].chezmoi_target_lang, "lua")
  eq("target_ft via filetype.match", resolve.target_ft("/x/.zshrc"), "zsh")
  eq("target_ft unknown -> nil", resolve.target_ft("/x/no-ft-here-xyz"), nil)
end

-- icons: wrapped mini.icons resolves chezmoi source names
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
eq("wrapped mi.get resolves source names", require("mini.icons").get("file", "private_dot_zshrc.tmpl"), ".zshrc")
eq("wrapped mi.get passes plain names through", require("mini.icons").get("file", "plain.txt"), "plain.txt")
eq("icons.get resolves chezmoi paths", icons.get("dot_gitconfig.tmpl"), ".gitconfig")
eq("icons.get non-chezmoi -> nil", icons.get("/x/plain.txt"), nil)

-- inject.seed_buffer: fallback via attribute stripping, .chezmoiignore special-case
do
  local inject = require("chezmoi-template.inject")
  local prev_target = fake["target-path"]
  fake["target-path"] = { code = 1, stdout = "" } -- unavailable -> name fallback
  resolve.invalidate()
  local m0 = spawns["managed"] or 0
  local b = vim.api.nvim_create_buf(false, true)
  inject.seed_buffer(b, SRC .. "/dot_profile.tmpl")
  eq("seed_buffer fallback ft from stripped name", vim.b[b].chezmoi_target_ft, "sh")
  eq("seed_buffer never spawns managed", spawns["managed"] or 0, m0)
  local b2 = vim.api.nvim_create_buf(false, true)
  inject.seed_buffer(b2, SRC .. "/.chezmoiignore.tmpl")
  eq("seed_buffer .chezmoiignore -> gitignore", vim.b[b2].chezmoi_target_ft, "gitignore")
  local b3 = vim.api.nvim_create_buf(false, true)
  inject.seed_buffer(b3, "/outside/dot_x.tmpl")
  eq("seed_buffer ignores unmanaged files", vim.b[b3].chezmoi_target_ft, nil)
  fake["target-path"] = prev_target
end

-- activate the full plugin (commands, autocmds, encryption, diagnostics)
local ct = require("chezmoi-template")
ct.config.encryption.enabled = true
ct.config.encryption.exclude = { "skipme" }
ct.config.notify_on_open = true
ct.config.redirect = true
ct._activate()
eq("activate is idempotent", ct._activate(), nil)
-- _activate may already have run (FileType gotmpl above) with default config;
-- re-run the config-gated setups so the flags above take effect. Both are
-- idempotent (their augroups clear on setup).
require("chezmoi-template.commands").setup()
require("chezmoi-template.encryption").setup()

-- FocusGained drops stale caches
vim.api.nvim_exec_autocmds("FocusGained", {})

-- :Chezmoi target notifies the deploy target
fake["managed"] = { code = 0, stdout = SRC .. "/dot_zshrc.tmpl\n" }
resolve.invalidate()
local tb = vim.api.nvim_create_buf(true, false)
vim.api.nvim_buf_set_name(tb, SRC .. "/dot_zshrc.tmpl")
vim.api.nvim_set_current_buf(tb)
clear_notes()
vim.cmd("Chezmoi target")
vim.wait(1000, function()
  return has_note(".zshrc")
end)
eq("Chezmoi target notifies target path", has_note(".zshrc"), true)

-- :Chezmoi apply applies the buffer target and notifies
fake["apply"] = { code = 0, stdout = "" }
clear_notes()
vim.cmd("Chezmoi apply")
vim.wait(1000, function()
  return has_note("applied")
end)
eq("Chezmoi apply notifies applied target", has_note("applied"), true)

-- :Chezmoi target / apply on an unmanaged or undeployed buffer warn without applying
do
  local ub = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(ub, "/outside/not-chezmoi.txt")
  vim.api.nvim_set_current_buf(ub)
  clear_notes()
  vim.cmd("Chezmoi target")
  eq("Chezmoi target warns on unmanaged buffer", has_note("no chezmoi target"), true)
  clear_notes()
  vim.cmd("Chezmoi apply")
  eq("Chezmoi apply warns on unmanaged buffer", has_note("no chezmoi target"), true)
  vim.api.nvim_set_current_buf(tb)
  vim.api.nvim_buf_delete(ub, { force = true })
end

-- apply-on-save + diagnostics on BufWritePost (template error -> diagnostic)
vim.bo[tb].filetype = "gotmpl"
fake["execute-template"] = { code = 1, stderr = "chezmoi: template: default:2:5: boom" }
clear_notes()
vim.api.nvim_exec_autocmds("BufWritePost", { buffer = tb })
vim.wait(1000, function()
  return #vim.diagnostic.get(tb) > 0 and has_note("applied")
end)
eq("apply-on-save fires for managed buffers", has_note("applied"), true)
eq("write surfaces template error as diagnostic", vim.diagnostic.get(tb)[1].lnum, 1)
fake["execute-template"] = { code = 0, stdout = "" }
vim.api.nvim_exec_autocmds("BufWritePost", { buffer = tb })
vim.wait(1000, function()
  return #vim.diagnostic.get(tb) == 0
end)
eq("clean render clears diagnostics", #vim.diagnostic.get(tb), 0)

-- cold-cache :wq drains pending apply-on-save on VimLeavePre so `chezmoi apply`
-- still spawns before Neovim exits
do
  resolve.invalidate()
  local a0 = spawns["apply"]
  vim.api.nvim_exec_autocmds("BufWritePost", { buffer = tb })
  vim.api.nvim_exec_autocmds("VimLeavePre", {})
  eq("VimLeavePre drains cold-cache apply-on-save", spawns["apply"], a0 + 1)
end

-- saving chezmoi's own source state reports chezmoi's warnings, never applies
local sb = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_name(sb, SRC .. "/.chezmoi.toml.tmpl")
fake["status"] = {
  code = 0,
  stdout = "",
  stderr = "chezmoi: warning: config file template has changed, run chezmoi init to regenerate config file\n",
}
clear_notes()
local apply_spawns = spawns["apply"]
vim.api.nvim_exec_autocmds("BufWritePost", { buffer = sb })
vim.wait(1000, function()
  return has_note("run chezmoi init")
end)
eq("source-state save surfaces chezmoi's warning", has_note("config file template has changed"), true)
eq("source-state save strips the chezmoi: warning: prefix", has_note("chezmoi: warning:"), false)
eq("source-state save does not apply", spawns["apply"], apply_spawns)

-- the same standing warning is not repeated on the next save
clear_notes()
vim.api.nvim_exec_autocmds("BufWritePost", { buffer = sb })
vim.wait(300)
eq("standing warning reported once, not per save", #notes, 0)

-- a clean status says nothing, and re-arms so the warning is reported again if
-- the condition comes back
fake["status"] = { code = 0, stdout = "MM .zshrc\n", stderr = "" }
clear_notes()
vim.api.nvim_exec_autocmds("BufWritePost", { buffer = sb })
vim.wait(300)
eq("source-state save quiet when chezmoi has no warning", #notes, 0)

fake["status"] = {
  code = 0,
  stdout = "",
  stderr = "chezmoi: warning: config file template has changed, run chezmoi init to regenerate config file\n",
}
clear_notes()
vim.api.nvim_exec_autocmds("BufWritePost", { buffer = sb })
vim.wait(1000, function()
  return has_note("run chezmoi init")
end)
eq("warning reported again after it clears and returns", has_note("run chezmoi init"), true)

-- saving an undeployed repo file (source-root README) neither applies nor errors
do
  fake["managed"] = { code = 0, stdout = SRC .. "/dot_zshrc.tmpl\n" }
  resolve.invalidate()
  local ub = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(ub, SRC .. "/README.md")
  clear_notes()
  local a0 = spawns["apply"]
  vim.api.nvim_exec_autocmds("BufWritePost", { buffer = ub })
  vim.wait(300)
  eq("undeployed repo file save does not apply", spawns["apply"], a0)
  eq("undeployed repo file save is silent", #notes, 0)
end

-- notify_on_open fires once per buffer
clear_notes()
vim.api.nvim_exec_autocmds("BufReadPost", { buffer = tb })
eq("notify_on_open announces managed file", has_note("applies on save"), true)
clear_notes()
vim.api.nvim_exec_autocmds("BufReadPost", { buffer = tb })
eq("notify_on_open fires only once", has_note("applies on save"), false)

local function preview_dest()
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b):match("^chezmoi%-preview://") then
      return b
    end
  end
end

-- :Chezmoi preview renders into a split, re-renders live as you type, keeps the
-- last valid render on error, toggles closed
do
  resolve.seed(tb, "zsh")
  fake["execute-template"] = { code = 0, stdout = "rendered ok\n" }
  vim.api.nvim_set_current_buf(tb)
  vim.cmd("Chezmoi preview")
  local dest
  vim.wait(1000, function()
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_get_name(b):match("^chezmoi%-preview://") then
        dest = b
        return vim.api.nvim_buf_get_lines(b, 0, -1, false)[1] == "rendered ok"
      end
    end
    return false
  end)
  eq("preview renders template output", vim.api.nvim_buf_get_lines(dest, 0, -1, false), { "rendered ok" })
  eq("preview buffer typed as target ft", vim.bo[dest].filetype, "zsh")
  eq("preview default split is vertical", vim.fn.winlayout()[1], "row")

  -- editing the source (bumps changedtick) drives a debounced live re-render
  fake["execute-template"] = { code = 0, stdout = "re-rendered\n" }
  vim.api.nvim_buf_set_lines(tb, 0, -1, false, { "{{ .edit }}" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = tb })
  vim.wait(1000, function()
    return vim.api.nvim_buf_get_lines(dest, 0, -1, false)[1] == "re-rendered"
  end)
  eq("preview re-renders live on text change", vim.api.nvim_buf_get_lines(dest, 0, -1, false), { "re-rendered" })

  -- identical render output: the render runs (src changed) but the preview buffer
  -- is left untouched — no rewrite, hence no redraw/treesitter reparse. dest is a
  -- nofile buffer, so only nvim_buf_set_lines would bump its changedtick.
  local dtick = vim.api.nvim_buf_get_changedtick(dest)
  vim.api.nvim_buf_set_lines(tb, 0, -1, false, { "{{ .edit }} -- same output" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = tb })
  vim.wait(500, function()
    return false
  end)
  eq("preview skips rewrite when output unchanged", vim.api.nvim_buf_get_changedtick(dest), dtick)

  -- invalid template: keep the last valid render, don't clobber it with the error
  fake["execute-template"] = { code = 1, stderr = "chezmoi: template: bad" }
  vim.api.nvim_buf_set_lines(tb, 0, -1, false, { "{{ if }}" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = tb })
  vim.wait(500, function()
    return false
  end)
  eq("preview keeps last valid render on error", vim.api.nvim_buf_get_lines(dest, 0, -1, false), { "re-rendered" })

  -- a source can be a bare passthrough to .chezmoitemplates/, whose content
  -- execute-template reads from disk — so those files drive the preview too,
  -- on write (nothing is on disk to render until then)
  fake["execute-template"] = { code = 0, stdout = "from template\n" }
  vim.api.nvim_exec_autocmds("BufWritePost", { pattern = SRC .. "/.chezmoitemplates/part.tmpl" })
  vim.wait(1000, function()
    return vim.api.nvim_buf_get_lines(dest, 0, -1, false)[1] == "from template"
  end)
  eq("template write re-renders the preview", vim.api.nvim_buf_get_lines(dest, 0, -1, false), { "from template" })

  local otick = vim.api.nvim_buf_get_changedtick(dest)
  fake["execute-template"] = { code = 0, stdout = "unrelated\n" }
  vim.api.nvim_exec_autocmds("BufWritePost", { pattern = SRC .. "/dot_elsewhere.tmpl" })
  vim.wait(300, function()
    return false
  end)
  eq("write outside .chezmoitemplates leaves the preview alone", vim.api.nvim_buf_get_changedtick(dest), otick)

  vim.api.nvim_set_current_buf(tb)
  vim.cmd("Chezmoi preview")
  eq("preview toggles closed", vim.api.nvim_buf_is_valid(dest), false)

  -- with the preview gone the template watcher drops itself instead of
  -- rendering into a dead buffer
  fake["execute-template"] = { code = 0, stdout = "orphaned\n" }
  vim.api.nvim_exec_autocmds("BufWritePost", { pattern = SRC .. "/.chezmoitemplates/part.tmpl" })
  eq("template watcher survives a closed preview", vim.api.nvim_buf_is_valid(dest), false)

  -- reopened on the same source: the closed preview's leftover callbacks must
  -- not tear down the new one, so edits still reach it live
  vim.api.nvim_set_current_buf(tb)
  vim.cmd("Chezmoi preview")
  local reopened = preview_dest()
  fake["execute-template"] = { code = 0, stdout = "still live\n" }
  vim.api.nvim_buf_set_lines(tb, 0, -1, false, { "{{ .again }}" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = tb })
  vim.wait(1000, function()
    return vim.api.nvim_buf_get_lines(reopened, 0, -1, false)[1] == "still live"
  end)
  eq("reopened preview keeps live updates", vim.api.nvim_buf_get_lines(reopened, 0, -1, false), { "still live" })
  vim.cmd("Chezmoi preview")

  -- preview.split = "horizontal" opens a horizontal split instead
  ct.config.preview.split = "horizontal"
  fake["execute-template"] = { code = 0, stdout = "rendered ok\n" }
  vim.cmd("Chezmoi preview")
  eq("preview split honors horizontal", vim.fn.winlayout()[1], "col")
  vim.cmd("Chezmoi preview") -- toggle closed again
  ct.config.preview.split = "vertical"

  clear_notes()
  local plain = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(plain)
  vim.cmd("Chezmoi preview")
  eq("preview refuses non-template buffers", has_note("not a chezmoi template buffer"), true)
end

-- one render in flight per preview: a trigger landing mid-render is queued, not
-- spawned alongside (two racing spawns can finish out of order and leave the
-- older output up). Renders are held here until released by hand.
do
  local commands = require("chezmoi-template.commands")
  local real_exec = resolve.execute_template
  local held = {}
  resolve.execute_template = function(_, cb)
    held[#held + 1] = cb
  end
  vim.api.nvim_set_current_buf(tb)
  vim.cmd("Chezmoi preview")
  local dest = preview_dest()
  local part = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(part, SRC .. "/.chezmoitemplates/serial.tmpl")
  vim.api.nvim_exec_autocmds("BufWritePost", { buffer = part })
  eq("render queued while one is in flight", #held, 1)
  held[1]({ code = 0, stdout = "older\n" })
  vim.wait(1000, function()
    return #held == 2
  end)
  eq("queued render runs once the first lands", #held, 2)
  held[2]({ code = 0, stdout = "newer\n" })
  vim.wait(1000, function()
    return vim.api.nvim_buf_get_lines(dest, 0, -1, false)[1] == "newer"
  end)
  eq("preview settles on the newest render", vim.api.nvim_buf_get_lines(dest, 0, -1, false), { "newer" })
  resolve.execute_template = real_exec
  vim.cmd("Chezmoi preview")

  -- deleting the source tears its preview down: the timer and the template
  -- watcher would otherwise render a buffer that no longer exists
  local wsrc = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(wsrc, SRC .. "/dot_wiped.tmpl")
  vim.api.nvim_set_current_buf(wsrc)
  vim.bo[wsrc].filetype = "gotmpl"
  fake["execute-template"] = { code = 0, stdout = "x\n" }
  vim.cmd("Chezmoi preview")
  eq("preview open before the source is wiped", commands.preview_is_open(wsrc), true)
  vim.api.nvim_buf_delete(wsrc, { force = true })
  eq("wiping the source tears its preview down", commands.preview_is_open(wsrc), false)
  local ok = pcall(vim.api.nvim_exec_autocmds, "BufWritePost", { buffer = part })
  eq("template write after the source is gone does not error", ok, true)
  local orphan = preview_dest()
  if orphan then
    vim.api.nvim_buf_delete(orphan, { force = true })
  end
  vim.api.nvim_buf_delete(part, { force = true })
end

-- diagnostics: a superseded check cannot bring back an error the newer one
-- cleared, and every gotmpl buffer is checked on write, not only *.tmpl names
do
  local real_exec = resolve.execute_template
  local held = {}
  resolve.execute_template = function(_, cb)
    held[#held + 1] = cb
  end
  local db = vim.api.nvim_create_buf(false, true)
  diagnostics.check(db)
  diagnostics.check(db)
  held[2]({ code = 0, stdout = "" })
  held[1]({ code = 1, stderr = "chezmoi: template: default:1: stale" })
  vim.wait(300)
  eq("superseded check cannot restore its error", #vim.diagnostic.get(db), 0)
  resolve.execute_template = real_exec

  local eb = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(eb, SRC .. "/encrypted_diag.tmpl.age")
  vim.bo[eb].filetype = "gotmpl"
  fake["execute-template"] = { code = 1, stderr = "chezmoi: template: default:1: boom" }
  vim.api.nvim_exec_autocmds("BufWritePost", { buffer = eb })
  vim.wait(1000, function()
    return #vim.diagnostic.get(eb) > 0
  end)
  eq("diagnostics check gotmpl buffers not named *.tmpl", #vim.diagnostic.get(eb), 1)
  fake["execute-template"] = { code = 0, stdout = "rendered ok\n" }
end

-- the config file template is rendered with --init, which is what defines the
-- init functions (writeToStdout, promptString, ...); no other template gets it
do
  local function scratch(name)
    local b = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(b, name)
    vim.bo[b].filetype = "gotmpl"
    return b
  end
  local function used_init()
    return sent["execute-template"] and vim.tbl_contains(sent["execute-template"], "--init")
  end
  local function on_write(name)
    local b = scratch(name)
    sent["execute-template"] = nil
    vim.api.nvim_exec_autocmds("BufWritePost", { buffer = b })
    vim.api.nvim_buf_delete(b, { force = true })
    return used_init()
  end
  local function on_preview(name)
    local b = scratch(name)
    vim.api.nvim_set_current_buf(b)
    sent["execute-template"] = nil
    vim.cmd("Chezmoi preview")
    local flag = used_init()
    vim.cmd("Chezmoi preview")
    vim.api.nvim_buf_delete(b, { force = true })
    return flag
  end

  eq("config template diagnostics use --init", on_write(SRC .. "/.chezmoi.yaml.tmpl"), true)
  eq("ordinary template diagnostics skip --init", on_write(SRC .. "/dot_init.tmpl"), false)
  eq("other special files skip --init", on_write(SRC .. "/.chezmoiexternal.toml.tmpl"), false)
  eq("unsupported config format skips --init", on_write(SRC .. "/.chezmoi.ini.tmpl"), false)
  eq("partials skip --init", on_write(SRC .. "/.chezmoitemplates/.chezmoi.toml.tmpl"), false)
  eq("config template preview uses --init", on_preview(SRC .. "/.chezmoi.json.tmpl"), true)
  eq("ordinary template preview skips --init", on_preview(SRC .. "/dot_initp.tmpl"), false)
  eq("config template name outside the source dir skips --init", on_preview(SRC .. "x/.chezmoi.toml.tmpl"), false)
  eq("is_config_template nil -> false", resolve.is_config_template(nil), false)

  -- two-argument execute_template skips --init
  sent["execute-template"] = nil
  resolve.execute_template("{{ .chezmoi.os }}", function() end)
  eq("2-arg execute_template skips --init", used_init(), false)

  -- renaming a previewed buffer to the config template switches to --init
  do
    local rb = scratch(SRC .. "/dot_rename_preview.tmpl")
    vim.api.nvim_set_current_buf(rb)
    sent["execute-template"] = nil
    vim.cmd("Chezmoi preview")
    eq("preview before rename skips --init", used_init(), false)
    vim.wait(50) -- let the initial render callback clear st.rendering
    vim.api.nvim_buf_set_name(rb, SRC .. "/.chezmoi.yaml.tmpl")
    local part = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(part, SRC .. "/.chezmoitemplates/rename_trigger.tmpl")
    sent["execute-template"] = nil
    vim.api.nvim_exec_autocmds("BufWritePost", { buffer = part })
    eq("preview after rename uses --init", used_init(), true)
    vim.cmd("Chezmoi preview")
    vim.api.nvim_buf_delete(part, { force = true })
    vim.api.nvim_buf_delete(rb, { force = true })
  end

  -- nonzero exit with empty stderr (e.g. `{{ exit 1 }}`) surfaces a diagnostic
  do
    local eb = scratch(SRC .. "/.chezmoi.yaml.tmpl")
    fake["execute-template"] = { code = 1, stdout = "", stderr = "" }
    vim.api.nvim_exec_autocmds("BufWritePost", { buffer = eb })
    vim.wait(1000, function()
      return #vim.diagnostic.get(eb) > 0
    end)
    local d = vim.diagnostic.get(eb)
    eq("empty-stderr failure surfaces a diagnostic", #d, 1)
    eq("empty-stderr diagnostic reports exit code", d[1].message:find("code 1", 1, true) ~= nil, true)
    vim.api.nvim_buf_delete(eb, { force = true })
    fake["execute-template"] = { code = 0, stdout = "rendered ok\n" }
  end

  local real_source_dir = resolve.source_dir
  ---@diagnostic disable-next-line: duplicate-set-field
  resolve.source_dir = function()
    return nil
  end
  eq("no source dir means no --init", on_preview(SRC .. "/.chezmoi.yml.tmpl"), false)

  -- buffer names are symlink-resolved while source_dir may not be (needs
  -- symlink rights, so not on Windows)
  if vim.fn.has("win32") == 0 then
    local link = vim.fn.tempname()
    assert((vim.uv or vim.loop).fs_symlink(SRC, link))
    ---@diagnostic disable-next-line: duplicate-set-field
    resolve.source_dir = function()
      return link .. "/"
    end
    eq("symlinked source dir preview uses --init", on_preview(SRC .. "/.chezmoi.jsonc.tmpl"), true)
    eq("symlinked source dir diagnostics use --init", on_write(SRC .. "/.chezmoi.jsonc.tmpl"), true)
    os.remove(link)
  end
  resolve.source_dir = real_source_dir
end

-- :Chezmoi! apply with no chezmoi on PATH reports it instead of throwing from
-- the spawn
do
  local real_has = resolve.has_chezmoi
  resolve.has_chezmoi = function()
    return false
  end
  clear_notes()
  local ok = pcall(vim.cmd, "Chezmoi! apply")
  resolve.has_chezmoi = real_has
  eq("apply without chezmoi does not throw", ok, true)
  eq("apply without chezmoi is reported", has_note("chezmoi executable not found"), true)
end

-- gf follows a {{ template "name" }} argument into .chezmoitemplates/, and the
-- opt-in buffer-local keymaps ride the same managed-buffer autocmd
do
  local commands = require("chezmoi-template.commands")
  vim.fn.mkdir(SRC .. "/.chezmoitemplates/sub", "p")
  local pf = assert(io.open(SRC .. "/.chezmoitemplates/part.tmpl", "w"))
  pf:write("hi\n")
  pf:close()

  eq("includeexpr resolves a template name", commands.includeexpr("part.tmpl"), SRC .. "/.chezmoitemplates/part.tmpl")
  eq("includeexpr leaves unknown names alone", commands.includeexpr("nope.tmpl"), "nope.tmpl")
  eq("includeexpr ignores directories", commands.includeexpr("sub"), "sub")

  local real_source_dir = resolve.source_dir
  ---@diagnostic disable-next-line: duplicate-set-field
  resolve.source_dir = function()
    return nil
  end
  eq("includeexpr is a no-op without a source dir", commands.includeexpr("part.tmpl"), "part.tmpl")
  resolve.source_dir = real_source_dir

  -- 'includeexpr' is set per managed buffer, never on foreign ones, and never
  -- over a value someone else already owns
  local ib = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(ib, SRC .. "/dot_include.tmpl")
  vim.api.nvim_exec_autocmds("BufReadPost", { buffer = ib })
  eq("managed buffer gets includeexpr", vim.bo[ib].includeexpr:find("commands", 1, true) ~= nil, true)
  eq("keymaps stay off by default", #vim.api.nvim_buf_get_keymap(ib, "n"), 0)

  local ub = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(ub, vim.fs.normalize(vim.fn.getcwd()) .. "/chezmoi-test-outside.tmpl")
  vim.api.nvim_exec_autocmds("BufReadPost", { buffer = ub })
  eq("unmanaged buffer keeps its includeexpr", vim.bo[ub].includeexpr, "")

  local kb = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(kb, SRC .. "/dot_keep.tmpl")
  vim.bo[kb].includeexpr = "MyOwn(v:fname)"
  vim.api.nvim_exec_autocmds("BufReadPost", { buffer = kb })
  eq("existing includeexpr is left alone", vim.bo[kb].includeexpr, "MyOwn(v:fname)")

  -- keymaps + the which-key group, whose preview entry reports live state
  ct.config.keymaps.enabled = true
  ct.config.keymaps.prefix = ",z"
  local wk_spec
  package.loaded["which-key"] = {
    add = function(s)
      wk_spec = s
    end,
  }
  local wb = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(wb, SRC .. "/dot_wk.tmpl")
  vim.api.nvim_exec_autocmds("BufReadPost", { buffer = wb })
  local maps = {}
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(wb, "n")) do
    maps[m.lhs] = m.rhs
  end
  eq("keymaps.enabled binds the prefix", maps[",zp"], "<Cmd>Chezmoi preview<CR>")
  eq("keymaps cover every subcommand", vim.tbl_count(maps), 6)
  eq("which-key gets a chezmoi group", wk_spec[1].group, "chezmoi")
  -- glyphs are built from codepoints: a literal Nerd Font character in the
  -- source is one lossy copy/paste away from a silently blank icon
  eq("group falls back to the built-in glyph", wk_spec[1].icon.icon, vim.fn.nr2char(0xf015) .. " ")
  eq("every entry carries an icon", wk_spec[3].icon ~= nil and wk_spec[6].icon ~= nil, true)
  eq("which-key entries are buffer-scoped", wk_spec[2].buffer, wb)
  eq("which-key keeps static descs", wk_spec[3].desc, "Apply")
  eq("preview desc reflects the closed state", wk_spec[2].desc(), "Preview")
  eq("preview icon reflects the closed state", wk_spec[2].icon().color, "yellow")

  fake["execute-template"] = { code = 0, stdout = "wk\n" }
  resolve.seed(wb, "zsh")
  vim.bo[wb].filetype = "gotmpl"
  vim.api.nvim_set_current_buf(wb)
  vim.cmd("Chezmoi preview")
  eq("preview_is_open true while the split lives", commands.preview_is_open(wb), true)
  eq("preview_is_open defaults to the current buffer", commands.preview_is_open(), true)
  eq("preview desc reflects the open state", wk_spec[2].desc(), "Close Preview")
  eq("preview icon reflects the open state", wk_spec[2].icon().color, "green")
  vim.cmd("Chezmoi preview")
  eq("preview_is_open false once closed", commands.preview_is_open(wb), false)

  ct.config.keymaps.icon = "@"
  local ob2 = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(ob2, SRC .. "/dot_wk2.tmpl")
  vim.api.nvim_exec_autocmds("BufReadPost", { buffer = ob2 })
  eq("keymaps.icon overrides the group glyph", wk_spec[1].icon.icon, "@")
  ct.config.keymaps.icon = nil

  package.loaded["which-key"] = nil
  ct.config.keymaps.enabled = false
  ct.config.keymaps.prefix = "<localleader>c"
  vim.fn.delete(SRC .. "/.chezmoitemplates", "rf")
end

-- preview.diff marks the render against the deployed file in place: added and
-- changed lines highlighted, deleted lines back as virtual lines. One window,
-- no second buffer to keep in step.
do
  local deployed = vim.fs.normalize(vim.fn.getcwd()) .. "/chezmoi-test-diffme"
  local df = assert(io.open(deployed, "w"))
  df:write("one\ntwo\nthree\n")
  df:close()

  local db = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(db, SRC .. "/dot_chezmoi-test-diffme.tmpl")
  local prev_target, prev_managed = fake["target-path"], fake["managed"]
  fake["target-path"] = { code = 0, stdout = deployed .. "\n" }
  fake["managed"] = { code = 0, stdout = SRC .. "/dot_chezmoi-test-diffme.tmpl\n" }
  resolve.invalidate()
  resolve.seed(db, "zsh")
  vim.bo[db].filetype = "gotmpl"

  local ns = vim.api.nvim_create_namespace("chezmoi-template.preview-diff")
  local function marks(buf)
    return vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
  end
  local function preview_buf()
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_get_name(b):find("chezmoi%-preview://") and vim.api.nvim_buf_is_valid(b) then
        return b
      end
    end
  end

  -- a line added by the render, one changed, one left alone
  ct.config.preview.diff = true
  vim.cmd("silent! only")
  vim.api.nvim_set_current_buf(db)
  fake["execute-template"] = { code = 0, stdout = "one\nCHANGED\nthree\nfour\n" }
  vim.cmd("Chezmoi preview")
  eq("diff stays in one preview window", #vim.api.nvim_tabpage_list_wins(0), 2)
  eq("focus returns to the template", vim.api.nvim_get_current_buf(), db)
  local dest = preview_buf()
  vim.wait(1000, function()
    return #marks(dest) > 0
  end)
  local added = {}
  for _, m in ipairs(marks(dest)) do
    if m[4].line_hl_group == "DiffAdd" then
      added[#added + 1] = m[2]
    end
  end
  table.sort(added)
  eq("changed and added lines are highlighted", added, { 1, 3 })
  eq("unchanged lines are left alone", #marks(dest), 3) -- 2 adds + 1 deletion

  local virt
  for _, m in ipairs(marks(dest)) do
    virt = virt or m[4].virt_lines
  end
  eq("the replaced line comes back as a virtual line", virt and virt[1][1][1], "two")
  eq("deleted text is marked as such", virt and virt[1][1][2], "DiffDelete")

  -- apply-on-save rewrites the deployed file underneath the preview: the marks
  -- have to follow, or they report changes that already landed
  df = assert(io.open(deployed, "w"))
  df:write("one\nCHANGED\nthree\nfour\n")
  df:close()
  vim.api.nvim_buf_set_lines(db, 0, -1, false, { "{{ .x }}" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = db })
  vim.wait(1000, function()
    return #marks(dest) == 0
  end)
  eq("marks clear once the deployed file catches up", #marks(dest), 0)

  eq("diff labels the pane", vim.wo[vim.fn.bufwinid(dest)].winbar:find("vs deployed", 1, true) ~= nil, true)
  vim.cmd("Chezmoi preview") -- toggle closed

  -- a render slower than slow_ms drops live to on-write. The notification says
  -- so once; the winbar keeps saying so, since the condition holds until the
  -- preview is reopened.
  clear_notes()
  ct.config.preview.slow_ms = 20
  fake["execute-template"] = { code = 0, stdout = "slow\n", delay_ms = 40 }
  vim.cmd("silent! only")
  vim.api.nvim_set_current_buf(db)
  vim.cmd("Chezmoi preview")
  dest = preview_buf()
  vim.wait(1000, function()
    return has_note("live preview paused")
  end)
  eq("a slow render pauses live updates", has_note("live preview paused"), true)
  eq(
    "the paused state stays in the winbar",
    vim.wo[vim.fn.bufwinid(dest)].winbar:find("on write", 1, true) ~= nil,
    true
  )
  vim.cmd("Chezmoi preview")
  ct.config.preview.slow_ms = 500

  -- preview.live = false says the same thing from the start
  ct.config.preview.live = false
  vim.api.nvim_set_current_buf(db)
  vim.cmd("Chezmoi preview")
  dest = preview_buf()
  eq("preview.live off is labelled too", vim.wo[vim.fn.bufwinid(dest)].winbar:find("on write", 1, true) ~= nil, true)
  vim.cmd("Chezmoi preview")
  ct.config.preview.live = true

  -- preview.diff off marks nothing
  ct.config.preview.diff = false
  vim.cmd("silent! only")
  vim.api.nvim_set_current_buf(db)
  fake["execute-template"] = { code = 0, stdout = "totally\ndifferent\n" }
  vim.cmd("Chezmoi preview")
  dest = preview_buf()
  vim.wait(500, function()
    return false
  end)
  eq("preview.diff off marks nothing", #marks(dest), 0)
  eq("preview.diff off leaves the winbar bare", vim.wo[vim.fn.bufwinid(dest)].winbar, "")
  vim.cmd("Chezmoi preview")

  -- a template with no deploy target has nothing to mark against, and renders
  -- anyway: .chezmoitemplates/, .chezmoiscripts/, an unapplied file
  ct.config.preview.diff = true
  fake["target-path"] = { code = 1, stdout = "", stderr = "not managed" }
  resolve.invalidate()
  local nt = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(nt, SRC .. "/dot_chezmoi-test-untargeted.tmpl")
  vim.bo[nt].filetype = "gotmpl"
  vim.cmd("silent! only")
  vim.api.nvim_set_current_buf(nt)
  vim.cmd("Chezmoi preview")
  eq("targetless template still previews", preview_buf() ~= nil, true)
  eq("targetless template marks nothing", #marks(preview_buf()), 0)
  vim.cmd("Chezmoi preview")

  -- an ignored template (target-path answers, managed omits it) must not diff
  -- against an unrelated destination file even when preview.diff is on
  fake["target-path"] = { code = 0, stdout = deployed .. "\n" }
  fake["managed"] = { code = 0, stdout = "" }
  resolve.invalidate()
  local ig = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(ig, SRC .. "/README.md.tmpl")
  vim.bo[ig].filetype = "gotmpl"
  vim.cmd("silent! only")
  vim.api.nvim_set_current_buf(ig)
  fake["execute-template"] = { code = 0, stdout = "completely\ndifferent\n" }
  vim.cmd("Chezmoi preview")
  dest = preview_buf()
  vim.wait(300, function()
    return vim.api.nvim_buf_get_lines(dest, 0, 1, false)[1] == "completely"
  end)
  eq("ignored template preview marks nothing", #marks(dest), 0)
  eq("ignored template preview leaves winbar bare", vim.wo[vim.fn.bufwinid(dest)].winbar, "")
  vim.cmd("Chezmoi preview")

  -- failed managed listing also leaves preview unmarked (requires positive membership)
  fake["managed"] = { code = 1, stdout = "", stderr = "duplicate source" }
  resolve.invalidate()
  vim.cmd("Chezmoi preview")
  dest = preview_buf()
  vim.wait(300, function()
    return vim.api.nvim_buf_get_lines(dest, 0, 1, false)[1] == "completely"
  end)
  eq("failed managed listing preview marks nothing", #marks(dest), 0)
  eq("failed managed listing preview leaves winbar bare", vim.wo[vim.fn.bufwinid(dest)].winbar, "")
  vim.cmd("Chezmoi preview")
  vim.api.nvim_buf_delete(ig, { force = true })

  -- switching tabs while deployed_target is pending still updates the preview winbar
  fake["managed"] = { code = 0, stdout = SRC .. "/dot_chezmoi-test-diffme.tmpl\n" }
  resolve.invalidate()
  vim.cmd("silent! only")
  vim.api.nvim_set_current_buf(db)
  fake["execute-template"] = { code = 0, stdout = "one\nCHANGED\nthree\n" }
  vim.cmd("Chezmoi preview")
  dest = preview_buf()
  vim.cmd("tabnew")
  vim.wait(1000, function()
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

  vim.fn.delete(deployed)
  fake["target-path"], fake["managed"] = prev_target, prev_managed
  resolve.invalidate()
end

-- redirect: opening a deployed managed file jumps to its source
do
  -- deployed path outside the source dir; under cwd so no symlink resolution
  -- (nvim_buf_set_name resolves /tmp -> /private/tmp on macOS)
  local deployed = vim.fs.normalize(vim.fn.getcwd()) .. "/chezmoi-test-deployed"
  fake["managed"] = { code = 0, stdout = deployed .. "\n" }
  resolve.invalidate()
  fake["source-path"] = { code = 0, stdout = SRC .. "/dot_chezmoi-test-deployed\n" }
  local rb = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(rb, deployed)
  vim.api.nvim_set_current_buf(rb)
  clear_notes()
  vim.api.nvim_exec_autocmds("BufReadPost", { buffer = rb })
  vim.wait(1000, function()
    return has_note("redirected to source")
  end)
  eq("redirect jumps to the chezmoi source", has_note("redirected to source"), true)
  eq("redirect edits the source path", vim.api.nvim_buf_get_name(0):find("dot_chezmoi%-test%-deployed$") ~= nil, true)
  eq("redirect wipes the target buffer", vim.api.nvim_buf_is_valid(rb), false)

  -- :Chezmoi! target from the source is a deliberate open: no bounce back
  vim.fn.writefile({ "deployed" }, deployed)
  local prev_target, prev_managed = fake["target-path"], fake["managed"]
  fake["target-path"] = { code = 0, stdout = deployed .. "\n" }
  -- one stub serves both listings: the deployed path feeds managed_set, the
  -- source path feeds source_set
  fake["managed"] = { code = 0, stdout = deployed .. "\n" .. SRC .. "/dot_chezmoi-test-deployed\n" }
  resolve.invalidate()
  clear_notes()
  vim.cmd("Chezmoi! target")
  vim.wait(300)
  eq("Chezmoi! target lands on the deployed file", bufname(0), deployed)
  eq("Chezmoi! target is not redirected back", has_note("redirected to source"), false)
  vim.api.nvim_buf_delete(0, { force = true })

  -- :Chezmoi! target: switching windows before the listing resolves notifies
  -- instead of clobbering the other split; an edit error (E37 under nohidden)
  -- reports the error and leaves redirect working
  local other = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(other, SRC .. "/dot_chezmoi-test-other")
  vim.cmd("silent! only")
  local src_buf = vim.fn.bufnr(SRC .. "/dot_chezmoi-test-deployed")
  vim.api.nvim_set_current_buf(src_buf)
  resolve.invalidate()
  clear_notes()
  vim.cmd("Chezmoi! target")
  vim.cmd("vsplit")
  vim.api.nvim_set_current_buf(other)
  vim.wait(1000, function()
    return has_note("chezmoi-test-deployed")
  end)
  eq("Chezmoi! target does not clobber switched window", vim.api.nvim_get_current_buf(), other)
  eq("Chezmoi! target notifies path when window changed", has_note("chezmoi-test-deployed"), true)
  vim.cmd("silent! only")

  local prev_hidden = vim.o.hidden
  vim.o.hidden = false
  vim.api.nvim_set_current_buf(src_buf)
  vim.bo[src_buf].modified = true
  clear_notes()
  vim.cmd("Chezmoi! target")
  vim.wait(1000, function()
    return has_note("E37")
  end)
  eq("Chezmoi! target reports E37 under nohidden", has_note("E37"), true)
  vim.bo[src_buf].modified = false
  vim.o.hidden = prev_hidden
  -- opening_target was reset despite E37, so redirect still works afterward
  local rb2 = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(rb2, deployed)
  vim.api.nvim_set_current_buf(rb2)
  clear_notes()
  vim.api.nvim_exec_autocmds("BufReadPost", { buffer = rb2 })
  vim.wait(1000, function()
    return has_note("redirected to source")
  end)
  eq("redirect still works after Chezmoi! target E37", has_note("redirected to source"), true)
  vim.api.nvim_buf_delete(other, { force = true })
  vim.api.nvim_buf_delete(src_buf, { force = true })
  vim.fn.delete(deployed)
  fake["target-path"], fake["managed"] = prev_target, prev_managed
  resolve.invalidate()

  -- a managed target loaded in the background (picker preview) has no window:
  -- leave it alone
  local hidden = vim.fs.normalize(vim.fn.getcwd()) .. "/chezmoi-test-hidden"
  fake["managed"] = { code = 0, stdout = hidden .. "\n" }
  resolve.invalidate()
  local hb = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(hb, hidden)
  clear_notes()
  vim.api.nvim_exec_autocmds("BufReadPost", { buffer = hb })
  vim.wait(300)
  eq("background target buffer is not redirected", has_note("redirected to source"), false)
  eq("background target buffer survives", vim.api.nvim_buf_is_valid(hb), true)
  vim.api.nvim_buf_delete(hb, { force = true })
end

-- bootstrap: with redirect on, a deployed managed file activates the plugin
-- from a cold start — the deployed path never passes is_managed, so without
-- the managed_set check the first file opened from a dashboard "config"
-- shortcut would stay on the target
do
  ct._registered = false
  ct._activated = false
  ct._register()
  -- unnamed buffers pass through without activating
  vim.api.nvim_exec_autocmds("BufReadPre", { buffer = vim.api.nvim_create_buf(false, true) })
  eq("unnamed buffer does not activate", ct._activated, false)
  local deployed = vim.fs.normalize(vim.fn.getcwd()) .. "/chezmoi-test-cold"
  fake["managed"] = { code = 0, stdout = deployed .. "\n" }
  resolve.invalidate()
  fake["source-path"] = { code = 0, stdout = SRC .. "/dot_chezmoi-test-cold\n" }
  local cb = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(cb, deployed)
  vim.api.nvim_set_current_buf(cb)
  clear_notes()
  vim.api.nvim_exec_autocmds("BufReadPre", { buffer = cb })
  eq("deployed managed file activates the plugin (redirect on)", ct._activated, true)
  vim.api.nvim_exec_autocmds("BufReadPost", { buffer = cb })
  vim.wait(1000, function()
    return has_note("redirected to source")
  end)
  eq("cold-start redirect lands on the source", bufname(0):find("dot_chezmoi%-test%-cold$") ~= nil, true)
  eq("cold-start redirect wipes the target buffer", vim.api.nvim_buf_is_valid(cb), false)
end

-- :Chezmoi source from a deployed file / from inside the source dir
do
  clear_notes()
  vim.api.nvim_set_current_buf(tb)
  vim.cmd("Chezmoi source")
  eq("Chezmoi source inside source dir just notifies", has_note("already in the chezmoi source directory"), true)
end

-- picker entries: build() (pure), walk() (real fs), seed_preview, and the
-- vim.ui.select fallback backend with the pre-1.2 string-shorthand config
do
  local picker = require("chezmoi-template.picker")

  -- build(): exclude filtering + display mapping, sorted by display
  local rels = { "dot_zshrc.tmpl", ".chezmoi.toml.tmpl", ".git/config", ".chezmoidata.yaml", ".chezmoiignore" }
  local built = picker.build(rels, SRC .. "/", { display = "target", exclude = picker.DEFAULT_EXCLUDE })
  eq("build hides internals, keeps .chezmoiignore", {
    built[1] and built[1].display,
    built[2] and built[2].display,
    built[3],
  }, { ".chezmoiignore", ".zshrc", nil })
  eq("build joins abs source path", built[2].abs, SRC .. "/dot_zshrc.tmpl")
  eq(
    "build source display keeps raw name",
    picker.build({ "dot_zshrc.tmpl" }, SRC .. "/", { display = "source", exclude = {} })[1].display,
    "dot_zshrc.tmpl"
  )
  local coll = picker.build({ "dot_foo", "dot_foo.tmpl" }, SRC .. "/", { display = "target", exclude = {} })
  eq("build disambiguates display collisions", { coll[1].display, coll[2].display }, { ".foo", ".foo (dot_foo.tmpl)" })

  -- walk(): source-relative files, .git pruned
  vim.fn.mkdir(SRC .. "/pick_walk/.git", "p")
  local wf = assert(io.open(SRC .. "/pick_walk/dot_walkme.tmpl", "w"))
  wf:write("hi\n")
  wf:close()
  local gf = assert(io.open(SRC .. "/pick_walk/.git/config", "w"))
  gf:write("x\n")
  gf:close()
  local walked = picker.walk(SRC .. "/")
  eq("walk finds source-relative files", vim.tbl_contains(walked, "pick_walk/dot_walkme.tmpl"), true)
  eq("walk prunes .git directories", vim.tbl_contains(walked, "pick_walk/.git/config"), false)
  vim.fn.delete(SRC .. "/pick_walk", "rf")

  -- _seed_preview: clears stale vars, reseeds from the entry's source path
  local prev_target = fake["target-path"]
  fake["target-path"] = { code = 1, stdout = "" } -- unavailable -> name fallback
  resolve.invalidate()
  local pv = vim.api.nvim_create_buf(false, true)
  vim.b[pv].chezmoi_target_ft = "stale"
  picker._seed_preview(pv, SRC .. "/dot_profile.tmpl")
  eq("seed_preview seeds preview buffer ft", vim.b[pv].chezmoi_target_ft, "sh")
  picker._seed_preview(pv, "/outside/dot_x.tmpl")
  eq("seed_preview clears stale vars for unmanaged paths", vim.b[pv].chezmoi_target_ft, nil)
  fake["target-path"] = prev_target

  -- a running highlighter restarts in the language a plain file already had;
  -- only templates switch to gotmpl (absent here, so that start may fail)
  local lp = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(lp, 0, -1, false, { "local x = 1" })
  vim.treesitter.start(lp, "lua")
  picker._seed_preview(lp, SRC .. "/dot_config/init.lua")
  local hl = vim.treesitter.highlighter.active[lp]
  eq("seed_preview keeps a plain file's language", hl and hl.tree:lang(), "lua")
  picker._seed_preview(lp, SRC .. "/dot_config/init.lua.tmpl")
  hl = vim.treesitter.highlighter.active[lp]
  eq("seed_preview restarts templates as gotmpl", hl == nil or hl.tree:lang() == "gotmpl", true)

  -- select fallback via the string shorthand (kept file reused by the
  -- backend-stub block below, which removes it)
  local pick_me = SRC .. "/dot_pick_me.tmpl"
  local pmf = assert(io.open(pick_me, "w"))
  pmf:write("# hi\n")
  pmf:close()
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
  eq("select backend edits the picked source file", bufname(), pick_me)
  vim.ui.select = real_select

  clear_notes()
  ct.config.picker = "nope"
  vim.cmd("Chezmoi pick")
  eq("unknown picker backend errors", has_note("unknown picker"), true)
  ct.config.picker = nil
end

-- _activate must not re-register encryption: its BufReadPre callback installs
-- buffer-local handlers for the file being read, and clearing the augroup
-- mid-read would drop them
do
  local count = function()
    return #vim.api.nvim_get_autocmds({ group = "chezmoi-template.encryption" })
  end
  local before = count()
  ct._activated = false
  ct._activate()
  eq("activate leaves the encryption augroup intact", count(), before)
end

-- encryption: decrypt on read, re-encrypt on write, exclude patterns
do
  local age = SRC .. "/enc_roundtrip.age"
  local f = assert(io.open(age, "wb"))
  f:write("BINARYGARBAGE")
  f:close()
  fake["decrypt"] = { code = 0, stdout = "s3cret line\n" }
  vim.cmd.edit(vim.fn.fnameescape(age))
  local eb = vim.api.nvim_get_current_buf()
  eq("encrypted file decrypts into the buffer", vim.api.nvim_buf_get_lines(eb, 0, -1, false), { "s3cret line" })
  eq("decrypted buffer has no swapfile", vim.bo[eb].swapfile, false)
  eq("decrypted buffer not marked modified", vim.bo[eb].modified, false)

  fake["encrypt"] = { code = 0, stdout = "ENCRYPTED-BLOB" }
  vim.api.nvim_buf_set_lines(eb, 0, -1, false, { "changed" })
  vim.cmd.write()
  local rf = assert(io.open(age, "rb"))
  local on_disk = rf:read("*a")
  rf:close()
  eq("write goes through chezmoi encrypt", on_disk, "ENCRYPTED-BLOB")
  eq("buffer unmodified after encrypted write", vim.bo[eb].modified, false)
  vim.api.nvim_buf_delete(eb, { force = true })
  os.remove(age)

  local skip = SRC .. "/skipme.age"
  local sf = assert(io.open(skip, "wb"))
  sf:write("PLAIN")
  sf:close()
  vim.cmd.edit(vim.fn.fnameescape(skip))
  local sb = vim.api.nvim_get_current_buf()
  eq("excluded *.age opens raw", vim.api.nvim_buf_get_lines(sb, 0, -1, false), { "PLAIN" })
  vim.api.nvim_buf_delete(sb, { force = true })
  os.remove(skip)
end

-- encryption never puts plaintext or a broken copy where the ciphertext was: a
-- failed decrypt refuses to save, a failed encrypt fails the :write, partial
-- writes and appends are refused, a reload does not stack handlers, the file is
-- replaced whole (mode kept), and a new file still goes through chezmoi encrypt
do
  local uv = vim.uv or vim.loop
  local age = SRC .. "/enc_safety.age"
  local function disk(path)
    local rf = assert(io.open(path or age, "rb"))
    local d = rf:read("*a")
    rf:close()
    return d
  end
  local f = assert(io.open(age, "wb"))
  f:write("CIPHERTEXT")
  f:close()

  fake["decrypt"] = { code = 1, stdout = "", stderr = "no identity" }
  fake["encrypt"] = { code = 0, stdout = "DOUBLE-ENCRYPTED" }
  vim.cmd.edit(vim.fn.fnameescape(age))
  local b = vim.api.nvim_get_current_buf()
  eq("undecrypted buffer refuses to save", pcall(vim.cmd.write), false)
  eq("undecrypted save leaves the ciphertext", disk(), "CIPHERTEXT")
  eq(
    "undecrypted buffer refuses a range write",
    pcall(vim.cmd, "1write " .. vim.fn.fnameescape(SRC .. "/enc_range.age")),
    false
  )

  local function handlers()
    return #vim.api.nvim_get_autocmds({ group = "chezmoi-template.encryption", buffer = b })
  end
  fake["decrypt"] = { code = 0, stdout = "plain\n" }
  vim.cmd("edit!")
  local n = handlers()
  vim.cmd("edit!")
  eq("reload does not stack encryption handlers", handlers(), n)
  eq("reload after a failed decrypt decrypts", vim.api.nvim_buf_get_lines(b, 0, -1, false), { "plain" })

  vim.api.nvim_buf_set_lines(b, 0, -1, false, { "edited", "two lines, so :1write is partial" })
  fake["encrypt"] = { code = 1, stdout = "", stderr = "no recipients" }
  clear_notes()
  eq("failed encrypt fails the write", pcall(vim.cmd.write), false)
  eq("failed encrypt is reported", has_note("no recipients"), true)
  eq("failed encrypt keeps the buffer modified", vim.bo[b].modified, true)
  eq("failed encrypt leaves the file alone", disk(), "CIPHERTEXT")

  fake["encrypt"] = { code = 0, stdout = "ENCRYPTED" }
  eq("partial write is refused", pcall(vim.cmd, "1write!"), false)
  eq("append is refused", pcall(vim.cmd, "write >>"), false)
  eq("refused writes leave the file alone", disk(), "CIPHERTEXT")

  local range = SRC .. "/enc_range.age"
  vim.cmd("1write " .. vim.fn.fnameescape(range))
  eq("range to another file is encrypted", disk(range), "ENCRYPTED")
  eq("range write encrypts only the range", stdin["encrypt"], "edited\n")
  eq("range write leaves the buffer modified", vim.bo[b].modified, true)
  os.remove(range)
  fake["encrypt"] = { code = 1, stdout = "", stderr = "no recipients" }
  clear_notes()
  eq("failed range encrypt fails the write", pcall(vim.cmd, "1write " .. vim.fn.fnameescape(range)), false)
  eq("failed range encrypt is reported", has_note("no recipients"), true)
  eq("failed range encrypt writes nothing", uv.fs_stat(range), nil)
  fake["encrypt"] = { code = 0, stdout = "ENCRYPTED" }

  uv.fs_chmod(age, 384) -- 0600
  vim.cmd.write()
  eq("encrypted write replaces the file", disk(), "ENCRYPTED")
  eq("encrypted write leaves no temp file", uv.fs_stat(SRC .. "/.enc_safety.age.tmp"), nil)
  if vim.fn.has("win32") == 0 then
    eq("encrypted write keeps the file mode", uv.fs_stat(age).mode % 512, 384)
  end
  vim.api.nvim_buf_delete(b, { force = true })
  os.remove(age)

  local new = SRC .. "/enc_new.age"
  vim.cmd.edit(vim.fn.fnameescape(new))
  local nb = vim.api.nvim_get_current_buf()
  eq("new encrypted file gets no swapfile", vim.bo[nb].swapfile, false)
  vim.api.nvim_buf_set_lines(nb, 0, -1, false, { "fresh secret" })
  vim.cmd.write()
  eq("new encrypted file is written encrypted", disk(new), "ENCRYPTED")
  vim.api.nvim_buf_delete(nb, { force = true })
  os.remove(new)

  -- disabled, excluded, unmanaged: a new *.age is left to the normal write
  local plain_new = SRC .. "/skipme_new.age"
  vim.cmd.edit(vim.fn.fnameescape(plain_new))
  local pb = vim.api.nvim_get_current_buf()
  local armed = vim.api.nvim_get_autocmds({ group = "chezmoi-template.encryption", buffer = pb })
  eq("excluded new *.age gets no encryption handler", #armed, 0)
  vim.api.nvim_buf_delete(pb, { force = true })
end

-- encryption must survive the two-call setup order: the plugin/ bootstrap runs
-- setup({}) with encryption off, then lazy.nvim merges `opts` and turns it on.
-- _register() only runs once, so deciding there left the augroup missing and
-- every *.age file opening as ciphertext.
do
  local armed = function()
    local ok, aus = pcall(vim.api.nvim_get_autocmds, { group = "chezmoi-template.encryption" })
    return ok and #aus > 0
  end
  ct.config.encryption.enabled = false
  ct._registered = nil
  pcall(vim.api.nvim_del_augroup_by_name, "chezmoi-template.encryption")

  ct.setup({}) -- plugin/chezmoi-template.lua bootstrap: defaults, encryption off
  ct.setup({ encryption = { enabled = true } }) -- lazy.nvim opts merge
  eq("setup after registration still arms encryption", armed(), true)

  local age = SRC .. "/enc_late_arm.age"
  local f = assert(io.open(age, "wb"))
  f:write("CIPHERTEXT")
  f:close()
  fake["decrypt"] = { code = 0, stdout = "armed late\n" }
  vim.cmd.edit(vim.fn.fnameescape(age))
  local lb = vim.api.nvim_get_current_buf()
  eq("*.age decrypts when opts enabled it", vim.api.nvim_buf_get_lines(lb, 0, -1, false), { "armed late" })
  vim.api.nvim_buf_delete(lb, { force = true })
  os.remove(age)

  -- the re-run of _register() recreated what _activate() had torn down: the
  -- bootstrap triggers and the lazy :Chezmoi stub (which delegates back to
  -- :Chezmoi and only terminates because _activate() swaps in the real command
  -- — already activated here, so it would recurse). Restore the activated state
  -- for the later cases.
  pcall(vim.api.nvim_del_augroup_by_name, "chezmoi-template.bootstrap")
  require("chezmoi-template.commands").setup()
end

-- inject autocmds: BufReadPre seeds real *.tmpl reads; .chezmoitemplates/
-- partials get forced to gotmpl on BufReadPost
do
  local prev_target = fake["target-path"]
  fake["target-path"] = { code = 1, stdout = "" } -- unavailable -> name fallback
  resolve.invalidate()
  local m0 = spawns["managed"] or 0
  -- .json target: filetype detectable from the name alone (deterministic)
  local tmpl = SRC .. "/dot_seed_check.json.tmpl"
  local f = assert(io.open(tmpl, "w"))
  f:write('{ "os": "{{ .chezmoi.os }}" }\n')
  f:close()
  vim.cmd.edit(vim.fn.fnameescape(tmpl))
  local b = vim.api.nvim_get_current_buf()
  eq("BufReadPre seeds target ft for *.tmpl", vim.b[b].chezmoi_target_ft, "json")
  eq("*.tmpl gets gotmpl filetype", vim.bo[b].filetype, "gotmpl")
  eq("opening *.tmpl spawns no managed", spawns["managed"] or 0, m0)
  vim.api.nvim_buf_delete(b, { force = true })
  os.remove(tmpl)

  vim.fn.mkdir(SRC .. "/.chezmoitemplates", "p")
  -- .json: detectable from the filename alone (.sh needs buffer contents)
  local partial = SRC .. "/.chezmoitemplates/greeting.json"
  local pf = assert(io.open(partial, "w"))
  pf:write("{}\n")
  pf:close()
  vim.cmd.edit(vim.fn.fnameescape(partial))
  local pb = vim.api.nvim_get_current_buf()
  eq("partials seed ft from basename", vim.b[pb].chezmoi_target_ft, "json")
  eq("partials forced to gotmpl", vim.bo[pb].filetype, "gotmpl")
  vim.api.nvim_buf_delete(pb, { force = true })
  os.remove(partial)
  vim.fn.delete(SRC .. "/.chezmoitemplates", "d")
  fake["target-path"] = prev_target
end

-- inject autocmds: a plain (non-template) managed source is typed from its
-- deployed path — dot_zshrc detects as conf or nothing on its own name —
-- without spawning `chezmoi managed`.
do
  local plain = SRC .. "/dot_plain_check"
  local f = assert(io.open(plain, "w"))
  f:write("# plain\nexport PLAIN=1\n")
  f:close()
  local prev_target = fake["target-path"]
  -- no deploy target (target-path fails): filetype untouched.
  -- First, because a positive target_path mapping survives invalidate().
  fake["target-path"] = { code = 1, stdout = "" }
  resolve.invalidate()
  local m0 = spawns["managed"] or 0
  vim.cmd.edit(vim.fn.fnameescape(plain))
  local b = vim.api.nvim_get_current_buf()
  eq("plain file without target keeps its own filetype", vim.bo[b].filetype ~= "zsh", true)
  eq("opening plain source without target spawns no managed", spawns["managed"] or 0, m0)
  vim.api.nvim_buf_delete(b, { force = true })

  fake["target-path"] = { code = 0, stdout = SRC .. "/.zshrc\n" }
  resolve.invalidate()
  vim.cmd.edit(vim.fn.fnameescape(plain))
  b = vim.api.nvim_get_current_buf()
  eq("plain managed file typed as its target", vim.bo[b].filetype, "zsh")
  eq("plain managed file seeds target ft", vim.b[b].chezmoi_target_ft, "zsh")
  eq("opening plain managed source spawns no managed", spawns["managed"] or 0, m0)
  vim.api.nvim_buf_delete(b, { force = true })
  os.remove(plain)
  fake["target-path"] = prev_target
  resolve.invalidate()
end

-- picker: each plugin backend receives plugin-built entries (display + abs path)
do
  local pick_me = SRC .. "/dot_pick_me.tmpl" -- created in the select test above
  local picked = {}
  package.preload["snacks"] = function()
    return {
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
    }
  end
  package.preload["telescope.pickers"] = function()
    return {
      new = function(_, opts)
        return {
          find = function()
            picked.telescope = opts
          end,
        }
      end,
    }
  end
  package.preload["telescope.finders"] = function()
    return {
      new_table = function(o)
        return o
      end,
    }
  end
  package.preload["telescope.previewers"] = function()
    return {
      new_buffer_previewer = function(o)
        return o
      end,
    }
  end
  package.preload["telescope.config"] = function()
    return { values = {
      generic_sorter = function() end,
      buffer_previewer_maker = function() end,
    } }
  end
  package.preload["fzf-lua"] = function()
    return {
      fzf_exec = function(lines, o)
        picked.fzf = { lines = lines, opts = o }
      end,
    }
  end
  package.preload["fzf-lua.previewer.builtin"] = function()
    return {
      buffer_or_file = {
        extend = function()
          return { super = { new = function() end, preview_buf_post = function() end } }
        end,
      },
    }
  end
  package.preload["snacks.picker.preview"] = function()
    return { file = function() end }
  end
  package.preload["mini.pick"] = function()
    return {
      start = function(o)
        picked.mini = o
      end,
      default_preview = function() end,
    }
  end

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
  eq("snacks gets display text + abs file", { sitem.text, sitem.file }, { ".pick_me", pick_me })
  -- entry icons resolve the source path to its deploy target (mini.icons fake
  -- echoes the name it was asked for), so path-context filetypes (.ssh/config,
  -- git/config) get their real icon; plain files fall back to the name lookup
  local chunk = picked.snacks.format(sitem)[1][1]
  eq("snacks icon resolves to the deploy target", chunk, SRC .. "/.pick_me ")
  local plain = picked.snacks.format({ text = "run.lua", file = SRC .. "/run.lua" })[1][1]
  eq("snacks icon falls back for plain files", plain, "N:run.lua ")

  ct.config.picker = "telescope"
  vim.cmd("Chezmoi pick")
  local tentry
  for _, e in ipairs(picked.telescope.finder.results) do
    if e.display == ".pick_me" then
      tentry = picked.telescope.finder.entry_maker(e)
    end
  end
  eq("telescope entry maps display to source path", { tentry.display, tentry.path }, { ".pick_me", pick_me })

  ct.config.picker = "fzf-lua"
  vim.cmd("Chezmoi pick")
  eq("fzf-lua gets display lines", vim.tbl_contains(picked.fzf.lines, ".pick_me"), true)
  picked.fzf.opts.actions["default"]({ ".pick_me" })
  eq("fzf-lua default action opens the source", bufname(), pick_me)

  ct.config.picker = "mini"
  vim.cmd("Chezmoi pick")
  local mitem = by_display(picked.mini.source.items, "text")
  eq("mini gets display text + abs path", { mitem.text, mitem.path }, { ".pick_me", pick_me })

  -- exclude semantics: user patterns stack on the internals defaults instead
  -- of replacing them; exclude = false lifts every filter
  local rootf = SRC .. "/.chezmoiroot"
  local rff = assert(io.open(rootf, "w"))
  rff:write("x")
  rff:close()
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
  eq("user exclude hides its pattern", shown[".pick_me"], nil)
  eq("internals defaults still apply alongside it", shown[".chezmoiroot"], nil)
  ct.config.picker = { backend = "snacks", exclude = false }
  vim.cmd("Chezmoi pick")
  shown = displays()
  eq("exclude = false shows everything", { shown[".pick_me"], shown[".chezmoiroot"] }, { true, true })
  os.remove(rootf)

  -- decrypted preview: every backend's previewer swaps the raw age/gpg armor
  -- for `chezmoi decrypt` output, typed as the deployed target (gotmpl for
  -- *.tmpl.age), decrypting each file once per picker session
  local enc_pick = SRC .. "/enc_pick.tmpl.age"
  local ef = assert(io.open(enc_pick, "wb"))
  ef:write("CIPHERTEXT")
  ef:close()
  fake["decrypt"] = { code = 0, stdout = "secret {{ .x }}\n" }
  fake["managed"] = { code = 0, stdout = enc_pick .. "\n" }
  resolve.invalidate()
  local d0 = spawns["decrypt"] or 0

  ct.config.picker = "snacks"
  vim.cmd("Chezmoi pick")
  local pv1 = vim.api.nvim_create_buf(false, true)
  picked.snacks.preview({ buf = pv1, item = { file = enc_pick } })
  eq("snacks preview decrypts", vim.api.nvim_buf_get_lines(pv1, 0, -1, false), { "secret {{ .x }}" })
  eq("tmpl.age preview typed gotmpl", vim.bo[pv1].filetype, "gotmpl")
  eq("decrypted preview seeds target ft", vim.b[pv1].chezmoi_target_ft, "zsh")
  picked.snacks.preview({ buf = pv1, item = { file = enc_pick } })
  eq("preview decrypts once per session", spawns["decrypt"], d0 + 1)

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
  local pv2 = vim.api.nvim_create_buf(false, true)
  picked.telescope.previewer.define_preview({ state = { bufnr = pv2 } }, eentry)
  eq("telescope preview decrypts", vim.api.nvim_buf_get_lines(pv2, 0, -1, false), { "secret {{ .x }}" })
  -- a plain entry falls through to telescope's own maker
  local made = false
  require("telescope.config").values.buffer_previewer_maker = function()
    made = true
  end
  picked.telescope.previewer.define_preview({ state = { bufnr = pv2 } }, pentry)
  eq("plain entry falls through to the maker", made, true)

  ct.config.picker = "fzf-lua"
  vim.cmd("Chezmoi pick")
  local pv3 = vim.api.nvim_create_buf(false, true)
  picked.fzf.opts.previewer.preview_buf_post({ preview_bufnr = pv3 }, { path = enc_pick })
  eq("fzf-lua preview decrypts", vim.api.nvim_buf_get_lines(pv3, 0, -1, false), { "secret {{ .x }}" })

  ct.config.picker = "mini"
  vim.cmd("Chezmoi pick")
  local pv4 = vim.api.nvim_create_buf(false, true)
  picked.mini.source.preview(pv4, { path = enc_pick })
  eq("mini preview decrypts", vim.api.nvim_buf_get_lines(pv4, 0, -1, false), { "secret {{ .x }}" })

  for _, b in ipairs({ pv1, pv2, pv3, pv4 }) do
    vim.api.nvim_buf_delete(b, { force = true })
  end
  os.remove(enc_pick)

  ct.config.picker = nil
  local pb2 = vim.fn.bufnr(pick_me)
  if pb2 ~= -1 then
    vim.api.nvim_buf_delete(pb2, { force = true })
  end
  os.remove(pick_me)
end

-- encryption.text: the read-only decrypt for preview consumers gates on the
-- same eligibility as the transparent layer
do
  local enc = require("chezmoi-template.encryption")
  ct.config.encryption.exclude = { "skipme" }
  fake["decrypt"] = { code = 0, stdout = "plain\n" }
  eq("text decrypts a managed encrypted file", enc.text(SRC .. "/t.age"), "plain\n")
  eq("text nil for a non-encrypted suffix", enc.text(SRC .. "/t.txt"), nil)
  eq("text nil outside the source dir", enc.text("/outside/t.age"), nil)
  eq("text nil for an excluded path", enc.text(SRC .. "/skipme.age"), nil)
  fake["decrypt"] = { code = 1, stderr = "boom" }
  eq("text nil when decryption fails", enc.text(SRC .. "/t.age"), nil)
  ct.config.encryption.enabled = false
  eq("text nil while encryption is disabled", enc.text(SRC .. "/t.age"), nil)
  ct.config.encryption.enabled = true
end

-- inject directive: only runs where the gotmpl parser exists (skipped in CI)
do
  local b = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(b, 0, -1, false, { "export A=1", '{{ if eq .chezmoi.os "darwin" }}', "brew", "{{ end }}" })
  vim.b[b].chezmoi_target_lang = "lua" -- any bundled parser
  local ok_parser, parser = pcall(vim.treesitter.get_parser, b, "gotmpl")
  if ok_parser and parser then
    parser:parse(true)
    local langs = vim.tbl_keys(parser:children())
    eq("directive injects the seeded language", vim.tbl_contains(langs, "lua"), true)
  end
end

-- health: reports routed through a recorder
do
  local reports = {}
  local real_health = vim.health
  vim.health = setmetatable({}, {
    __index = function(_, k)
      return function(msg)
        reports[#reports + 1] = k .. ": " .. tostring(msg)
      end
    end,
  })
  require("chezmoi-template.health").check()
  vim.health = real_health
  eq("health reports run", #reports >= 4, true)
  eq("health mentions chezmoi binary", reports[2]:find("chezmoi executable", 1, true) ~= nil, true)
end

-- apply.force appends --force to the apply command
do
  local fb = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(fb, SRC .. "/dot_force.tmpl")
  vim.api.nvim_set_current_buf(fb)
  fake["apply"] = { code = 0, stdout = "" }
  fake["target-path"] = { code = 0, stdout = SRC .. "/.force\n" }
  fake["managed"] = { code = 0, stdout = SRC .. "/dot_force.tmpl\n" }
  resolve.invalidate()
  ct.config.apply.force = true
  clear_notes()
  vim.cmd("Chezmoi apply")
  vim.wait(1000, function()
    return has_note("applied")
  end)
  eq("apply.force passes --force", vim.tbl_contains(sent["apply"], "--force"), true)
  ct.config.apply.force = false
  vim.api.nvim_buf_delete(fb, { force = true })
end

-- list() pairs each target (from `managed --path-style absolute`) with its
-- source (from a single `source-path <t1> <t2> …` spawn, emitted in arg order).
do
  fake["managed"] = { code = 0, stdout = "/home/u/.zshrc\n/home/u/.gitconfig\n" }
  fake["source-path"] = { code = 0, stdout = SRC .. "/dot_zshrc.tmpl\n" .. SRC .. "/dot_gitconfig\n" }
  resolve.invalidate()
  local files = ct.list()
  eq("list returns one entry per managed file", #files, 2)
  eq("list pairs source with its target", files[1].source, SRC .. "/dot_zshrc.tmpl")
  eq("list carries target", files[1].target, "/home/u/.zshrc")
  eq("list keeps arg order for the second entry", files[2].source, SRC .. "/dot_gitconfig")
end

-- edit(target) opens the resolved source file
do
  fake["source-path"] = { code = 0, stdout = SRC .. "/dot_gitconfig.tmpl\n" }
  ct.edit("~/.gitconfig")
  eq("edit opens the resolved source", bufname(), SRC .. "/dot_gitconfig.tmpl")
end

-- inject.exclude leaves matching source paths as plain gotmpl (no target lang).
-- The match runs on the normalized (forward-slash) path, so a "/"-separator
-- pattern is portable — on Windows seed_buffer normalizes the backslash path
-- before matching (that OS-specific leg is verified by the Windows CI run).
do
  local prev_target = fake["target-path"]
  fake["target-path"] = { code = 1, stdout = "" } -- unavailable -> name-based ft fallback
  resolve.invalidate()
  ct.config.inject.exclude = { "dot_config/excluded" } -- pattern spans a "/"
  local xb = vim.api.nvim_create_buf(false, true)
  require("chezmoi-template.inject").seed_buffer(xb, SRC .. "/private_dot_config/excluded.json.tmpl")
  eq("inject.exclude '/'-pattern skips injection", vim.b[xb].chezmoi_target_lang, nil)
  eq("inject.exclude '/'-pattern skips ft", vim.b[xb].chezmoi_target_ft, nil)
  ct.config.inject.exclude = { "excluded%.json%.tmpl" } -- basename pattern still works
  local yb = vim.api.nvim_create_buf(false, true)
  require("chezmoi-template.inject").seed_buffer(yb, SRC .. "/dot_included.json.tmpl")
  eq("non-excluded still seeds target ft", vim.b[yb].chezmoi_target_ft, "json")
  ct.config.inject.exclude = {}
  fake["target-path"] = prev_target
end

-- the inject-chezmoi! directive itself: it is what injects, so it has to honor
-- inject.enabled and inject.exclude (an unseeded buffer takes its name fallback),
-- refuse gotmpl as a target (a template injecting itself recurses), and skip a
-- language whose parser is missing
do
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
    local b = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(b, name)
    vim.b[b].chezmoi_target_lang = lang
    local md = {}
    handler(nil, nil, b, nil, md)
    vim.api.nvim_buf_delete(b, { force = true })
    return md["injection.language"]
  end

  eq("directive injects the seeded language", injected("/x/seeded_a.tmpl", "lua"), "lua")
  eq("directive falls back to the buffer name", injected("/x/dot_fallback.lua.tmpl"), "lua")
  eq("directive skips a missing parser", injected("/x/seeded_b.tmpl", "no_such_lang_xyz"), nil)
  eq("directive refuses a gotmpl target", injected("/x/literal_demo.tmpl"), nil)
  ct.config.inject.exclude = { "skip_inject" }
  eq("directive honors inject.exclude", injected("/x/skip_inject.lua.tmpl"), nil)
  ct.config.inject.exclude = {}
  ct.config.inject.enabled = false
  eq("directive honors inject.enabled", injected("/x/disabled.lua.tmpl", "lua"), nil)
  ct.config.inject.enabled = true

  eq("has_parser true for a bundled parser", resolve.has_parser("lua"), true)
  eq("has_parser false for a missing parser", resolve.has_parser("no_such_lang_xyz"), false)
end

-- _register wires encryption up front rather than leaving it to _activate: an
-- autocmd created while BufReadPre is already dispatching does not run for that
-- read, so the first encrypted file of a session would open as ciphertext. It
-- registers even with encryption off, because _register runs once while setup()
-- may run twice and the second call is what usually enables it — the callback
-- reads the flag itself. Last in the file — it re-runs registration.
do
  pcall(vim.api.nvim_del_augroup_by_name, "chezmoi-template.encryption")
  ct.config.encryption.enabled = false
  ct._registered = false
  ct._register()
  local ok, autocmds = pcall(vim.api.nvim_get_autocmds, { group = "chezmoi-template.encryption" })
  eq("_register wires encryption regardless of the flag", ok and #autocmds > 0, true)

  -- and with the flag off that registration stays inert: the callback bails
  -- before touching the buffer, so a managed *.age opens as the raw bytes on disk
  local off = SRC .. "/enc_disabled.age"
  local f = assert(io.open(off, "wb"))
  f:write("CIPHERTEXT")
  f:close()
  fake["decrypt"] = { code = 0, stdout = "must not appear\n" }
  vim.cmd.edit(vim.fn.fnameescape(off))
  local ob = vim.api.nvim_get_current_buf()
  eq("*.age opens raw while encryption is disabled", vim.api.nvim_buf_get_lines(ob, 0, -1, false), { "CIPHERTEXT" })
  vim.api.nvim_buf_delete(ob, { force = true })
  os.remove(off)
end

-- flush coverage stats before exit (`nvim -l` may skip luacov's exit hook)
if os.getenv("COVERAGE") then
  require("luacov.runner").shutdown()
end

if failures > 0 then
  error(failures .. " test case(s) failed")
end
print("all tests passed")
