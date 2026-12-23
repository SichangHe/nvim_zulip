-- A clip of speech is looked at before it plays (`local_tts.defuse`): full-level noise is silenced, half a sample dropped, speech untouched; a start in the middle of a wave rises from silence.
-- Run: nvim --headless -u NONE -l tests/speech_guard.lua
vim.opt.runtimepath:prepend(vim.fn.getcwd())
local tts, ffi = require("zulip.local_tts"), require("ffi")
local fails = 0
local function ck(name, ok, info) if not ok then fails = fails + 1; print("FAIL " .. name .. ": " .. tostring(info)) end end
local fmt = "\1\0\1\0" .. "\192\93\0\0" .. "\128\187\0\0" .. "\2\0\16\0"   -- PCM, mono, 24 kHz, 16 bits
local function clip(n, f)
    local x = ffi.new("int16_t[?]", n)
    for i = 0, n - 1 do x[i] = f(i) end
    return { fmt = fmt, data = ffi.string(x, n * 2), bytes_per_s = 48000 }
end
local function at(wav, i) return ffi.cast("const int16_t *", wav.data)[i] end
-- loud speech-like sound: voice at full level with a strong hiss on it
math.randomseed(1)
local speech = clip(24000, function(i) return 24000 * math.sin(2 * math.pi * 220 * i / 24000) + 4000 * (math.random() * 2 - 1) + 3000 * math.sin(2 * math.pi * 3000 * i / 24000) end)
ck("speech is untouched", tts.defuse(speech, "a").data == speech.data)
local noise = clip(24000, function(i) return i >= 9600 and i < 14400 and (math.random() * 65534 - 32767) or 9000 * math.sin(2 * math.pi * 220 * i / 24000) end)
local safe = tts.defuse(noise, "b")
local loud = 0
for i = 9600, 14399 do loud = math.max(loud, math.abs(at(safe, i))) end
ck("a burst of noise is silent", loud == 0, loud)
ck("the sound around it stays", safe.data:sub(1, 19200) == noise.data:sub(1, 19200) and safe.data:sub(28801) == noise.data:sub(28801))
local odd = tts.defuse({ fmt = fmt, data = speech.data .. "x", bytes_per_s = 48000 }, "c")
ck("half a sample is dropped", odd.data == speech.data, #odd.data)
local cut = tts.ramp_in(speech, 24060)
ck("a start in the middle rises from silence", at(cut, 12030) == 0 and math.abs(at(cut, 12031)) < 600, at(cut, 12031))
ck("and only the first 5 ms change", cut.data:sub(1, 24060) == speech.data:sub(1, 24060) and cut.data:sub(24060 + 241) == speech.data:sub(24060 + 241))
local t = vim.uv.hrtime(); tts.defuse(clip(24000 * 20, function() return 5 end), "d"); local ms = (vim.uv.hrtime() - t) / 1e6
ck("20 s of speech are looked at in well under a frame", ms < 300, ms)
print(fails == 0 and "speech_guard ok" or ("FAILED " .. fails))
vim.cmd(fails == 0 and "qa!" or "cq")
