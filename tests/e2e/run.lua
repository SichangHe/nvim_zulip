--- `nvim --headless -u NONE -l tests/e2e/run.lua NAME` runs one end-to-end scenario of `flows.lua` (`--list` prints their names): each in its own Neovim, as a person's session is.
package.path = vim.fn.getcwd() .. "/tests/e2e/?.lua;" .. package.path
local flows = require("flows")
local name = arg[1]
if name == "--list" or name == "--known" then   -- the scenarios, or the ones known to fail
    local names = name == "--known" and vim.tbl_keys(flows.known_failing) or vim.tbl_filter(function(n) return type(flows[n]) == "function" end, vim.tbl_keys(flows))
    table.sort(names)
    print(table.concat(names, " "))
    os.exit(0)
end
if not flows[name] then print("FAIL unknown scenario " .. tostring(name)) os.exit(2) end
local e2e = require("lib")
local ok, err = xpcall(flows[name], debug.traceback, e2e)
if not ok then e2e.ck(name .. " ran to the end", false, tostring(err)) end
e2e.finish(name)
