# frozen_string_literal: true

require 'spec_helper'
require 'legion/gaia/notification_gate/behavioral_evaluator'

RSpec.describe Legion::Gaia::NotificationGate::BehavioralEvaluator do
  subject(:evaluator) { described_class.new }

  describe '#notification_score' do
    it 'returns 0.0 with no signals' do
      expect(evaluator.notification_score).to eq(0.0)
    end

    it 'lowers score when arousal is low' do
      evaluator.update_arousal(0.1)
      expect(evaluator.notification_score).to be < 0.5
    end

    it 'lowers score when idle time is high' do
      evaluator.update_idle_seconds(3600)
      expect(evaluator.notification_score).to eq(0.0)
    end

    it 'has lowest score when both signals indicate inactivity' do
      evaluator.update_arousal(0.0)
      evaluator.update_idle_seconds(3600)
      expect(evaluator.notification_score).to eq(0.0)
    end

    it 'has high score when arousal is high and recently active' do
      evaluator.update_arousal(1.0)
      evaluator.update_idle_seconds(0)
      expect(evaluator.notification_score).to eq(1.0)
    end
  end

  describe '#should_deliver?' do
    it 'applies the configured idle window and modifier without changing reachability' do
      options = { idle_window: 20, threshold_modifier: 0.4, behavioral_thresholds: { low: 0.2 } }
      Legion::Settings.with_overlay(gaia: { notifications: options }) do
        evaluator.update_idle_seconds(10)
        expect(evaluator.notification_score).to eq(0.5)
        expect(evaluator.reachable?(priority: :low)).to be(true)
        expect(evaluator.should_deliver?(priority: :low)).to be(false)
        evaluator.update_idle_seconds(20)
        expect(evaluator.should_deliver?(priority: :low)).to be(true)
      end
    end

    it 'accepts zero weight and threshold at the exact boundary' do
      options = { threshold_modifier: 0, behavioral_thresholds: { ambient: 0 } }
      Legion::Settings.with_overlay(gaia: { notifications: options }) do
        evaluator.update_arousal(1.0)
        expect(evaluator.reachable?(priority: :ambient)).to be(true)
        expect(evaluator.should_deliver?(priority: :ambient)).to be(true)
      end
    end

    it 'delays normal priority when arousal is high' do
      evaluator.update_arousal(1.0)
      evaluator.update_idle_seconds(0)
      expect(evaluator.should_deliver?(priority: :normal)).to be false
    end

    it 'delivers normal priority when arousal is low and idle is high' do
      evaluator.update_arousal(0.0)
      evaluator.update_idle_seconds(3600)
      expect(evaluator.should_deliver?(priority: :normal)).to be true
    end

    it 'delays ambient priority when score is low' do
      evaluator.update_arousal(0.0)
      evaluator.update_idle_seconds(3600)
      expect(evaluator.should_deliver?(priority: :ambient)).to be false
    end

    it 'always delivers urgent regardless of low score' do
      evaluator.update_arousal(0.0)
      evaluator.update_idle_seconds(3600)
      expect(evaluator.should_deliver?(priority: :urgent)).to be true
    end
  end
end
