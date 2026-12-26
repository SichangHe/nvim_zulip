--- A second Neovim with the same account and state directory as its peers.
vim.opt.rtp:prepend(".")
local rc, dir, topic = unpack(arg)
require("zulip").setup({
    zuliprc = rc, update = { auto = false }, notify = { enabled = false }, voice = { autoplay = false },
})
local sidebar, conv = require("zulip.sidebar"), require("zulip.conversation")
sidebar.toggle()
local function row()
    return vim.iter(sidebar.rows or {}):find(function(r) return r.topic == topic end)
end
assert(vim.wait(5000, row))
conv.open(row())
assert(vim.wait(5000, function() return conv.shown[conv.bufs[row().key]] end))
local function signal(name) vim.fn.writefile({}, dir .. "/" .. name .. topic) end
local function wait(name, ms)
    return vim.wait(ms, function() return vim.fn.filereadable(dir .. "/" .. name) == 1 end, 10)
end
signal("ready")
assert(wait("go", 8000))
conv.compose(row(), { "answer " .. topic })
vim.cmd.write()
assert(conv.outbox_count() > 0)
signal("accepted")
assert(wait("online", 8000))
conv.outbox_flush()
assert(wait("stop", 45000))
vim.cmd("qa!")
