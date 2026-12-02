vim.g.zulip_handsfree_legacy = true   -- these tests drive the old implementation (`handsfree_legacy`, the fallback for a voice core without `vs_new`); `tests/core_voice.lua` covers the shell
-- Replay of the speech lost on 2026-12-01 21:19-21:21 (Neovim voice control, wstt streaming, on-device `kws:` events):
-- `nvim --headless -u NONE -l tests/lost_speech.lua`. The clock is faked, the partials and keywords are fed as `wstt record` printed them.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local voice = require("zulip.voice")
local hf = require("zulip.handsfree")
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
config.voice.start_word, config.voice.end_word, config.voice.command_word, config.voice.cancel_word = "attention", "tomato", "potato", "tornado"
config.voice.long_silence_s = 60
vim.notify = function() end

local clock = 1000000
local real_now = vim.uv.now
vim.uv.now = function() return clock end

local sent = {}
local buf = vim.api.nvim_create_buf(false, false)
vim.bo[buf].buftype = "acwrite"
vim.api.nvim_buf_set_name(buf, "test-compose-" .. buf)
vim.api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    callback = function()
        sent[#sent + 1] = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
        vim.bo[buf].modified = false
    end,
})
local ran = {}
local steps = {}
hf.ctx = { compose = function() return buf end, step = function(unit, delta) steps[#steps + 1] = unit .. delta end }

config.voice.local_stt = { vim.fn.getcwd() .. "/tests/fake/wstt" }
vim.env.WSTT_FAKE_SCRIPT, vim.env.WSTT_FAKE_ARGS, vim.env.WSTT_FAKE_FINAL = vim.fn.tempname(), vim.fn.tempname(), ""
vim.fn.writefile({}, vim.env.WSTT_FAKE_SCRIPT)
hf.on, hf.command_until, hf.choice, hf.reply = false, nil, nil, nil
hf.toggle(hf.ctx)
vim.wait(8000, function() return hf.on and voice.listener ~= nil and voice.listener.partial ~= nil end, 20)
local L = voice.listener
local tr = L.tracker

--- one partial, `dt` seconds after the previous event
local function partial(dt, text) clock = clock + dt * 1000; L.partial(text) end
local function kws(dt, word) clock = clock + dt * 1000; hf.kws(word, tr) end
local function logged(pat)
    for _, l in ipairs(voice.log_lines()) do if l:find(pat, 1, true) then return true end end
    return false
end

-- the take as the window slides: the reply before, the lost speech after
local WIN = "ols like S T T. The Rust core should also be. Mostly pure, so that we can hook it up into a simulation environment to do simulation tests. And we can catch bugs that way, "
-- 21:19: a reply ends with the end word, its utterance goes on with a command word and a command
partial(0, "Attention. As I said before. Everything should be in the Rust core. Mostly pure, so that we can hook it up into a simulation environment to do simulation tests. And we can catch bugs that way,")
check("reply open", hf.reply ~= nil, true)
kws(0.5, "TOMATO")
partial(0.5, "ols like S T T. " .. WIN:sub(17) .. "tomato.")
check("reply sent on the end word", #sent, 1)
kws(1.5, "POTATO")
check("on-device command word: command mode", hf.command_until ~= nil, true)
partial(1.5, WIN:sub(17) .. "tomato, potato. 是。")
partial(2, WIN:sub(17) .. "tomato, potato. Switch next.")
partial(1, WIN:sub(17) .. "tomato, potato. Switch next.")   -- unchanged: quiet
check("the command after the end word in the same utterance ran (log 21:19:22)", logged("command {"), true)
hf.command_until = nil
-- the human talks on; speech to text repeats the same take for 70 s
local take = WIN:sub(17) .. "tomato, potato. Switch next. "
for _ = 1, 5 do partial(2, take) end
clock = clock + 60000
-- 21:20:32: the start word, said on its own after a quiet minute, opens a reply and what follows is kept
kws(1, "ATTENTION")
check("on-device start word opens a reply", hf.reply ~= nil, true)
partial(1, take .. "Attention.")
partial(1, take .. "Attention! Just do them.")
partial(2, take .. "Attention! Just do them all. We don't need them deployed. Right now, so.")
check("reply still open, speech kept", hf.reply and hf.reply.text, "Just do them all. We don't need them deployed. Right now, so.")
-- the process was stuck for 57 s (no partial, no timer), then one partial carries a minute of new speech, 80 words later than the base
clock = clock + 57000
local later = ". We have any bugs, we fix it for the old branch, but also port it to the new core if it still applies. Since this is somewhat a rewrite, try to do it clean. Tomato. Potato. Switch next. Switch next. "
partial(0, later)
local expect = "Just do them all. We don't need them deployed. Right now, so. We have any bugs, we fix it for the old branch, but also port it to the new core if it still applies. Since this is somewhat a rewrite, try to do it clean. Tomato. Potato. Switch next. Switch next."
check("a minute of new speech in one partial is not dropped (the reply keeps both stretches)", hf.reply and hf.reply.text, expect)
-- the same without a reply: the utterance is all of the new speech (log 21:21:38: it was mapped to "")
local stream = require("zulip.stream")
local base = stream.tracker().base
for w in (WIN .. "tomato, potato. Switch next."):gmatch("%S+") do base[#base + 1] = { raw = w, norm = w:lower():gsub("[^%w]+", "") } end
check("stream.utterance: a repeated command phrase at the end of the base is not an anchor", stream.utterance(base, later), (vim.trim(later):gsub("^%. ", "")))
check("stream.utterance: a real continuation still anchors", stream.utterance(base, WIN .. "tomato, potato. Switch next. and more words"), "and more words")
-- a start word said in command mode followed by no command is a reply
hf.reply, hf.command_until = nil, nil
hf.heard("Potato.")
hf.heard("Attention. Remember to port the fix to the new core.")
check("start word in command mode, no command: a reply with the words", hf.reply and hf.reply.text, "Remember to port the fix to the new core.")
if vim.env.DBG then for _, l in ipairs(voice.log_lines()) do print(l) end print(vim.inspect({ sent = sent, reply = hf.reply and hf.reply.text, utt = tr.utt, steps = steps })) end
vim.uv.now = real_now
hf.toggle(hf.ctx)
os.exit(failures == 0 and 0 or 1)
