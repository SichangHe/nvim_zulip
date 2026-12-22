-- 🧑 2026-12-22 "The web app has the habit of random. Playing loading sound. I think the Neovim plugin does the same thing. It's just idle.":
-- an event raised while the plugin carries out a step's actions (here the player says "no longer loading" from inside the start of the waiting sound) waits for the rest of
-- that step. Run at once, the core's `stop_sound` for it came before the waiting sound started, and the ringback then played on, stopped by nothing.
-- `ZULIP_VOICE_CORE_LIB=path/to/libvoice_core.so nvim --headless -u NONE -l tests/nested_stop.lua`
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
if not ok or not pcall(function() return lib.vs_owns_sounds end) then print("SKIP nested stop: the voice core library loaded has no vs_owns_sounds"); os.exit(0) end
local waiting, once = 0, true
voice.play_loading = function(done)
    if once then once = false; hf.loading(false) end   -- the player's report, from inside the start of the waiting sound
    waiting = waiting + 1
    audio.play({ max_ms = 100000 }, function(fin) return function() waiting = waiting - 1; fin(); done() end end)
end
hf.loading(true); vim.wait(400, function() return not once end, 10)
check("the waiting sound was asked for", once, false)
vim.wait(300, function() return false end)
check("the waiting sound the core stopped is not playing", waiting, 0)
-- and the core can start and stop it again
hf.loading(true); vim.wait(400, function() return waiting > 0 end, 10)
check("the waiting sound starts again", waiting, 1)
hf.loading(false); vim.wait(100, function() return false end)
check("and stops again", waiting, 0)
if failures > 0 then os.exit(1) end
print("ok nested stop")
