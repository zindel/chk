-- Headless tests: nvim --headless -u NONE --cmd 'set rtp+=editor/nvim' -l editor/nvim/test/test_chk.lua [real-cli]
-- The stub filter maps a -> á; the real chk-cli is exercised by the last case when its path is given.
local chk = require("chk")
local here = debug.getinfo(1, "S").source:sub(2):match("(.*)/")
local stub = here .. "/stub-filter.sh"

local failures, passed = {}, 0
local notes = {}
vim.notify = function(msg, level) table.insert(notes, { msg = msg, level = level }) end

local function check(cond, what)
  if cond then passed = passed + 1 else table.insert(failures, what) end
end

local function eq(a, b, what)
  if vim.deep_equal(a, b) then passed = passed + 1 else
    table.insert(failures, what .. "\n   got:  " .. vim.inspect(a) .. "\n   want: " .. vim.inspect(b))
  end
end

local function setup_buf(lines)
  vim.cmd("enew!")
  vim.bo.undolevels = 1000
  vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
  notes = {}
  vim.env.STUB_FAIL = nil
  vim.cmd("let &undolevels = &undolevels") -- start a new undo block: the lines above must not merge with the test's change
end

local function lines() return vim.api.nvim_buf_get_lines(0, 0, -1, false) end
local function undo_seq() return vim.fn.undotree().seq_cur end

--- Selects with real visual mode: `from`/`to` are {row, col0}; `mode` is v, V.
local function select(mode, from, to)
  vim.api.nvim_win_set_cursor(0, from)
  vim.cmd("normal! " .. mode)
  vim.api.nvim_win_set_cursor(0, to)
  vim.cmd("normal! \27")
end

chk.setup({ cmd = { stub }, keys = { visual = "<leader>cd", normal = "<leader>cd" } })

-- 1. charwise, mid-line, multibyte characters before and inside the selection
setup_buf({ "žluťoučký kůň a banán dnes" })
do
  local line = lines()[1]
  local s = line:find("kůň", 1, true)
  local e = line:find("banán", 1, true) + #"banán" - #"n" -- byte column of the last char (n)
  select("v", { 1, s - 1 }, { 1, e - 1 })
  local before = undo_seq()
  chk.filter_marks()
  eq(lines(), { "žluťoučký kůň á bánán dnes" }, "charwise mid-line multibyte")
  eq(undo_seq() - before, 1, "charwise: one undo step")
end

-- 2. a multibyte character as the last selected character: the end mark is its lead byte, the whole character
-- (and not more) belongs to the selection
setup_buf({ "a kůň a banán" })
do
  local e = lines()[1]:find("ň", 1, true) -- lead byte of the 2-byte last char
  select("v", { 1, 0 }, { 1, e - 1 })
  chk.filter_marks()
  eq(lines(), { "á kůň a banán" }, "charwise ending on a multibyte char: the text after it stays untouched")
  setup_buf({ "banán a kůň a" })
  select("v", { 1, 0 }, { 1, 1 })
  chk.filter_marks() -- selects "ba" -> "bá"
  eq(lines(), { "bánán a kůň a" }, "charwise at the start of the line")
end

-- 2b. selection=exclusive: '> is one past the last selected character
setup_buf({ "xa ab" })
do
  vim.o.selection = "exclusive"
  select("v", { 1, 0 }, { 1, 1 })
  chk.filter_marks()
  vim.o.selection = "inclusive"
  eq(lines(), { "xa ab" }, "exclusive selection of one character leaves the next one alone")
end

-- 3. selection to the end of the line, with `$` (includes the line break) across lines
setup_buf({ "první a druhý", "třetí a čtvrtý", "pátý a šestý" })
do
  vim.api.nvim_win_set_cursor(0, { 1, 7 }) -- on the "a" of line 1
  vim.cmd("normal! v$\27") -- to the end of line 1 including the newline
  chk.filter_marks()
  eq(lines(), { "první á druhý", "třetí a čtvrtý", "pátý a šestý" }, "selection to EOL including the newline keeps the line structure")
end
setup_buf({ "první a druhý", "třetí a čtvrtý", "pátý a šestý" })
do
  vim.api.nvim_win_set_cursor(0, { 1, 7 })
  vim.cmd("normal! vj$\27") -- two lines, to the end of line 2 + newline
  chk.filter_marks()
  eq(lines(), { "první á druhý", "třetí á čtvrtý", "pátý a šestý" }, "multi-line charwise selection to EOL")
end
setup_buf({ "kava", "caj" })
do
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  vim.cmd("normal! v$\27") -- last line: no newline to include
  chk.filter_marks()
  eq(lines(), { "kava", "cáj" }, "selection to EOL on the last line")
end

-- 4. text outside the selection is untouched, trailing whitespace and empty lines survive
setup_buf({ "a  ", "", "a b a  " })
do
  select("V", { 1, 0 }, { 3, 0 })
  chk.filter_marks()
  eq(lines(), { "á  ", "", "á b á  " }, "linewise keeps trailing spaces and empty lines")
end
setup_buf({ "a", "a", "a", "a" })
do
  select("V", { 2, 0 }, { 3, 0 })
  chk.filter_marks()
  eq(lines(), { "a", "á", "á", "a" }, "linewise only touches the selected lines")
end

-- 5. error: buffer unchanged, stderr shown, no undo entry
setup_buf({ "kava a caj" })
do
  vim.env.STUB_FAIL = "1"
  local before = undo_seq()
  select("V", { 1, 0 }, { 1, 0 })
  local changed = chk.filter_marks()
  eq(lines(), { "kava a caj" }, "error leaves the buffer unchanged")
  eq(changed, false, "error returns false")
  eq(undo_seq(), before, "error leaves no undo entry")
  check(#notes == 1 and notes[1].msg:find("stub: model missing", 1, true) ~= nil and notes[1].level == vim.log.levels.ERROR,
    "error notifies the stderr text, got " .. vim.inspect(notes))
  vim.env.STUB_FAIL = nil
end

-- 6. unchanged output: no modification, no undo entry
setup_buf({ "xyz xyz" })
do
  local before = undo_seq()
  select("V", { 1, 0 }, { 1, 0 })
  chk.filter_marks()
  eq(undo_seq(), before, "unchanged output creates no undo entry")
end

-- 7. one undo step restores the whole change
setup_buf({ "kava", "a caj", "bez zmeny" })
do
  select("V", { 1, 0 }, { 2, 0 })
  chk.filter_marks()
  eq(lines(), { "kává", "á cáj", "bez zmeny" }, "linewise multi-line")
  vim.cmd("silent undo")
  eq(lines(), { "kava", "a caj", "bez zmeny" }, "a single undo restores all of it")
end

-- 8. paragraph in normal mode
setup_buf({ "uvod", "", "kava a", "caj a", "", "konec a" })
do
  vim.api.nvim_win_set_cursor(0, { 4, 1 })
  chk.paragraph_under_cursor()
  eq(lines(), { "uvod", "", "kává á", "cáj á", "", "konec a" }, "paragraph under the cursor")
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  chk.paragraph_under_cursor()
  check(#notes == 1 and notes[1].msg:find("not in a paragraph", 1, true) ~= nil, "blank line: not in a paragraph")
end

-- 9. blockwise is refused
setup_buf({ "kava", "caja" })
do
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.cmd("execute \"normal! \\<C-v>j\\<Esc>\"")
  chk.filter_marks()
  eq(lines(), { "kava", "caja" }, "blockwise leaves the buffer alone")
  check(#notes == 1 and notes[1].msg:find("blockwise", 1, true) ~= nil, "blockwise notifies")
end

-- 10. the real mappings (visual and normal) through :normal
setup_buf({ "ahoj a kava", "", "dalsi a odstavec" })
do
  vim.cmd("normal 1G0vee\\cd")
  eq(lines()[1], "áhoj á kava", "visual mapping <leader>cd (charwise)")
  vim.cmd("normal 3G\\cd")
  eq(lines()[3], "dálsi á odstávec", "normal mapping <leader>cd (paragraph)")
end

-- 11. a missing filter is reported, the buffer stays
do
  chk.setup({ cmd = { "/nonexistent/chk-cli" } })
  setup_buf({ "kava" })
  select("V", { 1, 0 }, { 1, 0 })
  chk.filter_marks()
  eq(lines(), { "kava" }, "missing executable leaves the buffer")
  check(#notes >= 1 and notes[1].level == vim.log.levels.ERROR, "missing executable is reported")
  chk.setup({ cmd = { stub } })
end

-- 12. grammar: the same machinery through `chk-cli grammar -` (the stub maps e -> é in this mode, a -> á in the other)
setup_buf({ "ahoj e kava", "", "tento text je pekny" })
do
  local log = vim.fn.tempname()
  vim.env.STUB_LOG = log
  vim.cmd("normal 1G0vee\\cg")
  eq(lines()[1], "ahoj é kava", "visual mapping <leader>cg (charwise), grammar mode")
  vim.cmd("normal 3G\\cg")
  eq(lines()[3], "ténto téxt jé pékny", "normal mapping <leader>cg (paragraph), grammar mode")
  eq(vim.fn.readfile(log), { "grammar -", "grammar -" }, "grammar calls `chk-cli grammar -`")
  vim.cmd("normal 1G\\cd")
  eq(vim.fn.readfile(log)[3], "diacritics -", "diacritics still calls `chk-cli diacritics -`")
  vim.env.STUB_LOG = nil
  -- the :ChkGrammar command with a range and without
  setup_buf({ "tento e", "kava" })
  vim.cmd("1ChkGrammar")
  eq(lines(), { "ténto é", "kava" }, ":ChkGrammar with a range")
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  vim.cmd("ChkGrammar")
  eq(lines(), { "ténto é", "kava" }, ":ChkGrammar without a range filters the paragraph (no e in it: unchanged)")
  -- failure leaves the buffer and reports the stderr text
  setup_buf({ "pekny text" })
  vim.env.STUB_FAIL = "1"
  select("V", { 1, 0 }, { 1, 0 })
  eq(chk.filter_marks("grammar"), false, "grammar failure returns false")
  eq(lines(), { "pekny text" }, "grammar failure leaves the buffer")
  check(#notes == 1 and notes[1].msg:find("stub: model missing", 1, true) ~= nil, "grammar failure notifies")
  vim.env.STUB_FAIL = nil
  -- the grammar timeout is its own (long) setting
  check(chk.config.grammar_timeout_ms > chk.config.timeout_ms, "grammar waits longer than diacritics")
end

-- 13. the real chk-cli with the real model (when its path is given)
local real = _G.arg and _G.arg[1]
if real and real ~= "" then
  chk.setup({ cmd = { real } })
  setup_buf({ "Zitra pojedeme na vylet, dekuji.", "Druhy radek zustane." })
  select("V", { 1, 0 }, { 1, 0 })
  chk.filter_marks()
  eq(lines(), { "Zítra pojedeme na výlet, děkuji.", "Druhy radek zustane." }, "real chk-cli: linewise")
  setup_buf({ "Dnes jsme sli na vylet do lesa" })
  local line = lines()[1]
  local s = line:find("vylet", 1, true)
  select("v", { 1, s - 1 }, { 1, s + 3 })
  chk.filter_marks()
  eq(lines(), { "Dnes jsme sli na výlet do lesa" }, "real chk-cli: charwise")
  chk.setup({ cmd = { stub } })
end

if real and real ~= "" and os.getenv("CHK_GRAMMAR_MODEL_TEST") == "1" then
  -- the real grammar filter (a language model: seconds); opt-in because it needs the model and the GPU
  chk.setup({ cmd = { real } })
  setup_buf({ "Zitra pojedu do Brna a videl jsem tam kamarada." })
  select("V", { 1, 0 }, { 1, 0 })
  chk.filter_marks("grammar")
  check(lines()[1]:find("Zítra", 1, true) ~= nil, "real chk-cli grammar: " .. lines()[1])
  chk.setup({ cmd = { stub } })
end

print(string.format("nvim-test: %d checks passed, %d failed", passed, #failures))
for _, f in ipairs(failures) do print("FAIL: " .. f) end
vim.cmd(#failures == 0 and "qa!" or "cquit 1")
