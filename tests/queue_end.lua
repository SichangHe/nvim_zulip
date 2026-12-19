-- 🧑 2026-12-12 "instead of using words for end of. Message. We should revert back to the beeping.": a reading that runs out by itself sends the core tag 29 (queue end),
-- and the core's `end` tone (the old "nothing" notes 587, 440) plays; a stop or a switch to another reading sends nothing and plays no tone.
-- `ZULIP_VOICE_CORE_LIB=... nvim --headless -u NONE -l tests/queue_end.lua`
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local voice, player, hf = require("zulip.voice"), require("zulip.player"), require("zulip.handsfree")
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
vim.notify = function() end
config.voice.local_tts = { vim.fn.getcwd() .. "/tests/fake/wtts" }
check("the end tone is the old nothing tone", voice.EARCON_NOTES["end"], { 587, 440 })
local ends, tones = 0, {}
local real_step = hf.step
hf.step = function(tag, ...) if tag == 29 then ends = ends + 1 end return real_step(tag, ...) end
voice.play_earcon = function(kind, then_do) tones[#tones + 1] = kind; if then_do then vim.schedule(then_do) end end
-- the waiting sound ends at the core's `stop_sound` (audio.cancel) and reports its end, like the real one: a stub that never ended held every later sound,
-- so the end tone waited forever whenever the reading's audio loaded for over 150 ms (a loaded machine; 1 run in 6)
voice.play_loading = function(done) require("zulip.audio").play({ max_ms = 100000 }, function(fin) return function() fin(); if done then done() end end end) end
local function message(id) return { id = id, sender_id = 2, sender_full_name = "P2", timestamp = 0, content = "Hello there.", flags = { "read" } } end
local function read(key)
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "Hello there." })
    player.read(buf, key, { message(1) }, 0, function() end)
end

do -- a stop mid-reading: no queue end
    config.voice.play_cmd = { "sleep", "30" }
    read("a")
    vim.wait(8000, function() return player.run and player.run.state == "playing" end, 20)
    player.stop()
    vim.wait(300, function() return false end, 10)
    check("stop: no queue end sent", ends, 0)
    check("stop: no end tone", vim.tbl_contains(tones, "end"), false)
end

do -- a switch replaces the reading: no queue end
    read("b")
    vim.wait(8000, function() return player.run and player.run.state == "playing" end, 20)
    read("c")
    vim.wait(300, function() return false end, 10)
    check("switch: no queue end sent", ends, 0)
    check("switch: no end tone", vim.tbl_contains(tones, "end"), false)
    player.stop()
end

do -- read to the end by itself: tag 29 once, then the end tone
    config.voice.play_cmd = { "sh", "-c", "cat >/dev/null; sleep 0.2" }
    read("d")
    check("ran out: the reading ends", vim.wait(10000, function() return player.run == nil end, 20), true)
    vim.wait(500, function() return vim.tbl_contains(tones, "end") end, 10)
    check("ran out: queue end sent once", ends, 1)
    check("ran out: the end tone played", tones, { "end" })
end

if failures > 0 then print("FAILED " .. failures); os.exit(1) end
print("queue end ok")
os.exit(0)
