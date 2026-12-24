# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::Disclosure do
  before do
    Legion::Gaia::BondRegistry.reset!
    Legion::Gaia::BehavioralSynapse.reset!
    Legion::Gaia::ResponseAttribution.reset!
    allow(Legion::Gaia).to receive(:registry).and_return(nil)
    allow(Legion::Gaia).to receive(:private_capability?).with(capability: :read).and_return(true)
    allow(Legion::Gaia).to receive(:calibration_runner_for).and_return(nil)
    allow(Legion::Gaia).to receive(:mind_report).and_return({ available: false, reason: :not_started })
  end

  after do
    Legion::Gaia::BondRegistry.reset!
    Legion::Gaia::BehavioralSynapse.reset!
    Legion::Gaia::ResponseAttribution.reset!
  end

  it 'reads the same live bond and behavior used by partner decisions, never another human' do
    Legion::Gaia::BondRegistry.register(identity: 'alice', bond: :partner, strength: 0.8)
    Legion::Gaia::BondRegistry.register(identity: 'bob', bond: :partner, strength: 0.4)
    Legion::Gaia::BehavioralSynapse.crystallize(identity: 'alice', domain: 'format', directive: 'prose',
                                                origin: 'explicit')
    Legion::Gaia::BehavioralSynapse.crystallize(identity: 'bob', domain: 'format', directive: 'private format',
                                                origin: 'explicit')
    report = described_class.report(identity: 'alice')
    expect(report[:bond_state]).to include(bond: :partner, strength: 0.8)
    expect(report[:behavioral_synapses]).to contain_exactly(hash_including(domain: 'format', directive: 'prose'))
    Legion::Gaia::BondRegistry.reinforce(identity: 'alice')
    expect(described_class.report(identity: 'alice')[:bond_state][:strength]).to be > report[:bond_state][:strength]
  end

  it 'discloses a restored bond from the actual registry rather than an unused tracker instance' do
    allow(Legion::Gaia).to receive(:agent_id).and_return('mind-1')
    Legion::Gaia::BondRegistry.register(identity: 'alice', bond: :partner, strength: 0.8)
    snapshots = []
    store = double('snapshot store')
    allow(store).to receive(:write_entry) do |**entry|
      snapshots << entry
      { success: true }
    end
    allow(store).to receive(:gaia_entries) do |tags:, **|
      matches = snapshots.select { |entry| (tags - entry[:tags]).empty? }
      { success: true, results: matches }
    end
    expect(Legion::Gaia::TrackerPersistence.flush_tracker(tracker: Legion::Gaia::BondTracker, store: store)).to be(true)
    Legion::Gaia::BondRegistry.reset!
    Legion::Gaia::BondTracker.from_apollo(store: store)
    expect(described_class.report(identity: 'alice')[:bond_state]).to include(bond: :partner, strength: 0.8)
  end

  it 'reads calibration weights from the registered live per-human runner' do
    weights = { brevity: 0.8 }
    runner = double('live calibration')
    allow(Legion::Gaia).to receive(:agent_id).and_return('mind-1')
    allow(runner).to receive(:calibration_weights).with(identity: 'alice', agent_id: 'mind-1') do
      { success: true, weights: weights.dup }
    end
    allow(Legion::Gaia).to receive(:calibration_runner_for).with(identity: 'alice', create: false).and_return(runner)
    expect(described_class.report(identity: 'alice')[:calibration_weights]).to eq(brevity: 0.8)
    weights[:brevity] = 0.4
    expect(described_class.report(identity: 'alice')[:calibration_weights]).to eq(brevity: 0.4)
    expect(described_class.report(identity: 'bob')[:calibration_weights]).to be_nil
  end

  it 'does not mislabel a node-global imprint as personal knowledge' do
    bootstrap = double('global bootstrap', imprint_active?: true, observation_count: 500)
    stub_const('Legion::Extensions::Coldstart::Helpers::Bootstrap', double(instance: bootstrap))
    expect(described_class.report(identity: 'alice')[:imprint_state]).to be_nil
  end

  it 'discloses the scoped goals and imprint together from a single current summary' do
    mind = {
      available: true, storage: 'local_sqlite', goals: [{ id: 'goal-a', focus: 'rollback' }],
      imprint: { active: true, observations_count: 7, multiplier: 3.0 }
    }
    expect(Legion::Gaia).to receive(:mind_report).once.with(identity: 'alice').and_return(mind)
    expect(Legion::Gaia).not_to receive(:mind_imprint)
    report = described_class.report(identity: 'alice')
    expect(report[:mind]).to eq(mind)
    expect(report[:imprint_state]).to eq(mind[:imprint])
    expect(report.dig(:data_locality, :mind_store)).to eq('local_sqlite')
  end

  it 'separates tentative hypotheses from learned concepts without exposing source turns or matching cues' do
    concept = {
      id: 'a' * 64, kind: 'preference', topic: 'Revisión', value: 'Detalles con ejemplos', scope: 'standing',
      source: 'explicit', confidence: 0.95, evidence_ids: %w[receipt-a receipt-b], cues: ['private cue']
    }
    candidate = concept.merge(id: 'b' * 64, value: '別の方法', source: 'inferred', evidence_ids: ['receipt-c'])
    hidden = concept.merge(id: 'c' * 64, value: 'project-only', scope: 'project')
    allow(Legion::Gaia).to receive(:mind_report).with(identity: 'alice')
                                                .and_return({ available: true, concepts: [concept, hidden],
                                                              hypotheses: [candidate], transcript: 'private turn' })
    view = described_class.report(identity: 'alice')[:mind]
    expect(view[:concepts]).to eq([concept.except(:evidence_ids, :cues).merge(tentative: false, evidence_count: 2)])
    expect(view[:hypotheses]).to eq([candidate.except(:evidence_ids, :cues).merge(tentative: true, evidence_count: 1)])
    expect(view).not_to have_key(:transcript)
  end

  it 'only presents finished verified work and withholds abandoned, project-specific or incomplete drafts' do
    draft = { title: 'Comparaison', body: 'Tableau des hypothèses', evidence_ids: ['raw-id'], prompt: 'hidden' }
    ready = {
      id: 'goal-a', stage: 'feedback', status: 'ready', verified: true, artifact: draft,
      objective: 'Comparer les choix', evidence_ids: ['proof'], actor: 'untrusted'
    }
    goals = [
      ready, ready.merge(id: 'goal-b', verified: false), ready.merge(id: 'goal-c', stage: 'work'),
      ready.merge(id: 'goal-d', status: 'abandoned'), ready.merge(id: 'goal-e', project: 'other')
    ]
    allow(Legion::Gaia).to receive(:mind_report).and_return({ available: true, pursuits: goals })
    view = described_class.report(identity: 'alice')[:mind][:pursuits]
    expect(view.map { |row| row[:id] }).to eq(%w[goal-a goal-b goal-c goal-d])
    expect(view.first[:artifact]).to eq(draft.slice(:title, :body))
    expect(view.first).to include(evidence_count: 1)
    expect(view.first.keys).not_to include(:actor, :evidence_ids)
    expect(view.drop(1).filter_map { |goal| goal[:artifact] }).to be_empty
  end

  it 'reports required checks on either goal scope without exposing the underlying request or reviewer data' do
    fields = { requires_review: true, requires_evidence: true, review_status: 'withheld',
               source_status: 'withheld', deliverable: 'checklist' }
    row = fields.merge(id: 'a' * 64, status: 'ready', stage: 'feedback', verified: false,
                       review_requirement: { claim: 'private assumption' }, evidence_requirement: { source: 'file' },
                       deliverable_requirement: { format: 'checklist', criteria: ['private instruction'] },
                       research_turns: [{ question: 'sensitive' }], artifact: { title: 'old', body: 'text' })
    allow(Legion::Gaia).to receive(:mind_report).and_return({ available: true, pursuits: [row] })
    standing = described_class.owner_records(identity: 'alice')[:pursuits].first
    expect(standing).to eq(row.slice(:id, :status, :stage, :verified).merge(fields))
    project = described_class.owner_records(identity: 'alice', project: 'gate')[:pursuits].first
    expect(project).to eq(standing.merge(scope: 'project', evidence_count: 0))
  end

  it 'retains a permitted project source refresh without opening a withheld draft' do
    row = { id: 'c' * 64, deliverable: 'checklist', requires_evidence: true, source_status: 'withheld',
            next_action: :retry, status: 'ready', stage: 'feedback', verified: false,
            artifact: { title: 'old', body: 'private' }, research_calls: [{ tool: 'private' }] }
    rows = [row, row.except(:next_action), row.merge(verified: true), row.merge(requires_evidence: false),
            row.merge(review_status: 'withheld'), row.merge(paused: true), row.merge(forget_pending: true),
            row.merge(status: 'completed', stage: 'closed'), row.merge(reason: 'unknown'),
            row.merge(outcome: 'unhelpful')]
    allow(Legion::Gaia).to receive(:mind_report).with(identity: 'alice', project: 'gate')
                                                .and_return({ available: true, pursuits: rows })
    records = described_class.owner_records(identity: 'alice', project: 'gate').fetch(:pursuits)
    expect(records.size).to eq(rows.size)
    expect(records.first).to include(next_action: :retry, verified: false, source_status: 'withheld')
    expect(records.drop(1).filter_map { |item| item[:next_action] }).to be_empty
    expect(Legion::JSON.dump(records)).not_to include('private', 'research_calls', 'artifact')
  end

  it 'offers a scoped retry only for eligible withheld checklists' do
    row = { id: 'c' * 64, deliverable: 'checklist', review_status: 'withheld', verified: false,
            reason: 'unsupported_details', next_action: 'retry', status: 'ready', stage: 'feedback',
            artifact: { title: 'old', body: 'private' }, review_basis: 'private',
            deliverable_requirement: { format: 'checklist', criteria: ['private'] } }
    completed = row.merge(status: 'completed', stage: 'closed')
    rows = [row, completed, row.merge(paused: true), row.merge(forget_pending: true),
            row.merge(deliverable: 'memo'), row.merge(reason: 'private'), row.merge(source_status: 'withheld')]
    allow(Legion::Gaia).to receive(:mind_report).and_return({ available: true, pursuits: rows })
    records = described_class.owner_records(identity: 'alice', project: 'stage')[:pursuits]
    expect(records.first).to eq(row.slice(:id, :deliverable, :review_status, :verified, :status, :stage)
                                   .merge(scope: 'project', reason: :unsupported_details, next_action: :retry,
                                          evidence_count: 0))
    expect(records[1]).to include(reason: :unsupported_details)
    expect(records[1]).not_to have_key(:next_action)
    records.drop(2).each { |hidden| expect(hidden.keys).not_to include(:reason, :next_action) }
    standing = described_class.owner_records(identity: 'alice')[:pursuits]
    expect(standing[1]).to include(reason: :unsupported_details)
    expect(standing[1].keys).not_to include(:next_action, :review_basis, :artifact)
    expect(standing[2].keys).not_to include(:next_action, :reason, :review_basis)
    expect(Legion::JSON.dump(records)).not_to include('private')
  end

  it 'keeps the reason for an unsupported bound without inventing a requested format' do
    row = { id: 'd' * 64, review_status: 'withheld', verified: false, reason: 'unsupported_details',
            next_action: 'retry', status: 'ready', stage: 'feedback' }
    goals = [row, row.merge(deliverable: 'draft'), row.merge(deliverable: 'other')]
    allow(Legion::Gaia).to receive(:mind_report).and_return({ available: true, pursuits: goals })
    [nil, 'gate'].each do |project|
      records = described_class.owner_records(identity: 'alice', project:)[:pursuits]
      expect(records.first).to include(reason: :unsupported_details, next_action: :retry)
      expect(records.first).not_to have_key(:deliverable)
      expect(records[1]).to include(reason: :unsupported_details, next_action: :retry, deliverable: 'draft')
      expect(records.last.keys).not_to include(:reason, :next_action, :deliverable)
    end
  end

  it 'discloses only supported requirement labels on a blocked project record' do
    row = { id: 'b' * 64, requires_evidence: 'not a flag', source_status: 'sensitive', review_status: 'private',
            requires_review: true, reason: 'missing_review', status: 'blocked', deliverable: 'arbitrary wording' }
    allow(Legion::Gaia).to receive(:mind_report).and_return({ available: true, pursuits: [row] })
    project = described_class.owner_records(identity: 'alice', project: 'gate')[:pursuits].first
    expect(project).to eq(id: row[:id], scope: 'project', evidence_count: 0, requires_review: true,
                          reason: :missing_review, status: 'blocked')
  end

  it 'limits source stop reasons to blocked, unheld work in both owner views' do
    row = { id: 'e' * 64, status: 'blocked', stage: 'closed', requires_evidence: true, verified: false,
            reason: 'invalid_citation', research_calls: [{ tool: 'private' }], artifact: { body: 'private' } }
    reasons = %w[missing_evidence conflicting_evidence invalid_citation]
    goals = reasons.map { |name| row.merge(reason: name) }
    goals.push(row.merge(paused: true), row.merge(forget_pending: true), row.merge(reason: 'private'))
    allow(Legion::Gaia).to receive(:mind_report).and_return({ available: true, pursuits: goals })
    [nil, 'stage'].each do |project|
      records = described_class.owner_records(identity: 'alice', project:)[:pursuits]
      expect(records.filter_map { |item| item[:reason] }).to eq(reasons.map(&:to_sym))
      expect(Legion::JSON.dump(records)).not_to include('private', 'research_calls', 'artifact')
    end
  end

  it 'returns just the availability and reason when access is unavailable' do
    allow(Legion::Gaia).to receive(:mind_report)
      .and_return({ available: false, reason: :unavailable, goals: [{ id: 'stale' }] })
    expect(described_class.mind_summary(identity: 'alice')).to eq(available: false, reason: :unavailable)
  end

  it 'lets the owner inspect held concepts and goals without offering paused work or publishing drafts' do
    concept = { id: 'a' * 64, scope: 'standing', topic: 'Priorité', value: 'Compatibilité', forget_pending: true }
    goal = {
      id: 'goal-a', status: 'ready', stage: 'feedback', verified: true, why: 'Prior feedback',
      steps: ['Check records'], criteria: ['Find a mismatch'], constraint_count: 2, replans: 1,
      outcome: 'helpful', artifact: { title: 'Draft', body: 'Private work' }
    }
    held = goal.merge(forget_pending: true)
    dependent = goal.merge(id: 'goal-b', paused: true)
    understanding = { status: 'interpreted', reason: nil, interpreted: 4, fallback: 1 }
    summary = {
      available: true, concepts: [concept], hypotheses: [concept.merge(id: 'b' * 64)], pursuits: [held, dependent],
      selected_pursuit: goal, preparations: [{ goal_id: goal[:id] }, { goal_id: dependent[:id] }],
      understanding: understanding.merge(raw_input: 'private', draft: 'private')
    }
    allow(Legion::Gaia).to receive(:mind_report).and_return(summary)
    view = described_class.report(identity: 'alice').fetch(:mind)
    expect(view[:concepts].first).to include(forget_pending: true, value: 'Compatibilité')
    expect(view[:hypotheses].first).to include(forget_pending: true, tentative: true)
    expect(view[:pursuits]).to eq([held.except(:artifact), dependent.except(:artifact)])
    expect(view[:selected_pursuit]).to be_nil
    expect(view[:preparations]).to be_empty
    expect(view[:understanding]).to eq(understanding)
    expect(summary[:preparations].size).to eq(2)
    receipt = described_class.feedback_view(result: { recorded: true, goal: goal }, outcome: 'helpful')
    expect(receipt[:goal]).not_to have_key(:artifact)
  end

  it 'blocks disclosure, imprint reads, and any private response details during memory lockdown' do
    allow(Legion::Gaia).to receive(:private_capability?).with(capability: :read).and_return(false)
    expect(Legion::Gaia).not_to receive(:mind_imprint)
    expect(Legion::Gaia::BondRegistry).not_to receive(:entry)
    expect(Legion::Gaia::BondRegistry).not_to receive(:blocked?)
    expect(Legion::Gaia).not_to receive(:mind_report)
    expect(described_class.report(identity: 'alice')).to eq(available: false, reason: :contained)
    expect(described_class.mind_summary(identity: 'alice')).to eq(available: false, reason: :contained)
    expect(described_class.fetch_imprint_state(identity: 'alice')).to be_nil
    result = { recorded: true, goal: { id: 'private' } }
    expect(described_class.feedback_view(result: result, outcome: 'helpful')).to eq(recorded: true)
  end

  it 'never queries a revoked relationship or exposes its pending private state' do
    Legion::Gaia::BondRegistry.record_bond_state!(identity: 'alice', state: :revoked)
    expect(Legion::Gaia).not_to receive(:mind_imprint)
    expect(Legion::Gaia).not_to receive(:mind_report)
    expect(described_class.report(identity: 'alice')).to eq(available: false, reason: :identity_blocked)
    expect(described_class.fetch_imprint_state(identity: 'alice')).to be_nil
  end

  it 'rejects plugins that cannot accept an explicit imprint owner' do
    global = Object.new
    global.define_singleton_method(:imprint_state_for) { |**| { active: true, observations_count: 12 } }
    registry = double('registry')
    allow(registry).to receive(:runner_instances_for).with(identity: 'alice').and_return(global: global)
    allow(Legion::Gaia).to receive(:registry).and_return(registry)
    expect(described_class.fetch_imprint_state(identity: 'alice')).to be_nil
  end

  it 'reports prediction accuracy from the same live prediction runner and leaves unavailable state unknown' do
    registry = double('registry')
    allow(Legion::Gaia).to receive(:agent_id).and_return('mind-1')
    prediction = Object.new
    prediction.define_singleton_method(:prediction_accuracy) do |identity:, agent_id:, **|
      raise 'wrong owner' unless identity == 'alice' && agent_id == 'mind-1'

      { accuracy: 0.75, total_outcomes: 4, pending: 'private', conversation_id: 'private' }
    end
    allow(registry).to receive(:runner_instances_for).with(identity: 'alice')
                                                     .and_return(Prediction_Prediction: prediction)
    allow(registry).to receive(:runner_instances_for).with(identity: 'bob').and_return({})
    allow(Legion::Gaia).to receive(:registry).and_return(registry)
    expect(described_class.report(identity: 'alice')[:prediction_accuracy]).to eq(accuracy: 0.75, total_outcomes: 4)
    expect(described_class.report(identity: 'bob')[:prediction_accuracy]).to be_nil
  end

  it 'does not use a global predictor or report a default accuracy before measured outcomes' do
    allow(Legion::Gaia).to receive(:agent_id).and_return('mind-1')
    predictor = Object.new
    predictor.define_singleton_method(:prediction_accuracy) do |identity:, agent_id:, **|
      { accuracy: 1.0, total_outcomes: 0, identity: identity, agent_id: agent_id }
    end
    allow(Legion::Gaia::Anticipation).to receive(:inference_runner).and_return(predictor)
    expect(described_class.report(identity: 'alice')[:prediction_accuracy]).to be_nil
    legacy = Object.new
    legacy.define_singleton_method(:prediction_accuracy) { |**| { total_outcomes: 9, accuracy: 0.88 } }
    allow(Legion::Gaia::Anticipation).to receive(:inference_runner).and_return(legacy)
    expect(described_class.report(identity: 'alice')[:prediction_accuracy]).to be_nil
  end

  it 'distinguishes local persistence from external processing and managed deletion scope' do
    stub_const('Legion::Apollo::Local', double(started?: false))
    report = described_class.report(identity: 'alice')
    expect(report[:data_locality]).to include(partner_store: :memory_only, mind_store: :unavailable,
                                              external_processing: :deployment_dependent)
    expect(report[:deletion_scope]).to eq(:gaia_managed_state)
  end

  it 'requires a human identity instead of returning a global view' do
    expect(described_class.report(identity: nil)).to eq(available: false, reason: :missing_identity)
  end
end

RSpec.describe Legion::Gaia::Disclosure, 'live relationship imprint' do
  include_context 'a verified GAIA partnership'

  it 'distinguishes an unfamiliar person from a bootstrapped owner with no conversations' do
    expect(Legion::Gaia.mind_imprint(identity: person)).to be_nil
    expect(Legion::Gaia.bootstrap_owner(identity: person)).to include(success: true, observations: 0)
    expected = report.fetch(:imprint)
    expect(expected).to include(observations_count: 0, calibration_state: :not_started)
    expect(Legion::Gaia).not_to receive(:mind_report)
    expect(described_class.fetch_imprint_state(identity: person)).to eq(expected)
  end

  it 'rechecks the live owner and current policy without constructing reports for advice' do
    policy = { coldstart: { imprint_entropy_baseline: 1, imprint_ramp_length: 1 } }
    Legion::Settings.with_overlay(extensions: policy) do
      submit(text: 'For releases, check rollback first.', id: 'first')
      first = report.fetch(:imprint)
      expect(first).to include(observations_count: 1, active: true)
      expect(Legion::Gaia).not_to receive(:mind_report)
      expect(Legion::Gaia.mind).not_to receive(:report)
      expect(described_class.fetch_imprint_state(identity: person)).to eq(first)
      offer = advice(id: 'first')
      scope = { identity: person, conversation_id: 'c', exchange_id: 'first', context_key: 'global' }
      expect(Legion::Gaia.advisory_current?(advisory_id: offer.fetch(:advisory_id), **scope)).to be(true)
      submit(text: 'Now check this release.', id: 'second')
      expect(described_class.fetch_imprint_state(identity: person)).to include(observations_count: 2, active: false)
      expect(Legion::Gaia.mind_imprint(identity: 'other')).to be_nil
      Legion::Settings.with_overlay(gaia: { learning: { enabled: false } }) do
        expect(Legion::Gaia.mind_imprint(identity: person)).to be_nil
      end
    end
  end

  it 'reads the new binding after restart and rejects a retained reader from the previous installation' do
    submit(text: 'Hello from the orchard.')
    reader = Legion::Gaia.mind
    restart(id: 'another-installation')
    expect(reader.imprint_state(identity: person)).to be_nil
    expect(Legion::Gaia.mind_imprint(identity: person)).to be_nil
    restart
    expect(Legion::Gaia.mind_imprint(identity: person)).to eq(report.fetch(:imprint))
  end
end
