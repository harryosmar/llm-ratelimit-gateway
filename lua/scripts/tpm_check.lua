-- KEYS[1]=tpm_key  ARGV[1..5]=now_ms,window_ms,limit,est_tokens,req_id
-- Returns {current_tokens, allowed}
local window_start = tonumber(ARGV[1]) - tonumber(ARGV[2])
redis.call("ZREMRANGEBYSCORE", KEYS[1], "-inf", window_start)
local members = redis.call("ZRANGE", KEYS[1], 0, -1)
local total = 0
for _, m in ipairs(members) do
    local t = string.match(m, "^(%d+):")
    if t then total = total + tonumber(t) end
end
local est = tonumber(ARGV[4])
if total + est > tonumber(ARGV[3]) then return {total, 0} end
redis.call("ZADD", KEYS[1], tonumber(ARGV[1]), est .. ":" .. ARGV[5])
redis.call("PEXPIRE", KEYS[1], tonumber(ARGV[2]) + 5000)
return {total + est, 1}
