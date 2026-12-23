-- One switch order, the core's: "switch next" goes to the top of the list (the sidebar's order) that is not the current thread, the thread the core warms first.
-- And Warm renders the first chunks of those threads' first unread messages. `ZULIP_VOICE_CORE_LIB=path/to/libvoice_core.so nvim --headless -u NONE -l tests/warm_order.lua`
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local voice = require("zulip.voice")
local hf = require("zulip.handsfree")
local conv = require("zulip.conversation")
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then failures = failures + 1; print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want))) end
end
vim.notify = function() end
config.voice.local_stt = { vim.fn.getcwd() .. "/tests/fake/wstt" }
vim.env.WSTT_FAKE_SCRIPT, vim.env.WSTT_FAKE_ARGS, vim.env.WSTT_FAKE_FINAL = vim.fn.tempname(), vim.fn.tempname(), ""
vim.fn.writefile({}, vim.env.WSTT_FAKE_SCRIPT)
local said, chunks, opened = {}, {}, {}
voice.warm_say = function(texts) vim.list_extend(said, texts) end
voice.warm_chunks = function(message) chunks[#chunks + 1] = message.id end
conv.open = function(row) opened[#opened + 1] = row.key end
local rows = {}
for _, n in ipairs({ "alpha", "beta", "gamma", "delta" }) do rows[#rows + 1] = { key = n, name = n == "alpha" and "agents > alpha" or n } end -- the channel is not said
require("zulip.sidebar").rows = rows
local api = require("zulip.api")
api.account = api.account or { user_id = 7 }
api.account.user_id = 7
local function cache(key, messages, unread)
    local buf = vim.api.nvim_create_buf(false, true)
    conv.bufs[key] = buf
    conv.shown[buf] = { messages = messages, unread = unread, spans = {} }
end
cache("alpha", { { id = 11, sender_id = 9, content = "first" }, { id = 12, sender_id = 9, content = "second" } }, { [11] = true, [12] = true })
cache("beta", { { id = 21, sender_id = 7, content = "mine" }, { id = 22, sender_id = 9, content = "theirs" } }, { [21] = true, [22] = true })
conv.current = { key = "beta", name = "beta", n_unread = 0 }
hf.toggle({ compose = function() end, step = function() end })
vim.wait(8000, function() return hf.on end, 20)
vim.wait(600, function() return false end)   -- the poll sees beta
conv.current = { key = "gamma", name = "gamma", n_unread = 0 }
vim.wait(1500, function() return #chunks > 0 end, 20)
-- first the top of the list; a core that knows the thread shown at start (beta, `here`, zulip-voice 2026-12-19) warms the thread left after it
check("warm renders 'Now on' of the top of the list that is not gamma", { said[1] }, { "Now on alpha" })
check("warm renders the first chunks of the first unread message from others", { chunks[1] }, { 11 })
local first = #said
conv.current = { key = "delta", name = "delta", n_unread = 0 }
vim.wait(1500, function() return #said > first end, 20)
check("then the top and the thread left", vim.list_slice(said, first + 1), { "Now on alpha", "Now on gamma" })
-- "switch next" from gamma (the old order would pick delta, the one after it): the same thread the core warmed first
conv.current = { key = "gamma", name = "gamma", n_unread = 0 }
vim.wait(600, function() return false end)
local clock, L = 1000000, voice.listener
local real_now = vim.uv.now
vim.uv.now = function() return clock end
vim.wait(8000, function() return voice.listener ~= nil and voice.listener.partial ~= nil end, 20)
L = voice.listener
clock = clock + 10000; hf.kws("TORNADO", L.tracker, clock / 1000); vim.wait(200, function() return false end)
clock = clock + 1500; L.partial("Switch next.")
clock = clock + 1500; L.partial("Switch next.")
vim.wait(1500, function() return #opened > 0 end, 20)
vim.uv.now = real_now
check("switch next goes to the thread the core named", opened, { "alpha" })
hf.shutdown()
-- every child (the fake speech engine) ends before Neovim does: a write still pending to its stdin is flushed during the exit, after Neovim gave SIGPIPE back
-- its default action, and the run died of it (exit 141 after "ok warm_order"; tests/all.sh under load, 2026-12-18), as in tests/loading_sound.lua
local me = vim.fn.getpid()
vim.wait(5000, function()
    local left = vim.api.nvim_get_proc_children(me)
    for _, pid in ipairs(left) do pcall(vim.uv.kill, pid, 15) end
    return #left == 0
end, 20)
print(failures == 0 and "ok warm_order" or ("FAILED " .. failures))
os.exit(failures == 0 and 0 or 1)
