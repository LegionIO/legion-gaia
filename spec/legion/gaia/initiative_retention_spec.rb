# frozen_string_literal: true

require 'spec_helper'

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

  before do
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:structured) do |messages:, **|
      input = Legion::JSON.load(messages.last.fetch(:content))
      { valid: true, data: response(input: input) }
    end
  end

  def response(input:, **)
    return examples.fetch(input[:stage].to_sym) if input[:stage]
    return { checks: input[:candidates].map { |row| { ref: row[:ref], supported: true } } } if input[:candidates]

    human = input.fetch(:human)
    title = topics.find { |name| human.include?("de #{name}.") }
    item = { kind: 'need', scope: 'standing', action: 'assert', topic: "#{title} ensayo",
             value: "Preparar las cañas del oboe para la orquesta de #{title}.", ref: '',
             cues: ['oboe', 'orquesta', title], source: 'explicit', confidence: 0.98, evidence: human }
    { domain: 'general', topic: 'orquesta', cues: ['ensayo'], preferences: [], signals: [],
      concepts: [item], relevant_ids: [] }
  end

  def introduce(number)
    text = 'Me hace falta una lista para la orquesta con las cañas de repuesto del oboe ' \
           "antes del ensayo de #{topics.fetch(number)}."
    submit(text: text, thread: "conversation-#{number}", id: "request-#{number}")
    report[:selected_pursuit]
  end

  def close_goal(goal, outcome: 'resolved', **)
    unless outcome == 'resolved'
      %i[planned drafted ready].each do |stage|
        expect(IndividualityDemo.idle_tick[:initiative]).to include(status: stage)
      end
    end
    result = described_class.record_goal_feedback(identity: person, goal_id: goal.fetch(:id), outcome: outcome,
                                                  evidence_id: "feedback-#{goal[:id]}")
    expect(result).to include(recorded: true)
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
    expect(introduce(18)[:approach]).to eq(first[:approach])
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
