# BoxOffice

[![ci](https://github.com/Sent128/boxoffice/actions/workflows/ci.yml/badge.svg)](https://github.com/Sent128/boxoffice/actions/workflows/ci.yml)
![Go version](https://img.shields.io/github/go-mod/go-version/Sent128/boxoffice)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

A concert ticket booking backend in Go, built for the on-sale: the minute when
thousands of people try to buy the same seats at once. Cards get declined, the
payment provider times out and apps retry, and through all of it no seat may
be sold twice and no customer may be charged twice.

Go 1.27, PostgreSQL 17 with `pgx`, Docker, GitHub Actions.

```text
$ make rush
Rushing event 1: 3000 customers (300 at a time) for 600 seats...

  time taken            1.238s
  hold attempts         8548
    seat already taken  8197
    rate limited        0
  checkout retries      3
  unexpected responses  0
  network errors        0
  bookings              351
  seats sold (clients)  592 of 600
  seats sold (database) 592

OK: every sold seat belongs to exactly one booking
```

That run used a payment provider that fails 20% of requests. The counts change
from run to run, but the last line must always say OK. The few unsold seats are
ones no customer happened to pick in their three tries.

## Problems this service solves

Each row links to a short case study covering the situation, why the obvious
code fails, the fix, and the test that proves it.

| # | Problem | Technique |
|---|---------|-----------|
| 01 | [Two people buy the same seat at the same moment](docs/case-studies/01-overselling.md) | `SELECT … FOR UPDATE` in a fixed lock order so overlapping requests cannot deadlock, all-or-nothing holds, and a `CHECK` constraint as a last line of defence |
| 02 | [Customers reserve seats and never pay](docs/case-studies/02-abandoned-holds.md) | Holds expire, and a reaper using `FOR UPDATE SKIP LOCKED` frees their seats. It runs on every instance without leader election |
| 03 | ["I was charged twice"](docs/case-studies/03-double-charge.md) | Stripe-style `Idempotency-Key` middleware, plus an idempotency key on every call to the payment provider |
| 04 | [The payment provider is slow, flaky, or down](docs/case-studies/04-flaky-payment-provider.md) | Per-attempt timeouts, retries with exponential backoff and full jitter, and a circuit breaker that watches the failure rate |
| 05 | [The confirmation that never arrived](docs/case-studies/05-reliable-side-effects-outbox.md) | Transactional outbox, a relay using `SKIP LOCKED` with backoff and dead letters, and idempotent consumers |
| 06 | [The hold expired while the card was being charged](docs/case-studies/06-hold-expires-during-payment.md) | A compensating refund sent through the outbox, plus the one known gap and how production systems close it |
| 07 | [Bots hammering the booking endpoint](docs/case-studies/07-bot-traffic-rate-limiting.md) | A token bucket per customer, answering `429` with an exact `Retry-After` |
| 08 | [Twenty thousand people refreshing one page](docs/case-studies/08-cache-stampede.md) | A one-second cache with `singleflight`, where the shared load ignores the cancellation of whichever caller started it |
| 09 | [Deploying in the middle of a sale](docs/case-studies/09-zero-downtime-deploys.md) | Graceful shutdown that drains readiness first, migrations under an advisory lock, and a request ID on every log line |

## A bug the load test found

The first version of the circuit breaker opened after 5 consecutive failures,
a rule found in many tutorials, and every unit test passed. Then `cmd/rush` ran
3,000 customers against a payment provider failing 20% of requests, a rate the
retries absorb easily. At hundreds of calls per second, five failures in a row
happen within the first second. The breaker opened and turned away every
checkout until the run ended.

The breaker now opens when at least half of the last 50 calls failed. The
window size comes from the odds of a false trip at a 20% failure rate:
2.6 × 10⁻³ per window with 20 calls, 2.1 × 10⁻⁶ with 50.

| Breaker rule | When it trips | Seats sold |
|---|---|---|
| 5 consecutive failures | in the first second, and stays open | 224 of 600 |
| at least 50% of the last 50 calls failed | never, in 8 runs | 588 to 598 of 600 |

[Case study 04](docs/case-studies/04-flaky-payment-provider.md) has the details
and the regression test that keeps the bug from coming back.

## Try it

You need Docker, and Go 1.27 or newer for the load test.

```sh
make up     # PostgreSQL, a mock payment provider that fails 10% of requests, the service
make seed   # one concert with 600 seats in three price zones
make rush   # 3,000 customers, 600 seats
```

Without `make` (on Windows, for example), run the same commands directly:

```sh
docker compose up --build -d
docker compose exec -T postgres psql -U boxoffice -d boxoffice < scripts/seed.sql
go run ./cmd/rush -url http://localhost:8080 -event 1
```

### A purchase by hand

Alice holds the first two seats in section A for 10 minutes:

```console
$ curl -s -X POST localhost:8080/v1/holds \
    -H 'X-Customer-ID: alice' -H 'Idempotency-Key: alice-hold-1' \
    -d '{"event_id": 1, "seat_ids": [1, 2]}'
{"id":"1b6108e1-cc3a-412a-9b1d-f59ee46777a4","event_id":1,"seat_ids":[1,2],"total_satang":1300000,"expires_at":"2026-12-02T11:29:40.6167054+07:00"}
```

Prices are in satang (1 THB = 100 satang), so that is 13,000 THB. Bob asks for
seats 2 and 3 and learns which one he lost:

```console
$ curl -s -X POST localhost:8080/v1/holds \
    -H 'X-Customer-ID: bob' -H 'Idempotency-Key: bob-hold-1' \
    -d '{"event_id": 1, "seat_ids": [2, 3]}'
{"error":{"code":"seats_unavailable","message":"Some of these seats were just taken. Please choose again.","details":{"seat_ids":[2]}}}
```

Alice pays:

```console
$ curl -si -X POST localhost:8080/v1/holds/1b6108e1-cc3a-412a-9b1d-f59ee46777a4/checkout \
    -H 'X-Customer-ID: alice' -H 'Idempotency-Key: alice-pay-1' \
    -d '{"card_token": "tok_visa"}'
HTTP/1.1 201 Created
Content-Type: application/json

{"id":"cab314a4-17c6-4722-840b-63909d3ad3c4","hold_id":"1b6108e1-cc3a-412a-9b1d-f59ee46777a4","event_id":1,"seat_ids":[1,2],"total_satang":1300000,"created_at":"2026-12-02T11:19:40.8141027+07:00"}
```

Her app times out before the response arrives and sends the same request
again. She gets the same booking back, marked as a replay, and her card is not
charged a second time:

```console
HTTP/1.1 201 Created
Content-Type: application/json
Idempotent-Replayed: true

{"id":"cab314a4-17c6-4722-840b-63909d3ad3c4","hold_id":"1b6108e1-cc3a-412a-9b1d-f59ee46777a4", ...}
```

To watch the circuit breaker open and recover, make the provider fail every
request with `PSP_FAILURE_RATE=1 docker compose up -d mockpsp`, then bring it
back with `PSP_FAILURE_RATE=0 docker compose up -d mockpsp`.

## How a purchase works

```mermaid
sequenceDiagram
    actor C as Customer
    participant API as BoxOffice API
    participant DB as PostgreSQL
    participant PSP as Payment provider
    participant R as Outbox relay

    C->>API: POST /v1/holds {seat_ids}
    API->>DB: lock seats (FOR UPDATE), insert hold
    API-->>C: 201 hold, expires in 10 min

    C->>API: POST /v1/holds/{id}/checkout (Idempotency-Key)
    API->>PSP: charge (idempotency key per hold and card)
    PSP-->>API: charge ok
    API->>DB: confirm hold, insert booking and outbox message (one transaction)
    API-->>C: 201 booking

    R->>DB: claim pending messages (SKIP LOCKED)
    R->>C: confirmation (via the notification service)
```

If the customer walks away, the reaper expires the hold and the seats go back
on sale. If the hold expires while the card is being charged, the charge is
refunded through the outbox.

## Architecture

```mermaid
flowchart LR
    subgraph instance["boxoffice (each instance)"]
        API["HTTP API<br/>net/http"] --> SVC["booking.Service"]
        API --> CACHE["availability cache<br/>TTL + singleflight"]
        SVC --> PAY["payment.Client<br/>timeout · retry · breaker"]
        REAP["hold reaper"] --> SVC
        RELAY["outbox relay"]
    end
    SVC --> PG[("PostgreSQL")]
    CACHE --> PG
    RELAY --> PG
    PAY --> PSP["payment provider"]
    RELAY --> PAY
    RELAY --> NOTIFY["notification service"]
```

Instances are interchangeable. The only things they keep in memory are
rate-limit buckets and the availability cache, and both are safe to lose.
Everything that has to agree across instances goes through PostgreSQL, using
row locks, `SKIP LOCKED` work queues, and an advisory lock for migrations.

## API

| Method | Path | |
|--------|------|-|
| `GET` | `/v1/events/{id}/availability` | Seats left per section, cached for about a second |
| `GET` | `/v1/events/{id}/seats?section=A` | Seat map |
| `POST` | `/v1/holds` | Reserve seats. Needs `Idempotency-Key`; rate limited |
| `POST` | `/v1/holds/{id}/checkout` | Pay and get a booking. Needs `Idempotency-Key`; rate limited |
| `DELETE` | `/v1/holds/{id}` | Release a hold. Safe to repeat |
| `GET` | `/v1/bookings/{id}` | One of the customer's bookings |
| `GET` | `/healthz`, `/readyz` | Liveness, readiness |

The API gateway in front of the service authenticates customers and passes
their ID in the `X-Customer-ID` header. Errors from these endpoints share
one JSON shape, with a stable `code` for programs and a `message` for people.

## Configuration

All settings come from environment variables.

| Variable | Default | |
|----------|---------|-|
| `DATABASE_URL` | required | PostgreSQL connection string |
| `HTTP_ADDR` | `:8080` | Listen address |
| `PSP_BASE_URL` | `http://localhost:8081` | Payment provider |
| `HOLD_TTL` | `10m` | How long seats stay reserved while the customer pays |
| `MAX_SEATS_PER_HOLD` | `6` | Seats per order |
| `RATE_LIMIT_PER_SECOND`, `RATE_LIMIT_BURST` | `2`, `5` | Per-customer limit on holds and checkouts |
| `REAPER_INTERVAL` | `5s` | How often expired holds are released |
| `OUTBOX_INTERVAL` | `1s` | How often the outbox relay looks for messages |
| `AVAILABILITY_CACHE_TTL` | `1s` | Freshness of the seat counts on the event page |
| `SHUTDOWN_DRAIN_DELAY` | `0s` | How long to keep serving after readiness turns red |
| `SHUTDOWN_TIMEOUT` | `15s` | How long in-flight requests get to finish |
| `LOG_LEVEL` | `info` | `debug`, `info`, `warn` or `error` |

The service reports every invalid variable at startup in one error, so a bad
deploy is fixed in one round.

## Tests

```sh
go test ./...
```

The tests need no Docker. They run against real PostgreSQL: an embedded server
downloaded on the first run, or the server in `TEST_DATABASE_URL`. CI uses the
latter and runs all 59 tests with the race detector. Each test gets its own
database, cloned from a migrated template, so tests never share state.

The database is real because that is where this service's guarantees live. A
mocked repository would pass the overselling test with or without the row lock.
Against PostgreSQL, deleting `FOR UPDATE` makes it fail:

```text
--- FAIL: TestHoldSeats_RushNeverOversells
    booking_test.go:228: seat 9 sold twice: holds bf5d19c5-… and e744c9eb-…
```

The concurrency tests use real goroutines. The tests that depend on time
(expiry, breaker cooldown, rate limits, outbox backoff) use an injected clock,
so they run fast and give the same result every time.

## Development tools

The dev tools are pinned in `tools/go.mod`, separate from the service's own
dependencies, and run with `go tool`. There is nothing to install: each tool
is built on first use.

| Command | What it does |
| --- | --- |
| `make check` | Everything CI runs except the race detector: lint, vulnerabilities, tests |
| `make lint` | gofmt, goimports, `go vet` and the linters in `.golangci.yml` |
| `make fmt` | Formats the code and groups imports |
| `make vuln` | `govulncheck`: known vulnerabilities in code the service actually calls |
| `make test` | The tests, with a readable summary from `gotestsum` |
| `make test-watch` | Reruns a package's tests each time one of its files is saved |

Without `make`, run the tool directly, for example
`go tool -modfile=tools/go.mod golangci-lint run`.

In VS Code, `.vscode/settings.json` runs the same linters on each save. Run
`make editor-lint` once, and again whenever `tools/go.mod` changes, so the
editor uses the version CI uses.

## Project layout

```text
cmd/
  boxoffice/      the service: wiring, background workers, graceful shutdown
  mockpsp/        a fake payment provider that can be told to be slow or flaky
  rush/           the on-sale load test
internal/
  booking/        holds, checkout, expiry. The core rules and their SQL
  catalog/        event pages, the seat map, the availability cache
  payment/        the payment provider client
  resilience/     retry with backoff, circuit breaker
  outbox/         transactional outbox and relay
  notify/         customer notifications (outbox consumer)
  httpapi/        routes, handlers, idempotency, rate limiting, error mapping
  postgres/       connection pool, migrations
  requestid/      request IDs in responses and logs
  pgtest/         a fresh PostgreSQL database per test
migrations/       SQL schema, embedded in the binary
docs/case-studies/
```

## Design choices

PostgreSQL does all the coordinating: seat locks, work queues and the
migration lock. It already holds the truth about seats, so nothing has to be
kept in sync with it, and there is one less system to run. Redis would come in
only for limits that must hold across instances ([case study 07](docs/case-studies/07-bot-traffic-rate-limiting.md)).

The SQL is plain and written with `pgx`, with no ORM, because the locking
clauses are the interesting part of this code and should be easy to find.

Routing and logging use the standard library (`net/http`, `log/slog`). There
are five direct dependencies, and one of them is only used by tests.

Business rules live in one place. `booking.Service` makes the decisions, its
store only runs SQL, and `httpapi` turns errors into status codes in a single
function.

## What I would add next

- Authorise-then-capture payments and a daily reconciliation job, which close
  the one known gap described in [case study 06](docs/case-studies/06-hold-expires-during-payment.md).
- Metrics and tracing with Prometheus and OpenTelemetry: checkout latency,
  breaker state, outbox lag, expired holds.
- A seat limit per customer across orders, serialised with an advisory lock
  per customer and event.
- A virtual waiting room for stadium-sized on-sales, so the API sees a steady
  flow instead of a spike.
