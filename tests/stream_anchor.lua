--- Replay of 2026-12-04 00:04-00:06 (nvim voice control): `nvim --headless -u NONE -l tests/stream_anchor.lua`.
--- A reply was sent after "tomato"; the next one, said after "Attention.", began with the old tail of the first ("axis as a. Horizontal line. And you need a ticks, tomato. Attention. ...")
--- and the new words were lost. The take's text is the whole take; an utterance longer than the anchor window must still start where the last one ended.
vim.opt.rtp:prepend(vim.fn.getcwd())
local stream = require("zulip.stream")
local fails = 0
local function ck(name, ok, info) if not ok then fails = fails + 1 print("FAIL " .. name .. ": " .. tostring(info)) end end
local tr = stream.tracker(0)
local now = 0
local out = {}
--- One partial, then the same again (quiet), as `wstt` repeats it: what the listener delivers is recorded.
local function say(text)
    now = now + 1500
    stream.feed(tr, text, now)
    now = now + 1500
    stream.feed(tr, text, now)
    if stream.is_quiet(tr, now, 4000) then
        local utt, id = stream.close(tr, now)
        out[#out + 1] = { id = id, utt = utt }
    end
end
local function grow(text) now = now + 1500 stream.feed(tr, text, now) end
local prefix = "Okay so for the figure I think you still keep the arrow heads large, and you use dashed. Lines or dotted lines for the zooming. and. Have the zoomed version use ellipse, ellipse as well. Tomato."
local t = prefix
say(t)
t = t .. " Attention. I think for the zoomed in. Ellipse. You still need the x axis as a. Horizontal line."
say(t)
t = t .. " And you need a ticks, tomato."
say(t)
t = t .. " Attention."
say(t)
local new = "You can probably pack the zoomed-in x-axis closer to the arrows. And shrink the ellipse a little bit. Ideally, you would also have. The shapes match between the two ellipses, and have the. Right end of the big ellipse connect directly to the small end to the small ellipse. And I think the x axis should warp at one hundred, and not extend. Forward to the right, tomato."
local words = vim.split(new, " ", { plain = true })
for n = 4, #words - 1, 6 do grow(t .. " " .. table.concat(words, " ", 1, n)) end
say(t .. " " .. new)
local last = out[#out]
ck("the new reply is the new words", last and last.utt == new, vim.inspect(last))
ck("nothing of the old reply in it", last and not last.utt:find("need the x axis", 1, true) and not last.utt:find("ticks", 1, true), vim.inspect(last))
-- the words already delivered are never delivered again
for _, o in ipairs(out) do
    for _, other in ipairs(out) do
        if o.id < other.id and #o.utt > 25 then ck("an utterance is not repeated in a later one", not other.utt:find(o.utt, 1, true), o.utt) end
    end
end
-- a take that is long since the last utterance (more than the old window of 80 words)
local long = {}
for i = 1, 150 do long[#long + 1] = "word" .. i end
local tr2 = stream.tracker(0)
tr, now, out = tr2, 0, {}
say("Start. Tomato.")
say("Start. Tomato. Attention.")
say("Start. Tomato. Attention. " .. table.concat(long, " ") .. " tomato.")
ck("a 150-word utterance comes whole", out[#out] and out[#out].utt == table.concat(long, " ") .. " tomato.", out[#out] and #out[#out].utt)

-- a recognizer with committed segments (`seg:` lines): position, not phrase search. The matcher is made to fail if it is used.
do
    local real = stream.utterance
    stream.utterance = function() error("phrase search used with committed segments") end
    local tr3 = stream.tracker(0)
    tr, now, out = tr3, 0, {}
    local committed_text = {}
    local function commit(i, text) committed_text[i] = text stream.commit(tr, i, text) end
    local function whole(tail_text)
        local parts = {}
        for i = 0, #committed_text do parts[#parts + 1] = committed_text[i] end
        if tail_text and tail_text ~= "" then parts[#parts + 1] = tail_text end
        return table.concat(parts, " ")
    end
    -- the replayed log: a reply, "Attention.", then a long reply; segments commit at the pauses
    commit(0, prefix)
    say(whole(""))
    local a = "Attention. I think for the zoomed in. Ellipse. You still need the x axis as a. Horizontal line. And you need a ticks, tomato."
    grow(whole(a)) grow(whole(a))
    local utt = stream.close(tr, now)
    ck("segments: the first reply", utt == a, utt)
    commit(1, a)
    say(whole("Attention."))
    ck("segments: the start word alone", out[#out] and out[#out].utt == "Attention.", vim.inspect(out[#out]))
    commit(2, "Attention.")
    for n = 4, #words - 1, 6 do grow(whole(table.concat(words, " ", 1, n))) end
    say(whole(new))
    ck("segments: the new reply is exactly the new words", out[#out] and out[#out].utt == new, vim.inspect(out[#out]))
    commit(3, new)
    -- a revised tail does not move what was consumed; a long take of thousands of words keeps working
    for i = 4, 400 do commit(i, "filler words number " .. i .. " go on and on for twenty words in this committed segment of the take, nothing more") end
    say(whole(""))
    local again = out[#out]
    say(whole("Attention. Hello there. Tomato."))
    ck("segments: after 400 committed segments the next utterance is only the new one", out[#out].utt == "Attention. Hello there. Tomato.", out[#out].utt)
    -- a partial that lacks a segment still being transcribed changes nothing
    local before = out[#out].id
    stream.feed(tr, "short", now)
    ck("segments: a partial missing committed text is ignored", tr.utt == "", tr.utt)
    -- the tail commits worded a little differently: the consumed position moves with it
    local tr4 = stream.tracker(0)
    tr, now, out = tr4, 0, {}
    committed_text = {}
    stream.commit(tr, 0, "one two three four")
    stream.feed(tr, "one two three four", 1)
    stream.feed(tr, "one two three four five six", 2)
    stream.close(tr, 3)   -- consumed through "six"
    stream.commit(tr, 1, "five six")
    local u = stream.feed(tr, "one two three four five six seven eight", 4)
    ck("segments: consumed position survives a commit", u == "seven eight", u)
    stream.utterance = real
end
do -- the parser reads `seg:` lines, and still reads partials and keywords around them
    local parse = stream.parser()
    local items = parse("recording; press Control-C to finish\n\r\27[2Khello wor\nseg: 3 12.500 hello world\n\r\27[2Kmore\nkws: TOMATO t=1.000\n")
    local kinds = {}
    for _, it in ipairs(items) do kinds[#kinds + 1] = it.kind end
    ck("parser: seg line", vim.deep_equal(kinds, { "ready", "partial", "seg", "partial", "kws" }), vim.inspect(kinds))
    ck("parser: seg fields", items[3] and items[3].index == 3 and items[3].text == "hello world" and items[3].seconds == 12.5, vim.inspect(items[3]))
end
do -- a takeover after a reload: an old tracker (without segment fields) holding a take with an old "tornado" delivers only new words afterwards
    local old = { base = {}, text = "", utt = "", id = 206, same = 0, changed_ms = 0 }
    old.text = "Please do this. Tornado. And tell the audience about the arrows. Tomato."
    local tr5 = stream.adopt(old, 5000)
    now = 5000
    local u0 = stream.feed(tr5, old.text, 6000)
    ck("takeover: the old take is not delivered again", u0 == "", u0)
    local u1 = stream.feed(tr5, old.text .. " Attention. New words here.", 7500)
    ck("takeover: only the new words, no old tornado", u1 == "Attention. New words here." and not u1:lower():find("tornado"), u1)
end
if fails > 0 then print(fails .. " failure(s)") vim.cmd("cquit 1") end
print("stream anchor ok")
vim.cmd("qa!")
