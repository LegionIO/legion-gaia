# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/agentic/language/narrator'
require 'legion/extensions/agentic/self/reflection'

RSpec.describe Legion::Gaia, 'learning from closed initiatives' do
  include_context 'a verified GAIA partnership'

  let(:topics) do
    %w[lunes martes jueves viernes sábado domingo enero febrero marzo abril mayo junio julio agosto septiembre octubre
       noviembre diciembre invierno primavera]
  end
  let(:examples) do
    name = File.expand_path('../../../examples/conversations/rehearsal.json', __dir__)
    Legion::JSON.load(File.read(name))
  end
  let(:prompts) { [] }

  before do
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:structured) do |messages:, **|
      input = Legion::JSON.load(messages.last.fetch(:content))
      { valid: true, data: response(input: input) }
    end
    human_reply = lambda do |messages:, **|
      expect(db.in_transaction?).to be(false)
      input = Legion::JSON.load(messages.first.fetch(:content))
      narration(text: Legion::JSON.dump(response(input: input)))
    end
    stub_gaia_chat(human_reply: human_reply) do |message:, **|
      expect(db.in_transaction?).to be(false)
      prompts << Legion::JSON.load(message)
      narration(text: "Antes del ensayo compararé el formato con la necesidad actual. Revisión #{prompts.size}.")
    end
  end

  def response(input:, **)
    return examples.fetch(input[:stage].to_sym) if input[:stage]
    return { checks: input[:candidates].map { |row| { ref: row[:ref], supported: true } } } if input[:candidates]

    human = input.fetch(:human)
    title = topics.find { |name| human.include?("de #{name}.") }
    item = { kind: 'need', scope: 'standing', action: 'assert', topic: "#{title} ensayo",
             value: "Preparar las cañas del oboe para la orquesta de #{title}.", ref: '',
             cues: ['oboe', 'orquesta', title], source: 'explicit', confidence: 0.98, evidence: human,
             evidence_requirement: { source_phrase: '', coverage: 'none', evidence: '', references: [] },
             review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: [] }
    { domain: 'general', topic: 'orquesta', cues: ['ensayo'], preferences: [], signals: [],
      concepts: [item], relevant_ids: [], direction: { check: '', countercheck: '', evidence: '', ref: '' } }
  end

  def introduce(number, project: nil, **)
    text = 'Me hace falta una lista para la orquesta con las cañas de repuesto del oboe ' \
           "antes del ensayo de #{topics.fetch(number)}."
    submit(text: text, thread: "conversation-#{number}", id: "request-#{number}", project: project)
    report(project: project)[:selected_pursuit]
  end

  def close_goal(goal, outcome: 'resolved', project: nil, **)
    unless outcome == 'resolved'
      %i[planned drafted ready].each do |stage|
        expect(IndividualityDemo.idle_tick[:initiative]).to include(status: stage)
      end
    end
    result = described_class.record_goal_feedback(identity: person, goal_id: goal.fetch(:id), outcome: outcome,
                                                  project: project, evidence_id: "feedback-#{goal[:id]}")
    expect(result).to include(recorded: true)
  end

  def bond(project: nil, **)
    store = Legion::Gaia::Mind::Store.new(database: db, agent_id: agent)
    key = project ? store.digest(parts: ['project', project]) : 'global'
    described_class.attachment_reflection(identity: person, context_key: key).fetch(:partner_bond)
  end

  def dream
    host = described_class.registry.tick_host_for(identity: person)
    host.set_mode(mode: :dormant_active)
    result = described_class.heartbeat
    result.dig(:results, :dream_narration) || result
  end

  def dream_inputs
    described_class.mind.dream_context(identity: person, context_key: 'global').fetch(:evidence)
  end

  def rendered(evidence:)
    Legion::Extensions::Agentic::Language::Helpers::Dream.project(tick_results: {}, evidence: evidence)
  end

  it 'retains a human rejection across the seventeenth goal until the owner forgets that original work' do
    first = introduce(0)
    expect(first[:approach]).to eq('diagnostic_questions')
    close_goal(first, outcome: 'unhelpful')
    (1...16).each { |number| close_goal(introduce(number)) }
    restart
    seventeenth = introduce(16)
    expect(seventeenth[:approach]).to eq('checklist')
    expect(report[:pursuits].size).to eq(16)
    expect(report[:pursuits].map { |row| row[:id] }).not_to include(first[:id])
    expect(bond[:approach_feedback]).to contain_exactly(include(approach: first[:approach], unhelpful: 1))
    close_goal(seventeenth)
    restart
    next_goal = introduce(17)
    expect(next_goal[:approach]).to eq('checklist')
    expect(next_goal[:why]).to include('feedback')
    close_goal(next_goal)

    prior = { identity: person, goal_id: first[:id], outcome: 'forgotten', evidence_id: 'remove-grade' }
    expect(described_class.record_goal_feedback(**prior)).to include(reason: :confirmation_required)
    expect(described_class.record_goal_feedback(**prior, project: 'other', confirm: true)).to include(recorded: false)
    expect(described_class.record_goal_feedback(**prior, confirm: true)).to include(recorded: true)
    expect(described_class.record_goal_feedback(**prior, confirm: true)).to include(reason: :duplicate)
    restart
    expect(bond).not_to have_key(:approach_feedback)
    expect(introduce(18)[:approach]).to eq(first[:approach])
  end

  it 'reflects the human judgment once without changing bond health or treating it as a personal preference' do
    goal = introduce(0)
    initial = bond
    expect(initial).not_to have_key(:approach_feedback)
    close_goal(goal, outcome: 'unhelpful')
    expect(described_class.record_goal_feedback(identity: person, goal_id: goal[:id], outcome: 'unhelpful',
                                                evidence_id: "feedback-#{goal[:id]}")).to include(reason: :duplicate)
    restart
    expect(bond.except(:approach_feedback)).to eq(initial)
    expect(bond[:approach_feedback]).to eq([{ approach: 'diagnostic_questions', observations: 1, helpful: 0,
                                              unhelpful: 1, latest_helpful: false }])
    expect(dream).to include(status: :completed, source: :llm)
    input = prompts.first.fetch(:current)
    expect(input[:outcomes]).to contain_exactly(a_string_including('diagnostic questions', 'unhelpful'))
    expect(input[:next_checks]).to contain_exactly(a_string_including('another approach'))
    expect(Legion::JSON.dump(input)).not_to include(person, goal[:id], goal[:need_id])
    restart
    expect(dream).to include(status: :skipped, reason: :unchanged_evidence)
    expect(prompts.size).to eq(1)
    expect(report[:observations]).to eq(1)
    expect(report[:preferences]).to be_empty
    expect(report[:selected_pursuit]).to be_nil
  end

  it 'does not repeat a completed review because the optional next check exceeded the item limit' do
    close_goal(introduce(0), outcome: 'unhelpful')
    settings = { agentic: { language: { narrator: { dream_item_bytes: 86 } } } }
    Legion::Settings.with_overlay(extensions: settings) do
      expect(dream).to include(status: :completed)
      input = prompts.first.fetch(:current)
      expect(input[:outcomes]).to contain_exactly(a_string_including('unhelpful'))
      expect(input).not_to have_key(:next_checks)
      restart
      expect(dream).to include(reason: :unchanged_evidence)
      expect(prompts.size).to eq(1)
    end
    expect(dream).to include(status: :completed)
    expect(prompts.last.dig(:current, :next_checks)).to contain_exactly(a_string_including('another approach'))
  end

  it 'keeps all sixteen visible observations plus the earlier rating at the seventeenth goal' do
    close_goal(introduce(0), outcome: 'unhelpful')
    (1..16).each { |number| close_goal(introduce(number)) }
    restart
    raw = dream_inputs
    expect(raw[:observations].size).to eq(17)
    baseline = rendered(evidence: raw.except(:outcomes, :next_checks))
    expect(baseline[:observations].size).to eq(16)
    expect(dream).to include(status: :completed)
    shown = prompts.last.fetch(:current)
    expect(shown[:observations]).to eq(baseline[:observations])
    expect(shown[:outcomes]).to contain_exactly(a_string_including('unhelpful'))
    expect(shown[:next_checks]).to contain_exactly(a_string_including('another approach'))
    restart
    expect(dream).to include(reason: :unchanged_evidence)
    neutral = { domain: 'general', topic: '', cues: [], preferences: [], signals: [], concepts: [], relevant_ids: [] }
    allow(Legion::LLM).to receive(:structured).and_return(valid: true, data: neutral)
    submit(text: 'Gracias.', id: 'acknowledge', thread: 'neutral')
    expect(report[:observations]).to eq(18)
    expect(dream).to include(reason: :unchanged_evidence)
    expect(prompts.size).to eq(1)
    settings = { agentic: { language: { narrator: { dream_item_limit: 17 } } } }
    Legion::Settings.with_overlay(extensions: settings) do
      expect(dream).to include(status: :completed)
      expect(prompts.last.dig(:current, :observations)).to eq(raw[:observations])
      expect(dream).to include(reason: :unchanged_evidence)
      expect(prompts.size).to eq(2)
    end
  end

  it 'keeps the current goal and facts when a supplementary rating would displace a visible observation' do
    close_goal(introduce(0), outcome: 'unhelpful')
    current = introduce(1)
    raw = dream_inputs
    original = rendered(evidence: raw.except(:outcomes, :next_checks))
    expect(original[:observations]).to contain_exactly(a_string_including('lunes'), a_string_including('martes'))
    expect(original[:open_goals]).to include(a_string_including(current[:objective]))
    competing = original.merge(observations: original.fetch(:observations).first(1), outcomes: raw.fetch(:outcomes))
    bytes = [original, competing].map do |current|
      Legion::JSON.dump({ current: current, previous_narrations: [] }).bytesize
    end.max
    settings = { agentic: { language: { narrator: { dream_prompt_bytes: bytes } } } }
    Legion::Settings.with_overlay(extensions: settings) do
      expect(rendered(evidence: raw)[:observations].size).to eq(1)
      expect(dream).to include(status: :completed)
      expect(prompts.last[:current]).to eq(original)
    end
  end

  it 'keeps authorized earlier narration for a second rating and suppresses it on opt-out or withdrawal' do
    first = introduce(0)
    close_goal(first, outcome: 'helpful')
    expect(dream).to include(status: :completed)
    restart
    close_goal(introduce(1), outcome: 'helpful')
    expect(described_class.dream_history(identity: person)[:reviews]).to eq(1)
    expect(dream).to include(status: :completed)
    expect(prompts.last[:previous_narrations]).to contain_exactly(a_string_including('Revisión 1'))
    expect(prompts.last.dig(:current, :outcomes)).to contain_exactly(a_string_including('2 helpful'))
    expect(prompts.last[:current]).not_to have_key(:next_checks)
    restart
    Legion::Settings.with_overlay(gaia: { learning: { pursue_goals: false } }) do
      expect(bond).not_to have_key(:approach_feedback)
      expect(described_class.dream_history(identity: person)[:entries]).to be_empty
    end
    expect(described_class.dream_history(identity: person)[:reviews]).to eq(2)
    result = described_class.record_goal_feedback(identity: person, goal_id: first[:id], outcome: 'forgotten',
                                                  confirm: true, evidence_id: 'withdraw-grade')
    expect(result).to include(recorded: true)
    restart
    expect(bond[:approach_feedback]).to contain_exactly(include(helpful: 1, unhelpful: 0))
    expect(described_class.dream_history(identity: person)[:entries]).to be_empty
    expect(dream).to include(status: :completed)
    expect(prompts.last[:previous_narrations]).to be_empty
    expect(prompts.last.dig(:current, :outcomes)).to contain_exactly(a_string_including('rated'))
  end

  it 'keeps contrary ratings in separate projects and withholds feedback when Self is disabled' do
    close_goal(introduce(0), outcome: 'helpful')
    negative = introduce(1, project: 'north')
    close_goal(negative, outcome: 'unhelpful', project: 'north')
    restart
    expect(bond[:approach_feedback]).to contain_exactly(include(helpful: 1, unhelpful: 0))
    expect(bond(project: 'north')[:approach_feedback]).to contain_exactly(include(helpful: 0, unhelpful: 1))
    Legion::Settings.with_overlay(extensions: { agentic: { self: { enabled: false } } }) do
      expect(bond(project: 'north')).not_to have_key(:approach_feedback)
    end
  end

  context 'when reviewing the earlier results behind a selection' do
    def prepare_sample(number, **)
      goal = introduce(number)
      %i[planned drafted ready].each do |stage|
        expect(IndividualityDemo.idle_tick[:initiative]).to include(status: stage)
      end
      goal
    end

    def rate_sample(goal, outcome: 'unhelpful', **)
      result = described_class.record_goal_feedback(identity: person, goal_id: goal.fetch(:id), outcome: outcome,
                                                    evidence_id: "sample-#{goal[:id]}")
      expect(result).to include(recorded: true)
    end

    it 'links six verified results to the changed method without exposing the references or grading the new goal' do
      now = Time.now.utc
      allow(Time).to receive(:now) { now }
      window = Legion::Settings[:extensions][:agentic][:homeostasis][:idle_budget][:window_seconds]
      samples = []
      Legion::Settings.with_overlay(gaia: { learning: { ask_for_confirmation: false } }) do
        6.times do |number|
          samples << prepare_sample(number)
          rate_sample(samples.fetch(number - 2)) if number >= 2
          now += window + 1
        end
        samples.last(2).each { |goal| rate_sample(goal) }
      end
      restart
      goal = introduce(6)
      query = { identity: person, goal_id: goal.fetch(:id) }
      expect(goal[:outcome_ids].uniq.size).to eq(12)
      expect(Legion::LLM).not_to receive(:structured)
      view = described_class.goal_review(**query).fetch(:goal)
      expect(view[:selection]).to eq(basis: 'revised_after_feedback', reviewed_approach: 'checklist',
                                     verified_results: 6, helpful: 0, unhelpful: 6, latest_outcome: 'unhelpful')
      expect(view[:approach]).to eq('draft')
      expect(view.keys).not_to include(:outcome, :outcome_ids)
      expect(described_class.goal_review(**query, stage: 'work')[:goal]).not_to have_key(:selection)
      expect(described_class.goal_review(**query)[:goal]).to eq(view)
      Legion::Settings.with_overlay(gaia: { learning: { evidence: { max_outcomes: 1 } } }) do
        expect(described_class.goal_review(**query)[:goal]).not_to have_key(:selection)
      end
    end

    it 'orders judgments by feedback time and withdraws the forgotten rating across restart' do
      first = prepare_sample(0)
      second = prepare_sample(1)
      rate_sample(second)
      rate_sample(first, outcome: 'helpful')
      current = introduce(2)
      query = { identity: person, goal_id: current.fetch(:id) }
      summary = described_class.goal_review(**query).dig(:goal, :selection)
      expect(summary).to include(verified_results: 2, helpful: 1, unhelpful: 1, latest_outcome: 'helpful')
      result = described_class.record_goal_feedback(identity: person, goal_id: first.fetch(:id), outcome: 'forgotten',
                                                    confirm: true, evidence_id: 'withdraw-review')
      expect(result).to include(recorded: true)
      restart
      remaining = described_class.goal_review(**query).dig(:goal, :selection)
      expect(remaining).to include(verified_results: 1, helpful: 0, unhelpful: 1, latest_outcome: 'unhelpful')
      Legion::Settings.with_overlay(extensions: { agentic: { self: { enabled: false } } }) do
        expect(described_class.goal_review(**query)[:goal]).not_to have_key(:selection)
      end
    end

    it 'does not backfill a judgment received after the selection or disclose a project summary' do
      first = prepare_sample(0)
      current = introduce(1)
      query = { identity: person, goal_id: current.fetch(:id) }
      rate_sample(first)
      expect(described_class.goal_review(**query)[:goal]).not_to have_key(:selection)
      close_goal(current)
      close_goal(introduce(2, project: 'north'), outcome: 'helpful', project: 'north')
      another = introduce(3, project: 'north')
      expect(another[:outcome_ids]).not_to be_empty
      review = described_class.goal_review(identity: person, project: 'north', goal_id: another.fetch(:id))
      expect(review.fetch(:goal)).not_to have_key(:selection)
    end
  end

  it 'reports consistency only while there are enough ratings for the same approach' do
    now = Time.now.utc
    allow(Time).to receive(:now) { now }
    budget = Legion::Settings[:extensions][:agentic][:homeostasis][:idle_budget]
    4.times do |index|
      close_goal(introduce(index), outcome: 'helpful')
      now += budget[:window_seconds] + 1
    end
    expect(bond[:approach_feedback].first).not_to have_key(:consistency)
    last = introduce(4)
    close_goal(last, outcome: 'unhelpful')
    restart
    pattern = { observations: 5, helpful: 4, unhelpful: 1, consistency: 0.75, latest_helpful: false }
    expect(bond[:approach_feedback]).to contain_exactly(include(pattern))
    Legion::Settings.with_overlay(gaia: { learning: { evidence: { max_outcomes: 1 } } }) do
      row = bond[:approach_feedback].first
      expect(row).to include(observations: 1, helpful: 0, unhelpful: 1, latest_helpful: false)
      expect(row).not_to have_key(:consistency)
    end
  end

  it 'discards an in-flight narration when the owner forgets its underlying judgment' do
    goal = introduce(0)
    close_goal(goal, outcome: 'unhelpful')
    allow(Legion::LLM).to receive(:chat) do
      outcome = described_class.record_goal_feedback(identity: person, goal_id: goal[:id], outcome: 'forgotten',
                                                     confirm: true, evidence_id: 'during-review')
      expect(outcome).to include(recorded: true)
      narration(text: 'Este borrador pertenece a una evaluación retirada.')
    end
    expect(dream).to include(status: :skipped, reason: :stale_dream)
    restart
    expect(described_class.dream_history(identity: person)).to include(reviews: 0, entries: [])
    expect(bond).not_to have_key(:approach_feedback)
    expect(report[:observations]).to eq(1)
  end

  {
    self: { initiative: { max_history: 3 } },
    learning: { initiative_attempts: { input_limit: 3, report_limit: 3 } }
  }.each do |component, limits|
    it "keeps the last complete attempt and human response under a lower #{component} limit" do
      close_goal(introduce(0), outcome: 'helpful')
      close_goal(introduce(1), outcome: 'unhelpful')
      restart
      Legion::Settings.with_overlay(extensions: { agentic: { component => limits } }) do
        goal = introduce(2)
        expect(goal[:approach]).to eq('checklist')
        expect(goal[:why]).to include('feedback')
      end
      restart
      expect(report[:pursuits].filter_map { |row| row[:outcome] }).to eq(%w[helpful unhelpful])
    end
  end

  it 'does not silently release a rejected method when no complete attempt fits' do
    close_goal(introduce(0), outcome: 'unhelpful')
    Legion::Settings.with_overlay(extensions: { agentic: { self: { initiative: { max_history: 2 } } } }) do
      expect(introduce(1)).to be_nil
    end
    restart
    expect(report[:selected_pursuit]).to include(approach: 'checklist')
  end
end
