-- token_bucket.lua
-- Implements a token bucket using an atomic Redis Lua script.
-- Each client IP has a bucket of tokens that refills at RATE_LIMIT tokens/second
-- up to a maximum of BURST_SIZE tokens.
-- A request consumes one token; if no tokens are available, HTTP 429 is returned.
--
-- Effective behaviour: short bursts (up to BURST_SIZE) are allowed, then
-- the rate settles to RATE_LIMIT r/s.
--
-- Returns a function so that require() caches the function, not the execution.
-- nginx.conf calls handler() on every request.

local redis = require "resty.redis"

-- Read env vars once at module load time (cached for the worker's lifetime)
local RATE_LIMIT  = tonumber(os.getenv("RATE_LIMIT"))  or 10
local BURST_SIZE  = tonumber(os.getenv("BURST_SIZE"))  or 20
local REDIS_HOST  = os.getenv("REDIS_HOST") or "redis-service"
local REDIS_PORT  = tonumber(os.getenv("REDIS_PORT"))  or 6379

-- Atomic Lua script executed inside Redis.
-- KEYS[1] = tokens key, KEYS[2] = timestamp key
-- ARGV[1] = rate (tokens/s), ARGV[2] = burst, ARGV[3] = now (seconds, float)
local SCRIPT = [[
local tokens_key = KEYS[1]
local ts_key     = KEYS[2]
local rate       = tonumber(ARGV[1])
local burst      = tonumber(ARGV[2])
local now        = tonumber(ARGV[3])

local tokens = tonumber(redis.call("get", tokens_key))
local last_ts = tonumber(redis.call("get", ts_key))

if tokens == nil then
    tokens  = burst
    last_ts = now
end

-- Refill tokens based on elapsed time
local elapsed = math.max(0, now - last_ts)
tokens = math.min(burst, tokens + elapsed * rate)

local allowed = 0
if tokens >= 1 then
    tokens  = tokens - 1
    allowed = 1
end

-- Persist updated state with a TTL of burst/rate + 1 seconds
local ttl = math.ceil(burst / rate) + 1
redis.call("set", tokens_key, tokens,  "EX", ttl)
redis.call("set", ts_key,     now,     "EX", ttl)

return { allowed, math.floor(tokens) }
]]

return function()
    local client_ip  = ngx.var.remote_addr
    local tokens_key = "tb:tokens:" .. client_ip
    local ts_key     = "tb:ts:"     .. client_ip

    local red = redis:new()
    red:set_timeout(100)

    local ok, err = red:connect(REDIS_HOST, REDIS_PORT)
    if not ok then
        ngx.log(ngx.ERR, "token_bucket: redis connect failed: ", err)
        return
    end

    local now = ngx.now()  -- float seconds

    local result, err = red:eval(SCRIPT, 2, tokens_key, ts_key,
                                  RATE_LIMIT, BURST_SIZE, now)

    red:set_keepalive(1000, 10)

    if not result then
        ngx.log(ngx.ERR, "token_bucket: eval failed: ", err)
        return
    end

    local allowed     = result[1]
    local tokens_left = result[2]

    ngx.header["X-RateLimit-Limit"]     = BURST_SIZE
    ngx.header["X-RateLimit-Remaining"] = tokens_left
    ngx.header["X-RateLimit-Algo"]      = "token-bucket"

    if allowed == 0 then
        ngx.header["Retry-After"] = "1"
        ngx.status = 429
        ngx.say('{"error":"rate limit exceeded","algo":"token-bucket","burst":' .. BURST_SIZE .. ',"rate":' .. RATE_LIMIT .. '}')
        ngx.exit(429)
    end
end
