# CLAUDE.md — LLM Rate Limit Gateway

## What this is

OpenResty (Nginx + LuaJIT) reverse proxy that rate-limits LLM API traffic per user API key. Enforces RPM, TPM (sliding window), and daily USD cost cap. All state lives in Redis. Fully ENV-driven — no config file edits needed.

## Running it

```bash
REDIS_PASSWORD=changeme ADMIN_TOKEN=mysecret docker compose up --build
curl http://localhost:8080/health   # smoke test
```

## Testing changes

After editing any Lua file, rebuild and restart the gateway:
```bash
docker compose up --build gateway
```

After editing `nginx.conf` or `gateway.conf`, you can also test config syntax before building:
```bash
docker run --rm -v $(pwd)/nginx.conf:/usr/local/openresty/nginx/conf/nginx.conf \
  openresty/openresty:1.25.3.2-alpine openresty -t
```

## Key constraints — do not break these

### Cosockets are disabled in `log_by_lua*`
`resty.redis` uses cosockets, which are unavailable in `log_by_lua*`. All Redis calls in `record_usage.lua` **must** stay inside the `ngx.timer.at(0, function(premature) ... end)` wrapper. Moving them outside will break with: `API disabled in the context of log_by_lua*`.

### `ngx.var` is unavailable inside timer callbacks
`ngx.var.request_id` (and all `ngx.var.*`) cannot be accessed inside `ngx.timer.at` callbacks. Capture any needed `ngx.var` values as local variables **before** calling `ngx.timer.at`, then use those locals as upvalues inside the callback. `logger.lua` handles this gracefully with `pcall`, and `record_usage.lua` captures `request_id` before the timer.

### `env` directives must be at the top level of `nginx.conf`
Nginx strips all environment variables by default except `TZ`. Every `os.getenv()` call in Lua will return `nil` unless the variable is declared with `env VARNAME;` at the **top level** of `nginx.conf` (before `events {}`). Adding a new ENV var requires a line here AND in `docker-compose.yml`.

### Redis Lua scripts must be loaded into shared dict at `init_by_lua`
The `rpm_check.lua` and `tpm_check.lua` scripts are read from disk and stored in `ngx.shared.script_sha_cache` during the `init_by_lua_block` in `nginx.conf`. The SHA is computed per-worker in `redis_pool.ensure_sha()` the first time EVALSHA is called. If you add a new Redis Lua script, add a `load_script()` call to `init_by_lua_block`.

### `proxy_ssl_server_name on` is required for HTTPS upstreams
Without SNI, OpenAI and Anthropic return an SSL handshake failure. This directive is set on both `/openai/` and `/anthropic/` location blocks in `gateway.conf`.

### DNS resolver must be set for Lua hostname resolution
`resty.redis` resolves `REDIS_HOST` via the system resolver. OpenResty requires an explicit `resolver` directive — without it, Lua hostname lookups silently fail. The resolver is set to Docker's internal DNS: `resolver 127.0.0.11 valid=30s;` in `nginx.conf`. If deploying outside Docker (e.g., Kubernetes), change this to the cluster DNS (`kube-dns` or `coredns` IP).

## File map

| File | Phase | Purpose |
|------|-------|---------|
| `lua/config.lua` | startup | All ENV → Lua config. No deps. |
| `lua/redis_pool.lua` | all | Pool get/put, AUTH, EVALSHA + NOSCRIPT retry |
| `lua/user_config.lua` | access | Redis-backed limits, 60s shared-dict cache |
| `lua/circuit_breaker.lua` | access + log-timer | Redis-backed CB, 5s local cache |
| `lua/logger.lua` | all | Structured JSON to ngx.log — pcall-safe in timers |
| `lua/estimate_tokens.lua` | access | `ceil(len/4)` token estimate |
| `lua/extract_usage.lua` | log-timer | Parse `usage` from JSON body or SSE tail |
| `lua/check_limits.lua` | `access_by_lua` | Auth → CB → RPM → TPM → cost → pre-commit est cost |
| `lua/record_usage.lua` | `log_by_lua` | Timer: correct TPM+cost, update CB, emit metrics |
| `lua/metrics_registry.lua` | worker init | Prometheus counter/histogram/gauge objects |
| `lua/metrics.lua` | `content_by_lua` | `/metrics`: B1 counters + B2 Redis SCAN gauges |
| `lua/scripts/rpm_check.lua` | Redis | Atomic sliding-window RPM (EVALSHA) |
| `lua/scripts/tpm_check.lua` | Redis | Atomic sliding-window TPM + token sum (EVALSHA) |

## Redis key schema

```
rl:{api_key}:rpm              sorted set   score=epoch_ms  member=req_id
rl:{api_key}:tpm              sorted set   score=epoch_ms  member={tokens}:{req_id}
rl:{api_key}:cost:YYYY-MM-DD  string       float USD (accumulated)
config:user:{api_key}         string       JSON limits (set by admin API)
cb:{backend}:state            string       "closed" | "open" | "half_open"
cb:{backend}:failures         string       int (cross-pod failure counter)
cb:{backend}:open_until       string       unix timestamp float
```

## check_limits.lua flow

1. Extract `api_key` from `Authorization: Bearer` or `x-api-key`
2. Return 401 if missing
3. Check circuit breaker — 503 if open
4. `ngx.req.read_body()` → decode JSON → get `model`, detect `stream`
5. If `stream=true` and OpenAI backend → inject `stream_options.include_usage:true`
6. Estimate tokens: `ceil(#body / 4)`
7. Load per-user limits from `user_config.get_limits()`
8. EVALSHA `rpm_check` → 429 if over (rollback: nothing yet)
9. EVALSHA `tpm_check` → 429 if over (rollback: ZREM RPM entry)
10. `GET cost_key` → 429 if >= daily limit (rollback: ZREM RPM + TPM entries)
11. Pre-commit estimated cost via `INCRBYFLOAT cost_key est_cost`
12. Set `ngx.ctx.*` for use by record_usage.lua
13. Set `X-RateLimit-*` headers

## record_usage.lua flow (inside timer)

1. CB outcome: `record_failure` if status >= 500, else `record_success`
2. Parse actual tokens from buffered response (SSE or JSON)
3. On parse failure: log WARN, keep estimated cost, return
4. ZREM estimate from TPM key, ZADD actual
5. `INCRBYFLOAT cost_key (actual_cost - est_cost)` — may be negative
6. Increment Prometheus counters
7. Structured log

## Adding a new LLM backend

1. Add a new `location /newprovider/` block in `gateway.conf` — copy from the Anthropic block
2. Update `get_backend_name()` in `check_limits.lua` to return a unique string for the new path
3. Add any provider-specific request headers in the `proxy_set_header` directives
4. If the provider uses a non-standard usage format in SSE, extend `extract_usage.from_sse()`

## Changing rate limit defaults

Edit `docker-compose.yml` environment section or pass `-e` flags to `docker run`. No code changes needed. Per-user overrides via `USER_LIMITS_JSON` or the admin API at runtime.

## Fail-open vs fail-closed

Currently: if Redis is unreachable in the access phase, the request is allowed through (fail-open). To switch to fail-closed, replace the `return` after the Redis error log in `check_limits.lua` with `return ngx.exit(503)`.
