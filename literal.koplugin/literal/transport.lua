--[[--
HTTPS transport for literal.api, built on KOReader's luasocket stack.

Same request pattern as KOReader's own exporter and wallabag plugins.
Never logs headers or bodies.

@module literal.transport
]]

local http = require("socket.http")
local ltn12 = require("ltn12")
local socket = require("socket")
local socketutil = require("socketutil")

--- @treturn number|nil HTTP status, or nil on network failure
-- @treturn string response body, or error message
return function(request)
    local sink = {}
    local headers = {}
    for k, v in pairs(request.headers or {}) do
        headers[k] = v
    end
    headers["Content-Length"] = tostring(#request.body)

    socketutil:set_timeout(socketutil.LARGE_BLOCK_TIMEOUT,
                           socketutil.LARGE_TOTAL_TIMEOUT)
    local ok, code, _, status = pcall(function()
        return socket.skip(1, http.request{
            url = request.url,
            method = request.method,
            headers = headers,
            source = ltn12.source.string(request.body),
            sink = ltn12.sink.table(sink),
        })
    end)
    socketutil:reset_timeout()

    if not ok then
        return nil, tostring(code)
    end
    if type(code) ~= "number" then
        -- luasocket returns (nil, err): after skip(1), `code` is the error.
        return nil, tostring(code or status or "network unreachable")
    end
    return code, table.concat(sink)
end
