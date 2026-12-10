--[[--
Runs a job as a coroutine so that its waits do not block KOReader.

The job receives a `sleep(seconds)` function that yields to the UI event loop
and resumes through `schedule(seconds, fn)` (UIManager:scheduleIn on the
device). Network requests themselves are still blocking, but they are short
and the pauses between them (pacing, retries) leave the UI responsive.

@module literal.background
]]

local Background = {}

--- Starts `job(sleep)`; calls `on_finish(ok, err)` exactly once at the end.
function Background.start(job, schedule, on_finish)
    local co
    local finished = false
    local function finish(ok, err)
        if not finished then
            finished = true
            on_finish(ok, err)
        end
    end
    local function step()
        local ok, err = coroutine.resume(co)
        if not ok then
            finish(false, err)
        elseif coroutine.status(co) == "dead" then
            finish(true)
        end
    end
    local function sleep(seconds)
        schedule(math.max(seconds or 0, 0), step)
        coroutine.yield()
    end
    co = coroutine.create(function() job(sleep) end)
    step()
end

return Background
