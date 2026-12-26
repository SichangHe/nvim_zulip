--- A broken second lock must not keep the first reply locked on the next recovery attempt.
vim.opt.rtp:prepend(".")
vim.env.XDG_STATE_HOME = vim.fn.tempname()
local store = require("zulip.outbox_store")
require("zulip.api").account = { site = "https://x.y", user_id = 1 }
local path = store.path()
local bad = path .. "." .. vim.fn.sha256("second")
vim.fn.mkdir(bad, "p")
local function record(id)
    return table.concat({ id, "s:10:alpha", "0", "1000", "1", id }, "\31")
end
local blob = record("first") .. "\29" .. record("second")
vim.fn.writefile({ blob }, path, "b")
assert(not pcall(store.restore, function() error("unexpected partial recovery") end))
assert(vim.uv.fs_rmdir(bad))
local recovered = {}
store.restore(function(rec) recovered[#recovered + 1] = rec end)
assert(table.concat(recovered, "\29") == blob, vim.inspect(recovered))
store.shutdown()
print("outbox store ok")
