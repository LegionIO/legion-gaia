<h1 align="center">Legion::Gaia</h1>

GAIA coordinates the agentic extensions in LegionIO. She can learn from a conversation,
choose a goal for a particular partnership and work on it between turns. The person can
inspect the goal, correct the evidence, ask her to stop, or tell her whether the work helped.

Start with the [offline restart example](examples/earned_individuality.rb) in this gem.

## Watch a goal emerge from a conversation

From `legion-gaia`, change to the sibling `LegionIO` checkout to run these
optional host checks. They use disposable storage, signed synthetic users
and recorded or scripted model responses.

```sh
cd ../LegionIO
bundle exec ruby scripts/gaia_conversation_smoke.rb --rehearsal
bundle exec ruby scripts/gaia_initiative_smoke.rb
```

In the first replay a musician describes three separate rehearsal delays. No one asks for
a checklist. GAIA chooses to prepare one, checks it, restarts, then hears
“Salgo en cinco minutos para el ensayo de la orquesta. ¿Me dejo algo?” The replay shows
how the earlier observations help answer that question. A separate request for
the list tests delivery of the full work product. The replay also checks a dinner
question and withdrawal. The [synthetic recording](examples/conversations/rehearsal.json)
marks the additional request separately.

In the second replay two agents and two people start with the same method. After opposite
human ratings and a restart, a new workshop problem produces different choices. Swapping
the histories reverses the choices.

See [Conversation and initiative](examples/earned_individuality/README.md) for the extension map,
inference settings, what a review proves and how to inspect or withdraw a memory.

## Try earned individuality locally

Use the sibling development checkouts and run these commands from `legion-gaia`. Both use
temporary SQLite storage and need no credentials, model or running daemon.

```sh
bundle exec ruby examples/earned_individuality.rb
bundle exec ruby examples/earned_individuality.rb --interactive
```

The [restart proof](examples/earned_individuality.rb) starts agents in parallel on a new database,
trains them, then restarts them in fresh Ruby processes. Each agent prepares one check
per person and verifies that another idle heartbeat adds nothing. Both people ask
“The queue field changed. Can we ship this release?” GAIA chooses both the risk
and the method. The example runs the selected check against a new, deliberately incompatible
record. Use `--json` to inspect the goal IDs and measurements.

| Agent | Person | First check | Method | Missing field |
|---|---|---|---|---|
| one | reader-a | Rollback | Replay a fixture | `queue` |
| one | reader-b | Upgrade | Replay a fixture | `queue_name` |
| two | reader-a | Rollback | Compare contracts | `queue` |
| two | reader-b | Upgrade | Compare contracts | `queue_name` |

The controls swap the human histories, repeat the same evidence under a third agent ID,
retry previous events, and introduce a fresh person and a fresh agent. The proof fails if
a new ID changes the decision by itself, or a stranger inherits a learned choice.

In the interactive explorer, try “Can we ship?” followed by “What about the sources?”.
Enter `/new` and repeat that pair in two more conversations. Then enter `/new`, `/idle` and
“Can we ship?” again. Inspect what GAIA anticipated before being asked. Follow with “What
about the risks?” to see the forecast pause. Try `/person reader-b`, `/agent two` and
`/mind` to check isolation. `/resolve` closes the selected goal, `/dismiss` abandons it
and `/quit` discards the entire demo. The explorer shows actual decisions and proposed
guidance. It does not generate chat replies. Each input runs in a fresh Ruby process.

To verify scheduled execution in a running host, inspect the Executive task for
`Legion::Extensions::Agentic::Executive::Runners::Goals` and function `advance`.
The timer reports submission. The Executive task records the outcome when Data is
connected and the runner and function are registered.

When the host enforces RBAC, private jobs run as a worker with the active
GAIA agent ID. GAIA assigns itself no roles. Grant that worker execute
permission for the jobs the deployment allows. If the host has no RBAC
worker principal, GAIA interprets eligible API turns inline instead of
submitting them to a queue that cannot admit them.

| Job | Resource |
| --- | --- |
| Interpret an accepted turn or apply recorded feedback | `runners/agentic/learning/runners/turns/interpret` |
| Advance an approved goal | `runners/agentic/executive/runners/goals/advance` |
| Review an idle period | `runners/agentic/language/runners/dream/review` |

Verify the effective worker assignments. A missing grant leaves work
uncredited. The host does not substitute the human's permissions.

See [How learning works](examples/earned_individuality/README.md) for decision rules, direct Ruby
integration, scope, storage and failure behavior.

<p align="center">
  A <b>cognitive coordination layer</b> for the LegionIO framework — a continuously ticking agent
  runtime that drains channel input into a sensory buffer, runs it through a weighted pipeline of
  agentic cognitive phases, and routes responses back out through schedule, presence, and behavioral
  notification gates. One mind, many interfaces (CLI, Microsoft Teams, Slack), one heartbeat.
</p>

<p align="center">
  <img alt="Gem Version" src="https://img.shields.io/gem/v/legion-gaia.svg?color=CC342D">
  <img alt="Ruby" src="https://img.shields.io/badge/ruby-3.4%2B-CC342D.svg">
  <img alt="License" src="https://img.shields.io/badge/license-Apache--2.0-blue.svg">
</p>

```text
┌──────────────────────┐     ┌────────────────────────────┐     ┌──────────────────────┐
│ CHANNELS · any client│     │ COGNITIVE CORE             │     │ DELIVERY · any client│
├──────────────────────┤     ├────────────────────────────┤     ├──────────────────────┤
│ CLI                  │     │ SensoryBuffer              │     │ ChannelAwareRenderer │
│ Microsoft Teams      │ ──▶ │ Heartbeat → lex-tick       │ ──▶ │ NotificationGate     │
│ Slack                │     │ Scoped phase handlers      │     │ OutputRouter         │
│ HTTP /api/gaia/ingest│     │ Explicit optional groups   │     │ ChannelAdapter#deliver│
└──────────────────────┘     └────────────────────────────┘     └──────────────────────┘
   translate inbound  ───▶   ingest · tick · think · decide   ───▶   gate · render · deliver
```

> Channel adapters translate format and delivery semantics. GAIA handles a verified turn
> before proposing the current answer so corrections or withdrawals can take effect immediately.
> Tick schedules independent work when the input buffer is quiet.

### Highlights

- **Bounded cognition.** A heartbeat drains one exchange at a time under the existing tick budget.
- **Private goals.** Self chooses an approach to a supported need. Executive plans, drafts,
  reviews and revises a private deliverable. A slow provider leaves the next scheduled heartbeat free.
- **Channel abstraction.** CLI, Microsoft Teams, and Slack share a channel contract while retaining exact authenticated owners and destinations.
- **Explicit activation.** Default active/dream schedules remain unchanged; workspace and metacognition require opt-in and supporting providers.
- **Notification gating.** Quiet hours, presence, and behavioral gates precede delivery. Priority never bypasses a consent or termination barrier.
- **Hub-and-spoke router mode.** Mesh owns the subscriptions and transport. GAIA checks the authorized worker, person and reply destination.
- **Graceful quiescence.** Shutdown closes admission and waits for running heartbeats and Executive jobs before releasing their resources.

## What GAIA Does

GAIA turns channel input, extension runners, memory, notification policy, and router transport into
one continuously ticking agent runtime:

- Boots the cognitive runtime, discovers available agentic extensions, and wires phase handlers.
- Accepts authenticated API turns, Teams activities and eligible Slack direct messages through registered adapters. The CLI adapter also accepts in-process input.
- Runs active-tick and dream-cycle phase pipelines through [`lex-tick`](https://github.com/LegionIO/lex-tick).
- Normalizes every phase result with stable `status` and `elapsed_ms` metadata for UI and logs.
- Routes responses locally or through a hub-and-spoke GAIA router.
- Applies schedule, presence, and behavioral notification gates before delivery.
- Tracks sessions, partner observations, tick history, and status for operator-facing tooling.
- Quiesces cleanly during shutdown so late heartbeat work does not write into closed services.

## How It Works

```text
Channel input
  -> ChannelAdapter#translate_inbound
  -> InputFrame
  -> Legion::Gaia.ingest
  -> SensoryBuffer
  -> lex-tick heartbeat (default 1s)
  -> lex-tick orchestrator
  -> PhaseWiring handlers
  -> agentic extension runners
  -> OutputRouter
  -> NotificationGate
  -> ChannelAdapter#deliver
```

The host manages one Tick timer. An idle heartbeat checks the indexed preparation
and goal due times. When something is due, GAIA yields the tick number, agent start
time, a preparation-only flag and an opaque operation ID. Tick submits the job through the host dispatcher
and Ingress. Executive runs `Goals.advance` through LegionIO Runner. Only Executive
selects, reserves and completes a step. The heartbeat can continue during model I/O.

A bare `Legion::Gaia.heartbeat` only runs the tick. The offline example invokes
the same Executive runner synchronously through `Legion::Gaia::RunnerHost` without
starting a service or dispatching a task. Set `extensions.tick.heartbeat_interval`
to a positive, finite number of seconds. Tick owns the timer and rejects invalid
periods before scheduling. Read completion from the Executive task or the owner's
report. The job does not put partner data, prompts or model responses in its arguments.

Integrations can call `Legion::Gaia::PhaseWiring.build_phase_handlers(runner_instances: runners)`
and `build_cognitive_state(prior_results: results)`. Use named inputs for
runner lookup, associations and phase results. Each registry keeps its own
reflection history and checks ownership before using it.

### First contact and startup

`Legion::Gaia.status[:coldstart]` describes the **installation**. On boot
and after extension discovery GAIA rechecks live containment, principal
resolution and private-input filtering, then calls Coldstart's idempotent
`begin_imprint`. Opening another database requires a fresh binding.

The personal host can call `Legion::Gaia.bootstrap_owner(identity: principal_id)`
once it knows the current human. Other relationships start on their first
authenticated human turn. An empty profile has zero observations, no inferred
preferences and no automatic delivery destination. A node with 21,375
observations still starts a new person at zero. Accepted contacts update the
installation receipt and private relationship in one local transaction.
A repeated exchange, a generated reply or an idle heartbeat adds nothing.

### Conversation learning and latency

The host records the authenticated turn, literal choices, replay marker and
contact once. On an ordinary API turn with an event key, the registered
Learning extension submits interpretation and any independent review to
the LegionIO job engine. This includes ordinary follow-ups with a known
prior or a matched dialogue window. The client can receive its answer or
tool call while the Learning worker is still running.

Set `gaia.learning.wait_for_interpretation` to `true` to interpret eligible
API turns and complete any review before the answer is prepared. It defaults
to `false`. Disabling `gaia.learning.understand_conversations` takes precedence
over this setting. Neither option disables recording an accepted contact.

Clarifications, changes to remembered information, withdrawals and feedback
on a delivered work product can affect what belongs in this answer. GAIA
checks those before replying. A reply link without matching dialogue or an
available earlier answer also keeps the synchronous path.
Standalone clients and direct ingestion keep their synchronous contract.
GAIA uses public `Legion::LLM.chat` for human interpretation and independent
review, with normal eligible tools and debate disabled. GAIA locally parses and
validates the compact JSON reply against the existing typed contract before it can
be learned. The provider handles the current answer using its own request settings.
`gaia.learning.conversation_thinking` controls optional
thinking for interpretation and review only and defaults to `false`.

With thinking enabled, `gaia.learning.conversation_thinking_budget` can
request a positive integer number of thinking tokens per interpretation
and review. For example, `1024` requests that budget for each call.
Leave it unset to keep the provider default. The setting does not change
the answer, goal research or context limits. Provider support determines
whether the requested budget is enforced. Compare `requested_thinking_budget`
on the call with `thinking_tokens` and `stop_reason` on its result. An
incomplete reply cannot authorize a change.

### How a follow-up changes the next answer

Suppose the person asks which release check to run first. GAIA can now
interpret “Make the other one my default for future release reviews” using
the alternatives in the answer that was actually delivered. If the answer
recommended rollback over upgrade, the other option is upgrade. Reversing
the earlier recommendation reverses the choice. The current instruction
must supply its own evidence and pass review. A reference without a clear
lasting instruction cannot establish a standing preference by itself.

Legion LLM pairs an accepted human question with the answer it finished
sending. GAIA matches the question to the same agent, relationship,
project and conversation. A client can refer to an ordinary delivered
answer even when GAIA had no advice to apply. After a client tool round,
the prompt, calls and results must match the recorded exchange. Only the
question and final visible answer are eligible for the dialogue window.
The same rule applies when LegionIO runs a tool on the server. Tool
output, system instructions and model reasoning are excluded.

Keep the same `X-Legion-Conversation-Id` across Messages or Responses
requests. Use a fresh `Idempotency-Key` for a new submission and reuse
it on a retry. For a Responses continuation, send just the new input
with `previous_response_id`. For a full replay, send the transcript with
the conversation header and omit the continuation fields. Native chat
uses `conversation_id` and can refer to the last answer by `in_reply_to`.

Language uses the dialogue in both interpretation and review. Replaying
history cannot add another observation. Restart clears the live dialogue
window. Committed preferences, goals and evidence remain in the local Mind.

An opted-in host can resume with one earlier human message after restart.
GAIA keeps a digest on the latest accepted API event for each of up to 32
conversations per scope. It stores no transcript for this check. The caller
must supply the exact original text, with the same owner, instance, project,
conversation and active history. A mismatched or superseded message,
assistant reply or tool result cannot pass that check. A correction or
withdrawal invalidates prior proofs. New exchanges use the ordinary
verified dialogue window again.

Existing callbacks keep their two keywords, `max_messages:` and `max_bytes:`.
Only a host that supplies `cold_human: true` on an eligible API turn may
receive that third keyword when GAIA is checking the previous human input.

The settings under `extensions.agentic.language.partner` default to eight
earlier messages and 16,384 encoded bytes across those messages. Set either
`max_recent_messages` or `max_recent_bytes` to zero to disable the window.
The total request budget still applies. The current message takes priority.
For example, a two-message window can lose the earlier options after a
detour about timing. A four-message window can retain both exchanges.
At DEBUG, `action=dialogue_context` shows whether GAIA requested history
and how many messages the host offered and GAIA matched. `action=recent_turns`
reports trimming by Language. The purple `action=gaia_llm_call` line gives
the actual `recent_messages` count for each model stage. Debug logging
can include the supplied dialogue.

### Standing profile and current guidance

GAIA labels selected adjustments with `lifetime: :profile` or
`lifetime: :turn`. The system profile describes GAIA’s role in LegionIO and
the established habits, standing interests and preferences of this person
with this agent. GAIA starts with the bond as it stood before the new
contact, then rechecks each item against live evidence. The profile uses
`gaia.partner_model.max_slots` and `max_candidates`. New conversations and
project changes use the same bond. Restart rebuilds it from committed
evidence. A correction, hold or withdrawal can immediately remove an item.
Tentative claims, project instructions, needs and opportunities stay out of
the profile.

For example, a person who usually wants detailed answers can ask for a
brief reply this time. The temporary instruction belongs to that turn.
The next request keeps the original preference. Current guidance can also
include a relevant verified result or one open clarification. GAIA excludes
current claims from prior context and omits facts already in the profile.

Repeating an established preference keeps earlier guidance on its original
turn while the supporting conversation remains available. After restart,
an exact retry can reuse a preference that the original delivery receipt
identifies in the system profile. GAIA rechecks the current preference
and grants no additional delivery credit.

An ordinary follow-up can bring back the original concern. A model-proposed
draft has a separate role. Language must identify a request for that
specific work in the current human message. Only then can GAIA select
the matching verified artifact. It belongs to this answer alone. Reading a
draft, requesting it and judging it helpful are separate events.

Someone who knows a draft's title can ask for it directly, for example
“Show me the saved Hall opening card.” GAIA checks all ready titles in
that person's current project before applying the prior limits. A unique
match must fit alongside its supporting need. The interpreter sees the
requested title only for this turn. GAIA checks any required citations
before offering the title and again before supplying the verified work.
The usual description from the plan remains available for other requests.

Language may suggest a concrete check for this answer, with a countercheck
where useful. It must ground the suggestion in the current human request.
A named earlier source must still be eligible. Language can submit the
check for independent review alongside other proposals. Approving a check
cannot create a fact, authorize work or count as feedback. A late result
cannot revise an already delivered answer or move the check to another turn.

When a reviewed check or a recalled explicit need already covers the
question, GAIA omits the extra procedure suggested by the question alone.
A standing priority, a direct instruction or a method supported by earlier
results still applies. An inferred interest alone cannot suppress guidance.

If the person gives a complete task heading followed by the exact
suggested check, GAIA omits the duplicate priority from the turn and
its delivery record. The saved choice stays available. A different check,
a prepared question, a method supported by outcomes or a learned priority
eligible for feedback can still guide the reply.

The schema's `maxLength` counts Unicode code points. It takes the smaller
of `max_clause_bytes` and `max_evidence_bytes` as a character limit for
each proposed check (384 by default). GAIA rechecks the complete
suggestion in UTF-8 bytes against the current
`extensions.agentic.language.partner.max_evidence_bytes` budget (768 by
default), counting the newline between two checks. If the pair no longer
fits, GAIA withholds it intact. The separate `max_value_bytes` setting
controls concept labels stored in memory.

When an interpretation finishes while the answer is in flight, GAIA checks
the original standing profile again. A new check or fact can arrive without
dropping that unchanged profile or adding the late check on a retry.
Corrections, a changed bond, revoked evidence and superseded requests
still invalidate the offer. The Learning worker rechecks its original
registration before inference and at commit. A cancelled job cannot use
a replacement registration.

For history, the host calls `Legion::Gaia::Advisory.turn_contexts` once
per projection. It receives only eligible advisory, exchange and adjustment
IDs for the current person, conversation and scope. The single-turn
`turn_context_current?` check uses the same decision. An earlier turn
needs a matching delivery receipt and still-authorized evidence.
An expired offer, a superseded request or an unrelated owner cannot authorize
it. A visible question or notice stays on the turn where it was offered.
Checking history records no new human observation or positive feedback.

### Reading learning receipts

On the hosted path, `observed: true` acknowledges a committed human contact.
`learned: true` means that commit changed partner evidence. For example,
a greeting can add an observation without changing a preference.
`interpretation_status: queued` means the model work was submitted.
`ineligible` means the contact did not qualify for that step. Both can leave
`learned: false` on the original receipt. A literal choice can take effect
before queued work runs.

A fresh conversation can reuse one previously selected need while the
ordinary interpretation waits in the queue. The exact question must match
a recent authenticated input from this person and project. That earlier
input must have selected the explicit need independently of its source.
GAIA checks current access, the history limits and the active evidence
again before offering it. A changed question, an ambiguous reference or
a held need gets no such shortcut. The worker still runs. No second copy
of the question or answer is stored for this lookup.

Inline interpretation reports `interpreted`, `partial` or `offline` on the
same receipt. A disabled interpreter reports `disabled`. A contact that
needed no interpretation can report `skipped`.

When a reply closes an earlier feedback receipt, only a new durable change
counts toward `learned`. A replay or an adjustment to an already superseded
priority can finish without changing the person's evidence.

The Learning runner reports `interpreted` for a completed interpretation
that changed no partner evidence. A later `learned` result means that
worker committed a change to preferences, choices, priorities, vetoes,
concepts or anticipations. See `evidence_changes` on the contact and
worker logs. A hypothesis can still need independent confirmation.
An explicit helpful or unhelpful judgment on delivered work adds
`feedback` to the contact's `evidence_changes` only after Executive
records it. A generic thank-you leaves that rating open.

A linked reply can rate a single delivered habit when Social confirms
that the person judged its usefulness. A correction or stated preference
must identify the affected domain to change a preference weight. Thanks,
general praise and successful tool output cannot rate the length of an
answer. A verified copy of a linked assistant sentence supplies no vote.
When an answer includes both a draft and a personal habit, a general
objection cannot identify which one to change. A correction naming the
affected domain can still change that habit. The owner can rate the draft
separately.

An explicit task takes priority over incidental subject words. A request to
review a patch that fixes a bug can use a learned review preference. A
status update alone does not warrant that advice. A confirmed question can
clarify which task applies without changing the standing preference.

Ordinary prose can span lines or contain a colon. GAIA counts it toward
follow-up learning only when review establishes a signal, preference or
accepted fact on that same contact. A predicted topic alone is insufficient.

GAIA rechecks boot, owner, policy, project, conversation and evidence before
applying a result. A conflicting result is stale. Independent evidence in
other conversations can still commit. A queue refusal, expired job or restart
can leave the base contact without an interpretation. The queued reader lives
only in memory. Unfinished, journaled feedback can be recovered after restart.

An explicit change to a numeric limit can replace the earlier amount after
a successful review. The worker rechecks the owner, scope, current need
and revision. A late result cannot overwrite a correction. Advice based on
the old limit expires when the correction commits. The first question after a
correction may receive no advice until GAIA selects the updated evidence.

A saved title can include words absent from the original statement.
To match that shorter wording, GAIA checks the earlier signed input for
the same active need within the configured history window. Only the
amount may differ. Missing proof or another change leaves a short
reference unresolved. The comparison stores no new transcript. A later
correction can use the current signed amendment within the same history
limits. The comparison cannot reopen retired dialogue or grant credit
for an earlier answer.

A direct correction of a style or priority can affect the current reply
when the reviewer confirms the new choice for the same task and scope.
When review declines a complete replacement of a task priority, GAIA
holds back the conflicting earlier choice for that turn. Neither choice
earns evidence from the disputed statement. An existing priority remains
available on later requests. Independent preferences and direct refusals
still count in their own scope.

If an interpretation is already running, a neutral follow-up can finish
first. GAIA can still record the original explicit need when it can verify
every intervening contact for that person and project. Each must have
finished without changing evidence. Missing history, a pending interpretation,
a correction or lost authority keeps the older result from taking effect.
Any retained need belongs to the original contact. It cannot change the
later reply or add another observation.

For an explicit task priority, the delayed review must confirm a single
choice for the original task and scope. Each later reading must also be
empty and unambiguous. A quick acknowledgment can then leave the earlier
priority intact. Only the priority changes. GAIA does not replay the
conversation, issue another forecast or rewrite the later answer.

If a provider fails before interpretation, the latest contact records
`offline` and the reported reason. A failed independent review records
`partial` and can retain a directly supported assertion. It cannot approve a
preference change, grant a permission or grade an answer. The job reports
failure in either case. A late result cannot overwrite a newer contact's status.

`extensions.agentic.learning.turn_jobs.max_pending` limits queued and running
work to 16 operations by default. `queue_timeout` defaults to 30 seconds.
A disabled or full hosted queue never falls back to calling the provider on
the request thread.

Use the original conversation ID to follow a request through the local log.
Look for `action=gaia_llm_call` immediately before each model call. The
framework writes these as `ANY` in text logs and colors them purple in a
color-enabled terminal. Each marker names the caller, operation, API and input
size. A second marker for review means Language requested an independent check.
The matching `action=gaia_llm_result` has the same `call_id`, elapsed time,
status and provider usage. `service_request_id` and `service_conversation_id`
identify the model call. The logger retains the originating request and
exchange IDs. Compare `requested_max_tokens` with `effective_max_tokens`
to check the actual output limit. `output_bytes` measures returned text.
`cache_read_tokens` and `cache_write_tokens` preserve provider-reported
zeros. Missing counts show as `unreported`.
`action=advise` records the profile size and which kinds of guidance were
selected. A selection alone cannot establish delivery.
At debug level, `action=interpret_turn` reports the execution path.
`action=typed_request` shows the API, stage, input and byte counts.
`action=typed_response` includes the API, elapsed time, model and output size.
Learning reports queue and execution time. Check `action=apply_interpretation`
for the commit outcome and `action=observe_turn` for the original contact.
The service calls retain their own request IDs and usage.

With the host running, use `legion gaia mind` to inspect preferences and
standing goals. Set `GOAL_ID` to an ID from that report and run
`legion gaia goal "$GOAL_ID"` to inspect its status and evidence. A pursuit
also has a stage, a rationale and any reviewed result. In
`legion gaia mind --json`, check `decision.reasons` for why a particular
check won. The equivalent command group under the service CLI is `legionio ai gaia`.

An authenticated owner can inspect `GET /api/gaia/mind`. The `imprint` field
shows that person's observation count, stage and multiplier. `bootstrap` reports
counts of authorized references and typed preferences. `activity.dream` and
`activity.work` show timing, status, waiting reasons and the last outcome.
Dream status also includes the review count.

The same owner report includes retained Curiosity `questions` when present. Each
question keeps its original source and current support status across a restart.
`considered` and `last_use` distinguish a completed local recall from an untouched
question; consequence remains unknown. Withdrawn or unavailable source material
is withheld. Reading the report starts no work.

The local completed-inquiry receiver preserves an exact participant question,
native run/turn/request references and the admitted seed's digest and origins.
Duplicate delivery keeps the original Curiosity source across restart. The
receiver starts no exchange and stores no transcript. A later active caller
must supply the actual completed result under the original owner and sources.

Optional request, offer and composition references and version 2 release
records are preserving readers only. They authorize no work or competence
credit. Once a later writer stores them, keep a compatible preserving reader
on reversal; ordinary reads and source-use updates retain their exact fields.

`gaia.learning.pursue_goals` defaults to `true`. Explicit `false`, disabled
learning, owner restrictions and native containment remain effective. Local
question recall needs existing read and learn authority; creating or advancing
a goal still uses the native pursue checks.

Accepted input now carries its original event reference into Memory schema2.
Multiple claims or interpretations from that event share one origin. Replays
and generated wording add no independent witness. The original occurrence is
retained when the admitted metadata supplies a Time; otherwise it stays unknown.
The ordinary JSON report exposes Memory's source references and revisions.

Memory 0.2.27 or a compatible preserving reader must remain installed once this
writer has persisted schema2 evidence. The original receipt remains independent
of the recent conversation window. A delayed result with a removed original
marker or altered occurrence/speaker commits no learned state or new marker.
Verify retained references and schema2 behavior before downgrading the GAIA consumer.

When work has no due time, the owner can distinguish two reasons for
waiting in `activity.work`.

| Reason | What the owner can do |
| --- | --- |
| `ready_queue_full` | Another supported request is waiting because the number of drafts awaiting feedback has reached `extensions.agentic.executive.goal_management.max_waiting`. Review an existing draft and record an outcome to free a slot. |
| `conflicting_needs` | Two descriptions of the same subject conflict in the current scope. Inspect the concepts and confirm the one that represents the intended work. |

The status read leaves the work queue and evidence unchanged. A ready
draft alone does not imply another request is waiting. If nothing else
is pending, the reason remains `no_work`.

If Dispatch queues a goal but the worker rejects it before the runner starts,
`activity.work` reports `waiting`, the reason `backoff`, the last outcome
`rejected` and a UTC `next_due_at`. The same work waits 60 seconds by default.
Set `extensions.agentic.executive.goal_management.retry_seconds` to change
the interval. If Dispatch declines to queue the job, the next heartbeat
can try again immediately.

Use `GET /api/gaia/goals` to find the ID of an ongoing pursuit. This returns the current `scope`, `count` and `goals` with IDs and status. The list accepts no body or query parameters. Open `GET /api/gaia/goals/:goal_id/review` for the corresponding research. Selecting a project leaves the standing summary unchanged.

The host binds the project independently of text in a request. With a trusted
project, `scopes` identifies the standing `goals` and `decision` alongside
project-specific `activity`, `bootstrap` and optional `pending_actions`. Look at
`activity.work.focus` and `activity.work.method` for the project's selected check
and verified method, when available. A paused or withdrawn goal supplies
neither. These labels expose no project name, goal ID or draft text.

For project controls, the same authenticated context selects the records in
`GET /api/gaia/concepts`, the concept and goal detail routes and their
feedback routes. Project details contain the actionable ID, known labels,
state and evidence counts. Private topics, drafts, cues and source turns
remain in the local store. A project field in a query or body cannot select
another project's records.

By default GAIA may offer a brief introduction, an occasional clarification
or a graduation notice **in a reply**. Only a visible, delivered item can
count as shown. An ambiguous question is withheld. A generic yes can express
interest in a topic. It cannot confirm an unseen claim or authorize new work.
Set `gaia.learning.ask_for_confirmation` or `gaia.learning.show_milestones`
to `false` to suppress the respective items. Restart preserves that choice.

### Learning from uncertainty

When several observations need confirmation, GAIA considers the strongest
eligible one first. Ties favor the most recent observation. Unrelated or
conflicting material cannot supply the evidence for that question.
GAIA can use the same narration call to state what she needs to learn,
form an open question in the partner's language and name a result that
would change her mind. The owner sees this under `activity.learning_goal`
in `GET /api/gaia/mind` and in `legionio ai gaia mind`.

For example, a musician mentions that nobody checked for spare reeds
before rehearsal. GAIA may want to learn whether that check is useful
every time or only in some venues. She can ask how the musician prepares
for rehearsal when that subject next comes up. An answer about dinner
gets no such question.

Before saving or offering the question, GAIA checks it against the same
observation. The question must identify the topic. If it names only part of
the topic, it must also name a separate detail from that observation. This
keeps a question about garden reeds out of a conversation about oboe reeds.
A paraphrase that shares no identifying words can be withheld.

An explicit statement can leave its intended scope unclear. For example,
“Lists help when the orchestra is large” can warrant asking which rehearsals
benefit from a list. Memory decides whether a statement is already firm.
For a tentative statement GAIA checks Social's evidence and confidence
settings. For an inference GAIA checks Memory's support threshold. Neither
path lowers the threshold for accepting a preference.

| Status | What GAIA does next |
| --- | --- |
| `prepared` | Wait for a relevant human turn. Recheck the same evidence, project, social policy and current question limits. |
| `asked` | Wait for a reply to the exact delivered question. A skipped line or interrupted response gets no credit. |
| `awaiting_evidence` | Look for an independent observation or a correction before changing the partner model. |

The goal carries a `concept_id` and an evidence count. A dream or an
affirmative alone cannot establish a preference or start an Executive task.
The question survives restart with the review that earned it. When it has
actually been delivered, the one pending question can still receive a reply
after the original narration leaves the history window. If the delivery
receipt expires, the next accepted turn clears the pending question.
After a substantive answer, one matching question can remain
`awaiting_evidence` as later reviews rotate through the journal. Further
reviews cannot count the same answer again.
A correction, withdrawal or change of supporting evidence invalidates it. Set
`extensions.agentic.language.narrator.dream_inquiry_bytes` to limit each
field, or to zero to disable this part of a review.

### Choosing a goal and its next step

When two needs have equal priority, an approved local reference can break the tie.
GAIA uses only a current grant for the same agent, owner and project. Revocation
removes that support. The model receives neither the document
text nor the grant identifier from this check.

For example, a guide can put a return manifest ahead of a freight roster.
“Which items should I check on a return manifest?” can recall the need.
“Show me the prepared return manifest diagnostic questions.” can also
bring the matching verified draft into the reply. Revoking the guide
leaves the human need and any independently prepared questions in place.
Cancel the goal to withdraw that work.

For an untried method, `gaia.learning.ask_for_confirmation` can favor a question
while Coldstart is learning from the first observations. An explicitly allowed
live Mesh capability can favor another available method. Configure the requester,
remote node, remote agent and capability in `extensions.mesh.goal_providers`.
The list is empty by default. Checking it sends no work to a peer. A reviewed
preference still takes precedence.

On a personal host, a goal whose topic matches an installed integration
can suggest `verify_installation`. This requires the trusted boot owner,
a current local Memory binding, and an exact catalog match in the committed
Detect checkpoint. An approved reference or live Mesh provider still
takes precedence. An authorized research step can then check what would
establish readiness. A scan cannot create a goal, prove that the integration
works or authorize a call. GAIA discards an in-flight result if its supporting
checkpoint changes. A shared listener never supplies this personal hint.

The rollout requires `lex-detect 0.2.7` with `extensions.detect.enabled`
and `extensions.detect.memory_traces` enabled. Earlier versions and hosts
without an active binding keep the existing local plan. The consumer can
drop its rollout check when 0.2.7 becomes the minimum version.

If the only approved specialist for a chosen approach leaves, the scheduled
worker checks whether Apollo knows another expert on that exact topic.
For a confirmed loss, the draft must include an independent check and
say when to use it. A rehearsal checklist could say “If the usual review
is unavailable → compare the packed equipment with a second inventory.”
The reviewer must quote the entire conditional line separately. The
suggestion earns no credit for actually doing the check.

Only a recent Mesh departure and matching shared expertise qualify.
A missed heartbeat, unrelated topic or missing data connection leaves
the ordinary review in place. GAIA reads current source-backed expertise
through Apollo's ordinary bounded all-domain query. An incomplete
view cannot establish that no other normalized-equivalent domain has coverage.
`gaia.learning.context.departure_domain_limit` bounds that comparison (8192 by
default); exceeding it leaves coverage unknown and preserves ordinary review.
A rejoin or changed assessment before
commit invalidates the pending answer. These checks use the existing
draft and review calls and do not change the person's preferences.
Once a draft requires the separate citation, that requirement follows
the draft through retries and restarts even after the departure expires.
It does not carry over to another draft.

Technical checks and human ratings answer different questions. A checklist
can pass every check and still be unhelpful. When that keeps happening on
related topics, Mind Growth can recommend an untried alternative using
Synapse's benefit estimates. GAIA verifies the original attempt, check and
rating history before changing the approach. A missing grade, direct feedback
on this topic or an explicit preference prevents this revision. Look for
`action=revise_approach` and the goal's `revised_after_feedback` reason.

When completed work leaves the goal list, Executive can keep a compact history
of the attempts and their outcomes. Set
`extensions.agentic.executive.goal_management.max_prior_grades` to the number
of earlier goal histories to consider, from 0 to 16. The default is 16.
Lowering Self or Learning's history limit keeps whole attempts together
with their checks and ratings. If the newest attempt cannot fit, GAIA waits
instead of treating an already tried approach as new. Forgetting that
goal removes its history. A withdrawn need can no longer supply evidence.

Scoped partner reflection includes `partner_bond.approach_feedback` only
when the worker can link a human rating to a verified attempt. For each
approach it reports recent helpful and unhelpful counts and the latest
judgment. Self reports consistency only after enough ratings. Technical
success alone leaves this field absent. The counts change neither bond
health nor trust.

The next private dream can check whether a different method would better
fit the need. A new rating updates the evidence while keeping authorized
earlier narrations. An unchanged review can skip inference. A hold,
withdrawal or loss of access withholds affected history.

GAIA can reconsider an unresolved need when a relevant approval or policy
changes. It checks eligibility again at restoration and when that project is
due. It counts no additional human turn. Under load, Homeostasis can defer
optional preparation until a later heartbeat.

An initiative decision includes `next_action` with the value `review_reference`,
`check_capability`, `verify_installation` or `prepare_locally`. GAIA rechecks the context before accepting
the result of a reserved step. A changed grant or a lost capability can invalidate
an in-flight result.

### How GAIA asks LegionIO for evidence

Once a conversation supplies a supported need, Tick schedules the work.
Executive can ask a question, inspect a tool result and decide whether
another question would change the answer. Each stage gets a separate
conversation with a specific reason for consulting tools.

| Stage | When GAIA looks something up |
| --- | --- |
| Plan | A current approved reference matches the need. GAIA checks its revision again before accepting the plan. |
| Work | A tool can help prepare the draft. For example, Knowledge can find the musician’s packing list, Apollo can check an earlier observation and Plexus can challenge an assumption. |
| Verify | An independent check is required or Plexus disagreed or left a question open on the current draft. A fresh verifier can seek another source without inheriting earlier answers or asking Plexus to judge itself. |

The running LegionIO host supplies an owner-scoped MCP session through the
optional `research:` argument to `Legion::Gaia.boot`. The host resolves the
owner and worker, and rechecks access during tool use. The model can choose
an advertised operation and a question. Executive builds the arguments and
calls the SDK. GAIA sends structured decision turns to the normal Legion LLM
router with provider tools disabled. The operation ID ties those turns
together. Human interpretation and independent review have their own input.

Configure `extensions.agentic.executive.goal_management.research` to restrict
the available tools, stages, rounds, time and evidence volume. The defaults
allow up to three rounds in one stage and 36 turns across a goal’s attempts.
The selector requests thinking off and allows up to 4,096 output tokens
by default so providers that still reason have room to return the structured
selection. The lower of `research.max_output_tokens` and the host output
ceiling applies. Planning, drafting and verification retain their own settings.
Set `stages.plan`, `stages.work` or `stages.verify` to `false` to disable
research during that stage. Without a grant or with `research.enabled`
set to `false`, Executive can still work on goals that need no external
evidence. An offline worker need not load the host or the SDK.

### When a person asks for an independent challenge

A person can ask for a recurring rehearsal checklist and add “Have Plexus
independently challenge the claim that the checklist guarantees safe
audience arrival.” After Language confirms that request, the owner’s goal
shows `requires_review: true`. The requirement applies only to that need.
The host still controls access to the reviewer.

If the work also requires citations, Executive checks the requested sources
first. It then asks Plexus the approved question and verifies the completed
response against the current draft. Executive adds a final line such as
`[Plexus · disagreement · same model ID]` from the dispatch records. The
verifier must quote how the draft addresses the challenge. The final line
alone is insufficient. A disagreement can trigger a separate lookup.
Only the person’s own judgment counts as a human rating.

Use `legion gaia review GOAL_ID --stage work --json` to inspect the question,
assessment and receipt references. Where the dispatch records report model
IDs, `same_model` indicates whether those IDs match. Missing IDs leave the
field absent. Different IDs alone cannot establish independent reasoning.

If the required check is unavailable, the blocked goal reports
`missing_review`. A conflicting assessment in the draft results in
`invalid_review`. Once the issue is resolved, use `legion gaia feedback GOAL_ID retry`
to request another attempt. An older result with an invalid assessment
can be replaced while the reviewer and all required sources remain
available. Withdrawing access to the reviewer sets `review_status: "withheld"`
and hides the draft. Inspecting a goal never starts another challenge.

### When one task calls for a particular format

“Make this a checklist and say what would pass each check” can apply to
one existing need. Language resolves the request to that need and asks
for an independent vote. Memory keeps the accepted format and any stated
conditions with the need. A correction to the same work preserves its
existing citation and review requirements. Two different needs keep
their own requirements.

Executive offers only the requested format for that work. A checklist
pairs each proposed check with a pass condition and leaves the box empty.
A comparison pairs alternatives with differences. Diagnostic questions
include observations that would help answer them. A draft supplies the
text itself. Verification must identify a supporting excerpt for each
explicit condition. The owner sees the format in `deliverable`. These
task instructions do not change the person's general response style.

### When the person asks for citations

A musician might ask for a reusable rehearsal checklist and a passage
from the venue or safety manual supporting each item. Language links
that request to the need and Memory retains its scope and source labels.
Naming a file cannot authorize a read. GAIA narrows the search among the
current owner's approved references to those labels. If the person names
only a type of source, GAIA looks for the verified phrase.

For work marked `requires_evidence: true`, Executive checks citations
against retrieved passages. An item-level request needs support for each
nonblank line. For a requested checklist, the drafting model supplies
each check, its pass condition and its exact supporting quote together.
If current evidence is missing, the workflow cannot release a verified
draft. The owner can still inspect the failed attempt.

When a person asks for the exact passage beside each checklist item, both
interpretation and review must confirm the request. For example, “Every
Friday I need a rehearsal checklist. Quote the supporting passage from
venue.md or safety.md beside each check and use both manuals.” The
registered reader checks the current revision and the excerpt for every
item again when the person requests the finished work. The answer may show
the passages. The general activity feed, review pages and unrelated
turns retain the labels. An ordinary request for citations still uses labels.

Upgrade Language to 0.1.48, Memory to 0.2.18 and Executive to 0.2.21
before running GAIA 0.13.24. Keep the newer readers when rolling back
a writer. Memory 0.2.17 rejects a snapshot containing the new display
field. The newer reader preserves existing facts and their identifiers.

The optional `current_source:` argument to `Legion::Gaia.boot` lets the host
validate up to eight citation records at a time. It receives `worker_id:`,
`authorized_owner:` and `sources:`. Each record identifies the source,
label, document, revision and content digest. The host must confirm the
authenticated owner and return `true` only when all records remain current.
For independent verification, the host also receives `spans:` and a block.
Each span identifies an exact byte range and digest in a cited passage.
Knowledge must confirm every span before returning the ordered excerpts.
GAIA rechecks the owner and live operation before passing them to the
verifier. The Mind stores citation records and byte ranges without the
original passages. A requested checklist or a draft with a mathematical
limit also uses these ranges on a later owner read, when the person asks
for that draft, or before a rating. Other products retain the ordinary
citation check without reading excerpts.
LegionIO uses `lex-knowledge 0.6.29` or later for this check. Checks run
outside the Mind's write transaction. A missing verifier, lost access or
changed revision withholds previously checked work. The owner report
sets `source_status: "withheld"` and `verified: false` and omits the artifact.
The original human observation remains intact.

Executive 0.2.16 checks literal commands and identifiers in a requested
checklist. It also checks mathematical limits such as `≥ 95%` in a title
or draft, even when the owner requested no particular format. Support must
come from the reviewed need, its conditions or the confirmed passages.
For an item-level request, each line must use its own source. The reviewer
still judges meaning, including whether a limit in words is a minimum or
a maximum. If an older draft contains
an unsupported literal, GAIA omits the artifact and reports
`verified: false`, `review_status: "withheld"` and `reason: "unsupported_details"`.
The original request remains intact. An owner can retry when the report shows
`next_action: "retry"`.

During owner restoration, GAIA rechecks pending, ungraded products that
need their cited passages to verify a detail. If the current passages
disprove support, a digest ties that finding to the original scope,
attempt, sealed draft and exact citations. The next method choice leaves
out that attempt and its technical check. Its audit history stays intact.
Completed personal ratings keep their original evidence.

An unavailable source cannot create or clear this finding. A later
supported check can clear it, and a replacement draft has its own identity.
Inspecting a goal stays read-only. Selecting work on an unrelated turn
does not open the earlier documents.

Direct owner ratings of sourced work require current access to its cited
documents. The same check applies to a conversation reply rating a requested
checklist or a draft with a mathematical limit. For other products a reply
linked to a confirmed delivery can still rate the usefulness of that earlier
version after a document changes.
The rating cannot make an outdated result current again.

An owner read never starts a replacement. If the authenticated source
check rejects the citation on an otherwise ready draft, the report also
shows `next_action: "retry"`. Use `legion gaia feedback GOAL_ID retry`
to retire that version and plan again under the normal work limits.
GAIA rechecks the same citations before accepting the retry. An absent
verifier or a different principal cannot retire the work.

When a measured failure names an operation and a component that match the
goal, Mind Growth can suggest a specific recovery question. Synapse can
supply execution outcomes for that target. GAIA rechecks the supporting
receipts before committing the result. Earlier tool calls are cited on a
verified pursuit in `research`. Look for `action=goal_research`,
`action=tool_observation` and `action=gaia_llm_call` in the local logs. A
technical observation alone cannot create a preference or indicate that the
person found the work helpful.

### Inspecting a goal’s research

Use a pursuit ID from `legion gaia mind` to inspect all its attempts or one stage.

```sh
legion gaia review "$GOAL_ID"
legion gaia review "$GOAL_ID" --stage work --json
```

The equivalent owner reads are `GET /api/gaia/goals/:goal_id/review` and
`GET /api/gaia/goals/:goal_id/review/:stage`. The host binds the human and
project. Use `plan`, `work` or `verify` as the last path segment. The routes
accept no query parameters or request body. With route-level RBAC, grant
`read` on `gaia/goals` for both paths. Each wildcard matches a single segment.

The full standing review can include `goal.selection`. It describes the
earlier work behind this choice. For example, six earlier checklists may
have passed verification while all six earned an unhelpful rating. The
new goal can use a draft and still have no rating of its own.

The summary identifies the earlier approach, the number of verified
results, helpful and unhelpful counts, and the latest owner judgment.
Every cited result must match a retained check and an owner rating on
the same attempt. A later rating cannot fill a gap in the original choice.
GAIA omits the summary for project and single-stage reviews, mixed methods,
missing evidence and work that required external sources or a reviewer.

`steps[].turns` preserves the order within each stage. Follow `attempt`
and `round` to see the question, tool, elapsed milliseconds, result summary
and source IDs with content digests. `provided_to` identifies the inputs that
received the result. `current_plan` and `current_draft` mark findings used in
the active versions. An unavailable lookup or an interrupted attempt can
appear here even if it yielded no evidence. Reading a review makes no
model calls and schedules no work.

| Research status | What is available |
| --- | --- |
| `recorded` | The permitted turns. `research_withheld: true` indicates a partial history. |
| `none` | No research was recorded for this goal. |
| `legacy` | The verified draft has older source references but no turn history. |
| `withheld` | No retained turn meets the current access rules. |
| `disabled` | Current policy disables research. |

When a citation check blocks work, the goal and review include a `reason`.
`missing_evidence` means a required source was unavailable. Resolve conflicting
document labels or revisions for `conflicting_evidence`. For `invalid_citation`,
the draft did not meet the requested citation rules.

Use the review JSON to see which tools ran. When the source-backed draft
is gone, the review can still show `steps[].calls` for a blocked goal.
Each entry lists an opaque call ID, tool, attempt, round, status and stage
outcome. A tool can return an observation even when its stage later fails.
The list excludes proposed calls that never ran. Research stays `withheld`
and `turns` stays empty. Questions, source references and findings remain
private. A retry retires that goal ID and preserves the spent budget.

After restart the same owner can inspect retained turns. Process-only approvals
expire on shutdown. Held, withdrawn and foreign goals return HTTP 404. The
next personal dream can consider the findings used in verified work and
flag a dispute that still needs a different source. The original tool
questions and source IDs remain in the owner review.

### Authorized local sources

The default is an empty source list. A trusted operator can prepare an exact
file binding inside the running agent before the first exchange.

```ruby
grant = Legion::Gaia.source_approval(
  identity: principal_id, project: project, path: approved_absolute_path,
  approved: true, purpose: :reference
)
```

This returns a proposed Knowledge settings row. Activate it only in the
trusted `extensions.knowledge.approved_sources` list. The local host CLI can
manage these bindings without uploading file contents. A request body cannot
name a server path. A direct `approve_reference` grant lasts only for the current
process. Operator bindings survive restart and are rechecked at use. Removal,
expiry, replacement or an ownership mismatch withdraws their influence.
A document cannot create a human need, supply a personal preference or expand
an agent’s authority.

If GAIA asks whether to consult approved material, reply while the same
approvals are current. Starting in 0.13.24, a reviewed “no” excludes the
documents matched to that question from planning for that need and project.
Moving or reapproving identical content preserves the refusal. New content
needs its own approval. Other needs and projects keep their own choices.

For example, after you decline two guides, accepting a third leaves both
earlier refusals in place. Declining it adds it to the list. Lowering
`extensions.coldstart.max_candidates` preserves the history. GAIA remembers
up to 128 distinct declined documents per need. Beyond that, it suspends
reference review for that need until you revise it.

Older profiles kept only the latest reference choice per project and a
combined digest. For a saved refusal, GAIA cannot identify the individual
files. It skips reference review for that need, even after new approvals,
until you revise the need. Confirming the same need leaves the refusal
in place. Upgrading cannot recover an earlier choice already overwritten.

For a local release check, approve a second JSON file with
`purpose: :release_check`. It must name the same `release_review` task and focus
as the active human goal. Each trial includes required keys, a fixture,
a contract and an independently observed result. See the paired synthetic
[reference](spec/fixtures/release_review.md) and
[trials](spec/fixtures/release_check.json) in the source checkout. The gem
excludes these test fixtures. Both grants must still match
before a private comparison can affect the next method. The scheduler and
model receive no source text, file path or document ID from this check.

If Knowledge pauses before a worker can finish its first comparison, the next
eligible review can propose that comparison again when access returns.
Approving a replacement reference or trial file lets the worker recheck
the affected observations. A result for the same observation and method
replaces the earlier result. It counts once even across repeated approvals
and restarts. Once a measurement leaves the bounded history, replaying
the old file cannot bring it back.

Trusted in-process callers of `record_method_outcome` must supply
`source: 'verified'` and `verified: true` with the actual result.

### Phase results

The registry resolves runners from the loaded LegionIO extension set and builds phase handlers. Each
phase handler annotates its result with:

- `status`: truthful `completed`, `skipped`, `failed`, `partial`, `deferred`, or `unavailable`; history also exposes missing handlers and budget skips
- `elapsed_ms`: monotonic elapsed time in milliseconds

An authenticated owner can inspect `/api/gaia/ticks` for the current project.
The summary counts the retained events for that scope even when a page limit
returns only a subset. Activity from other people or projects stays separate.

### Mind Growth verification

GAIA registers a testable phase contract with Mind Growth. The
`sensory_processing` phase must already have processed meaningful anonymous
telemetry through the installed Attention provider. A human turn cannot
make a probe eligible. Visibility of a gem or constant is insufficient.

The Growth benchmark runs `filter_signals` on a fresh receiver with one
synthetic signal. It leaves the real heartbeat, queue, phase registrations
and personal goals untouched. Timing describes only that isolated phase.
An unsupported phase or method, a missing or disabled provider, or a stale
registration returns an unsuccessful result. Verification cannot install
or enable an extension. Shutdown revokes the registration.

## The Mechanics, From Source

GAIA coordinates extension learning and owns scoped relationship/response attribution. The
formulas below describe specific mechanisms, not evidence that a proposed action succeeded.
Confidence and bond strength never grant permission.

**Connection reinforcement — [`lex-synapse`](https://github.com/LegionIO/lex-synapse):**

- Connection confidence: `+0.02` per success, `-0.05` per failure, `-0.03` per validation failure.
- Consecutive-success bonus: `+0.05` after 50 consecutive successes.
- Idle decay: `confidence * 0.998^hours`.
- Autonomy ladder, driven by confidence: `observe` 0.0–0.3, `filter` 0.3–0.6, `transform` 0.6–0.8,
  `autonomous` 0.8–1.0.
- On eligible workflows, Synapse attempts a revert when failures reach the configured threshold. Check `reverted` to verify restoration. Technical review workflows require a measured destination result.

**Knowledge confidence — two tiers, two gems:**

Apollo knowledge is split across a local per-node store and a shared cross-node store, and the two
have different confidence constants. Do not conflate them.

- Local store — [`legion-apollo`](https://github.com/LegionIO/legion-apollo)
  (`lib/legion/apollo/helpers/confidence.rb`): new knowledge starts at confidence `0.5`,
  corroboration adds `+0.15`, decay rate is `0.005`, entries archive below confidence `0.1`.
  Lifecycle: `pending` -> `confirmed` -> `disputed` -> `deprecated` -> `archived`.
- Shared store — [`lex-apollo`](https://github.com/LegionIO/lex-apollo)
  (`lib/legion/extensions/apollo/helpers/confidence.rb`): new knowledge starts at confidence `0.5`,
  corroboration adds `+0.3 * weight` when a `>= 0.9` cosine-similar entry arrives from a *different*
  provider (weight is halved for a same-provider match), retrieval adds `+0.02`, power-law time
  decay begins after 168 hours of inactivity, and entries archive below confidence `0.05`.
  Lifecycle: `candidate` -> `confirmed` -> `disputed` -> `decayed` -> `archived`.

**Tick scheduling — `lex-tick` constants:**

- Default schedules: 16 full-active phases and 10 dream phases (identity entropy is shared).
- Four modes and existing budgets: `dormant` 0.2s, `sentinel` 0.5s, `full_active` and `dormant_active` 5.0s.
- The budget is checked between handlers; a blocking handler is not preempted. Optional work receives no extra budget.
- Tick history keeps up to 200 events in memory by default. Under pressure it
  removes entries from the busiest owner first and preserves the last interactive
  explanation ahead of idle events. The diagnostic history resets on restart.

## Measured, From the Maintainer's Development Instance

The numbers below come from the maintainer's long-running development instance of the framework,
not a benchmark suite. Date windows and provenance are stated next to each figure; treat this as
evidence from a single running instance, not a generalizable result.

**A reinforcement-learning receipt.** A GAIA advisory weight learned from `0.5` to `0.535` across
scored reaction events, recorded in a timestamped ledger entry. This is the smallest verifiable
unit of "the layer learned something" available today.

**Maintainer's development instance (83 days, 2026-04-10 to 2026-07-02):**

- 133,585 memory traces, every one decayed at least once.
- 3,407 reinforced.
- Maximum reinforcement count on a single trace: 37.

**A note on contradiction weights.** Contradiction links carry a *fixed* assigned weight of `0.8` —
this is a flag for downstream resolution, not a learned value. Do not read it as evidence of
learning. The learned variance lives in the 0.5 -> 0.535 advisory weight artifact above.

## The Loop With the LLM Layer

The host supplies a human principal and a stable logical turn. On a local daemon
with API authentication off, LegionIO uses the named human running the process.
On authenticated servers the host scopes the owner to the login. GAIA uses the
same owner for conversation and personal routes. A name in the request body
cannot select another person's history. GAIA calls
public `Legion::LLM.chat` as the `gaia:mind` service to interpret the person's words
and review consequential changes; goal work retains its existing typed path. GAIA
requires the chat reply to parse as Legion JSON and match the existing contract before
it can be learned. A versioned client and caller class identify the request. The service
profile skips advisory review, and `debate: false`
prevents nested debate. The deterministic Gut check can still run on draft statistics.
Standard LLM routing, auditing and metering apply. The selected provider and configured audit destinations may receive
the turn and relevant context. When Legion LLM is stopped or disabled, the offline
parser stays available and model work waits.

The host can report which guidance reached a delivered answer. A delivery receipt makes
feedback eligible for attribution. It cannot establish that a person agreed or a task succeeded.

### Input and delivery receipts

GAIA checks source and privacy flags before interpreting a turn. The host supplies a
verified human principal, or the authenticated Teams or Slack adapter supplies its
tenant-scoped identity. A display name alone cannot establish a person’s history.
The private Mind requires local SQLite and the local lifecycle store. Learning
works without a shared SQL server.

| Input | Local result | Effect |
|---|---|---|
| Accepted human text | `status: :accepted, ingested: true, observed: true` | The observation committed and a signal entered the buffer. `learned` is true only for a change to partner evidence. `interpretation_status` reports progress separately. |
| Ambient or non-text signal | `status: :signal_only, ingested: true, learned: false` | The buffer received a signal. The person’s observations and bond strength stay unchanged. |
| Failed, excluded or duplicate human text | `ingested: false, learned: false` and a reason | No new signal or human observation. |
| Confirmed router handoff | `routed: true, ingested: false` | Only the receiving worker can report a local commit. |

The trusted in-process adapter can supply a stable 64-character lowercase hexadecimal
`event_key` to `Legion::Gaia.observe_turn`. Reusing either that key or the conversation
and exchange IDs rejects a second observation. For an exact match on all three identifiers,
agent, person, project and text, a rejected duplicate also reports `same_turn: true`.
The host can then retry an undelivered answer using the returned `context_key` and
current preferences. Keep this scope key inside the process. Older records without
the matching digest cannot authorize this retry.

Report only selected source and adjustment IDs actually used in a returned, sent or
acknowledged answer. An interrupted response earns no delivery receipt. A later
correction must match the owner, project and delivered answer.

For a requested draft, the host may supply the final rendered reply in a
block to `record_response_applied` after confirming delivery. GAIA checks
the receipt before reading the block. It retains only scoped digests of
the reply and its sentences. On new receipts, changing Unicode composition,
spacing or a sentence's final period cannot turn a copied sentence into a
rating, even after restart. Older receipts still support exact comparisons.
A person can add a new observation about the same draft.

For ordinary guidance, a compatible host can supply a confirmed plain answer
through the same reader. GAIA retains bounded digests on that existing receipt.
A linked comment with neither live comparison evidence nor a stored digest
can remain pending. When that prevents a conversational rating, the accepted
observation reports `reason: :missing_reply_comparison`. An explicit correction
or a new preference can still supply its own evidence.

Older receipts may contain only exact digests. When the client includes
the prior answer, GAIA verifies the complete rendering against the same
owner, project, conversation and response before comparing a reformatted
sentence. A comparison can veto a copied rating. It cannot independently
authorize a grade or add assistant text to the model context. Without the
original rendering those exact digests cannot identify every formatting
variant. Use a direct goal review for an independent owner judgment.

When a client supplies a previous response ID without a conversation, the host
can resolve it against one pending delivery in the same project and dialogue.
An ambiguous, consumed, foreign or revoked receipt cannot establish continuity.
Recheck `advisory_current?` before applying a proposal after a pause or retry.
For a confirmed duplicate of the same submission, the host can pass
`same_turn: true` to `advise`. If the original answer already used the profile,
GAIA can return the authorized profile alone with `selected.delivered: true`.
Recheck that marker with `advisory_current?(..., delivered: true)`. This
case has no new application receipt and cannot replay a temporary direction.

## Honest Boundaries

- All measured numbers above come from the maintainer's own development instance, not a benchmark
  suite and not any operational deployment — treat them as evidence from one running instance, not
  a general claim about the approach.
- Some mechanisms have code but no accumulated data yet: the entity-relationship graph tables are
  empty in the measured instance, and mind-growth proposals persist only to a 7-day cache TTL, so
  there is no long-horizon record of them yet.
- Tick history is in-memory only (see the 200-entry ring buffer above) — it does not survive a
  restart, and there is currently no persisted long-run tick record.
- Whether this coordination layer earns its keep — whether reinforcement and decay measurably
  improve routing over the plain job engine — is an open research question.

## Installation

```ruby
gem 'legion-gaia'
```

`legion-gaia` depends on the core LegionIO libraries plus the agentic extension set used by the
cognitive pipeline. The tick orchestrator (`lex-tick`) is required — GAIA is inoperable without it.
The full active and dream cycles additionally require the consolidated `lex-agentic-*` cognitive
domain gems and operational extensions such as `lex-mesh`, `lex-synapse`, `lex-detect`, and
`lex-coldstart`. Channel-specific delivery depends on the matching extension (for example
`lex-microsoft_teams` or `lex-slack`).

### Minimum companion versions for 0.13.32

| Provider | Supported behavior |
|----------|--------------------|
| `legion-json 1.3.4` | Explicit native key encoding and recognized historical lookup formats |
| `legion-data 1.11.12` | Connection-scoped SQLite models, concurrent first start and local migration registration |
| `legion-apollo 0.5.21`, `lex-apollo 0.4.63`, `lex-knowledge 0.6.24` | Bound native tracker-presence queries, local recovery, approved document revisions, passage selection and sole-expert checks |
| `lex-agentic-memory 0.2.18`, `lex-mesh 0.4.13` | Goal state, scoped task requirements and evidence, preferences and routed delivery |
| `lex-tick 0.1.23`, `lex-agentic-attention 0.1.12` | Idle dream timing, Executive job submission and relevant context selection |
| `lex-agentic-imagination 0.1.18` | Evidence selection, incremental dream compaction and simulation maintenance |
| `lex-agentic-language 0.1.50`, `lex-agentic-integration 0.1.8` | Scoped dream narration, multilingual clarification, explicit work requirements, exact title retrieval, copied-reply checks and answer context |
| `lex-agentic-learning 0.1.20`, `lex-synapse 0.4.41` | Asynchronous turn interpretation with live cancellation checks, local follow-up forecasts and benefit attribution |
| `lex-agentic-executive 0.2.29`, `lex-agentic-homeostasis 0.1.12` | Stable historical agenda and pursuit ownership, goal selection, queue status, work formats, stage research, required challenges, owner review, recovery and backoff |
| `lex-agentic-inference 0.2.1`, `lex-mind-growth 0.3.7` | Independent prediction outcomes, calibration and practice |
| `lex-agentic-social 0.2.10`, `lex-agentic-self 0.1.21` | Clarification policy, stable attachment subjects, personal history and approach selection |
| `lex-agentic-affect 0.1.16`, `lex-coldstart 0.1.8` | Prior outcomes and uncertainty during a new partnership |
| `lex-agentic-defense 0.1.14`, `lex-privatecore 0.2.2`, `lex-extinction 0.2.15` | Input boundaries, changes to conversation limits and durable containment |
| `legion-llm 0.16.109`, `lex-llm 0.8.14` | Named partner and audit callbacks, authenticated turn ingestion, standing profiles, turn-specific guidance, confirmed artifact delivery and structured inference metadata |

PR checks resolve published dependencies from RubyGems except for the same
eight source companions pinned by CI and the dependency scan under
`.ci-dependencies`: core LLM, Imagination, Language, Self, Social, Coldstart,
Executive and Mind Growth. The workflow records their exact revisions. Source checks
do not establish that all required companion releases are published.
The current Step01 qualification selects Executive 0.2.32, Self 0.1.29,
Social 0.2.11, Imagination 0.1.36, Coldstart 0.1.16 and Language 0.1.60,
with genuine published Cache 1.4.10 through the normal resolver. The temporary
Cache source substitution is removed. These selected versions are separate from
the API minimums above; normal sibling resolution is unchanged.
Growth retains its original qualified implementation baseline; a
passing GAIA tuple does not qualify Growth's current four-failure limitation.
Tasker is outside this consumer's resolved dependency set.
Sibling checkouts can supply the development versions locally. The optional
host scripts require a checkout that includes them and its own authentication setup.
Legacy callers that do not identify applied sources stay ungraded.

## Basic Usage

This local example assumes the storage services are running and the caller controls
GAIA's lifecycle. Use a synthetic principal only in a disposable test environment.
For live requests, use the authenticated principal and stable turn identifiers from
the host. The [restart proof](examples/earned_individuality.rb) includes storage setup.

```ruby
require 'legion/gaia'

Legion::Gaia.boot
begin
  person = 'demo-reader'
  adapter = Legion::Gaia.channel_registry.adapter_for(:cli)
  frame = adapter.translate_inbound(
    raw_input: 'Please review this release.', principal_id: person,
    metadata: { conversation_id: 'review', exchange_id: 'turn-1' }
  )
  accepted = Legion::Gaia.ingest(input_frame: frame)
  raise 'Input rejected' unless accepted[:observed]

  tick = Legion::Gaia.heartbeat
  Legion::Gaia.respond(content: 'ack', channel_id: :cli, in_reply_to: frame.id)
  status = Legion::Gaia.status(identity: person)
  events = Legion::Gaia.tick_history.recent(identity: person, conversation_id: 'review', limit: 10)
ensure
  Legion::Gaia.shutdown
end
```

### Public API

| Method | Description |
|--------|-------------|
| `Legion::Gaia.boot(mode: nil, agent_id: nil, research: nil, current_source: nil)` | Resume a stable agent or start a channel-only router. A host can supply a scoped research client and citation verifier. |
| `Legion::Gaia.observe_turn(identity:, conversation_id:, exchange_id:, content:)` | Record one trusted human turn. Use the host adapter to authenticate external requests. |
| `Legion::Gaia.excluded_turn?(metadata:)` | Check original source and privacy exclusions before reducing a request to text. A false result alone cannot authorize a caller. |
| `Legion::Gaia.decide(identity:, task:, options:, methods:)` | Inspect the chosen method for a known task or an exact learned topic, including a non-English label. Unknown, paused or ambiguous open topics cause abstention. |
| `Legion::Gaia.mind_report(identity:)` | Inspect concepts, hypotheses, pursuits, drafts that passed review, preferences and forecasts. |
| `Legion::Gaia.request_dream_review(identity:, project: nil)` | Request a due review under the current owner's normal idle and consent checks. |
| `Legion::Gaia.record_concept_feedback(identity:, concept_id:, outcome:, evidence_id:)` | Confirm, reject, correct, retain or forget a memory. Deletion requires `confirm: true`. |
| `Legion::Gaia.record_method_outcome(identity:, task:, focus:, method:, success:, evidence_id:, source: 'verified', verified: true)` | Record a verified local trial. No HTTP route accepts a machine grade from a client. |
| `Legion::Gaia.record_goal_feedback(identity:, goal_id:, outcome:, evidence_id:)` | Report help, rejection, resolution, cancellation or a confirmed withdrawal. |
| `Legion::Gaia.ingest(frame)` / `Legion::Gaia.ingest(input_frame: frame)` | Supply exactly one non-nil frame. Return an [input receipt](#input-and-delivery-receipts), local buffer depth and correlation IDs when accepted. Rejections include a reason. |
| `Legion::Gaia.heartbeat` | Drain one scoped batch and execute one budgeted tick. Includes `phases_scheduled`, results, and correlation. |
| `Legion::Gaia.respond(content:, channel_id:, ...)` | Preserve the original input owner/destination when replying; apply lifecycle and delivery gates. |
| `Legion::Gaia.status(identity: nil)` | Runtime state, persistence readiness, and scoped demonstrated capabilities. |
| `Legion::Gaia.tick_history.recent(identity:, conversation_id:, limit:)` | Read owner-scoped phase history. Unscoped internal access is administrative, not a human endpoint. |
| `Legion::Gaia.shutdown` | Stop admitting work and drain active calls. A pending shutdown returns `{ stopped: false, quiescing: true }`. |
| `Legion::Gaia.shutdown_retryable?` | Check whether a caller can retry an interrupted shutdown or unacknowledged tracker flush. |
| `Legion::Gaia.started?` / `Legion::Gaia.shutting_down?` | Lifecycle predicates. |
| `Legion::Gaia::Advisory.advise(caller:, conversation_id:, exchange_id:)` | Return proposed adjustments with an advisory ID and selected-source provenance, without claiming application. |
| `Legion::Gaia.advisory_current?(advisory_id:, identity:, conversation_id:, exchange_id:, context_key:)` | Check whether this proposal still belongs to the active owner and conversation before delivery. |
| `Legion::Gaia.response_conversation(identity:, response_id:, project: nil)` | Recover the verified conversation ID from a pending response receipt, or return `nil`. |
| `Legion::Gaia.record_response_applied(advisory_id:, identity:, applied:)` | Persist a returned/sent/acknowledged receipt for explicitly selected source IDs. |
| `Legion::Gaia::Disclosure.report(identity:)` | Describe the same live/restored state used by behavior and the actual privacy/deletion boundaries. |
| `Legion::Gaia::DeathProtocol.terminate_bond!(identity:, confirm: true)` | Persist the barrier before erasure and return per-store acknowledgments. Partial failures remain blocked and retryable. |

The released `BondRegistry.partner?(identity)` and `AuditObserver#process_event(event)`
callbacks also accept `identity:` and `event:` respectively. Supply one argument
representation per call. The event is the complete audit Hash; service work does
not become a human routing preference.

## Configuration

GAIA registers its defaults with `Legion::Settings` when loaded. Read
`Legion::Settings[:gaia]` for the active configuration. Move any previous
`gaia.heartbeat_interval` override to `extensions.tick.heartbeat_interval`.
The following example enables quiet hours, which default to off.

```yaml
extensions:
  tick:
    heartbeat_interval: 1
gaia:
  enabled: true
  agent_id: null             # supply distinct stable IDs for agents sharing one database
  learning:
    enabled: true
    prepare_on_idle: true
    understand_conversations: true
    wait_for_interpretation: false
    conversation_thinking: false
    conversation_thinking_budget: null
    pursue_goals: true
    ask_for_confirmation: true
    show_milestones: true
    turn_salience: 0.9
    route_salience: 0.8
    follow_up:
      max_threads: 32
      max_episodes: 96
    attribution:
      max_proposals: 128
      max_recent_receipts: 128
      max_corrections: 128
      max_correction_bytes: 2048
      max_artifact_spans: 64
    evidence:
      max_choices: 128
      max_outcomes: 128
      min_attempts: 2
      min_competence: 0.5
    context:
      max_projects: 32
      max_grants: 16
      max_prior_goals: 4
      max_recalled: 6
      max_directives: 7
      observation_characters: 2048
      pending_measurements: 128
      pending_removals: 64
      departure_domain_limit: 8192
  behavior:
    max_evidence: 32
    min_confirmations: 2
    failure_limit: 3
    dampened_confidence: 0.29
    emotion_weight: 3.0
    success_threshold: 0.6
    failure_threshold: 0.4
  offline_threshold: 60
  persistence:
    flush_interval: 300
    follow_up_threads: 32
    follow_up_episodes: 96
  partner:
    prior_strength: 0.5
    r_amount: 0.1
    direct_address_weight: 1.5
    corroboration_weight: 1.3
    partner_threshold: 0.6
    min_observations: 2
    identity_decay_interval_seconds: null
    identity_decay_rate: 0.002
  absence:
    enabled: false
    min_intervals: 3
    missed_checks: null
    cooldown: 1800
    salience: 0.75
    pattern_cache_ttl: 60
  proactive:
    max_per_day: 3
    min_interval: 7200
    ignore_cooldown: 86400
    max_pending: 5
  connected: false           # managed by GAIA at boot/shutdown
  pipeline_observation:
    max_tracked: 10000
  identity:
    high_entropy_threshold: 0.7
  partner_model:
    max_slots: 7
    max_candidates: 128
    source_confidence:
      explicit: 1.0
      preference_learning: 0.75
      llm_inference: 0.65
      observation: 0.55
  advisory:
    max_content_length: 1024
    max_tick_items: 20
    max_tool_hints: 5
    max_tool_predictions: 10
    min_tool_confidence: 0.6
    max_growth_frames: 5
    early_imprint_observations: 5
  gut:
    latency_budget_ms: 50.0
    correction_min_strength: 0.6
    correction_trace_limit: 20
    synapse_limit: 128
  anticipation:
    actionable_threshold: 0.65
    max_predictions: 100
    prestage_ratio: 0.25
    max_prestaged: 20
  shutdown:
    heartbeat_wait_timeout: 30.0
    heartbeat_wait_log_interval: 5.0
  tick:
    enabled_optional_phases: []  # opt in one verified group at a time
    signal_capacity: 1000
    history_capacity: 200
    history_limit: 50
    pending_outcome_limit: 200
    workspace_candidates_per_source: 10
    signal_history_capacity: 100
  channels:
    cli:
      enabled: true
      review_wait_timeout: 300.0
      review_poll_interval: 1.0
    teams:
      enabled: false
      app_id: null
      default_conversation_id: null
      jwks_cache_ttl: 3600
    slack:
      enabled: false
  notifications:
    enabled: true
    quiet_hours:
      enabled: true
      schedule:
        - days: [mon, tue, wed, thu, fri]
          start: "21:00"
          end: "07:00"
          timezone: America/Chicago
    priority_override: urgent
    priority_values: { critical: 1.0, urgent: 0.8, normal: 0.5, low: 0.2, ambient: 0.0 }
    behavioral_thresholds: { critical: 0.0, urgent: 0.0, normal: 0.3, low: 0.5, ambient: 0.7 }
    threshold_modifier: 0.3
    idle_window: 3600
    presence_ttl: 120
    max_pending_per_owner: 5
    delay_queue_max: 100
    max_delay: 14400
  router:
    mode: false
    worker_id: null
    allowed_worker_ids: []
  session:
    persistence: auto
    ttl: 86400
  output:
    mobile_max_length: 500
    teams_desktop_max_length: 4000
    slack_max_length: 3000
    voice_max_length: 200
    suggest_channel_switch: true
  knowledge:
    retrieval_limit: 5
    retrieval_min_confidence: 0.3
    memory_retrieval_limit: 10
    memory_audit_limit: 20
    memory_domain_limit: 5
    min_term_length: 4
    concept_page_size: 20
    promotion_agenda_limit: 3
    promotion_reflection_length: 500
```

`connected` is managed by GAIA at boot and shutdown. Set `router.mode` to `true` on private agent
processes that should publish through a central router; boot the public router with
`Legion::Gaia.boot(mode: :router)`.

Set `gaia.persistence.flush_interval` in seconds for dirty tracker writes and
retries after a failed hydration. Automatic familiarity needs the configured
minimum number of observations and the strength threshold. It does not choose
a primary recipient. Elapsed identity decay is opt-in. Set a positive
`identity_decay_interval_seconds` to apply the rate once per elapsed period.

**Existing stores.** Lookup keys use explicit native JSON encoding rather
than an adapter's default formatting. A new Mind uses compact keys. An
existing Mind retains its recognized compact or indented agent, owner,
project, generation and event keys across dependency changes. If both
physical histories exist for the same agent, opening the store reports a
conflict; it does not select, merge or rewrite either history. Historical
tracker reads still require a verified agent and owner tag. Receipt readers
recognize both native encodings for their exact scoped comparisons.
If an exact scoped read finds rows under a historical owner encoding, erasure
reports `historical_key_encoding` and remains incomplete. Those rows are retained;
the existing canonical deletion operation is unchanged.

Agentless snapshots written by 0.10 have no proven installation owner. Before
acknowledging complete snapshot erasure, GAIA checks the exact old identity tag
against the known bond, behavior, calibration, response-attribution and relationship
arc families in its captured local Apollo dataset. These bounded native presence
checks select a literal, include expired rows and read no historical content.
Matching rows return `legacy_snapshots_present`; failed checks or a changed identity,
agent or store return `legacy_coverage_unknown`. A concurrent accepted writer also
prevents completion. The successful canonical deletion remains separately recorded
as `scoped_erased: true` when historical coverage is incomplete.

Successful empty checks cover only that known 0.10 tag contract, exact identity and
captured current store. They cannot establish a different prior identity or another
historical format. Such evidence remains unresolved. Presence never establishes
installation ownership or deletion authority. This release does not migrate,
reassign, retag or delete historical rows; termination and durable completion keep
their all-store meaning and require every store's acknowledgment.

Native Curiosity questions remain in process for the same partner, project
and relationship generation, so later agenda formation can use the original
wonder. Withdrawal, erasure and restart clear that continuation. Existing
project bounds limit the retained receivers; Learning's native WonderStore
continues to bound their questions. Signal-history retention does not disable
Curiosity. This adds neither a second scheduler nor restart persistence for
native wonders.

Absence review is disabled by default. When enabled, it needs at least
`min_intervals` measured contact intervals for this person and project
(minimum two). `pattern_cache_ttl` sets the minimum seconds between scans.
Zero suppresses scanning. An existing `missed_checks` value delays a scan
by that many idle checks. It supplies no personal evidence. A candidate stays
local and sends no notification.

`gaia.proactive` limits daily deliveries, the time between replies, the
cooldown after dismissal and the number of pending requests. A zero daily
or pending limit disables delivery or retention respectively. A proposal
without an existing authorized reply destination stays in manual review.
A dream or a learned preference cannot initiate outreach.

The renderer reads the current `gaia.output` character limits on each delivery.
CLI frames remain unbounded. Set `gaia.channels.teams.jwks_cache_ttl` to 0–3,600
seconds. A shorter lifetime applies to cached signing keys immediately. Zero
disables key reuse.

### Changing learning policy

The running agent reads the merged settings on each operation. Set
`gaia.learning.enabled` to `false` to pause new private turns, feedback, receipts
and idle work. The agent hides the private mind and reports `learning_ready: false`.
Anonymous ticks can continue. Previously accepted private signals stay in the bounded
buffer until learning resumes, the owner terminates the bond, or the process stops.
Document revocation, confirmed owner deletion of a concept or goal and bond
termination remain available during a pause. Ordinary positive feedback stays
paused.

Under `gaia.learning`, use the following controls.

| Setting | Effect |
|---|---|
| `turn_salience`, `route_salience` | Salience from 0 to 1 for trusted `observe_turn` input and human messages received over HTTP, respectively. |
| `follow_up` | Consider up to 32 pending threads and 96 completed episodes by default. Each list supports 1–128 entries. Narrowing the working window leaves older evidence intact. |
| `attribution` | Bound proposals, recent receipts and explicit corrections per owner. Each count is a positive integer. Unfinished claims and replay protection survive compaction. |
| `attribution.max_correction_bytes` | Admit 1–2,048 bytes of correction text or normalized JSON, up to 2,048 by default. A smaller limit applies to new claims. Existing receipts retain the original ceiling and still pass current privacy checks on every read. |
| `attribution.max_artifact_spans` | Keep up to 64 distinct digests on a confirmed draft or ordinary answer. Zero disables capture. If the comparison is disabled or the full reply exceeds this limit or Language’s recent-message budget, GAIA records the delivery and leaves conversation-based ratings unconfirmed. The owner can rate the work directly. |
| `evidence` | Use the latest 1–128 choices and 1–128 verified outcomes. A method needs at least `min_attempts` trials (1–128) and a score above `min_competence` (0–1). |
| `context.max_projects`, `context.max_grants` | Admit up to 1–32 projects per owner and 1–16 in-memory grants per agent. Lower limits preserve existing projects and grants. A new project over quota returns `project_capacity` and the same turn may be retried. |
| `context.max_prior_goals`, `context.max_recalled`, `context.max_directives` | Include 0–4 goals in the prior context, recall up to 1–6 records for answers and supply up to 1–7 directions. |
| `context.observation_characters` | Use the first 1–2,048 characters for identity measurements. |
| `context.pending_measurements` | Retain 1–128 pending measurements and contact receipts per owner. The `interaction_trace` result distinguishes a durable write from a pending retry. |
| `context.pending_removals` | Allow 1–128 items in the confirmation queue. When full, `withdrawal: hold_capacity` suspends the target until owner review without reporting it as queued. |

`gaia.persistence.follow_up_threads` and `gaia.persistence.follow_up_episodes`
reserve room for history beyond the current learning window. Each list grows to
the larger of its working window and reserve, up to 128 records. A zero reserve
uses just the working window for new histories. Lowering a limit leaves existing
records available for a later policy change.

For example, after three independent release reviews followed by questions
about sources, GAIA can lead with the supporting sources in a new review.
She counts each question once even when literal parsing and the model both
recognize it. A one-time exception supplies no standing expectation.
GAIA measures the deadline between the arrivals of the two human turns.
Model time cannot extend or shorten the window. A newer turn in the same
conversation or a conflicting change can supersede a pending interpretation.
A neutral question in another conversation leaves it intact.

`extensions.agentic.inference.forecast_evaluation.horizon_seconds` sets the follow-up
deadline. It defaults to one hour and accepts a positive integer. A pending prediction
must satisfy both the deadline it opened with and the current setting. Earlier records
without a stored deadline use the original hour. The same section’s `max_episodes`
can further reduce the evaluation batch. Changing either setting preserves older grades.
When the current observations no longer support an inquiry, GAIA withholds it and
its preparation from active decisions until the evidence qualifies again.

For a paused forecast, `legion gaia mind --json` reports
`anticipations[].calibration.warning` as `recovery_exceeds_history` when
`extensions.mind_growth.forecast_calibration.recovery_hits` exceeds the
effective `history_limit`. This limit is the smallest of the `max_episodes`
settings under `gaia.learning.follow_up`, `extensions.agentic.learning.forecast`
and `extensions.agentic.inference.forecast_evaluation`. The persistence reserve
does not enlarge the working window. Even an exact fit leaves no room for a
later live prediction alongside the full recovery streak.

Method scores cite only the trials that Self scored. Coldstart uses the observation
window configured under `extensions.coldstart`.

Under `gaia.tick`, `signal_capacity` bounds pending signals and their routing
state from 1 to 1,000. `history_capacity` bounds phase events and `history_limit`
sets the default page size. `pending_outcome_limit` applies per owner.
A smaller queue or history drops the oldest excess entries on the next write.
`workspace_candidates_per_source` limits attended signals and recalled traces
independently. All these counts must be positive integers.
Set `signal_history_capacity` to 0–100 to limit how many conversations retain
filtered signals for the next memory audit. Zero clears this cache.

Under `gaia.knowledge`, `memory_domain_limit` and `min_term_length` are positive
integers. They set how many domains to search and how many characters a recall
term must have. `concept_page_size` sets the default page size from 1 to 100.
A request can supply its own limit within the endpoint's bounds.
For public dream summaries, `promotion_agenda_limit` allows 0–3 items and
`promotion_reflection_length` allows 0–500 characters. Zero omits that section.
GAIA can promote a completed Curiosity agenda even when no reflection is
available. It sends the screened questions as an observation to Apollo.
An owner-bound signal or reserved domain keeps the cycle out of public promotion.

`gaia.partner_model.max_candidates` limits the entries evaluated from each
source. Corrections can still veto a rejected source outside the ranking window.
`max_slots` can reduce the seven-slot working memory down to zero.
`gaia.gut.synapse_limit` bounds the number of directives checked against a draft.
The correction scan has its own limit. Under `gaia.advisory`, `max_tool_predictions`
controls how many learned tool suggestions the observer returns and
`early_imprint_observations` controls how long GAIA uses the introductory wording.

Under `gaia.behavior`, inferred directives need 2–32 independent confirmations within
`max_evidence` (2–32). A reaction at or below `failure_threshold` counts as a failure,
and one at or above `success_threshold` counts as a success. Both thresholds must be in
0–1 and keep 0.5 neutral. After `failure_limit` consecutive failures, confidence drops
to `dampened_confidence` (at least 0 and below 0.3). `emotion_weight` is nonnegative
and controls how much emotional intensity slows decay.

The companion extensions own the limits for each step. Use
`extensions.agentic.attention.references.max_references` and
`extensions.agentic.language.partner.max_prior` to bound the complete prior list,
including goals. GAIA honors the smaller limit. Use
`extensions.agentic.integration.answer_context` to limit whole items in an answer,
and `extensions.agentic.homeostasis.idle_budget` to tune reservations and retries.
An outstanding lease keeps the policy that issued it across a restart.
For [approved local documents](examples/earned_individuality/README.md#check-a-local-reference),
`extensions.knowledge.local_reference` controls passage matching.

## Cognitive Phases

The default full-active schedule has 16 phases; the dream schedule has 10, including the shared
identity-entropy phase. Discovery does not activate extra work. Missing handlers remain visible.

**Full active:** sensory processing, emotional evaluation, memory retrieval, knowledge retrieval,
identity entropy, working memory integration, procedural check, prediction, mesh interface, social
cognition, theory of mind, gut instinct, action selection, memory consolidation, homeostasis,
and post-tick reflection.

**Dream:** memory audit, association walk, contradiction resolution, identity entropy, agenda
formation, consolidation commit, knowledge promotion, dream reflection, partner reflection,
and dream narration.

### Dream continuity

After a human contact commits, empty heartbeats check the projects due for
review. New signals always go first. Each project keeps its own
clock and backoff. With learning, conversation
understanding and idle preparation enabled, Self picks a question locally
and Language makes one normal `Legion::LLM.chat` request. An empty cycle
skips generation.

The narrator gets supported observations, the current goal, proposed checks
and relevant outcomes. An earlier dream is a past interpretation, never a
human observation. By default the narrator uses up to 12 previous dreams from the same
agent, person and project. Set
`extensions.agentic.language.narrator.dream_history_limit` to change that
number, or set it to zero to omit history. GAIA saves screened narration
and the review receipts together in its local Mind. Only matching receipt
history can supply earlier prose on restart. A change of owner, project,
grants or relevant preferences starts a new sequence. Earlier snapshots
with only category fingerprints can still show which evidence changed.

Pending hypotheses are marked unconfirmed. A review can ask what would
disprove one without adding a human observation. Verified work can point
to the kind of tool evidence used and a question that remains open. The
review never copies raw tool responses or source IDs into narration input.

When the selected checklist awaits feedback, the narrator can revisit
the person's questions alongside a count from the verified draft's Synapse
report. A failed text review can explain why the plan changed. The count
describes earlier operations and leaves the next result open.

Other needs or ready products can coexist when their evidence and
questions are distinct. The selected questions precede any earlier
method feedback checks, provided the full set fits. An active task or
release agenda keeps its place. Shared evidence or questions, a withdrawn
source, a mismatched receipt or an incomplete prompt leave the added
checks out. This adds no request, vote or work order.

Memory applies the current project, generation and event IDs before
limiting candidates for the active goal.

Setting `extensions.agentic.language.narrator.max_journal_size` to zero
disables reviews. GAIA checks the journal capacity and
`extensions.tick.enabled` again when queued work starts and before it saves
the result. A disabled review receives no completion credit.

The private Mind snapshot saves the learned projects and Tick's activity and
dream timestamps. If a contact establishes evidence before the first
heartbeat, GAIA saves its idle schedule with the evidence. A queued review
that confirms the first need uses the original contact time. An older
buffered message cannot move that project’s schedule backward. Recovering
measurements alone never starts a schedule or repeats a conversation.
After restart, GAIA checks restored bonds
and the revocation ledger before it resumes each person's schedule. Tick
uses the original timestamps and the current timing policy, including the
wait after a completed or deferred dream. The defaults are 1,800 seconds
after completion (`extensions.tick.dream_backoff_interval`) and 300 seconds
after a deferral (`extensions.tick.dream_retry_interval`). The scheduled heartbeat hands
narration to a Language job. The heartbeat can run while the narrator waits for its model.
GAIA writes the completion clock, review fingerprints and any proposed local
check together. Only then do Tick and the journal acknowledge completion.
When a timer starts before the host discovers the narrator, the due
project keeps its original clock until the next eligible tick.
Before committing a proposed release check, GAIA verifies that the authorized
question and the check both fit in the evidence Language received, even when
an active pursuit adds a criterion or a step. A clipped or stale proposal
cannot authorize a check.
On a failed write the clock retains its retry delay and no check becomes due.
An active provider must return a complete text reply. Failed or incomplete
responses receive no credit. The narrator's `dream_max_output_tokens` defaults
to 32,768 and respects a smaller host limit.

A relationship with no valid saved clock starts on the next learned turn.

The configured model and its usual audit policy apply. Dream input excludes
raw turns, private trace payloads, grants and draft bodies. A correction or
new input during inference can invalidate the reply before it reaches the
journal. Personal dreams stay out of public knowledge promotion.

**Optional full-active groups:**

| Group | Placement and prerequisite | Observable consumer |
|-------|----------------------------|---------------------|
| `global_workspace` | After gut instinct; requires meaningful sensory processing and correlated candidates | The selected signal/memory changes executive drives and intention formation. |
| `metacognition` | After meaningful post-tick reflection | Current demonstrated assessments update scoped capability readiness/history; loaded constants are only inventory. |

Opt in with `gaia.tick.enabled_optional_phases: [global_workspace]` or `[metacognition]`.
Both default to off. Failed prerequisites defer the group; unavailable providers do not produce
success-shaped placeholders. `Legion::Gaia.status(identity:)[:capabilities]` reports readiness, ownership,
the latest observed status/reason, and the last meaningful outcome/time. A later budget skip
does not erase earlier evidence or continue claiming current readiness.

Other former extra mappings retain their actual owners:

| Work | Owner |
|------|-------|
| Curiosity execution, dream-cycle orchestration, creativity tick, default-mode thought | Existing background actors |
| Lucid dream, epistemic vigilance, inner speech | Explicit requests with real content and consumers |
| Predictive processing, free energy, prospective memory | Existing events with real observations, beliefs, or intentions |

Background actors perform Memory decay and tier migration. The heartbeat
reports `deferred` for those phases. On a public tick, Homeostasis can
use the latest public maintenance counts once for the active agent and boot.
Private ticks skip that lookup. The boot identifier stays in process.

Creating a prediction or intention records a proposal. An explicit outcome
report supplies evidence for it. A task finishing or a person reacting to
the answer does not by itself establish the outcome.

### Explicit outcome reports

A trusted human `Legion::Gaia::InputFrame` may carry `metadata[:prediction_request]` with a
nonblank `domain`, `description`, and scalar `expected_outcome`. To report a later observation,
add the following field to the authenticated turn's metadata.

```ruby
metadata[:cognitive_outcome] = {
  prediction_id: prediction_id,       # or intention_id, never both
  source_exchange_id: original_exchange_id,
  outcome: :incorrect,               # predictions use correct or incorrect
  actual: false,
  confirmation: 'human_observed'
}
```

Use `GET /api/gaia/mind?conversation_id=...` to inspect unresolved actions
for the current owner, project and conversation. `pending_actions.items`
lists the original exchange, an ID, allowed outcomes and the expiry or
remaining tick budget. These records have `lifetime: current_session` and
expire on restart. Report an outcome on a new `POST /api/gaia/ingest` turn in
the same conversation. Read `cognitive_outcome.prediction.resolved` or
`cognitive_outcome.intention.status` on the receipt.

GAIA derives the owner from the authenticated frame, checks the generated ID and original exchange,
and labels the evidence `human_confirmation`. A contradictory classification is rejected.
Heuristic predictions, missing IDs, mismatched people/exchanges, and duplicate reports cannot
resolve or reinforce another prediction/intention. No machine execution proof is invented.

## Identity, Feedback, and Recovery

- Trusted principal IDs take precedence. Native Teams IDs include tenant ownership; Slack IDs
  include workspace ownership. Display names and continuity tokens are not identity evidence.
- Input ingestion owns the human observation. Pipeline notifications do not reinforce it again.
- Advice is only a proposal. A delivery receipt must name selected behavioral/trace/adjustment
  IDs and a `returned`, `sent`, or `acknowledged` delivery outcome before feedback can grade it.
  Hosted receipts also require a valid response ID and the proposal's exact
  conversation, exchange and context key. The issuing host verifies the
  agent, dialogue and revision. A partial stream, changed text or conflicting
  terminal state earns no delivery credit.
- Feedback must agree with all supplied identity, conversation, response-exchange, advisory, and
  reply references. There is no global/latest-response fallback.
- A scoped correction outranks an inferred preference. A generic reaction cannot rewrite
  multiple priorities. A standing stop removes matching work until an explicit renewal.
- A correction about a recognized task applies only to that task in the same
  project and conversation. A general presentation preference can apply across
  tasks. The host checks measured response length or format only when the
  verified human's current guidance reached the provider. A failed draft check
  cannot trigger another model request or count as a delivery.
- The private mind and observation keys use separate local SQLite tables. In-flight proposals
  expire on restart. Recent applied receipts, explicit corrections and interrupted claims
  use an agent-scoped journal.
- The host binds Memory snapshots to the active GAIA agent and this specific
  boot. Pausing learning suspends the binding. Restarting the same agent
  creates a new binding, so a late checkpoint cannot use the old session.
- Private snapshots use exact identity tags and are stored through Apollo Local. Lifecycle barriers
  and response claims/acknowledgments are synchronous. Ordinary bond and behavior changes can lose
  up to one flush interval (300 seconds by default) on abrupt process loss. Graceful shutdown flushes them.
- An interrupted delivery or feedback claim resumes only the missing steps
  backed by a durable, owner-bound receipt. Older claims without the necessary
  targets and replay keys stay uncertain. A behavior change notice remains
  pending until the response visibly includes it.
- Missing/unreadable lifecycle storage fails closed for private identities. Anonymous/core operation
  stays available. Recovery retries are bounded; no shared-store fallback is used.
- Termination removes acknowledged owned snapshots, FTS/source links, live memories where supported,
  sessions, pending outputs, and attribution. Its minimal barrier survives restart; partial erasure
  is retried. Disclosure distinguishes local storage from deployment-dependent external processing.

Before adoption, quiesce writers and retain the previous resolved configuration. Older GAIA
versions do not honor these lifecycle barriers: rollback to them is unsafe. Disable affected optional
capabilities and forward-fix; never restore a stale snapshot over a correction or revocation.

## HTTP API

GAIA registers routes with [`Legion::API`](https://github.com/LegionIO/LegionIO) at boot via
`register_library_routes`. API responses follow the LegionIO envelope shape (`{ data: ... }` /
`{ error: { code:, message: } }`).

| Method | Path | Description |
|--------|------|-------------|
| `GET`  | `/api/gaia/status` | Runtime and persistence state and the current owner's demonstrated capabilities. |
| `GET`  | `/api/gaia/ticks?limit=50` | Retained phase history and summary for this owner and project. |
| `GET`  | `/api/gaia/channels` | Active channel adapters and their capabilities. |
| `GET`  | `/api/gaia/buffer` | Sensory buffer depth, emptiness, and max size. |
| `GET`  | `/api/gaia/sessions` | Active session count. |
| `GET` | `/api/gaia/mind` | The owner's agenda, bootstrap evidence, dream and work status, and optional pending actions for a supplied conversation ID. |
| `GET` | `/api/gaia/dream` | Read retained dream narrations and their sources for the current owner and project. |
| `POST` | `/api/gaia/dream` | Request a due review for the authenticated owner and current project. |
| `GET` | `/api/gaia/concepts` or `/api/gaia/concepts/:concept_id` | Inspect supported and tentative observations. |
| `POST` | `/api/gaia/concepts/:concept_id/feedback` | Supply an evidence ID and `confirmed`, `corrected`, `rejected` or `kept`. |
| `DELETE` | `/api/gaia/concepts/:concept_id` | Forget one concept with explicit confirmation and a stable evidence ID. |
| `GET` | `/api/gaia/goals` | List goal and pursuit IDs and progress in the current scope. The list omits drafts and source passages. |
| `GET` | `/api/gaia/goals/:goal_id` | Inspect standing work and any released artifact, or project status and recognized labels in a trusted project. |
| `POST` | `/api/gaia/goals/:goal_id/feedback` | Record a scoped outcome and independent evidence ID. |
| `POST` | `/api/gaia/ingest` | Normalize human input. The server establishes the owner. |
| `POST` | `/api/channels/teams/webhook` | Requires configured application authentication and a verified Bot Framework bearer token. |
| `POST` | `/api/channels/slack/webhook` | Verify a signed Slack challenge or admit an original one-to-one message for the matching workspace installation. |
| `GET` | `/api/gaia/partner/:identity/report` | Authenticated-owner disclosure only. |
| `DELETE` | `/api/gaia/bond/:identity` | Authenticated-owner termination with explicit confirmation. |

### `GET /api/gaia/status`

This example shows selected fields from the response's `data` object.

```json
{
  "started": true,
  "mode": "agent",
  "buffer_depth": 0,
  "active_channels": ["cli"],
  "sessions": 1,
  "tick_count": 42,
  "tick_mode": "dormant",
  "sensory_buffer": { "depth": 0, "max_capacity": 1000 },
  "sessions_detail": { "active_count": 1, "ttl": 86400 },
  "notification_gate": { "schedule": true, "presence": "Available", "behavioral": 0.84 },
  "uptime_seconds": 120
}
```

`notification_gate.schedule` is `true` when the current schedule is open for delivery.
`presence` reports an unexpired device sample when one is available. `behavioral`
is the default gate's activity score from 0 to 1. A higher score raises the
delivery threshold. An owner or channel can have separate observations.

### `GET /api/gaia/dream`

Run `legionio dream --history` to read earlier narrations in order. Add
`--json` for the full records. The request takes no parameters or body.
It reads the current owner's project without starting an inference call,
changing the review schedule or adding a human observation.

The response reports the retained review count in `data.reviews`.
`data.entries` contains the text available under the current policy,
with its UTC `recorded_at`, `source`, `disposition` and evidence
`categories`. Older reviews can have a receipt without any retained
narration. A pending confirmation can block this read with HTTP 409.
Hosts can make the same read with
`Legion::Gaia.dream_history(identity: owner, project: project)`.

### `POST /api/gaia/dream`

Send an empty JSON object (`{}`) with no query parameters. The host uses the
authenticated owner and current project. A request cannot choose an owner,
force an idle transition, add evidence or override a pause. It uses the
same Tick scheduler and Language worker as a scheduled review.

| HTTP status | Interpretation |
| --- | --- |
| 202 | The task was queued. Check `activity.dream` in the next Mind report for the outcome. |
| 200 | A review is not due, would duplicate work or has no new eligible evidence. |
| 409 | Current policy or a pending confirmation prevents review. |
| 503 | The service, model or worker could not accept the request. |

Read `requested`, `status`, `reason` and the optional UTC `next_due_at` from
`data`. A review adds no human observation and cannot send a message.

With the companion host CLI, run `legionio dream --wait --json` to request a
review and wait for a new recorded attempt. The client checks once per
second for up to five minutes by default. Set `review_wait_timeout` and
`review_poll_interval` under `gaia.channels.cli` in seconds. Both must be
positive and finite, and the interval must fit within the timeout.

### `POST /api/gaia/ingest`

Send a human text turn with stable `conversation_id` and `exchange_id` values.
A committed turn returns HTTP 200. Check `learned` and `evidence_changes`
to see whether this turn changed partner evidence. An acknowledged contact
can have `learned: false`. A router handoff returns 202. Repeated turns
return 409, excluded text returns 422 and unavailable
storage returns 503. The server derives the owner and project from its
authenticated request context. Two projects can reuse a conversation,
exchange or feedback ID independently. The receipt preserves the exchange
label supplied by the client. Older installations recorded some inputs
without their project in the replay key. GAIA checks retained evidence before
accepting a reused label. If that evidence no longer identifies the original
project, the request returns 409 with `ambiguous_legacy_input` and adds no
observation. Feedback with an old, unresolvable evidence ID similarly
returns `ambiguous_legacy_feedback` and leaves the record unchanged.

### `POST /api/channels/teams/webhook`

Accepts Microsoft Teams Bot Framework activities. The route delegates to
`Legion::Gaia::Channels::Teams::WebhookHandler`, then ingests translated message activities through
`Legion::Gaia.ingest`. A configured Teams `app_id` and bearer token are required; GAIA
validates JWT claims and verifies the signature against Bot Framework signing keys before translating
or ingesting. Missing configuration or invalid authorization returns `401`.

Non-message activities are intentionally acknowledged without entering cognition:

| Activity | Behavior |
|----------|----------|
| `message` | Translated to an `InputFrame` and ingested. A native `replyToId` identifies an earlier message. |
| `conversationUpdate` | Stores the conversation reference and acknowledges the update. |
| `invoke` | Acknowledged for Bot Framework compatibility. |
| Other activity types | Acknowledged and ignored. |

The webhook returns an ingestion receipt. It does not automatically send a reply.

### `POST /api/channels/slack/webhook`

Enable the Slack adapter and configure its signing secret. The registered
adapter verifies the timestamp and signature over the original request body.
A signed URL verification returns the challenge. Normal host authentication
and route permissions still apply wherever the host requires them.

Only original plain-text, one-to-one direct messages for a matching workspace
bot installation enter the sensory buffer. Bot messages, edits, group chats,
quotes and attachments add no observations. The receipt triggers no automatic
reply. A later explicit reply must keep the original channel and thread.

## Channel Adapters

| Adapter | Purpose | Notes |
|---------|---------|-------|
| CLI | In-process input and output buffer | Ordinary interactive chat uses the host's inference client. |
| Teams | Bot Framework activity ingestion and explicit replies | Requires application authentication and preserves tenant, user and conversation ownership. |
| Slack | Signed direct messages and threaded replies | Reply delivery requires a configured transport. |

Adapters translate format and delivery semantics. Teams delivery requires the intended tenant and
conversation; proactive lookup matches the target user instead of borrowing another conversation in
the tenant. An explicit Slack destination cannot fall back to a default webhook. Received timestamps,
owners, destinations, and correlation survive router serialization.

Register an adapter with `registry.register(adapter: adapter)` and send
a frame with `registry.deliver(output_frame: frame)`. Built-in adapters
require named inputs. A third-party adapter implementing `translate_outbound(frame)`
receives the original frame. A plugin implementing `deliver(rendered)`
receives its translated content. Use `output_frame:` and `rendered_content:`
for the corresponding named inputs. Dispatch selects the argument form before
invocation so a failed send cannot cause a duplicate attempt.
Successful Teams HTTP 200/201 responses must identify a single activity.
GAIA retains its `response_id` for confirmation and quota accounting, not the body.

`Legion::Gaia::Proactive.send_message`, `send_to_user` and `start_conversation`
use that same registry. GAIA starts enabled adapters at boot. If you register
an adapter manually, start it before sending. A stopped adapter or a changed
registration prevents the callback. A failed or pending response, including
HTTP 202, leaves `sent` or `started` false. When sending across channels,
check `results` for individual outcomes before considering another attempt.

## Notification Gate

The notification gate evaluates outbound frames before delivery, in order:

1. `ScheduleEvaluator` — checks configured quiet-hour windows.
2. `PresenceEvaluator` — maps Teams presence to a minimum delivery priority.
3. `BehavioralEvaluator` — combines arousal and recent activity to decide whether to delay a reply.

By default, urgent and critical replies bypass all three checks. The
`priority_override` setting uses the priority name's rank. Changing a numeric
score cannot bypass quiet hours, presence checks or a pause.

For other replies, the gate compares `priority_values` with the minimum in
`behavioral_thresholds`. A value below the minimum withholds the reply
without queuing it. This applies to low and ambient replies by default.
Otherwise the gate delays delivery while the value is below
`minimum + behavioral × threshold_modifier`. For example, a normal reply
has a value of 0.5. At a score of 1.0 its threshold is 0.6, so it waits.
At a score of 0.5 the threshold drops to 0.45.

Set values, minimums and the modifier between 0 and 1 inclusive. The score
averages the available arousal and activity signals and defaults to zero
without observations. Activity falls from 1 to 0 over `idle_window` seconds,
which must be a positive integer.

Device presence samples expire after `presence_ttl` seconds. Delayed replies are process-local and
bounded by `delay_queue_max`, `max_pending_per_owner` and `max_delay` seconds.
The gate rechecks the owner, project, original input and channel destination
before delivery. A pause, withdrawal, shutdown or expired route can invalidate
a queued reply. An uncertain adapter send is never retried automatically.

The dispatcher reports `outbound: reply_only` and `automatic: false` under
`proactive` in GAIA status. An operator can submit a reply to an existing
input. Heartbeats can deliver a completed reply after a delay, but cannot
generate a new message. Operator queues, daily counters and dismissal
cooldowns belong to the running process. Shutdown clears these and retires
the original input bindings. A durable, owner-scoped preparation remains
available in the next relevant conversation.

## Router Mode

GAIA supports hub-and-spoke deployments where a public router relays traffic to private agents.
Enable `lex-mesh` on each side. GAIA attaches the role before LegionIO activates Mesh's
`GaiaInbound` and `GaiaOutbound` subscriptions. Standalone boot alone cannot activate them.
The receiving agent requires an authorized identity and a live binding to its worker.

```ruby
# Public router process
Legion::Gaia.boot(mode: :router)

# Agent process with router.worker_id configured
Legion::Gaia.boot
```

Router allowlists apply to both live registrations and database lookups. An empty
`allowed_worker_ids` list leaves the worker filter open. Each reply must still match
the original request, worker, channel, session and authenticated identity. Keep clocks
in sync between peers and deploy matching Mesh versions together. See the Mesh README
for broker authorization and topology requirements. A successful handoff reports
`routed: true`. Only the receiving agent can confirm ingestion.

```text
Channel client -> GAIA router -> Mesh inbound -> GAIA agent
              -> Mesh outbound -> GAIA router -> channel client
```

### Confirming a personal Teams reply

When the worker offers a verified artifact for a standing goal, an authorized
caller can return that exact item in the personal conversation. Pass the
original input frame, offer and selected item from the same exchange.

```ruby
Legion::Gaia.respond(
  content: item.fetch(:text), channel_id: :teams, in_reply_to: frame.id,
  advisory_id: offer.fetch(:advisory_id),
  applied: { adjustment_ids: [item.fetch(:id)] }
)
```

Supplying either tracking argument requires a live worker and a personal
route that supports confirmation. Otherwise the call declines the send.
The worker records a pending delivery before publishing the reply. The
router rechecks the worker, tenant, conversation and current adapter.
After Teams confirms the send, Mesh carries the native activity ID back
to the worker. An unexpired confirmation can arrive after that worker
restarts. A duplicate confirmation cannot add a second delivery.

A later reply to the matching activity can supply human feedback.
Publication, transport acknowledgment and a successful send alone cannot
establish the person's opinion. If the send result is uncertain, the router
does not resend the message. A failed confirmation after a definite send
can retry only the receipt. Existing replies without either tracking
argument stay untracked. This feature does not send replies
automatically or configure Bot Framework authentication.

## Shutdown Semantics

`Legion::Gaia.shutdown` marks the runtime as quiescing before tearing down components:

1. A new heartbeat or Executive job cannot acquire the current instance.
2. Active work drains. A returning provider must pass lifecycle and ownership checks before a write.
3. Phase handlers return `{ status: :skipped, reason: :gaia_shutting_down }` once shutdown starts.
4. Trackers and channel/router bridges are flushed or stopped.
5. Runtime references are cleared.

`shutdown.heartbeat_wait_timeout` bounds the caller's wait. While a tick or Executive job is running,
shutdown can return `quiescing: true`. Resources remain available and a new boot must wait.
The last active operation performs final teardown after leaving the shared write lock.
`shutdown.heartbeat_wait_log_interval` controls wait-progress logs. Operators must not close shared
data/logging services while GAIA still reports quiescing.

If the final tracker write fails, GAIA keeps the dirty state and reports
`reason: :tracker_flush_failed`. When `Legion::Gaia.shutdown_retryable?` is
true, retry `Legion::Gaia.shutdown` after storage recovers. A successful
flush releases the resources and permits another boot.

## Integration with LegionIO

GAIA is a core gem in the [LegionIO](https://github.com/LegionIO/LegionIO) startup sequence, booted
between Apollo and supervision. It registers its routes with `Legion::API` and persists tracker and
bond state through [`legion-apollo`](https://github.com/LegionIO/legion-apollo) (the knowledge/memory
store) when Apollo Local is available.

The owning Thor implementation is packaged at `legion/gaia/cli`, with separate
grouped and interactive descriptors. This entry stays unrequired and unmounted
while the host owns the current commands. Host03 must retire its old autoload
and both mounts, switch the chat dream client's explicit require, and provide
native Interactive-root registration before selecting these descriptors.
Loading over the original command owner refuses. Ordinary GAIA require starts
no CLI, and the library has no `legionio` gem dependency.

Sibling gems referenced above:

- [`legion-apollo`](https://github.com/LegionIO/legion-apollo) — knowledge and memory store; GAIA hydrates trackers and the bond registry from it.
- [`legion-settings`](https://github.com/LegionIO/legion-settings) — configuration loading and defaults.
- [`legion-logging`](https://github.com/LegionIO/legion-logging) 1.5.6 or later supports conversation, exchange and task IDs on native log calls.

## Development

The test bundle requires `legion-logging >= 1.5.19` so the privacy checks
can inspect the arguments queued for asynchronous exception logging.
CLI regressions use the immutable Host 1.9.93 source at `5f165b75` in
`.ci-dependencies/legionio-cli`, supplied by the paired CI fixture maps.
It supplies native shared CLI utilities only and is never a Bundler application dependency.

```bash
bundle install
bundle exec rubocop -A
bundle exec rspec --format json --out tmp/rspec_results.json --format progress --out tmp/rspec_progress.txt
```

Require a clean whole-repo lint pass and full-suite exit status after the last Ruby edit. Keep RSpec
stdout quiet and inspect only extracted failed examples when it fails. Package acceptance uses
installed gem artifacts. Release scenarios cover real memory/association,
correction-to-next-context, two-human/conversation isolation, interrupted feedback claims, SQLite/FTS
termination, and independently opted-in workspace/metacognition with supporting provider artifacts.

The build artifact (`*.gem`) is not the source of truth; release tooling builds it from the version
in `lib/legion/gaia/version.rb`.

## License

Apache-2.0
