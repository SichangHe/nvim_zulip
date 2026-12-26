--- A message is posted at most once: `nvim --headless -u NONE -l tests/send_once.lua`.
--- A success leaves nothing in the outbox; a post with an unknown outcome (timeout) is not restored into the box and is looked for on the server before any new post;
--- a stale outbox entry already on the server posts nothing.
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
local posts, server, mode = 0, {}, "ok"
api.request = function(method, path, params, cb)
    local job = { kill = function() end, started_at = vim.uv.now() }
    if method == "POST" and path == "/messages" then
        posts = posts + 1
        if params.content == "restart me" then
            assert(params.to == 1 and params.topic == "t")
        end
        if mode == "ok" then
            server[#server + 1] = { id = 100 + posts, sender_id = 1, content = params.content, timestamp = os.time(), flags = { "read" } }
            vim.schedule(function() cb(nil, { id = 100 + posts }) end)
        elseif mode == "timeout" then   -- it arrived, the answer did not
            server[#server + 1] = { id = 100 + posts, sender_id = 1, content = params.content, timestamp = os.time(), flags = { "read" } }
            vim.schedule(function() cb("timed out") end)
        end
    elseif method == "GET" and path == "/messages" then
        vim.schedule(function() cb(nil, { messages = vim.deepcopy(server) }) end)
    else vim.schedule(function() cb(nil, {}) end) end
    return job
end
local fails = 0
local function ck(name, ok, info) if not ok then fails = fails + 1 print("FAIL " .. name .. ": " .. tostring(info)) end end
local A = { key = "1/t", name = "c > 1", stream_id = 1, topic = "t" }
conv.convs[A.key] = A
conv.open(A) vim.wait(100, function() return conv.shown[conv.bufs[A.key]] end, 2)
local function send(text)
    conv.compose(A)
    vim.api.nvim_buf_set_lines(vim.api.nvim_get_current_buf(), 0, -1, false, { text })
    vim.cmd("write")
end
-- success: posted once, nothing in the outbox
send("first message") vim.wait(300, function() return posts >= 1 end, 5) vim.wait(100)
ck("posted once", posts == 1, posts)
ck("outbox empty after a success", conv.outbox_count() == 0, conv.outbox_count())
-- timeout: the post arrived but the answer did not
mode = "timeout"
send("second message") vim.wait(300, function() return posts >= 2 end, 5) vim.wait(100)
ck("unknown outcome goes to the outbox", conv.outbox_count() == 1, conv.outbox_count())
local back = conv.composes[A.key]
ck("the text is not put back into a compose box", not (back and vim.api.nvim_buf_is_valid(back) and table.concat(vim.api.nvim_buf_get_lines(back, 0, -1, false), "") ~= ""))
local before = posts
conv.outbox_flush() vim.wait(500, function() return conv.outbox_count() == 0 end, 5)
ck("the retry checked the server and posted nothing", posts == before, posts - before)
ck("the outbox is emptied once the message is found", conv.outbox_count() == 0, conv.outbox_count())
local function restart_during_send(text)
    local previous = posts
    mode = "in-flight"
    send(text)
    vim.wait(300, function() return posts > previous end, 5)
    require("zulip.outbox").shutdown()
    package.loaded["zulip.outbox"] = nil
    mode = "ok"
end
restart_during_send("restart me")
ck("in-flight reply survives restart", conv.outbox_count() == 1, conv.outbox_count())
before = posts
conv.outbox_flush()
vim.wait(17000, function() return conv.outbox_count() == 0 end, 20)
ck("recovered reply sent once", posts == before + 1 and server[#server].content == "restart me", posts - before)
ck("recovered outbox drained", conv.outbox_count() == 0, conv.outbox_count())
restart_during_send("slow acceptance")
before = posts
vim.defer_fn(function()
    server[#server + 1] = { id = 400, sender_id = 1, content = "slow acceptance", timestamp = os.time(), flags = { "read" } }
end, 100)
conv.outbox_flush()
vim.wait(17000, function() return conv.outbox_count() == 0 end, 20)
ck("restart while accepted late does not repost", posts == before and conv.outbox_count() == 0, posts - before)
-- a stale entry (an earlier run) for a message the server has: nothing posted
server[#server + 1] = { id = 500, sender_id = 1, content = "stale one", timestamp = os.time(), flags = { "read" } }
-- an entry saved by an earlier run (the core's record: id, key, voice, sent_ms, attempt, text), twice with the same id: restored once
local rec = table.concat({ "old-1", "s:1:t", "0", tostring((os.time() - 30) * 1000), "1", "stale one" }, "\31")
local f = io.open(vim.fs.joinpath(vim.fn.stdpath("state"), "zulip_outbox3.txt"), "w") f:write(rec .. "\29" .. rec) f:close()
package.loaded["zulip.outbox"] = nil
ck("a duplicate entry is not added", conv.outbox_count() == 1, conv.outbox_count())
before = posts
conv.outbox_flush() vim.wait(500, function() return conv.outbox_count() == 0 end, 5)
ck("a stale outbox entry already on the server posts nothing", posts == before and conv.outbox_count() == 0, posts - before)
if fails > 0 then print(fails .. " failure(s)") vim.cmd("cquit 1") end
print("send once ok")
vim.cmd("qa!")
