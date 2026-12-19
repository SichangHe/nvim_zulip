--- Agent keywords (`:ZulipKeywords`): `nvim --headless -u NONE -l tests/keywords.lua`. A stand-in `amh` prints tests/fake/keywords.json (the output of `amh keywords --json`).
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local api, kw = require("zulip.api"), require("zulip.keywords")
local fails = 0
local function ck(name, ok, info) if not ok then fails = fails + 1 print("FAIL " .. name .. ": " .. tostring(info)) end end
local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")
local amh = dir .. "/amh"
vim.fn.writefile({ "#!/bin/sh", '[ "$1 $2" = "keywords --json" ] || exit 2', "cat '" .. vim.fn.getcwd() .. "/tests/fake/keywords.json'" }, amh)
vim.fn.setfperm(amh, "rwx------")
config.amh_cmd = amh
api.account = { user_id = 1, site = "https://x.y", role = 400 }

local got, err
kw.load(function(l, e) got, err = l, e end)
vim.wait(5000, function() return got ~= nil or err ~= nil end, 10)
ck("list loaded", got and #got == 5, err)
local ids = vim.tbl_map(function(r) return r.id end, got or {})
ck("rows in order", table.concat(ids, ",") == "interrupt,status,replace,terminate,for_manager", table.concat(ids, ","))
local by = {}
for _, r in ipairs(got or {}) do by[r.id] = r end

-- spellings and messages
ck("first English", kw.spelling(by.status, "en") == "report agent status", kw.spelling(by.status, "en"))
ck("first Chinese", kw.spelling(by.status, "zh") == "汇报智能体状态", kw.spelling(by.status, "zh"))
ck("replace with", kw.compose(by.replace, "en", "codex  gpt-5 high", "again") == "replace this agent with codex gpt-5 high\nagain", kw.compose(by.replace, "en", "codex  gpt-5 high", "again"))
ck("replace 用", kw.compose(by.replace, "zh", "opus") == "替换此智能体 用 opus", kw.compose(by.replace, "zh", "opus"))
ck("no with for others", kw.compose(by.terminate, "en", "x") == "terminate this agent", kw.compose(by.terminate, "en", "x"))

-- help text in both languages
local en = table.concat(kw.help_lines(got, "en"), "\n")
for _, r in ipairs(got) do ck("help en has " .. r.id, en:find(kw.spelling(r, "en"), 1, true) and en:find(r.does, 1, true), en) end
local zh = table.concat(kw.help_lines(got, "zh"), "\n")
ck("help zh title", zh:find("智能体指令", 1, true), zh)
for _, r in ipairs(got) do ck("help zh has " .. r.id, zh:find(kw.spelling(r, "zh"), 1, true) and zh:find(r.does_zh, 1, true), zh) end

-- :ZulipKeywords opens the help; <CR> on a keyword starts a reply in the open conversation
require("zulip").setup({ update = { auto = false }, notify = { enabled = false } })
local conv = require("zulip.conversation")
conv.current = { key = "1/t", name = "c > t", stream_id = 1, topic = "t" }
vim.cmd("ZulipKeywords")
vim.wait(2000, function() return kw.buf and vim.api.nvim_buf_is_valid(kw.buf) end, 10)
local lines = vim.api.nvim_buf_get_lines(kw.buf, 0, -1, false)
ck(":ZulipKeywords lists them", table.concat(lines, "\n"):find("terminate this agent", 1, true), table.concat(lines, "\n"))
for i, l in ipairs(lines) do if l:find("**terminate this agent**", 1, true) then vim.api.nvim_win_set_cursor(0, { i, 0 }) end end
vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
local compose = conv.composes["1/t"]
ck("compose opened", compose and vim.api.nvim_buf_is_valid(compose))
ck("keyword on the first line", compose and vim.api.nvim_buf_get_lines(compose, 0, 1, false)[1] == "terminate this agent", compose and vim.api.nvim_buf_get_lines(compose, 0, -1, false))

-- amh missing: says so; a guest: nothing at all
kw.cache = nil
config.amh_cmd = dir .. "/no-such-amh"
local miss, why
kw.load(function(l, e) miss, why = l, e end)
ck("amh missing", miss == nil and why and why:find("not on PATH"), why)
ck("missing is explained", table.concat(kw.help_lines(nil, "en", why), "\n"):find("not available", 1, true))
api.account.role = 600
config.amh_cmd = amh
local g
kw.load(function(l) g = l end)
ck("a guest gets none", g and #g == 0, vim.inspect(g))
kw.buf = nil
vim.cmd("ZulipKeywords")
vim.wait(300, function() return kw.buf ~= nil end, 10)
ck("a guest sees no help window", kw.buf == nil)

print(fails == 0 and "keywords ok" or ("keywords: " .. fails .. " failed"))
vim.cmd(fails == 0 and "qa!" or "cq")
