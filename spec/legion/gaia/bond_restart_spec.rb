# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'open3'
require 'rbconfig'
require 'tmpdir'

RSpec.describe Legion::Gaia::BondRegistry, 'committed contact across processes' do
  def run_worker(directory:, phase:)
    worker = <<~RUBY
      require File.join(Gem.loaded_specs.fetch('legion-gaia').gem_dir, 'examples/earned_individuality/worker')
      IndividualityDemo.isolate!
      IndividualityDemo.with_agent(agent: 'orchard') do
        phase = ARGV.fetch(0)
        registry = Legion::Gaia::BondRegistry
        people = %w[reader-a reader-b]
        people.reverse! unless phase == 'first'
        people.each do |person|
          original = { identity: person, conversation_id: 'thread', exchange_id: 'first',
                       channel_id: :api, content: 'Check the delivery date.' }
          if phase == 'first'
            raise 'missing first observation' unless Legion::Gaia.observe_turn(**original)[:observed]
            raise 'first channel conferred partner status' if registry.partner?(identity: person)
            next
          end

          before = registry.entry(identity: person)
          expected = phase == 'resume' ? 1 : 2
          raise 'wrong restored count' unless before && before[:reinforcement_count] == expected
          raise 'accepted duplicate contact' unless Legion::Gaia.observe_turn(**original)[:reason] == :duplicate
          raise 'duplicate changed strength' unless registry.entry(identity: person)[:strength] == before[:strength]
          if phase == 'resume'
            next_turn = original.merge(exchange_id: 'second', channel_id: :cli)
            raise 'missing second observation' unless Legion::Gaia.observe_turn(**next_turn)[:observed]
          end
          entry = registry.entry(identity: person)
          raise 'did not earn independent familiarity' unless entry[:origin] == :earned && entry[:role] == :partner
          raise 'incorrect observations' unless Legion::Gaia.mind_report(identity: person)[:observations] == 2
          raise 'unintended promotion' if registry.partner_entry
        end
        scores = people.map { |person| registry.entry(identity: person)[:strength] }
        raise 'arrival order changed strength' unless scores.uniq.one?

        # Exit this isolated worker immediately after commit, deliberately
        # skipping the normal shutdown path and its periodic tracker flush.
        ::Process.exit!(0) if phase == 'first'

        8.times { Legion::Gaia.heartbeat }
        people.each do |person|
          report = Legion::Gaia.mind_report(identity: person)
          model = report.fetch(:fingerprint).fetch(:model)
          raise 'lost or duplicated a lexical observation' unless model[:vocabulary_patterns][:observations] == 2
          raise 'lost or duplicated a temporal observation' unless model[:temporal_patterns][:observations] == 2
        end
      end
    RUBY
    env = worker_environment(directory: directory)
    _output, error, status = Open3.capture3(env, RbConfig.ruby, '-rbundler/setup', '-e', worker, phase,
                                            chdir: directory, unsetenv_others: true)
    expect(status).to be_success, "#{phase} failed: #{error}"
  end

  def worker_environment(directory:)
    env = { 'HOME' => directory, 'TMPDIR' => directory, 'LEGION_DNS_BOOTSTRAP' => 'false', 'LEGION_MODE' => 'lite',
            'BUNDLE_GEMFILE' => Bundler.default_gemfile.to_s,
            'BUNDLE_LOCKFILE' => Bundler.default_lockfile.expand_path.to_s,
            'BUNDLE_IGNORE_CONFIG' => 'true', 'BUNDLE_FROZEN' => 'true', 'LANG' => 'en_US.UTF-8',
            'PATH' => "#{File.dirname(RbConfig.ruby)}:/usr/bin:/bin" }
    path = Bundler.settings.path
    env['BUNDLE_PATH'] = File.expand_path(path.base_path, Bundler.root) unless path.use_system_gems?
    env
  end

  it 'recovers each person once across an interrupted flush and a second ordinary restart' do
    root = File.expand_path('../../../tmp', __dir__)
    FileUtils.mkdir_p(root)
    Dir.mktmpdir('bond-restart-', root) do |directory|
      %w[first resume check].each { |phase| run_worker(directory: directory, phase: phase) }
    end
  end
end
