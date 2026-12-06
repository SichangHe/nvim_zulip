-- player.read prepares only the first message before Play, the rest one per loop turn: `nvim --headless -u NONE -l tests/lazy_items.lua`
vim.opt.rtp:prepend(vim.fn.getcwd())
local ok, core = pcall(require, "zulip.core")
if not (ok and pcall(core.lib)) then print("lazy_items skipped (no core library)") os.exit(0) end
local player = require("zulip.player")
local buf = vim.api.nvim_create_buf(false, true)
local msgs = {}
for i = 1, 4 do msgs[i] = { id = i, sender_full_name = "x", content = "Message number " .. i .. "." } end
player.read(buf, "k", msgs, 0)
local run = player.run
local f = 0
local function check(name, ok_) if not ok_ then f = f + 1 print("FAIL " .. name) end end
check("only the first message prepared before Play", run and #run.items == 1)
vim.wait(2000, function() return #run.items == 4 end)
check("the rest follow", #run.items == 4)
player.stop()
print(f == 0 and "lazy_items ok" or "failures")
os.exit(f == 0 and 0 or 1)
