-- What plays after a reply is the core's (`dict_send_now`, as the web's): `nvim --headless -u NONE -l tests/after_reply.lua`.
-- 🧑 2026-12-17 "still reads your last reply every time after I reply. Again.": the human paused the agent's last reply (already read) and replied by voice;
-- the core's Play after the session (asked because a run was loaded) made the shell continue that run, and the read reply played again.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local voice, hf, player = require("zulip.voice"), require("zulip.handsfree"), require("zulip.player")
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then failures = failures + 1 print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want))) end
end
config.voice.start_word, config.voice.end_word, config.voice.command_word, config.voice.cancel_word = "attention", "tomato", "potato", "tornado"
config.voice.long_silence_s = 60
config.voice.autoplay = true
config.voice.local_stt = { vim.fn.getcwd() .. "/tests/fake/wstt" }
vim.env.WSTT_FAKE_SCRIPT, vim.env.WSTT_FAKE_ARGS, vim.env.WSTT_FAKE_FINAL = vim.fn.tempname(), vim.fn.tempname(), ""
vim.fn.writefile({}, vim.env.WSTT_FAKE_SCRIPT)
vim.notify = function() end
voice.play_earcon = function(_, done) if done then vim.schedule(done) end end
voice.say = function(_, done) if done then vim.schedule(function() done(true) end) end end
voice.STREAM_DEAD_MS, voice.KWS_DEAF_MS = math.huge, math.huge
local clock = 1000000
vim.uv.now = function() return clock end
local buf = vim.api.nvim_create_buf(false, false)
vim.bo[buf].buftype = "acwrite"
vim.api.nvim_buf_set_name(buf, "test-compose-" .. buf)
vim.api.nvim_create_autocmd("BufWriteCmd", { buffer = buf, callback = function() vim.api.nvim_buf_set_lines(buf, 0, -1, false, {}) vim.bo[buf].modified = false end })
hf.ctx = { compose = function() return buf end, step = function() end }

-- the player: a run of the agent's last reply, read already, paused by the human
local paused, continued, stopped = true, 0, 0
player.run = { state = "paused", buf = buf }
player.paused = function() return player.run ~= nil and paused end
player.held = function() return false end
player.toggle_pause = function() paused = not paused end
player.continue = function() continued = continued + 1 paused = false if player.run then player.run.state = "playing" end return true end
player.stop = function() stopped = stopped + 1 player.run = nil end
player.watch_holds = function() end

print("DIAG", require("zulip.core").lib().dict_send_now(1, 0), require("zulip.core").lib().dict_send_now(1, 1))
hf.toggle(hf.ctx)
vim.wait(8000, function() return hf.on and voice.listener ~= nil and voice.listener.partial ~= nil end, 20)
local L = voice.listener
local function settle(ms) vim.wait(ms or 200, function() return false end) end
local function kws(dt, word) clock = clock + dt * 1000 hf.kws(word, L.tracker, clock / 1000) end
local function partial(dt, text) clock = clock + dt * 1000 L.partial(text) end
settle()
kws(1, "ATTENTION") settle()
check("session open", hf.reply ~= nil, true)
partial(1.5, "Thanks, go on. Tomato.")
partial(1.5, "Thanks, go on. Tomato.")
settle(400)
for _ = 1, 10 do L.tick() clock = clock + 1000 settle(50) end
check("session closed", hf.reply, nil)
check("the paused, already-read reply is not continued after the reply", continued, 0)
check("it is no longer loaded (autoplay reads only what is unread)", player.run, nil)
hf.shutdown()
if failures > 0 then print("FAILED " .. failures) os.exit(1) end
print("after_reply ok")
os.exit(0)
