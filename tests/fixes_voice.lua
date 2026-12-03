vim.g.zulip_handsfree_legacy = true   -- these tests drive the old implementation (`handsfree_legacy`, the fallback for a voice core without `vs_new`); `tests/core_voice.lua` covers the shell
-- Offline tests of the 2026-11-29 voice-control fixes: `nvim --headless -u NONE -l tests/fixes_voice.lua`.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local stream, voice, hf = require("zulip.stream"), require("zulip.voice"), require("zulip.handsfree")
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
vim.notify = function() end
config.voice.start_word, config.voice.end_word, config.voice.command_word, config.voice.cancel_word = "attention", "tomato", "potato", "tornado"
config.voice.long_silence_s = 60
local earcons = {}
local real_earcon = voice.earcon
voice.earcon = function(kind) earcons[#earcons + 1] = kind end

-- 🧑 "It also plays the end of. Each playback multiple times": "times" was taken as the end word "tomato"
check("ordinary words are not the end word", { hf.sounds_like("times", "tomato"), hf.sounds_like("tomorrow", "tomato"), hf.sounds_like("tomatoes", "tomato"), hf.sounds_like("Tomato.", "tomato"), hf.sounds_like("tamato", "tomato") }, { false, false, false, true, true })
check("strip_end_word: times", hf.strip_end_word("Each playback multiple times."), nil)
check("strip_end_word: tomato", hf.strip_end_word("Each playback multiple times. Tomato."), "Each playback multiple times.")

local function compose()
    local buf = vim.api.nvim_create_buf(false, true)
    hf.on, hf.ctx, hf.reply, hf.command_until, hf.choice, hf.done_id = true, { compose = function() return buf end, step = function() end }, nil, nil, nil, nil
    return buf
end

do -- the end word seen only in a partial that later changes does not send
    local buf = compose()
    hf.stream("Attention. one two tomato", 1, false)
    check("end word seen in the partial", hf.reply and hf.reply.end_seen, true)
    hf.stream("Attention. one two to make a plan and go on", 1, false)
    check("revised away: not ending, text is the new wording", { hf.reply and hf.reply.end_seen, hf.reply and hf.reply.text }, { false, "one two to make a plan and go on" })
    vim.wait(800)
    check("revised away: nothing sent while the human goes on", { hf.reply ~= nil, vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")) }, { true, "one two to make a plan and go on" })
    hf.reply = nil
end

do -- 🧑 2026-12-01 "bounced back and forth": after the quiet-timer send, later partials of the same utterance send nothing more
    local cbuf = compose()
    vim.bo[cbuf].buftype = "acwrite"
    vim.api.nvim_buf_set_name(cbuf, "zulip-test://compose7")
    vim.api.nvim_create_autocmd("BufWriteCmd", { buffer = cbuf, callback = function() vim.bo[cbuf].modified = false end })
    local sent = 0
    local real_log = voice.log
    voice.log = function(fmt, ...) if tostring(fmt):find("reply sent") then sent = sent + 1 end return real_log(fmt, ...) end
    hf.stream("Attention. find the repos tomato", 7, false)
    vim.wait(3000, function() return sent > 0 end)
    hf.stream("Attention. find the repos? Tomato.", 7, false)
    vim.wait(3000, function() return sent > 1 end)
    hf.stream("Attention. find the repos, Tomato?", 7, false)
    vim.wait(3000, function() return sent > 1 end)
    check("one send per utterance", sent, 1)
    voice.log = real_log
    hf.reply = nil
end

do -- one sound per cancel: the partial cancels the reply, its final does not sound again
    compose()
    earcons = {}
    hf.stream("Attention. wrong words", 1, false)
    hf.stream("Attention. wrong words tornado", 1, false)
    hf.stream("Attention. wrong words tornado", 1, true)
    check("cancel sounds once", earcons, { "ready", "cancel" })
    check("no reply left", hf.reply, nil)
end

do -- command mode stays open while the command is being spoken and transcribed
    compose()
    hf.command_until = vim.uv.now() + 200
    hf.stream("Switch to", 3, false)
    check("a partial extends the command window", hf.command_until > vim.uv.now() + 5000, true)
    hf.command_until = nil
end

do -- a command word said again is new speech although the take has an older one
    local tr = stream.tracker(0)
    stream.feed(tr, "hold the paper. Potato. Previous message. Back message. Paper needs you.", 0)
    stream.close(tr, 0)
    check("repeat of an old word is new", stream.utterance(tr.base, "hold the paper. Potato. Potato."), "Potato.")
    check("the old word alone is not new", stream.utterance(tr.base, "hold the paper. Potato."), "")
    check("a lone old word far from the end is not an anchor", stream.utterance(tr.base, "Potato."), "Potato.")
end

if not require("zulip.audio").available() then
    print("SKIP audio actor: the voice core library loaded has no au_* functions (release voice-core-abi1 predates them)")
else -- 🧑 2026-12-01 sounds play one at a time (audio actor in the voice core): a second waits for the first, and pauses the reading meanwhile
    local audio, player = require("zulip.audio"), require("zulip.player")
    local log_file = vim.fn.tempname()
    config.voice.play_cmd = { "sh", "-c", "date +%s%N >> " .. log_file .. "; sleep 0.5; date +%s%N >> " .. log_file }
    local held, released = 0, 0
    local real_hold, real_release = player.hold, player.release
    player.hold = function(who) held = held + 1; player.run.state = "paused"; player.run.held = true end
    player.release = function(who) released = released + 1; player.run.state = "playing"; player.run.held = false end
    player.run = { state = "playing", held = false }
    real_earcon("ready")
    real_earcon("done")
    check("the reading is paused for the sound", { held, player.run.state }, { 1, "paused" })
    check("sounds are done", vim.wait(6000, function() return released == 1 end, 20), true)
    local t = vim.tbl_map(tonumber, vim.fn.readfile(log_file))
    check("four stamps: start, end, start, end", #t, 4)
    check("the second sound starts after the first ended", t[3] >= t[2], true)
    check("the reading resumed once, after the line emptied", { held, released, player.run.state }, { 1, 1, "playing" })
    -- cancel drops what waits
    vim.fn.writefile({}, log_file)
    real_earcon("ready"); real_earcon("done"); real_earcon("tick")
    audio.cancel()
    vim.wait(1500, function() return released == 2 end, 20)
    check("cancel: only the sound playing had started", #vim.fn.readfile(log_file) <= 2, true)
    player.hold, player.release, player.run = real_hold, real_release, nil
end

-- 🧑 "urgent message notification ... overlaps with whatever it's playing": the desktop notice shows at once; its sound is the voice core's (tests/core_voice.lua)
do
    local notify = require("zulip.notify")
    local shown, real = {}, notify.alert
    notify.alert = function(title) shown[#shown + 1] = title end
    local hf = require("zulip.handsfree")
    local real_urgent, asked = hf.urgent, {}
    hf.urgent = function(topic) asked[#asked + 1] = topic end
    notify.show("idle", "x", "t1")
    check("urgent notice shows at once and its sound goes to the core", { shown, asked }, { { "idle" }, { "t1" } })
    hf.urgent = real_urgent
    notify.alert = real
end

-- the desktop notification (notify-send / osascript) is independent of the voice gate: it runs at once, even while the human speaks or the core is broken
do
    local notify = require("zulip.notify")
    local dir = vim.fn.tempname(); vim.fn.mkdir(dir, "p")
    local out = dir .. "/calls"
    vim.fn.writefile({ "#!/bin/sh", 'echo "$@" >> ' .. out }, dir .. "/notify-send"); vim.fn.setfperm(dir .. "/notify-send", "rwxr-xr-x")
    local old_path = vim.env.PATH
    vim.env.PATH = dir .. ":" .. old_path
    local hf = require("zulip.handsfree")
    local real_urgent = hf.urgent
    hf.urgent = function() error("the voice core is unavailable") end
    pcall(notify.show, "Zulip urgent > topic", "agent: please look", "topic")
    vim.wait(2000, function() return vim.fn.filereadable(out) == 1 end, 20)
    local calls = vim.fn.filereadable(out) == 1 and vim.fn.readfile(out) or {}
    check("a desktop notification went out with the voice core broken", #calls == 1 and calls[1]:find("Zulip urgent > topic", 1, true) ~= nil, true)
    hf.urgent = real_urgent
    vim.env.PATH = old_path
    -- the whole path: the event queue delivers an urgent-channel message, the desktop notice goes out
    vim.fn.delete(out)
    vim.env.PATH = dir .. ":" .. old_path
    local events, real_start, real_account = require("zulip.events"), require("zulip.events").start, require("zulip.api").account
    local deliver
    events.start = function(cb) deliver = cb end
    require("zulip.api").account = { user_id = 1 }
    local cfg, real_rc = require("zulip.config"), require("zulip.config").zuliprc
    cfg.zuliprc = vim.fn.tempname(); vim.fn.writefile({ "x" }, cfg.zuliprc)
    notify.start()
    cfg.zuliprc = real_rc
    if deliver then
        deliver({ { type = "message", message = { type = "stream", sender_id = 2, display_recipient = "urgent", subject = "paper_writeup", sender_full_name = "Agent", content = "done" } } })
        vim.wait(2000, function() return vim.fn.filereadable(out) == 1 end, 20)
    end
    check("an urgent-channel message from the event queue produces a desktop notification", vim.fn.filereadable(out) == 1, true)
    events.start, require("zulip.api").account = real_start, real_account
    vim.env.PATH = old_path
    check("notify.wanted: urgent channel message from someone else", notify.wanted({ type = "stream", sender_id = 2, display_recipient = "urgent" }, 1), true)
end

-- 🧑 2026-12-01 "it registers switchback as one single word and fails to recognize the command"
do
    local commands = require("zulip.commands")
    local function kinds(text) return vim.tbl_map(function(c) return c.kind end, (commands.parse(commands.split(text), "tornado"))) end
    check("Switchback.", kinds("Switchback."), { "switch_back" })
    check("switchnext", kinds("switchnext"), { "next_agent" })
    check("goback", kinds("goback"), { "switch_back" })
    check("switchto NAME", commands.parse(commands.split("switchto paper writer"), "tornado")[1].name, "paper writer")
    check("switch back still works", kinds("switch back"), { "switch_back" })
end

os.exit(failures == 0 and 0 or 1)
