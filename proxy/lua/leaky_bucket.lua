-- leaky_bucket.lua
-- Simulates a leaky bucket by counting requests in a sliding 1-second window.
-- Each client IP gets its own Redis counter with a 1-second TTL.
-- Requests beyond the limit are rejected with HTTP 429.
--
-- Effective behaviour: the bucket "leaks" at a steady rate (RATE_LIMIT r/s).
-- Excess requests are dropped immediately (no queuing).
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
    local key = "lb:" .. client_ip

    local red = redis:new()
    red:set_timeout(100)

    local ok, err = red:connect(REDIS_HOST, REDIS_PORT)
    if not ok then
        ngx.log(ngx.ERR, "leaky_bucket: redis connect failed: ", err)
        return  -- fail open
    end

    local count, err = red:incr(key)
    if not count then
        ngx.log(ngx.ERR, "leaky_bucket: redis INCR failed: ", err)
        red:set_keepalive(1000, 10)
        return  -- fail open
    end

    -- Set TTL only on the first request in the window
    if count == 1 then
        red:expire(key, 1)
    end

    red:set_keepalive(1000, 10)

    ngx.header["X-RateLimit-Limit"]     = RATE_LIMIT
    ngx.header["X-RateLimit-Remaining"] = math.max(0, RATE_LIMIT - count)
    ngx.header["X-RateLimit-Algo"]      = "leaky-bucket"

    if count > RATE_LIMIT then
        ngx.header["Retry-After"] = "1"
        ngx.status = 429
        ngx.say('{"error":"rate limit exceeded","algo":"leaky-bucket","limit":' .. RATE_LIMIT .. '}')
        ngx.exit(429)
    end
end
