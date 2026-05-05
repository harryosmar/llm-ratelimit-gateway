local prometheus = require "prometheus"

local M = {}
local _prom

function M.init()
    _prom = prometheus.init("prometheus_metrics", { sync_interval = 3 })

    M.requests = _prom:counter(
        "llm_requests_total",
        "Total LLM requests",
        { "user", "model", "status" })

    M.tokens = _prom:counter(
        "llm_tokens_total",
        "Total tokens processed",
        { "user", "model", "type" })

    M.cost = _prom:counter(
        "llm_cost_usd_total",
        "Total cost in USD",
        { "user", "model" })

    M.rl_hits = _prom:counter(
        "llm_ratelimit_hits_total",
        "Rate limit rejections",
        { "user", "limit_type" })

    M.latency = _prom:histogram(
        "llm_request_duration_seconds",
        "Upstream LLM latency",
        { "user", "model" },
        { 0.5, 1, 2, 5, 10, 30, 60 })

    M.rpm_current = _prom:gauge("llm_rpm_current",           "RPM used in window",   { "user" })
    M.tpm_current = _prom:gauge("llm_tpm_current",           "TPM used in window",   { "user" })
    M.daily_cost  = _prom:gauge("llm_daily_cost_usd",        "Daily cost so far",    { "user" })
    M.rpm_limit   = _prom:gauge("llm_rpm_limit",             "Configured RPM limit", { "user" })
    M.tpm_limit   = _prom:gauge("llm_tpm_limit",             "Configured TPM limit", { "user" })
    M.daily_limit = _prom:gauge("llm_daily_cost_limit_usd",  "Daily cost limit",     { "user" })
end

function M.collect()
    _prom:collect()
end

return M
