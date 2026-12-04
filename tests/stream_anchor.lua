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
if fails > 0 then print(fails .. " failure(s)") vim.cmd("cquit 1") end
print("stream anchor ok")
vim.cmd("qa!")
