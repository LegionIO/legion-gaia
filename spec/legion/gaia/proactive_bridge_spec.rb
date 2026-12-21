# frozen_string_literal: true

require 'spec_helper'
require 'legion/gaia/proactive_dispatcher'

RSpec.describe 'Dream-to-Proactive Bridge' do
  let(:gaia_module) { Legion::Gaia }

  describe '#process_dream_proactive' do
    let(:dispatcher) { Legion::Gaia::ProactiveDispatcher.new }

    before do
      allow(gaia_module).to receive(:proactive_dispatcher).and_return(dispatcher)
      allow(dispatcher).to receive(:dispatch_with_gate).and_return({ dispatched: true })
    end

    it 'queues proactive intent from dream results' do
      dream_results = {
        partner_reflection: {
          proactive_suggestion: { type: :proactive_outreach, trigger: { reason: :insight, content: 'test' } }
        }
      }
      gaia_module.send(:process_dream_proactive, dream_results)
      expect(dispatcher.pending_buffer.size).to eq(1)
    end

    it 'queues from action_selection proactive_outreach' do
      dream_results = {
        action_selection: {
          proactive_outreach: { type: :proactive_outreach, trigger: { reason: :curiosity, content: 'question' } }
        }
      }
      gaia_module.send(:process_dream_proactive, dream_results)
      expect(dispatcher.pending_buffer.size).to eq(1)
    end

    it 'does nothing with nil dream results' do
      gaia_module.send(:process_dream_proactive, nil)
      expect(dispatcher.pending_buffer).to be_empty
    end

    it 'does nothing without proactive intent' do
      gaia_module.send(:process_dream_proactive, { partner_reflection: { bonds_reflected: 1 } })
      expect(dispatcher.pending_buffer).to be_empty
    end
  end

  describe '#try_dispatch_pending' do
    let(:dispatcher) { Legion::Gaia::ProactiveDispatcher.new }

    before do
      allow(gaia_module).to receive(:proactive_dispatcher).and_return(dispatcher)
      allow(dispatcher).to receive(:dispatch_with_gate).and_return({ dispatched: true })
    end

    it 'dispatches pending intents when gate allows' do
      dispatcher.queue_intent(intent: { type: :proactive_outreach, trigger: { reason: :insight } })
      gaia_module.send(:try_dispatch_pending)
      expect(dispatcher.pending_buffer).to be_empty
    end

    it 'stops on first rate-limited result' do
      allow(dispatcher).to receive(:dispatch_with_gate).and_return({ dispatched: false, reason: :rate_limited })
      dispatcher.queue_intent(intent: { type: :proactive_outreach, trigger: { reason: :insight } })
      gaia_module.send(:try_dispatch_pending)
      # Buffer re-queued since dispatch failed
      expect(dispatcher.pending_buffer.size).to eq(1)
    end

    it 'requeues the failed intent and later drained intents' do
      first_intent = { id: 1, type: :proactive_outreach, trigger: { reason: :insight } }
      second_intent = { id: 2, type: :proactive_outreach, trigger: { reason: :check_in } }
      third_intent = { id: 3, type: :proactive_outreach, trigger: { reason: :curiosity } }

      dispatcher.queue_intent(intent: first_intent)
      dispatcher.queue_intent(intent: second_intent)
      dispatcher.queue_intent(intent: third_intent)

      allow(dispatcher).to receive(:dispatch_with_gate).and_return(
        { dispatched: true },
        { dispatched: false, reason: :adapter_failed }
      )

      gaia_module.send(:try_dispatch_pending)

      expect(dispatcher.pending_buffer).to eq([second_intent, third_intent])
    end
  end
end
