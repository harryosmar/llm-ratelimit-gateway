local config      = require "config"
local redis_pool  = require "redis_pool"
local user_config = require "user_config"
local cb          = require "circuit_breaker"
local log         = require "logger"
local cjson       = require "cjson.safe"

-- Extract API key from Authorization header or x-api-key
local function get_api_key()
    local auth = ngx.req.get_headers()["Authorization"]
    if auth then
        local key = auth:match("^Bearer%s+(.+)$")
        if key then return key end
    end
    return ngx.req.get_headers()["x-api-key"]
end

-- Determine backend name from request URI (used for circuit breaker key)
local function get_backend_name(uri)
    if uri:find("/openai/", 1, true) then return "openai" end
    if uri:find("/anthropic/", 1, true) then return "anthropic" end
    return "llm"
end

-- Seconds until UTC midnight
local function secs_until_midnight()
    local now = ngx.now()
    local day_secs = 86400
    return day_secs - (now % day_secs)
end

local api_key = get_api_key()
if not api_key or api_key == "" then
    ngx.status = 401
    ngx.header["Content-Type"] = "application/json"
    ngx.say('{"error":"missing API key","message":"Provide Authorization: Bearer <key> or x-api-key header"}')
    return ngx.exit(401)
end

local backend = get_backend_name(ngx.var.request_uri)

-- Circuit breaker check
if not cb.allow(backend) then
    log.warn({ event = "circuit_breaker_open", user = api_key, backend = backend })
    ngx.status = 503
    ngx.header["Content-Type"] = "application/json"
    ngx.header["Retry-After"] = tostring(config.cb.open_duration_s)
    ngx.say('{"error":"upstream_unavailable","message":"LLM backend is temporarily unavailable"}')
    return ngx.exit(503)
end

-- Read and parse request body
ngx.req.read_body()
local body = ngx.req.get_body_data() or ""
local req_obj, _ = cjson.decode(body)
req_obj = req_obj or {}

local model = req_obj.model or "unknown"
local is_stream = req_obj.stream == true

-- Inject stream_options.include_usage for OpenAI streaming so we get usage in the final chunk
if is_stream and backend == "openai" then
    local opts = req_obj.stream_options
    if type(opts) ~= "table" or not opts.include_usage then
        req_obj.stream_options = { include_usage = true }
        local new_body = cjson.encode(req_obj)
        if new_body then
            ngx.req.set_body_data(new_body)
            body = new_body
        end
    end
end

local est_tokens = math.ceil(#body / 4)
local req_id = ngx.var.request_id
local now_ms = math.floor(ngx.now() * 1000)
local today = os.date("!%Y-%m-%d")

local limits = user_config.get_limits(api_key)
local rpm_limit  = limits.rpm            or config.defaults.rpm
local tpm_limit  = limits.tpm            or config.defaults.tpm
local cost_limit = limits.daily_cost_usd or config.defaults.daily_cost_usd

local rpm_key  = "rl:" .. api_key .. ":rpm"
local tpm_key  = "rl:" .. api_key .. ":tpm"
local cost_key = "rl:" .. api_key .. ":cost:" .. today

local red, err = redis_pool.get()
if not red then
    log.error({ event = "redis_unavailable", error = err, user = api_key })
    -- Fail open: let the request through
    ngx.ctx.user_key     = api_key
    ngx.ctx.req_id       = req_id
    ngx.ctx.est_tokens   = est_tokens
    ngx.ctx.req_model    = model
    ngx.ctx.req_start_ms = ngx.now()
    ngx.ctx.backend_name = backend
    return
end

-- RPM check (atomic sliding window)
local rpm_result, rpm_err = redis_pool.evalsha(red, "rpm_check",
    { rpm_key },
    { now_ms, config.window_ms, rpm_limit, req_id })

if rpm_err then
    log.error({ event = "evalsha_error", script = "rpm_check", error = rpm_err })
    redis_pool.put(red)
    ngx.ctx.user_key     = api_key
    ngx.ctx.req_id       = req_id
    ngx.ctx.est_tokens   = est_tokens
    ngx.ctx.req_model    = model
    ngx.ctx.req_start_ms = ngx.now()
    ngx.ctx.backend_name = backend
    return
end

local rpm_current = tonumber(rpm_result[1])
local rpm_allowed = tonumber(rpm_result[2])

if rpm_allowed == 0 then
    redis_pool.put(red)
    log.warn({ event = "rate_limit_hit", user = api_key, limit_type = "rpm",
               current = rpm_current, limit = rpm_limit })
    local reg = require "metrics_registry"
    reg.rl_hits:inc(1, { api_key, "rpm" })
    ngx.status = 429
    ngx.header["Content-Type"] = "application/json"
    ngx.header["Retry-After"] = "60"
    ngx.header["X-RateLimit-Limit-Requests"] = tostring(rpm_limit)
    ngx.header["X-RateLimit-Remaining-Requests"] = "0"
    ngx.say('{"error":"rate_limit_exceeded","limit_type":"rpm","message":"Request rate limit exceeded"}')
    return ngx.exit(429)
end

-- TPM check (atomic sliding window)
local tpm_result, tpm_err = redis_pool.evalsha(red, "tpm_check",
    { tpm_key },
    { now_ms, config.window_ms, tpm_limit, est_tokens, req_id })

if tpm_err then
    log.error({ event = "evalsha_error", script = "tpm_check", error = tpm_err })
    -- Roll back RPM entry
    red:zrem(rpm_key, req_id)
    redis_pool.put(red)
    ngx.ctx.user_key     = api_key
    ngx.ctx.req_id       = req_id
    ngx.ctx.est_tokens   = est_tokens
    ngx.ctx.req_model    = model
    ngx.ctx.req_start_ms = ngx.now()
    ngx.ctx.backend_name = backend
    return
end

local tpm_current = tonumber(tpm_result[1])
local tpm_allowed = tonumber(tpm_result[2])

if tpm_allowed == 0 then
    red:zrem(rpm_key, req_id)
    redis_pool.put(red)
    log.warn({ event = "rate_limit_hit", user = api_key, limit_type = "tpm",
               current = tpm_current, limit = tpm_limit })
    local reg = require "metrics_registry"
    reg.rl_hits:inc(1, { api_key, "tpm" })
    ngx.status = 429
    ngx.header["Content-Type"] = "application/json"
    ngx.header["Retry-After"] = "60"
    ngx.header["X-RateLimit-Limit-Tokens"] = tostring(tpm_limit)
    ngx.header["X-RateLimit-Remaining-Tokens"] = "0"
    ngx.say('{"error":"rate_limit_exceeded","limit_type":"tpm","message":"Token rate limit exceeded"}')
    return ngx.exit(429)
end

-- Daily cost cap check
local cost_current = tonumber(red:get(cost_key)) or 0
if cost_current >= cost_limit then
    red:zrem(rpm_key, req_id)
    red:zrem(tpm_key, est_tokens .. ":" .. req_id)
    redis_pool.put(red)
    log.warn({ event = "rate_limit_hit", user = api_key, limit_type = "cost",
               current = cost_current, limit = cost_limit })
    local reg = require "metrics_registry"
    reg.rl_hits:inc(1, { api_key, "cost" })
    ngx.status = 429
    ngx.header["Content-Type"] = "application/json"
    ngx.header["Retry-After"] = tostring(math.ceil(secs_until_midnight()))
    ngx.say('{"error":"rate_limit_exceeded","limit_type":"daily_cost","message":"Daily cost limit exceeded"}')
    return ngx.exit(429)
end

-- Pre-commit estimated cost so it's recorded even if the pod dies mid-stream
local pricing    = config.model_pricing[model] or config.default_pricing
local est_input  = est_tokens
local est_output = math.ceil(est_tokens * 0.5)
local est_cost   = (est_input / 1000 * pricing.input) + (est_output / 1000 * pricing.output)
red:incrbyfloat(cost_key, est_cost)
red:expire(cost_key, math.ceil(secs_until_midnight()) + 60)

redis_pool.put(red)

-- Store context for record_usage.lua (log phase)
ngx.ctx.user_key     = api_key
ngx.ctx.req_id       = req_id
ngx.ctx.est_tokens   = est_tokens
ngx.ctx.est_cost     = est_cost
ngx.ctx.req_model    = model
ngx.ctx.req_start_ms = ngx.now()
ngx.ctx.backend_name = backend
ngx.ctx.is_stream    = is_stream

-- Informational rate limit headers
ngx.header["X-RateLimit-Limit-Requests"]   = tostring(rpm_limit)
ngx.header["X-RateLimit-Limit-Tokens"]     = tostring(tpm_limit)
ngx.header["X-RateLimit-Remaining-Requests"] = tostring(math.max(0, rpm_limit - rpm_current))
ngx.header["X-RateLimit-Remaining-Tokens"]   = tostring(math.max(0, tpm_limit - tpm_current))
