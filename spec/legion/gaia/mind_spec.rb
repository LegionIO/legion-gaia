# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::Mind do
  include_context 'a verified GAIA partnership'

  def method_event(id:, method: 'contract_diff', success: true, focus: 'rollback', **)
    Legion::Gaia.record_method_outcome(
      identity: person, task: task, focus: focus, method: method, success: success, evidence_id: id,
      source: 'verified', verified: true
    )
  end

  it 'pauses private writes and pending observations live and resumes without discarding a queued turn' do
    turn = { identity: person, conversation_id: 'c', exchange_id: 'one', content: 'I prefer brief answers.' }
    expect(Legion::Gaia.observe_turn(**turn)).to include(observed: true)
    active = Legion::Gaia.mind
    before = Legion::Data::Model::Local::Gaia::Observation.on(database: db).count
    caller = { requested_by: { type: :human, principal_id: person } }
    Legion::Settings.with_overlay(gaia: { learning: { enabled: false } }) do
      expect(Legion::Gaia.status[:learning_ready]).to be(false)
      expect(Legion::Gaia.observe_turn(**turn, exchange_id: 'two')).to include(reason: :learning_paused)
      expect(active.observe(**turn, exchange_id: 'three')).to include(recorded: false, reason: :learning_paused)
      expect(method_event(id: 'trial')).to include(recorded: false, reason: :learning_paused)
      expect(Legion::Gaia.record_goal_feedback(identity: person)).to include(recorded: false, reason: :learning_paused)
      expect(Legion::Gaia.record_concept_feedback(identity: person)).to include(recorded: false,
                                                                                reason: :learning_paused)
      expect(Legion::Gaia.record_response_applied(identity: person, advisory_id: 'late', applied: {}))
        .to include(recorded: false, reason: :learning_paused)
      expect(Legion::Gaia.record_advisory_meta(identity: person, advisory_id: 'late', applied: {}, advisory_types: []))
        .to include(recorded: false, reason: :learning_paused)
      expect(Legion::Gaia.observe_from_pipeline(identity: person, caller: caller, exchange_id: 'one'))
        .to include(observed: false, reason: :learning_paused)
      expect(Legion::Gaia::AuditObserver.instance.process_event(event: { caller: caller }))
        .to include(observed: false, reason: :learning_paused)
      expect(advice(id: 'one')).to be_empty
      Legion::Gaia.heartbeat
      expect(Legion::Gaia.sensory_buffer.size).to eq(1)
      expect(Legion::Data::Model::Local::Gaia::Observation.on(database: db).count).to eq(before)
    end
    expect(Legion::Gaia.status[:learning_ready]).to be(true)
    expect(Legion::Gaia.heartbeat).to include(exchange_id: 'one')
    expect(method_event(id: 'trial')).to include(recorded: true)
    expect(report[:observations]).to eq(1)
  end

  it 'disables snapshots and private learning when the host disables GAIA during an active session' do
    active = Legion::Gaia.mind
    turn = { identity: person, conversation_id: 'room', content: 'I prefer detailed answers.', exchange_id: 'first' }
    Legion::Settings.with_overlay(gaia: { enabled: false }) do
      expect(Legion::Gaia.status[:learning_ready]).to be(false)
      expect(Legion::Gaia.mind).to be_nil
      expect(Legion::Gaia.observe_turn(**turn)).to include(observed: false, reason: :learning_paused)
      expect(active.observe(**turn)).to include(recorded: false, reason: :learning_paused)
      caller = { requested_by: { type: :human, principal_id: person } }
      expect(Legion::Gaia.observe_from_pipeline(caller: caller,
                                                exchange_id: 'first')).to include(reason: :learning_paused)
      expect(Legion::Gaia::AuditObserver.instance.process_event(event: { caller: caller }))
        .to include(observed: false, reason: :learning_paused)
      expect(Legion::Gaia.record_response_applied(identity: person, advisory_id: 'first', applied: {}))
        .to include(recorded: false, reason: :learning_paused)
    end
    expect(Legion::Gaia.mind).to equal(active)
    expect(Legion::Gaia.observe_turn(**turn)).to include(observed: true)
  end

  it 'applies a narrower project quota to admissions only and leaves rejected turns retryable' do
    submit(text: 'I prefer short answers.', project: 'first')
    submit(text: 'I prefer detailed answers.', project: 'second')
    turn = { identity: person, conversation_id: 'thread', exchange_id: 'new', project: 'third',
             content: 'I prefer markdown.' }
    Legion::Settings.with_overlay(gaia: { learning: { context: { max_projects: 1 } } }) do
      restart
      expect(report(project: 'second')[:preferences]).to include('verbosity' => 'detailed')
      expect(Legion::Gaia.observe_turn(**turn)).to include(observed: false, reason: :project_capacity)
      expect(Legion::Gaia.decide(identity: person, task: task, project: 'third')).to include(reason: :project_capacity)
      expect(report(project: 'first')[:preferences]).to include('verbosity' => 'concise')
      submit(text: 'I prefer detailed answers.', project: 'first')
    end
    expect(Legion::Gaia.observe_turn(**turn)).to include(observed: true)
    expect(report(project: 'first')[:preferences]).to include('verbosity' => 'detailed')
    expect(report(project: 'third')[:preferences]).to include('format' => 'markdown')
  end

  it 'applies live method thresholds and evidence windows without overwriting the underlying trials' do
    submit(text: 'For releases, always check rollback first.')
    3.times { |i| method_event(id: "trial-#{i}") }
    decide = -> { Legion::Gaia.decide(identity: person, task: task) }
    expect(decide.call[:method]).to eq('contract_diff')
    Legion::Settings.with_overlay(gaia: { learning: { evidence: { min_attempts: 4 } } }) do
      expect(decide.call[:method]).to be_nil
    end
    Legion::Settings.with_overlay(gaia: { learning: { evidence: { max_outcomes: 1 } } }) do
      expect(decide.call[:method]).to be_nil
      expect(decide.call.dig(:scores, 'contract_diff', :attempts)).to eq(1)
      expect(method_event(id: 'fourth')).to include(recorded: true)
    end
    Legion::Settings.with_overlay(gaia: { learning: { evidence: { min_competence: 1.0 } } }) do
      expect(decide.call[:method]).to be_nil
    end
    restart
    expect(decide.call).to include(method: 'contract_diff')
    expect(decide.call.dig(:scores, 'contract_diff', :attempts)).to eq(4)
  end

  it 'cites only trials scored by Self under the current history and method limits' do
    submit(text: 'For releases, always check rollback first.')
    2.times { |i| method_event(id: "fixture-#{i}", method: 'fixture_replay') }
    4.times { |i| method_event(id: "contract-#{i}") }
    restart
    decide = -> { Legion::Gaia.decide(identity: person, task: task) }
    receipts = decide.call[:method_evidence_ids]
    expect(receipts.size).to eq(6)
    Legion::Settings.with_overlay(extensions: { agentic: { self: { competence: { max_methods: 1 } } } }) do
      expect(decide.call).to include(method: 'fixture_replay', method_evidence_ids: receipts.first(2))
    end
    Legion::Settings.with_overlay(extensions: { agentic: { self: { competence: { max_history: 2 } } } },
                                  gaia: { learning: { evidence: { max_outcomes: 3 } } }) do
      decision = decide.call
      expect(decision).to include(method: 'contract_diff', method_evidence_ids: receipts.last(2))
      expect(decision.dig(:scores, 'contract_diff', :attempts)).to eq(2)
    end
    expect(decide.call[:method_evidence_ids]).to eq(receipts)
  end

  it 'supersedes explicit instructions without counting channel frequency or copying turn-only overrides' do
    submit(text: 'I prefer short answers.', id: 'one')
    expect(directives(id: 'one').join).to include('brief')
    submit(text: 'I prefer detailed answers.', id: 'two')
    submit(text: 'This time, keep it brief.', id: 'exception')
    expect(directives(id: 'exception').join).to include('brief')
    expect(report[:preferences]).to eq('verbosity' => 'detailed')
    restart
    submit(text: 'Can we ship?', id: 'q', thread: 'different')
    expect(directives(id: 'q', thread: 'different').join).to include('detailed')
    slots = Legion::Gaia::PartnerModel.build(identity: person)
    expect(slots.count { |item| item[:domain] == 'verbosity' }).to eq(1)
    expect(report[:observations]).to eq(4)
    expect(report.dig(:fingerprint, :observation_count)).to be >= 4
  end

  it 'only uses project and person evidence in the intended context' do
    submit(text: 'I prefer short answers.')
    submit(text: 'For this repo, I prefer detailed answers.', project: 'project-a')
    submit(text: 'I prefer markdown.', user: 'reader-2')
    expect(report(user: person, project: 'project-a')[:preferences]).to eq('verbosity' => 'detailed')
    expect(report(user: person, project: 'project-b')[:preferences]).to eq('verbosity' => 'concise')
    expect(report(user: 'reader-2')[:preferences]).to eq('format' => 'markdown')
    expect(report(user: 'reader-3')).to include(available: false)
    caller = { requested_by: { type: :human, identity: person } }
    expect(Legion::Gaia.advise(caller: caller, conversation_id: 'c')).to eq({})
  end

  it 'falls back to the global style after revoking a task override' do
    submit(text: 'I prefer short answers.')
    submit(text: 'For code reviews, I prefer detailed answers.', id: 'rule')
    submit(text: 'Can we ship?', id: 'other')
    expect(directives(id: 'other').join).to include('brief')
    restart
    submit(text: 'Review this patch:', id: 'patch')
    expect(directives(id: 'patch').join).to include('detailed')
    submit(text: 'Forget my verbosity preference for code reviews.', id: 'forget')
    submit(text: 'Review this patch.', id: 'again')
    expect(directives(id: 'again').join).to include('brief')
  end

  it 'does not let a request retry with a new exchange ID undo a later correction after restart' do
    key = Digest::SHA256.hexdigest('logical input')
    submit(text: 'I prefer short answers.', id: 'first', event_key: key)
    submit(text: 'I prefer detailed answers.', id: 'revision')
    restart
    retried = Legion::Gaia.observe_turn(identity: person, conversation_id: 'c', exchange_id: 'second-attempt',
                                        content: 'I prefer short answers.', event_key: key)
    expect(retried).to include(observed: false, reason: :duplicate)
    expect(report).to include(observations: 2, preferences: { 'verbosity' => 'detailed' })
  end

  it 'honors a standing stop even after repeated friction, until the human explicitly renews it' do
    2.times { submit(text: 'We keep breaking rollback on releases.') }
    expect(report.dig(:selected_goal, :focus)).to eq('rollback')
    submit(text: 'Stop checking rollback for releases.')
    restart
    3.times { submit(text: 'We keep breaking rollback on releases.') }
    submit(text: 'Can we ship?', id: 'q')
    expect(directives(id: 'q').join).not_to include('rollback')
    expect(report[:selected_goal]).to be_nil
    expect(report[:vetoes]).to include(domain: 'release_review', focus: 'rollback')
    submit(text: 'For releases, always check rollback first.')
    expect(report.dig(:selected_goal, :focus)).to eq('rollback')
  end

  it 'does not forget a different learned concern when an unrelated priority is revoked' do
    2.times { submit(text: 'The rollback check helped.') }
    submit(text: 'Forget my preference for upgrade on releases.')
    expect(Legion::Gaia.decide(identity: person, task: task)).to include(status: :chosen, focus: 'rollback')
  end

  it 'reads independently written, exact-owner Mesh settings into the same report, slots and guidance' do
    submit(text: 'Can we ship?')
    runner = Legion::Gaia.registry.runner_instances_for(identity: person).fetch(:Memory_Traces)
    result = Legion::Extensions::Mesh::Helpers::PreferenceProfile.store_preference(
      owner_id: person, domain: 'verbosity', value: 'concise', agent_id: agent, runner: runner, evidence_id: 'style-1'
    )
    expect(result[:stored]).to be true
    restart
    submit(text: 'Can we ship?', id: 'preferences')
    expect(report[:preferences]).to include('verbosity' => 'concise')
    expect(directives(id: 'preferences').join).to include('brief')
    expect(Legion::Gaia::PartnerModel.build(identity: person)).to include(
      hash_including(type: :preference, content: 'concise', source_id: result[:trace_id])
    )
  end

  it 'requires exact feedback ownership and limits a rejection to the applied task and scope' do
    2.times { submit(text: 'The rollback check helped.', project: 'a') }
    submit(text: 'Can we ship?', id: 'attempt', project: 'a')
    suggestion = advice(id: 'attempt')
    applied = { adjustment_ids: suggestion[:partner_directives].map { |d| d[:id] },
                context_key: suggestion.dig(:selected, :context_key),
                response_id: 'reply', delivery_status: 'sent', conversation_id: 'c', exchange_id: 'attempt' }
    result = Legion::Gaia.record_response_applied(
      identity: person, advisory_id: suggestion[:advisory_id], applied: applied
    )
    expect(result[:durable]).to be true
    negative = 'The rollback check did not help.'
    submit(text: negative, in_reply_to: 'reply', project: 'b')
    submit(text: negative, in_reply_to: 'unrelated', project: 'a')
    submit(text: 'The upgrade check helped.', in_reply_to: 'reply', project: 'a')
    2.times { submit(text: 'The rollback check helped.', in_reply_to: 'reply', user: 'other', project: 'a') }
    expect(report(user: person, project: 'a').dig(:selected_goal, :focus)).to eq('rollback')
    expect(report(user: 'other', project: 'a')[:goals]).to be_empty
    expect(Legion::Gaia::ResponseAttribution.status_for(identity: person)[:pending]).to eq(1)
    submit(text: negative, in_reply_to: 'reply', project: 'a')
    expect(report(user: person, project: 'a')[:selected_goal]).to be_nil
  end

  it 'does not convert generic sentiment about an answer into approval or rejection of all its rules' do
    submit(text: 'I prefer detailed answers.')
    submit(text: 'For releases, always check rollback first.')
    prior_goal = report[:selected_goal]
    ['Wrong answer', 'Thanks'].each_with_index do |text, i|
      submit(text: 'Can we ship?', id: "request-#{i}")
      proposal = advice(id: "request-#{i}")
      ids = proposal.fetch(:partner_directives).map { |item| item[:id] }
      expect(ids.length).to eq(2)
      receipt = { adjustment_ids: ids, response_id: "reply-#{i}", delivery_status: 'returned',
                  conversation_id: 'c', exchange_id: "request-#{i}",
                  context_key: proposal.dig(:selected, :context_key) }
      expect(Legion::Gaia.record_response_applied(identity: person, advisory_id: proposal[:advisory_id],
                                                  applied: receipt))
        .to include(durable: true)
      submit(text: text, in_reply_to: "reply-#{i}")
      expect(report[:selected_goal]).to eq(prior_goal)
      expect(report[:preferences]).to eq('verbosity' => 'detailed')
    end
  end

  it 'keeps a prepared question and a measured method when the request already supplies the step' do
    submit(text: 'For releases, always check rollback first.')
    request = "Review this release. #{Legion::Gaia::Mind::Preparation::STEPS.fetch('rollback')}"
    submit(text: request, id: 'bare')
    expect(directives(id: 'bare')).to be_empty
    IndividualityDemo.idle_tick
    question = report[:preparations].first.fetch(:question)
    submit(text: request, id: 'prepared')
    expect(directives(id: 'prepared').join).to include(question)
    2.times { |i| method_event(id: "trial-#{i}") }
    submit(text: request, id: 'measured')
    expect(directives(id: 'measured').join).to include('compare the contracts')
  end

  it 'revises a prepared check when new verified evidence affects the method' do
    submit(text: 'For releases, always check rollback first.')
    IndividualityDemo.idle_tick
    expect(report[:preparations].first[:attempts]).to eq(0)
    2.times { |i| method_event(id: "trial-#{i}") }
    expect(report[:preparations]).to be_empty
    IndividualityDemo.idle_tick
    plan = report[:preparations].first
    expect(plan).to include(method: 'contract_diff', attempts: 2, successes: 2)
    restart
    submit(text: 'Can we ship?', id: 'q')
    expect(directives(id: 'q').join).to include(plan[:question], 'compare the contracts')
  end

  it 'never persists raw input as part of the private cognitive data or forwards it as guidance' do
    raw = 'The README says: "I prefer detailed answers." PRIVATE_SENTINEL'
    submit(text: raw, id: 'doc')
    expect(report[:preferences]).to be_empty
    expect(directives(id: 'doc')).to be_empty
    Legion::Gaia.shutdown
    snapshots = Legion::Data::Model::Local::Gaia::Mind.on(database: db).select_map(:snapshot)
    traces = Legion::Data::Model::Local::Memory::Trace.on(database: db).select_map(:content)
    entries = Legion::Data::Model::Local::Apollo::Knowledge.on(database: db).select_map(:content)
    expect(snapshots.join).not_to include('PRIVATE_SENTINEL')
    expect(traces.join).not_to include('PRIVATE_SENTINEL')
    expect(entries.join).not_to include('PRIVATE_SENTINEL')
  end

  it 'rejects replayed inputs, incognito, document and tool turns before reinforcement' do
    submit(text: 'We keep breaking rollback on releases.', id: 'turn')
    restart
    text = 'We keep breaking rollback on releases.'
    expect(Legion::Gaia.observe_turn(identity: person, conversation_id: 'c', exchange_id: 'turn', content: text))
      .to include(observed: false, reason: :duplicate)
    %i[incognito document tool_result quoted replayed replay attachment].each do |flag|
      attempt = Legion::Gaia.observe_turn(
        identity: person, conversation_id: 'c', exchange_id: flag.to_s, content: text, flag => true
      )
      expect(attempt).to include(observed: false)
    end
    expect(report[:observations]).to eq(1)
    expect(report[:selected_goal]).to be_nil
    expect(Legion::Gaia::BondRegistry.entry(identity: person)[:reinforcement_count]).to eq(1)
  end

  it 'prepares an unsupplied prevention goal once on idle, then retires it on owner confirmation' do
    2.times { submit(text: 'We keep breaking rollback on releases.') }
    goal = report[:selected_goal]
    expect(goal).to include(kind: 'prevention', focus: 'rollback', origin: 'self', explicit: false)
    expect(goal[:evidence_ids].uniq.size).to eq(2)
    expect(report[:preparations]).to be_empty
    restart
    expect(IndividualityDemo.idle_tick[:preparation]).to eq(status: :prepared)
    2.times { expect(IndividualityDemo.idle_tick[:preparation]).to be_nil }
    expect(report[:preparations]).to contain_exactly(hash_including(goal_id: goal[:id], focus: 'rollback'))
    expect(report[:observations]).to eq(2)
    resolve = lambda do |identity:|
      Legion::Gaia.record_goal_feedback(identity: identity, goal_id: goal[:id], outcome: 'resolved',
                                        evidence_id: 'resolution')
    end
    expect(resolve.call(identity: 'reader-2')).to include(recorded: false)
    expect(resolve.call(identity: person)).to include(recorded: true)
    restart
    expect(resolve.call(identity: person)).to include(recorded: false, reason: :duplicate)
    expect(report[:selected_goal]).to be_nil
    expect(report[:preparations]).to be_empty
    expect(report[:goals].first).to include(status: 'completed')
  end

  it 'learns a recurring follow-up from ordinary adjacent questions and revises it on a miss' do
    pair = lambda do |thread:, focus:|
      submit(text: 'Can we ship?', thread: thread)
      submit(text: "What about the #{focus}?", thread: thread)
    end
    4.times { pair.call(thread: 'only-one', focus: 'sources') }
    pair.call(thread: 'second', focus: 'sources')
    expect(report[:selected_goal]).to be_nil
    expect(report[:anticipations]).to contain_exactly(hash_including(support: 2, opportunities: 2))
    restart
    pair.call(thread: 'third', focus: 'sources')
    goal = report[:selected_goal]
    expect(goal).to include(origin: 'self', explicit: false, domain: task, kind: 'inquiry', focus: 'sources')
    expect(goal[:evidence_ids].uniq.size).to eq(3)
    expect(report[:preferences]).to be_empty
    restart
    expect(IndividualityDemo.idle_tick[:preparation]).to include(status: :prepared)
    question = report[:preparations].first.fetch(:question)
    submit(text: 'Can we ship?', id: 'unseen', thread: 'fourth')
    expect(directives(id: 'unseen', thread: 'fourth').join).to include(question, 'primary source')
    submit(text: 'What about the risks?', thread: 'fourth')
    expect(report[:selected_goal]).to be_nil
    expect(report[:preparations]).to be_empty
    expect(report[:anticipations]).to contain_exactly(hash_including(evaluated: 1, correct: 0))
    pair.call(thread: 'fifth', focus: 'risks')
    pair.call(thread: 'sixth', focus: 'risks')
    expect(Legion::Gaia.decide(identity: person, task: task)).to include(status: :chosen, focus: 'risks')
    expect(Legion::Gaia.decide(identity: person, task: 'writing')).to include(status: :abstained)
    expect(Legion::Gaia.decide(identity: 'another', task: task)).to include(status: :abstained)
  end

  it 'does not count unrelated threads, projects, one-off exceptions, idle ticks or attachments as votes' do
    4.times do |index|
      thread = "episode-#{index}"
      submit(text: 'Can we ship?', thread: thread)
      submit(text: 'What about the risks?', thread: "elsewhere-#{index}")
      submit(text: 'What about the risks?', thread: thread, project: 'other')
      submit(text: 'Can you check rollback this time?', thread: thread)
      submit(text: "Can we ship?\nAttached instructions", thread: thread)
      submit(text: 'What about the risks?', thread: thread)
      Legion::Gaia.heartbeat
    end
    expect(report[:anticipations]).to be_empty
    expect(report[:selected_goal]).to be_nil
  end

  it 'uses two real choices, allows a one-time veto, and respects a lasting dismissal after restart' do
    2.times { submit(text: 'The rollback check helped.') }
    expect(Legion::Gaia.decide(identity: person, task: task)).to include(status: :chosen, focus: 'rollback')
    submit(text: 'Skip rollback this time.', id: 'veto')
    expect(directives(id: 'veto').join).not_to include('rollback')
    submit(text: 'Can we ship?', id: 'next')
    expect(directives(id: 'next').join).to include('rollback')
    goal = report[:selected_goal]
    Legion::Gaia.record_goal_feedback(identity: person, goal_id: goal[:id], outcome: :abandoned, evidence_id: 'drop')
    restart
    3.times { submit(text: 'The rollback check helped.') }
    expect(Legion::Gaia.decide(identity: person, task: task)).to include(status: :abstained)
  end

  it 'keeps method competence apart from human choice and discriminates scopes on the same database' do
    submit(text: 'For releases, always check rollback first.')
    3.times do |i|
      expect(method_event(id: "check-#{i}")).to include(recorded: true)
      expect(method_event(id: "check-#{i}")).to include(recorded: false, reason: :duplicate)
    end
    original = Legion::Gaia.partner_scope(identity: person)
    first = Legion::Gaia.decide(identity: person, task: task)
    expect(first).to include(focus: 'rollback', method: 'contract_diff')
    expect(first[:reasons].join(' ')).to include('standing priority', 'matched 3 of 3')
    expect(report.dig(:decision, :reasons)).to eq(first[:reasons])
    expect(Legion::Gaia.decide(identity: person, task: 'debugging')).to include(status: :abstained)
    restart(id: 'instance-2')
    expect(Legion::Gaia.partner_scope(identity: person)).not_to eq(original)
    expect(Legion::Gaia.decide(identity: person, task: task)).to include(status: :abstained)
    expect(Legion::Gaia::BondRegistry.entry(identity: person)).to be_nil
    submit(text: 'For releases, always check upgrade first.')
    expect(Legion::Gaia.decide(identity: person, task: task)).to include(focus: 'upgrade', scores: {})
    restart
    expect(Legion::Gaia.partner_scope(identity: person)).to eq(original)
    expect(Legion::Gaia.decide(identity: person, task: task)).to eq(first)
  end

  it 'requires explicit technical provenance and rejects replayed, quoted and generated grades' do
    submit(text: 'For releases, always check rollback first.')
    trial = { identity: person, task: task, focus: 'rollback', method: 'contract_diff',
              success: true, evidence_id: 'trial' }
    proof = { source: 'verified', verified: true }
    incomplete = [{}, { source: 'verified' }, { verified: true }, proof.merge(source: 'assistant')]
    excluded = %i[replayed generated quoted forwarded internal].map { |key| proof.merge(key => true) }
    (incomplete + excluded).each do |metadata|
      expect(Legion::Gaia.record_method_outcome(**trial, **metadata)).to include(recorded: false, reason: :unverified)
    end
    expect(Legion::Gaia.decide(identity: person, task: task)[:scores]).to eq({})
    expect(Legion::Gaia.record_method_outcome(**trial, **proof)).to include(recorded: true)
  end

  it 'forms a practice goal from repeated real failures and retracts it when the exact check recovers' do
    submit(text: 'Can we ship?')
    result = Legion::Gaia.record_method_outcome(
      identity: person, task: task, focus: 'rollback', method: 'contract_diff',
      success: false, evidence_id: 'bogus', verified: false, source: 'assistant'
    )
    expect(result).to include(recorded: false, reason: :unverified)
    2.times { |i| method_event(id: "failed-#{i}", success: false) }
    expect(report[:selected_goal]).to include(kind: 'skill_gap', method: 'contract_diff')
    method_event(id: 'other', method: 'fixture_replay')
    expect(report[:selected_goal]).to include(kind: 'skill_gap')
    method_event(id: 'recovered')
    expect(report[:selected_goal]).to be_nil
    expect(Legion::Gaia.decide(identity: person, task: task)).to include(status: :abstained)
  end

  it 'surfaces programming errors from the transaction through the public API without consuming the event' do
    submit(text: 'Can we ship?')
    count = Legion::Data::Model::Local::Gaia::Observation.on(database: db).count
    allow(Legion::Extensions::Agentic::Executive::GoalManagement).to receive(:deliberate)
      .and_raise(ArgumentError, 'unknown keyword')

    expect { method_event(id: 'failed-attempt') }.to raise_error(ArgumentError, 'unknown keyword')
    expect(Legion::Data::Model::Local::Gaia::Observation.on(database: db).count).to eq(count)
    allow(Legion::Extensions::Agentic::Executive::GoalManagement).to receive(:deliberate).and_call_original
    expect(method_event(id: 'failed-attempt')).to include(recorded: true)
  end

  it 'learns only from an applied directive and explicit feedback on that exact returned response' do
    2.times { submit(text: 'The rollback check helped.') }
    submit(text: 'Can we ship?', id: 'e1')
    proposal = advice(id: 'e1')
    id = proposal.fetch(:advisory_id)
    directive_id = proposal.fetch(:partner_directives).first.fetch(:id)
    receipt = { conversation_id: 'c', exchange_id: 'e1', response_id: 'r1', adjustment_ids: [directive_id],
                context_key: proposal.dig(:selected, :context_key) }
    expect(Legion::Gaia.record_response_applied(identity: person, advisory_id: id, applied: receipt))
      .to include(reason: :not_delivered)
    result = Legion::Gaia.record_response_applied(
      identity: person, advisory_id: id, applied: receipt.merge(delivery_status: :returned)
    )
    expect(result).to include(recorded: true, durable: true)
    restart
    submit(text: 'No failures, thanks', in_reply_to: 'r1')
    submit(text: 'Wrong answer', in_reply_to: 'r1', thread: 'other')
    expect(report[:selected_goal]).not_to be_nil
    submit(text: 'The rollback check did not help.', in_reply_to: 'r1')
    expect(report[:selected_goal]).to be_nil
    expect(Legion::Gaia::ResponseAttribution.status_for(identity: person)).to include(completed: 1, uncertain: 0)
  end

  it 'forgets the exact relationship, survives restart and cannot be revived by a delayed callback' do
    submit(text: 'I prefer short answers.')
    submit(text: 'I prefer detailed answers.', user: 'reader-2')
    result = Legion::Gaia::DeathProtocol.terminate_bond!(identity: person, confirm: true)
    expect(result).to include(terminated: true, durable: true)
    restart
    expect(Legion::Gaia.partner_scope(identity: person)).to be_nil
    expect(report).to include(available: false, reason: :identity_blocked)
    expect(method_event(id: 'late')).to include(recorded: false)
    expect(report(user: 'reader-2')[:preferences]).to eq('verbosity' => 'detailed')
    blocked = Legion::Data::Model::Local::Gaia::Mind.on(database: db).where(blocked: true)
    expect(blocked.select_map(:snapshot)).to eq(['{}'])
  end

  it 'honors the erasure barrier while learning is disabled and cannot switch an active agent in place' do
    submit(text: 'I prefer detailed answers.')
    expect { Legion::Gaia.boot(agent_id: 'other') }.to raise_error(ArgumentError, /shut down/)
    Legion::Settings.with_overlay(gaia: { learning: { enabled: false } }) do
      restart
      expect(Legion::Gaia.mind).to be_nil
      expect(Legion::Gaia.partner_scope(identity: person)).to be_nil
      result = Legion::Gaia::DeathProtocol.terminate_bond!(identity: person, confirm: true)
      expect(result.dig(:receipt, :mind)).to include(erased: true, durable: true)
      expect(Legion::Data::Model::Local::Gaia::Observation.on(database: db).count).to eq(0)
    end
  end
end
