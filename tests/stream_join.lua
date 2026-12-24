-- What a real `wstt record --join` wrote (LibriSpeech, public domain text; 2026-12-24), whole and cut at every byte: `nvim --headless -u NONE -l tests/stream_join.lua`.
vim.opt.rtp:prepend(vim.fn.getcwd())
local CLEAR = "\r\27[2K"
local A = "Mr. Quilter is the apostle of the middle classes, and we are glad to welcome his gospel. Nor is Mr. Quilter's manner less interesting than his matter."
local B = "He tells us that at this festive season of the year, with Christmas and roast beef looming before us"
local text = "streaming input\n" .. CLEAR .. "Mr. Quilp." .. CLEAR .. A .. "\nseg: 0 0.000 " .. A .. "\n" .. CLEAR .. A .. " " .. B .. ".\nseg: 1 11.520 " .. B .. ".\n"
    .. CLEAR .. A .. " " .. B .. ". Similes drawn.\njoin: 0 1 " .. A .. " " .. B .. ",\n" .. CLEAR .. A .. " " .. B .. ". Similes drawn from eating.\nseg: 6 65.792 \n"
local function check(name, ok, got) if not ok then print("FAIL " .. name .. ": " .. vim.inspect(got)) os.exit(1) end end
local function run(cut)
    local parse, notes, last = require("zulip.stream").parser(), {}, nil
    for _, chunk in ipairs(cut and { text:sub(1, cut), text:sub(cut + 1) } or { text }) do
        for _, item in ipairs(parse(chunk)) do if item.kind == "partial" then last = item.text else notes[#notes + 1] = item end end
    end
    local want = { { kind = "ready", text = "streaming input" }, { kind = "seg", index = 0, seconds = 0, text = A }, { kind = "seg", index = 1, seconds = 11.52, text = B .. "." },
        { kind = "join", first = 0, last = 1, text = A .. " " .. B .. "," }, { kind = "seg", index = 6, seconds = 65.792, text = "" } }
    check("the notes, cut at " .. tostring(cut), vim.deep_equal(notes, want), notes)
    check("the last partial, cut at " .. tostring(cut), last == A .. " " .. B .. ". Similes drawn from eating.", last)
end
run()
for cut = 1, #text - 1 do run(cut) end
