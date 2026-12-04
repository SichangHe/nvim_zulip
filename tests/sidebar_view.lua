--- The sidebar's view does not move on updates: `nvim --headless -u NONE -l tests/sidebar_view.lua`.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local api, sidebar = require("zulip.api"), require("zulip.sidebar")
api.account = { user_id = 1, site = "https://x.y" }
sidebar.start_events = function() end
vim.notify = function() end
local rows = {}
for i = 1, 80 do rows[i] = { key = i .. "/t", name = "c > t" .. i, stream_id = i, channel = "c", topic = "t" .. i, newest_id = i, n_unread = 0 } end
sidebar.buf = vim.api.nvim_create_buf(false, true)
vim.cmd("vsplit") vim.api.nvim_win_set_buf(0, sidebar.buf)
sidebar.rows = rows
vim.cmd("resize 10")
local win = vim.api.nvim_get_current_win()
vim.api.nvim_buf_set_lines(sidebar.buf, 0, -1, false, vim.tbl_map(function(r) return r.name end, rows))
vim.fn.winrestview({ topline = 30, lnum = 35 })
local before = vim.api.nvim_win_call(win, vim.fn.winsaveview)
for n = 1, 20 do
    sidebar.apply_event({ type = "message", flags = {}, message = { id = 1000 + n, type = "stream", stream_id = 50 + (n % 5), subject = "t" .. (50 + (n % 5)), display_recipient = "c", sender_id = 2, sender_full_name = "P", timestamp = 0, content = "x" } })
end
local after = vim.api.nvim_win_call(win, vim.fn.winsaveview)
local key = sidebar.rows[after.lnum].key
local fails = 0
if after.topline ~= before.topline then fails = fails + 1 print("FAIL topline", before.topline, after.topline) end
if key ~= "35/t" then fails = fails + 1 print("FAIL cursor left its conversation", key) end
if fails > 0 then vim.cmd("cquit 1") end
print("sidebar view ok")
vim.cmd("qa!")
