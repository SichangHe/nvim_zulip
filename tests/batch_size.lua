-- How many chunks go into one speech request (DESIGN migration step 6, item 2): the voice core's (`pace_batch`, `pace.rs`), the web's numbers: the service takes up to
-- 12 chunks and 900 characters, local speech 3, and 1 for the chunk played at once. nvim had its own 6 for the service (no character cap) and 3/1 for local speech.
-- `nvim --headless -u NONE -l tests/batch_size.lua`
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local voice, player = require("zulip.voice"), require("zulip.player")
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
vim.notify = function() end
config.voice.play_cmd = { "sleep", "30" }
check("voice keeps no batch size of its own", voice.SPEECH_BATCH, nil)
local asked = {}
voice.tts = function(texts, idx) asked[#asked + 1] = { n = #texts, idx = idx, chars = #table.concat(texts) } end   -- never answers: the first request stays the one asked
local function first_request(content)
    asked = {}
    local buf = vim.api.nvim_create_buf(false, true)
    player.read(buf, "k" .. vim.uv.hrtime(), { { id = math.random(1, 1e9), sender_id = 2, sender_full_name = "P2", timestamp = 0, content = content, flags = { "read" } } }, 0, function() end)
    vim.wait(500, function() return #asked > 0 end, 10)
    player.stop()
    return asked[1]
end
local function paragraphs(n, words)
    local out = {}
    for i = 1, n do out[i] = ("Paragraph %d %s."):format(i, string.rep("word ", words)) end
    return table.concat(out, "\n\n")
end

config.voice.local_tts = nil
local r = first_request(paragraphs(20, 1))
check("service, short chunks: 12 per request", r and r.n, 12)
r = first_request(paragraphs(20, 60))
check("service, long chunks: at most 900 characters (at least one chunk)", r ~= nil and r.n >= 1 and r.n < 6 and (r.n == 1 or r.chars <= 900 + 4 * r.n), true)

config.voice.local_tts = { vim.fn.getcwd() .. "/tests/fake/wtts" }
r = first_request(paragraphs(20, 1))
check("local speech: the chunk played at once alone", r and r.n, 1)

os.exit(failures == 0 and 0 or 1)
