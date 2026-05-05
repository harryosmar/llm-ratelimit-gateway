-- log_by_lua* runs after the response; cosockets are disabled here.
-- All Redis + circuit-breaker work is deferred to a 0-delay timer which
-- runs in a background light-thread where cosockets ARE available.

local ctx = ngx.ctx

local user_key    = ctx.user_key
local req_id      = ctx.req_id
local est_tokens  = ctx.est_tokens or 0
local model       = ctx.req_model  or "unknown"
local backend     = ctx.backend_name or "llm"
local est_cost    = ctx.est_cost   or 0
local is_stream   = ctx.is_stream  or false
local buf         = ctx.resp_chunks or ""
local status      = ngx.status
local req_start   = ctx.req_start_ms or ngx.now()
local latency     = ngx.now() - req_start
-- Capture ngx.var.request_id now; it's unavailable inside timer callbacks
local request_id  = ngx.var.request_id

if not user_key or not req_id then return end

-- Determine if this was SSE from the response Content-Type
local ct = ngx.header["Content-Type"] or ""
local is_sse = ct:find("text/event%-stream", 1, true) ~= nil or is_stream

-- Capture all values needed by the timer in upvalues (ngx.* unavailable in timer)
local ok, err = ngx.timer.at(0, function(premature)
    if premature then return end

    local redis_pool = require "redis_pool"
    local extract    = require "extract_usage"
    local config     = require "config"
    local cb_mod     = require "circuit_breaker"
    local log        = require "logger"
    local reg        = require "metrics_registry"

    -- Circuit breaker outcome
    if status >= 500 then
        cb_mod.record_failure(backend)
    else
        cb_mod.record_success(backend)
    end

    -- Parse actual token usage
    local prompt_tokens, completion_tokens, parse_err
    if is_sse then
        prompt_tokens, completion_tokens = extract.from_sse(buf)
        if not prompt_tokens then parse_err = completion_tokens end
    else
        prompt_tokens, completion_tokens = extract.from_json(buf)
        if not prompt_tokens then parse_err = completion_tokens end
    end

    if parse_err then
        log.warn({
            event      = "usage_parse_failed",
            user       = user_key,
            model      = model,
            error      = parse_err,
            status     = status,
            request_id = request_id,
        })
        -- Estimated cost already committed in check_limits — leave it in place.
        reg.requests:inc(1, { user_key, model, tostring(status) })
        reg.latency:observe(latency, { user_key, model })
        return
    end

    prompt_tokens     = prompt_tokens or 0
    completion_tokens = completion_tokens or 0

    local today    = os.date("!%Y-%m-%d")
    local tpm_key  = "rl:" .. user_key .. ":tpm"
    local cost_key = "rl:" .. user_key .. ":cost:" .. today

    local pricing  = config.model_pricing[model] or config.default_pricing
    local cost_usd = (prompt_tokens / 1000 * pricing.input) +
                     (completion_tokens / 1000 * pricing.output)

    local red, redis_err = redis_pool.get()
    if not red then
        log.error({ event = "redis_unavailable_log_phase", error = redis_err, user = user_key,
                    request_id = request_id })
        reg.requests:inc(1, { user_key, model, tostring(status) })
        reg.latency:observe(latency, { user_key, model })
        return
    end

    -- Correct TPM: remove estimate entry, add actual
    local now_ms = math.floor(ngx.now() * 1000)
    red:zrem(tpm_key, est_tokens .. ":" .. req_id)
    red:zadd(tpm_key, now_ms, (prompt_tokens + completion_tokens) .. ":" .. req_id)

    -- Correct cost: apply delta (actual − estimate); may be negative
    local correction = cost_usd - est_cost
    if correction ~= 0 then
        red:incrbyfloat(cost_key, correction)
    end

    redis_pool.put(red)

    -- Prometheus B1 counters
    reg.requests:inc(1, { user_key, model, tostring(status) })
    reg.tokens:inc(prompt_tokens,     { user_key, model, "input"  })
    reg.tokens:inc(completion_tokens, { user_key, model, "output" })
    reg.cost:inc(cost_usd,            { user_key, model })
    reg.latency:observe(latency,      { user_key, model })

    log.info({
        event             = "request_complete",
        user              = user_key,
        model             = model,
        backend           = backend,
        prompt_tokens     = prompt_tokens,
        completion_tokens = completion_tokens,
        cost_usd          = cost_usd,
        latency_ms        = math.floor(latency * 1000),
        status            = status,
        request_id        = request_id,
    })
end)

if not ok then
    ngx.log(ngx.ERR, "record_usage: failed to schedule timer: " .. (err or "unknown"))
end
