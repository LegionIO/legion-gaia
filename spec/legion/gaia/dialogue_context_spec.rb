# frozen_string_literal: true

require 'spec_helper'
require 'digest/sha2'

RSpec.describe Legion::Gaia, 'dialogue context for a scoped correction' do
  include_context 'a verified GAIA partnership'

  let(:question) { 'For release reviews, do you recommend the upgrade check or the rollback check first?' }
  let(:correction) { 'Make the other one my default for future release reviews.' }
  let(:ambiguous) { 'No, the other one.' }
  let(:follow_up) { 'How long would that check take?' }
  let(:calls) { [] }
  let(:callbacks) { {} }
  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: agent) }
  let(:alternatives) do
    {
      'I recommend the rollback check first. The other option is the upgrade check.' => 'upgrade',
      'I recommend the upgrade check first. The other option is the rollback check.' => 'rollback'
    }
  end

  before do
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:chat) do |messages:, **|
      expect(db.in_transaction?).to be(false)
      input = Legion::JSON.load(messages.first.fetch(:content))
      calls << input
      data = input.key?(:candidates) ? votes(input: input) : proposal(input: input)
      callbacks.delete(input.key?(:candidates) ? :reviewed : :extracted)&.call
      narration(text: Legion::JSON.dump(data))
    end
  end

  def pair(choice:, **)
    [{ role: :user, content: question }, { role: :assistant, content: alternatives.key(choice) }]
  end

  # Resolve the choice from the actual model input independently at each
  # stage. Neither the conversation ID nor the test's expected result is a cue.
  def other_option(input:, **)
    prompt, answer = Array(input[:recent_turns]).last(2)
    return unless prompt == { role: 'user', content: question } && answer&.dig(:role) == 'assistant'

    alternatives[answer[:content]]
  end

  def proposal(input:, **)
    turn = { domain: task, topic: '', cues: [], preferences: [], signals: [], concepts: [], relevant_ids: [],
             direction: { check: '', countercheck: '', evidence: '', ref: '' } }
    focus = other_option(input: input)
    return turn unless focus

    evidence = case input[:human]
               when correction then correction
               when ambiguous then 'the other one'
               when follow_up then input[:recent_turns].last[:content]
               end
    if evidence
      turn[:signals] << { kind: 'preference', domain: task, focus: focus, scope: 'project',
                          alternative: '', evidence: evidence }
    end
    turn
  end

  def votes(input:, **)
    focus = other_option(input: input)
    checks = input[:candidates].map do |candidate|
      supported = input[:human] == correction && candidate[:evidence] == correction &&
                  candidate.dig(:proposal, :focus) == focus
      { ref: candidate.fetch(:ref), supported: supported }
    end
    { checks: checks }
  end

  def observe(text:, id: 'correction', user: person, thread: 'c', project: 'blue', **metadata, &)
    described_class.observe_turn(identity: user, conversation_id: thread, exchange_id: id, content: text,
                                 project: project, event_key: Digest::SHA256.hexdigest(id), **metadata, &)
  end

  def admit_history(rows:, **scope)
    rows.select { |row| row[:role] == :user }.each_with_index do |row, index|
      receipt = observe(text: row[:content], id: "prior-#{index}", **scope)
      expect(receipt).to include(observed: true, evidence_changes: [])
      described_class.heartbeat
    end
    calls.clear
  end

  def respond(rows:, text: correction, **)
    observe(text: text) do |max_messages:, max_bytes:|
      expect(rows.size).to be <= max_messages
      expect(Legion::JSON.dump(rows).bytesize).to be <= max_bytes
      rows
    end
  end

  def priorities(id:, **)
    Array(advice(id: id).dig(:selected, :adjustments)).select { |item| item[:field] == 'partner_priority' }
  end

  %w[upgrade rollback].each do |focus|
    it "uses the latest reply to choose #{focus} for the next review and counts only the new instruction" do
      history = pair(choice: focus)
      admit_history(rows: history)
      result = respond(rows: history)
      expect(result).to include(observed: true, evidence_changes: [:priorities])
      serialized = history.map { |row| row.merge(role: row[:role].to_s) }
      expect(calls.size).to eq(2)
      expect(calls).to all(include(human: correction, recent_turns: serialized, project_context: true))
      expect(calls.last[:candidates]).to contain_exactly(
        include(group: 'signals', evidence: correction, proposal: include(domain: task, focus: focus))
      )
      expect(respond(rows: history)).to include(observed: false, reason: :duplicate)
      expect(calls.size).to eq(2)
      described_class.heartbeat
      restart
      expect(report(project: 'blue')[:observations]).to eq(2)
      snapshot = Legion::JSON.dump(store.read(identity: person))
      history.each { |row| expect(snapshot).not_to include(row[:content]) }
      token = store.digest(parts: %w[input c correction])
      expect(described_class.decide(identity: person, task: task, project: 'blue'))
        .to include(status: :chosen, focus: focus, reason: :explicit_priority, evidence_ids: ["#{token}.0"])
      expect(described_class.decide(identity: person, task: task, project: 'red')).to include(status: :abstained)
      expect(described_class.decide(identity: 'peer', task: task, project: 'blue')).to include(status: :abstained)

      expect(observe(text: 'Can we ship?', id: 'next')).to include(observed: true, evidence_changes: [])
      expect(priorities(id: 'next')).to contain_exactly(include(task: task, focus: focus, temporary: false))
    end
  end

  it 'uses the latest alternative when an earlier answer proposed the opposite order' do
    history = pair(choice: 'upgrade') + pair(choice: 'rollback')
    admit_history(rows: history)
    expect(respond(rows: history)).to include(evidence_changes: [:priorities])
    expect(calls).to all(include(recent_turns: history.map { |row| row.merge(role: row[:role].to_s) }))
    expect(calls.map { |input| other_option(input: input) }).to eq(%w[rollback rollback])
    expect(observe(text: 'Can we ship?', id: 'next')).to include(evidence_changes: [])
    expect(priorities(id: 'next')).to contain_exactly(include(task: task, focus: 'rollback'))
  end

  context 'when a follow-up refers past the last exchange' do
    let(:correction) do
      'For future release reviews, make the second check you listed before we discussed timing my default.'
    end
    let(:timing) do
      [{ role: :user, content: 'When does maintenance begin?' },
       { role: :assistant, content: 'Maintenance begins at noon.' }]
    end

    def other_option(input:, **)
      rows = Array(input[:recent_turns])
      return unless rows.size == 4 && rows[2][:content] == timing.first[:content]

      super(input: input.merge(recent_turns: rows.first(2)))
    end

    [
      [2, 1, [], { status: :abstained }],
      [4, 2, [:priorities], { status: :chosen, focus: 'upgrade' }]
    ].each do |limit, stages, changes, expected|
      it "uses only the #{limit} messages permitted by the configured window" do
        history = pair(choice: 'upgrade') + timing
        admit_history(rows: history)
        extensions = { agentic: { language: { partner: { max_recent_messages: limit } } } }
        Legion::Settings.with_overlay(extensions: extensions) do
          result = observe(text: correction) { |max_messages:, **| history.last(max_messages) }
          expect(result).to include(observed: true, evidence_changes: changes)
        end
        serialized = history.last(limit).map { |row| row.merge(role: row[:role].to_s) }
        expect(calls.size).to eq(stages)
        expect(calls).to all(include(human: correction, recent_turns: serialized))
        expect(report(project: 'blue')[:observations]).to eq(3)
        restart
        expect(described_class.decide(identity: person, task: task, project: 'blue')).to include(expected)
      end
    end
  end

  it 'does not turn an assistant sentence into evidence for a new choice' do
    history = pair(choice: 'rollback')
    admit_history(rows: history)
    expect(respond(text: follow_up, rows: history)).to include(observed: true, evidence_changes: [])
    expect(calls.size).to eq(1)
    expect(calls.first[:human]).to eq(follow_up)
    expect(other_option(input: calls.first)).to eq('rollback')
    expect(report(project: 'blue')[:goals]).to be_empty
  end

  it 'does not fall back to an obsolete alternative' do
    history = pair(choice: 'upgrade') + [
      { role: :user, content: 'How long did the release review take?' },
      { role: :assistant, content: 'The release review is complete.' }
    ]
    admit_history(rows: history)
    expect(respond(rows: history)).to include(observed: true, evidence_changes: [])
    expect(calls.first[:human]).to eq(correction)
    expect(calls.first[:recent_turns].last[:content]).to eq(history.last[:content])
    expect(report(project: 'blue')).to include(observations: 3, goals: [])
  end

  it 'does not promote an ambiguous answer to a standing instruction when review declines it' do
    history = pair(choice: 'upgrade')
    admit_history(rows: history)
    expect(respond(text: ambiguous, rows: history)).to include(observed: true, evidence_changes: [])
    expect(other_option(input: calls.first)).to eq('upgrade')
    expect(observe(text: 'Can we ship?', id: 'next')).to include(observed: true, evidence_changes: [])
    expect(priorities(id: 'next')).to be_empty
    expect(report(project: 'blue')[:observations]).to eq(3)
  end

  it 'abstains when there is no alternative to resolve in the supplied context' do
    expect(observe(text: correction)).to include(observed: true, evidence_changes: [])
    expect(described_class.decide(identity: person, task: task, project: 'blue')).to include(status: :abstained)
  end

  it 'distinguishes a first turn, an empty host reply and matched dialogue in the same conversation' do
    events = []
    allow(described_class.mind.log).to receive(:debug) do |message = nil, **fields, &block|
      text = message || block.call
      events << [text, fields] if text.include?('action=dialogue_context ')
    end
    observe(text: question, id: 'first') { raise 'unexpected history lookup' }
    observe(text: question, id: 'second') { [] }
    expect(respond(rows: pair(choice: 'rollback'))).to include(evidence_changes: [:priorities])
    expect(events).to match([
                              [include('prior_contact=false requested=false offered=0 matched=0'),
                               { conv_id: 'c', exchange_id: 'first' }],
                              [include('prior_contact=true requested=true offered=0 matched=0'),
                               { conv_id: 'c', exchange_id: 'second' }],
                              [include('prior_contact=true requested=true offered=2 matched=2'),
                               { conv_id: 'c', exchange_id: 'correction' }]
                            ])
  end

  %i[max_recent_messages max_recent_bytes].each do |setting|
    it "leaves current input enabled without reading the conversation when #{setting} is zero" do
      admit_history(rows: pair(choice: 'upgrade'))
      Legion::Settings.with_overlay(extensions: { agentic: { language: { partner: { setting => 0 } } } }) do
        result = observe(text: correction) { raise 'disabled history was requested' }
        expect(result).to include(observed: true, evidence_changes: [])
        expect(calls).to contain_exactly(include(human: correction))
        expect(calls.first).not_to have_key(:recent_turns)
      end
    end
  end

  it 'rejects an unadmitted pair from the callback' do
    expect(respond(rows: pair(choice: 'rollback'))).to include(observed: true, evidence_changes: [])
    expect(calls).not_to be_empty
    expect(calls.flat_map { |input| Array(input[:recent_turns]) }).to be_empty
    expect(report(project: 'blue')).to include(observations: 1, goals: [])
  end

  describe 'the most recent human input after restart' do
    let(:prior) { { role: :user, content: question } }

    def first_contact(text: question, id: 'initial', **scope)
      result = observe(text:, id:, cold_human: true, **scope) { [] }
      expect(result).to include(observed: true)
      described_class.heartbeat
      calls.clear
    end

    def retained_inputs
      store.read(identity: person)[:contexts].flat_map { |row| row.fetch(:last_inputs, []) }
    end

    it 'admits the exact previously observed human input once as context, never as another event' do
      first_contact
      expect(retained_inputs).to contain_exactly(include(human_proof: match(/\A[0-9a-f]{64}\z/)))
      expect(Legion::JSON.dump(store.read(identity: person))).not_to include(question)
      restart
      result = observe(text: follow_up, cold_human: true) do |cold_human:, max_messages:, max_bytes:|
        expect(cold_human).to be(true)
        expect(max_messages).to eq(1)
        expect(max_bytes).to be >= question.bytesize
        [prior]
      end
      expect(result).to include(observed: true, evidence_changes: [])
      expect(calls).to contain_exactly(include(human: follow_up, recent_turns: [prior.merge(role: 'user')]))
      expect(observe(text: follow_up, cold_human: true) { raise 'replayed a duplicate' }).to include(reason: :duplicate)
      expect(report(project: 'blue')[:observations]).to eq(2)
    end

    it 'uses the ordinary delivered-pair path while the host and the live contact still agree' do
      first_contact
      observe(text: correction, cold_human: true) do |max_messages:, max_bytes:|
        expect(max_messages).to be >= 2
        expect(max_bytes).to be_positive
        pair(choice: 'upgrade')
      end
      expect(other_option(input: calls.first)).to eq('upgrade')
    end

    it 'neither invents a digest for a legacy contact nor changes an old callback signature' do
      admit_history(rows: [prior])
      restart
      expect(observe(text: follow_up, cold_human: true) { raise 'legacy contact' }).to include(observed: true)
      restart
      result = observe(text: 'How about rollback?', id: 'third') do |max_messages:, max_bytes:|
        raise "Unexpected legacy request for #{max_messages} messages and #{max_bytes} bytes"
      end
      expect(result).to include(observed: true)
      expect(calls).to all(satisfy { |input| !input.key?(:recent_turns) })
    end

    it 'never reads a disabled history or resurrects it after a later opt-in' do
      Legion::Settings.with_overlay(extensions: { agentic: { language: { partner: { max_recent_messages: 0 } } } }) do
        first_contact
      end
      expect(retained_inputs.map { |row| row.key?(:human_proof) }).to eq([false])
      restart
      expect(observe(text: follow_up, cold_human: true) { raise 'history was disabled' }).to include(observed: true)
      expect(calls.first).not_to have_key(:recent_turns)
    end

    it 'does not substitute an older valid turn for a newer one' do
      first_contact
      first_contact(text: 'Let us also consider the new reader.', id: 'newer')
      expect(retained_inputs.size).to eq(1)
      restart
      expect(observe(text: follow_up, cold_human: true) { [prior] }).to include(observed: true)
      expect(calls.first).not_to have_key(:recent_turns)
    end

    %i[changed assistant mixed tool].each do |kind|
      it "rejects #{kind} content even when the client claims to replay a completed answer" do
        first_contact
        restart
        replay = case kind
                 when :changed then [prior.merge(content: "#{question} ")]
                 when :assistant then [prior.merge(role: :assistant)]
                 when :mixed then pair(choice: 'rollback')
                 when :tool then [prior.merge(tool_call_id: 'not-a-user')]
                 end
        result = observe(text: correction, cold_human: true) { replay }
        expect(result).to include(observed: true, evidence_changes: [])
        expect(calls.first).not_to have_key(:recent_turns)
        expect(described_class.decide(identity: person, task: task, project: 'blue')).to include(status: :abstained)
      end
    end

    [{ user: 'peer' }, { thread: 'other' }, { project: 'red' }].each do |scope|
      it "requires the same #{scope.keys.first} after restart" do
        first_contact(**scope)
        restart
        result = observe(text: follow_up, cold_human: true) { raise 'requested the wrong scope' }
        expect(result).to include(observed: true, evidence_changes: [])
        expect(calls.first).not_to have_key(:recent_turns)
      end
    end

    it 'rechecks erasure after receiving a matching candidate and before interpreting it' do
      first_contact
      restart
      result = observe(text: follow_up, cold_human: true) do
        expect(described_class.erase_private_mind!(identity: person)).to include(erased: true)
        [prior]
      end
      expect(result[:observed]).to be(false)
      expect(calls).to be_empty
      expect(store.read(identity: person)).to be_nil
    end
  end

  it 'ignores direct metadata even when the prior human turn was admitted' do
    history = pair(choice: 'upgrade')
    admit_history(rows: history)
    expect(observe(text: correction, recent_turns: history)).to include(observed: true, evidence_changes: [])
    expect(calls).not_to be_empty
    expect(calls.flat_map { |input| Array(input[:recent_turns]) }).to be_empty
    expect(report(project: 'blue')).to include(observations: 2, goals: [])
  end

  it 'discards dialogue erased while the host is returning the prior exchange' do
    history = pair(choice: 'upgrade')
    admit_history(rows: history)
    result = observe(text: correction) do |**|
      expect(described_class.erase_private_mind!(identity: person)).to include(erased: true)
      history
    end
    expect(result[:observed]).to be(false)
    expect(calls).to be_empty
    expect(store.read(identity: person)).to be_nil
  end

  it 'checks authorization after preparing even the first human request' do
    reader = Legion::Extensions::Agentic::Language::PartnerInsights
    allow(reader).to receive(:new).and_wrap_original do |original, **options|
      original.call(**options).tap do |instance|
        allow(instance).to receive(:request).and_wrap_original do |build|
          request = build.call
          Legion::Settings::Overlay.current_overlay[:extensions][:extinction][:blocked_at][:reason] = 0
          request
        end
      end
    end
    Legion::Settings.with_overlay(extensions: { extinction: { blocked_at: { reason: 1 } } }) do
      expect(observe(text: question)).to include(observed: false)
    end
    expect(calls).to be_empty
  end

  it 'does not send a second copy for review after erasure during interpretation' do
    history = pair(choice: 'rollback')
    admit_history(rows: history)
    callbacks[:extracted] = lambda do
      expect(described_class.erase_private_mind!(identity: person)).to include(erased: true)
    end
    expect(respond(rows: history)[:observed]).to be(false)
    expect(calls.size).to eq(1)
    expect(other_option(input: calls.first)).to eq('rollback')
    expect(store.read(identity: person)).to be_nil
  end

  %i[extracted reviewed].each do |stage|
    it "rejects the obsolete reply after a later human turn in the same thread at #{stage}" do
      history = pair(choice: 'upgrade')
      admit_history(rows: history)
      callbacks[stage] = lambda do
        update = observe(text: 'How much time is left?', id: 'intervening')
        expect(update).to include(observed: true, evidence_changes: [])
      end
      expect(respond(rows: history)).to include(observed: false, reason: :stale_interpretation)
      expect(calls.count { |input| input[:human] == correction }).to eq(stage == :extracted ? 1 : 2)
      expect(report(project: 'blue')).to include(observations: 2, goals: [])
      expect(described_class.decide(identity: person, task: task, project: 'blue')).to include(status: :abstained)
    end

    it "preserves the correction after a neutral turn in a different thread at #{stage}" do
      history = pair(choice: 'upgrade')
      admit_history(rows: history)
      callbacks[stage] = lambda do
        update = observe(text: 'How much time is left?', id: 'intervening', thread: 'sibling')
        expect(update).to include(observed: true, evidence_changes: [])
      end
      expect(respond(rows: history)).to include(observed: true, evidence_changes: [:priorities])
      expect(calls.count { |input| input[:human] == correction }).to eq(2)
      expect(report(project: 'blue')[:observations]).to eq(3)
      expect(described_class.decide(identity: person, task: task, project: 'blue'))
        .to include(status: :chosen, focus: 'upgrade')
    end
  end

  %i[read learn reason].each do |permission|
    it "rechecks #{permission} after the host returns the earlier exchange" do
      history = pair(choice: 'rollback')
      admit_history(rows: history)
      threshold = Legion::Settings[:extensions][:extinction][:blocked_at].fetch(permission)
      override = { extensions: { extinction: { blocked_at: { permission => threshold } } } }
      Legion::Settings.with_overlay(override) do
        result = observe(text: correction) do |**|
          Legion::Settings::Overlay.current_overlay[:extensions][:extinction][:blocked_at][permission] = 0
          history
        end
        expect(result).to include(observed: false, reason: :policy_changed)
        expect(described_class.private_capability?(capability: permission)).to be(false)
      end
      expect(calls).to be_empty
      expect(described_class.decide(identity: person, task: task, project: 'blue')).to include(status: :abstained)
    end
  end

  [{ user: 'peer' }, { thread: 'other' }, { project: 'red' }].each do |scope|
    it "withholds the alternative when the admitted #{scope.keys.first} differs" do
      history = pair(choice: 'rollback')
      admit_history(rows: history, **scope)
      expect(respond(rows: history)).to include(observed: true, evidence_changes: [])
      expect(calls).not_to be_empty
      expect(calls.flat_map { |input| Array(input[:recent_turns]) }).to be_empty
      expect(described_class.decide(identity: person, task: task, project: 'blue')).to include(status: :abstained)
    end
  end
end
