local redis_pool = require "redis_pool"
local config     = require "config"
local log        = require "logger"

local M = {}
local _cache = ngx.shared.circuit_breaker

local CACHE_TTL = 5

local function rkey(backend, suffix) return "cb:" .. backend .. ":" .. suffix end
local function ckey(backend, suffix) return backend .. ":" .. suffix end

local function get_state(backend)
    local v = _cache:get(ckey(backend, "state"))
    if v then return v end

    local red, err = redis_pool.get()
    if not red then return "closed" end
    local state = red:get(rkey(backend, "state"))
    redis_pool.put(red)

    state = (state and state ~= ngx.null) and state or "closed"
    _cache:set(ckey(backend, "state"), state, CACHE_TTL)
    return state
end

local function set_state(backend, state, open_until)
    _cache:delete(ckey(backend, "state"))

    local red, err = redis_pool.get()
    if not red then return end
    red:set(rkey(backend, "state"), state)
    if open_until then
        red:set(rkey(backend, "open_until"), tostring(open_until))
    end
    redis_pool.put(red)

    log.warn({ event = "circuit_breaker_transition", backend = backend, state = state })
end

-- Returns true if the request should be allowed through.
function M.allow(backend)
    local state = get_state(backend)
    if state == "closed" then return true end

    if state == "open" then
        local red, err = redis_pool.get()
        local open_until = 0
        if red then
            local v = red:get(rkey(backend, "open_until"))
            open_until = tonumber(v) or 0
            redis_pool.put(red)
        end
        if ngx.now() >= open_until then
            set_state(backend, "half_open")
            return true
        end
        return false
    end

    return true  -- half_open: allow one probe through
end

function M.record_success(backend)
    local state = get_state(backend)
    if state == "half_open" then
        local red, _ = redis_pool.get()
        if not red then return end
        local s = red:incr(rkey(backend, "successes"))
        if tonumber(s) >= config.cb.success_threshold then
            red:del(rkey(backend, "failures"))
            red:del(rkey(backend, "successes"))
            redis_pool.put(red)
            set_state(backend, "closed")
        else
            redis_pool.put(red)
        end
    elseif state == "closed" then
        local red, _ = redis_pool.get()
        if red then
            red:del(rkey(backend, "failures"))
            redis_pool.put(red)
        end
    end
end

function M.record_failure(backend)
    local state = get_state(backend)
    if state == "half_open" then
        set_state(backend, "open", ngx.now() + config.cb.open_duration_s)
        return
    end

    local red, _ = redis_pool.get()
    if not red then return end
    local failures = red:incr(rkey(backend, "failures"))
    red:expire(rkey(backend, "failures"), config.cb.window_s)
    redis_pool.put(red)

    if tonumber(failures) >= config.cb.failure_threshold then
        set_state(backend, "open", ngx.now() + config.cb.open_duration_s)
    end
end

return M
