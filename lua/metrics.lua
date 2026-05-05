local reg        = require "metrics_registry"
local redis_pool = require "redis_pool"
local config     = require "config"

ngx.header["Content-Type"] = "text/plain; version=0.0.4; charset=utf-8"

-- B2: refresh Redis gauges before emitting
local red, err = redis_pool.get()
if red then
    local now_ms       = math.floor(ngx.now() * 1000)
    local window_start = now_ms - config.window_ms
    local today        = os.date("!%Y-%m-%d")

    -- SCAN for active RPM keys (non-blocking, safe in production)
    local rpm_keys = {}
    local cursor = "0"
    repeat
        local res = red:scan(cursor, "MATCH", "rl:*:rpm", "COUNT", 100)
        cursor = res[1]
        for _, k in ipairs(res[2] or {}) do
            rpm_keys[#rpm_keys + 1] = k
        end
    until cursor == "0"

    for _, rpm_key in ipairs(rpm_keys) do
        local user = rpm_key:match("^rl:(.+):rpm$")
        if user then
            -- RPM current
            red:zremrangebyscore(rpm_key, "-inf", window_start)
            local rpm_val = tonumber(red:zcard(rpm_key)) or 0

            -- TPM current
            local tpm_key = "rl:" .. user .. ":tpm"
            red:zremrangebyscore(tpm_key, "-inf", window_start)
            local members = red:zrange(tpm_key, 0, -1)
            local tpm_val = 0
            for _, m in ipairs(members or {}) do
                local t = m:match("^(%d+):")
                if t then tpm_val = tpm_val + tonumber(t) end
            end

            -- Daily cost
            local cost_key = "rl:" .. user .. ":cost:" .. today
            local cost_val = tonumber(red:get(cost_key)) or 0

            -- Per-user configured limits
            local user_cfg = require "user_config"
            local limits   = user_cfg.get_limits(user)
            local rpm_lim  = limits.rpm            or config.defaults.rpm
            local tpm_lim  = limits.tpm            or config.defaults.tpm
            local cost_lim = limits.daily_cost_usd or config.defaults.daily_cost_usd

            reg.rpm_current:set(rpm_val,  { user })
            reg.tpm_current:set(tpm_val,  { user })
            reg.daily_cost:set(cost_val,  { user })
            reg.rpm_limit:set(rpm_lim,    { user })
            reg.tpm_limit:set(tpm_lim,    { user })
            reg.daily_limit:set(cost_lim, { user })
        end
    end

    redis_pool.put(red)
else
    ngx.log(ngx.WARN, "metrics: redis unavailable: " .. (err or "unknown"))
end

-- B1 + B2: emit all prometheus metrics
reg.collect()
