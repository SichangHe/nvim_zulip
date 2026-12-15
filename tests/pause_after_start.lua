-- Offline test (2026-12-11): `nvim --headless -u NONE -l tests/pause_after_start.lua`.
-- 🧑 "I'm just hearing a lot of loading sound when it should instead play. Agent messages." (log 16:39:04): the core paused each chunk the moment it started
-- (the waiting sound was still ending) and asked Play again; the pause saved the position the previous chunk had reached (14692 ms), so the chunk
-- was replayed from past its end ("+14692 ms, 44 bytes"): nothing played, ~0.3 s, and on to the next chunk. A pause right after a start saves this chunk's start.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local voice, player = require("zulip.voice"), require("zulip.player")
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
vim.notify = function() end
config.voice.local_tts = { vim.fn.getcwd() .. "/tests/fake/wtts" }
config.voice.play_cmd = { "sh", "-c", "cat > /dev/null; sleep 2" }   -- every chunk "plays" 2 s, so the first one's position reaches ~2000 ms
local starts = {}   -- { chunk, offset ms, bytes } of each player start
local real_log = voice.log
voice.log = function(fmt, ...)
    local ok, line = pcall(string.format, fmt, ...)
    local idx, off, bytes = (ok and line or ""):match("^player: start %S+ at chunk (%d+) %(%+(%d+) ms%), (%d+) bytes")
    if idx then starts[#starts + 1] = { tonumber(idx), tonumber(off), tonumber(bytes) } end
    return real_log(fmt, ...)
end
local long = ("Long sentence here. "):rep(10)
local text = long .. "\n\nShort one."
local message = { id = 1, sender_id = 2, sender_full_name = "P2", timestamp = 0, content = text, flags = { "read" } }
local buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, "\n"))
player.read(buf, "k", { message }, 0, function() end)
check("chunk 0 plays", vim.wait(10000, function() return #starts >= 1 end, 5), true)
check("chunk 1 starts after chunk 0", vim.wait(15000, function() return #starts >= 2 and player.run and player.run.state == "playing" end, 1), true)
check("once chunk 1 starts, the position is chunk 1's, not where chunk 0 got to", (player.run and player.run.position_ms or 0) < 1500, true)
-- what the core did then: Pause at once (before a tick), then Play
player.toggle_pause()
player.toggle_pause()
check("restarted", vim.wait(3000, function() return #starts >= 3 end, 5), true)
local s = starts[3] or {}
check("the restart is of chunk 1", s[1], starts[2] and starts[2][1])
check("the restart is from chunk 1's start, not chunk 0's position", s[2], starts[2] and starts[2][2])
check("the restart has audio (not an empty WAV)", (s[3] or 0) > 1000, true)
player.stop()
-- let the killed player's exit be reaped before exiting: an os.exit right after the kill died of SIGPIPE (exit 141, no output) in 11 of 12 runs on the M1 (2026-12-15)
vim.wait(300)
os.exit(failures == 0 and 0 or 1)
