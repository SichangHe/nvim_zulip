-- While a chunk plays, what follows is made ready by the core's rule, as the web does (2026-12-19, "finish moving logic into the core"): the bundles `pace_warm`
-- picks (the next WARM_AHEAD = 3 distinct ones that exist) are downloaded, not only the next one, and the service's audio is used when its texts are the chunks.
-- `nvim --headless -u NONE -l tests/prepare_ahead.lua`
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
config.voice.local_tts = nil
local content = {}
for i = 1, 6 do content[i] = ("Paragraph number %d here."):format(i) end
content = table.concat(content, "\n\n")
local chunks = voice.message(content).chunks
check("six chunks", #chunks, 6)
local id = 4242
voice.bundles[id] = {}
for i, text in ipairs(chunks) do
    voice.bundles[id][i] = { firstIdx = i - 1, texts = { text }, offsetsMs = { 0 }, durationMs = 1000, name = "b" .. (i - 1) }
end
local asked, fetched = 0, {}
voice.tts = function() asked = asked + 1 end
local real_fetch = voice.fetch
voice.fetch = function(bundle, on_done)
    fetched[#fetched + 1] = bundle.name
    bundle.bytes = "x"
    on_done()
end
local buf = vim.api.nvim_create_buf(false, true)
player.read(buf, "k", { { id = id, sender_id = 2, sender_full_name = "P2", timestamp = 0, content = content, flags = { "read" } } }, 0, function() end)
vim.wait(3000, function() return player.run and player.run.state == "playing" end, 10)
check("playing", player.run and player.run.state, "playing")
check("the service's audio, nothing rendered", asked, 0)
local set = {}
for _, n in ipairs(fetched) do set[n] = true end
check("the playing bundle and the next three are downloaded, no further", { set.b0, set.b1, set.b2, set.b3, set.b4 }, { true, true, true, true, nil })
player.stop()

-- review of 8de5a64: the chunk after a long bundle is asked for when the bundle starts (the core's `pace_ahead`), not 2 chunks before its end
do
    local long = {}
    for i = 1, 20 do long[i] = ("Sentence number %d here."):format(i) end
    long = table.concat(long, "\n\n")
    local cs = voice.message(long).chunks
    local lid = 4343
    voice.bundles[lid] = { { firstIdx = 0, texts = vim.list_slice(cs, 1, 12), offsetsMs = vim.tbl_map(function(i) return i * 1000 end, vim.fn.range(0, 11)), durationMs = 12000, name = "big" } }
    local reqs = {}
    voice.tts = function(texts, idx) reqs[#reqs + 1] = idx end
    player.read(buf, "k2", { { id = lid, sender_id = 2, sender_full_name = "P2", timestamp = 0, content = long, flags = { "read" } } }, 0, function() end)
    vim.wait(3000, function() return player.run and player.run.state == "playing" end, 10)
    check("playing the long bundle", player.run and player.run.state, "playing")
    check("chunk 12 asked for while chunk 0 plays", vim.tbl_contains(reqs, 12), true)
    player.stop()
end

-- review: a request that never answers is forgotten after the load budget, so the retry asks anew instead of joining it forever
do
    local reqs = 0
    voice.tts = function() reqs = reqs + 1 end
    voice.bundles = {}
    player.LOAD_TIMEOUT_MS = 300
    player.read(buf, "k3", { { id = 4444, sender_id = 2, sender_full_name = "P2", timestamp = 0, content = "Only one paragraph.", flags = { "read" } } }, 0, function() end)
    check("asked again after a load timed out", vim.wait(12000, function() return reqs >= 2 end, 20), true)
    player.stop()
    player.LOAD_TIMEOUT_MS = nil
end
-- review: one download per bundle, however many ask for it at once
do
    local file = vim.fn.tempname()
    vim.fn.writefile({ "abc" }, file)
    local spawns, real_system = 0, vim.system
    vim.system = function(cmd, ...) if cmd[1] == "curl" then spawns = spawns + 1 end return real_system(cmd, ...) end
    local b = { audioURL = "file://" .. file, arrived_ms = os.time() * 1000 }
    local answered = 0
    for _ = 1, 3 do real_fetch(b, function(err) if not err then answered = answered + 1 end end) end
    vim.wait(3000, function() return answered == 3 end, 10)
    vim.system = real_system
    check("one download for three asks", { spawns, answered }, { 1, 3 })
end
os.exit(failures == 0 and 0 or 1)
