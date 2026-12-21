-- Local speech (config.voice.local_tts) with a stand-in engine: `nvim -l tests/local_tts.lua`. Needs ffmpeg; no network.
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local voice = require("zulip.voice")
local failures = 0
local function check(name, ok, detail)
    if not ok then
        failures = failures + 1
        print(("FAIL %s %s"):format(name, detail or ""))
    end
end
config.voice.local_tts = { vim.fn.getcwd() .. "/tests/fake/wtts" }
local got
voice.tts({ "aaaaaaaaaa", "bbbbbbbbbbbbbbbbbbbb", "line\nbreak" }, 4, function(err, bundle) got = { err = err, bundle = bundle } end)
vim.wait(20000, function() return got ~= nil end)
check("bundle made", got and got.bundle, vim.inspect(got and got.err))
if got and got.bundle then
    local b = got.bundle
    check("offsets follow each part's length", math.abs(b.offsetsMs[2] - 500) < 80 and math.abs(b.offsetsMs[3] - 1500) < 80, vim.inspect(b.offsetsMs))
    check("first index kept", b.firstIdx == 4)
    check("one valid WAV", require("zulip.local_tts").parse_wav(b.bytes) ~= nil)
    check("duration", math.abs(b.durationMs - 2000) < 120, b.durationMs)
end
local again
voice.tts({ "cc" }, 0, function(err, bundle) again = { err = err, bundle = bundle } end)
vim.wait(10000, function() return again ~= nil end)
check("engine stays loaded for a second request", again and again.bundle, vim.inspect(again and again.err))
-- local speech to text (voice.local_stt): the audio goes over standard input to the stand-in
config.voice.local_stt = { vim.fn.getcwd() .. "/tests/fake/wstt" }
local wav = vim.fn.tempname() .. ".wav"
vim.fn.writefile({ "RIFFxxxx" }, wav, "b")
local heard
voice.stt(wav, function(err, text) heard = err or text end)
vim.wait(10000, function() return heard ~= nil end)
check("local stt runs the program with the audio", heard == "heard 8 bytes", vim.inspect(heard))
-- a hung engine: the job times out and the clip falls back to the service (not configured here, so it errors, but it must answer)
require("zulip.local_tts").stop()
local hang = vim.fn.tempname()
vim.fn.writefile({ "#!/bin/sh", "echo ready; sleep 30" }, hang)
vim.fn.setfperm(hang, "rwxr-xr-x")
config.voice.local_tts = { hang }
require("zulip.local_tts").TIMEOUT_MS = 500
local hung
voice.tts({ "hello" }, 0, function(err) hung = err or "ok" end)
vim.wait(5000, function() return hung ~= nil end)
check("hung engine falls back instead of waiting", hung ~= nil)
local fell = vim.iter(voice.log_lines()):any(function(l) return l:find("falling back to the voice service", 1, true) end)
check("fallback is logged", fell)
-- "63.7 vs 68.4 FPS" was read "seven verses four": a sentence pattern dropped the text before each "." that no space follows
local text = "Got 63.7 vs. 68.4 FPS on v2.0 at 0.12.1. Is it ok? Yes."
check("decimals and versions stay in the chunk", vim.deep_equal(voice.message(text).chunks, { text .. "\u{2029}" }), vim.inspect(voice.message(text).chunks))
local line = "It ran 63.7 vs. 68.4 FPS here. "
-- (local speech is on here: the first chunk of seven sentences is split short, after two, by the core)
check("long text splits at sentence ends only", vim.deep_equal(voice.message(line:rep(10)).chunks, { line:rep(2):sub(1, -2), line:rep(5):sub(1, -2), line:rep(3):sub(1, -2) .. "\u{2029}" }), vim.inspect(voice.message(line:rep(10)).chunks))
check("block quote is read quote ... unquote", voice.message("> Be careful here.").chunks[1] == "quote: Be careful here. unquote\u{2029}", vim.inspect(voice.message("> Be careful here.")))
-- the first chunk of a play is short with local speech: its first sentence(s) up to ~80 characters (the core's `FIRST_SHORT`)
local long = "First one is short. Second one is a bit longer than the first. Third sentence goes past eighty characters for sure. Fourth."
config.voice.local_tts = { vim.fn.getcwd() .. "/tests/fake/wtts" }
local pc = voice.message(long)
check("local speech splits the first chunk: sentences up to 80 chars", #pc.chunks == 2 and #pc.block_of == 2 and pc.block_of[1] == pc.block_of[2] and pc.chunks[1] == "First one is short. Second one is a bit longer than the first." and pc.chunks[2]:sub(1, 5) == "Third", vim.inspect(pc))
local only = "A single sentence that is quite long but has no boundary inside it at all, so it stays whole as one"
check("no boundary, no split", #voice.message(only).chunks == 1)
check("short chunk is not split", #voice.message("Short one. Two.").chunks == 1)
local one_long = "This first sentence is much longer than eighty characters, so it is the only thing said first, alone. Then more."
check("a long first sentence is alone", voice.message(one_long).chunks[1] == "This first sentence is much longer than eighty characters, so it is the only thing said first, alone.", vim.inspect(voice.message(one_long).chunks))
config.voice.local_tts = {}
check("service chunks are left alone", #voice.message(long).chunks == 1)
config.voice.local_tts = { vim.fn.getcwd() .. "/tests/fake/wtts" }
local f = vim.fn.tempname()
vim.fn.writefile({ "abc" }, f, "b")
check("read_file reads and removes", require("zulip.local_tts").read_file(f) == "abc" and vim.uv.fs_stat(f) == nil)
check("read_file of a missing file", require("zulip.local_tts").read_file(f) == nil)
-- 🧑 2026-12-20 waiting sound with nothing loading: a jump waits behind look-ahead speech for the old spot; the stale job is dropped with its engine
do
    local lt = require("zulip.local_tts")
    lt.stop(); lt.TIMEOUT_MS = 8000
    local slow = vim.fn.tempname()   -- 3 s per line, then the fake's file
    vim.fn.writefile({ "#!/bin/sh", 'mkdir -p "$2"; echo ready; n=0', 'while IFS= read -r line; do sleep 3; ffmpeg -loglevel quiet -y -f lavfi -i sine=duration=0.1 -ar 24000 -ac 1 -c:a pcm_s16le "$2/$n.wav"; echo "$2/$n.wav"; n=$((n+1)); done' }, slow)
    vim.fn.setfperm(slow, "rwxr-xr-x")
    config.voice.local_tts = { slow }
    local stale
    lt.tts({ "look ahead for the old spot" }, 0, function(err) stale = err end)
    vim.wait(300)
    lt.supersede()
    local t0, got = vim.uv.now(), nil
    config.voice.local_tts = { vim.fn.getcwd() .. "/tests/fake/wtts" }   -- the fresh engine
    lt.tts({ "the new spot" }, 0, function(err, b) got = err or b end, { front = true })
    vim.wait(5000, function() return got ~= nil end, 20)
    check("a waited-for job does not wait behind a stale one", type(got) == "table" and vim.uv.now() - t0 < 2000, { got = got, ms = vim.uv.now() - t0 })
    check("the stale job was told", stale == lt.SUPERSEDED, stale)
    config.voice.local_tts = { vim.fn.getcwd() .. "/tests/fake/wtts" }
end
require("zulip.local_tts").stop()
print(failures == 0 and "local_tts ok" or ("%d failures"):format(failures))
os.exit(failures == 0 and 0 or 1)
