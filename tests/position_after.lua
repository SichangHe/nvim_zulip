-- No message plays twice: after a chunk ends, a resume starts at the next one, not at the chunk just heard: `nvim --headless -u NONE -l tests/position_after.lua`.
-- The position is the voice core's (`nav.lua`, `zulip-voice/core/src/nav.rs`); the shell only reports what the audio did.
vim.opt.rtp:prepend(vim.fn.getcwd())
require("zulip.api").account = { user_id = 1 }
local nav = require("zulip.nav")
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
local shown = { unread = { [10] = true, [11] = true, [12] = true }, messages = {
    { id = 10, sender_id = 2, content = "One part.\n\nTwo part." },
    { id = 11, sender_id = 2, content = "" },
    { id = 12, sender_id = 2, content = "Three part." },
} }
nav.messages("k", shown)
local function resume() local o = nav.ask("k", "C") return o.play and { o.play.queue[1].id, o.play.queue[1].idx, o.play.seek } or "nothing" end
nav.event("k", "S 10 0") nav.event("k", "E 10 0") nav.event("k", "H")
check("next chunk of the same message", resume(), { 10, 1, 0 })
nav.event("k", "S 10 1") nav.event("k", "E 10 1") nav.event("k", "H")
check("first chunk of the next message (a silent message between is skipped)", resume(), { 12, 0, 0 })
nav.event("k", "S 12 0") nav.event("k", "P 700") nav.event("k", "Z") nav.event("k", "H")
check("paused mid-chunk: that chunk, from where it was paused", resume(), { 12, 0, 700 })
check("the audio of that chunk starts there; any other from its start", { nav.seek("k", 12, 0), nav.seek("k", 10, 0) }, { 700, 0 })
nav.event("k", "S 12 0") nav.event("k", "E 12 0") nav.event("k", "Q")
check("after the last chunk: nothing to resume", resume(), "nothing")
check("the previous message after the end is the one heard last (2026-12-10: it loaded nothing)", nav.ask("k", "N 1 -1 1 0 - 0").play.queue[1], { id = 12, idx = 0 })
-- a live reload from a plugin before the core kept positions: its `player.last` becomes the core's (once)
local blob = nav.from_last({ ["s > a b"] = { id = 10, idx = 1 }, k2 = { id = 12, idx = 0, done = true } })
nav.restore(blob)
nav.messages("s > a b", shown)
check("an old position resumes after the upgrade", (function() local o = nav.ask("s > a b", "C") return o.play and { o.play.queue[1].id, o.play.queue[1].idx } end)(), { 10, 1 })
os.exit(failures == 0 and 0 or 1)
