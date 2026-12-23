-- Replay of the speech lost on 2026-12-01 21:19-21:21 (Neovim voice control, wstt streaming, on-device `kws:` events):
-- `nvim --headless -u NONE -l tests/lost_speech.lua`. The clock is faked, the partials and keywords are fed as `wstt record` printed them.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local voice = require("zulip.voice")
local hf = require("zulip.handsfree")
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
config.voice.start_word, config.voice.end_word, config.voice.command_word, config.voice.cancel_word = "attention", "tomato", "tornado", "potato"
config.voice.long_silence_s = 60
vim.notify = function() end

local clock = 1000000
local real_now = vim.uv.now
vim.uv.now = function() return clock end

local sent = {}
local buf = vim.api.nvim_create_buf(false, false)
vim.bo[buf].buftype = "acwrite"
vim.api.nvim_buf_set_name(buf, "test-compose-" .. buf)
vim.api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    callback = function()
        sent[#sent + 1] = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, {})   -- the plugin clears a sent compose buffer
        vim.bo[buf].modified = false
    end,
})
local ran = {}
local steps = {}
hf.ctx = { compose = function() return buf end, step = function(unit, delta) steps[#steps + 1] = unit .. delta end }

-- The Neovim shell on the real voice core (`handsfree.lua`): `ZULIP_VOICE_CORE_LIB=path/to/libvoice_core.so nvim --headless -u NONE -l tests/core_voice.lua`
-- (CI downloads the release when the variable is unset). Same scenarios as the core's `voice_sim.rs`, through the shell's I/O.
config.voice.autoplay = false
config.voice.local_stt = { vim.fn.getcwd() .. "/tests/fake/wstt" }
vim.env.WSTT_FAKE_SCRIPT, vim.env.WSTT_FAKE_ARGS, vim.env.WSTT_FAKE_FINAL = vim.fn.tempname(), vim.fn.tempname(), ""
vim.fn.writefile({}, vim.env.WSTT_FAKE_SCRIPT)
hf.strict = true   -- an action the shell does not handle (the core's "flush" was once ignored) fails the test
voice.STREAM_DEAD_MS = math.huge   -- this test moves the clock by seconds at a time; the dead-stream guard has its own test (reload.lua)
voice.KWS_DEAF_MS = math.huge
check("the core shell is loaded, not the fallback", hf.edit_distance == nil and hf.step ~= nil, true)
hf.toggle(hf.ctx)
vim.wait(8000, function() return hf.on and voice.listener ~= nil and voice.listener.partial ~= nil end, 20)
local L = voice.listener
local function partial(dt, text) clock = clock + dt * 1000; L.partial(text) end
local function kws(dt, word) clock = clock + dt * 1000; hf.kws(word, L.tracker, clock / 1000) end
local function settle(ms) vim.wait(ms or 150, function() return false end) end
local function after_end() L.tick() clock = clock + 6000; L.tick() settle() end

-- one send per utterance, the end word and the start word never in the text
kws(0, "ATTENTION"); settle()
check("session open after the start word", hf.reply ~= nil, true)
partial(1.5, "Please check the build.")
partial(1.5, "Please check the build. Tomato.")
partial(1.5, "Please check the build. Tomato.")
settle(300)
check("sent once", sent, { "Please check the build." })
check("session closed after the send", hf.reply, nil)

-- end word -> flush: exactly one end sound, no start sound, no second session (a re-delivered utterance with "attention ... tomato" looped, 2026-12-04)
do
    local sounds = {}
    local real_earcon = voice.play_earcon
    voice.play_earcon = function(kind, then_do) sounds[#sounds + 1] = kind; if then_do then then_do() end end
    kws(10, "ATTENTION"); settle()
    local opened = #sounds
    partial(1.5, "Run the unit tests now. Tomato.")
    partial(1.5, "Run the unit tests now. Tomato.")
    settle(600)
    L.tick(); clock = clock + 6000; L.tick(); settle(600)
    local after = {}
    for i = opened + 1, #sounds do after[#after + 1] = sounds[i] end
    local ends, starts = 0, 0
    for _, k in ipairs(after) do if k == "done" then ends = ends + 1 end if k == "ready" then starts = starts + 1 end end
    check("end word: at most one end sound", ends <= 1, true)
    check("end word: no start sound after it", starts, 0)
    check("end word: no session left open", hf.reply, nil)
    vim.wait(3000, function() return not hf.sound_busy() end, 20)
    voice.play_earcon = real_earcon
    table.remove(sent)   -- this scenario's own send
end

-- 🧑 "the agent shown always equals the agent a reply is sent to": the human switches agents in the middle of a reply; the draft and the send go to the agent shown now
do
    local conv = require("zulip.conversation")
    local bufB = vim.api.nvim_create_buf(false, false)
    vim.bo[bufB].buftype = "acwrite"
    vim.api.nvim_buf_set_name(bufB, "test-compose-b-" .. bufB)
    local sentB = {}
    vim.api.nvim_create_autocmd("BufWriteCmd", { buffer = bufB, callback = function()
        sentB[#sentB + 1] = vim.trim(table.concat(vim.api.nvim_buf_get_lines(bufB, 0, -1, false), "\n")); vim.api.nvim_buf_set_lines(bufB, 0, -1, false, {}); vim.bo[bufB].modified = false end })
    local ctxA = { compose = function() return buf end, step = function() end }
    local ctxB = { compose = function() return bufB end, step = function() end }
    local real_ctxs, real_current = conv.ctxs, conv.current
    conv.ctxs = { a = ctxA, b = ctxB }
    conv.current = { key = "a", name = "a", n_unread = 0 }
    settle(300)   -- the watcher learns thread a
    local before = #sent
    after_end()
    kws(10, "ATTENTION"); settle()
    partial(1.5, "Attention. Tell me the status")
    conv.current = { key = "b", name = "b", n_unread = 0 }   -- the switch, mid-reply
    settle(400)
    partial(1.5, "Attention. Tell me the status. Tomato.")
    partial(1.5, "Attention. Tell me the status. Tomato.")
    settle(600)
    L.tick(); clock = clock + 6000; L.tick(); settle(600)
    check("a reply after a switch is sent to the agent shown", { #sent - before, sentB }, { 0, { "Tell me the status." } })
    check("the old agent's box got its own text back", vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "" })
    conv.ctxs, conv.current = real_ctxs, real_current
end

-- reading held by a command or switch, then a reply sent: the hold ends with the session ("randomly paused", 2026-12-04)
do
    local player = require("zulip.player")
    local real = { run = player.run, toggle = player.toggle_pause, cont = player.continue }
    local continued = 0
    player.run = { buf = buf, state = "playing" }
    settle(600)   -- the core is told a reading started
    player.run.state = "loading"
    player.hold("voice")
    player.continue = function() continued = continued + 1; player.release("voice") end
    settle(600)   -- the shell's poll tells the core it is held; autoplay is off: only a reading that had started comes back
    kws(10, "ATTENTION"); settle()
    partial(1.5, "Check the logs please. Tomato.")
    partial(1.5, "Check the logs please. Tomato.")
    settle(600)
    L.tick(); clock = clock + 6000; L.tick()
    vim.wait(6500, function() return continued > 0 end, 50)
    check("held reading: unpaused and released after the send", { player.paused(), continued > 0 }, { false, true })
    player.run, player.toggle_pause, player.continue = real.run, real.toggle, real.cont
    table.remove(sent)
end

-- POTATO during dictation: not a command mode, not in the text
kws(10, "ATTENTION"); settle()
partial(1.5, "Fix the build")
kws(0.2, "TORNADO"); settle()
check("tornado in dictation: still input mode", hf.label(), "voice control: INPUT mode")
partial(1.5, "Fix the build and tell me. Tomato.")
settle(300)
check("tornado in dictation: sent without it", sent[2], "Fix the build and tell me.")

-- a command word alone opens command mode; 'switch back' runs through the core
kws(10, "TORNADO"); settle()
check("command mode", hf.label(), "voice control: COMMAND mode")
partial(1, "Fix the build and tell me. Tomato. Tornado. Switch back.")   -- the stream keeps one utterance running: the words after the end word are the command
after_end()
check("command mode closed after the command", hf.label() ~= "voice control: COMMAND mode", true)

-- 🧑 2026-12-03 (19:42 log) "the new core cuts me off mid-dictation": the wstt stream is one continuous utterance that starts with the start word, which the on-device keyword also reports first
do
    sent = {}
    kws(30, "ATTENTION"); settle()
    check("start word inside the stream: session open", hf.reply ~= nil, true)
    partial(0.2, "Attention.")
    partial(2, "Attention! I did not.")
    partial(1, "Attention! I did not read any of your previous.")
    partial(2, "Attention. I did not read any of your previous responses. Give me.")
    partial(2, "Attention. I did not read any of your previous responses. Give me a new summary of.")
    clock = clock + 100; settle(300)
    partial(2, "Attention. I did not read any of your previous responses. Give me a new summary of the whole plan.")
    check("start word inside the stream: still open after 8 s of speech", hf.reply ~= nil, true)
    partial(1, "Attention. I did not read any of your previous responses. Give me a new summary of the whole plan, of what we do.")
    kws(1, "TOMATO"); partial(0.5, "Attention. I did not read any of your previous responses. Give me a new summary of the whole plan, of what we do. Tomato.")
    after_end()
    check("start word inside the stream: sent", sent, { "I did not read any of your previous responses. Give me a new summary of the whole plan, of what we do." })
end

-- 🧑 2026-12-02 "the urgent-message voice notice plays over my own speech": the core releases the notice only in standby while the human is silent and not dictating
do
    -- the sounds still queued by the scenario before (a command's tick) are not the notice: let them finish first
    vim.wait(20000, function() return not hf.sound_busy() end, 20)   -- "no previous conversation" is a sentence now (said again after the speech that cut it), not a 0.6 s tone
    check("no sound left over from the scenario before", hf.sound_busy(), false)
    local sounds = {}
    local real_earcon, real_say = voice.play_earcon, voice.say
    voice.play_earcon = function(kind, then_do) sounds[#sounds + 1] = kind; if then_do then then_do() end end
    voice.say = function(text, then_do) sounds[#sounds + 1] = text; if then_do then then_do() end end
    -- mid-speech in standby: words arrive (no transcript yet), the notice arrives, nothing sounds until the speech is over
    partial(0.5, "hello")
    hf.urgent("terminal_viz")
    settle(500)
    check("urgent notice held while the human speaks", sounds, {})
    after_end()
    clock = clock + 2000; settle(1500)
    check("urgent notice after the speech: beeps, then the topic", { sounds[#sounds - 1], sounds[#sounds] }, { "notice", "Urgent message from terminal viz" })
    -- mid-dictation: held until the dictation ends
    clock = clock + 31000   -- the core allows one urgent notice per 30 s
    sounds = {}
    voice.session = {}
    settle(500)
    hf.urgent("paper_writeup")
    clock = clock + 2000; settle(1500)
    check("urgent notice held during dictation", sounds, {})
    voice.session = nil
    clock = clock + 2000; settle(1800)
    check("urgent notice after the dictation", sounds, { "notice", "Urgent message from paper writeup" })
    voice.play_earcon, voice.say = real_earcon, real_say
end
-- 🧑 2026-12-03 "the new core cuts me off mid-dictation" (second take): voice control off and on again restarts the stream's utterance ids at 1; the core must not treat them as handled
do
    hf.toggle(hf.ctx)   -- off
    hf.toggle(hf.ctx)   -- on: a new take
    vim.wait(8000, function() return hf.on and voice.listener ~= nil and voice.listener.partial ~= nil end, 20)
    L = voice.listener
    sent = {}
    kws(30, "ATTENTION"); settle()
    partial(0.2, "Attention. Second take.")
    partial(2, "Attention. Second take, still talking.")
    clock = clock + 9000; L.tick(); settle(300)
    check("second take: the session is not closed as empty after 9 s of speech", hf.reply ~= nil, true)
    kws(1, "TOMATO"); partial(0.5, "Attention. Second take, still talking. Tomato.")
    after_end()
    check("second take: sent", sent, { "Second take, still talking." })
end

check("no unknown action from the core", hf.unknown, nil)
if vim.env.DBG then for _, l in ipairs(voice.log_lines()) do print(l) end end
vim.uv.now = real_now
hf.toggle(hf.ctx)
os.exit(failures == 0 and 0 or 1)
