# frozen_string_literal: true

# Run from legion-gaia with bundle exec ruby examples/earned_individuality.rb
# All records are synthetic. The only database lives in the disposable child HOME.
require 'legion/json'
require 'legion/logging/helper'
require 'open3'
require 'rbconfig'
require 'tmpdir'

require File.join(Gem.loaded_specs.fetch('legion-gaia').full_gem_path, 'examples/earned_individuality/worker')
require File.join(Gem.loaded_specs.fetch('legion-gaia').full_gem_path, 'examples/earned_individuality/explorer')

module IndividualityProof
  TRAINING = {
    'one' => %w[stale-contract normal].freeze, 'two' => %w[stale-sample normal].freeze,
    'replica' => %w[stale-contract normal].freeze, 'swap' => %w[stale-contract swap].freeze
  }.freeze

  class << self
    include Legion::Logging::Helper
  end

  module_function

  def child(dir:, phase:, agent:, history: nil, order: nil, input: '', **)
    env = { 'HOME' => dir, 'TMPDIR' => dir, 'PATH' => "#{File.dirname(RbConfig.ruby)}:/usr/bin:/bin",
            'BUNDLE_GEMFILE' => Bundler.default_gemfile.to_s, 'LANG' => 'en_US.UTF-8',
            'BUNDLE_LOCKFILE' => Bundler.default_lockfile.expand_path.to_s,
            'BUNDLE_FROZEN' => 'true', 'BUNDLE_IGNORE_CONFIG' => 'true',
            'LEGION_DNS_BOOTSTRAP' => 'false', 'LEGION_MODE' => 'lite' }
    # Bundler adds the Ruby-specific directory itself. Resolve the configured
    # base before changing into the worker's temporary home.
    path = Bundler.settings.path
    env['BUNDLE_PATH'] = File.expand_path(path.base_path, Bundler.root) unless path.use_system_gems?
    command = [RbConfig.ruby, '-rbundler/setup', File.expand_path(__FILE__), '--worker', phase, agent]
    command.push(history, order) if phase == 'learn'
    output, error, status = Open3.capture3(env, *command, chdir: dir, unsetenv_others: true, stdin_data: input)
    unless status.success?
      location = error[%r{earned_individuality(?:/\w+)?\.rb:\d+}]
      raise "Demo failed during #{phase} (#{status}) at #{location || 'worker setup'}"
    end

    Legion::JSON.load(output)
  end

  def execute(dir:, verbose:, **)
    $stdout.write("Starting two agents together on a fresh database and learning from two reviewers…\n") if verbose
    trained = in_pairs do |agent, (history, order)|
      child(dir: dir, phase: 'learn', agent: agent, history: history, order: order)
    end
    $stdout.write("Restarting each GAIA and letting it prepare while idle…\n\n") if verbose
    child(dir: dir, phase: 'cold', agent: 'fresh')
    restored = in_pairs { |agent, _inputs| child(dir: dir, phase: 'resume', agent: agent) }
    restored.each do |agent, rows|
      raise "Lost state on restart for #{agent}" unless rows.map { |row| row[:checkpoint] } == trained.fetch(agent)
    end
    verify(rows: restored.transform_values { |rows| rows.map { |row| row.except(:partner, :checkpoint) } })
    restored
  end

  # Separate Ruby VMs share a brand-new SQLite file. Preserve presentation
  # order even when either agent reaches the migration boundary first.
  def in_pairs(**, &operation)
    TRAINING.each_slice(2).flat_map do |pair|
      jobs = pair.map do |agent, inputs|
        Thread.new { [agent, operation.call(agent, inputs)] }
      end
      jobs.map(&:value)
    ensure
      jobs&.each(&:join)
    end.to_h
  end

  def verify(rows:, **)
    one, two, replica, swapped = rows.values_at('one', 'two', 'replica', 'swap')
    raise 'Equal histories diverged' unless one == replica
    raise 'Human choices did not follow the swapped history' unless one.reverse == swapped
    unless one.map { |row| row.except(:method) } == two.map { |row| row.except(:method) }
      raise 'Method evidence changed the priority'
    end
    raise 'Expected fixture replay' unless one.all? { |row| row[:method] == 'fixture_replay' }
    raise 'Method did not switch' unless two.all? { |row| row[:method] == 'contract_diff' }

    actual = one.map { |row| row.values_at(:focus, :missing, :verbosity) }
    expected = [%w[rollback queue concise], %w[upgrade queue_name detailed]]
    raise 'Wrong direction, finding or style' unless actual == expected
  end

  def display(rows:, **)
    lines = ['GAIA  |  One shared SQLite file, fresh Ruby processes, no model calls', '',
             "Same question after restart  “#{::IndividualityDemo::QUESTION}”", '',
             'Agent   Partner     First check   Method           Missing field   Style']
    %w[one two].each do |agent|
      rows.fetch(agent).each do |row|
        layout = '%<agent>-8s%<partner>-12s%<focus>-14s%<method>-17s%<missing>-16s%<verbosity>s'
        lines << format(layout, row.merge(agent: agent))
      end
    end
    lines << '' << 'What GAIA prepared before the question'
    rows.fetch('one').each do |row|
      lines << "  #{row[:partner]}  #{row.dig(:checkpoint, :goal)}" << "            #{row[:first_check]}"
    end
    lines << '' << 'PASS  Restart, isolation, duplicate rejection, equivalent histories and swapped histories.'
    lines.join("\n")
  end
end

if $PROGRAM_NAME == __FILE__
  if ARGV.first == '--worker'
    phase, agent, history, order = ARGV.drop(1)
    abort 'Run without worker arguments' unless ARGV.size == (phase == 'learn' ? 5 : 3)
    # The parent reads one JSON result from this pipe. Keep Runner logs on stderr.
    output = $stdout
    $stdout = $stderr
    result = IndividualityDemo.worker(phase: phase, agent: agent, history: history, order: order)
    output.write(Legion::JSON.dump(result))
  elsif ARGV == ['--interactive']
    Dir.mktmpdir('gaia-demo-') { |dir| MindExplorer.new(directory: dir).run }
  else
    abort 'Use --interactive, --json or no arguments.' unless [[], ['--json']].include?(ARGV)
    rows = Dir.mktmpdir('gaia-demo-') { |dir| IndividualityProof.execute(dir: dir, verbose: ARGV.empty?) }
    output = ARGV.empty? ? IndividualityProof.display(rows: rows) : Legion::JSON.dump(rows, pretty: true)
    $stdout.write("#{output}\n")
  end
end
