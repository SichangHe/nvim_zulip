-- A live reload onto a newer voice core: the running wstt's tracker handle belongs to the old library, so the new modules start a tracker of their own (`stream.adopt`)
-- and partials still give utterances: `ZULIP_VOICE_CORE_LIB=... nvim --headless -u NONE -l tests/stream_adopt.lua`.
vim.opt.rtp:prepend(vim.fn.getcwd())
local stream = require("zulip.stream")
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then failures = failures + 1; print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want))) end
end
local function heard(tr) local out = stream.step(tr, "partial", "hello there", 0, 1000); return #out > 0 and out[1].text or nil end
local old = stream.tracker(0)
check("same core: handle kept", stream.adopt(old, 0, true), old)
local tr = stream.adopt(9999, 0, false)   -- a handle no table of this library holds
check("other core: not kept", tr ~= 9999, true)
check("other core: partials give an utterance", heard(tr), "hello there")
local dead = 9999
check("the dead handle gives nothing (the bug)", #stream.step(dead, "partial", "hello there", 0, 1000), 0)
if failures > 0 then print("FAILED " .. failures); os.exit(1) end
print("stream_adopt ok")
os.exit(0)
