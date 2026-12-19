-- Block quotes are read as "quote: ... unquote" and quoted code is skipped: `nvim --headless -u NONE -l tests/quote_reading.lua`.
vim.opt.rtp:prepend(vim.fn.getcwd())
local voice = require("zulip.voice")
local failures = 0
local function said(content)
    return vim.tbl_map(function(c) return (c:gsub("\u{2029}", "")) end, voice.message(content).chunks)
end
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
check("quoted code skipped, normal text after", said("> ```\n> const x = 1;\n> y > 2\n> ```\nAfter it."), { "After it." })
check("quoted paragraph", said("> First line\n> second line."), { "quote: First line second line. unquote" })
check("nested quotes", said("> a\n> > b\n> >c\n>>d"), { "quote: a b c d unquote" })
check("list and heading in a quote", said("> - item one\n> # Head"), { "quote: item one", "Head unquote" })
check("multi-paragraph quote with blank quoted lines is one quote", said("> Para one.\n> More.\n>\n> Para two.\n> \n> - bullet\nAfter."), { "quote: Para one. More.", "Para two.", "bullet unquote", "After." })
check("separate quotes", said("> One.\n\nMid.\n\n> Two."), { "quote: One. unquote", "Mid.", "quote: Two. unquote" })
check("plain text around a quote", said("Before.\n> Quoted.\nAfter."), { "Before.", "quote: Quoted. unquote", "After." })
for _, c in ipairs(said("> a\n>> b\n> > ```\n> > x\n> > ```")) do
    check("no > in speech", c:find(">", 1, true), nil)
end
os.exit(failures == 0 and 0 or 1)
