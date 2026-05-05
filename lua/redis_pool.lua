local redis  = require "resty.redis"
local config = require "config"

local M = {}
local _sha_cache = {}

function M.get()
    local red = redis:new()
    red:set_timeouts(config.redis.timeout, config.redis.timeout, config.redis.timeout)

    local ok, err = red:connect(config.redis.host, config.redis.port)
    if not ok then
        return nil, "redis connect failed: " .. (err or "unknown")
    end

    if config.redis.password then
        local res, err2 = red:auth(config.redis.password)
        if not res then
            red:close()
            return nil, "redis auth failed: " .. (err2 or "unknown")
        end
    end

    return red, nil
end

function M.put(red)
    if not red then return end
    local ok, err = red:set_keepalive(config.redis.pool_idle_ms, config.redis.pool_size)
    if not ok then red:close() end
end

-- Load a Redis Lua script and cache its SHA per worker.
-- Script source is stored in a shared dict keyed by script_key .. "_script_src".
function M.ensure_sha(red, script_key)
    if _sha_cache[script_key] then return _sha_cache[script_key], nil end

    local shared = ngx.shared.script_sha_cache
    local src = shared:get(script_key .. "_script_src")
    if not src then return nil, "script source not found: " .. script_key end

    local sha, err = red:script("LOAD", src)
    if not sha then return nil, "SCRIPT LOAD failed: " .. (err or "unknown") end

    _sha_cache[script_key] = sha
    return sha, nil
end

-- Run EVALSHA with automatic NOSCRIPT retry.
function M.evalsha(red, script_key, keys, args)
    local sha, err = M.ensure_sha(red, script_key)
    if not sha then return nil, err end

    local all = { sha, #keys }
    for _, k in ipairs(keys) do all[#all + 1] = k end
    for _, a in ipairs(args)  do all[#all + 1] = a end

    local result, err2 = red:evalsha(unpack(all))
    if err2 and err2:find("NOSCRIPT", 1, true) then
        _sha_cache[script_key] = nil
        sha, err = M.ensure_sha(red, script_key)
        if not sha then return nil, err end
        all[1] = sha
        result, err2 = red:evalsha(unpack(all))
    end
    return result, err2
end

return M
