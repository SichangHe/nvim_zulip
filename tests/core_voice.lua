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
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, {})   -- the plugin clears a sent compose buffer
        vim.bo[buf].modified = false
    end,
})
local ran = {}
local steps = {}
hf.ctx = { compose = function() return buf end, step = function(unit, delta) steps[#steps + 1] = unit .. delta end }

-- The Neovim shell on the real voice core (`handsfree.lua`): `ZULIP_VOICE_CORE_LIB=path/to/libvoice_core.so nvim --headless -u NONE -l tests/core_voice.lua`
-- (CI downloads the release when the variable is unset). Same scenarios as the core's `voice_sim.rs`, through the shell's I/O.
config.voice.autoplay = false
config.voice.local_stt = { vim.fn.getcwd() .. "/tests/fake/wstt" }
vim.env.WSTT_FAKE_SCRIPT, vim.env.WSTT_FAKE_ARGS, vim.env.WSTT_FAKE_FINAL = vim.fn.tempname(), vim.fn.tempname(), ""
vim.fn.writefile({}, vim.env.WSTT_FAKE_SCRIPT)
check("the core shell is loaded, not the fallback", hf.edit_distance == nil and hf.step ~= nil, true)
hf.toggle(hf.ctx)
vim.wait(8000, function() return hf.on and voice.listener ~= nil and voice.listener.partial ~= nil end, 20)
local L = voice.listener
local function partial(dt, text) clock = clock + dt * 1000; L.partial(text) end
local function kws(dt, word) clock = clock + dt * 1000; hf.kws(word, L.tracker, clock / 1000) end
local function settle(ms) vim.wait(ms or 150, function() return false end) end
local function after_end() L.tick() clock = clock + 6000; L.tick() settle() end

-- one send per utterance, the end word and the start word never in the text
kws(0, "ATTENTION"); settle()
check("session open after the start word", hf.reply ~= nil, true)
partial(1.5, "Please check the build.")
partial(1.5, "Please check the build. Tomato.")
partial(1.5, "Please check the build. Tomato.")
settle(300)
check("sent once", sent, { "Please check the build." })
check("session closed after the send", hf.reply, nil)

-- POTATO during dictation: not a command mode, not in the text
kws(10, "ATTENTION"); settle()
partial(1.5, "Fix the build")
kws(0.2, "POTATO"); settle()
check("potato in dictation: still input mode", hf.label(), "voice control: INPUT mode")
partial(1.5, "Fix the build and tell me. Tomato.")
settle(300)
check("potato in dictation: sent without it", sent[2], "Fix the build and tell me.")

-- a command word alone opens command mode; 'switch back' runs through the core
kws(10, "POTATO"); settle()
check("command mode", hf.label(), "voice control: COMMAND mode")
partial(1, "Fix the build and tell me. Tomato. Potato. Switch back.")   -- the stream keeps one utterance running: the words after the end word are the command
after_end()
check("command mode closed after the command", hf.label() ~= "voice control: COMMAND mode", true)
if vim.env.DBG then for _, l in ipairs(voice.log_lines()) do print(l) end end
vim.uv.now = real_now
hf.toggle(hf.ctx)
os.exit(failures == 0 and 0 or 1)
