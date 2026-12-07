-- wstt ending a clip tells the core (`ClipEnd`, event tag 23), so a noise clip does not hold reading until its transcript is back:
-- `nvim --headless -u NONE -l tests/clip_end.lua`. The tag goes out only for an utterance whose onset the core was told, and only while voice control is on.
vim.opt.rtp:prepend(vim.fn.getcwd())
local hf = require("zulip.handsfree")
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
local sent = {}
hf.step = function(tag, text, a) sent[#sent + 1] = { tag, a } end
hf.on = false
hf.clip_end(1)
check("voice off sends nothing", sent, {})
hf.on = true
hf.clip_end(1)
check("no onset sent yet", sent, {})
hf.clip_end(nil)
check("no utterance", sent, {})
-- the parser reports the committed segment that makes the shell send it
local stream = require("zulip.stream")
local items = stream.parser()("seg: 0 1.50 hello there\n")
check("a committed segment is an item", items[1] and items[1].kind, "seg")
if failures > 0 then print("FAILED " .. failures); os.exit(1) end
print("clip_end ok")
os.exit(0)
