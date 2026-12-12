-- 🧑 2026-12-12 "There's this notification sound that is something went wrong. That's useless." and "all the problems should be sentences instead of. Beeping":
-- "previous conversation" with none and "next conversation" with no other one are said as sentences by the core (cues `no_previous`, `no_other`);
-- the generic `error` cue plays nothing at all. `ZULIP_VOICE_CORE_LIB=... nvim --headless -u NONE -l tests/problem_cues.lua`
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local voice, hf = require("zulip.voice"), require("zulip.handsfree")
vim.notify = function() end
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
local heard = {}
voice.say = function(text, then_do) heard[#heard + 1] = "say: " .. text; vim.schedule(function() then_do(true) end) end
voice.play_earcon = function(kind, then_do) heard[#heard + 1] = "tone: " .. kind; if then_do then vim.schedule(then_do) end end
local function settle() vim.wait(150, function() return false end, 10) end
require("zulip.conversation").previous = nil
require("zulip.sidebar").rows = {}
hf.switch_back(); settle()
check("no previous conversation is a sentence", heard, { "say: There is no previous conversation." })
hf.next_unread(); settle()
check("no other conversation is a sentence", heard[2], "say: There is no other conversation.")
voice.earcon("error"); settle()
check("the generic error cue plays nothing", #heard, 2)
for _, name in ipairs({ "upload_failed", "transcribe_failed" }) do voice.earcon(name); settle() end
check("upload and transcription failures are sentences", { heard[3], heard[4] }, { "say: The upload failed.", "say: The transcription failed." })
if failures > 0 then print("FAILED " .. failures); os.exit(1) end
print("problem cues ok")
os.exit(0)
