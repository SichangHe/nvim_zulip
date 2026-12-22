-- 🧑 2026-12-22 idle loading sound: a sound started over a playing one stops the old one. `nvim --headless -u NONE -l tests/sound_replaces.lua`
vim.opt.rtp:prepend(".")
local audio = require("zulip.audio")
local stopped = 0
audio.play({ max_ms = 600000 }, function() return function() stopped = stopped + 1 end end)
audio.play({}, function() return function() end end)
if stopped ~= 1 then print("FAIL old sound not stopped"); os.exit(1) end
print("sound replaces ok")
