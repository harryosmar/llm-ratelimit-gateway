local cjson = require "cjson.safe"

local M = {}

local function get_request_id()
    local ok, val = pcall(function() return ngx.var.request_id end)
    return ok and val or nil
end

local function emit(level_fn, level_name, data)
    data.level      = level_name
    data.time_ms    = math.floor(ngx.now() * 1000)
    data.request_id = data.request_id or get_request_id()
    level_fn(cjson.encode(data))
end

function M.info(data)
    emit(function(s) ngx.log(ngx.INFO, s) end, "info", data)
end

function M.warn(data)
    emit(function(s) ngx.log(ngx.WARN, s) end, "warn", data)
end

function M.error(data)
    emit(function(s) ngx.log(ngx.ERR, s) end, "error", data)
end

return M
