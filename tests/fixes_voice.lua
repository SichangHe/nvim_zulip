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

do -- the earcons do not pile up: the latest replaces the one playing
    config.voice.play_cmd = { "sleep", "5" }
    real_earcon("ready")
    local first = voice.earcon_proc
    real_earcon("done")
    check("a new sound stops the one playing", { first ~= voice.earcon_proc, first:wait(2000).signal }, { true, 15 })
    voice.earcon_proc:kill(15)
end

-- 🧑 "urgent message notification ... overlaps with whatever it's playing ... should wait until the current thing stops": same in Neovim
do
    local player, notify = require("zulip.player"), require("zulip.notify")
    local shown, real = {}, notify.alert
    notify.alert = function(title) shown[#shown + 1] = title end
    notify.show("idle", "x")
    check("urgent notice shows at once when nothing plays", shown, { "idle" })
    player.run = { buf = 0 }
    notify.show("a", "x")
    notify.show("b", "x")
    check("urgent notices wait while reading", #shown, 1)
    player.on_idle, player.run = nil, nil
    notify.alert = real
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
