-- The on-device keyword lines of `wstt record` (#538, works-stt `KeywordDetector.swift`: the web app's sherpa-onnx model, words and threshold): `nvim --headless -u NONE -l tests/kws.lua`.
-- The stderr parser turns `kws: WORD t=SECONDS` into an item with the word and the audio-clock second, between partials and notes, however the chunks are cut.
vim.opt.rtp:prepend(vim.fn.getcwd())
local stream = require("zulip.stream")
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
local function words(items) return vim.tbl_map(function(i) return i.kind == "kws" and (i.word .. "@" .. i.seconds) or i.kind end, items) end
local parse = stream.parser()
check("one line", words(parse("kws: ATTENTION t=12.480\n")), { "ATTENTION@12.48" })
check("between partials", words(parse("\r\27[2Khello there\nkws: TORNADO t=13.1\n\r\27[2Khello there again")), { "partial", "TORNADO@13.1", "partial" })
local split = stream.parser()
local first, second = split("kws: TOMA"), split("TO t=14.25\n")
check("a line cut in two chunks", words(first), {})
check("is one item", words(second), { "TOMATO@14.25" })
check("no seconds is no hit", words(stream.parser()("kws: TOMATO\n")), { "error" })
if failures > 0 then print("FAILED " .. failures); os.exit(1) end
print("kws ok")
os.exit(0)
