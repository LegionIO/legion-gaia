# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/agentic/social/calibration'

RSpec.describe 'GAIA calibration integration' do
  let(:gaia) { Legion::Gaia }
  let(:owner) { 'person-one' }
  let(:store) { double('PrivateStore', gaia_entries: { success: true, results: [] }, write_entry: { success: true }) }

  before do
    allow(gaia).to receive(:apollo_local_store).and_return(store)
    gaia.boot(agent_id: 'agent-one')
    Legion::Gaia::BondRegistry.register(identity: owner, bond: :partner, strength: 0.9)
  end

  after { gaia.shutdown }

  def submit(content:, **metadata)
    gaia.ingest(input_frame: Legion::Gaia::InputFrame.new(
      content: content, principal_id: owner, channel_id: :cli,
      metadata: { source_type: :human_direct, conversation_id: 'thread' }.merge(metadata)
    ))
  end

  it 'supports the scoped advisory API without assuming any latest response' do
    expect(gaia).to respond_to(:record_advisory_meta)
    expect(gaia).to receive(:evaluate_calibration).with(hash_including(identity: owner)).and_call_original
    expect(Legion::Gaia::ResponseAttribution).not_to receive(:claim_feedback)
    expect(submit(content: 'hello')).to include(ingested: true)
  end

  it 'calibrates just the matching delivered reply, exactly once' do
    synapse = Legion::Gaia::BehavioralSynapse.crystallize(identity: owner, domain: 'tone', directive: 'direct',
                                                          origin: 'explicit')
    proposed = gaia.advise(conversation_id: 'thread', exchange_id: 'e1',
                           caller: { requested_by: { type: :human, principal_id: owner } })
    result = gaia.record_response_applied(
      identity: owner, advisory_id: proposed.fetch(:advisory_id),
      applied: { behavioral_synapse_ids: [synapse[:id]], delivery_status: :returned,
                 conversation_id: 'thread', exchange_id: 'e1', response_id: 'r1' }
    )
    expect(result).to include(recorded: true, durable: true)
    submit(content: 'No failures, thanks', in_reply_to: 'r1')
    submit(content: 'Wrong answer', in_reply_to: 'other-reply')
    expect(Legion::Gaia::ResponseAttribution.status_for(identity: owner)).to include(pending: 1, completed: 0)
    2.times { submit(content: 'That was helpful.', in_reply_to: 'r1') }
    expect(Legion::Gaia::ResponseAttribution.status_for(identity: owner)).to include(pending: 0, completed: 1)
    entry = Legion::Gaia::BehavioralSynapse.all_for(identity: owner).first
    expect(entry).to include(consecutive_successes: 1)
  end
end
