vim.g.zulip_handsfree_legacy = true   -- these tests drive the old implementation (`handsfree_legacy`, the fallback for a voice core without `vs_new`); `tests/core_voice.lua` covers the shell
-- Offline tests of the 2026-11-30 fixes (input box closes on cancel, choosing by number): `nvim --headless -u NONE -l tests/fixes_box.lua`.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local voice, hf = require("zulip.voice"), require("zulip.handsfree")
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
vim.notify = function() end
config.voice.start_word, config.voice.end_word, config.voice.command_word, config.voice.cancel_word = "attention", "tomato", "potato", "tornado"
voice.earcon = function() end
voice.say = function(_, then_do) if then_do then then_do() end end

-- 🧑 "it ignores my saying number one"
check("choice answers", { hf.choice_answer("Number one."), hf.choice_answer("the second one"), hf.choice_answer("Three"), hf.choice_answer("一"), hf.choice_answer("Potato.") }, { 1, 2, 3, 1, nil })

-- 🧑 "if I cancel it, it does not close the input box"
do
    local main = vim.api.nvim_get_current_win()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.b[buf].zulip_conversation = { key = "t" }
    hf.on, hf.reply, hf.choice = true, nil, nil
    hf.ctx = { step = function() end, compose = function()
        vim.cmd("belowright split"); vim.api.nvim_win_set_buf(0, buf); return buf
    end }
    hf.heard("Attention, hello there")
    check("input box opened", #vim.fn.win_findbuf(buf), 1)
    hf.heard("tornado")
    check("cancel closes the input box", #vim.fn.win_findbuf(buf), 0)
    check("cursor back in the window it came from", vim.api.nvim_get_current_win(), main)
end

-- 🧑 "If it's talking and I open the command mode, it keeps talking and everything overlaps"
do
    local player = require("zulip.player")
    local held, released = 0, 0
    local real_hold, real_release = player.hold, player.release
    player.hold = function() held = held + 1; if player.run then player.run.held = true end end
    player.release = function() released = released + 1 end
    player.run = { state = "playing", held = false }
    hf.on, hf.reply, hf.choice, hf.command_until = true, nil, nil, nil
    hf.heard("Potato.")
    check("command mode holds playback", held, 1)
    hf.release_after_command({})
    check("no command: playback continues", released, 1)
    player.run = { state = "playing", held = false }
    hf.heard("Potato.")
    hf.release_after_command({ "nav" })
    check("navigation takes over: no release", released, 1)
    player.hold, player.release, player.run, hf.command_until = real_hold, real_release, nil, nil
end

-- 🧑 "If I say switch to paper writeup, it shouldn't give me the option of urgent paper writeup"
do
    local switch = require("zulip.switch")
    local rows = { { name = "AMH > paper_writeup", topic = "paper_writeup" }, { name = "urgent > paper_writeup", topic = "paper_writeup" }, { name = "urgent > only_here", topic = "only_here" } }
    local names = function(q) return vim.tbl_map(function(r) return r.name end, switch.matches(q, rows)) end
    check("no urgent copy unless said", names("paper writeup"), { "AMH > paper_writeup" })
    check("urgent when said", vim.tbl_contains(names("urgent paper writeup"), "urgent > paper_writeup"), true)
    check("urgent when nothing else", names("only here"), { "urgent > only_here" })
end

-- 🧑 "It should switch to the top of the list ... not the one after the agent on the list"
do
    local sidebar, conv = require("zulip.sidebar"), require("zulip.conversation")
    local opened
    local real_open, real_rows, real_current = conv.open, sidebar.rows, conv.current
    conv.open = function(row) opened = row.key end
    sidebar.rows = { { key = "top", n_unread = 0 }, { key = "cur", n_unread = 0 }, { key = "after", n_unread = 2 } }
    conv.current = { key = "cur" }
    hf.next_unread()
    check("switch next goes to the top of the list", opened, "top")
    conv.open, sidebar.rows, conv.current = real_open, real_rows, real_current
end

-- 🧑 "I think I should talk to Stock Loss Swap, but there's no such thread on my side": open tasks quiet for days still get a row
do
    local sidebar, v = require("zulip.sidebar"), require("zulip.voice")
    local real = v.priorities
    v.priorities = { stock_loss_swap = 3, busy = 1 }
    local list = { { key = "7/busy", topic = "busy", n_unread = 0 } }
    sidebar.add_open_tasks(list, { { name = "AMH", stream_id = 7 } })
    check("quiet open task gets a row", vim.tbl_map(function(c) return c.key end, list), { "7/busy", "7/stock_loss_swap" })
    v.priorities = real
end

-- 🧑 2026-12-01 "the message got stuck in the input box and could not send when pressing enter": the compose buffer's variable was nil
do
    local conv, api = require("zulip.conversation"), require("zulip.api")
    local posted
    api.account = { user_id = 1, site = "https://x.y" }
    api.request = function(method, path, params, cb)
        if method == "POST" then posted = params end
        cb(nil, { id = 5 })
    end
    local c = { key = "1/t", name = "c > t", stream_id = 1, topic = "t" }
    conv.compose(c)
    local buf = conv.composes[c.key]
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "hello there" })
    vim.b[buf].zulip_conversation = nil
    vim.cmd("silent write")
    vim.wait(1000, function() return not vim.api.nvim_buf_is_valid(buf) end, 20)
    check("sent although the buffer variable is nil", posted and posted.content, "hello there")
    check("the input box is gone after sending", vim.api.nvim_buf_is_valid(buf), false)
end

print(failures == 0 and "fixes_box ok" or ("fixes_box: " .. failures .. " failure(s)"))
vim.cmd(failures == 0 and "qa!" or "cq!")
