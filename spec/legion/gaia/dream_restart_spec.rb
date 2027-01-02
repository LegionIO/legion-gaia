# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'open3'
require 'rbconfig'
require 'tmpdir'

RSpec.describe Legion::Gaia, 'idle dreams after restart' do
  # Reuse the example's offline worker and its isolated SQLite installation.
  # Each invocation starts with a fresh VM, including a fresh Tick registry.
  def clock_worker
    <<~RUBY
      require File.join(Gem.loaded_specs.fetch('legion-gaia').gem_dir, 'examples/earned_individuality/worker')
      IndividualityDemo.isolate!
      IndividualityDemo.with_agent(agent: 'reader-agent') do
        if ARGV.first == 'learn'
          IndividualityDemo.turn(person: 'reader', text: 'For releases, always check rollback first.', id: 'first')
          next
        end
        if ARGV.first == 'admit'
          result = Legion::Gaia.observe_turn(identity: 'reader', conversation_id: 'thread', exchange_id: 'first',
                                             content: 'For releases, always check rollback first.')
          raise 'no accepted work' unless result[:learned] && Legion::Gaia.sensory_buffer.size == 1
          raise 'unexpected tick' unless Legion::Gaia.tick_count.zero?

          next
        end

        timing = { active_timeout: 0.000001, sentinel_to_dream_threshold: 0.000001, dream_idle_threshold: 0.000001 }
        Legion::Settings.with_overlay(extensions: { tick: timing }) do
          raise 'unexpected input after restart' unless Legion::Gaia.sensory_buffer.empty?
          if ARGV.first == 'resume'
            first = Legion::Gaia.heartbeat
            raise 'missing sentinel' unless first.values_at(:identity, :mode) == ['reader', :sentinel]
            result = Legion::Gaia.heartbeat
            raise 'wrong dream owner' unless result[:identity] == 'reader'
            raise 'missing dream' unless result[:phases_scheduled].include?(:dream_narration)
            raise 'learning replayed' unless Legion::Gaia.mind_report(identity: 'reader')[:observations] == 1
          end
          2.times { raise 'duplicate dream' if Legion::Gaia.heartbeat[:identity] }
          clock = Legion::Gaia.registry.tick_host_for(identity: 'reader').idle_clock
          marks = clock&.values_at(:last_dream_completed_at, :last_dream_deferred_at)
          raise 'missing backoff' unless marks&.any?
        end
      end
    RUBY
  end

  def history_worker
    <<~'RUBY'
      require File.join(Gem.loaded_specs.fetch('legion-gaia').gem_dir, 'examples/earned_individuality/worker')
      IndividualityDemo.isolate!
      IndividualityDemo.with_agent(agent: 'reader-agent') do
        require 'legion/extensions/agentic/language/narrator'
        require 'legion/extensions/agentic/self/reflection'
        Legion::Gaia.registry.rediscover
        prompts = []
        require 'legion/llm/inference/response'
        Legion::LLM.define_singleton_method(:started?) { Legion::Settings[:llm][:enabled] == true }
        Legion::LLM.define_singleton_method(:chat) do |message: nil, messages: nil, caller:, **|
          raise 'unexpected inference' unless caller[:mode] == :narrator
          prompt = message
          if prompt.nil? && messages.is_a?(Array) && messages.one?
            row = messages.first
            prompt = row[:content] if row.is_a?(Hash) && row[:role] == :user && row[:content].is_a?(String)
          end
          raise 'missing narrator prompt' unless prompt.is_a?(String)

          prompts << Legion::JSON.load(prompt)
          message = { role: :assistant, content: "Journal note from #{ARGV.first} number #{prompts.size}." }
          Legion::LLM::Inference::Response.build(request_id: 'request', conversation_id: 'dialogue',
                                                 message: message, stop: { reason: :end_turn })
        end
        store = Legion::Gaia::Mind::Store.new(database: Legion::Data::Local.connection, agent_id: 'reader-agent')
        Legion::Gaia.heartbeat unless ARGV.first == 'seed'
        [0, 1, 3].each_with_index do |limit, position|
          project = "project-#{limit}"
          key = store.digest(parts: ['project', project])
          scope = { identity: 'reader', project: project }
          if ARGV.first == 'seed'
            ['I prefer short answers.', 'For releases, always check rollback first.'].each_with_index do |text, index|
              result = Legion::Gaia.observe_turn(**scope, content: text, conversation_id: 'c',
                                                exchange_id: "#{project}-#{index}")
              raise 'human input refused' unless result[:observed]
              Legion::Gaia.heartbeat
            end
          else
            state = store.read(identity: 'reader')
            row = state.fetch(:contexts).find { |context| context[:key] == key }
            history = row.fetch(:dream_reviews, [])
            raise "bad history limit #{limit}" unless history.size == limit
            raise 'invalid history' unless history.all? { |item| item[:fingerprints][:next_checks] }
            raise 'prose in the old receipt format' if Legion::JSON.dump(history).include?('Journal note')
            goal = Legion::Gaia.mind_report(**scope).fetch(:selected_goal)
            raise 'narration changed the decision' unless goal[:focus] == 'rollback'
          end
          if ARGV.first == 'resolve'
            feedback = Legion::Gaia.goal_feedback(**scope, goal_id: goal[:id], outcome: 'resolved',
                                                  evidence_id: "resolved-#{limit}")
            raise 'goal resolution failed' unless feedback[:recorded]
          end
          narrator = { dream_history_limit: limit }
          extensions = { agentic: { language: { narrator: narrator } } }
          Legion::Settings.with_overlay(llm: { enabled: true }, extensions: extensions) do
            host = Legion::Gaia.registry.tick_host_for(identity: 'reader', context_key: key)
            (ARGV.first == 'seed' ? 4 : 1).times do
              host.set_mode(mode: :dormant_active)
              result = Legion::Gaia.heartbeat
              raise 'missing offline dream' unless result.dig(:results, :dream_narration, :success)
            end
          end
          next if ARGV.first == 'seed'

          prompt = prompts.last
          if ARGV.first == 'recover'
            last = 4 * (position + 1)
            notes = (last - limit + 1..last).map { |index| "Journal note from seed number #{index}." }
            raise 'incorrect earlier reviews' unless prompt.fetch(:previous_narrations) == notes
            raise 'history counted as evidence' if Legion::JSON.dump(prompt[:current]).include?('Journal note')
            raise 'dream added contacts' unless Legion::Gaia.mind_report(**scope)[:observations] == 6
            next
          end
          raise 'recalled closed work' unless prompt.fetch(:previous_narrations).empty?
          raise 'wrong current review' unless prompt.fetch(:current).keys == [:preferences]
          expected = limit.zero? ? [] : %w[next_checks open_goals questions]
          raise 'wrong changed categories' unless prompt.fetch(:changed_since_last_dream, []).sort == expected
        end
      end
    RUBY
  end

  def run_worker(directory:, step:, worker: clock_worker)
    env = { 'HOME' => directory, 'TMPDIR' => directory, 'LEGION_DNS_BOOTSTRAP' => 'false', 'LEGION_MODE' => 'lite',
            'BUNDLE_GEMFILE' => Bundler.default_gemfile.to_s,
            'BUNDLE_LOCKFILE' => Bundler.default_lockfile.expand_path.to_s,
            'BUNDLE_IGNORE_CONFIG' => 'true', 'BUNDLE_FROZEN' => 'true', 'LANG' => 'en_US.UTF-8',
            'PATH' => "#{File.dirname(RbConfig.ruby)}:/usr/bin:/bin" }
    path = Bundler.settings.path
    env['BUNDLE_PATH'] = File.expand_path(path.base_path, Bundler.root) unless path.use_system_gems?
    _output, error, status = Open3.capture3(env, RbConfig.ruby, '-rbundler/setup', '-e', worker, step,
                                            chdir: directory, unsetenv_others: true)
    expect(status).to be_success, "#{step} failed: #{error}"
  end

  %w[admit learn].each do |initial|
    it "resumes once after #{initial} without new input and retains backoff in a third process" do
      root = File.expand_path('../../../tmp', __dir__)
      FileUtils.mkdir_p(root)
      Dir.mktmpdir('dream-restart-', root) do |directory|
        [initial, 'resume', 'backoff'].each { |step| run_worker(directory: directory, step: step) }
      end
    end
  end

  it 'restores 0, 1 and 3 scoped narrations in a new process and retires them when the goal closes' do
    root = File.expand_path('../../../tmp', __dir__)
    FileUtils.mkdir_p(root)
    Dir.mktmpdir('dream-history-', root) do |directory|
      %w[seed recover resolve].each { |step| run_worker(directory: directory, step: step, worker: history_worker) }
    end
  end
end
