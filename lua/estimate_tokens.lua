local M = {}

-- Rough token estimate: 1 token ≈ 4 bytes of UTF-8 text.
-- Used for pre-flight budget check before the real count comes back from the API.
function M.from_body(body_str)
    if not body_str or #body_str == 0 then return 1 end
    return math.ceil(#body_str / 4)
end

return M
