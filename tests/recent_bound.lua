-- 🧑 2026-12-19 "I asked for recordings of the past few minutes ... obviously not gigabytes of them": a recorder that nobody rotates
-- (no Neovim reads its list, as after a crash) keeps at most `WRAP` segment files. `nvim --headless -u NONE -l tests/recent_bound.lua`.
vim.opt.rtp:prepend(vim.fn.getcwd())
local config, recent = require("zulip.config"), require("zulip.recent")
if vim.fn.executable("ffmpeg") ~= 1 then print("skip: no ffmpeg") os.exit(0) end
config.voice.recent_input = { "-re", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=16000" }
recent.SEGMENT_S, recent.WRAP = 1, 3
local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")
local proc = vim.system(recent.cmd(dir .. "/run1", dir .. "/run1.csv"), { stdin = false })
vim.wait(8000)
proc:kill(15) proc:wait()
local segs = vim.fn.glob(dir .. "/run1-*.m4a", false, true)
local lines = #vim.fn.readfile(dir .. "/run1.csv")
print(("unrotated 8 s at 1 s segments: %d files kept, %d listed"):format(#segs, lines))
vim.fn.delete(dir, "rf")
if #segs > 3 or lines < 5 then print("FAIL") os.exit(1) end
print("ok")
