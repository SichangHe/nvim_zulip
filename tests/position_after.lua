-- No message plays twice: after a chunk ends, a resume starts at the next one, not at the chunk just heard: `nvim --headless -u NONE -l tests/position_after.lua`.
vim.opt.rtp:prepend(vim.fn.getcwd())
local player = require("zulip.player")
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
local run = { items = { { n = 2, message = { id = 10 } }, { n = 0, message = { id = 11 } }, { n = 1, message = { id = 12 } } } }
check("next chunk of the same message", player.position_after(run, 0), { id = 10, idx = 1 })
check("first chunk of the next message (a silent message between is skipped)", player.position_after(run, 1), { id = 12, idx = 0 })
check("after the last chunk: done", player.position_after(run, 2), { done = true })
os.exit(failures == 0 and 0 or 1)
