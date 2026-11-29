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

print(failures == 0 and "fixes_box ok" or ("fixes_box: " .. failures .. " failure(s)"))
vim.cmd(failures == 0 and "qa!" or "cq!")
