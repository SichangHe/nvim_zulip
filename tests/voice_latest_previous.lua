-- voice "latest message" reads the newest message; "previous message" then goes to the start of the one before, whatever chunk plays: `nvim --headless -u NONE -l tests/voice_latest_previous.lua`
vim.opt.rtp:prepend(vim.fn.getcwd())
local ok, core = pcall(require, "zulip.core")
if not (ok and pcall(core.lib)) then print("voice_latest_previous skipped (no core library)") os.exit(0) end
local conv, player = require("zulip.conversation"), require("zulip.player")
local api = require("zulip.api")
api.account = { user_id = 1 }
api.request = function() end
local buf = vim.api.nvim_create_buf(false, true)
local msgs = {}
for i = 1, 4 do msgs[i] = { id = i, sender_id = 7, sender_full_name = "x", content = "Message number " .. i .. "." } end
conv.shown[buf] = { messages = msgs, spans = {}, unread = {}, nlines = 0 }
local c = { key = "k" }
local f = 0
local function check(name, ok_) if not ok_ then f = f + 1 print("FAIL " .. name) end end
conv.last_message(buf, c)
check("latest message reads message 4", player.run and player.run.items[1].message.id == 4)
-- at the start of a message; from its middle "previous message" goes to its beginning first (the core's tests)
require("zulip.nav").event("k", "S 4 0")
vim.wait(400)
conv.prev_message(buf, c)
check("previous message reads message 3 from its start", player.run and player.run.items[1].message.id == 3 and player.run.idx == 0)
vim.wait(400)   -- taps within the core's skip debounce (350 ms) only move the target
conv.prev_message(buf, c)
check("and again message 2", player.run and player.run.items[1].message.id == 2)
player.stop()
print(f == 0 and "voice_latest_previous ok" or "failures")
os.exit(f == 0 and 0 or 1)
