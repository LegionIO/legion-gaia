# frozen_string_literal: true

require 'tmpdir'

RSpec.describe Legion::Gaia::Settings do
  describe 'registered defaults and validation' do
    it 'preserves an explicit integer reasoning budget when merging host files and GAIA defaults' do
      loader = Legion::Settings::Loader.new
      Dir.mktmpdir('gaia-settings') do |directory|
        learning = { wait_for_interpretation: true, conversation_thinking: true }
        budget = { conversation_thinking_budget: 1024 }
        File.write(File.join(directory, '10-learning.json'), Legion::JSON.dump({ gaia: { learning: } }))
        File.write(File.join(directory, '20-budget.json'), Legion::JSON.dump({ gaia: { learning: budget } }))
        loader.load_directory(directory)
      end
      loader.load_module_settings(gaia: described_class.default)
      values = loader.settings.fetch(:gaia)
      described_class.normalize!(values:)
      learning = values.fetch(:learning)
      expect(learning).to include(wait_for_interpretation: true, conversation_thinking: true,
                                  understand_conversations: true, conversation_thinking_budget: 1024)
      expect(learning[:conversation_thinking_budget]).to be_an(Integer).and be_positive
    end

    it 'merges learning and behavior settings independently on each read' do
      policy = { learning: { evidence: { min_attempts: 3 } }, behavior: { min_confirmations: 5 } }
      Legion::Settings.with_overlay(gaia: policy) do
        settings = Legion::Settings[:gaia]
        expect(settings[:learning][:evidence]).to include(min_attempts: 3, min_competence: 0.5)
        expect(settings[:behavior]).to include(min_confirmations: 5, max_evidence: 32)
        expect(settings[:learning][:follow_up]).to eq(max_threads: 32, max_episodes: 96)
      end
      expect(Legion::Settings[:gaia][:learning][:evidence][:min_attempts]).to eq(2)
      expect(policy[:learning][:evidence]).to eq(min_attempts: 3)
    end

    it 'isolates simultaneous partial overrides and preserves an explicit zero' do
      start = Queue.new
      jobs = [0, 1].map do |amount|
        Thread.new do
          Legion::Settings.with_overlay(gaia: { proactive: { max_per_day: amount } }) do
            start.pop
            dispatcher = Legion::Gaia::ProactiveDispatcher.new
            [dispatcher.max_per_day, dispatcher.min_interval]
          end
        end
      end
      jobs.size.times { start << true }
      expect(jobs.map(&:value)).to eq([[0, 7200], [1, 7200]])
      expect(Legion::Settings[:gaia][:proactive][:max_per_day]).to eq(3)
    end

    it 'accepts fractional CLI polling intervals up to the review timeout' do
      Legion::Settings.with_overlay(gaia: { channels: { cli: { review_poll_interval: 0.25 } } }) do
        cli = Legion::Settings[:gaia][:channels][:cli]
        expect(cli).to include(review_wait_timeout: 300.0, review_poll_interval: 0.25)
        expect(described_class.validate_cli!(policy: cli)).to be_nil
        expect(described_class.validate_cli!(policy: cli.merge(review_wait_timeout: 0.25))).to be_nil
      end
    end

    it 'rejects invalid policies before a decision can treat missing limits as permissive' do
      invalid = [
        { learning: { conversation_thinking: 'auto' } },
        { learning: { conversation_thinking_budget: 0 } },
        { learning: { conversation_thinking_budget: -1 } },
        { learning: { conversation_thinking_budget: false } },
        { learning: { conversation_thinking_budget: 2.5 } },
        { learning: { conversation_thinking_budget: '1024' } },
        { learning: { wait_for_interpretation: 'yes' } },
        { tick: false }, { tick: { signal_capacity: 0 } }, { tick: { signal_capacity: 1001 } },
        { tick: { history_capacity: 1.5 } }, { tick: { history_limit: nil } },
        { tick: { workspace_candidates_per_source: '2' } }, { tick: { pending_outcome_limit: -1 } },
        { knowledge: { memory_domain_limit: 0 } }, { knowledge: { min_term_length: -1 } },
        { knowledge: { concept_page_size: 101 } }, { learning: { route_salience: 1.1 } },
        { learning: false }, { learning: { enabled: 'false' } }, { learning: { evidence: nil } },
        { learning: { context: { max_projects: 33 } } }, { learning: { context: { max_grants: 0 } } },
        { learning: { context: { pending_removals: 0 } } }, { learning: { context: { pending_measurements: 129 } } },
        { learning: { context: { departure_domain_limit: 0 } } },
        { learning: { follow_up: { max_threads: 129 } } }, { learning: { follow_up: { max_episodes: 129 } } },
        { learning: { attribution: { max_proposals: 0 } } }, { learning: { attribution: { max_corrections: false } } },
        { learning: { attribution: { max_correction_bytes: 0 } } },
        { learning: { attribution: { max_correction_bytes: 2049 } } },
        { learning: { attribution: { max_correction_bytes: 12.5 } } },
        { learning: { attribution: { max_artifact_spans: -1 } } },
        { learning: { attribution: { max_artifact_spans: 65 } } },
        { learning: { attribution: { max_recent_receipts: -1 } } }, { learning: { attribution: nil } },
        { learning: { evidence: { min_competence: Float::NAN } } }, { learning: { evidence: { max_choices: -1 } } },
        { behavior: { max_evidence: 3, min_confirmations: 4 } }, { behavior: { min_confirmations: 1 } },
        { behavior: { dampened_confidence: 0.3 } }, { behavior: { emotion_weight: Float::INFINITY } },
        { behavior: { success_threshold: 0.5 } }, { behavior: { failure_threshold: 0.6 } },
        { persistence: { flush_interval: 0 } }, { absence: { min_intervals: 0 } }, { absence: { enabled: 'yes' } },
        { notifications: { presence_ttl: -1 } }, { notifications: { max_delay: -1 } },
        { notifications: { delay_queue_max: 1.5 } }, { notifications: { max_pending_per_owner: -1 } },
        { notifications: { priority_values: { low: -0.1 } } },
        { notifications: { behavioral_thresholds: { normal: 1.1 } } },
        { notifications: { priority_values: { urgent: Float::NAN } } },
        { notifications: { behavioral_thresholds: nil } }, { notifications: { idle_window: 0 } },
        { notifications: { threshold_modifier: Float::INFINITY } }, { notifications: { threshold_modifier: -0.1 } },
        { partner: { min_observations: 0 } }, { partner: { identity_decay_interval_seconds: -1 } },
        { partner: { identity_decay_rate: Float::NAN } }, { partner: { direct_address_weight: -1 } },
        { learning: { show_milestones: 'true' } }, { learning: { ask_for_confirmation: nil } },
        { proactive: { max_pending: -1 } }, { knowledge: { retrieval_min_confidence: Float::NAN } },
        { persistence: { follow_up_threads: 129 } }, { persistence: { follow_up_episodes: -1 } },
        { channels: { teams: { jwks_cache_ttl: 3601 } } }, { tick: { signal_history_capacity: 101 } },
        { channels: false }, { channels: { cli: false } }, { channels: { cli: { review_wait_timeout: 0 } } },
        { channels: { cli: { review_wait_timeout: Float::INFINITY } } },
        { channels: { cli: { review_poll_interval: Float::NAN } } },
        { channels: { cli: { review_poll_interval: '1' } } }, { channels: { cli: { review_poll_interval: -1 } } },
        { channels: { cli: { review_poll_interval: 0 } } }, { channels: { cli: { review_poll_interval: 301 } } },
        { output: { slack_max_length: 0 } }, { output: { suggest_channel_switch: 'false' } },
        { gut: { synapse_limit: 129 } }, { advisory: { max_tool_predictions: -1 } }
      ]
      invalid.each do |policy|
        Legion::Settings.with_overlay(gaia: policy) do
          expect { described_class.validate!(values: Legion::Settings[:gaia]) }.to raise_error(ArgumentError)
        end
      end
    end

    it 'uses both shutdown defaults when the configured value is not a hash' do
      settings = described_class.default.merge(shutdown: false)
      described_class.normalize!(values: settings)
      expect(settings[:shutdown]).to eq(described_class.default[:shutdown])
    end
  end

  describe '.default' do
    subject(:settings) { described_class.default }

    it 'returns a hash' do
      expect(settings).to be_a(Hash)
    end

    it 'leaves the heartbeat interval to the Tick extension' do
      expect(settings).not_to have_key(:heartbeat_interval)
      expect(Legion::Settings[:extensions][:tick][:heartbeat_interval]).to eq(1)
    end

    it 'enables the CLI with a five-minute review timeout and one-second polling' do
      expect(settings[:channels][:cli]).to include(enabled: true, review_wait_timeout: 300.0, review_poll_interval: 1.0)
    end

    it 'enables functional learning defaults while preserving explicit opt-outs and suppressed quiet hours' do
      expect(settings[:learning]).to include(ask_for_confirmation: true, show_milestones: true,
                                             wait_for_interpretation: true, conversation_thinking: true)
      expect(settings[:absence]).to include(enabled: true, min_intervals: 3)
      expect(settings.dig(:notifications, :quiet_hours, :enabled)).to be(false)
      expect(settings[:partner]).to include(identity_decay_interval_seconds: nil, min_observations: 2)
      policy = {
        absence: { enabled: false },
        learning: { ask_for_confirmation: false, show_milestones: false,
                    wait_for_interpretation: false, conversation_thinking: false }
      }
      Legion::Settings.with_overlay(gaia: policy) do
        active = Legion::Settings[:gaia]
        described_class.validate!(values: active)
        expect(active[:learning]).to include(policy[:learning])
        expect(active[:absence]).to include(policy[:absence])
      end
    end

    it 'has teams channel disabled by default' do
      expect(settings.dig(:channels, :teams, :enabled)).to be false
    end

    it 'has router mode disabled by default' do
      expect(settings.dig(:router, :mode)).to be false
    end

    it 'has session ttl of 86400' do
      expect(settings.dig(:session, :ttl)).to eq(86_400)
    end
  end
end
