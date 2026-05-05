local cjson = require "cjson.safe"

local function num(name, default)
    return tonumber(os.getenv(name)) or default
end

local function str(name, default)
    return os.getenv(name) or default
end

local function json(name, default)
    local raw = os.getenv(name)
    if not raw or raw == "" then return default end
    local val, err = cjson.decode(raw)
    if not val then
        io.stderr:write("llm-ratelimit: bad JSON in " .. name .. ": " .. (err or "") .. "\n")
        return default
    end
    return val
end

return {
    window_ms = num("RATELIMIT_WINDOW_MS", 60000),
    defaults = {
        rpm            = num("DEFAULT_RPM",            60),
        tpm            = num("DEFAULT_TPM",            100000),
        daily_cost_usd = num("DEFAULT_DAILY_COST_USD", 10.0),
    },
    user_limits = json("USER_LIMITS_JSON", {}),
    model_pricing = json("MODEL_PRICING_JSON", {
        ["gpt-4o"]            = { input = 0.0025,  output = 0.010  },
        ["gpt-4o-mini"]       = { input = 0.00015, output = 0.0006 },
        ["claude-sonnet-4-6"] = { input = 0.003,   output = 0.015  },
    }),
    default_pricing = json("DEFAULT_PRICING_JSON", { input = 0.005, output = 0.015 }),
    redis = {
        host         = str("REDIS_HOST",         "127.0.0.1"),
        port         = num("REDIS_PORT",         6379),
        password     = str("REDIS_PASSWORD",     nil),
        timeout      = num("REDIS_TIMEOUT_MS",   1000),
        pool_size    = num("REDIS_POOL_SIZE",    100),
        pool_idle_ms = num("REDIS_POOL_IDLE_MS", 10000),
    },
    cb = {
        failure_threshold = num("CB_FAILURE_THRESHOLD", 5),
        success_threshold = num("CB_SUCCESS_THRESHOLD", 2),
        open_duration_s   = num("CB_OPEN_DURATION_S",   30),
        window_s          = num("CB_WINDOW_S",           60),
    },
}
