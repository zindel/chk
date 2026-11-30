-- chk.nvim: restore Czech diacritics (`chk-cli diacritics -`, docs/PLAN.md §12 Phase 2) or fix grammar
-- (`chk-cli grammar -`, Phase 3) in the selection or the paragraph by filtering it through chk-cli.
-- Needs Neovim >= 0.9.
--
--   require("chk").setup({
--     cmd  = nil,                      -- argv prefix; default: "chk-cli" on $PATH, else the helper of ~/Applications/chk.app
--     keys = { visual = "<leader>cd",  -- visual mode: v and V; blockwise is not supported
--              normal = "<leader>cd",  -- normal mode: the paragraph under the cursor (`ip`)
--              visual_grammar = "<leader>cg", normal_grammar = "<leader>cg" },  -- the same for grammar
--     timeout_ms = 60000,              -- diacritics
--     grammar_timeout_ms = 300000,     -- grammar: a language model, seconds per paragraph (Neovim waits; no progress)
--   })
--
-- The filter gets the text on stdin and must write the result to stdout; on a non-zero exit the buffer stays
-- as it is and the stderr message is shown. An unchanged result does not touch the buffer (no undo entry).

local M = {}

M.config = {
  cmd = nil,
  keys = { visual = "<leader>cd", normal = "<leader>cd", visual_grammar = "<leader>cg", normal_grammar = "<leader>cg" },
  timeout_ms = 60000,
  grammar_timeout_ms = 300000,
}

local function notify(msg, level)
  vim.notify("chk: " .. msg, level or vim.log.levels.INFO)
end

--- argv prefix of the filter; `<mode> -` is appended (mode: diacritics | grammar).
function M.resolve_cmd()
  local cmd = M.config.cmd
  if cmd ~= nil then
    return type(cmd) == "table" and vim.deepcopy(cmd) or { cmd }
  end
  if vim.fn.executable("chk-cli") == 1 then
    return { "chk-cli" }
  end
  local helper = vim.fn.expand("~/Applications/chk.app/Contents/Helpers/chk-cli")
  if vim.fn.executable(helper) == 1 then
    return { helper }
  end
  return nil
end

--- Runs the filter. Returns output, nil on success; nil, message on failure.
function M.run_filter(text, mode)
  mode = mode or "diacritics"
  local timeout_ms = mode == "grammar" and M.config.grammar_timeout_ms or M.config.timeout_ms
  local argv = M.resolve_cmd()
  if not argv then
    return nil, "chk-cli not found (put it on $PATH or run `make install-app`)"
  end
  vim.list_extend(argv, { mode, "-" })
  local out, err = {}, {}
  local ok, job = pcall(vim.fn.jobstart, argv, {
    stdin = "pipe",
    stdout_buffered = true,
    stderr_buffered = true,
    on_stdout = function(_, data) out = data end,
    on_stderr = function(_, data) err = data end,
  })
  if not ok or job <= 0 then
    return nil, "cannot start " .. argv[1]
  end
  vim.fn.chansend(job, text)
  vim.fn.chanclose(job, "stdin")
  local code = vim.fn.jobwait({ job }, timeout_ms)[1]
  if code == -1 then
    vim.fn.jobstop(job)
    return nil, "timed out after " .. timeout_ms .. " ms"
  end
  if code ~= 0 then
    local msg = vim.trim(table.concat(err, "\n"))
    return nil, msg ~= "" and msg or ("exit status " .. tostring(code))
  end
  return table.concat(out, "\n"), nil
end

local function split_lines(s)
  return vim.split(s, "\n", { plain = true })
end

--- Filters lines first..last (1-based, inclusive) as whole lines.
function M.filter_lines(first, last, mode)
  local lines = vim.api.nvim_buf_get_lines(0, first - 1, last, false)
  local text = table.concat(lines, "\n")
  local result, err = M.run_filter(text, mode)
  if not result then
    notify(err, vim.log.levels.ERROR)
    return false
  end
  if result == text then
    return false
  end
  vim.api.nvim_buf_set_lines(0, first - 1, last, false, split_lines(result))
  return true
end

local function utf8_len(byte)
  if byte >= 0xF0 then return 4 elseif byte >= 0xE0 then return 3 elseif byte >= 0xC0 then return 2 end
  return 1
end

--- Filters a characterwise range. Rows are 1-based, columns are 1-based byte columns of the first and the last
--- selected character (as in the '< and '> marks); `last_col` may be v:maxcol or past the line, which includes
--- the line break (`v$`).
function M.filter_chars(srow, scol, erow, ecol, mode)
  local buf = 0
  local eline = vim.api.nvim_buf_get_lines(buf, erow - 1, erow, false)[1] or ""
  local s_row, s_col = srow - 1, scol - 1
  local e_row, e_col
  if ecol > #eline then
    -- the selection includes the line break (or the line is empty)
    if erow < vim.api.nvim_buf_line_count(buf) then
      e_row, e_col = erow, 0
    else
      e_row, e_col = erow - 1, #eline
    end
  elseif vim.o.selection == "exclusive" then
    -- '> is one past the last selected character
    e_row, e_col = erow - 1, ecol - 1
  else
    e_row, e_col = erow - 1, ecol - 1 + utf8_len(eline:byte(ecol))
  end
  local text = table.concat(vim.api.nvim_buf_get_text(buf, s_row, s_col, e_row, e_col, {}), "\n")
  local result, err = M.run_filter(text, mode)
  if not result then
    notify(err, vim.log.levels.ERROR)
    return false
  end
  if result == text then
    return false
  end
  vim.api.nvim_buf_set_text(buf, s_row, s_col, e_row, e_col, split_lines(result))
  return true
end

--- Filters what the '< and '> marks and the last visual mode describe.
function M.filter_marks(mode)
  local vmode = vim.fn.visualmode()
  local s, e = vim.fn.getpos("'<"), vim.fn.getpos("'>")
  if vmode == "\22" then
    notify("blockwise selections are not supported; use v or V", vim.log.levels.WARN)
    return false
  end
  if vmode == "V" then
    return M.filter_lines(s[2], e[2], mode)
  end
  return M.filter_chars(s[2], s[3], e[2], e[3], mode)
end

--- The paragraph (non-blank lines) around `lnum`, or nil on a blank line.
function M.paragraph(lnum)
  local last = vim.api.nvim_buf_line_count(0)
  local function blank(n) return vim.fn.getline(n):match("^%s*$") ~= nil end
  if blank(lnum) then
    return nil
  end
  local first, stop = lnum, lnum
  while first > 1 and not blank(first - 1) do first = first - 1 end
  while stop < last and not blank(stop + 1) do stop = stop + 1 end
  return first, stop
end

--- Normal mode mapping: the paragraph under the cursor.
function M.paragraph_under_cursor(mode)
  local first, last = M.paragraph(vim.fn.line("."))
  if not first then
    notify("the cursor is not in a paragraph")
    return false
  end
  return M.filter_lines(first, last, mode)
end

function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", M.config, opts or {})
  local keys = M.config.keys or {}
  -- one mapping per mode of the filter (`mode` nil: diacritics) and per kind of text; <Esc> leaves visual mode, which sets
  -- the marks and visualmode()
  for _, m in ipairs({ { nil, "", "restore diacritics in" }, { "grammar", "_grammar", "fix grammar in" } }) do
    local mode, suffix, what = m[1], m[2], m[3]
    local arg = mode and ("'" .. mode .. "'") or ""
    if keys["visual" .. suffix] then
      vim.keymap.set("x", keys["visual" .. suffix], "<Esc><Cmd>lua require('chk').filter_marks(" .. arg .. ")<CR>", { desc = "chk: " .. what .. " the selection" })
    end
    if keys["normal" .. suffix] then
      vim.keymap.set("n", keys["normal" .. suffix], function() return M.paragraph_under_cursor(mode) end, { desc = "chk: " .. what .. " the paragraph" })
    end
  end
  vim.api.nvim_create_user_command("ChkDiacritics", function(c)
    if c.range > 0 then
      M.filter_lines(c.line1, c.line2)
    else
      M.paragraph_under_cursor()
    end
  end, { range = true, desc = "chk: restore diacritics in the range or the paragraph" })
  vim.api.nvim_create_user_command("ChkGrammar", function(c)
    if c.range > 0 then
      M.filter_lines(c.line1, c.line2, "grammar")
    else
      M.paragraph_under_cursor("grammar")
    end
  end, { range = true, desc = "chk: fix grammar in the range or the paragraph" })
end

return M
