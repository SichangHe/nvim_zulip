-- Taps in quick succession move the skip target; only the last one plays, after the core's debounce from the LAST tap (review 2026-12-12: each tap had
-- its own timer, so taps at 0/200/400 ms loaded the target at 550 ms): `nvim --headless -u NONE -l tests/skip_debounce.lua`.
vim.opt.rtp:prepend(vim.fn.getcwd())
local ok, core = pcall(require, "zulip.core")
if not (ok and pcall(core.lib)) then print("skip_debounce skipped (no core library)") os.exit(0) end
local conv, player, api = require("zulip.conversation"), require("zulip.player"), require("zulip.api")
api.account = { user_id = 1 }
api.request = function() end
local buf = vim.api.nvim_create_buf(false, true)
local msgs = {}
for i = 1, 6 do msgs[i] = { id = i, sender_id = 7, sender_full_name = "x", content = "Message number " .. i .. "." } end
conv.shown[buf] = { messages = msgs, spans = {}, unread = {}, nlines = 0 }
conv.bufs["k"] = buf
local reads = {}
player.read = function(_, _, messages) reads[#reads + 1] = { id = messages[1].id, at = vim.uv.now() } end
local c = { key = "k" }
local f = 0
local function check(name, ok_, info) if not ok_ then f = f + 1 print("FAIL " .. name .. " " .. vim.inspect(info)) end end
conv.last_message(buf, c)   -- message 6
local t0 = vim.uv.now()
conv.prev_message(buf, c)   -- plays 5 at once
vim.wait(200)
conv.prev_message(buf, c)   -- target 4
vim.wait(200)
conv.prev_message(buf, c)   -- target 3, the debounce restarts
vim.wait(200, function() return false end)
check("nothing loads while the taps go on (600 ms after the first)", #reads == 2, reads)
vim.wait(400)
check("the last target plays once, 350 ms after the last tap", #reads == 3 and reads[3].id == 3 and reads[3].at - t0 >= 700, reads)
vim.wait(500)
check("and only once", #reads == 3, reads)
print(f == 0 and "skip_debounce ok" or "failures")
os.exit(f == 0 and 0 or 1)
