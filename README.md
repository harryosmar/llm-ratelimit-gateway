# LLM Rate Limit Gateway

A reverse-proxy gateway that enforces per-user rate limits on LLM API traffic (OpenAI, Anthropic). Sits between your clients and the LLM providers — checks limits before forwarding, records actual usage after.

**Stack**: OpenResty (Nginx + LuaJIT) · Redis · Docker Compose

---

## Rate limit dimensions

| Dimension | Mechanism | Key |
|-----------|-----------|-----|
| Requests/min (RPM) | Sliding window sorted set | `rl:{key}:rpm` |
| Tokens/min (TPM) | Sliding window sorted set | `rl:{key}:tpm` |
| Daily cost (USD) | Running float | `rl:{key}:cost:YYYY-MM-DD` |

All three dimensions are enforced atomically per-user API key.

---

## Quick start

```bash
# Minimum — uses default limits (60 RPM, 100k TPM, $10/day)
REDIS_PASSWORD=changeme ADMIN_TOKEN=mysecret docker compose up --build

# Verify
curl http://localhost:8080/health
```

To proxy an OpenAI request:
```bash
curl http://localhost:8080/openai/v1/chat/completions \
  -H "Authorization: Bearer $OPENAI_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{"model":"gpt-4o","messages":[{"role":"user","content":"Hello"}]}'
```

To proxy an Anthropic request:
```bash
curl http://localhost:8080/anthropic/v1/messages \
  -H "x-api-key: $ANTHROPIC_API_KEY" \
  -H "anthropic-version: 2023-06-01" \
  -H "Content-Type: application/json" \
  -d '{"model":"claude-sonnet-4-6","max_tokens":100,"messages":[{"role":"user","content":"Hello"}]}'
```

---

## Configuration

All configuration is via environment variables — no file editing required.

### Core limits

| Variable | Default | Description |
|----------|---------|-------------|
| `DEFAULT_RPM` | `60` | Requests per minute (per user) |
| `DEFAULT_TPM` | `100000` | Tokens per minute (per user) |
| `DEFAULT_DAILY_COST_USD` | `10.0` | Daily spend cap in USD |
| `RATELIMIT_WINDOW_MS` | `60000` | Sliding window size in ms |

### Per-user overrides

Pass a JSON string to override limits for specific API keys:

```bash
USER_LIMITS_JSON='{"sk-vip":{"rpm":500,"tpm":1000000,"daily_cost_usd":100}}'
```

Per-user limits can also be set at runtime without a restart — see [Admin API](#admin-api).

### Model pricing

```bash
MODEL_PRICING_JSON='{"gpt-4o":{"input":0.0025,"output":0.01},"gpt-4o-mini":{"input":0.00015,"output":0.0006}}'
DEFAULT_PRICING_JSON='{"input":0.005,"output":0.015}'
```

### Redis

| Variable | Default | Description |
|----------|---------|-------------|
| `REDIS_HOST` | `127.0.0.1` | Redis hostname |
| `REDIS_PORT` | `6379` | Redis port |
| `REDIS_PASSWORD` | _(none)_ | Redis AUTH password |
| `REDIS_TIMEOUT_MS` | `1000` | Connect/read/write timeout |
| `REDIS_POOL_SIZE` | `100` | Max idle connections per worker |

### Circuit breaker

| Variable | Default | Description |
|----------|---------|-------------|
| `CB_FAILURE_THRESHOLD` | `5` | Failures before opening |
| `CB_SUCCESS_THRESHOLD` | `2` | Successes in half-open before closing |
| `CB_OPEN_DURATION_S` | `30` | Seconds the breaker stays open |
| `CB_WINDOW_S` | `60` | Window for counting failures |

### Admin API

| Variable | Description |
|----------|-------------|
| `ADMIN_TOKEN` | Bearer token required for `/admin/*` — **must be set** to enable the admin API |

---

## Endpoints

### `GET /health`
Always returns `{"status":"ok"}`. No auth required.

### `POST /openai/*`
Proxied to `https://api.openai.com` with rate limits applied. Pass your real OpenAI key in `Authorization: Bearer <key>`.

### `POST /anthropic/*`
Proxied to `https://api.anthropic.com`. Pass your real Anthropic key in `x-api-key`.

### `GET /metrics`
Prometheus metrics (restricted to internal network). Includes:
- `llm_requests_total` — counters by user/model/status
- `llm_tokens_total` — input and output token counters
- `llm_cost_usd_total` — cumulative cost
- `llm_ratelimit_hits_total` — rejections by limit type
- `llm_request_duration_seconds` — upstream latency histogram
- `llm_rpm_current` / `llm_tpm_current` / `llm_daily_cost_usd` — live gauges from Redis

### Admin API (restricted to internal network)

```bash
# Get current limits for a key
curl -H "Authorization: Bearer $ADMIN_TOKEN" \
  http://localhost:8080/admin/users/sk-mykey

# Set limits (takes effect within 60 seconds on all pods)
curl -X PUT -H "Authorization: Bearer $ADMIN_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"rpm":200,"tpm":500000,"daily_cost_usd":50}' \
  http://localhost:8080/admin/users/sk-mykey

# Remove overrides (reverts to defaults)
curl -X DELETE -H "Authorization: Bearer $ADMIN_TOKEN" \
  http://localhost:8080/admin/users/sk-mykey
```

---

## Response headers

Every proxied response includes:

```
X-Request-ID: <uuid>                  # correlation ID
X-RateLimit-Limit-Requests: 60        # RPM limit
X-RateLimit-Remaining-Requests: 58    # remaining in current window
X-RateLimit-Limit-Tokens: 100000
X-RateLimit-Remaining-Tokens: 99800
```

On 429 responses:
```
Retry-After: 60    # seconds to wait
```

---

## Verifying rate limits in Redis

```bash
# Inspect current state
docker compose exec redis redis-cli -a $REDIS_PASSWORD

> KEYS rl:*
> ZRANGE rl:sk-mykey:rpm 0 -1 WITHSCORES
> ZRANGE rl:sk-mykey:tpm 0 -1 WITHSCORES
> GET "rl:sk-mykey:cost:2026-05-04"

# Manually trigger daily cost cap (for testing)
> SET "rl:sk-mykey:cost:2026-05-04" 10.01
```

---

## Monitoring (optional)

Prometheus and Grafana are included in `docker-compose.yml`:

```bash
docker compose up --build   # includes prometheus + grafana
```

- Prometheus: http://localhost:9090
- Grafana: http://localhost:3000 (admin / admin)

Sample PromQL queries:

```promql
# RPM usage % per user
llm_rpm_current / llm_rpm_limit * 100

# Token burn rate
rate(llm_tokens_total[1m]) * 60

# p95 upstream latency
histogram_quantile(0.95, rate(llm_request_duration_seconds_bucket[5m]))

# Rate limit hit rate
rate(llm_ratelimit_hits_total[5m])
```

---

## Architecture

```
Client
  │  Authorization: Bearer <user-api-key>
  ▼
OpenResty :8080
  ├── access_by_lua   check_limits.lua  ─→  Redis (RPM + TPM + daily cost check)
  │                                         Pre-commits estimated cost
  ├── proxy_pass      ─→  api.openai.com / api.anthropic.com
  ├── body_filter     Buffer last 4KB of response (SSE tail for usage chunk)
  └── log_by_lua      record_usage.lua  ─→  Redis (correct TPM + cost delta)
                                            (runs in background timer — cosocket-safe)
```

### Key design choices

**Sliding window (sorted set) not fixed window (INCR)** — fixed windows allow 2× burst at boundary edges. Sorted set with `score=epoch_ms` gives a true rolling window.

**Atomic Redis Lua scripts (EVALSHA)** — ZREMRANGEBYSCORE → ZCARD → ZADD in 3 separate commands has a TOCTOU race. A Redis Lua script runs atomically inside Redis's single-threaded executor.

**Estimated cost pre-committed** — cost is written to Redis in the access phase before proxying. If the pod crashes mid-stream, the estimate stays, so tokens are never "free". The log phase applies a correction (`actual − estimate`).

**4KB SSE tail buffer** — buffering the full response would OOM at scale. The usage object always appears in the final SSE chunk(s), so keeping the last 4KB is sufficient.

**Redis-backed circuit breaker** — failure counters and state live in Redis so all pods share one view. A 5-second local cache keeps Redis reads off the hot path.

**`log_by_lua` timer deferral** — OpenResty disables cosockets in `log_by_lua*`. All Redis writes in the log phase run inside `ngx.timer.at(0, ...)` which has full cosocket support.

---

## Directory structure

```
llm-ratelimit/
├── Dockerfile
├── docker-compose.yml
├── nginx.conf                  ← env declarations, shared dicts, script loader
├── prometheus.yml
├── conf.d/
│   └── gateway.conf            ← location blocks for /health /metrics /admin /openai /anthropic
└── lua/
    ├── config.lua              ← ENV-driven config
    ├── redis_pool.lua          ← connection pool + AUTH + EVALSHA
    ├── user_config.lua         ← Redis-backed dynamic limits + 60s local cache
    ├── circuit_breaker.lua     ← Redis-backed CB + 5s local cache
    ├── logger.lua              ← structured JSON logger
    ├── estimate_tokens.lua     ← ceil(len/4) pre-flight estimator
    ├── extract_usage.lua       ← parse usage from JSON and SSE responses
    ├── check_limits.lua        ← access phase: auth → CB → RPM → TPM → cost
    ├── record_usage.lua        ← log phase (timer-deferred): correct TPM + cost
    ├── metrics_registry.lua    ← prometheus metric objects
    ├── metrics.lua             ← /metrics handler (B1 counters + B2 Redis gauges)
    └── scripts/
        ├── rpm_check.lua       ← Redis Lua: atomic sliding-window RPM
        └── tpm_check.lua       ← Redis Lua: atomic sliding-window TPM
```
