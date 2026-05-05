local redis_pool = require "redis_pool"
local cjson      = require "cjson.safe"
local config     = require "config"

local M = {}
local _cache    = ngx.shared.config_cache
local CACHE_TTL = 60

local function redis_key(api_key)
    return "config:user:" .. api_key
end

-- Returns limit table for api_key.
-- Read order: local shared-dict cache → Redis → ENV static table → defaults.
function M.get_limits(api_key)
    local cache_key = "limits:" .. api_key

    local cached = _cache:get(cache_key)
    if cached then
        return cjson.decode(cached) or config.defaults
    end

    local red, err = redis_pool.get()
    if not red then
        return config.user_limits[api_key] or config.defaults
    end
    local raw = red:get(redis_key(api_key))
    redis_pool.put(red)

    local limits
    if raw and raw ~= ngx.null then
        limits = cjson.decode(raw) or config.defaults
    else
        limits = config.user_limits[api_key] or config.defaults
    end

    _cache:set(cache_key, cjson.encode(limits), CACHE_TTL)
    return limits
end

function M.set_limits(api_key, limits_table)
    local red, err = redis_pool.get()
    if not red then return false, err end
    red:set(redis_key(api_key), cjson.encode(limits_table))
    redis_pool.put(red)
    _cache:delete("limits:" .. api_key)
    return true, nil
end

function M.delete_limits(api_key)
    local red, err = redis_pool.get()
    if not red then return false, err end
    red:del(redis_key(api_key))
    redis_pool.put(red)
    _cache:delete("limits:" .. api_key)
    return true, nil
end

return M
