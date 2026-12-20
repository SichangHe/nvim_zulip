--- A message replaced by deleting it (amh): `nvim --headless -u NONE -l tests/amh_replace.lua`.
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
local served = {}
local function msg(i, text) return { id = i, sender_id = 2, sender_full_name = "P", timestamp = 0, content = text or ("text " .. i), flags = { "read" } } end
for i = 1, 40 do served[i] = msg(i) end
served[25].content = "Distinctive words about vanished deletions here"   -- section 5: no other deleted message is like it
api.request = function(method, path, params, cb)
    if method == "GET" and path == "/messages" then
        vim.schedule(function() cb(nil, { messages = vim.deepcopy(served) }) end)   -- the server still lists everything: a load must filter the deleted
    else vim.schedule(function() cb(nil, {}) end) end
    return { kill = function() end }
end
local fails = 0
local function ck(name, ok, info) if not ok then fails = fails + 1 print("FAIL " .. name .. ": " .. tostring(info)) end end
local A = { key = "1/t", name = "c > 1", stream_id = 1, topic = "t" }
local B = { key = "2/t", name = "c > 2", stream_id = 2, topic = "t" }
conv.convs[A.key], conv.convs[B.key] = A, B
conv.open(A) vim.wait(200, function() return conv.shown[conv.bufs[A.key]] end, 2)
local buf = conv.bufs[A.key]
local function text() return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") end
local win = vim.fn.bufwinid(buf)
vim.api.nvim_set_current_win(win)
vim.api.nvim_win_set_cursor(win, { 150, 0 })
vim.fn.winrestview({ topline = 140, lnum = 150 })
local function view() local v = vim.api.nvim_win_call(win, vim.fn.winsaveview) return { v.lnum, v.topline } end
-- 1. delete while shown (an old one, above the cursor): gone, the view stays on the same message
local line_of = function(id) for i, l in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do if l == "text " .. id then return i end end end
local at = line_of(37)
conv.on_delete({ 5 })
ck("deleted message gone from the buffer", not text():find("text 5\n", 1, true))
ck("deleted message gone from the cache", #conv.shown[buf].messages == 39)
ck("the cursor stays on the same message", line_of(37) and vim.api.nvim_win_get_cursor(win)[1] == line_of(37) - (at - 150), vim.inspect({ vim.api.nvim_win_get_cursor(win), line_of(37), at }))
-- the multi-id form
conv.on_delete({ 6, 7 })
ck("several ids", not text():find("text 6\n", 1, true) and not text():find("text 7\n", 1, true) and #conv.shown[buf].messages == 37)
-- 4. a reload never brings it back
conv.load(A) vim.wait(300, function() return false end, 5)
ck("a full load does not resurrect", not text():find("text 5\n", 1, true) and #conv.shown[buf].messages == 37, #conv.shown[buf].messages)
-- 2. delete while being read: its speech stops
local stopped = false
local real_stop = player.stop
player.stop = function() stopped = true player.run = nil end
player.run = { buf = buf, items = { { message = { id = 30 } } }, i = 1 }
conv.on_delete({ 30 })
ck("the reading of a deleted message stops", stopped)
player.stop = real_stop
-- 2b. a message replaced while being read (deleted, then the same sender posts the new text): the voice core decides (it needs a library with `vs_replaces`:
-- `ZULIP_VOICE_CORE_LIB=path/to/libvoice_core.so`); the new one is read from the chunk reached, and without one the reading goes on after 4 s
local reads = {}
player.read = function(_, _, messages, idx) reads[#reads + 1] = { id = messages[1].id, n = #messages, idx = idx } end
player.stop = function() player.run = nil end
conv.current = A
player.run = { buf = buf, items = { { message = { id = 31, sender_id = 2 } } }, i = 1, idx = 2 }
conv.on_delete({ 31 })
ck("the core waits for a replacement, nothing is read", #reads == 0 and player.run == nil, vim.inspect(reads))
conv.on_message({ message = { id = 41, sender_id = 2, sender_full_name = "P", timestamp = 0, content = ("Sentence number one is here. "):rep(40) .. "More.", stream_id = 1, subject = "t", type = "stream", flags = {} } })
ck("the replacement is read from the chunk reached", #reads == 1 and reads[1].id == 41 and reads[1].idx == 2, vim.inspect(reads))
-- no replacement: the reading goes on with what comes after the deleted message
reads = {}
require("zulip.nav").messages(A.key, conv.shown[buf])
require("zulip.nav").event(A.key, "S 32 0")   -- the core's position: reading message 32
player.run = { buf = buf, items = { { message = { id = 32, sender_id = 3 } } }, i = 1, idx = 0 }
conv.on_delete({ 32 })
vim.wait(2000, function() return #reads > 0 end, 10)
ck("it does not go on before 4 s", #reads == 0, vim.inspect(reads))
vim.wait(4000, function() return #reads > 0 end, 10)
ck("without a replacement the reading goes on with the next message", #reads == 1 and reads[1].id > 32 and reads[1].idx == 0, vim.inspect(reads))
-- a message of another sender is not the replacement
reads = {}
player.run = { buf = buf, items = { { message = { id = 34, sender_id = 4 } } }, i = 1, idx = 1 }
conv.on_delete({ 34 })
conv.on_message({ message = { id = 42, sender_id = 9, sender_full_name = "Q", timestamp = 0, content = "other", stream_id = 1, subject = "t", type = "stream", flags = {} } })
ck("another sender does not replace it", #reads == 0, vim.inspect(reads))
player.read, player.stop = function() end, real_stop
-- 3. an edit replaces the text, a topic move removes it
conv.on_update({ message_id = 20, content = "edited twenty", flags = {} })
ck("an edit replaces the text", text():find("edited twenty", 1, true) and not text():find("text 20\n", 1, true))
ck("an edit of a message elsewhere changes nothing", conv.on_update({ message_id = 9999, content = "x" }) == false)
ck("a flag-only update is ignored", conv.on_update({ message_id = 21, flags = { "read" } }) == false and text():find("text 21", 1, true))
ck("a move to another topic removes it from this one", conv.on_update({ message_id = 22, subject = "new", orig_subject = "t", stream_id = 1 }) == true and not text():find("text 22\n", 1, true))
-- 4. an event for a conversation that is not open: nothing breaks, and its load stays filtered
conv.on_delete({ 12345 })
conv.on_update({ message_id = 12345, content = "elsewhere" })
ck("events for unknown messages do nothing", #conv.shown[buf].messages == 34, #conv.shown[buf].messages)
-- 5. a deletion missed while the event queue was lost (the web's `replacedDuringDropIsNotReplayed`): a reload finds the read message gone (the core's `reads::reload`)
-- and its repost counts read, so it is not read again
served = vim.tbl_filter(function(m) return m.id ~= 25 end, served)
local repost = msg(43, "Distinctive words about vanished deletions here") repost.flags = {}
served[#served + 1] = repost
conv.load(A) vim.wait(500, function() return vim.iter(conv.shown[buf].messages):find(function(m) return m.id == 43 end) ~= nil end, 5)
ck("a message gone from the server leaves the buffer", not vim.iter(conv.shown[buf].messages):find(function(m) return m.id == 25 end))
ck("its repost is shown read", vim.iter(conv.shown[buf].messages):find(function(m) return m.id == 43 end) and not conv.shown[buf].unread[43], vim.inspect(conv.shown[buf].unread))
-- the event types are subscribed
local src = table.concat(vim.fn.readfile("lua/zulip/events.lua"), "\n")
ck("queue subscribes to delete_message and update_message", src:find("delete_message", 1, true) and src:find('"update_message"', 1, true))
if fails > 0 then print(fails .. " failure(s)") vim.cmd("cquit 1") end
print("amh replace ok")
vim.cmd("qa!")
