-- Offline tests (2026-12-02): `nvim --headless -u NONE -l tests/hold_leadin.lua`.
-- (1) a reading started while input mode holds playback starts held and plays nothing until the release;
-- (2) playback begins with silence (lead-in) so the first word is not lost to the device's start-up.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local player = require("zulip.player")
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
vim.notify = function() end
config.voice.local_tts = { vim.fn.getcwd() .. "/tests/fake/wtts" }
local out = vim.fn.tempname()
config.voice.play_cmd = { "sh", "-c", "cat > " .. out .. "; sleep 30" }
local function message() return { id = 1, sender_id = 2, sender_full_name = "P2", timestamp = 0, content = "Hello there.", flags = { "read" } } end
local function read()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "Hello there." })
    player.read(buf, "k", { message() }, 0, function() end)
end

-- input mode opens (player.hold), then a switch / autoplay / gs starts a new reading
player.hold("voice")
read()
vim.wait(2500)
check("a reading started during a hold is held", player.run ~= nil and player.held(), true)
check("nothing was played during the hold", vim.fn.filereadable(out) == 1 and vim.fn.getfsize(out) > 0, false)
player.release("voice")
check("the release starts it", vim.wait(8000, function() return player.run and player.run.state == "playing" end, 20), true)

-- lead-in: the audio that reaches the player begins with silence
-- the player is still being written to when the file first grows: read it once it holds the lead-in (a read of the first 1 KB said "no lead-in")
local wav, lead_bytes
check("playing", vim.wait(5000, function()
    local f = io.open(out, "rb"); local bytes = f and f:read("*a") or ""; if f then f:close() end
    wav = #bytes > 44 and require("zulip.local_tts").parse_wav(bytes) or nil
    lead_bytes = wav and math.floor(player.WAKE_LEAD_IN_MS / 1000 * wav.bytes_per_s)   -- nothing played before: the device may have slept
    return wav ~= nil and #wav.data >= lead_bytes
end, 20), true)
check("starts with at least the lead-in of silence", wav.data:sub(1, lead_bytes - 4) == ("\0"):rep(lead_bytes - 4), true)
check("lead-in is at least 100 ms", player.LEAD_IN_MS >= 100, true)
check("a start after a long silence has the longer lead-in, one right after audio the short one", { player.lead_in_ms() >= player.WAKE_LEAD_IN_MS, (function() player.audio_end_ms = vim.uv.now(); return player.lead_in_ms() end)() }, { true, player.LEAD_IN_MS })
player.stop()
os.exit(failures == 0 and 0 or 1)
