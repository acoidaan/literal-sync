--[[--
Reads the public claims of a JWT (no signature check: we only need `exp`).

@module literal.jwt
]]

local Jwt = {}

local ALPHABET =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
local DECODE = {}
for i = 1, #ALPHABET do
    DECODE[ALPHABET:byte(i)] = i - 1
end
-- Accept standard base64 too.
DECODE[("+"):byte()] = 62
DECODE[("/"):byte()] = 63

--- Decodes base64url (padding optional). Returns nil on invalid input.
function Jwt.base64UrlDecode(s)
    if type(s) ~= "string" then
        return nil
    end
    s = s:gsub("=+$", "")
    if #s % 4 == 1 then
        return nil
    end
    local out = {}
    local bits, nbits = 0, 0
    for i = 1, #s do
        local v = DECODE[s:byte(i)]
        if v == nil then
            return nil
        end
        bits = bits * 64 + v
        nbits = nbits + 6
        if nbits >= 8 then
            nbits = nbits - 8
            local byte = math.floor(bits / 2 ^ nbits)
            bits = bits - byte * 2 ^ nbits
            table.insert(out, string.char(byte))
        end
    end
    return table.concat(out)
end

--- Returns the claims table of a JWT, or nil if it is not a readable JWT.
-- @tparam string token
-- @tparam function decode JSON decoder
function Jwt.claims(token, decode)
    if type(token) ~= "string" then
        return nil
    end
    local payload = token:match("^[^.]+%.([^.]+)%.[^.]*$")
    local raw = payload and Jwt.base64UrlDecode(payload)
    if not raw then
        return nil
    end
    local ok, claims = pcall(decode, raw)
    if ok and type(claims) == "table" then
        return claims
    end
    return nil
end

return Jwt
