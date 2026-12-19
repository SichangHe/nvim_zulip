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
os.exit(failures == 0 and 0 or 1)
