# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::Mind, 'turn preparation logging' do
  include_context 'a verified GAIA partnership'

  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: agent) }
  let(:active) { described_class.new(store: store) }
  let(:events) { [] }
  let(:context) { { conv_id: 'thread', exchange_id: 'turn' } }

  before do
    allow(active.log).to receive(:debug) do |message = nil, **fields, &block|
      text = message || block.call
      events << [text, fields] if text.include?('action=interpret_turn ')
    end
  end

  def prepare(content: 'Check the sample.', conversation: 'thread', **metadata)
    frame = Legion::Gaia::InputFrame.new(channel_id: :api, content: content, principal_id: person,
                                         metadata: metadata.merge(source_type: :human_direct))
    active.prepare_turn(frame: frame, identity: person, conversation: conversation, exchange: 'turn')
  end

  it 'reports the live byte budget before looking up any history' do
    expect(store).not_to receive(:observed?)
    expect(store).not_to receive(:read)
    content = 'é' * 5
    Legion::Settings.with_overlay(extensions: { agentic: { language: { partner: { max_input_bytes: 8 } } } }) do
      expect(prepare(content: content)).to be_nil
    end
    expect(events).to contain_exactly([include('status=skipped reason=input_budget input_bytes=10 limit=8'), context])
  end

  it 'distinguishes invalid scope, event key, input type and encoding without a lookup' do
    expect(store).not_to receive(:observed?)
    expect(store).not_to receive(:read)
    expect(prepare(conversation: '')).to be_nil
    expect(prepare(event_key: 'bad-key')).to be_nil
    expect(prepare(content: {})).to be_nil
    expect(prepare(content: "\xFF".dup.force_encoding('UTF-8'))).to be_nil
    expect(events.map(&:first)).to match([include('reason=invalid_scope'), include('reason=invalid_event_key'),
                                          include('reason=invalid_input'), include('reason=invalid_encoding')])
    expect(events.drop(1).map(&:last)).to all(eq(context))
    expect(events.to_s).not_to include('bad-key')
  end

  it 'reports a replay without fetching the owner state or preparing another reader' do
    expect(store).to receive(:observed?).once.and_return(true)
    expect(store).not_to receive(:read)
    expect(prepare).to be_nil
    expect(events).to contain_exactly([include('reason=duplicate'), context])
  end

  it 'preserves the legacy ambiguity reason and reuses its single lookup' do
    expect(store).to receive(:observed?).twice.and_return(false, true)
    expect(store).to receive(:read).once.and_return(nil)
    expect(prepare(project: 'orchard', submitted_exchange_id: 'prior')).to be_nil
    expect(events).to contain_exactly([include('reason=ambiguous_legacy_input'), context])
  end

  it 'reports unavailable owner state before attempting project selection' do
    expect(store).to receive(:read).once.and_return(nil)
    expect(prepare).to be_nil
    expect(events).to contain_exactly([include('reason=state_unavailable'), context])
  end

  it 'reports a full project set without retrying the state read' do
    expect(store).to receive(:read).once.and_return({ contexts: [{ key: 'existing' }] })
    Legion::Settings.with_overlay(gaia: { learning: { context: { max_projects: 1 } } }) do
      expect(prepare(project: 'orchard')).to be_nil
    end
    expect(events).to contain_exactly([include('reason=project_capacity'), context])
  end

  it 'leaves the decision to log an eligible turn to the execution path' do
    expect(prepare).to include(:reader, :revision, :conversation)
    expect(events).to be_empty
  end
end
