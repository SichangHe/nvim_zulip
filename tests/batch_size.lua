-- How many chunks go into one speech request (DESIGN migration step 6, item 2): the voice core's (`pace_batch`, `pace.rs`), the web's numbers: the service takes up to
-- 12 chunks and 900 characters, local speech 3, and 1 for the chunk played at once. nvim had its own 6 for the service (no character cap) and 3/1 for local speech.
-- 2026-12-19: the cold-start split is the core's too (`pace_first`, the web's rule): the chunk the human waits for goes alone, the rest of the batch right behind.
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
voice.tts = function(texts, idx, _, opts) asked[#asked + 1] = { n = #texts, idx = idx, chars = #table.concat(texts), ahead = opts and opts.ahead } end   -- never answers: the first request stays the one asked
local function first_request(content)
    asked = {}
    local buf = vim.api.nvim_create_buf(false, true)
    player.read(buf, "k" .. vim.uv.hrtime(), { { id = math.random(1, 1e9), sender_id = 2, sender_full_name = "P2", timestamp = 0, content = content, flags = { "read" } } }, 0, function() end)
    vim.wait(500, function() return #asked > 0 end, 10)
    player.stop()
    return asked[1], asked[2]
end
local function paragraphs(n, words)
    local out = {}
    for i = 1, n do out[i] = ("Paragraph %d %s."):format(i, string.rep("word ", words)) end
    return table.concat(out, "\n\n")
end

config.voice.local_tts = nil
local r, rest = first_request(paragraphs(20, 1))
check("service, cold start: the waited-for chunk alone", r and { r.n, r.idx }, { 1, 0 })
check("service, short chunks: the rest of 12 right behind", rest and { rest.n, rest.idx }, { 11, 1 })
-- 🧑 2026-12-22 after "next message" the loading sound played ~16 s (relay queued=15538ms): the look-ahead raced the chunk waited for to the relay and was rendered first
check("the chunk waited for is no look-ahead; the rest is", { r and r.ahead or false, rest and rest.ahead }, { false, true })
r, rest = first_request(paragraphs(20, 60))
check("service, long chunks: at most 900 characters (at least one chunk)", rest ~= nil and rest.n >= 1 and rest.n < 6 and rest.chars <= 900, true)

config.voice.local_tts = { vim.fn.getcwd() .. "/tests/fake/wtts" }
r, rest = first_request(paragraphs(20, 1))
check("local speech: the chunk played at once alone", r and r.n, 1)
check("local speech: the rest of its 3 right behind", rest and { rest.n, rest.idx }, { 2, 1 })

os.exit(failures == 0 and 0 or 1)
