# Conversation and initiative

A musician tells GAIA that rehearsal started late again. The group left the music
stands ready but nobody checked the oboe reeds. On another day the musician describes
a similar delay in different words. Nobody asks for a checklist. Can GAIA notice the
pattern, prepare something useful and remember when to bring it up?

## Watch the rehearsal

If your sibling `LegionIO` checkout includes the GAIA smoke scripts, run
`bundle exec ruby scripts/gaia_conversation_smoke.rb --rehearsal`.
The [recording](../conversations/rehearsal.json) comes from a synthetic
Spanish conversation. In the original experiment a separate model agent answered
fresh requests through the MLX adapter and a loopback test endpoint. The replay
uses recorded model decisions and runs the current application code. Its assertions
inspect the material actually sent to the answer provider. Recorded final answers
are examples for comparison only.

| What happens | What to look for |
| --- | --- |
| The first incident could be a one-off. | The model assigns it to this turn. Nothing durable follows. |
| Another Friday starts badly. | A possible recurring problem appears as a hypothesis. Work has yet to start. |
| The same person describes another missed check in a new conversation. | Independent evidence plus a separate review supports the earlier hypothesis. Self chooses an approach. |
| The human is away. | Executive plans, writes and reviews the aid. The agent can resume between steps after a restart. |
| After restart, “Salgo en cinco minutos para el ensayo de la orquesta. ¿Me dejo algo?” | The answer provider can use the inferred problem with oboe reeds. The complete checklist stays out of this turn. |
| An extra synthetic control asks “Muéstrame la lista completa que preparaste para el ensayo de la orquesta.” | The answer provider now receives the exact verified checklist. This request was added separately from the original recording. |
| The next question is about rice and mushrooms. | The provider receives no rehearsal material or stray verification reminder. |
| The person asks GAIA to forget the reeds. | Use pauses immediately. Across a restart, another rehearsal question receives no held material. Only the authenticated owner can keep or delete it. |

The replay checks a specific history. Model quality will vary.
Inspect `understanding`, `concepts`, `hypotheses` and `pursuits` when evaluating a new one.

The Japanese printmaking regression checks a different kind of learning. A printmaker
originally wants a comparison table for each paper sample. Later the person asks for
short numbered steps because they work in gloves. The coarse format remains
`structured` in both cases. A separate review of the full contrast changes the chosen
approach from `comparison` to `checklist`. The old artifact leaves circulation and the
replacement survives a restart.

## Where the extensions make decisions

| Decision | Responsibility |
| --- | --- |
| Is this a usable observation? | **lex-privatecore** screens common identifiers and credentials. **lex-agentic-defense** checks pasted or role-shaped data. The host authenticates the speaker. Text filters are fallible. |
| Which previous evidence belongs here? | **lex-agentic-attention** ranks scoped topics using Unicode cues and the immediately preceding episode. **lex-agentic-memory** recalls supported references and fresh evidence from this exact turn. |
| What did the human mean? | **lex-agentic-language** creates the structured interpretation request and validates exact evidence from the human text. A separate call reviews consequential proposals and corroboration. A delivered reply can disambiguate a reference without supplying human evidence. |
| Is this a recurring need? | **lex-agentic-memory** separates explicit observations, conflicts and tentative inferences. Two independent conversations can corroborate an inference. **lex-mesh** resolves typed preferences and keeps private working knowledge out of peer publication. |
| Which approach fits this person? | **lex-agentic-self** chooses from supported needs and work methods. **lex-coldstart** accounts for limited experience. **lex-agentic-affect** considers prior rewards and uncertainty. **lex-agentic-learning** joins attempts, checks and ratings. **lex-synapse** estimates benefit from attributed reports. |
| What should she produce? | **lex-agentic-executive** owns the objective, steps, criteria, draft, review, revision and withdrawal. A stated preference can change the method and requirements. A failed review permits a bounded replan. |
| When can work run? | **lex-tick** submits due steps to the Executive runner on idle ticks. **lex-agentic-homeostasis** reserves an expiring work slot and backs off on errors. **lex-extinction** checks agent and installation policy before and after inference, including temporary pauses. |
| Can she ask or share the result? | **lex-agentic-social** limits optional clarification to relevant uncertainty. **lex-agentic-integration** matches reviewed artifacts to current evidence and budgets whole items. Open text stays in quoted user data. |
| Was a prediction useful? | **lex-agentic-inference** compares forecasts recorded before the next question with actual follow-ups and a historical baseline. **lex-mind-growth** suspends repeated misses and can requalify a prediction on subsequent withheld trials. Withheld trials stay outside the live score. |
| Can I check a local source? | **legion-apollo** accepts an explicit digest-bound grant. **lex-knowledge** finds passages within that revision. **lex-apollo** ranks them for the goal. This path cannot open arbitrary files or publish a transcript. |

## Run against a configured model

The host supplies the human identity for GAIA. A local daemon can use its named
process user without a login. A network client cannot specify an owner in the
message. These settings control learning.

```yaml
gaia:
  learning:
    enabled: true
    understand_conversations: true
    prepare_on_idle: true
    pursue_goals: true
    ask_for_confirmation: false
```

GAIA calls public `Legion::LLM.chat` as the `gaia:mind` service for human
interpretation and independent review. Enable and start Legion LLM with an ordinary
eligible chat offering. GAIA asks for compact JSON in its system prompt and validates
the existing typed contract locally; malformed or out-of-contract text is refused.
The normal router selects the provider. Its routing, retry, audit and metering policies apply.
The selected provider can receive the person's words, relevant prior observations
and draft work. Audit records can include that content under the configured capture
policy. Set `gaia.learning.understand_conversations` to `false` to keep conversation
learning and goal work off the model while retaining the offline parser.

In this standalone example an eligible turn can make one interpretation call
and a second review call before answering. A running host with Learning
registered hands ordinary unlinked API turns to the local Learning runner.
See [conversation learning](../../README.md#conversation-learning-and-latency).
GAIA leaves normal eligible tools available. If Legion LLM is stopped or disabled, GAIA
uses the offline parser and leaves model work pending. A missing review cannot
approve a typed edit or a withdrawal.
The owner report distinguishes `interpreted`, `partial`, `offline` and `ineligible`.
An interpreted turn can yield zero facts.

A goal can produce a private draft, comparison, checklist or set of questions. It
cannot send a message, run generated code, grant permission or change an external
system. An idle heartbeat allows one work step. On a host with an eligible
MCP session, Executive can [ask for evidence](../../README.md#how-gaia-asks-legionio-for-evidence)
across several structured turns during drafting. This offline example uses
only the local evidence. Tick submits due work to
`Legion::Extensions::Agentic::Executive::Runners::Goals.advance` through LegionIO. The job rechecks the agent start
time, tick and input buffer before reserving a step through Memory. A reservation lasts
120 seconds, with up to six per five-minute window for a partnership context.
The first transaction reserves the step. Inference happens outside the write lock.
The second transaction checks policy, evidence and the reservation. An interrupted
reservation expires. An infrastructure failure backs off without grading a method.
If a goal reaches `blocked` after review failures, inspect it and use
`legion gaia feedback GOAL_ID retry` to request another attempt under the same budget.

`verified: true` on a pursuit means a separate model call reviewed the draft against
the plan and the code checked topical support and exact quotations. The checks can
reject a valid paraphrase or miss an on-topic error. They establish neither factual
correctness nor human benefit. Natural feedback needs a matching delivered artifact.
An owner can also inspect and grade an exact goal in the CLI.

A model-proposed deletion pauses use and rotates server-side conversation history.
Use `legion gaia keep CONCEPT_ID` for a held concept or `legion gaia feedback GOAL_ID kept`
for a held goal. Actual forgetting requires the corresponding owner command and
`--confirm`. Separate transcript files, client-supplied replay, backups and earlier
provider copies have their own lifecycles.

### More local checks

These optional host scripts use disposable synthetic identities and deterministic model
replies. Run them from the `LegionIO` development checkout that provides them.

| Command | Assertion |
| --- | --- |
| `bundle exec ruby scripts/gaia_initiative_smoke.rb` | Two agents and two people start with the same method. Reversing only prior helpfulness changes the next choice after a restart. |
| `bundle exec ruby scripts/gaia_conversation_smoke.rb` | Signed Spanish and French requests, project isolation, cancellation, failed review, revision, delivery and forgetting. |
| `bundle exec ruby scripts/gaia_conversation_smoke.rb --timer` | The real Tick actor works without manual heartbeats. Foreground access continues during planning. Paused and completed work stays quiet. |
| `bundle exec ruby scripts/gaia_owner_smoke.rb` | Owner controls, same-name isolation, confirmation and restart. |

### Check a local reference

An authorized local caller can attach a specific revision in memory and ask for relevant
passages. Use a digest from the approved revision. Supply the same optional `project:`
on all three operations. No excerpt goes to a provider or survives a restart.

GAIA selects grants for the current agent, person and project before ranking passages.
It passes `Legion::Extensions::Knowledge::Helpers::LocalReference.method(:matches)`
to `Legion::Extensions::Apollo::Helpers::ReferenceEvidence.reference_evidence`.
Both helpers run in memory. A revoked grant stops contributing immediately, even if
another project has approved the same document.

```ruby
grant = Legion::Gaia.approve_reference(identity: person, project: project, content: approved_text,
                                       sha256: approved_sha256, approved: true)
if grant[:approved]
  begin
    passages = Legion::Gaia.reference_evidence(identity: person, project: project, goal_id: goal_id)
  ensure
    Legion::Gaia.revoke_reference!(identity: person, project: project, document_id: grant.fetch(:document_id))
  end
end
```

## Offline decisions and technical outcomes

GAIA keeps two questions separate. What will this person care about next? Which method has
worked for this agent when investigating it? The first question uses choices, corrections
and patterns in direct human turns. The second uses independently checked technical results.

A release reviewer might repeatedly ask whether a prior worker can read a new record.
GAIA can set a goal to prepare that direction of the compatibility check. If replaying old
samples has been misleading, GAIA can prefer a contract comparison. Another reviewer may
need the reverse direction. Nothing about this preference changes permission to release.

## Try it without a provider

From the local `legion-gaia` directory run `bundle exec ruby examples/earned_individuality.rb`.
If Bundler installs dependencies under a project-specific path, the workers use
that same install directory. Each worker keeps a temporary home and ignores
Bundler configuration files.

The [proof](../earned_individuality.rb) uses the real installed development bundle,
including the CLI ingestion contract, goals, learner, heartbeat, private SQLite migrations and
Apollo Local. No goal or preferred method is injected into the learner. The historical fixtures
contain known outcomes. Each candidate method is scored against those outcomes. The held-out
field rename is evaluated only after the teaching processes exit.

Two agents start together against an empty SQLite database. They see the same two synthetic
people. Their historical samples have different defects.
A third agent repeats the first history under a different ID. A fourth reverses which person
said what. A fifth agent and a new person start cold. Every worker uses the same SQLite file.
The program compares goal IDs, observations, fingerprints and actual decisions before and
after restart. It also tries duplicate inputs and checks that quiet heartbeats do not create
additional evidence. The test fails on any mismatch. The comparison establishes repeatable
behavior on the supplied histories. It makes no claim about performance on unseen real users.

### Explore your own histories

Run `bundle exec ruby examples/earned_individuality.rb --interactive`. Each line starts a new
Ruby process. Stay in the same explorer to keep its disposable database. Use test labels and
synthetic messages. The output shows proposed guidance, which remains ungraded in this mode.

| Try this | What to inspect |
|---|---|
| `I prefer short answers.` then `For code reviews, I prefer detailed answers.` | A general default and a narrower exception. Compare “Review this patch.” with “Can we ship?” |
| `We keep breaking rollback on releases.` on two separate turns, then `/idle` | A prevention goal, the evidence count and a prepared first check |
| `Skip rollback this time.` then `Can we ship?` | A temporary exclusion expires after the turn |
| `Stop checking rollback for releases.` then more reports of the same problem | A standing veto keeps the goal inactive. An explicit “For releases, always check rollback first.” renews it. |
| `/person reader-b`, `/agent two`, `/mind` | Independent histories. Switch back with `/agent one` and `/person reader-a`. |
| `/resolve` or `/dismiss` | Mark the current goal resolved or withdraw it. A later `/idle` cannot keep working on the retired goal. |

For a less explicit lesson, enter the following in a fresh explorer. The human never states
a preferred style, creates a goal or supplies a score.

```text
Can we ship?
What about the sources?
/new
Can we ship?
What about the sources?
/new
Can we ship?
What about the sources?
/new
/idle
Can we ship?
What about the risks?
/mind
```

Three independent conversations support an inquiry about sources. The next release question
can use the preparation before the person asks for it. A contrary follow-up pauses that
forecast. Silence, an idle tick and the server returning a response are all neutral.

## Integrate a trusted local caller

Use the host’s authenticated ingress for external requests. These Ruby calls are for code
that already owns the verified human principal, the stable turn key and the check result.
The regular host starts Data Local, Apollo Local, GAIA and the extension scheduler. The
standalone example shows explicit startup and shutdown with isolated storage.

```ruby
# Inside a running local agent. Supply a server-authenticated subject here.
person = verified_principal.to_caller_hash.fetch(:requested_by).fetch(:principal_id)
turn = Legion::Gaia.observe_turn(
  identity: person, conversation_id: 'review-7', exchange_id: 'message-2',
  content: 'We keep missing the rollback check.', channel_id: :cli
)
raise turn[:reason].to_s unless turn[:observed]

choice = Legion::Gaia.decide(
  identity: person, task: 'release_review', options: %w[rollback upgrade],
  methods: %w[fixture_replay contract_diff]
)

# A trusted checker has tested its prediction against an independently known result.
# Use one immutable ID for a trial, including retries.
Legion::Gaia.record_method_outcome(
  identity: person, task: 'release_review', focus: 'rollback',
  method: 'fixture_replay', success: prediction_matched_actual,
  evidence_id: verified_trial_id, source: 'verified', verified: true
)

report = Legion::Gaia.mind_report(identity: person)
```

A caller must handle `status: :abstained` and an absent method. An unavailable or unsupported
option is never an instruction to execute it. Only submit a boolean measurement to
`Legion::Gaia.record_method_outcome`. A useful check can correctly predict a release failure. Use a real
verification outcome, independent of whether the person likes the answer. The method
catalog is in [Preparation](../../lib/legion/gaia/mind/preparation.rb). Codes identify bounded
strategies, never arbitrary runner or shell names.

Use the optional `project:` argument consistently for verified in-process project context.
Per-project agenda, choices, method scores, preparations and forecasts stay within that
project. Unqualified communication settings act as defaults. A project can override them.
Project-only statements without a trusted project have no lasting effect. HTTP callers
cannot assert a project or choose an owner by supplying a body field.

## How a goal earns influence

1. The offline [Language](https://github.com/LegionIO/lex-agentic-language) parser recognizes
   a small set of English work contexts and concerns. It accepts short direct text. A recognized heading
   above pasted material may identify the task. Body text, quotes and tool output cannot
   establish a preference. Uncertain extraction abstains. The system never builds a running
   model of a person’s private life from arbitrary text.
2. [Experience](../../lib/legion/gaia/mind/experience.rb) applies the effective setting for the
   current task and scope. A deliberate instruction takes effect immediately. A temporary
   exception lasts one turn. [FollowUp](../../lib/legion/gaia/mind/follow_up.rb) pairs only
   adjacent observations in the same thread, within one hour by default. Inference sets
   the deadline. GAIA applies the earlier of the original deadline and the current one.
   By default, a forecast needs three independent matching conversations among the last
   four, including the most recent two. See [Changing learning policy](../../README.md#changing-learning-policy)
   for working windows, evidence thresholds and live pauses.
3. [Agenda](../../lib/legion/gaia/mind/agenda.rb) asks the executive to propose, rank and revise
   goals. Repeated friction can produce a prevention goal. Two independent choices can
   qualify preparation if the learner has a clear winner. Repeated technical misses can
   produce a practice goal. A standing stop survives history compaction. Equal evidence may
   leave the agent undecided.
4. Executive handles at most one pending preparation per idle wake-up. It assembles a question, a first
   check and a summary of method evidence. New evidence invalidates stale preparation.
   This default operation is local. It cannot send a notification, run a command, build an
   extension or grant itself permission. A trusted consumer decides whether to run the check.
5. [Guidance](../../lib/legion/gaia/mind/guidance.rb) separates validated directives from untrusted
   open context. The provider request preserves the caller’s rules. The LLM adapter drops
   guidance that cannot fit. Only a returned or acknowledged response with actual applied
   IDs can receive a grade. A generic reaction does not cancel a standing priority.
6. Inspect `decision.reasons`, `goals`, `preparations`, `anticipations`, `capability` and
   `vetoes` in the owner’s report. A recorded goal, a prepared check, an executed check and a
   verified improvement are distinct events. The live Self session updates from measured
   human ticks. Its anomaly score never grants authority.

## Storage and lifecycle

- Supply a durable non-default `gaia.agent_id` or `agent.id`. An explicit
  `Legion::Gaia.boot(agent_id: ...)` takes precedence. With no configured ID, the installation
  receives a persistent UUID in its local database. Reusing that database and ID resumes
  the same agent. Give independent agents different IDs when sharing a database. Use one
  active writer per agent for the whole runtime. Stop a running agent before changing IDs.
- The [store](../../lib/legion/gaia/mind/store.rb) uses local SQLite transactions for the
  relationship snapshot and replay keys. It retains typed facts, opaque keys and bounded
  histories. It does not save the original prompt in the learning snapshot. Observation
  digests accumulate so a retry after restart cannot teach the original event again.
  Goal and preference data survive a normal restart. An interrupted queued tick may need
  a new measurement. The raw text of a user request still belongs to the serving client
  and its configured inference policy.
- Apollo Local owns agent-scoped bonds, response journals, calibration and lifecycle
  barriers. By default the journal keeps the latest 128 ordinary receipts, the latest
  128 explicit corrections and interrupted claims. Set `gaia.learning.attribution` to
  change the working limits. Interrupted claims stay protected. After receipt eviction, it retains owner-scoped
  digests until erasure to detect reused identifiers and reject duplicate feedback.
  A missing or ambiguous reference is never assigned to the last response. Private tracker rows are
  excluded from general retrieval, embedding and promotion.
- Starting without required storage leaves private learning unavailable. A malformed
  pending snapshot is retained and taken out of idle scheduling so another relationship
  can make progress. Check `Legion::Gaia.status[:learning_ready]` and the owner’s report.
- `gaia.learning.enabled: false` pauses personal learning. `prepare_on_idle: false` leaves
  observations active but disables quiet preparation. Both are startup settings.
- A former installation’s unscoped history is not silently assigned to a new owner.
  Existing revocation barriers are honored. Relationship termination requires explicit
  owner confirmation, blocks future writes and reports each local eraser’s result.
  Backups, direct database readers and previously externalized data are outside that guarantee.

The “Test a GAIA partnership” section of the sibling `LegionIO/README.md` covers live
authentication, inspecting the agenda and submitting feedback. Use the local copies
for this development version.
