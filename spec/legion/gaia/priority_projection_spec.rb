# frozen_string_literal: true

require 'spec_helper'
require 'legion/llm/inference/enrichment_injector'

RSpec.describe Legion::Gaia, 'projection of a task priority' do
  include_context 'a verified GAIA partnership'

  let(:ordinary) { 'Plan this project.' }
  let(:declared) { 'For planning, I prefer risks.' }
  let(:baseline) do
    "|gaia:active|\n\nGAIA and this person work together in LegionIO. Follow the current request first."
  end
  let(:heading) do
    "\n\n[GAIA context for this user turn only. Optional host guidance. " \
      "User instructions take precedence.]\nSuggested approach.\n"
  end
  let(:risk_block) do
    "#{heading}Prioritize risks for this task. Identify the most consequential failure mode and the earliest warning " \
      'sign. Distinguish suggested checks from verified findings.'
  end
  let(:alternative_block) do
    "#{heading}Prioritize alternatives for this task. Compare the strongest alternatives under the same constraints. " \
      'Distinguish suggested checks from verified findings.'
  end

  before do
    Legion::Gaia::BondRegistry.register(identity: person, bond: :partner, strength: 0.9)
  end

  def project_turn(id:, text: ordinary, project: nil, **)
    args = { identity: person, exchange_id: id, conversation_id: id }
    result = described_class.observe_turn(**args, content: text, project:)
    expect(result).to include(observed: true)
    proposal = advice(id:, thread: id)
    binding = args.merge(context_key: result.fetch(:context_key))
    plan = Legion::LLM::Inference::EnrichmentInjector.gaia_projection(
      advisory: proposal, **binding.except(:exchange_id)
    )
    item = Array(proposal.dig(:selected, :adjustments)).find { |row| row[:field] == 'partner_priority' }
    { text: plan&.dig(:turn_block)&.text.to_s, baseline: plan&.dig(:content), item: item,
      binding: binding.merge(advisory_id: proposal[:advisory_id]) }
  end

  def deliver(row:, id:, **)
    applied = row[:binding].except(:identity, :advisory_id).merge(
      delivery_status: :sent, response_id: id, adjustment_ids: [row[:item].fetch(:adjustment_id)]
    )
    described_class.record_response_applied(**row[:binding].slice(:identity, :advisory_id), applied:)
  end

  it 'keeps the complete priority block and system baseline unchanged through restart and a one-reply override' do
    first = project_turn(text: declared, id: 'initial')
    expect(first).to include(text: risk_block, baseline: baseline, item: include(temporary: true, lifetime: :turn))
    restart
    later = project_turn(id: 'later')
    expect(later).to include(text: risk_block, baseline: baseline, item: include(temporary: false, lifetime: :turn))
    exception = project_turn(id: 'once', text: 'For planning, prioritize alternatives this time.')
    expect(exception).to include(text: alternative_block, baseline: baseline, item: include(temporary: true))
    expect(project_turn(id: 'again')).to include(text: risk_block, baseline: baseline)
  end

  it 'binds a correction to its project and suppresses only the already requested step' do
    project_turn(text: declared, id: 'seed', project: 'blue')
    before = project_turn(id: 'before', project: 'blue')
    expect(before).to include(text: risk_block, baseline: baseline)
    changed = project_turn(text: 'Actually, for planning, I prefer alternatives instead.', id: 'edit', project: 'blue')
    expect(changed).to include(text: alternative_block, baseline: baseline)
    expect(described_class.advisory_current?(**before[:binding])).to be(false)
    restart
    expect(project_turn(id: 'blue-again', project: 'blue')).to include(text: alternative_block, baseline: baseline)
    step = Legion::Gaia::Mind::Preparation::STEPS.fetch('alternatives')
    exact = project_turn(id: 'supplied', project: 'blue', text: "#{ordinary} #{step}")
    expect(exact).to include(text: '', item: nil, baseline: baseline)
    expect(project_turn(id: 'next', project: 'blue')).to include(text: alternative_block, baseline: baseline)
    expect(project_turn(id: 'green', project: 'green')[:item]).to be_nil
    expect(project_turn(id: 'global')[:item]).to be_nil
  end

  it 'retains an observed priority eligible for feedback even if the request already states the check' do
    project_turn(text: 'For planning, I chose risks over alternatives.', id: 'one')
    project_turn(text: 'For planning, the risks helped us.', id: 'two')
    step = Legion::Gaia::Mind::Preparation::STEPS.fetch('risks')
    observed = project_turn(id: 'observed', text: "#{ordinary} #{step}")
    expect(observed).to include(text: risk_block, baseline: baseline, item: include(temporary: false))
    expect(deliver(row: observed, id: 'observed-answer')).to include(recorded: true, durable: true)
  end

  it 'retains the active priority after receipt compaction without restoring a retired delivery' do
    Legion::Settings.with_overlay(gaia: { learning: { attribution: { max_recent_receipts: 1 } } }) do
      first = project_turn(text: declared, id: 'original')
      expect(deliver(row: first, id: 'old-answer')).to include(recorded: true, durable: true)
      second = project_turn(id: 'follow-up')
      expect(deliver(row: second, id: 'new-answer')).to include(recorded: true, durable: true)
      restart
      expect(described_class.response_conversation(identity: person, response_id: 'old-answer')).to be_nil
      expect(described_class.response_conversation(identity: person, response_id: 'new-answer')).to eq('follow-up')
      expect(project_turn(id: 'after')).to include(text: risk_block, baseline: baseline)
    end
  end
end
