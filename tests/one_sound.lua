-- One sound owner (2026-12-06): every sound is an event of the voice core's queue; the plugin plays one at a time what the core says and reports when it ended.
-- `ZULIP_VOICE_CORE_LIB=path/to/libvoice_core.so nvim --headless -u NONE -l tests/one_sound.lua`
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local voice, hf, audio = require("zulip.voice"), require("zulip.handsfree"), require("zulip.audio")
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
vim.notify = function() end
local ok, lib = pcall(require("zulip.core").lib)
if not ok or not pcall(function() return lib.vs_owns_sounds end) then print("SKIP one sound: the voice core library loaded has no vs_owns_sounds"); os.exit(0) end
local played, ends, waiting = {}, {}, 0
voice.play_earcon = function(kind, then_do) played[#played + 1] = kind; ends[#ends + 1] = then_do end
local cues = {
    ["The message was updated."] = "updated",
    ["Playback was interrupted."] = "interrupted",
    ["Something went wrong."] = "error",
    ["The service is rate limited. Please wait."] = "limited",
    ["The app was reloaded."] = "reload",
}
voice.say = function(text, then_do) played[#played + 1] = cues[text] or text; ends[#ends + 1] = then_do end
voice.play_loading = function(done)
    waiting = waiting + 1
    audio.play({ max_ms = 100000 }, function(fin) return function() waiting = waiting - 1; fin(); done() end end)
end
local function settle() vim.wait(60, function() return false end) end
local function finish_current() local f = table.remove(ends, 1); if f then f() end settle() end

-- two cues: one plays at a time, in order
voice.earcon("updated"); voice.earcon("interrupted"); settle()
check("the second cue waits for the first", played, { "updated" })
finish_current()
check("it plays when the first reported its end", played, { "updated", "interrupted" })
finish_current()

-- the waiting sound (the core's, 150 ms after the player reports loading) yields to a cue, and comes back after it
hf.loading(true); vim.wait(400, function() return waiting > 0 end, 10)
check("the waiting sound plays on an empty line", waiting, 1)
voice.earcon("updated"); settle()
check("a cue cuts the waiting sound", { waiting, played[#played] }, { 0, "updated" })
finish_current()
check("the waiting sound comes back after the cue", waiting, 1)
voice.earcon("error"); settle()
check("the generic error cue plays nothing (🧑 \"something went wrong. That's useless.\")", { waiting, played[#played] }, { 1, "updated" })

-- a control word drains the queue at once: what waited never plays
hf.step(2, "", 1)   -- voice control on
voice.earcon("updated"); voice.earcon("limited"); voice.earcon("reload"); settle()
local before = #played
hf.step(4, "", 2, 0)   -- the command word ("tornado")
settle()
check("the waiting sound and the queued cues are gone after a control word", waiting, 0)
for _ = 1, 4 do finish_current() end
local heard = vim.list_slice(played, before + 1)
check("no queued cue played after the control word", vim.tbl_contains(heard, "limited") or vim.tbl_contains(heard, "reload"), false)

-- a switch by hand is announced through the core, and dropped in a session (the screen shows it)
check("announce goes to the core", hf.announce("alpha"), true)
-- 🧑 2026-12-13 "it doesn't play. starting indicator sound some of the times": the log shows every sound the core asked for and its end
local log = table.concat(voice.log_lines(), "\n")
check("a sound is logged when the core asks for it", log:find("sound %d+: say The message was updated") ~= nil, true)
check("its end is logged", log:find("sound %d+ ended") ~= nil, true)
if failures > 0 then print("FAILED " .. failures); os.exit(1) end
print("one sound ok")
os.exit(0)
