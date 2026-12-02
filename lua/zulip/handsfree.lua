--- Hands-free voice control, as the web client's: the microphone stays open, a piece of speech starting with the start word
--- pauses reading and opens a reply that is typed live into the compose buffer; the end word followed by silence (or a long
--- silence) sends it and resumes reading. "<start word> next" and "<start word> back" skip.
local config = require("zulip.config")
local player = require("zulip.player")
local voice = require("zulip.voice")
local M = {
    --- Whether the listener is on.
    on = false,
    --- The open reply, or `nil`: `{ ctx, buf, base, text, timer, paused }`.
    reply = nil,
    --- The conversation of the buffer that switched it on: `{ compose = fn() -> buf }`.
    ctx = nil,
}
-- the piece was cut after a pause and transcribed before we get here, so the mic has been quiet already; arm() also waits while speech goes on
local END_QUIET_MS = 300
local START_ALIASES = { pause = { "pause", "paws", "pose", "pours", "paused", "pawz", "pulse", "pulls", "polls" } }

local function normalize(text)
    return vim.trim(text:lower():gsub("[^a-z0-9 ]+", " "):gsub("%s+", " "))
end

local function edit_distance(a, b)
    local d = {}
    for i = 0, #a do
        d[i] = { [0] = i }
    end
    for j = 1, #b do
        d[0][j] = j
    end
    for i = 1, #a do
        for j = 1, #b do
            d[i][j] = math.min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + (a:sub(i, i) == b:sub(j, j) and 0 or 1))
        end
    end
    return d[#a][#b]
end

M.edit_distance = edit_distance

--- A rough sound of `text`: c, q, ck as k, ph as f, z as s, x as ks, h dropped, vowels merged, doubled letters collapsed.
function M.phonetic(text)
    local s = text:lower():gsub("[^a-z]", "")
    s = s:gsub("ph", "f"):gsub("ck", "k"):gsub("[cq]", "k"):gsub("z", "s"):gsub("x", "ks"):gsub("h", ""):gsub("[aeiouy]", "a")
    return (s:gsub("(.)%1+", "%1"))
end

--- Whether `heard` sounds like `wanted`. Short words (sound of 4 letters or fewer) must match exactly, since fuzzy
--- matching them would catch ordinary words; longer ones tolerate an edit distance of a third of their length, at most 2,
--- and must start and end with the same sound ("times" and "tomorrow" are not "tomato"; the web app's matcher also checks the heard sound).
function M.sounds_like(heard, wanted)
    local a, b = M.phonetic(heard), M.phonetic(wanted)
    if a == "" or b == "" then
        return false
    end
    if #b <= 4 then
        return a == b and normalize(heard) == normalize(wanted)
    end
    return a:sub(1, 1) == b:sub(1, 1) and a:sub(-1) == b:sub(-1) and edit_distance(a, b) <= math.min(2, math.floor(#b / 3))
end

-- heard instead of a short command word: "potato" said alone came out as "Poor." (log 2026-11-28 10:25:43)
local COMMAND_ALIASES = { potato = { "poor", "pour", "tato", "potatoes", "potatos", "potado", "patato", "podado", "pertato" } }

--- Whether `heard` is the command word, a known mishearing of it, or sounds like it.
--- A mishearing that is also an ordinary word ("poor") counts only when `alone`: the whole piece was that one word.
function M.is_command_word(heard, alone)
    local want = normalize(config.voice.command_word)
    local w = normalize(heard)
    return w ~= "" and (M.sounds_like(w, want) or (alone and vim.list_contains(COMMAND_ALIASES[want] or {}, w)) or false)
end

local function words_of(text)
    return vim.split(vim.trim(text), "%s+", { trimempty = true })
end

--- `text` after leading start words (fuzzy, repeats collapsed), or `nil` when it does not start with one.
function M.after_start_word(text)
    local word = normalize(config.voice.start_word)
    local accepted = vim.list_extend({ word }, START_ALIASES[word] or {})
    local words, i = words_of(text), 1
    local function is_start(w)
        w = normalize(w)
        return w ~= "" and (vim.list_contains(accepted, w) or edit_distance(w, word) <= (#word >= 5 and 1 or 0) or M.sounds_like(w, word))
    end
    if not (words[1] and is_start(words[1])) then
        return nil
    end
    while words[i] and is_start(words[i]) do
        i = i + 1
    end
    return table.concat(words, " ", i)
end

--- `text` without a trailing end word ("over", "over over", "over and out"; other words match fuzzily), or `nil` when it has none.
function M.strip_end_word(text)
    local words = words_of(text)
    local norm = vim.tbl_map(normalize, words)
    local phrase = normalize(config.voice.end_word)
    local n = #norm
    if phrase == "over" then
        if n >= 3 and norm[n] == "out" and norm[n - 1] == "and" and norm[n - 2] == "over" then
            n = n - 2
        end
        local last = n
        while n > 0 and norm[n] == "over" do
            n = n - 1
        end
        if n < last then
            return table.concat(words, " ", 1, n)
        end
        local bare = text:match("^(.-)[%s%p]+[Oo]ver[%s%p]*$")
        return bare or (normalize(text) == "over" and "" or nil)
    end
    local k, last = #words_of(phrase), #words
    local function ends_here(upto)
        return upto >= k and (M.sounds_like(table.concat(words, " ", upto - k + 1, upto), phrase))
    end
    if not ends_here(last) then
        return nil
    end
    while ends_here(last) do
        last = last - k
    end
    return table.concat(words, " ", 1, last)
end

local function cancel_timer(reply)
    if reply.timer then
        reply.timer:stop()
        reply.timer:close()
        reply.timer = nil
    end
end

local arm
function arm(reply, ms, fn, now)
    cancel_timer(reply)
    reply.timer = vim.uv.new_timer()
    reply.timer:start(ms, 0, vim.schedule_wrap(function()
        if M.reply ~= reply then
            return
        end
        -- 🧑 (log 07:03:09) the empty timer closed the reply in the middle of a sentence: a timer only counts quiet time
        -- `now` (the end word just ended the partial): no waiting for an unchanged partial, which comes ~2 s later (🧑 "the end word detection has somewhat large delays")
        if not now and (voice.busy() or voice.quiet_ms() < 300) then
            return arm(reply, 300, fn)
        end
        fn()
    end))
end

--- Resume reading if the reply paused it.
local function resume(reply, waited)
    if reply.paused and player.run and player.run.paused then
        -- playback resumes only after the mic has been quiet (the human may still be talking), at most 5 s
        if voice.quiet_ms() < 700 and (waited or 0) < 5000 then
            return vim.defer_fn(function()
                resume(reply, (waited or 0) + 200)
            end, 200)
        end
        player.toggle_pause()
    end
end

--- Show the reply so far in its compose buffer.
local function show(reply)
    if vim.api.nvim_buf_is_valid(reply.buf) then
        local text = vim.trim(reply.base .. " " .. reply.text)
        vim.api.nvim_buf_set_lines(reply.buf, 0, -1, false, vim.split(text, "\n"))
    end
end

--- 🧑 "if I cancel it, it does not close the input box, so if I do anything else, it would use that buffer instead": a voice reply that ends
--- (cancelled, empty or sent) closes the compose window it opened and puts the cursor back where it was.
local function close_box(reply)
    if not reply.had_compose and vim.api.nvim_buf_is_valid(reply.buf) then
        for _, w in ipairs(vim.fn.win_findbuf(reply.buf)) do
            if #vim.api.nvim_list_wins() > 1 then pcall(vim.api.nvim_win_close, w, false) end
        end
    end
    if reply.from_win and vim.api.nvim_win_is_valid(reply.from_win) then
        pcall(vim.api.nvim_set_current_win, reply.from_win)
    end
end

--- Nothing was said after the start word: close and carry on.
local function close_empty(reply)
    M.reply = nil
    close_box(reply)
    voice.earcon("empty")
    resume(reply)
    player.paint()
end

--- The end word was followed by silence: send what was said, then resume.
local function finish(reply)
    if reply.sent then
        return
    end
    reply.sent = true
    M.reply = nil
    -- 🧑 2026-12-01 "It bounced back and forth between terminating a speech and not": the quiet-timer send left the utterance open, so each later partial still holding the end word opened and sent the reply again
    if reply.utt_id then
        M.done_id = reply.utt_id
    end
    local text = M.strip_end_word(reply.text) or reply.text
    reply.text = text
    show(reply)
    if not reply.done_sounded then   -- the end keyword played it already
        voice.earcon("done")
    end
    if text ~= "" and vim.api.nvim_buf_is_valid(reply.buf) then
        vim.api.nvim_buf_call(reply.buf, function()
            vim.cmd("silent write")
        end)
        voice.log("voice control: reply sent: %q", text)
        vim.notify("zulip voice: reply sent: " .. text)
    else
        voice.log("voice control: end word with nothing to send")
        vim.notify("zulip voice: nothing to send")
    end
    close_box(reply)
    resume(reply)
    player.paint()
end

--- Show the reply and arm its timers: the end word sends once quiet, else `long_silence_s`; nothing said closes it after `empty_s`.
local function after_text(reply)
    show(reply)
    local ms = M.strip_end_word(reply.text) and END_QUIET_MS or config.voice.long_silence_s * 1000
    if reply.text ~= "" and ms > 0 then
        arm(reply, ms, function()
            finish(reply)
        end, reply.end_seen)
    else
        arm(reply, config.voice.empty_s * 1000, function()
            close_empty(reply)
        end)
    end
    player.paint()
end

--- Add the piece `heard` to the reply. Once a piece ended with the end word, later pieces are ignored: the human
--- meant to send, and what follows is the end word repeated, misheard or noise (log 2026-11-28 10:36: "Tomato, tomato, ..."
--- then "过减速。" restarted the long-silence timer instead of sending).
local function add(reply, heard)
    if reply.end_seen then
        return voice.log("voice control: %q ignored, the end word was already said", heard)
    end
    reply.text = vim.trim(reply.text .. " " .. (M.after_start_word(heard) or heard))
    reply.end_seen = M.strip_end_word(reply.text) ~= nil
    after_text(reply)
end

local ORDINALS = { first = 1, one = 1, won = 1, ["1"] = 1, second = 2, two = 2, to = 2, too = 2, ["2"] = 2, third = 3, three = 3, ["3"] = 3 }
local CHOICE_MS = 15000
--- 🧑 "It doesn't ask me to choose one or two, and it ignores my saying number one": the answer's number may stand anywhere ("number one", "the first one", "一").
function M.choice_answer(text)
    local zh = { ["一"] = 1, ["二"] = 2, ["两"] = 2, ["三"] = 3 }
    for c, n in pairs(zh) do
        if text:find(c, 1, true) then return n end
    end
    for w in normalize(text):gmatch("%w+") do
        if ORDINALS[w] then return ORDINALS[w] end
    end
end

--- "switch to X" / "go to X": open the conversation like X; several alike: list the top 3 and wait for "first", "second" or "third".
local function switch_to(name)
    local switch = require("zulip.switch")
    local rows = require("zulip.sidebar").rows
    local found = switch.matches(name, rows)
    voice.log("voice control: switch to %q matches %s", name, table.concat(vim.tbl_map(function(r) return r.name end, vim.list_slice(found, 1, 3)), ", "))
    if #found == 0 then
        voice.earcon("error")
        return vim.notify("zulip voice: no conversation like " .. name, vim.log.levels.WARN)
    end
    local exact = #found == 1 or switch.squash(found[1].topic or found[1].name) == switch.squash(name)
    if exact then
        voice.earcon("done")
        return require("zulip.conversation").open(found[1])
    end
    M.choice = vim.list_slice(found, 1, 3)
    M.choice_until = vim.uv.now() + CHOICE_MS
    local spoken = {}
    for i, r in ipairs(M.choice) do spoken[#spoken + 1] = ("%d, %s"):format(i, (r.name:gsub(">", ""):gsub("_", " "))) end
    vim.notify("zulip voice: say the number:\n" .. table.concat(spoken, "\n"))
    voice.log("voice control: asking to choose: %s", table.concat(spoken, "; "))
    voice.say("Which one? " .. table.concat(spoken, ". ") .. ".")
end

--- `{ unit, delta }` when the whole utterance is a navigation command, else `nil`.
function M.navigation(text)
    local words = normalize(M.after_start_word(text) or text)
    local commands = {
        { "back", "chunk", -1 }, { "previous", "chunk", -1 }, { "again", "chunk", -1 }, { "repeat", "chunk", -1 },
        { "previous message", "message", -1 }, { "back message", "message", -1 }, { "last message", "message", -1 },
        { "next", "chunk", 1 }, { "skip", "chunk", 1 }, { "forward", "chunk", 1 },
        { "next message", "message", 1 }, { "skip message", "message", 1 },
    }
    for _, command in ipairs(commands) do
        if words == command[1] then
            return { command[2], command[3] }
        end
    end
end

--- The conversation name in "switch to X", "go to X" or "open X", else `nil`.
local function switch_target(rest)
    return normalize(rest):match("^switch to (.+)$") or normalize(rest):match("^go to (.+)$") or normalize(rest):match("^open (.+)$")
end

local function open(rest)
    local target = switch_target(rest)
    if target then
        return switch_to(target)
    end
    local ctx = M.ctx
    local from_win = vim.api.nvim_get_current_win()
    local had_compose = false
    for _, w in ipairs(vim.api.nvim_list_wins()) do
        -- the conversation buffers carry `zulip_conversation` too: only a compose buffer counts
        if vim.tbl_contains(vim.tbl_values(require("zulip.conversation").composes), vim.api.nvim_win_get_buf(w)) then had_compose = true end
    end
    local reply = { ctx = ctx, buf = ctx.compose(), base = "", text = "", paused = player.run ~= nil and not player.run.paused, from_win = from_win, had_compose = had_compose }
    if vim.api.nvim_buf_is_valid(reply.buf) then
        reply.base = vim.trim(table.concat(vim.api.nvim_buf_get_lines(reply.buf, 0, -1, false), "\n"))
    end
    local command = M.navigation(rest)
    if command then
        voice.log("voice control: navigation %s %d", command[1], command[2])
        if reply.paused then
            player.toggle_pause()
        end
        return ctx.step(command[1], command[2])
    end
    if reply.paused then
        player.toggle_pause()
    end
    M.reply = reply
    voice.earcon("ready")
    if rest ~= "" then
        add(reply, rest)
    else
        arm(reply, config.voice.empty_s * 1000, function()
            close_empty(reply)
        end)
    end
    player.paint()
end

local COMMAND_WINDOW_MS = 8000
-- the transcript of an on-device command word arrives within this long: it must not enter command mode a second time
local KWS_CONFIRM_MS = 6000
local CANCEL_PHRASES = { cancel = true, ["cancel that"] = true, ["never mind"] = true, ["scratch that"] = true, ["forget it"] = true }

--- Whether `text` ends in a cancel: its last sentence is a fixed phrase or only the cancel word (the web app's `endsWithCancel`),
--- or its last word is the cancel word even without a sentence break ("wrong words tornado": speech to text often puts no full stop there).
function M.ends_with_cancel(text)
    local last
    for sentence in text:gmatch("[^.!?]+") do
        if vim.trim(sentence) ~= "" then
            last = sentence
        end
    end
    if not last then
        return false
    end
    local words = require("zulip.commands").split(last)
    if CANCEL_PHRASES[table.concat(words, " ")] then
        return true
    end
    return #words > 0 and M.sounds_like(words[#words], config.voice.cancel_word)
end

--- `words` without a leading start word and command word, and whether the command word was there.
local function command_words(text)
    local commands = require("zulip.commands")
    local words = commands.split(M.after_start_word(text) or text)
    local found = false
    while words[1] and M.is_command_word(words[1], #words == 1) do
        table.remove(words, 1)
        found = true
    end
    return words, found
end

--- Discard the reply in progress: the draft goes back to what it was before the start word.
local function cancel_reply(reply)
    cancel_timer(reply)
    M.reply = nil
    reply.text = ""
    show(reply)
    voice.earcon("cancel")
    voice.log("voice control: reply discarded, compose buffer back to %q", reply.base)
    vim.notify("zulip voice: reply cancelled, back to standby")
    close_box(reply)
    resume(reply)
    player.paint()
end

local KWS_REPEAT_MS = 1500
-- no transcript of the end keyword's utterance by then: the reply reopens rather than posting a guess (the web app's END_CHECK_MS)
local VERIFY_MS = 8000

--- The end keyword was a false hit: the reply stays open with its text.
local function unverify(reply, why)
    if not reply.verifying then
        return
    end
    reply.verifying, reply.done_sounded = nil, nil
    cancel_timer(reply)
    voice.log("voice control: end word not confirmed (%s), the reply stays open", why)
    voice.earcon("ready")
    after_text(reply)
end

--- Open the conversation before the current one (voice "switch back", key `gvT`).
function M.switch_back()
    local previous = require("zulip.conversation").previous
    if previous then
        voice.earcon("done")
        return require("zulip.conversation").open(previous)
    end
    voice.earcon("error")
    vim.notify("zulip voice: no previous conversation")
end

--- Open the first other conversation in the list with unread messages (voice "next agent", key `gvn`).
function M.next_unread()
    local current = require("zulip.conversation").current
    -- 🧑 "It should switch to the top of the list ... not the one after the agent on the list ... the next highest priority thing":
    -- the first row of the sidebar (unread urgent, unread, then by priority) that is not the current conversation
    local row = vim.iter(require("zulip.sidebar").rows):find(function(r)
        return not (current and r.key == current.key)
    end)
    if row then
        voice.earcon("done")
        if (row.n_unread or 0) == 0 then vim.notify("zulip voice: nothing unread elsewhere; top of the list") end
        return require("zulip.conversation").open(row)
    end
    voice.earcon("error")
    vim.notify("zulip voice: no other conversation")
end

--- Run command-mode commands (the web app's grammar); returns true when something was understood.
local function run_commands(words)
    local commands = require("zulip.commands")
    local list, ignored = commands.parse(words, config.voice.cancel_word)
    local said, navs, own_sound = {}, {}, false
    for _, c in ipairs(list) do
        voice.log("voice control: command %s", vim.inspect(c, { newline = " ", indent = "" }))
        if c.kind == "nav" then
            local nav, ctx = c.nav, M.ctx
            navs[#navs + 1] = function()
                if player.run and player.run.paused then
                    player.toggle_pause()
                end
                if nav.restart then
                    player.restart_message()
                elseif nav.dir == 0 then
                    player.replay_chunk()
                else
                    for _ = 1, nav.count do
                        ctx.step(nav.whole and "message" or "chunk", nav.dir)
                    end
                end
            end
            said[#said + 1] = nav.restart and "from the start" or nav.dir == 0 and "again"
                or (nav.dir > 0 and "next" or "back") .. (nav.whole and " message" or "") .. (nav.count > 1 and (" " .. nav.count) or "")
        elseif c.kind == "pause" then
            if player.run and not player.run.paused then
                player.toggle_pause()
            end
            said[#said + 1] = "paused"
        elseif c.kind == "play" then
            if player.run then
                player.continue()
            else   -- nothing loaded (e.g. after a switch): continue this conversation's reading where it stopped
                local conv = require("zulip.conversation")
                local cur = conv.current
                if cur and conv.bufs[cur.key] then conv.resume_reading(conv.bufs[cur.key], cur) end
            end
            said[#said + 1] = "playing"
        elseif c.kind == "switch" then
            own_sound = true
            switch_to(c.name)
        elseif c.kind == "switch_back" then
            own_sound = true
            M.switch_back()
        elseif c.kind == "next_agent" then
            own_sound = true
            M.next_unread()
        elseif c.kind == "send_log" then
            voice.send_log()
            said[#said + 1] = "sending the log"
        elseif c.kind == "cancel" then
            if M.reply then
                cancel_reply(M.reply)
            end
        end
    end
    if #said > 0 then
        -- 🧑 (web) "It should, say. Back, with the number first, and then, start playing": the confirmation is spoken, then the navigation runs
        if not own_sound then   -- switching has its own sound: one sound per command
            voice.earcon("tick")
        end
        vim.notify("zulip voice: " .. table.concat(said, ", "))
        if player.run and not player.run.paused and #navs > 0 then
            player.toggle_pause()
        end
        local run_navs = function()
            for _, f in ipairs(navs) do
                f()
            end
        end
        if config.voice.say_commands then
            voice.say(table.concat(said, ", "), run_navs)
        else
            run_navs()
        end
    end
    if #list == 0 and #ignored > 0 then
        voice.earcon("error")
        vim.notify(("zulip voice: command not recognized: %q. Commands: next, back, skip backward N, restart, next message, previous message, next agent, switch back, switch to NAME, stop, play, %s"):format(table.concat(ignored, " "), config.voice.cancel_word))
    end
    return vim.tbl_map(function(c) return c.kind end, list)   -- the kinds run (empty: nothing recognized)
end

-- 🧑 mode beats, as in the web app: while a reply or command mode is open and nothing has been heard for 5 s, a low beat says the mode
-- (input: rising, command: two equal); never while reading aloud
local PULSE_MS = 5000
local last_sound_ms, pulse_timer = 0, nil
local function pulse_tick()
    local command_open = M.command_until and vim.uv.now() < M.command_until
    if not M.on or not (M.reply or command_open) then
        return
    end
    if player.run and not player.run.paused and player.run.state == "playing" then
        return
    end
    if voice.busy() then   -- the human is talking
        last_sound_ms = vim.uv.now()
        return
    end
    if vim.uv.now() - last_sound_ms >= PULSE_MS then
        last_sound_ms = vim.uv.now()
        voice.earcon(M.reply and "pulseInput" or "pulseCommand")
    end
end
function M.start_pulse()
    if not pulse_timer then
        pulse_timer = vim.uv.new_timer()
        pulse_timer:start(500, 500, vim.schedule_wrap(pulse_tick))
    end
end
function M.stop_pulse()
    if pulse_timer then
        pulse_timer:stop()
        pulse_timer:close()
        pulse_timer = nil
    end
end

--- Where to cut the listener's speech. Standby needs only a start or command word: short pieces, quick answers. Input mode
--- (a reply is open) wants long pieces, cut at long pauses, up to 10 s sized by how fast speech to text is (about 5 times its time per piece).
voice.pace = function()
    if M.reply then
        local max_s = config.voice.max_piece_s
        return 900, math.max(4, math.min(max_s, 5 * (voice.stt_ms or 2000) / 1000))
    end
    return 450, 4
end

voice.on_listener_stop = function()
    if M.on then
        voice.log("voice control stopped: the recorder ended")
        M.on = false
        M.stop_pulse()
        if M.reply then
            cancel_timer(M.reply)
            M.reply = nil
        end
        vim.notify("zulip voice: voice control stopped, the microphone recorder ended (see :ZulipVoiceLog)", vim.log.levels.WARN)
        voice.earcon("error")
        player.paint()
    end
end

--- A navigation command said inside a reply: keep the draft unsent and move.
local function leave_for_navigation(reply, command)
    voice.log("voice control: navigation %s %d inside a reply; draft kept, not sent", command[1], command[2])
    cancel_timer(reply)
    M.reply = nil
    if reply.paused and player.run and player.run.paused then
        player.toggle_pause()
    end
    voice.earcon("done")
    return reply.ctx.step(command[1], command[2])
end

--- Close command mode with the `empty` sound when its window ran out; speech that goes on (`M.stream` extends the window) re-arms it.
local function arm_command_timer()
    M.command_timer = M.command_timer or vim.uv.new_timer()
    M.command_timer:stop()
    M.command_timer:start(math.max(M.command_until - vim.uv.now(), 0) + 300, 0, vim.schedule_wrap(function()
        if not M.command_until then
            return
        end
        if vim.uv.now() < M.command_until then
            return arm_command_timer()
        end
        M.command_until = nil
        voice.earcon("empty")
        M.release_after_command({})
        player.paint()
    end))
end

--- Playback held by command mode continues unless a command took over playback (navigation, switching, pause, play).
function M.release_after_command(kinds)
    if not M.cmd_held then return end
    M.cmd_held = false
    for _, k in ipairs(kinds or {}) do
        if k == "nav" or k == "switch" or k == "switch_back" or k == "next_agent" or k == "pause" or k == "play" then
            if player.run then player.run.held, player.run.holders = false, nil end
            return
        end
    end
    voice.log("voice control: command mode over, playback continues")
    player.release()
end

--- Handle one transcribed piece of speech.
function M.heard(text)
    last_sound_ms = vim.uv.now()
    if not M.on or voice.session then
        return
    end
    if M.choice and vim.uv.now() > (M.choice_until or 0) then
        M.choice = nil
    end
    if M.choice then
        local n = M.choice_answer(text)
        voice.log("voice control: choice %q -> %s", text, tostring(n))
        if n and M.choice[n] then
            local pick = M.choice[n]
            M.choice = nil
            voice.earcon("done")
            return require("zulip.conversation").open(pick)
        end
        if M.ends_with_cancel(text) or normalize(text):match("^(no|cancel|never mind|none)") then
            M.choice = nil
            voice.earcon("cancel")
            return
        end
        -- anything else (noise, the command word) keeps the question open until it times out
        if not M.after_start_word(text) then return end
        M.choice = nil
    end
    -- 🧑 "We are still not at feature parity ... Do it": command mode (command word, then commands) and the cancel word, as in the web app
    -- 🧑 "enter command mode in the middle of the recognition in input mode, which should never happen": once input mode is open,
    -- a command word is plain text; only the cancel word still counts (below)
    local words, has_command_word = {}, false
    if not M.reply then
        words, has_command_word = command_words(text)
    end
    if not M.reply and (has_command_word or (M.command_until and vim.uv.now() < M.command_until)) then
        local was_in_command = M.command_until and vim.uv.now() < M.command_until
        M.command_until = nil
        -- 🧑 "If it's talking and I open the command mode, it keeps talking and everything overlaps": command mode holds playback
        if player.run and not player.run.held and player.run.state == "playing" then
            player.hold()
            M.cmd_held = true
            voice.log("voice control: playback held for command mode")
        end
        if #words == 0 then
            M.command_until = vim.uv.now() + COMMAND_WINDOW_MS
            arm_command_timer()
            if was_in_command and M.kws_command_at and vim.uv.now() - M.kws_command_at < KWS_CONFIRM_MS then
                return voice.log("voice control: the transcript of the on-device command word, already in command mode")
            end
            voice.log("voice control: command mode, waiting for a command")
            voice.earcon("command")
            vim.notify("zulip voice: command mode")
            return
        end
        local kinds = run_commands(words)
        M.release_after_command(kinds)
        -- the start word is an order to take down what follows: when it is no command, it is a reply, not noise
        local rest = M.after_start_word(text)
        if #kinds == 0 and rest and rest ~= "" and not M.ends_with_cancel(rest) then
            voice.log("voice control: the start word in command mode with no command after it, opening a reply with %q", rest)
            open(rest)
        end
        return player.paint()
    end
    if M.reply then
        if M.ends_with_cancel(text) then
            voice.log("voice control: cancel word, reply discarded")
            return cancel_reply(M.reply)
        end
    end
    local command = M.reply and M.navigation(text)
    if command then
        return leave_for_navigation(M.reply, command)
    end
    if M.reply then
        voice.log("voice control: reply open, adding %q", text)
        return add(M.reply, text)
    end
    local rest = M.after_start_word(text)
    voice.log("voice control: heard %q, start word %s", text, rest and ("matched, rest %q"):format(rest) or "not found, ignored")
    if rest then
        if M.ends_with_cancel(rest) then   -- "attention, some reply, cancel" in one breath: nothing is kept
            voice.log("voice control: start word and cancel word in one utterance, discarded")
            voice.earcon("cancel")
            return vim.notify("zulip voice: reply discarded")
        end
        open(rest)
    end
end

--- `text` without trailing words that have no Latin letters (speech to text noise such as a stray CJK word after the end word).
local function without_noise(text)
    local words = words_of(text)
    while #words > 0 and not words[#words]:find("%a") do
        words[#words] = nil
    end
    return table.concat(words, " ")
end

--- Whether the words of `new` are fewer and are the end of `old`: a segment of the take was briefly missing from the partial.
local function is_tail_of(old, new)
    local o, n = words_of(normalize(old)), words_of(normalize(new))
    if #n >= #o then
        return false
    end
    for i = 1, #n do
        if o[#o - #n + i] ~= n[i] then
            return false
        end
    end
    return true
end

--- Whether `new` is a revision or extension of `old` (same utterance, later wording): at least a third of the words of the shorter
--- one are in the other, or one is empty. Unrelated words mean a new stretch of speech.
function M.overlaps(old, new)
    local a, b = words_of(normalize(old)), words_of(normalize(new))
    if #a == 0 or #b == 0 then
        return true
    end
    local set, hits = {}, 0
    for _, w in ipairs(a) do set[w] = true end
    for _, w in ipairs(b) do
        if set[w] then hits = hits + 1 end
    end
    return hits * 3 >= math.min(#a, #b)
end

--- Handle the utterance so far from the streaming listener (`wstt record`, see `zulip.stream`): `utt` is everything said since
--- the last quiet and changes with each partial (about every 1.5 s); `quiet` is true when the speech stopped, and `utt` is then final.
--- Keywords act on the partials: the start word opens a reply, a lone command word opens command mode, the end word marks the reply
--- to be sent once quiet, the cancel word discards it. The reply text is the latest wording of the utterance, so the final one.
--- Anything else (a command with its words, a choice, "attention next") is handled by `M.heard` once quiet.
function M.stream(utt, id, quiet)
    last_sound_ms = vim.uv.now()
    if not M.on or voice.session or utt == "" then
        return
    end
    voice.log("voice control: stream %s, utterance %d: %q", quiet and "final" or "partial", id, utt)
    local reply = M.reply
    if M.done_id == id and not reply then   -- a keyword of this utterance already ended its reply: nothing more of it counts
        return
    end
    if M.command_until and vim.uv.now() < M.command_until then
        -- 🧑 (log 10:53) "Potato." then "Switch to terminal vids.": its final comes seconds after the words, past the window: speech going on keeps command mode open
        M.command_until = vim.uv.now() + COMMAND_WINDOW_MS
    end
    if not reply then
        local rest = M.after_start_word(utt)
        if #words_of(utt) == 1 and M.is_command_word(utt, true) then
            if M.early_id ~= id then   -- once per utterance: the command word alone opens command mode now, not after the pause
                M.early_id = id
                M.heard(utt)
            end
            return
        elseif M.command_until and vim.uv.now() < M.command_until or M.choice or not rest or M.navigation(rest) or switch_target(rest) or M.ends_with_cancel(rest) then
            if quiet then
                M.heard(utt)
                reply = M.reply
                if reply then   -- opened by `heard` with the first words
                    reply.done, reply.live, reply.utt_id = reply.text, "", id
                end
            end
            return
        end
        open("")
        reply = M.reply
        reply.done, reply.live, reply.utt_id = "", "", id
    end
    if reply.utt_id ~= id then
        reply.done, reply.live, reply.stash, reply.utt_id = vim.trim(reply.done .. " " .. (reply.stash or "") .. " " .. reply.live), "", nil, id
    end
    if M.ends_with_cancel(utt) then
        voice.log("voice control: cancel word, reply discarded")
        M.done_id = id
        return cancel_reply(reply)
    end
    local live = M.after_start_word(utt) or utt
    -- the same utterance came back with unrelated words (a segment is being transcribed, or the take moved on while nothing was
    -- heard): the earlier words stay in the reply, and go when the later wording has them again at its start
    if reply.stash and M.overlaps(reply.stash, table.concat(vim.list_slice(words_of(live), 1, #words_of(reply.stash)), " ")) then
        reply.stash = nil
    end
    if reply.utt_id == id and reply.live ~= "" and not reply.command and not M.overlaps(reply.live, live) and not is_tail_of(reply.live, live) then
        voice.log("voice control: the utterance changed to unrelated words, keeping the earlier ones: %q", reply.live)
        reply.stash = vim.trim((reply.stash or "") .. " " .. reply.live)
    end
    if reply.command and M.reply_command(reply, live, id, quiet) then
        return
    end
    local command = M.navigation(utt)
    if command and reply.done == "" then
        M.done_id = id
        return leave_for_navigation(reply, command)
    end
    local target = quiet and reply.done == "" and switch_target(live)
    if target then   -- "attention switch to X": the reply opened on the first words is dropped
        M.done_id = id
        cancel_timer(reply)
        M.reply = nil
        reply.text = ""
        show(reply)
        resume(reply)
        return switch_to(target)
    end
    if is_tail_of(reply.live, live) then
        return voice.log("voice control: partial lost its beginning (a segment is being transcribed), kept the longer text")
    end
    local text = vim.trim(reply.done .. " " .. (reply.stash or "") .. " " .. live)
    if reply.end_seen and not M.strip_end_word(text) then
        if M.strip_end_word(without_noise(text)) then   -- only non-Latin noise follows the end word
            return voice.log("voice control: %q ignored, the end word was already said", live)
        end
        voice.log("voice control: the end word was revised away, the human goes on: %q", live)   -- the send is cancelled by `after_text` below
    end
    reply.live, reply.text = live, text
    reply.end_seen = M.strip_end_word(text) ~= nil
    if reply.verifying then
        if reply.end_seen then   -- the transcript confirms the on-device end word: send at once
            M.done_id = id
            return finish(reply)
        end
        show(reply)
        return quiet and unverify(reply, "the final transcript has no end word") or nil
    end
    if reply.end_seen then
        voice.log("voice control: end word heard in %q, sending once quiet", text)
    end
    after_text(reply)
end

--- What the listener calls: a piece of speech (`M.heard`), or from the streaming listener the utterance so far.
function M.on_text(text, id, quiet)
    if id then
        return M.stream(text, id, quiet)
    end
    return M.heard(text)
end

--- The words before and after the first command word in `text`, or `nil` when it has none.
function M.split_command(text)
    local words = words_of(text)
    for i, w in ipairs(words) do
        if M.is_command_word(w, false) then
            return table.concat(words, " ", 1, i - 1), table.concat(words, " ", i + 1)
        end
    end
end

--- Back to input mode after command mode inside a reply (`sound` for the change, or `nil`).
local function leave_reply_command(reply, sound)
    reply.command = nil
    cancel_timer(reply)
    if sound then voice.earcon(sound) end
    voice.log("voice control: command mode over, back to the reply")
    after_text(reply)
end

local function arm_reply_command(reply)
    cancel_timer(reply)
    reply.timer = vim.uv.new_timer()
    reply.timer:start(math.max(reply.command and reply.command.until_ms - vim.uv.now() or 0, 0) + 300, 0, vim.schedule_wrap(function()
        if M.reply ~= reply or not reply.command then
            return
        end
        if vim.uv.now() < reply.command.until_ms then
            return arm_reply_command(reply)
        end
        leave_reply_command(reply, "empty")
    end))
end

--- The transcript `live` of the utterance `id` while the on-device command word opened command mode inside a reply: the words
--- before the command word stay reply text, those after it are commands (or, when it stands last, the next utterance is). A
--- transcript that never has the command word means the hit was false: the speech is reply text again. Returns true when handled.
function M.reply_command(reply, live, id, quiet)
    local cmd = reply.command
    cmd.until_ms = vim.uv.now() + COMMAND_WINDOW_MS
    local before, after = M.split_command(live)
    if before then
        cmd.confirmed, cmd.utt_id = true, id
        reply.live, reply.text = before, vim.trim(reply.done .. " " .. before)
        show(reply)
    elseif cmd.confirmed and cmd.utt_id ~= id then
        after = live   -- the next utterance after a lone command word is all commands
    else
        if quiet and not cmd.confirmed then
            leave_reply_command(reply, nil)
            voice.log("voice control: the transcript has no command word, the on-device hit was false")
            return false
        end
        return true
    end
    if not quiet or after == "" then
        arm_reply_command(reply)
        return true
    end
    local kinds = run_commands(require("zulip.commands").split(after))
    if vim.iter(kinds):any(function(k) return k == "nav" or k == "switch" or k == "switch_back" or k == "next_agent" end) then
        cancel_timer(reply)
        M.reply = nil
        return true
    end
    leave_reply_command(reply, nil)
    return true
end

--- The end keyword said in a reply: the end sound plays at once and the reply is sent when the transcript confirms the end word;
--- if the final transcript lacks it (or none comes in 8 s) the reply stays open with its text.
local function verify_end(reply)
    if reply.sent or reply.verifying then
        return
    end
    reply.verifying, reply.done_sounded = true, true
    voice.earcon("done")
    voice.log("voice control: end keyword on device, waiting for the transcript to confirm")
    if reply.end_seen then
        return finish(reply)
    end
    cancel_timer(reply)
    reply.timer = vim.uv.new_timer()
    reply.timer:start(VERIFY_MS, 0, vim.schedule_wrap(function()
        if M.reply == reply and reply.verifying then
            unverify(reply, "no transcript in time")
        end
    end))
end

--- What `wstt record` heard on the microphone, before its transcript: `word` is `ATTENTION` (start), `POTATO` (command), `TOMATO`
--- (end) or `TORNADO` (cancel), each acting only when it is the configured word. The partials keep running and confirm or correct:
--- see `M.stream`. `tr` is the listener's tracker.
local kws_at = {}
function M.kws(word, tr)
    local now = vim.uv.now()
    -- the same keyword twice in a row is one hit; another one may follow at once ("attention potato")
    if not M.on or voice.session or (kws_at[word] and now - kws_at[word] < KWS_REPEAT_MS) then
        return
    end
    kws_at[word] = now
    last_sound_ms = now
    local function is(role)
        return normalize(config.voice[role .. "_word"]) == word:lower()
    end
    local reply = M.reply
    local in_command = M.command_until and now < M.command_until
    local choosing = M.choice and now <= (M.choice_until or 0)
    voice.log("voice control: on-device keyword %s (reply %s, command mode %s)", word, tostring(reply ~= nil), tostring(in_command ~= nil and in_command ~= false))
    if word == "ATTENTION" and is("start") and not reply and not in_command and not choosing then
        open("")
        reply = M.reply
        if reply then
            reply.done, reply.live = "", ""
        end
    elseif word == "TORNADO" and is("cancel") then
        M.done_id = tr.id
        if reply then
            cancel_reply(reply)
        elseif choosing then
            M.choice = nil
            voice.earcon("cancel")
        elseif in_command then
            M.command_until = nil
            voice.earcon("cancel")
            M.release_after_command({})
            player.paint()
        end
    elseif word == "POTATO" and is("command") and not choosing then
        if reply then
            if reply.verifying or reply.sent or reply.command then
                return
            end
            reply.command = { until_ms = now + COMMAND_WINDOW_MS }
            voice.earcon("command")
            voice.log("voice control: command mode inside the reply, the words so far stay")
            arm_reply_command(reply)
            player.paint()
        elseif not in_command then
            M.heard(config.voice.command_word)
            M.kws_command_at = now
        end
    elseif word == "TOMATO" and is("end") then
        if reply and reply.command then
            leave_reply_command(reply, "ready")
        elseif reply then
            verify_end(reply)
        elseif in_command then
            M.command_until = nil
            voice.earcon("done")
            M.release_after_command({})
            player.paint()
        end
    end
end

--- Short state for the status line, or `nil` when off.
function M.label()
    if not M.on then
        return nil
    end
    if M.reply then
        return "voice control: INPUT mode"
    end
    if M.command_until and vim.uv.now() < M.command_until then
        return "voice control: COMMAND mode"
    end
    return "voice control: standby (say " .. config.voice.start_word .. " or " .. config.voice.command_word .. ")"
end

--- Stop the timers and mark voice control off without saving (a reload; `voice.shutdown` stops the listener); `M.toggle` starts it again.
function M.shutdown()
    M.stop_pulse()
    if M.command_timer then
        M.command_timer:stop()
        M.command_timer:close()
        M.command_timer = nil
    end
    if M.reply then
        cancel_timer(M.reply)
        M.reply = nil
    end
    M.on, M.command_until = false, nil
end

--- Turn the listener on or off; `ctx.compose()` returns the compose buffer of the conversation.
function M.toggle(ctx)
    if M.on then
        voice.log("voice control off")
        M.stop_pulse()
        require("zulip.state").save(false)
        M.on = false
        if M.reply then
            cancel_timer(M.reply)
            M.reply = nil
        end
        voice.unlisten()
        player.paint()
        return vim.notify("zulip voice: voice control off")
    end
    M.ctx = ctx
    voice.listen(M.on_text, function(err)
        if err then
            return vim.notify("zulip voice: " .. err, vim.log.levels.ERROR)
        end
        M.on = true
        M.start_pulse()
        require("zulip.state").save(true)
        voice.log("voice control on, start word %q, end word %q", config.voice.start_word, config.voice.end_word)
        voice.earcon("ready")
        player.paint()
        vim.notify(("zulip voice: voice control on; say \"%s\", finish a reply with \"%s\""):format(config.voice.start_word, config.voice.end_word))
    end, M.kws)
end

return M
