--[[--
Literal session: sign in, sign out and token state.

Only the token, the handle and the token expiry are stored. The password is
used for a single request and never stored or logged.

    local auth = Auth:new{
        api = Api instance,
        store = LuaSettings-like object (readSetting/saveSetting/delSetting/flush),
        json_decode = function(s) end,
        now = os.time,  -- optional
    }

@module literal.auth
]]

local Jwt = require("literal/jwt")

local Auth = {
    -- Warn this many seconds before the token expires (14 days).
    EXPIRY_WARNING_SECONDS = 14 * 24 * 3600,

    STATE_SIGNED_OUT = "signed_out",
    STATE_VALID = "valid",
    STATE_EXPIRING = "expiring",   -- valid, but expires soon
    STATE_EXPIRED = "expired",
    STATE_REJECTED = "rejected",   -- Literal refused the stored token
}

local KEYS = { "token", "handle", "expires_at", "signed_in_at", "rejected" }

function Auth:new(o)
    o = o or {}
    assert(o.api, "api is mandatory")
    assert(o.store, "store is mandatory")
    assert(type(o.json_decode) == "function", "json_decode is mandatory")
    setmetatable(o, self)
    self.__index = self
    o.now = o.now or os.time
    o.api.token = o:getToken()
    return o
end

--[[--
Signs in and stores the session.

@treturn bool success
@treturn table|nil error from literal.api, or `{ kind = "input" }`
]]
function Auth:signIn(email, password)
    if type(email) ~= "string" or email:match("^%s*$")
            or type(password) ~= "string" or password == "" then
        return false, { kind = "input", message = "E-mail and password are required." }
    end
    self.api.token = nil
    local session, err = self.api:login(email:match("^%s*(.-)%s*$"), password)
    if not session then
        return false, err
    end
    local claims = Jwt.claims(session.token, self.json_decode)
    local expires_at = claims and tonumber(claims.exp) or nil

    self.store:saveSetting("token", session.token)
    self.store:saveSetting("handle", session.handle)
    self.store:saveSetting("signed_in_at", self.now())
    if expires_at then
        self.store:saveSetting("expires_at", expires_at)
    else
        self.store:delSetting("expires_at")
    end
    self.store:delSetting("rejected")
    self.store:flush()
    self.api.token = session.token
    return true
end

--- Removes the local session. Literal-side data is not touched.
function Auth:signOut()
    for _, key in ipairs(KEYS) do
        self.store:delSetting(key)
    end
    self.store:flush()
    self.api.token = nil
end

--- Marks the stored token as refused by Literal (call on ERR_AUTH).
function Auth:markRejected()
    if self.store:readSetting("token") then
        self.store:saveSetting("rejected", true)
        self.store:flush()
    end
    self.api.token = nil
end

--- @treturn string one of Auth.STATE_*
function Auth:getState()
    local token = self.store:readSetting("token")
    if type(token) ~= "string" or token == "" then
        return Auth.STATE_SIGNED_OUT
    end
    if self.store:readSetting("rejected") then
        return Auth.STATE_REJECTED
    end
    local expires_at = self.store:readSetting("expires_at")
    if expires_at then
        local remaining = expires_at - self.now()
        if remaining <= 0 then
            return Auth.STATE_EXPIRED
        end
        if remaining <= Auth.EXPIRY_WARNING_SECONDS then
            return Auth.STATE_EXPIRING
        end
    end
    return Auth.STATE_VALID
end

--- @treturn bool whether requests can be made with the stored token
function Auth:isUsable()
    local state = self:getState()
    return state == Auth.STATE_VALID or state == Auth.STATE_EXPIRING
end

--- @treturn string|nil token, only if usable
function Auth:getToken()
    if self:isUsable() then
        return self.store:readSetting("token")
    end
    return nil
end

function Auth:getHandle()
    return self.store:readSetting("handle")
end

function Auth:getExpiresAt()
    return self.store:readSetting("expires_at")
end

return Auth
