-- fixed_window.lua
-- Implements a strict fixed window counter.
-- The current second (floor of Unix time) defines the window.
-- All requests from a client IP within that window share one counter.
-- When the counter exceeds RATE_LIMIT, requests are rejected until the next window.
--
-- Effective behaviour: the hard limit resets at every full second boundary.
-- A burst is possible at the seam of two windows (unlike leaky/token bucket).
--
-- Returns a function so that require() caches the function, not the execution.
-- nginx.conf calls handler() on every request.

local redis = require "resty.redis"

-- Read env vars once at module load time (cached for the worker's lifetime)
local RATE_LIMIT = tonumber(os.getenv("RATE_LIMIT")) or 10
local REDIS_HOST = os.getenv("REDIS_HOST") or "redis-service"
local REDIS_PORT = tonumber(os.getenv("REDIS_PORT")) or 6379

return function()
    local client_ip = ngx.var.remote_addr
    -- Key encodes client IP + current second window
    local window    = math.floor(ngx.now())
    local key       = "fw:" .. client_ip .. ":" .. window

    local red = redis:new()
    red:set_timeout(100)

    local ok, err = red:connect(REDIS_HOST, REDIS_PORT)
    if not ok then
        ngx.log(ngx.ERR, "fixed_window: redis connect failed: ", err)
        return
    end

    local count, err = red:incr(key)
    if not count then
        ngx.log(ngx.ERR, "fixed_window: redis INCR failed: ", err)
        red:set_keepalive(1000, 10)
        return
    end

    -- Set TTL of 2 seconds so old keys are cleaned up automatically
    if count == 1 then
        red:expire(key, 2)
    end

    red:set_keepalive(1000, 10)

    -- Time remaining in the current window (for Retry-After header)
    local window_reset = window + 1
    local retry_after  = math.max(1, window_reset - math.floor(ngx.now()))

    ngx.header["X-RateLimit-Limit"]     = RATE_LIMIT
    ngx.header["X-RateLimit-Remaining"] = math.max(0, RATE_LIMIT - count)
    ngx.header["X-RateLimit-Algo"]      = "fixed-window"
    ngx.header["X-RateLimit-Reset"]     = window_reset

    if count > RATE_LIMIT then
        ngx.header["Retry-After"] = retry_after
        ngx.status = 429
        ngx.say('{"error":"rate limit exceeded","algo":"fixed-window","limit":' .. RATE_LIMIT .. ',"reset":' .. window_reset .. '}')
        ngx.exit(429)
    end
end
