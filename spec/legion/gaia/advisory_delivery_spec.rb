# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia, 'applied advice and delivered responses' do
  include_context 'a verified GAIA partnership'

  let(:ledger) { Legion::Gaia::ResponseAttribution }
  let(:synapses) { Legion::Gaia::BehavioralSynapse }
  let(:turn) do
    { identity: person, conversation_id: 'thread', exchange_id: 'original', project: 'blue',
      event_key: 'a' * 64, content: 'Review this release.' }
  end

  def offer(context_key:, exchange: 'original', owner: person, same_turn: false)
    described_class.advise(caller: { requested_by: { type: :human, principal_id: owner, identity: 'display' } },
                           conversation_id: 'thread', exchange_id: exchange, context_key: context_key, same_turn:)
  end

  def deliver(proposal, **overrides)
    applied = { conversation_id: 'thread', exchange_id: 'original', response_id: 'wire-reply',
                delivery_status: :sent, context_key: proposal.dig(:selected, :context_key),
                **proposal.fetch(:selected).slice(:adjustment_ids, :behavioral_synapse_ids, :trace_ids) }
    described_class.record_response_applied(advisory_id: proposal.fetch(:advisory_id), identity: person,
                                            applied: applied.merge(overrides))
  end

  it 'requires the original turn and a usable wire ID before crediting ordinary hosted guidance' do
    key = described_class.observe_turn(**turn, content: 'I prefer short answers.').fetch(:context_key)
    proposal = offer(context_key: key)
    issuer = { advisory_id: proposal.fetch(:advisory_id), identity: person }
    receipt = { conversation_id: 'thread', exchange_id: 'original', context_key: key, response_id: 'reply',
                adjustment_ids: [proposal.fetch(:partner_directives).first.fetch(:id)], delivery_status: :sent }
    %i[conversation_id exchange_id context_key response_id].each do |field|
      expect(described_class.record_response_applied(**issuer, applied: receipt.except(field)))
        .to include(recorded: false, reason: :correlation_mismatch)
    end
    [nil, :reply, '  ', 'unknown', 'x' * 513].each do |value|
      expect(described_class.record_response_applied(**issuer, applied: receipt.merge(response_id: value)))
        .to include(recorded: false, reason: :correlation_mismatch)
    end
    expect(described_class.record_response_applied(**issuer, applied: receipt.merge(agent_id: 'another-agent')))
      .to include(recorded: false, reason: :correlation_mismatch)
    expect(ledger.status_for(identity: person)).to include(pending: 0)
    expect(described_class.record_response_applied(**issuer,
applied: receipt)).to include(recorded: true, durable: true)
    expect(described_class.record_response_applied(**issuer, applied: receipt)).to include(reason: :duplicate_receipt)
  end

  it 'invalidates a delayed proposal only when the selected scoped guidance changes' do
    Legion::Gaia::BondRegistry.register(identity: person, bond: :partner, strength: 0.9)
    Legion::Settings.with_overlay(gaia: { learning: { show_milestones: false } }) do
      scope = described_class.observe_turn(**turn, content: 'I prefer short answers.').fetch(:context_key)
      proposal = offer(context_key: scope)
      args = turn.slice(:identity, :conversation_id, :exchange_id)
                 .merge(advisory_id: proposal[:advisory_id], context_key: scope)
      expect(described_class.advisory_current?(**args)).to be(true)
      submit(text: 'I prefer detailed answers.', user: 'other', thread: 'thread', project: 'blue')
      expect(described_class.advisory_current?(**args)).to be(true)
      submit(text: 'I prefer detailed answers.', thread: 'thread', project: 'blue')
      expect(described_class.advisory_current?(**args)).to be(false)
      expect(deliver(proposal)).to include(recorded: false, reason: :correlation_mismatch)
      expect(ledger.status_for(identity: person)).to include(pending: 0)
    end
  end

  { 'release_review' => false, 'length' => true }.each do |domain, shared|
    it "uses the #{domain} correction in the same task and respects its scope across tasks after restart" do
      Legion::Gaia::BondRegistry.register(identity: person, bond: :partner, strength: 0.9)
      key = described_class.observe_turn(**turn, content: 'I prefer short answers.').fetch(:context_key)
      expect(deliver(offer(context_key: key))).to include(durable: true)
      submit(text: 'Wrong answer', in_reply_to: 'wire-reply', thread: 'thread', project: 'blue',
             corrected_constraint: { budget_tokens: 3 }, domain: domain)
      restart

      { 'release_review' => 'Can we ship this release?', 'debugging' => 'Debug this failure.' }.each do |task, text|
        result = described_class.observe_turn(identity: person, conversation_id: 'thread', exchange_id: task,
                                              project: 'blue', content: text)
        expect(result).to include(observed: true, context_key: key, task: task)
        applies = task == 'release_review' || shared
        proposal = offer(context_key: key, exchange: task)
        expect(proposal.fetch(:system_prompt)).not_to include('budget_tokens: 3')
        notes = Array(proposal[:partner_context_items]).map { |item| item[:text] }.join
        expect(notes.include?('budget_tokens: 3')).to be(applies)
        stats = { conversation_id: 'thread', context_key: key, domain: task, length_tokens: 4 }
        expect(Legion::Gaia::Gut.check(identity: person, draft_stats: stats)).to include(conflict: applies)
        expect(Legion::Gaia::Gut.check(identity: person, draft_stats: stats.merge(length_tokens: 3)))
          .to eq(conflict: false)
        expect(Legion::Gaia::Gut.check(identity: person, draft_stats: stats.merge(context_key: 'global')))
          .to eq(conflict: false)
      end
    end
  end

  it 'preserves actual negative feedback and drops unsafe metadata before observation, trace and replay' do
    marker = 'C' * 64
    Legion::Gaia::BondRegistry.register(identity: person, bond: :partner, strength: 0.9)
    synapses.crystallize(identity: person, domain: 'format', directive: 'Use a table', origin: 'explicit')
    scope = described_class.observe_turn(**turn).fetch(:context_key)
    expect(deliver(offer(context_key: scope))).to include(durable: true)
    result = described_class.observe_turn(identity: person, conversation_id: 'thread', exchange_id: 'reaction',
                                          content: 'Wrong answer', in_reply_to: 'wire-reply', project: 'blue',
                                          corrected_constraint: marker, domain: 'format')
    expect(result).to include(observed: true)
    expect(described_class.partner_observations.last[:corrected_constraint]).to be_nil
    restart
    rows = ledger.corrections_for(identity: person, context_key: scope, conversation_id: 'thread')
    expect(rows.first[:content_payload]).to include(correction_type: 'explicit_negative_feedback',
                                                    corrected_constraint: nil)
    expect(Legion::JSON.dump(rows)).not_to include(marker)
    prompt = offer(context_key: scope, exchange: 'following').fetch(:system_prompt)
    expect(prompt).not_to include(marker)
    expect(prompt).not_to include('Use a table')
  end

  it 'checks the live proposal, exact turn and privacy state before sending or accepting a delivered receipt' do
    scope = described_class.observe_turn(**turn, content: 'I prefer short answers.').fetch(:context_key)
    proposal = offer(context_key: scope)
    args = turn.slice(:identity, :conversation_id, :exchange_id).merge(advisory_id: proposal[:advisory_id],
                                                                       context_key: scope)
    expect(described_class.advisory_current?(**args)).to be(true)
    args.each_key { |key| expect(described_class.advisory_current?(**args, key => 'other')).to be(false) }
    expect(described_class.advisory_current?(**args, agent_id: 'other-agent')).to be(false)
    Legion::Settings.with_overlay(gaia: { learning: { enabled: false } }) do
      expect(described_class.advisory_current?(**args)).to be(false)
      expect(deliver(proposal)).to include(recorded: false)
    end
    expect(described_class.advisory_current?(**args)).to be(true)
    Legion::Gaia::BondRegistry.record_bond_state!(identity: person, state: :revoked)
    expect(described_class.advisory_current?(**args)).to be(false)
    expect(deliver(proposal)).to include(recorded: false, reason: :identity_blocked)
    expect(ledger.status_for(identity: person)).to include(pending: 0)
  end

  it 'resolves only the exact delivered wire ID in the same active agent, owner and project after restart' do
    scope = described_class.observe_turn(**turn, content: 'I prefer short answers.').fetch(:context_key)
    proposal = offer(context_key: scope)
    args = { identity: person, project: 'blue', response_id: 'wire-reply' }
    expect(described_class.response_conversation(**args)).to be_nil
    expect(deliver(proposal)).to include(durable: true)
    restart(id: 'other-agent')
    expect(described_class.response_conversation(**args)).to be_nil
    restart
    expect(described_class.response_conversation(**args)).to eq('thread')
    expect(described_class.response_conversation(**args, project: 'other')).to be_nil
    expect(described_class.response_conversation(**args, project: nil)).to be_nil
    expect(described_class.response_conversation(**args, identity: 'other')).to be_nil
    expect(described_class.response_conversation(**args, conversation_id: 'other')).to be_nil
    expect(described_class.response_conversation(**args, response_id: 'original')).to be_nil
    expect(described_class.response_conversation(**args, response_id: proposal[:advisory_id])).to be_nil
    expect(described_class.erase_private_mind!(identity: person)).to include(erased: true)
    expect(described_class.response_conversation(**args)).to be_nil
  end

  it 'rejects reused wire IDs even after the older receipt leaves the active window' do
    args = { identity: person, response_id: 'wire-reply' }
    2.times do |index|
      thread = "room-#{index}"
      id = "event-#{index}"
      submit(text: 'I prefer short answers.', thread: thread, id: id)
      offer = advice(thread: thread, id: id)
      expect(deliver(offer, conversation_id: thread, exchange_id: id)).to include(durable: true)
      expect(described_class.response_conversation(**args)).to eq(thread) if index.zero?
    end
    expect(described_class.response_conversation(**args)).to be_nil
    Legion::Settings.with_overlay(gaia: { learning: { attribution: { max_recent_receipts: 1 } } }) do
      restart
      expect(ledger.status_for(identity: person)).to include(pending: 1)
      expect(described_class.response_conversation(**args)).to be_nil
    end
  end

  it 'grades the sole rendered habit once when its prompt and source IDs both reach the wire' do
    Legion::Gaia::BondRegistry.register(identity: person, bond: :partner, strength: 0.9)
    habit = synapses.crystallize(identity: person, domain: 'tone', directive: 'Be direct', origin: 'explicit')
    accepted = described_class.observe_turn(**turn)
    proposal = offer(context_key: accepted.fetch(:context_key))
    prompt = proposal[:selected][:adjustments].find { |item| item[:field] == :system_prompt }
    expect(proposal[:system_prompt]).to include('Be direct')
    expect(proposal[:selected][:behavioral_synapse_ids]).to eq([habit[:id]])
    expect(deliver(proposal, delivery_status: :failed)).to include(recorded: false, reason: :not_delivered)
    expect(ledger.status_for(identity: person)).to include(pending: 0)
    expect(deliver(proposal, adjustment_ids: [prompt.fetch(:adjustment_id)])).to include(recorded: true, durable: true)
    restart
    submit(text: 'That was helpful.', in_reply_to: 'wire-reply', thread: 'thread', project: 'green')
    expect(ledger.status_for(identity: person)).to include(pending: 1, completed: 0)
    2.times { submit(text: 'That was helpful.', in_reply_to: 'wire-reply', thread: 'thread', project: 'blue') }
    expect(ledger.status_for(identity: person)).to include(pending: 0, completed: 1)
    expect(synapses.for(identity: person, domain: 'tone')[:consecutive_successes]).to eq(1)
  end

  it 'allows the same undelivered turn to retry after restart, without reading another project or teaching twice' do
    submit(text: 'I prefer detailed answers.', project: 'green')
    accepted = described_class.observe_turn(**turn, content: 'I prefer short answers.')
    scope = accepted.fetch(:context_key)
    proposal = offer(context_key: scope)
    expect(deliver(proposal, delivery_status: :interrupted)).to include(recorded: false)
    restart
    expect(described_class.observe_turn(**turn)).not_to have_key(:context_key)
    repeated = described_class.observe_turn(**turn, content: 'I prefer short answers.')
    expect(repeated).to include(observed: false, same_turn: true, context_key: scope)
    proposal = offer(context_key: repeated[:context_key])
    directives = proposal.fetch(:partner_directives)
    expect(directives.map { |item| item[:text] }.join).to include('brief')
    expect(deliver(proposal, adjustment_ids: [directives.first[:id]])).to include(recorded: true, durable: true)
    expect(offer(context_key: scope)).to be_empty
    expect(report(project: 'blue')[:observations]).to eq(2)
    restart
    expect(offer(context_key: scope)).to be_empty
    expect(ledger.status_for(identity: person)).to include(pending: 1)
  end

  it 'accepts one delivery if competing responses for the same occurrence were already proposed' do
    scope = described_class.observe_turn(**turn, content: 'I prefer short answers.').fetch(:context_key)
    first = offer(context_key: scope)
    second = offer(context_key: scope)
    expect(second[:advisory_id]).not_to eq(first[:advisory_id])
    expect(deliver(second)).to include(recorded: true)
    expect(deliver(first, response_id: 'other-reply')).to include(recorded: false, reason: :duplicate_receipt)
    submit(text: 'Wrong answer', in_reply_to: 'other-reply', thread: 'thread', project: 'blue')
    expect(ledger.status_for(identity: person)).to include(pending: 1, completed: 0)
  end

  it 'retains only the profile on a confirmed same-turn retry without recording another delivery' do
    Legion::Gaia::BondRegistry.register(identity: person, bond: :partner, strength: 0.9)
    synapses.crystallize(identity: person, domain: 'format', directive: 'Use a table', origin: 'explicit')
    message = turn.merge(content: 'This time, keep it brief.')
    key = described_class.observe_turn(**message).fetch(:context_key)
    original = offer(context_key: key)
    expect(original.fetch(:partner_directives).first[:text]).to include('brief')
    expect(original.fetch(:system_prompt)).to include('Use a table')
    expect(offer(context_key: key, same_turn: true).fetch(:selected)).not_to have_key(:delivered)
    expect(deliver(original)).to include(recorded: true, durable: true)
    expect(offer(context_key: key)).to be_empty

    2.times do |attempt|
      restart if attempt.positive?
      retry_result = described_class.observe_turn(**message)
      expect(retry_result).to include(observed: false, reason: :duplicate, same_turn: true, context_key: key)
      replay = offer(context_key: key, same_turn: true)
      expect(replay.fetch(:system_prompt)).to eq(original[:system_prompt])
      expect(replay.keys).to contain_exactly(:system_prompt, :advisory_id, :selected)
      expect(replay[:selected]).to include(delivered: true, trace_ids: [], behavioral_synapse_ids: [])
      expect(replay[:selected][:adjustments]).to contain_exactly(include(lifetime: :profile, field: :system_prompt))
      proof = message.slice(:identity, :conversation_id, :exchange_id)
                     .merge(context_key: key, advisory_id: replay[:advisory_id])
      expect(described_class.advisory_current?(**proof)).to be(false)
      expect(described_class.advisory_current?(**proof, delivered: true)).to be(true)
      proof.each_key do |field|
        expect(described_class.advisory_current?(**proof, field => 'other', delivered: true)).to be(false)
      end
      expect(deliver(replay, response_id: 'wire-second')).to include(recorded: false)
      expect(ledger.status_for(identity: person)).to include(pending: 1, completed: 0)
      expect(report(project: 'blue')[:observations]).to eq(1)
    end
    expect(described_class.erase_private_mind!(identity: person)).to include(erased: true)
    expect(offer(context_key: key, same_turn: true)).to be_empty
  end

  { 'detailed' => true, 'short' => false }.each do |style, repeated|
    it "rebuilds only the original standing choices after a signed retry of a #{style} style setting" do
      Legion::Gaia::BondRegistry.register(identity: person, bond: :partner, strength: 0.9)
      submit(text: 'I prefer detailed answers.', id: 'usual')
      submit(text: 'I prefer markdown.', id: 'format')
      request = turn.merge(project: nil, content: "I prefer #{style} answers.")
      scope = described_class.observe_turn(**request).fetch(:context_key)
      first = offer(context_key: scope)
      profile = first.fetch(:system_prompt)
      expect(profile).to include('markdown')
      expect(profile.include?('detailed')).to be(repeated)
      expect(profile).not_to include('brief')
      expect(deliver(first)).to include(recorded: true, durable: true)

      restart
      expect(described_class.observe_turn(**request)).to include(observed: false, same_turn: true)
      retry_offer = offer(context_key: scope, same_turn: true)
      expect(retry_offer.fetch(:system_prompt)).to eq(profile)
      expect(retry_offer.fetch(:selected)).to include(delivered: true, sources: [])
      expect(retry_offer).not_to have_key(:partner_directives)
      proof = request.slice(:identity, :conversation_id, :exchange_id).merge(context_key: scope, delivered: true)
      expect(described_class.advisory_current?(**proof, advisory_id: retry_offer[:advisory_id])).to be(true)
      expect(deliver(retry_offer)).to include(recorded: false)
      expect(ledger.status_for(identity: person)).to include(pending: 1)
      expect(report.fetch(:observations)).to eq(3)
    end
  end

  it 'links a named correction to only the applied habit in that domain' do
    Legion::Gaia::BondRegistry.register(identity: person, bond: :partner, strength: 0.9)
    tone = synapses.crystallize(identity: person, domain: 'tone', directive: 'Be direct', origin: 'explicit')
    format = synapses.crystallize(identity: person, domain: 'format', directive: 'Use a table', origin: 'explicit')
    scope = described_class.observe_turn(**turn).fetch(:context_key)
    proposal = offer(context_key: scope)
    expect(proposal[:selected][:behavioral_synapse_ids]).to contain_exactly(tone[:id], format[:id])
    expect(deliver(proposal)).to include(recorded: true, durable: true)
    submit(text: 'Wrong answer', in_reply_to: 'wire-reply', thread: 'thread', project: 'blue',
           corrected_constraint: 'Use prose', domain: 'format')
    restart
    entries = ledger.corrections_for(identity: person, conversation_id: 'thread', context_key: scope)
    expect(entries.size).to eq(1)
    expect(entries.first[:content_payload]).to include(applied_synapse_ids: [format[:id]], response_id: 'wire-reply')
    following = offer(context_key: scope, exchange: 'next')
    prompt = following.fetch(:system_prompt)
    expect(prompt).to include('Be direct')
    expect(prompt).not_to include('Use a table', 'Use prose')
    expect(following[:partner_context_items]).to include(include(kind: 'trace', text: 'Use prose'))
    expect(synapses.for(identity: person, domain: 'tone')[:consecutive_failures]).to eq(0)
  end
end
