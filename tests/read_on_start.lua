-- The read state is the voice core's (`read.rs`, migration step 3): a chunk starting reads the earlier unread messages of its thread, never itself; the one flag request
-- goes out when the core says, and a failed one keeps the ids read and is asked again (no batching of the plugin's own).
-- `ZULIP_VOICE_CORE_LIB=... nvim --headless -u NONE -l tests/read_on_start.lua`
vim.opt.rtp:prepend(vim.fn.getcwd())
local api = require("zulip.api")
local sent, answer = {}, "boom"
api.request = function(method, path, params, cb) sent[#sent + 1] = vim.deepcopy(params.messages); vim.schedule(function() cb(answer) end) end
local conv = require("zulip.conversation")
local reads = require("zulip.reads")
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then failures = failures + 1; print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want))) end
end
local buf = vim.api.nvim_create_buf(false, true)
local function msg(id) return { id = id, sender_id = 2, timestamp = id, content = "message number " .. id .. " says something", flags = {} } end
local shown = { messages = { msg(1), msg(2), msg(3) }, unread = { [1] = true, [2] = true, [3] = true }, spans = {} }
conv.shown[buf] = shown
check("a start reads the earlier unread, not itself", reads.started(buf, shown, 3), { 1, 2 })
check("shown read", { shown.unread[1], shown.unread[2], shown.unread[3] }, { nil, nil, true })
check("the cached flags say read", shown.messages[1].flags, { "read" })
check("nothing sent before the core's batch delay", sent, {})
reads.flush()
check("one request with both", sent, { { 1, 2 } })
vim.wait(200, function() return false end, 10)
check("a failed request keeps them read", shown.unread[1], nil)
check("and the core still has them to send", reads.pending, { 1, 2 })
answer = nil
reads.flush()
check("not before the retry delay", #sent, 1)
if failures > 0 then print("FAILED " .. failures); os.exit(1) end
print("read on start ok")
os.exit(0)
