--- The sidebar after a session restore (`:restart`): `nvim --headless -u NONE -l tests/restart_layout.lua`.
--- The session leaves the sidebar's scratch buffer as a blank window of the wrong width; it becomes the sidebar again at its configured width, never a second one.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.o.columns = 200
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
require("zulip.api").request = function(_, _, _, cb) if cb then cb("offline") end return { kill = function() end } end
vim.notify = function() end
require("zulip").setup({ zuliprc = "/nonexistent", voice = { local_stt = {}, local_tts = {}, autoplay = false } })
local sidebar = require("zulip.sidebar")
sidebar.start_events = function() end
local fails = 0
local function ck(name, ok, info) if not ok then fails = fails + 1 print("FAIL " .. name .. ": " .. tostring(info)) end end
local function count_sidebars()
    local n = 0
    for _, w in ipairs(vim.api.nvim_list_wins()) do
        if vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "zulip" then n = n + 1 end
    end
    return n
end
-- the layout as the session restores it: three equal windows, no sidebar buffer
sidebar.toggle()
sidebar.save_layout()   -- what VimLeavePre writes
vim.cmd("wincmd l")
vim.cmd("only")
vim.cmd("enew")
vim.cmd("vsplit") vim.cmd("vsplit") vim.cmd("wincmd =")
local before = #vim.api.nvim_list_wins()
ck("three blank windows", before == 3 and count_sidebars() == 0)
vim.api.nvim_exec_autocmds("SessionLoadPost", {})
vim.wait(300, function() return count_sidebars() == 1 end, 10)
ck("exactly one sidebar", count_sidebars() == 1, count_sidebars())
ck("no extra window", #vim.api.nvim_list_wins() == before, #vim.api.nvim_list_wins())
local win = sidebar.window()
ck("at its configured width", win and vim.api.nvim_win_get_width(win) == config.sidebar_width, win and vim.api.nvim_win_get_width(win))
ck("fixed width", win and vim.wo[win].winfixwidth, "winfixwidth")
vim.cmd("wincmd =")
ck("stays narrow when windows are equalized", vim.api.nvim_win_get_width(win) == config.sidebar_width, vim.api.nvim_win_get_width(win))
-- a second load changes nothing
vim.api.nvim_exec_autocmds("SessionLoadPost", {})
vim.wait(100)
ck("not opened twice", count_sidebars() == 1, count_sidebars())
if fails > 0 then print(fails .. " failure(s)") vim.cmd("cquit 1") end
print("restart layout ok")
vim.cmd("qa!")
