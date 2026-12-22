# legion-gaia

Cognitive coordination layer for LegionIO — a continuously ticking agent runtime. Drains channel
input into a sensory buffer, runs it through a weighted pipeline of agentic cognitive phases via
`lex-tick`, and routes responses back out through schedule/presence/behavioral notification gates.
Provides channel abstraction for multi-interface communication (CLI, Microsoft Teams, Slack).

## Where Things Live (most-touched)

| Path | Purpose |
|------|---------|
| `lib/legion/gaia.rb` | Facade: `boot`, `ingest`, `heartbeat`, `respond`, `status`, `shutdown`; heartbeat quiescence, partner-absence and proactive logic |
| `lib/legion/gaia/phase_wiring.rb` | Phase mappings, argument preparation, runner resolution and phase results |
| `lib/legion/gaia/registry.rb` | Extension discovery, runner wiring, phase-handler management (singleton via `Registry.instance`) |
| `lib/legion/gaia/runner_host.rb` | Extends a runner module onto an instance so modules get persistent `@ivar` state |
| `lib/legion/gaia/sensory_buffer.rb` | Thread-safe bounded signal queue (`MAX_BUFFER_SIZE`) |
| `lib/legion/gaia/actors/heartbeat.rb` | Diagnostics only. The Tick extension owns the heartbeat timer. |
| `lib/legion/gaia/mind/observations.rb` | Private observation and idle timing checkpoints for each owner |
| `lib/legion/gaia/input_frame.rb` / `output_frame.rb` | `Data.define` immutable channel frames |
| `lib/legion/gaia/channel_adapter.rb` | Base class: `translate_inbound` / `translate_outbound` / `deliver`; `adapter_classes` registry |
| `lib/legion/gaia/channel_registry.rb` | Active adapters; thread-safe register/unregister/deliver |
| `lib/legion/gaia/channel_aware_renderer.rb` | Adapts content complexity to channel limits + transition suggestions |
| `lib/legion/gaia/output_router.rb` | Chains renderer → notification gate → registry → adapter |
| `lib/legion/gaia/notification_gate.rb` + `notification_gate/` | Schedule / presence / behavioral evaluators + bounded `DelayQueue` |
| `lib/legion/gaia/session_store.rb` | Session continuity keyed by human identity, TTL-based |
| `lib/legion/gaia/router/` | Hub-and-spoke for multi-worker deployments: `WorkerRouting`, `RouterBridge`, `AgentBridge` |
| `lib/legion/gaia/channels/` | `CliAdapter`, `TeamsAdapter` (+ `teams/` auth/webhook), `SlackAdapter` (+ `slack/` signing) |
| `lib/legion/gaia/routes.rb` | Self-registering Sinatra routes under `/api/gaia/*` and `/api/channels/teams/webhook` |
| `lib/legion/gaia/settings.rb` | `Settings.default` — the config schema |

## Data Flow

```
Channel input -> ChannelAdapter#translate_inbound -> InputFrame -> Gaia.ingest -> SensoryBuffer
                                                                                       |
                                                                              Heartbeat tick (lex-tick)
                                                                                       |
Cognitive output <- OutputFrame <- OutputRouter <- NotificationGate <- ChannelAdapter#deliver
```

## HTTP Routes (`routes.rb`)

`GET /api/gaia/status`, `GET /api/gaia/ticks`, `GET /api/gaia/channels`, `GET /api/gaia/buffer`,
`GET /api/gaia/sessions`, `POST /api/gaia/ingest`, `POST /api/channels/teams/webhook`. Registered via
`Legion::API.register_library_routes('gaia', Legion::Gaia::Routes)` at boot.

## Gotchas / Invariants (these prevent real bugs)

- **`lex-tick` is mandatory** — GAIA is inoperable without the tick orchestrator. The heartbeat
  degrades gracefully if the tick runner is unresolvable (warns once, retries next tick).
- **Default schedules** use 16 full-active phases and 10 dream phases. Identity entropy belongs to both.
  Tick owns scheduling and backoff. GAIA restores the verified owner's saved project and clock.
- **Every phase result is annotated** with `status` (`completed`/`skipped`/`failed`) and `elapsed_ms`
  (monotonic). The `/api/gaia/ticks` stream depends on these always being present.
- **Frames are immutable** — `InputFrame`/`OutputFrame` are `Data.define`, frozen, pattern-matchable.
- **Channel adapters are thin and stateless** — translate format only, no business logic, no state;
  they must be recreatable without loss. Authentication is non-negotiable: every channel validates
  identity before input reaches GAIA (Teams JWT/Bot Framework, Slack HMAC-SHA256).
- **Critical/urgent priority bypasses all notification-gate layers.** Gate order is schedule →
  presence → behavioral.
- **Router mode** (`boot(mode: :router)`) boots channels only — no SensoryBuffer or cognitive
  extensions. Worker allowlists are enforced for live registrations *and* DB-backed resolution.
- **Quiescing shutdown** — once `shutdown` starts, phase handlers return
  `{ status: :skipped, reason: :gaia_shutting_down }`; new heartbeats are blocked and in-flight work
  drains (bounded by `shutdown.heartbeat_wait_timeout`). This prevents late writes to closed services.
- **Transport classes load conditionally** — only required when `legion-transport` is available.
- **Settings** are registered with `Legion::Settings`. Read `Legion::Settings[:gaia]` for GAIA policy
  and `Legion::Settings[:extensions][:tick]` for heartbeat timing.

## Legion-Wide Rules

- Use `Legion::Logging::Helper` for logging and exception reporting.
- **No personal or company identifiers in VCS.**
