--- The core library is kept under a name of its content: `nvim --headless -u NONE -l tests/core_hash.lua`.
--- Two releases of the same ABI are two files, so a running process can load the new one beside the old (a C library cannot be unloaded).
local bin = vim.fn.tempname()
vim.fn.mkdir(bin, "p")
vim.env.XDG_DATA_HOME = vim.fn.tempname()
vim.env.PATH = bin .. ":" .. vim.env.PATH
local asset = vim.fn.tempname()
-- a fake curl: copies $FAKE_ASSET to the -o file
vim.fn.writefile({ "#!/bin/sh", 'while [ $# -gt 0 ]; do [ "$1" = -o ] && out="$2"; shift; done', 'cp "$FAKE_ASSET" "$out"' }, bin .. "/curl")
vim.fn.system({ "chmod", "+x", bin .. "/curl" })
vim.opt.rtp:prepend(vim.fn.getcwd())
local core = require("zulip.core")
local fails = 0
local function ck(name, ok, info) if not ok then fails = fails + 1 print("FAIL " .. name .. ": " .. tostring(info)) end end
local function release(content) vim.fn.writefile({ content }, asset) vim.env.FAKE_ASSET = asset end
release("core one")
ck("first download", core.download() == nil)
local first = core.current_path()
ck("named by content", first and first:match("abi%d+%-%x+%-") ~= nil, first)
core.loaded_path = first
ck("nothing newer yet", core.changed() == false)
release("core two, same ABI")
ck("second download", core.download() == nil)
local second = core.current_path()
ck("a different file beside the first", second ~= first and vim.uv.fs_stat(first) ~= nil and vim.uv.fs_stat(second) ~= nil, second)
ck("the loaded one is out of date", core.changed() == true)
release("core two, same ABI")
core.download()
ck("same content, same file", core.current_path() == second)
local done
release("core three")
core.download(function(err, changed) done = { err, changed } end)
vim.wait(5000, function() return done end, 20)
ck("background download reports a change", done and done[1] == nil and done[2] == true, vim.inspect(done))
-- 🧑 2026-12-20 the picker (:ZulipVoiceCore): an earlier core, once picked, stays in use through newer downloads; "newest" follows updates again
local third = core.current_path()
local vs = core.versions()
ck("every kept core listed, the newest marked", #vs == 3 and vim.iter(vs):any(function(v) return v.newest and v.path == third end), vim.inspect(vs))
core.pin(first)
ck("the picked core is used", core.current_path() == first)
release("core four")
ck("a newer download", core.download() == nil)
ck("the picked core stays", core.current_path() == first)
ck("listed as pinned", vim.iter(core.versions()):any(function(v) return v.pinned and v.path == first end))
core.pin(nil)
ck("newest again", core.current_path() ~= first and core.current_path() ~= third, core.current_path())
if fails > 0 then print(fails .. " failure(s)") vim.cmd("cquit 1") end
print("core hash ok")
vim.cmd("qa!")
