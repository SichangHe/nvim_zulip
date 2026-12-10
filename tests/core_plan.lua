--- Which message plays next, speech batches and flag batching come from the voice core: `nvim --headless -u NONE -l tests/core_plan.lua`.
--- Run with the library of the release or `ZULIP_VOICE_CORE_LIB`; a library from before `plan.rs` skips (the shells then keep their old rules).
vim.opt.rtp:prepend(vim.fn.getcwd())
local plan, flags = require("zulip.plan"), require("zulip.flags")
local failures = 0
local function ck(name, ok, got) if not ok then failures = failures + 1 print(("FAIL %s: %s"):format(name, vim.inspect(got))) end end
if not plan.available() or not flags.available() then print("core_plan skipped: the library has no plan.rs/flags.rs") os.exit(0) end
local msgs = {
    { id = 1, mine = false, read = true, chunks = 3 },
    { id = 2, mine = true, read = true, chunks = 1 },
    { id = 3, mine = false, read = false, chunks = 2 },
    { id = 4, mine = false, read = false, chunks = 0 },
    { id = 5, mine = false, read = false, chunks = 1 },
}
ck("queue goes through later messages of others", vim.deep_equal(plan.queue(msgs, 1, 2, false), { { id = 1, idx = 2 }, { id = 3, idx = 0 }, { id = 5, idx = 0 } }), plan.queue(msgs, 1, 2, false))
ck("queue from the account's own message starts after it", plan.queue(msgs, 2, 0, false)[1].id == 3, plan.queue(msgs, 2, 0, false))
ck("unread reading skips read and empty messages", vim.deep_equal(plan.unread(msgs), { { id = 3, idx = 0 }, { id = 5, idx = 0 } }), plan.unread(msgs))
local r = plan.jump(msgs, { whole = false, dir = 1, from = { id = 5, idx = 0 } })
ck("forward past the last chunk ends reading", r.kind == "end", r)
r = plan.jump(msgs, { whole = false, dir = 1, heard = { id = 1, idx = 0 } })
ck("idle next goes to the first unread chunk", r.kind == "to" and r.id == 3 and r.idx == 0, r)
r = plan.jump(msgs, { whole = false, dir = 1, anchor = 3 })
ck("idle next with nothing heard starts at the cursor message", r.kind == "to" and r.id == 3, r)
ck("a batch has the web's size", plan.batch({ 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100 }, 0) == 9 and plan.batch({ 10, 10, 10, 10 }, 2) == 3 and plan.batch({ 10, 10 }, 3) == 1, plan.batch({ 100, 100, 100, 100, 100, 100, 100, 100, 100, 100, 100 }, 0))
-- flags: ids wait for the batch; a flush sends them in one request
local api = require("zulip.api")
local sent = {}
api.request = function(method, path, params, cb)
    if path == "/messages/flags" then sent[#sent + 1] = params.messages end
    vim.schedule(function() cb(nil, {}) end)
    return { kill = function() end }
end
flags.add({ 7 }); flags.add({ 8, 9 })
ck("nothing is sent before the batch gap", #sent == 0, sent)
flags.flush()
vim.wait(200, function() return #sent > 0 end, 10)
ck("one request carries every id", #sent == 1 and vim.deep_equal(sent[1], { 7, 8, 9 }), sent)
if failures > 0 then print("FAILED " .. failures) os.exit(1) end
print("core_plan ok")
os.exit(0)
