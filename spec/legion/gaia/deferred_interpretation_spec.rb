# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::Mind::DeferredInterpretation do
  include_context 'a verified GAIA partnership'

  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: agent) }
  let(:neutral) { { domain: 'general', preferences: [], signals: [], concepts: [], relevant_ids: [], cues: [] } }
  let(:examples) do
    path = File.expand_path('../../../examples/conversations/rehearsal.json', __dir__)
    Legion::JSON.load(File.read(path)).fetch(:turns)
  end

  def admit(id:, text: 'Show outstanding tasks.', project: nil, thread: id, **metadata)
    mind = Legion::Gaia.mind
    scope = { identity: person, conversation_id: thread, exchange_id: "ex-#{id}", project: project }
    frame = Legion::Gaia::InputFrame.new(content: text, principal_id: person, channel_id: :api,
                                         metadata: { source_type: :human_direct, project: project })
    view = mind.prepare_turn(frame: frame, identity: person, conversation: thread, exchange: scope[:exchange_id])
    policy = Legion::Extensions::Extinction::Containment.status(agent_id: agent).fetch(:revision)
    proof = view.slice(:revision, :conversation).merge(policy: policy)
    receipt = mind.observe(**scope, content: text, event_key: Digest::SHA256.hexdigest(id),
                                    interpretation: proof.merge(status: :queued), **metadata)
    expect(receipt).to include(recorded: true, interpreted: false)
    { scope: scope, input: receipt, reader: view[:reader], proof: proof }
  end

  def current?(job, mind: Legion::Gaia.mind, **)
    mind.interpretation_current?(identity: person, input: job[:input])
  end

  def apply(job, turn: neutral, mind: Legion::Gaia.mind, **edits)
    result = job[:proof].merge(status: :interpreted, turn: turn, **edits)
    mind.apply_interpretation(**job[:scope], input: job[:input], interpretation: result)
  end

  def reviewed(job, fixture, **)
    reader = job.fetch(:reader)
    expect(reader.request).to be_a(Hash)
    reader.interpret(result: { success: true, data: fixture[:interpretation] })
    checks = reader.review_request.fetch(:input).fetch(:candidates).map do |candidate|
      match = fixture[:checks].find do |row|
        row.values_at(:group, :proposal) == candidate.values_at(:group, :proposal)
      end
      { ref: candidate[:ref], supported: match && match[:supported] }
    end
    reader.reviewed(result: { success: true, data: { checks: checks } })
  end

  def independent_turn(job, topic, **)
    turn = reviewed(job, examples.fetch(:pattern))
    turn.merge(concepts: [turn[:concepts].first.merge(topic: topic)])
  end

  def immediate_source(id:, received_at:, name: :pattern, **)
    active = Legion::Gaia.mind
    fixture = examples.fetch(name)
    text = fixture.fetch(:human)
    scope = { identity: person, conversation_id: id, exchange_id: "ex-#{id}" }
    frame = Legion::Gaia::InputFrame.new(content: text, principal_id: person, channel_id: :api,
                                         metadata: { source_type: :human_direct })
    view = active.prepare_turn(frame: frame, identity: person, conversation: id, exchange: scope[:exchange_id])
    turn = reviewed({ reader: view[:reader] }, fixture)
    forged = { basis: [%w[model invented invented]], speaker: 'model-speaker',
               occurred_at: '2040-01-01T00:00:00Z', evidence_ref: 'f' * 64 }
    turn = turn.merge(forged, concepts: turn[:concepts].map { |row| row.merge(forged) })
    policy = Legion::Extensions::Extinction::Containment.status(agent_id: agent).fetch(:revision)
    interpretation = view.slice(:revision, :conversation).merge(policy: policy, status: :interpreted, turn: turn)
    receipt = active.observe(**scope, content: text, interpretation: interpretation, received_at: received_at)
    expect(receipt).to include(recorded: true, interpreted: true)
    { scope: scope, input: receipt, turn: turn }
  end

  it 'uses actual immediate input roots and ignores model provenance while keeping unknown occurrence unknown' do
    instant = Time.utc(2026, 12, 31, 22, 5, 6.125)
    first = immediate_source(id: 'direct-first', received_at: instant)
    second = immediate_source(id: 'direct-second', name: :echo, received_at: '2026-12-31T22:05:06Z')
    topic = first[:turn][:concepts].first[:topic]
    concepts = report.values_at(:concepts, :hypotheses).flatten.select { |row| row[:topic] == topic }
    evidence_rows = concepts.flat_map { |row| row[:evidence] }.uniq { |row| row[:id] }
    expect(evidence_rows.map { |row| row[:id] }).to contain_exactly(first[:input][:event_id], second[:input][:event_id])
    speaker = store.owner_key(identity: person)
    [first, second].each do |job|
      token = job[:input][:event_id]
      evidence = evidence_rows.find { |row| row[:id] == token }
      expect(evidence).to include(basis: [['human_direct', token, token]], speaker: speaker)
      expected_time = job.equal?(first) ? instant.iso8601(9) : nil
      expect(evidence[:occurred_at]).to eq(expected_time)
    end
    expect(evidence_rows.map { |row| row[:basis] }.uniq.size).to eq(2)
    expect(store.read(identity: person)[:observations]).to eq(2)
    expect(Legion::JSON.dump(evidence_rows)).not_to include('invented', 'model-speaker', '2040-01-01')
  end

  it 'keeps one original event root, time and speaker for multiple claims through restart and window eviction' do
    instant = Time.utc(2026, 12, 31, 22, 5, 6.125)
    job = admit(id: 'lineage', text: examples.dig(:pattern, :human), received_at: instant)
    token = job[:input][:event_id]
    speaker = store.owner_key(identity: person)
    expected = { evidence_ref: token, occurred_at: instant.iso8601(9), speaker: speaker }
    expect(job[:input][:interpretation_key]).to include(expected)
    expect(store.read(identity: person)[:contexts].first[:last_inputs].last).to include(expected)
    turn = independent_turn(job, 'First source claim')
    second = turn[:concepts].first.merge(topic: 'Second source claim')
    expect(apply(job, turn: turn.merge(concepts: turn[:concepts] + [second]))).to include(recorded: true)
    snapshot = store.read(identity: person)
    expect(snapshot[:contexts].first.dig(:knowledge, :schema)).to eq(2)
    claims = report.values_at(:concepts, :hypotheses).flatten.select { |row| row[:topic].end_with?('source claim') }
    expect(claims.size).to eq(2)
    claims.each do |claim|
      expect(claim[:evidence]).to contain_exactly(
        include(id: token, basis: [['human_direct', token, token]],
                occurred_at: instant.iso8601(9), speaker: speaker)
      )
    end
    original = claims.to_h { |row| [row[:id], row[:evidence]] }
    33.times do |index|
      expect(Legion::Gaia.mind.observe(identity: person, conversation_id: "unrelated-#{index}",
                                       exchange_id: "turn-#{index}", content: 'An unrelated contact.'))
        .to include(recorded: true)
    end
    current = store.read(identity: person)
    expect(current[:contexts].first[:last_inputs].map { |row| row[:id] }).not_to include(token)
    expect(store.observed?(identity: person, event: ['input', job[:scope][:conversation_id],
                                                     job[:scope][:exchange_id]])).to be(true)
    restart
    restored = report.values_at(:concepts, :hypotheses).flatten.select { |row| original.key?(row[:id]) }
    expect(restored.to_h { |row| [row[:id], row[:evidence]] }).to eq(original)
  end

  it 'refuses altered original source metadata before accepting a deferred result' do
    job = admit(id: 'source-change', text: examples.dig(:pattern, :human), received_at: Time.utc(2026, 1, 1))
    key = job[:input][:interpretation_key]
    before = store.read(identity: person)
    [{ evidence_ref: 'f' * 64 }, { speaker: 'different-owner' }, { occurred_at: '2027-01-01T00:00:00Z' }].each do |edit|
      changed = job.merge(input: job[:input].merge(interpretation_key: key.merge(edit)))
      expect(apply(changed, turn: independent_turn(job, 'Original claim')))
        .to include(recorded: false, reason: :stale_interpretation)
      expect(store.read(identity: person)).to eq(before)
    end
  end

  it 'commits neither learning nor an interpretation marker when the original source disappears before its writer' do
    job = admit(id: 'removed-source', text: examples.dig(:pattern, :human))
    token = job[:input][:event_id]
    before = store.read(identity: person)
    active_store = Legion::Gaia.mind.instance_variable_get(:@store)
    allow(active_store).to receive(:update).and_wrap_original do |original, **arguments, &change|
      if arguments[:event] == ['interpretation', token]
        expect(db.in_transaction?).to be(false)
        Legion::Data::Model::Local::Gaia::Observation.on(database: db).where(
          agent_key: store.digest(parts: ['agent',
                                          agent]), owner_key: store.owner_key(identity: person), event_key: token
        ).delete
      end
      original.call(**arguments, &change)
    end
    expect(apply(job, turn: independent_turn(job, 'Original claim')))
      .to include(recorded: false, reason: :stale_interpretation)
    expect(store.read(identity: person)).to eq(before)
    expect(store.observed?(identity: person, event: ['interpretation', token])).to be(false)
  end

  it 'rolls back malformed original input metadata with its attempted marker and keeps legacy rows readable' do
    admit(id: 'metadata', text: examples.dig(:pattern, :human), received_at: Time.utc(2026, 1, 1))
    before = store.read(identity: person)
    changes = [{ evidence_ref: 'f' * 64 }, { occurred_at: '2026-02-31T00:00:00Z' },
               { speaker: 'different-owner' }, { evidence_ref: nil }]
    changes.each_with_index do |change, index|
      event = ['invalid-input-metadata', index]
      expect do
        store.update(identity: person, event: event) do |state|
          state[:contexts].first[:last_inputs].last.merge!(change)
          { recorded: true }
        end
      end.to raise_error(Legion::Gaia::Mind::Store::InvalidUpdate)
      expect(store.read(identity: person)).to eq(before)
      expect(store.observed?(identity: person, event: event)).to be(false)
    end
    store.update(identity: person) do |state|
      row = state[:contexts].first[:last_inputs].last
      Legion::Gaia::Mind::InputEvidence::FIELDS.each { |field| row.delete(field) }
      { recorded: true }
    end
    expect(store.read(identity: person)[:contexts].first[:last_inputs].last).not_to have_key(:evidence_ref)
  end

  context 'when observing the native mind log' do
    let(:events) { Hash.new { |rows, level| rows[level] = [] } }
    let(:active) { Legion::Gaia.mind }

    before do
      logger = instance_double(Legion::Logging::TaggedLogger)
      %i[debug info warn].each do |level|
        allow(logger).to receive(level) { |message = nil, &block| events[level] << (message || block.call) }
      end
      allow(active).to receive(:log).and_return(logger)
    end

    it 'distinguishes typed admission from deferred completion, conflict and replay' do
      text = 'Inspect the published review.'
      scope = { identity: person, conversation_id: 'one', exchange_id: 'inline', content: text }
      expect(active.observe(**scope)).to include(recorded: true)
      job = admit(id: 'queued', text: text)
      expect(apply(job, status: :partial)).to include(recorded: false)
      expect(apply(job)).to include(recorded: true, evidence_changes: [])
      expect(apply(job)).to include(recorded: false, reason: :duplicate)
      expect(events[:info].grep(/action=observe.*execution=immediate/).size).to eq(1)
      expect(events[:info].grep(/action=observe.*execution=deferred/).size).to eq(1)
      learned = events[:info].grep(/action=commit_interpretation.*status=recorded/)
      expect(learned).to contain_exactly(include("event_id=#{job[:input][:event_id]}", 'scope=global',
                                                 'evidence_changes=[]'))
      expect(events[:warn].join).to include('reason=invalid_interpretation')
      expect(events[:debug].join).to include('status=duplicate')
      expect(events.values.join).not_to include(text)
    end

    it 'explains decisions and separates verified evidence from rejected claims' do
      expect(active.decide(identity: person, task: task)).to include(reason: :unfamiliar)
      expect(events[:debug].join).to include('action=decide status=abstained reason=unfamiliar')
      admit(id: 'host')
      evidence = { identity: person, task: task, method: 'contract_diff', focus: 'rollback',
                   success: true, evidence_id: 'checked' }
      expect(active.record_method_outcome(**evidence)).to include(recorded: false)
      expect(active.record_method_outcome(**evidence, verified: true, source: 'verified')).to include(recorded: true)
      expect(events[:warn].join).to include('reason=unverified')
      expect(events[:info].grep(/action=record_method_outcome/)).to contain_exactly(
        include('evidence_id=checked', 'method=contract_diff', 'recorded=true')
      )
    end
  end

  [%w[first second], %w[second first]].each do |order|
    it "retains both reviewed assertions when #{order.first} finishes first across separate conversations" do
      jobs = %w[first second].to_h { |id| [id, admit(id: id, text: examples.dig(:pattern, :human))] }
      jobs.each_value do |job|
        scope = job[:scope].except(:project)
        signal = scope.merge(source_type: :human_direct, context_key: job[:input][:scope],
                             value: examples.dig(:pattern, :human))
        expect(Legion::Gaia.mind.complete_tick(**scope, signals: [signal], results: {})).to include(recorded: true)
      end

      order.each do |name|
        job = jobs.fetch(name)
        expect(current?(job)).to be(true)
        turn = independent_turn(job, "#{name} subject")
        expect(apply(job, turn: turn)).to include(recorded: true)
        expect(apply(job, turn: turn)).to include(recorded: false, reason: :duplicate)
      end
      restart
      snapshot = store.read(identity: person)
      expect(snapshot[:observations]).to eq(2)
      context = snapshot[:contexts].first
      expect(context[:understanding]).to include(interpreted: 2, fallback: 0)
      evidence = context.dig(:knowledge, :entries).to_h { |row| [row[:topic], row[:evidence]] }
      expect(evidence.size).to eq(2)
      jobs.each do |name, job|
        expect(evidence.fetch("#{name} subject")).to contain_exactly(
          include(id: job[:input][:event_id], conversation: job[:proof][:conversation])
        )
      end
    end
  end

  it 'rejects an overlapping topic, late choice or reference without touching newer evidence' do
    first = admit(id: 'a', text: examples.dig(:pattern, :human))
    second = admit(id: 'b', text: examples.dig(:pattern, :human))
    expect(apply(second, turn: independent_turn(second, 'Release notes'))).to include(recorded: true)
    before = store.read(identity: person)
    overlap = independent_turn(first, 'RELEASE   notes')
    fresh = overlap.merge(concepts: [overlap[:concepts].first.merge(topic: 'Schedule')])
    choice = { domain: 'verbosity', value: 'detailed', operation: 'set', scope: 'standing' }
    reference = before[:contexts].first.dig(:knowledge, :entries).first[:id]
    [overlap, fresh.merge(preferences: [choice]), fresh.merge(relevant_ids: [reference])].each do |turn|
      expect(apply(first, turn: turn)).to include(recorded: false, reason: :stale_interpretation)
    end
    expect(store.read(identity: person)).to eq(before)
  end

  it 'invalidates independent work after a human revises the same project' do
    first = admit(id: 'a', text: examples.dig(:pattern, :human), project: 'blue')
    second = admit(id: 'b', text: examples.dig(:pattern, :human), project: 'blue')
    expect(apply(second, turn: independent_turn(second, 'Release notes'))).to include(recorded: true)
    id = store.read(identity: person)[:contexts].first.dig(:knowledge, :entries).first[:id]
    change = Legion::Gaia.mind.record_concept_feedback(identity: person, concept_id: id, outcome: 'corrected',
                                                       project: 'blue', evidence_id: 'edit', replacement: 'Confirmed')
    expect(change).to include(recorded: true)
    before = store.read(identity: person)
    expect(current?(first)).to be(false)
    expect(apply(first, turn: independent_turn(first, 'Schedule'))).to include(recorded: false)
    expect(store.read(identity: person)).to eq(before)
  end

  it 'adds corroborated evidence once after each tick without another contact, sample or imprint' do
    %i[pattern echo].each do |name|
      example = examples.fetch(name)
      job = admit(id: name.to_s, text: example[:human])
      scope = job[:scope].except(:project)
      signal = scope.merge(source_type: :human_direct, context_key: job[:input][:scope], value: example[:human])
      result = Legion::Gaia.mind.complete_tick(**scope, signals: [signal], results: {})
      expect(result).to include(recorded: true)
      expect(current?(job)).to be(true)
      baseline = store.read(identity: person)
      turn = reviewed(job, example)
      expect(apply(job, turn: turn)).to include(recorded: true)
      expect(current?(job)).to be(false)
      expect(apply(job, turn: turn)).to include(recorded: false, reason: :duplicate)
      fields = %i[observations bond_evidence pending_ticks self]
      expect(store.read(identity: person).slice(*fields)).to eq(baseline.slice(*fields))
    end
    summary = report
    expect(summary[:observations]).to eq(2)
    expect(summary[:understanding]).to include(interpreted: 2, fallback: 0)
    expect(summary[:concepts].size).to eq(1)
    expect(summary[:pursuits].size).to eq(1)
  end

  it 'preserves typed choices and adds only new preference domains and signal positions' do
    job = admit(id: 'style', text: 'I prefer short answers.')
    preference = { domain: 'verbosity', value: 'detailed', operation: 'set', scope: 'standing' }
    choices = [preference, preference.merge(domain: 'format', value: 'markdown')]
    expect(apply(job, turn: neutral.merge(preferences: choices))).to include(recorded: true)
    expect(report[:preferences]).to include('verbosity' => 'concise', 'format' => 'markdown')

    job = admit(id: 'active', text: 'For releases, always check rollback first.')
    signal = { kind: 'preference', domain: task, scope: 'standing', focus: 'rollback' }
    turn = neutral.merge(domain: task, signals: [signal, signal.merge(focus: 'verification')])
    expect(apply(job, turn: turn)).to include(recorded: true)
    agenda = store.read(identity: person)[:contexts].first.fetch(:agenda)
    token = job[:input][:event_id]
    expect(agenda[:recent_ids]).to eq(["#{token}.0", "#{token}.1"])
  end

  context 'with a reviewed style revocation' do
    let(:removal) { 'Olvida mi preferencia de formato.' }
    let(:revocation) { { domain: 'format', value: nil, operation: 'revoke', scope: 'standing' } }

    def review_removal(job, scope: 'standing', supported: true, **)
      proposal = revocation.merge(scope: scope)
      raw = proposal.merge(value: '', task: '', evidence: removal)
      check = { group: 'preferences', proposal: proposal, supported: supported }
      data = neutral.merge(topic: '', preferences: [raw])
      reviewed(job, { interpretation: data, checks: [check] })
    end

    it 'retires only the known choice once and attributes the change to the original contact' do
      admit(id: 'initial', text: 'I prefer plain text.')
      expect(report[:preferences]).to include('format' => 'plain')
      job = admit(id: 'remove', text: removal)
      turn = review_removal(job)
      expect(turn[:preferences]).to eq([revocation])
      expect(apply(job, turn: turn)).to include(recorded: true)
      expect(apply(job, turn: turn)).to include(recorded: false, reason: :duplicate)
      restart
      expect(report[:observations]).to eq(2)
      expect(report[:preferences]).not_to have_key('format')
      entries = store.read(identity: person)[:contexts].first[:preferences]
      expect(entries).to eq([revocation.merge(id: job[:input][:event_id])])
    end

    it 'removes a project override without retiring its inherited default' do
      admit(id: 'standing', text: 'I prefer markdown.')
      admit(id: 'blue', text: 'In this project, I prefer plain text.', project: 'blue')
      expect(report(project: 'blue')[:preferences]).to include('format' => 'plain')
      job = admit(id: 'remove', text: removal, project: 'blue')
      turn = review_removal(job, scope: 'project')
      expect(turn[:preferences]).to eq([revocation.merge(scope: 'project')])
      expect(apply(job, turn: turn)).to include(recorded: true)
      expect(report(project: 'blue')[:preferences]).to include('format' => 'markdown')
      expect(report[:preferences]).to include('format' => 'markdown')
    end

    it 'rejects stale evidence after a later explicit choice and keeps literal revocations immediate' do
      admit(id: 'initial', text: 'I prefer plain text.')
      pending = admit(id: 'remove', text: removal)
      turn = review_removal(pending)
      replacement = admit(id: 'later', text: 'I prefer markdown.')
      expect(apply(pending, turn: turn)).to include(recorded: false, reason: :stale_interpretation)
      expect(apply(replacement, turn: turn)).to include(recorded: false)
      expect(report[:preferences]).to include('format' => 'markdown')
      explicit = admit(id: 'typed', text: 'Clear my format preference.')
      expect(report[:preferences]).not_to have_key('format')
      expect(apply(explicit, turn: turn)).to include(recorded: false)
    end

    it 'rejects unmatched, independent, unreviewed, combined and differently scoped operations' do
      missing = admit(id: 'unmatched', text: removal)
      turn = review_removal(missing)
      expect(apply(missing, turn: turn)).to include(recorded: false)
      admit(id: 'unrelated')
      expect(apply(missing, turn: turn)).to include(recorded: false)
      admit(id: 'initial', text: 'I prefer plain text.')
      job = admit(id: 'remove', text: removal)
      before = store.read(identity: person)
      expect(review_removal(job, supported: false)[:preferences]).to be_empty
      expect(apply(job, turn: turn, status: :partial)).to include(recorded: false)
      edits = [{ scope: 'project' }, { scope: 'turn' }, { task: task }, { domain: 'verbosity' }, { value: 'plain' }]
      edits.each do |edit|
        change = turn.merge(preferences: [revocation.merge(edit)])
        expect(apply(job, turn: change)).to include(recorded: false)
      end
      extras = [{ concepts: [{ action: 'forget' }] }, { signals: [{ kind: 'accepted' }] },
                { relevant_ids: ['unknown'] }, { concepts: [{ kind: 'goal', action: 'assert' }] }]
      extras.each do |extra|
        expect(apply(job, turn: turn.merge(extra))).to include(recorded: false)
      end
      expect(store.read(identity: person)).to eq(before)
    end
  end

  it 'remains valid across an unrelated project and evicted cache entry but rejects a superseding turn' do
    Legion::Settings.with_overlay(gaia: { tick: { signal_capacity: 1 } }) do
      first = admit(id: 'first', project: 'red')
      other = admit(id: 'other', project: 'blue')
      expect(current?(first)).to be(true)
      expect(apply(first)).to include(recorded: true)
      newer = admit(id: 'newer', project: 'blue', thread: 'other')
      expect(current?(other)).to be(false)
      expect(apply(other)).to include(recorded: false, reason: :stale_interpretation)
      expect(current?(newer)).to be(true)
      expect(report(project: 'blue')[:observations]).to eq(3)
    end
  end

  it 'rejects mismatched owner, scope, event, generation and prepared revision before changing the budget' do
    job = admit(id: 'original', project: 'red')
    before = store.read(identity: person)
    %i[identity project conversation_id exchange_id].each do |field|
      altered = job.merge(scope: job[:scope].merge(field => 'different'))
      expect(apply(altered)).to include(recorded: false)
    end
    %i[event_id generation observations scope interpretation_revision].each do |field|
      altered = job.merge(input: job[:input].merge(field => 'different'))
      expect(current?(altered)).to be(false)
      expect(apply(altered)).to include(recorded: false)
    end
    %i[revision policy conversation].each do |field|
      expect(apply(job, **{ field => 'different' })).to include(recorded: false)
    end
    expect(store.read(identity: person)).to eq(before)
    expect(current?(job)).to be(true)
  end

  it 'does not allow a deferred result to authorize a response grade, withdrawal or unreviewed evidence' do
    job = admit(id: 'ordinary')
    expect(apply(job, status: :partial)).to include(recorded: false)
    expect(apply(job, turn: neutral.merge(clarification: 'confirmed'))).to include(recorded: false)
    expect(apply(job, turn: neutral.merge(concepts: [{ action: 'forget' }]))).to include(recorded: false)
    expect(apply(job, turn: neutral.merge(signals: [{ kind: 'accepted' }]))).to include(recorded: false)
    expect(current?(job)).to be(true)
    expect(report[:understanding]).to include(interpreted: 0, fallback: 1)
  end

  it 'checks the live policy again and refuses a receipt from a previous boot' do
    job = admit(id: 'pending')
    active = Legion::Gaia.mind
    %i[read reason learn].each do |capability|
      policy = { extinction: { blocked_at: { capability => 0 } } }
      Legion::Settings.with_overlay(extensions: policy) do
        expect(current?(job, mind: active)).to be(false)
        expect(apply(job, mind: active)).to include(recorded: false)
      end
    end
    expect(current?(job)).to be(true)
    restart
    expect(current?(job)).to be(false)
    expect(apply(job)).to include(recorded: false)
    expect(report[:observations]).to eq(1)
  end

  it 'does not restore a forgotten relationship or teach a retry' do
    job = admit(id: 'retire')
    retry_result = Legion::Gaia.mind.observe(**job[:scope], content: 'Show outstanding tasks.',
                                                            event_key: Digest::SHA256.hexdigest('retire'))
    expect(retry_result).to include(recorded: false, same_turn: true)
    expect(retry_result).not_to have_key(:interpretation_revision)
    expect(Legion::Gaia.erase_private_mind!(identity: person)).to include(erased: true)
    expect(current?(job)).to be(false)
    expect(apply(job)).to include(recorded: false)
    expect(store.read(identity: person)).to be_nil
  end
end
