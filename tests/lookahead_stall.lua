-- Reading consecutive chunks with local speech does not stall when the look-ahead already makes the next chunk (🧑 2026-12-17 "I'm just hearing a lot
-- of loading sound when it should instead play"; log 16:38:58: each chunk load superseded the look-ahead job of that very chunk, which was then made again
-- behind the dropped one). `nvim --headless -u NONE -l tests/lookahead_stall.lua`
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local player = require("zulip.player")
local failures = 0
local function check(name, ok, detail)
    if not ok then failures = failures + 1; print(("FAIL %s %s"):format(name, detail or "")) end
end
vim.notify = function() end
-- a slow engine: every line takes 500 ms
local slow = vim.fn.tempname()
vim.fn.writefile({ "#!/bin/sh", ("while IFS= read -r l; do sleep 0.5; echo \"$l\"; done | %s/tests/fake/wtts \"$@\""):format(vim.fn.getcwd()) }, slow)
vim.fn.setfperm(slow, "rwx------")
config.voice.local_tts = { slow }
config.voice.play_cmd = { "sh", "-c", "sleep 1.5", "play" }   -- each chunk "plays" 1.5 s: the look-ahead batch (3 chunks, 1.5 s and more) is still being made when the next chunk loads
local content = "First paragraph here.\n\nSecond paragraph here.\n\nThird paragraph here.\n\nFourth paragraph here."
local buf = vim.api.nvim_create_buf(false, true)
player.read(buf, "k", { { id = 7, sender_id = 2, sender_full_name = "P2", timestamp = 0, content = content, flags = { "read" } } }, 0, function() end)
check("first chunk plays", vim.wait(10000, function() return player.run and player.run.state == "playing" end, 10))
-- from now on, loading the next chunks should be (almost) instant: the look-ahead made them while the previous one played
local loading_ms, last, t_end, max_idx = {}, vim.uv.now(), vim.uv.now() + 15000, 0
while vim.uv.now() < t_end and player.run and not (player.run.idx >= 2 and player.run.state == "playing") do
    vim.wait(10, function() return false end)
    local now = vim.uv.now()
    if player.run then max_idx = math.max(max_idx, player.run.idx) end
    if player.run and player.run.state == "loading" then
        loading_ms[player.run.idx] = (loading_ms[player.run.idx] or 0) + (now - last)
    end
    last = now
end
check("reached the third chunk", max_idx >= 2, max_idx)
for idx, ms in pairs(loading_ms) do
    check("chunk " .. idx .. " waits only for the rest of its look-ahead, not a new render", ms < 800, ms .. " ms loading")
end
for _, e in ipairs(require("zulip.voice").log_entries()) do
    check("no look-ahead superseded while reading on", not e.text:find("superseded %d+ look"), e.text)
end
if failures > 0 then for _, e in ipairs(require("zulip.voice").log_entries()) do print(e.t % 100000, e.text) end end
player.stop()
require("zulip.local_tts").stop()
print(failures == 0 and "lookahead_stall ok" or ("%d failures"):format(failures))
os.exit(failures == 0 and 0 or 1)
