-- The core orders the thread list (`rank_threads`): `nvim --headless -u NONE -l tests/threads_order.lua`.
vim.opt.rtp:prepend(vim.fn.getcwd())
local ffi = require("ffi")
local lib = require("zulip.core").lib()
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then failures = failures + 1; print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want))) end
end
local h = lib.vs_new()
local function step(tag, text) return lib.vs_step(h, tag, text, #text, 0, 0, 0, 0, 1000) end
local function threads() local n = lib.vs_threads(h); return vim.split(ffi.string(lib.vs_out(), n), "\n") end
-- name, newest id, unread, priority, closed, urgent channel
step(18, table.concat({ "read_new\t9\t0\t\t0\t0", "unread_late\t3\t2\t\t0\t0", "unread_prio\t2\t1\t1\t0\t0", "urgent · u\t1\t1\t\t0\t1", "closed_quiet\t8\t0\t\t1\t0", "read_prio\t5\t0\t1\t0\t0" }, "\n"))
check("unread urgent, unread by priority then newest, read by priority then newest, closed quiet hidden", threads(), { "urgent · u", "unread_prio", "unread_late", "read_prio", "read_new" })
print(failures == 0 and "ok threads_order" or ("FAILED " .. failures))
