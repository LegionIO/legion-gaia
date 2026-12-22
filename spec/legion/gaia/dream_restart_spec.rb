# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'open3'
require 'rbconfig'
require 'tmpdir'

RSpec.describe Legion::Gaia, 'idle dreams after restart' do
  # Reuse the example's offline worker and its isolated SQLite installation.
  # Each invocation starts with a fresh VM, including a fresh Tick registry.
  def run_worker(directory:, step:)
    worker = <<~RUBY
      require File.join(Gem.loaded_specs.fetch('legion-gaia').gem_dir, 'examples/earned_individuality/worker')
      IndividualityDemo.isolate!
      IndividualityDemo.with_agent(agent: 'reader-agent') do
        if ARGV.first == 'learn'
          IndividualityDemo.turn(person: 'reader', text: 'For releases, always check rollback first.', id: 'first')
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
          raise 'missing backoff' unless clock && clock.values_at(:last_dream_completed_at, :last_dream_deferred_at).any?
        end
      end
    RUBY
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

  it 'resumes the learned clock once without new input and retains backoff in a third process' do
    root = File.expand_path('../../../tmp', __dir__)
    FileUtils.mkdir_p(root)
    Dir.mktmpdir('dream-restart-', root) do |directory|
      %w[learn resume backoff].each { |step| run_worker(directory: directory, step: step) }
    end
  end
end
