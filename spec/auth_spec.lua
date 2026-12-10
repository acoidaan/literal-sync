local Api = require("literal/api")
local Auth = require("literal/auth")
local Jwt = require("literal/jwt")
local Fakes = require("fakes")

local NOW = 1765360560                 -- 2026-12-10 10:16 UTC
local EXP = NOW + 182 * 24 * 3600      -- 6 months, as Literal issues

local function loginResponse(token)
    return { 200, { data = { login = {
        token = token, profile = { id = "p1", handle = "reader" } } } } }
end

local function newAuth(responses, store, now)
    local transport = Fakes.transport(responses)
    local api = Api:new{ transport = transport.call, json = Fakes.json }
    local auth = Auth:new{
        api = api,
        store = store or Fakes.store(),
        json_decode = Fakes.json.decode,
        now = function() return now or NOW end,
    }
    return auth, api, transport
end

describe("literal.jwt", function()
    it("decodes base64url with and without padding", function()
        assert.equal("hello", Jwt.base64UrlDecode("aGVsbG8"))
        assert.equal("hello", Jwt.base64UrlDecode("aGVsbG8="))
        assert.equal("\255\254", Jwt.base64UrlDecode("__4"))
    end)

    it("rejects invalid input", function()
        assert.is_nil(Jwt.base64UrlDecode("a$b"))
        assert.is_nil(Jwt.base64UrlDecode("a"))
        assert.is_nil(Jwt.claims("opaque-token", Fakes.json.decode))
        assert.is_nil(Jwt.claims("a.!!!.c", Fakes.json.decode))
    end)

    it("reads claims from a JWT", function()
        local claims = Jwt.claims(Fakes.jwt{ iat = NOW, exp = EXP },
                                  Fakes.json.decode)
        assert.equal(EXP, claims.exp)
    end)
end)

describe("literal.auth", function()
    it("signs in and stores token, handle and expiry, never the password",
       function()
        local token = Fakes.jwt{ iat = NOW, exp = EXP }
        local store = Fakes.store()
        local auth, api = newAuth({ loginResponse(token) }, store)
        assert.is_true(auth:signIn("  a@b.c ", "s3cret-pw"))
        assert.equal(token, store.data.token)
        assert.equal("reader", store.data.handle)
        assert.equal(EXP, store.data.expires_at)
        assert.equal(token, api.token)
        assert.is_true(store.flushes >= 1)
        for _, v in pairs(store.data) do
            assert.not_equal("s3cret-pw", v)
            assert.not_equal("a@b.c", v)
        end
        assert.equal(Auth.STATE_VALID, auth:getState())
    end)

    it("trims the e-mail before sending it", function()
        local auth, _, t = newAuth({ loginResponse(Fakes.jwt{ exp = EXP }) })
        auth:signIn("  a@b.c ", "pw")
        assert.equal("a@b.c", t.requests[1].body.variables.email)
    end)

    it("refuses empty credentials without a request", function()
        local auth, _, t = newAuth({})
        local ok, err = auth:signIn("", "pw")
        assert.is_false(ok)
        assert.equal("input", err.kind)
        assert.is_false(auth:signIn("a@b.c", ""))
        assert.equal(0, #t.requests)
    end)

    it("keeps no session after a failed sign-in", function()
        local store = Fakes.store()
        local auth = newAuth({ { 200, { data = Fakes.json.null,
            errors = { { message = "Invalid credentials" } } } } }, store)
        local ok, err = auth:signIn("a@b.c", "bad")
        assert.is_false(ok)
        assert.equal(Api.ERR_GRAPHQL, err.kind)
        assert.is_nil(store.data.token)
        assert.equal(Auth.STATE_SIGNED_OUT, auth:getState())
    end)

    it("reports network failures during sign-in", function()
        local auth = newAuth({ { nil, "network unreachable" } })
        local ok, err = auth:signIn("a@b.c", "pw")
        assert.is_false(ok)
        assert.equal(Api.ERR_NETWORK, err.kind)
    end)

    it("moves from valid to expiring to expired", function()
        local store = Fakes.store{ token = "t", handle = "h", expires_at = EXP }
        assert.equal(Auth.STATE_VALID, newAuth({}, store, NOW):getState())
        local soon = EXP - 3 * 24 * 3600
        local expiring = newAuth({}, store, soon)
        assert.equal(Auth.STATE_EXPIRING, expiring:getState())
        assert.is_true(expiring:isUsable())
        local expired = newAuth({}, store, EXP + 1)
        assert.equal(Auth.STATE_EXPIRED, expired:getState())
        assert.is_nil(expired:getToken())
    end)

    it("treats a token without expiry as valid", function()
        local store = Fakes.store()
        local auth = newAuth({ loginResponse("opaque-token") }, store)
        assert.is_true(auth:signIn("a@b.c", "pw"))
        assert.is_nil(store.data.expires_at)
        assert.equal(Auth.STATE_VALID, auth:getState())
    end)

    it("restores the token into the API on start", function()
        local store = Fakes.store{ token = "t", handle = "h", expires_at = EXP }
        local _, api = newAuth({}, store)
        assert.equal("t", api.token)
    end)

    it("does not load an expired token into the API", function()
        local store = Fakes.store{ token = "t", handle = "h", expires_at = NOW - 1 }
        local _, api = newAuth({}, store)
        assert.is_nil(api.token)
    end)

    it("marks a token refused by Literal until the next sign-in", function()
        local store = Fakes.store{ token = "t", handle = "h", expires_at = EXP }
        local auth, api = newAuth({ loginResponse(Fakes.jwt{ exp = EXP }) },
                                  store)
        auth:markRejected()
        assert.equal(Auth.STATE_REJECTED, auth:getState())
        assert.is_nil(api.token)
        assert.is_true(auth:signIn("a@b.c", "pw"))
        assert.equal(Auth.STATE_VALID, auth:getState())
    end)

    it("signs out and clears every stored key", function()
        local store = Fakes.store{ token = "t", handle = "h",
            expires_at = EXP, signed_in_at = NOW, rejected = true }
        local auth, api = newAuth({}, store)
        auth:signOut()
        assert.same({}, store.data)
        assert.is_nil(api.token)
        assert.equal(Auth.STATE_SIGNED_OUT, auth:getState())
    end)
end)
