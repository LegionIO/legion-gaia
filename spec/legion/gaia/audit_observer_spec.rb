# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::AuditObserver do
  include_context 'a verified GAIA partnership'

  subject(:observer) { described_class.instance }

  before do
    observer.reset!
    Legion::Gaia::BondRegistry.reset!
  end

  after { Legion::Gaia::BondRegistry.reset! }

  def audit_event(identity:, tool:, provider: :anthropic, **requested_by)
    { caller: { requested_by: { type: :human, principal_id: identity }.merge(requested_by) },
      routing: { provider: provider, model: 'model' }, tools_used: [{ name: tool }], timestamp: Time.now.utc }
  end

  it 'accepts positional and named Legion LLM events once without attributing service work to the human' do
    observer.process_event(audit_event(identity: 'reader', tool: 'lookup'))
    observer.process_event(event: audit_event(identity: 'reader', tool: 'lookup'))
    observer.process_event(event: audit_event(identity: 'reader', type: :service, provider: :openai, tool: 'review'))

    expect(observer.user_preferences(identity: 'reader')).to include(count: 2,
                                                                     routing: hash_including(provider: :anthropic))
    expect(observer.tool_patterns_for(identity: 'reader').keys).to eq(['lookup'])
    expect(observer.tool_patterns_for(identity: 'reader')['lookup'][:count]).to eq(2)
  end

  it 'rejects ambiguous or missing event arguments before recording and ignores explicit nil or false' do
    expect(observer).not_to receive(:record_routing_preference)
    expect(observer).not_to receive(:record_tool_patterns)
    [nil, false].each do |event|
      expect(observer.process_event(event)).to be_nil
      expect(observer.process_event(event: event)).to be_nil
    end
    event = audit_event(identity: 'reader', tool: 'lookup')
    calls = [-> { observer.process_event }, -> { observer.process_event(event, event: event) },
             -> { observer.process_event(nil, event: nil) }, -> { observer.process_event(event, event) }]
    calls.each { |call| expect(&call).to raise_error(ArgumentError) }
    expect(observer.tool_patterns).to be_empty
  end

  it 'keeps interleaved human hints private rather than promoting them to global patterns' do
    observer.process_event(event: audit_event(identity: 'A', tool: 'private_a'))
    observer.process_event(event: audit_event(identity: 'B', tool: 'private_b', provider: :openai))
    observer.process_event(event: audit_event(identity: 'A', tool: 'private_a'))

    expect(observer.learned_data_for(identity: 'A')[:tool_predictions].transform_values do |value|
      value[:count]
    end).to eq('private_a' => 2)
    expect(observer.learned_data_for(identity: 'B')[:tool_predictions].keys).to eq(['private_b'])
    expect(observer.learned_data_for(identity: 'B')[:routing_preference][:provider]).to eq(:openai)
    expect(observer.tool_patterns).to eq({})
  end

  it 'narrows the prediction window without dropping the owner’s observed history' do
    %w[first second first].each { |tool| observer.process_event(event: audit_event(identity: 'A', tool: tool)) }
    Legion::Settings.with_overlay(gaia: { advisory: { max_tool_predictions: 1 } }) do
      expect(observer.learned_data_for(identity: 'A')[:tool_predictions].keys).to eq(['first'])
    end
    Legion::Settings.with_overlay(gaia: { advisory: { max_tool_predictions: 0 } }) do
      expect(observer.learned_data_for(identity: 'A')[:tool_predictions]).to be_empty
    end
    expect(observer.learned_data_for(identity: 'A')[:tool_predictions].keys).to eq(%w[first second])
  end

  it 'keys human hints by authenticated principal rather than a colliding display identity' do
    event = audit_event(identity: 'principal-a', tool: 'private')
    event[:caller][:requested_by][:identity] = 'same-name'
    observer.process_event(event: event)
    expect(observer.tool_patterns_for(identity: 'principal-a').keys).to eq(['private'])
    expect(observer.user_preferences(identity: 'same-name')).to eq({})
  end

  it 'does not let a service report overwrite a human routing preference' do
    observer.process_event(event: audit_event(identity: 'A', tool: 'human_tool'))
    observer.process_event(event: audit_event(identity: 'A', tool: 'service_tool', provider: :openai, type: :service))
    expect(observer.user_preferences(identity: 'A')[:routing][:provider]).to eq(:anthropic)
    expect(observer.tool_patterns_for(identity: 'A').keys).to eq(['human_tool'])
    expect(observer.tool_patterns.keys).to eq(['service_tool'])
  end

  it 'rejects human hints without an authenticated principal, including a matching display name' do
    observer.process_event(event: audit_event(identity: 'owner', tool: 'original'))
    event = audit_event(identity: nil, tool: 'unverified', provider: :openai)
    requested_by = event[:caller][:requested_by]
    requested_by[:identity] = 'owner'
    expect(observer.process_event(event: event)).to include(observed: false, reason: :unattributed_identity)
    requested_by.delete(:identity)
    expect(observer.process_event(event: event)).to include(observed: false, reason: :unattributed_identity)
    expect(observer.user_preferences(identity: 'owner')[:routing][:provider]).to eq(:anthropic)
    expect(observer.tool_patterns_for(identity: 'owner').keys).to eq(['original'])
    expect(observer.tool_patterns).to be_empty
  end

  it 'does not resurrect hints from late events after a lifecycle barrier' do
    observer.process_event(event: audit_event(identity: 'A', tool: 'private_a'))
    observer.process_event(event: audit_event(identity: 'B', tool: 'private_b'))
    Legion::Gaia::BondRegistry.record_bond_state!(identity: 'A', state: :terminating)
    observer.erase_partner!(identity: 'A')
    observer.process_event(event: audit_event(identity: 'A', tool: 'private_a'))
    expect(observer.learned_data_for(identity: 'A')).to include(routing_preference: nil, tool_predictions: {})
    expect(observer.tool_patterns_for(identity: 'B').keys).to eq(['private_b'])
  end

  it 'returns snapshots that cannot mutate another reader of learned data' do
    observer.process_event(event: audit_event(identity: 'A', tool: 'private_a'))
    snapshot = observer.learned_data_for(identity: 'A')
    snapshot[:routing_preference][:provider] = :forged
    snapshot[:tool_predictions]['private_a'][:count] = 99
    observer.user_preferences(identity: 'A')[:routing][:provider] = :forged
    expect(observer.user_preferences(identity: 'A')[:routing][:provider]).to eq(:anthropic)
    expect(observer.tool_patterns_for(identity: 'A')['private_a'][:count]).to eq(1)
  end

  it 'does not infer a human from an untyped legacy identity or bare id' do
    observer.process_event(
      event: { caller: { requested_by: { identity: 'A', id: 'B' } }, routing: { provider: :openai } }
    )
    expect(observer.user_preferences(identity: 'A')).to eq({})
    expect(observer.user_preferences(identity: 'B')).to eq({})
  end

  it 'never attributes a missing or malformed caller to the previous human' do
    event = audit_event(identity: 'owner', tool: 'lookup')
    observer.process_event(event: event)
    observer.process_event(event: event.except(:caller))
    observer.process_event(event: event.merge(caller: 'owner'))
    observer.process_event(event: event.merge(caller: { requested_by: 'owner' }))
    expect(observer.user_preferences(identity: 'owner')).to include(count: 1)
    expect(observer.tool_patterns_for(identity: 'owner')['lookup']).to include(count: 1)
    expect(observer.tool_patterns['lookup']).to include(count: 3)
  end

  it 'ignores malformed event fields without exposing an identity in the log' do
    expect(observer.log).to receive(:debug).with('[gaia:audit_observer] action=observe tools=1')
    event = audit_event(identity: 'private-owner', tool: 'private')
    observer.process_event(event: event.merge(tools_used: [nil], routing: false), request_id: 'extra')
    expect(observer.learned_data_for(identity: 'private-owner')).to include(routing_preference: nil,
                                                                            tool_predictions: {})
    expect(observer.process_event(event: nil)).to be_nil
  end

  it 'clears accumulated private and anonymous hints on reset' do
    observer.process_event(event: audit_event(identity: 'A', tool: 'private_a'))
    observer.process_event(event: { tools_used: [{ name: 'public_tool' }], timestamp: Time.now.utc })
    observer.reset!
    expect(observer.learned_data_for(identity: 'A')).to include(routing_preference: nil, tool_predictions: {})
    expect(observer.tool_patterns).to eq({})
  end
end
