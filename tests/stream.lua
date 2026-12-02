vim.g.zulip_handsfree_legacy = true   -- these tests drive the old implementation (`handsfree_legacy`, the fallback for a voice core without `vs_new`); `tests/core_voice.lua` covers the shell
-- Streaming speech to text (`wstt record`) and the end word, headless: `nvim -l tests/stream.lua`.
-- `tests/fake/wstt record` prints partials in the real format (see lua/zulip/stream.lua).
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local stream = require("zulip.stream")
local voice = require("zulip.voice")
local hf = require("zulip.handsfree")
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
config.voice.start_word, config.voice.end_word, config.voice.command_word, config.voice.cancel_word = "attention", "tomato", "potato", "tornado"
config.voice.long_silence_s = 60

-- the stderr of `record`
do
    local parse = stream.parser()
    local items = parse("recording; press Control-C to finish\n\r\27[2Kattention po")
    check("parser: note then partial", items, { { kind = "ready", text = "recording; press Control-C to finish" }, { kind = "partial", text = "attention po" } })
    check("parser: next partial replaces", parse("\r\27[2Kattention potato"), { { kind = "partial", text = "attention potato" } })
    check("parser: one partial split over two reads", { parse("\r\27[2Kone two"), parse(" three") }, { { { kind = "partial", text = "one two" } }, { { kind = "partial", text = "one two three" } } })
    check("parser: two partials in one read", parse("\r\27[2Ka\r\27[2Ka b"), { { kind = "partial", text = "a" }, { kind = "partial", text = "a b" } })
    check("parser: stats after the last partial", parse("\n\nspeech_seconds=1.0 finalize_seconds=0.100\n"), { { kind = "stats", text = "speech_seconds=1.0 finalize_seconds=0.100" } })
    check("parser: errors", parse("\naudio overrun: inference could not keep up; stopping\n")[1].kind, "error")
end

-- what is new in the take
do
    local base = stream.tracker().base
    check("first words", stream.utterance(base, "Attention. Hello"), "Attention. Hello")
    local tr = stream.tracker(0)
    stream.feed(tr, "Potato.", 0)
    stream.feed(tr, "Potato.", 100)
    check("quiet after a repeat", stream.is_quiet(tr, 100, 4000), true)
    check("the utterance", { stream.close(tr, 100) }, { "Potato.", 1 })
    check("new speech after the base", stream.utterance(tr.base, "Potato. Attention hello"), "Attention hello")
    check("a finished segment worded slightly differently is not new", stream.utterance(tr.base, "Potato! Attention hello"), "Attention hello")
    local b = { { raw = "A", norm = "a" }, { raw = "tomato", norm = "tomato" } }
    check("a revised last word is not new", stream.utterance(b, "A tomatoes"), "")
    check("a segment briefly missing from the partial, then back", { stream.utterance(b, "A"), stream.utterance(b, "A tomato see you") }, { "", "see you" })
    check("nothing before the base counts", stream.utterance(b, "something else entirely"), "something else entirely")
    check("quiet_ms while talking", stream.quiet_ms({ utt = "x", same = 0, changed_ms = 0 }, 1000, 4000), 0)
end

-- a compose buffer that records what is sent
local sent = {}
local function compose(base)
    local buf = vim.api.nvim_create_buf(false, false)
    vim.bo[buf].buftype = "acwrite"
    vim.api.nvim_buf_set_name(buf, "test-compose-" .. buf)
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
local notes = {}
vim.notify = function(msg) notes[#notes + 1] = msg end
local function waited(done)
    return vim.wait(8000, done, 20)
end
local function lines(buf)
    return vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
end

-- 🧑 the log of 2026-11-28 10:36: "Attention." "没错，没错。" "Tomato, tomato, ..." "过减速。": it must send, not wait on the later piece
do
    local buf = compose()
    hf.on, hf.ctx = true, { compose = function() return buf end, step = function() end }
    hf.heard("Attention.")
    hf.heard("没错，没错。")
    hf.heard("Tomato, tomato, tomato, tomato, tomato, tomato, tomato.")
    hf.heard("过减速。")
    check("pieces: a piece after the end word is not added", hf.reply and hf.reply.text, "没错，没错。 Tomato, tomato, tomato, tomato, tomato, tomato, tomato.")
    check("pieces: sent once quiet", waited(function() return #sent == 1 end), true)
    check("pieces: what was sent", sent[1], "没错，没错。")
    check("pieces: reply closed, notified", { hf.reply, vim.tbl_contains(notes, "zulip voice: reply sent: 没错，没错。") }, { nil, true })
    -- 🧑 "I did say a bunch of tornadoes, and I don't visibly see the cancellation": clear feedback, standby
    sent, notes = {}, {}
    local buf2 = compose("draft")
    hf.ctx = { compose = function() return buf2 end, step = function() end }
    hf.heard("Attention.")
    hf.heard("this is wrong")
    hf.heard("Torrido, torrido.")
    check("pieces: cancel clears the dictated text", lines(buf2), "draft")
    check("pieces: cancel says so, back to standby", { hf.reply, notes[#notes], hf.label() }, { nil, "zulip voice: reply cancelled, back to standby", "voice control: standby (say attention or potato)" })
    hf.on = false
end

-- the streaming listener against the stand-in `wstt record`
local fake = vim.fn.getcwd() .. "/tests/fake/wstt"
config.voice.local_stt = { fake }
check("stream mode is on for wstt, off otherwise", { stream.enabled(), (function() config.voice.local_stt = { "other-stt" }; local r = stream.enabled(); config.voice.local_stt = { fake }; return r end)() }, { true, false })
local script, args = vim.fn.tempname(), vim.fn.tempname()
vim.env.WSTT_FAKE_SCRIPT, vim.env.WSTT_FAKE_ARGS, vim.env.WSTT_FAKE_FINAL = script, args, "final"
--- The partials one after the other; the last repeats once, as the real one does when nothing new was said (quiet).
local function partials(list)
    local out = vim.list_slice(list)
    out[#out + 1] = list[#list]
    vim.fn.writefile(out, script)
end
local function listen(buf)
    sent, notes = {}, {}
    hf.ctx = { compose = function() return buf end, step = function() end }
    hf.on, hf.command_until, hf.choice = false, nil, nil
    hf.toggle(hf.ctx)
    check("listener started", waited(function() return hf.on end), true)
end
local function stop()
    hf.toggle(hf.ctx)
    check("listener stopped", waited(function() return voice.listener == nil end), true)
end

do -- the command word alone opens command mode from the partial; in input mode it is text; the end word sends once quiet
    local buf = compose()
    partials({ "Potato." })
    listen(buf)
    check("command word alone: command mode", waited(function() return hf.command_until ~= nil end), true)
    check("with the language option unset", vim.fn.readfile(args)[1], "record --no-clipboard")
    stop()

    partials({ "Attention", "Attention hello world", "Attention hello world Potato", "Attention hello world Potato next Tomato" })
    listen(buf)
    check("command word then start word then end word: sent", waited(function() return #sent == 1 end), true)
    check("input mode never switched to command mode, the reply is the final wording", sent[1], "hello world Potato next")
    check("back to standby", { hf.reply, hf.label() }, { nil, "voice control: standby (say attention or potato)" })
    stop()
end

do -- the human's log: Chinese, "Tomato" seven times, more Chinese; then "tornado" in a later reply
    local buf = compose()
    local tomatoes = "Tomato, tomato, tomato, tomato, tomato, tomato, tomato."
    partials({ "Attention.", "Attention. 没错，没错。", "Attention. 没错，没错。 Tomato,", "Attention. 没错，没错。 " .. tomatoes, "Attention. 没错，没错。 " .. tomatoes .. " 过减速。" })
    listen(buf)
    check("stream: Chinese then tomato: sent", waited(function() return #sent == 1 end), true)
    check("stream: later Chinese did not cancel the send", sent[1], "没错，没错。")
    stop()
    local buf2 = compose("draft")
    partials({ "Attention.", "Attention. wrong words", "Attention. wrong words Torrido, torrido." })
    listen(buf2)
    check("stream: cancel word discards", waited(function() return vim.tbl_contains(notes, "zulip voice: reply cancelled, back to standby") end), true)
    check("stream: cancelled text gone, nothing sent", { lines(buf2), #sent, hf.reply }, { "draft", 0, nil })
    stop()
end

do -- a segment briefly missing from the partial (it is being transcribed) neither duplicates nor drops text
    local buf = compose()
    partials({ "Attention. one two three", "Attention. four", "Attention. one two three four five tomato" })
    listen(buf)
    check("stream: dip handled", waited(function() return #sent == 1 end), true)
    check("stream: text kept", sent[1], "one two three four five")
    stop()
end

do -- dictation: partials in the winbar, the final text goes in on stop
    local buf = compose()
    vim.api.nvim_set_current_buf(buf)
    partials({ "hello", "hello there" })
    vim.env.WSTT_FAKE_FINAL = "Hello there."
    voice.dictate(buf)
    check("dictation: partial heard", waited(function() return voice.session and voice.session.partial == "hello there" end), true)
    voice.stop_dictation()
    check("dictation: final text inserted", waited(function() return voice.session == nil end), true)
    check("dictation: text", lines(buf), "Hello there.")
end

if vim.env.DBG then for _, l in ipairs(voice.log_lines()) do print(l) end end
os.exit(failures == 0 and 0 or 1)
