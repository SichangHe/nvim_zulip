-- Every call into the voice core library is safe against the PUBLISHED library: `nvim --headless -u NONE -l tests/ffi_symbols.lua`.
-- A function the plugin declares in `core.lua` and calls but the released library lacks ("undefined symbol: rd_new", 2026-12-08, broke input and command mode)
-- must be guarded where it is used: `pcall(function() return lib.NAME end)` first, with a fallback. Run with the library of the release (`tests/all.sh` downloads it) or `ZULIP_VOICE_CORE_LIB`.
vim.opt.rtp:prepend(vim.fn.getcwd())
local failures = 0
local function fail(msg) failures = failures + 1 print("FAIL " .. msg) end
local lib = require("zulip.core").lib()
local core_src = table.concat(vim.fn.readfile("lua/zulip/core.lua"), "\n")
local cdef = core_src:match("ffi%.cdef%(%[%[(.-)%]%]%)")
local declared, prefixes = {}, {}
for name in cdef:gmatch("([%a_][%w_]*)%(") do
    declared[name] = true
    prefixes[name:match("^(%a+)_")] = true
end
local released = {}
for name in pairs(declared) do released[name] = pcall(function() return lib[name] end) end
local missing = vim.tbl_filter(function(n) return not released[n] end, vim.tbl_keys(declared))
table.sort(missing)
print(("declared %d functions, the released library lacks %d: %s"):format(vim.tbl_count(declared), #missing, table.concat(missing, " ")))
local RECEIVERS = { "lib", "l", "loaded", "core.lib%(%)", "core%.lib%(%)" }
for _, path in ipairs(vim.fn.glob("lua/zulip/*.lua", false, true)) do
    local text = table.concat(vim.fn.readfile(path), "\n")
    if not path:find("core.lua", 1, true) then
        for _, recv in ipairs({ "lib", "l", "loaded", "lib%(%)" }) do
            for name in text:gmatch("[%s%(,=]" .. recv .. "%.([%a_][%w_]*)") do
                if prefixes[name:match("^(%a+)_") or ""] then
                    if not declared[name] then
                        fail(("%s uses `%s.%s`, which `core.lua` does not declare"):format(path, recv, name))
                    elseif not released[name] and not text:find("pcall%(function%(%) return [%w_.()]-%." .. name .. " end%)") then
                        fail(("%s calls `%s` without a `pcall(function() return lib.%s end)` guard, and the released library lacks it"):format(path, name, name))
                    end
                end
            end
        end
    end
end
if failures > 0 then print("FAILED " .. failures) os.exit(1) end
print("ffi_symbols ok")
os.exit(0)
