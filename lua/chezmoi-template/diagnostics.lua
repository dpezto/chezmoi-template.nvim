-- Template-error diagnostics: on write, render the buffer through
-- `chezmoi execute-template` and surface failures as vim.diagnostic entries.
local M = {}

local resolve = require("chezmoi-template.resolve")
local ns = vim.api.nvim_create_namespace("chezmoi-template")

-- Parse a chezmoi/text-template error into a diagnostic.
-- Shapes: `template: <name>:12:34: message` and `template: <name>:12: message`
-- (stdin templates report as "default" or "stdin" depending on version).
function M.parse(stderr)
  if not stderr or stderr == "" then
    return nil
  end
  local lnum, col, msg = stderr:match("template:[^:]*:(%d+):(%d+):%s*(.+)")
  if not lnum then
    lnum, msg = stderr:match("template:[^:]*:(%d+):%s*(.+)")
  end
  if not lnum then
    -- No position info: attach to line 1 so the failure is still visible
    return {
      lnum = 0,
      col = 0,
      message = vim.trim(stderr),
      severity = vim.diagnostic.severity.ERROR,
      source = "chezmoi",
    }
  end
  return {
    lnum = tonumber(lnum) - 1,
    col = col and tonumber(col) - 1 or 0,
    message = vim.trim(msg or stderr),
    severity = vim.diagnostic.severity.ERROR,
    source = "chezmoi",
  }
end

-- buf -> number of the latest check, so a slow older render that finishes
-- after a newer one cannot bring back an error the newer one cleared.
local generation = {}

function M.check(buf, file)
  local gen = (generation[buf] or 0) + 1
  generation[buf] = gen
  local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") .. "\n"
  resolve.execute_template(text, function(ret)
    vim.schedule(function()
      if not vim.api.nvim_buf_is_valid(buf) or generation[buf] ~= gen then
        return
      end
      if ret.code == 0 then
        vim.diagnostic.set(ns, buf, {})
      else
        local diag = M.parse(ret.stderr)
          or {
            lnum = 0,
            col = 0,
            message = string.format("chezmoi execute-template exited with code %d", ret.code),
            severity = vim.diagnostic.severity.ERROR,
            source = "chezmoi",
          }
        vim.diagnostic.set(ns, buf, { diag })
      end
    end)
  end, file)
end

function M.setup()
  vim.api.nvim_create_augroup("chezmoi-template.diagnostics", { clear = true })
  -- Every write, not "*.tmpl": decrypted *.tmpl.age buffers, .chezmoiignore
  -- and .chezmoitemplates/ partials are gotmpl too. The filetype check is cheap.
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = "chezmoi-template.diagnostics",
    callback = function(ctx)
      if
        vim.bo[ctx.buf].filetype == "gotmpl" and (resolve.is_managed(ctx.file) or resolve.is_config_template(ctx.file))
      then
        M.check(ctx.buf, ctx.file)
      end
    end,
  })
end

return M
