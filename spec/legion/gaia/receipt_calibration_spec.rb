# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia, 'calibration from a confirmed reply' do
  include_context 'a verified GAIA partnership'

  let(:ledger) { Legion::Gaia::ResponseAttribution }
  let(:opening) { 'When does the garden open?' }
  let(:contact) { { identity: person, conversation_id: 'garden' } }

  before { Legion::Gaia::BondRegistry.register(identity: person, bond: :partner, strength: 0.9) }

  def deliver(habit: false, host: false, &)
    rule = nil
    if habit
      rule = Legion::Gaia::BehavioralSynapse.crystallize(identity: person, domain: 'tone',
                                                         directive: 'Be direct', origin: 'explicit')
    else
      submit(text: 'I prefer detailed answers.', thread: 'profile')
    end
    history = ->(**) { [] } if host
    described_class.observe_turn(**contact, content: opening, exchange_id: 'first', event_key: 'a' * 64,
                                            cold_human: host, &history)
    proposal = advice(thread: 'garden', id: 'first')
    selection = proposal.fetch(:selected)
    adjustment = selection[:adjustments].find { |row| row[:field] == :system_prompt }
    applied = { conversation_id: 'garden', exchange_id: 'first', response_id: 'answer',
                delivery_status: :sent, context_key: selection[:context_key],
                adjustment_ids: [adjustment.fetch(:adjustment_id)] }
    applied[:behavioral_synapse_ids] = [rule.fetch(:id)] if habit
    result = described_class.record_response_applied(identity: person, advisory_id: proposal[:advisory_id],
                                                     applied: applied, &)
    expect(result).to include(recorded: true, durable: true)
    expect(Legion::JSON.dump(result)).not_to include(opening, 'I prefer detailed answers.')
  end

  def react(text:, id: 'next', **, &)
    described_class.observe_turn(**contact, content: text, exchange_id: id, in_reply_to: 'answer', **, &)
  end

  def grades(domain)
    runner = described_class.calibration_runner_for(identity: person)
    stats = runner.calibration_stats(identity: person, agent_id: agent)
    stats[:history_counts].fetch("#{domain}_adjustment", 0)
  end

  ['Thanks.', 'That worked.', 'Great!', 'Success.', 'That was helpful.'].each do |text|
    it "keeps the verbosity receipt available after #{text}" do
      deliver
      restart
      expect(react(text: text)).to include(observed: true, learned: false, evidence_changes: [])
      expect(grades('verbosity')).to eq(0)
      expect(ledger.status_for(identity: person)).to include(pending: 1, completed: 0)
      restart
      result = react(text: 'Actually, I prefer short answers.', id: 'correction',
                     corrected_constraint: 'Use brief answers', domain: 'verbosity')
      expect(result[:evidence_changes]).to include(:feedback)
      expect(grades('verbosity')).to eq(1)
      expect(ledger.status_for(identity: person)).to include(pending: 0, completed: 1)
    end
  end

  it 'does not transfer a correction about another domain to verbosity' do
    deliver
    react(text: 'Actually, use a table.', corrected_constraint: 'Use a table', domain: 'format')
    expect(grades('verbosity')).to eq(0)
    expect(grades('format')).to eq(0)
  end

  it 'keeps courtesy separate from a later helpfulness judgment on a delivered habit' do
    deliver(habit: true)
    expect(react(text: 'Thanks.', feedback_scope: :usefulness)).to include(observed: true, learned: false)
    expect(react(text: 'Thanks for your help.', id: 'gratitude')).to include(observed: true, learned: false)
    expect(grades('tone')).to eq(0)
    expect(react(text: 'That was helpful.', id: 'review')[:evidence_changes]).to include(:feedback)
    expect(grades('tone')).to eq(1)
  end

  ['Helpful.', 'Unhelpful.', 'That was very helpful.', "That didn't help."].each do |text|
    it "preserves a single delivered habit review after restart for #{text}" do
      deliver(habit: true)
      restart
      expect(react(text: text)[:evidence_changes]).to include(:feedback)
      expect(grades('tone')).to eq(1)
      expect(ledger.status_for(identity: person)).to include(pending: 0, completed: 1)
    end
  end

  it 'uses a confirmed ordinary rendering after restart and leaves the receipt open for a real judgment' do
    answer = "The garden opens at nine.\nThat was helpful."
    deliver(habit: true) { answer }
    restart
    copy = react(text: 'That   was helpful', cold_human: true, event_key: 'b' * 64) { [] }
    expect(copy).to include(observed: true, learned: false, evidence_changes: [])
    expect(ledger.status_for(identity: person)).to include(pending: 1, completed: 0)
    genuine = react(text: 'That was not helpful.', id: 'judgment', cold_human: true, event_key: 'c' * 64) { [] }
    expect(genuine[:evidence_changes]).to include(:feedback)
    expect(grades('tone')).to eq(1)
    expect(Legion::JSON.dump(ledger.to_apollo_entries)).not_to include('The garden opens', 'That was helpful')
  end

  it 'keeps an indented historical reply fingerprint effective after restart' do
    allow(ledger).to receive(:span_digest).and_wrap_original do |operation, **options|
      operation.call(**options, format: :pretty)
    end
    deliver(habit: true) { "The garden opens at nine.\nThat was helpful." }
    allow(ledger).to receive(:span_digest).and_call_original
    restart
    expect(react(text: 'That was helpful.')).to include(observed: true, learned: false)
    expect(ledger.status_for(identity: person)).to include(pending: 1, completed: 0)
    expect(react(text: 'That was not helpful.', id: 'independent')[:evidence_changes]).to include(:feedback)
    expect(grades('tone')).to eq(1)
  end

  it 'withholds a copied example at restart and preserves the independent next judgment' do
    answer = "The garden opens at nine.\nExample: That was helpful."
    deliver(habit: true) { answer }
    restart
    copy = react(text: 'That was helpful.', cold_human: true, event_key: 'b' * 64) { [] }
    expect(copy).to include(observed: true, learned: false)
    expect(grades('tone')).to eq(0)
    genuine = react(text: 'That was not helpful.', id: 'judgment', cold_human: true, event_key: 'c' * 64) { [] }
    expect(genuine[:evidence_changes]).to include(:feedback)
    expect(grades('tone')).to eq(1)
  end

  it 'keeps a failed comparison distinct from an authenticated nonmatch' do
    answer = "The garden opens at nine.\nExample: That was helpful."
    deliver(habit: true) { answer }
    restart
    receipt = Legion::JSON.load(ledger.to_apollo_entries.first[:content]).fetch(:receipts).values.first
    scope = receipt.slice(:identity, :conversation_id, :response_id, :context_key, :dialogue_scope)
    args = scope.merge(reply: answer, comment: 'That was helpful', limit: answer.bytesize)
    expect(ledger.replay_comparison(**args)).to be(true)
    expect(ledger.replay_comparison(**args, comment: 'That was not helpful.')).to be(false)
    expect(ledger.replay_comparison(**args, reply: answer.lines.last.strip)).to be_nil
    expect(ledger.replay_comparison(**args, context_key: 'other')).to be_nil
    expect(ledger.replay_comparison(**args, limit: 1)).to be_nil
    expect(ledger.status_for(identity: person)).to include(pending: 1, completed: 0)
  end

  it 'keeps an older unverified rating pending without losing an explicit correction' do
    deliver(habit: true)
    restart
    reaction = react(text: 'That was helpful.', cold_human: true, event_key: 'b' * 64) { [] }
    expect(reaction).to include(observed: true, learned: false, reason: :missing_reply_comparison)
    expect(ledger.status_for(identity: person)).to include(pending: 1, completed: 0)
    direct = react(text: 'Actually, be more direct.', id: 'specific', corrected_constraint: 'Be direct', domain: 'tone')
    expect(direct[:evidence_changes]).to include(:feedback)
  end

  it 'requires the exact whole rendering on the right receipt before comparing legacy sentence forms' do
    source = Legion::Extensions::Agentic::Language::PartnerInsights::Grounding
    allow(source).to receive(:echo_text) { |text:, **| text.strip }
    answer = "The garden opens at nine.\nLa guía me ayudó."
    deliver(habit: true) { answer }
    allow(source).to receive(:echo_text).and_call_original
    restart
    receipt = Legion::JSON.load(ledger.to_apollo_entries.first[:content]).fetch(:receipts).values.first
    scope = receipt.slice(:identity, :conversation_id, :response_id, :context_key, :dialogue_scope)
    args = scope.merge(reply: answer, comment: 'La  guía me ayudó'.unicode_normalize(:nfd), limit: answer.bytesize)
    expect(ledger.replayed_echo?(**args)).to be(true)
    expect(ledger.replayed_echo?(**args, comment: 'La guía no me ayudó.')).to be(false)
    expect(ledger.replayed_echo?(**args, reply: answer.lines.last.strip)).to be(false)
    expect(ledger.replayed_echo?(**args, response_id: 'elsewhere')).to be(false)
    expect(ledger.replayed_echo?(**args, context_key: 'other')).to be(false)
    expect(ledger.replayed_echo?(**args, limit: 1)).to be(false)
  end

  context 'when the host verifies prior dialogue' do
    around do |example|
      learning = { understand_conversations: true, wait_for_interpretation: true }
      Legion::Settings.with_overlay(gaia: { learning: learning }) { example.run }
    end

    %i[verified_pair missing_prompt changed_prompt copied_example].each do |kind|
      it "rechecks an old delivery after restart with #{kind}" do
        allow(Legion::LLM).to receive(:started?).and_return(true)
        neutral = { domain: 'general', topic: '', cues: [], preferences: [], signals: [], concepts: [],
                    relevant_ids: [], direction: { check: '', countercheck: '', evidence: '', ref: '' } }
        allow(Legion::LLM).to receive(:chat).and_return(narration(text: Legion::JSON.dump(neutral)))
        deliver(habit: true, host: true)
        restart
        question = kind == :changed_prompt ? 'Which shop?' : opening
        answer = kind == :copied_example ? 'Example: That was helpful.' : 'The gates open at nine.'
        pair = [{ role: :user, content: question }, { role: :assistant, content: answer }]
        sizes = []
        react(text: 'That was helpful.', cold_human: true,
              event_key: 'b' * 64) do |max_messages:, cold_human: false, **|
          sizes << max_messages
          next [] if cold_human

          kind == :missing_prompt ? pair.last(1) : pair
        end
        expect(sizes).to eq([1, 2])
        count = kind == :verified_pair ? 1 : 0
        expect(grades('tone')).to eq(count)
        expect(ledger.status_for(identity: person)).to include(pending: 1 - count, completed: count)
      end
    end

    ['That was helpful.', 'That  was helpful'].each do |comment|
      it "does not grade a verified assistant sentence repeated as #{comment.inspect}" do
        allow(Legion::LLM).to receive(:started?).and_return(true)
        neutral = { domain: 'general', topic: '', cues: [], preferences: [], signals: [], concepts: [],
                    relevant_ids: [], direction: { check: '', countercheck: '', evidence: '', ref: '' } }
        allow(Legion::LLM).to receive(:chat).and_return(narration(text: Legion::JSON.dump(neutral)))
        deliver(habit: true)
        requested = false
        result = react(text: comment, event_key: 'b' * 64) do |**|
          requested = true
          [{ role: :user, content: opening },
           { role: :assistant, content: "The gates open at nine.\nThat was helpful." }]
        end
        expect(requested).to be(true)
        expect(result).to include(observed: true, learned: false, evidence_changes: [])
        expect(grades('tone')).to eq(0)
        expect(ledger.status_for(identity: person)).to include(pending: 1, completed: 0)
        expect(react(text: 'That was not helpful.', id: 'negative')[:evidence_changes]).to include(:feedback)
        expect(grades('tone')).to eq(1)
      end
    end
  end
end
