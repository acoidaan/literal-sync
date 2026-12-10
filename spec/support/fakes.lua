-- Test doubles shared by the specs. No KOReader required.
local cjson = require("cjson")

local Fakes = {}

Fakes.json = {
    encode = cjson.encode,
    decode = cjson.decode,
    null = cjson.null,
}

--- Builds a fake JWT whose payload holds `claims`.
function Fakes.jwt(claims)
    local raw = cjson.encode(claims)
    local alphabet =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    local out, bits, nbits = {}, 0, 0
    for i = 1, #raw do
        bits = bits * 256 + raw:byte(i)
        nbits = nbits + 8
        while nbits >= 6 do
            nbits = nbits - 6
            local v = math.floor(bits / 2 ^ nbits)
            bits = bits - v * 2 ^ nbits
            out[#out + 1] = alphabet:sub(v + 1, v + 1)
        end
    end
    if nbits > 0 then
        local v = bits * 2 ^ (6 - nbits)
        out[#out + 1] = alphabet:sub(v + 1, v + 1)
    end
    return "eyJhbGciOiJIUzI1NiJ9." .. table.concat(out) .. ".signature"
end

--- Transport that replays queued responses and records requests.
-- Each response: { status, body_table_or_string } or { nil, "error" }.
function Fakes.transport(responses)
    local fake = { requests = {}, responses = responses or {} }
    fake.call = function(request)
        table.insert(fake.requests, {
            url = request.url,
            headers = request.headers,
            body = cjson.decode(request.body),
            raw_body = request.body,
        })
        local r = table.remove(fake.responses, 1)
        assert(r, "unexpected request: no queued response")
        local body = r[2]
        if type(body) == "table" then
            body = cjson.encode(body)
        end
        return r[1], body
    end
    return fake
end

--- In-memory LuaSettings replacement.
function Fakes.store(initial)
    local store = { data = initial or {}, flushes = 0 }
    function store:readSetting(k) return self.data[k] end
    function store:saveSetting(k, v) self.data[k] = v return self end
    function store:delSetting(k) self.data[k] = nil return self end
    function store:flush() self.flushes = self.flushes + 1 end
    function store:isTrue(k) return self.data[k] == true end
    function store:makeTrue(k) self.data[k] = true return self end
    function store:makeFalse(k) self.data[k] = false return self end
    return store
end

return Fakes
