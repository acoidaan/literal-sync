-- Unit test of literal/background (SIMULATED timers).
local Background = require("literal/background")

describe("literal.background", function()
    local timers

    local function schedule(seconds, fn)
        table.insert(timers, { seconds = seconds, fn = fn })
    end

    before_each(function() timers = {} end)

    it("yields on sleep and resumes from the timer", function()
        local steps, result = {}, nil
        Background.start(function(sleep)
            table.insert(steps, "a")
            sleep(2)
            table.insert(steps, "b")
        end, schedule, function(ok) result = ok end)
        assert.same({ "a" }, steps)
        assert.is_nil(result)
        assert.equal(2, timers[1].seconds)
        timers[1].fn()
        assert.same({ "a", "b" }, steps)
        assert.is_true(result)
    end)

    it("reports errors once and never raises", function()
        local calls = {}
        Background.start(function(sleep)
            sleep(-1)
            error("boom")
        end, schedule, function(ok, err)
            table.insert(calls, { ok, err })
        end)
        assert.equal(0, timers[1].seconds)
        timers[1].fn()
        assert.equal(1, #calls)
        assert.is_false(calls[1][1])
        assert.truthy(tostring(calls[1][2]):find("boom", 1, true))
    end)

    it("finishes immediately when the job never sleeps", function()
        local done = false
        Background.start(function() end, schedule, function(ok) done = ok end)
        assert.is_true(done)
        assert.equal(0, #timers)
    end)
end)
