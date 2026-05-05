-- KEYS[1]=rpm_key  ARGV[1]=now_ms  ARGV[2]=window_ms  ARGV[3]=limit  ARGV[4]=req_id
-- Returns {current_count, allowed}  (allowed=1 means passed and recorded)
local window_start = tonumber(ARGV[1]) - tonumber(ARGV[2])
redis.call("ZREMRANGEBYSCORE", KEYS[1], "-inf", window_start)
local current = redis.call("ZCARD", KEYS[1])
if current >= tonumber(ARGV[3]) then return {current, 0} end
redis.call("ZADD", KEYS[1], tonumber(ARGV[1]), ARGV[4])
redis.call("PEXPIRE", KEYS[1], tonumber(ARGV[2]) + 5000)
return {current + 1, 1}
