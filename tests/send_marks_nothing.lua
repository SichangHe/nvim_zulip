--- Sending marks nothing read: `nvim --headless -u NONE -l tests/send_marks_nothing.lua`.
--- The human sits on the last line while unread messages arrive; their own message then arrives and the cursor follows the end.
--- Passing the unread messages that way is no reading: no `read` flag goes out until the cursor really moves below them.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local api, conv, voice, player = require("zulip.api"), require("zulip.conversation"), require("zulip.voice"), require("zulip.player")
config.voice.autoplay = false
require("zulip.sidebar").start_events = function() end
vim.notify = function() end
voice.earcon, voice.play_earcon = function() end, function() end
player.read = function() end
api.account = { user_id = 1, site = "https://x.y" }
local flagged = {}
local function msg(i, sender, flags) return { id = i, sender_id = sender, sender_full_name = "P", timestamp = 0, content = "text " .. i, flags = flags or {}, stream_id = 1, subject = "t", type = "stream" } end
local served = { msg(1, 2, { "read" }), msg(2, 2, { "read" }) }
api.request = function(method, path, params, cb)
    if method == "GET" and path == "/messages" then
        vim.schedule(function() cb(nil, { messages = vim.deepcopy(served) }) end)
    else
        if path == "/messages/flags" then vim.list_extend(flagged, params.messages) end
        vim.schedule(function() cb(nil, {}) end)
    end
    return { kill = function() end }
end
local fails = 0
local function ck(name, ok, info) if not ok then fails = fails + 1 print("FAIL " .. name .. ": " .. tostring(info)) end end
local A = { key = "1/t", name = "c > t", stream_id = 1, topic = "t" }
conv.convs[A.key] = A
conv.open(A) vim.wait(200, function() return conv.shown[conv.bufs[A.key]] end, 2)
local buf = conv.bufs[A.key]
local win = vim.fn.bufwinid(buf)
vim.api.nvim_set_current_win(win)
vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(buf), 0 })
vim.wait(50)
conv.flush_read()
flagged = {}
local echo = { content = "my reply", status = "sending", shown = true }
conv.echoes[A.key] = { echo }
conv.draw_echo(buf, A.key)                               -- the send: the text shows as "sending", the cursor follows the end
vim.wait(50)
conv.on_message({ message = msg(3, 2), flags = {} })     -- unread, arrives while the cursor sits on the last line
conv.on_message({ message = msg(4, 2), flags = {} })
conv.on_message({ message = msg(5, 1), flags = {} })     -- the human's own message (a send)
vim.wait(100)
conv.flush_read()
vim.wait(100)
ck("nothing is marked read by a send", #flagged == 0, vim.inspect(flagged))
ck("messages 3 and 4 are still unread", conv.shown[buf].unread[3] and conv.shown[buf].unread[4])
-- the human really moves up and down past message 3: that reads it
vim.api.nvim_win_set_cursor(win, { 1, 0 })
vim.cmd("doautocmd CursorMoved")
vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(buf), 0 })
vim.cmd("doautocmd CursorMoved")
vim.wait(100)
conv.flush_read()
vim.wait(100)
ck("a real move reads what it passed", vim.tbl_contains(flagged, 3), vim.inspect(flagged))
if fails > 0 then print("FAILED " .. fails) os.exit(1) end
print("send_marks_nothing ok")
os.exit(0)
