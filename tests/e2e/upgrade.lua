vim.opt.rtp:prepend(".")
local notices = {}
vim.notify = function(msg) notices[#notices + 1] = msg end
require("zulip").setup({ zuliprc = arg[1], update = { auto = false }, voice = { autoplay = false } })
local api = require("zulip.api")
api.connect(arg[1], function(err) assert(not err, err) end)
assert(vim.wait(3000, function() return api.account ~= nil end))
require("zulip.outbox").online()
local text = table.concat(notices, "\n")
if arg[2] == "1" then
    assert(text:find("ZulipRecover") and text:find("missing") and text:find("beta"), text)
    for i, expected in ipairs({ "first\nline", "second" }) do
        vim.ui.select = function(items, opts, choose)
            assert(#items == 2)
            assert(opts.format_item(items[i]):find(i == 1 and "alpha" or "42"))
            choose(items[i])
        end
        vim.cmd.ZulipRecover()
        assert(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n") == expected)
        assert(vim.api.nvim_buf_get_name(0):find(i == 1 and "alpha" or "42"))
        vim.api.nvim_buf_set_lines(0, 0, -1, false, { "edited" })
    end
else
    assert(not text:find("ZulipRecover") and not text:find("missing"), text)
end
vim.cmd("qa!")
