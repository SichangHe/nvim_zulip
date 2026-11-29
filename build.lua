-- lazy.nvim runs this on install and update: fetch the voice core's native library (`lua/zulip/core.lua`).
local err = require("zulip.core").download()
if err then
    error(err)
end
