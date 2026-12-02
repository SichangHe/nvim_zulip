vim.g.zulip_handsfree_legacy = true   -- these tests drive the old implementation (`handsfree_legacy`, the fallback for a voice core without `vs_new`); `tests/core_voice.lua` covers the shell
-- On-device keywords from `wstt record` (`kws: WORD t=SECONDS` lines), headless: `nvim --headless -u NONE -l tests/kws.lua`.
-- ATTENTION opens a reply, POTATO enters command mode (also inside a reply), TOMATO sends once the transcript confirms,
-- TORNADO cancels; the partials of the same speech must neither repeat a sound nor undo any of it.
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
local notes = {}
vim.notify = function(msg) notes[#notes + 1] = msg end
config.voice.start_word, config.voice.end_word, config.voice.command_word, config.voice.cancel_word = "attention", "tomato", "potato", "tornado"
config.voice.long_silence_s = 60
local earcons = {}
voice.earcon = function(kind) earcons[#earcons + 1] = kind end

-- the stderr of `record`: a keyword is a line of its own, between partials
do
    local parse = stream.parser()
    check("parser: a keyword line between partials", parse("\r\27[2Kattention hel\nkws: ATTENTION t=12.340\n\r\27[2Kattention hello"), {
        { kind = "partial", text = "attention hel" },
        { kind = "kws", text = "kws: ATTENTION t=12.340", word = "ATTENTION", seconds = 12.34 },
        { kind = "partial", text = "attention hello" },
    })
    check("parser: a keyword line is not an error", parse("\nkws: POTATO t=0.500\n")[1].kind, "kws")
end

local sent = {}
local function compose(base)
    local buf = vim.api.nvim_create_buf(false, false)
    vim.bo[buf].buftype = "acwrite"
    vim.api.nvim_buf_set_name(buf, "test-kws-compose-" .. buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { base or "" })
    vim.api.nvim_create_autocmd("BufWriteCmd", {
        buffer = buf,
        callback = function()
            sent[#sent + 1] = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
            vim.bo[buf].modified = false
        end,
    })
    return buf
end
local function lines(buf)
    return vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
end
local steps
--- A fresh state: voice control on with a compose buffer holding `base`.
local function fresh(base)
    local buf = compose(base)
    sent, earcons, notes, steps = {}, {}, {}, {}
    hf.on, hf.reply, hf.command_until, hf.choice, hf.done_id, hf.kws_command_at = true, nil, nil, nil, nil, nil
    hf.ctx = { compose = function() return buf end, step = function(kind, dir) steps[#steps + 1] = { kind, dir } end }
    return buf
end
local tr = { id = 1 }
-- the same keyword is not heard twice within 1.5 s: tests that repeat one wait it out
local function later() vim.wait(1600) end

do -- ATTENTION opens the reply before any transcript; the partials then fill it
    local buf = fresh()
    hf.kws("ATTENTION", tr)
    check("opened at once, ready sound once", { hf.reply ~= nil, earcons }, { true, { "ready" } })
    hf.stream("Attention", 1, false)
    hf.stream("Attention hello there", 1, false)
    check("the transcript fills the reply without the start word", { hf.reply.text, lines(buf), earcons }, { "hello there", "hello there", { "ready" } })
    hf.kws("TOMATO", tr)
    check("end keyword: end sound at once, not sent until confirmed", { earcons, #sent, hf.reply.verifying }, { { "ready", "done" }, 0, true })
    hf.stream("Attention hello there tomato", 1, false)
    check("confirmed by the transcript: sent at once, one end sound", { sent, earcons, hf.reply }, { { "hello there" }, { "ready", "done" }, nil })
    hf.stream("Attention hello there tomato.", 1, true)
    check("the final of the same utterance does not reopen a reply", { hf.reply, earcons }, { nil, { "ready", "done" } })
    hf.on = false
end

do -- a false end keyword: the final transcript has no end word, the reply stays open with its text
    later()
    local buf = fresh()
    hf.kws("ATTENTION", tr)
    hf.stream("Attention hello there", 1, false)
    hf.kws("TOMATO", tr)
    hf.stream("Attention hello there", 1, true)
    check("not confirmed: still open, nothing sent, text kept", { hf.reply ~= nil, hf.reply and hf.reply.verifying, #sent, lines(buf) }, { true, nil, 0, "hello there" })
    check("sounds: ready, done, then ready again for the reopened reply", earcons, { "ready", "done", "ready" })
    hf.stream("my friend tomato", 2, false)
    hf.stream("my friend tomato", 2, true)
    check("the transcript path still sends when the end word comes later", vim.wait(2000, function() return #sent == 1 end, 20), true)
    check("what was sent", sent[1], "hello there my friend")
    hf.on = false
end

do -- TORNADO cancels at once and its transcript does not sound again
    later()
    local buf = fresh("draft")
    hf.kws("ATTENTION", tr)
    hf.stream("Attention wrong words", 1, false)
    hf.kws("TORNADO", tr)
    check("cancelled: draft back, no reply", { lines(buf), hf.reply }, { "draft", nil })
    hf.stream("Attention wrong words tornado", 1, false)
    hf.stream("Attention wrong words tornado", 1, true)
    check("one cancel sound, nothing reopened", { earcons, hf.reply }, { { "ready", "cancel" }, nil })
    hf.on = false
end

do -- POTATO from standby enters command mode at once; its transcript neither repeats the sound nor leaves it
    later()
    fresh()
    hf.kws("POTATO", tr)
    check("command mode, one sound", { hf.command_until ~= nil, earcons }, { true, { "command" } })
    hf.stream("Potato.", 1, false)
    hf.stream("Potato.", 1, true)
    check("the transcript of the word is not a second entry", { hf.command_until ~= nil, earcons }, { true, { "command" } })
    hf.stream("Switch to nowhere", 2, false)
    hf.stream("Potato.", 3, true)
    check("a real second command word after commands ran is still heard", hf.command_until ~= nil, true)
    hf.on, hf.command_until = false, nil
end

do -- POTATO inside a reply: words before it stay, the commands after it run, then the reply goes on
    later()
    local buf = fresh()
    hf.kws("ATTENTION", tr)
    hf.stream("Attention so the thing", 1, false)
    hf.kws("POTATO", tr)
    check("command mode inside the reply", { hf.reply ~= nil, hf.reply.command ~= nil, earcons }, { true, true, { "ready", "command" } })
    hf.stream("Attention so the thing potato", 1, false)
    check("the command word is not reply text", { hf.reply.text, lines(buf) }, { "so the thing", "so the thing" })
    hf.stream("Attention so the thing potato stop", 1, true)
    check("the command ran, input mode is back with the text kept", { hf.reply ~= nil, hf.reply and hf.reply.command, lines(buf), notes[#notes] }, { true, nil, "so the thing", "zulip voice: paused" })
    hf.stream("and more words", 2, false)
    check("later speech is reply text again", hf.reply and hf.reply.text ~= "", true)
    hf.on, hf.reply = false, nil
end

do -- a lone command word inside a reply: the next utterance is the command
    later()
    local buf = fresh()
    hf.kws("ATTENTION", tr)
    hf.stream("Attention so the thing", 1, false)
    hf.kws("POTATO", tr)
    hf.stream("Attention so the thing potato", 1, false)
    hf.stream("Attention so the thing potato", 1, true)
    check("waiting for the command", hf.reply.command ~= nil, true)
    hf.stream("next", 2, false)
    hf.stream("next", 2, true)
    check("the next utterance ran as a command (a step), the draft is kept", { steps, lines(buf), hf.reply }, { { { "chunk", 1 } }, "so the thing", nil })
    hf.on = false
end

do -- a false command word inside a reply: the transcript lacks it, the speech is reply text
    later()
    local buf = fresh()
    hf.kws("ATTENTION", tr)
    hf.kws("POTATO", tr)
    hf.stream("Attention nothing special", 1, false)
    hf.stream("Attention nothing special", 1, true)
    check("false hit: back to input, the words kept", { hf.reply and hf.reply.command, lines(buf) }, { nil, "nothing special" })
    hf.on, hf.reply = false, nil
end

do -- TOMATO in command mode leaves it
    later()
    fresh()
    hf.kws("POTATO", tr)
    hf.kws("TOMATO", tr)
    check("command mode left", { hf.command_until, earcons }, { nil, { "command", "done" } })
    hf.on = false
end

do -- not heard: voice control off, a start word that is not the configured one, a dictation session, a repeat within 1.5 s
    later()
    fresh()
    hf.on = false
    hf.kws("ATTENTION", tr)
    check("voice control off", hf.reply, nil)
    hf.on = true
    config.voice.start_word = "pause"
    later()
    hf.kws("ATTENTION", tr)
    check("another start word: the transcript decides", hf.reply, nil)
    config.voice.start_word = "attention"
    later()
    voice.session = {}
    hf.kws("ATTENTION", tr)
    voice.session = nil
    check("while dictating", hf.reply, nil)
    later()
    hf.kws("ATTENTION", tr)
    hf.reply = nil
    earcons = {}
    hf.kws("ATTENTION", tr)
    check("the same keyword twice in a row is one hit", { hf.reply, earcons }, { nil, {} })
    hf.on = false
end

-- the listener against the stand-in `wstt record`, whose script lines `kws: WORD` print the event line
do
    later()
    config.voice.local_stt = { vim.fn.getcwd() .. "/tests/fake/wstt" }
    local script = vim.fn.tempname()
    vim.env.WSTT_FAKE_SCRIPT, vim.env.WSTT_FAKE_ARGS, vim.env.WSTT_FAKE_FINAL = script, vim.fn.tempname(), "final"
    local function listen(list, buf)
        vim.fn.writefile(list, script)
        sent, notes, earcons = {}, {}, {}
        hf.ctx = { compose = function() return buf end, step = function() end }
        hf.on, hf.reply, hf.command_until, hf.choice, hf.done_id = false, nil, nil, nil, nil
        hf.toggle(hf.ctx)
        check("listener started", vim.wait(8000, function() return hf.on end, 20), true)
    end
    local function stop()
        hf.toggle(hf.ctx)
        check("listener stopped", vim.wait(8000, function() return voice.listener == nil end, 20), true)
    end
    local buf = compose()
    listen({ "kws: ATTENTION", "Attention hello", "kws: TOMATO", "Attention hello Tomato.", "Attention hello Tomato." }, buf)
    check("on-device words through the listener: sent", vim.wait(8000, function() return #sent == 1 end, 20), true)
    check("what was sent", sent[1], "hello")
    check("sounds: ready once, done once", { vim.tbl_count(vim.tbl_filter(function(e) return e == "ready" end, earcons)), vim.tbl_count(vim.tbl_filter(function(e) return e == "done" end, earcons)) }, { 2, 1 })
    stop()
    later()
    -- the fallback: no events (an older wstt, or `voice.kws = false`): the same speech works from the partials alone
    config.voice.kws = false
    local buf2 = compose()
    listen({ "kws: ATTENTION", "Attention hello", "kws: TOMATO", "Attention hello Tomato.", "Attention hello Tomato." }, buf2)
    check("events ignored with voice.kws = false, the partials still send", vim.wait(8000, function() return #sent == 1 end, 20), true)
    check("same text", sent[1], "hello")
    stop()
    config.voice.kws = true
    later()
    local buf3 = compose()
    listen({ "Attention hello", "Attention hello Tomato.", "Attention hello Tomato." }, buf3)
    check("no events at all: the partials alone send", vim.wait(8000, function() return #sent == 1 end, 20), true)
    stop()
end

if vim.env.DBG then for _, l in ipairs(voice.log_lines()) do print(l) end end
os.exit(failures == 0 and 0 or 1)
