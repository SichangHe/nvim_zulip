-- A recorder that dies by itself never turns voice control off: `nvim --headless -u NONE -l tests/mic_lost.lua`.
-- The loss is told once (core `MicLost`, tag 24), the stream starts again with a growing delay, and the first output after it tells `MicBack` (tag 25).
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
vim.notify = function() end
local voice, hf, stream = require("zulip.voice"), require("zulip.handsfree"), require("zulip.stream")
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then failures = failures + 1 print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want))) end
end
local tags, earcons = {}, {}
hf.step = function(tag) if tag ~= 0 then tags[#tags + 1] = tag end end   -- tag 0: the config pushed when the core starts
voice.earcon = function(name) earcons[#earcons + 1] = name end
hf.on = true
voice.MIC_RETRY_MS, voice.MIC_RETRY_MAX_MS = 50, 120
voice.STREAM_DEAD_MS = math.huge
local starts, handlers = 0, nil
stream.start = function(_, h) starts = starts + 1 handlers = h return { handlers = h, kill = function() end, write = function() end } end
voice.listen_stream(function() end, function() end, nil)
check("one start", starts, 1)
-- the recorder fails twice in a row
handlers.on_exit({ code = 2, stderr = "wstt serve closed the connection" })
check("voice control still on after the recorder ended", hf.on, true)
check("lost once, told once", #tags + #earcons, 1)
vim.wait(2000, function() return starts == 2 end, 10)
check("started again", starts, 2)
handlers.on_exit({ code = 2, stderr = "" })
check("still on after the second failure", hf.on, true)
check("the same loss is not told again", #tags + #earcons, 1)
vim.wait(2000, function() return starts == 3 end, 10)
check("started a third time", starts, 3)
handlers.on_output()
check("back: told", #tags + #earcons, 2)
check("back: loss cleared", voice.mic_lost, nil)
-- the human turns it off: no restart
handlers.on_exit({ code = 2, stderr = "" })
voice.unlisten()
hf.on = false
vim.wait(300, function() return starts > 3 end, 10)
check("no restart once voice control is off", starts, 3)
if failures > 0 then print("FAILED " .. failures) os.exit(1) end
print("mic_lost ok")
os.exit(0)
