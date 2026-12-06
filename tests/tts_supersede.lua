-- local_tts queue: a waited-for job goes ahead of look-ahead, and supersede drops stale look-ahead: `nvim --headless -u NONE -l tests/tts_supersede.lua`
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local tts = require("zulip.local_tts")
local failures = 0
local function check(name, ok, detail)
    if not ok then failures = failures + 1; print(("FAIL %s %s"):format(name, detail or "")) end
end
config.voice.local_tts = { vim.fn.getcwd() .. "/tests/fake/wtts" }
local order = {}
local function ask(name, opts)
    tts.tts({ name }, 0, function(err) table.insert(order, name .. (err and (":" .. err) or "")) end, opts)
end
tts.warm()
-- look-ahead A (on the engine at once), B, C wait; F is waited for and must overtake B and C
ask("A"); ask("B"); ask("C"); ask("F", { trace = true })
vim.wait(20000, function() return #order == 4 end)
check("front job overtakes waiting look-ahead", vim.deep_equal(order, { "A", "F", "B", "C" }), vim.inspect(order))
-- supersede: A runs, B and C are dropped, A is no longer waited for, F answers
order = {}
ask("A"); ask("B"); ask("C")
tts.supersede()
ask("F", { trace = true })
vim.wait(20000, function() return #order == 4 end)
check("F answered last", order[4] == "F", vim.inspect(order))
table.sort(order, function(x, y) return x < y end)
check("stale look-ahead is superseded at once", vim.deep_equal(order, { "A:superseded", "B:superseded", "C:superseded", "F" }), vim.inspect(order))
-- the engine still works after a dropped in-flight job (its answer is discarded)
order = {}
ask("G")
vim.wait(20000, function() return #order == 1 end)
check("engine usable after superseding", vim.deep_equal(order, { "G" }), vim.inspect(order))
tts.stop()
print(failures == 0 and "tts_supersede ok" or ("%d failures"):format(failures))
os.exit(failures == 0 and 0 or 1)
