# frozen_string_literal: true

require 'legion/logging/helper'

require File.join(Gem.loaded_specs.fetch('legion-gaia').full_gem_path, 'examples/earned_individuality/release_checks')

module IndividualityDemo
  PEOPLE = %w[reader-a reader-b].freeze
  QUESTION = 'The queue field changed. Can we ship this release?'
  WARMUP = 'Please review this release.'
  HISTORIES = [
    ['I prefer short answers.', 'I chose rollback over upgrade for this release.', 'The rollback check helped.',
     'We keep missing the rollback check.', 'We keep breaking rollback on releases.'].freeze,
    ['I prefer detailed answers.', 'I chose upgrade over rollback for this release.', 'The upgrade check helped.',
     'We keep missing the upgrade check.', 'We keep breaking upgrades.'].freeze
  ].freeze

  class << self
    include Legion::Logging::Helper
  end

  module_function

  # The worker has access to the framework libraries, but cannot open sockets
  # or send a model request, even if a future tick accidentally attempts one.
  def isolate!(**)
    require 'socket'
    denied = ->(*) { raise SecurityError, 'The offline example attempted network access' }
    [TCPSocket, TCPServer, UDPSocket].each do |socket|
      socket.define_singleton_method(:new, &denied)
      socket.define_singleton_method(:open, &denied)
    end
    Socket.define_singleton_method(:tcp, &denied)
    Socket.define_method(:connect, &denied)
    Socket.define_method(:connect_nonblock, &denied)
  end

  # Only one demo worker can switch a new SQLite file to WAL at a time.
  def setup_database(**)
    File.open('example.setup.lock', 'a', 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      Legion::Data::Local.setup(database: File.absolute_path('example.sqlite3'))
    end
  end

  def load_runtime(agent:, **)
    require 'legion/logging'
    Legion::Logging.setup(level: 'warn', log_file: File::NULL, log_stdout: false, async: false, color: false)
    require 'legion/settings'
    Legion::Settings.load(config_dir: Dir.pwd)
    Legion::Settings.set_prop(:agent, { id: agent })
    require 'legion/llm'
    Legion::Settings[:llm][:enabled] = false
    require 'legion/data/settings'
    require 'legion/data/connection'
    require 'legion/data/local'
    require 'legion/apollo/local'
    require 'legion/extensions/tick'
    require 'legion/extensions/agentic/attention/focus'
    require 'legion/extensions/agentic/memory/trace'
    require 'legion/gaia'
    require File.join(Gem.loaded_specs.fetch('legion-gaia').full_gem_path, 'examples/earned_individuality/idle_tick')
  end

  def with_agent(agent:, **)
    load_runtime(agent: agent)
    raise 'Model inference is enabled' if Legion::Gaia::Mind::Reasoning.enabled?

    guard = ::TracePoint.new(:call) { raise SecurityError, 'The offline example attempted model dispatch' }
    guard.enable(target: Legion::LLM.method(:structured)) do
      setup_database
      Legion::Apollo::Local.start
      Legion::Gaia.boot(agent_id: agent)
      status = Legion::Gaia.status
      raise 'Private storage unavailable' unless status[:persistence_ready] && status[:learning_ready]
      raise 'Agent identity changed' unless Legion::Gaia.agent_id == agent

      yield
    ensure
      Legion::Gaia.shutdown if Legion::Gaia.started?
      Legion::Apollo::Local.shutdown if Legion::Apollo::Local.started?
      Legion::Data::Local.shutdown if Legion::Data::Local.connected?
    end
  end

  def turn(person:, text:, id:, thread: 'past', duplicate: false, **)
    result = Legion::Gaia.observe_turn(identity: person, content: text, channel_id: :cli,
                                       conversation_id: thread, exchange_id: id)
    if duplicate
      raise 'Replayed evidence accepted' unless !result[:observed] && result[:reason] == :duplicate

      return
    end
    raise "Observation refused: #{result[:reason]}" unless result[:observed]

    tick = Legion::Gaia.heartbeat
    raise 'Turn identity drifted' unless tick.values_at(:identity, :exchange_id) == [person, id]

    tick.fetch(:individuality).fetch(:decision)
  end

  def decide(person:, **)
    Legion::Gaia.decide(identity: person, task: 'release_review',
                        options: ::ReleaseChecks::DIRECTIONS.keys, methods: ::ReleaseChecks::METHODS)
  end

  def snapshot(person:, **)
    report = Legion::Gaia.mind_report(identity: person)
    goal = report.fetch(:selected_goal)
    expected = ['active', 'self', 'prevention', false]
    unless goal&.values_at(:status, :origin, :kind, :explicit) == expected
      raise 'Expected a self-originated prevention goal'
    end
    raise 'No independent evidence' unless goal[:evidence_ids].uniq.size >= 2

    { goal_id: goal.fetch(:id), goal: goal.fetch(:content), focus: goal.fetch(:focus),
      observations: report.fetch(:observations), fingerprint: report.fetch(:fingerprint).fetch(:observation_count),
      verbosity: report.fetch(:preferences).transform_keys(&:to_s).fetch('verbosity') }
  end

  def learn(history:, order:, **)
    histories = order == 'swap' ? HISTORIES.reverse : HISTORIES
    PEOPLE.zip(histories).map do |person, sentences|
      raise 'New relationship inherited a decision' unless decide(person: person)[:status] == :abstained

      turn(person: person, text: WARMUP, id: 'welcome')
      turn(person: person, text: WARMUP, id: 'welcome', duplicate: true)
      sentences.each_with_index do |text, index|
        turn(person: person, text: text, id: "turn-#{index}")
        next unless index == 2

        raise 'Two choices did not shape behavior' unless decide(person: person)[:reason] == :observed_choices
      end
      ::ReleaseChecks.practice(identity: person, history: history)
      checkpoint = snapshot(person: person)
      raise 'Unexpected observations' unless checkpoint[:observations] == sentences.size + 1
      raise 'No fingerprint measurements' unless checkpoint[:fingerprint].positive?

      checkpoint
    end
  end

  def replay_duplicates(person:, decision:, **)
    before = snapshot(person: person)
    turn(person: person, text: WARMUP, id: 'welcome', duplicate: true)
    ::ReleaseChecks.replay_receipt(identity: person)
    return if snapshot(person: person) == before && decide(person: person) == decision

    raise 'A replay changed the learned state'
  end

  def review(person:, **)
    checkpoint = snapshot(person: person)
    prepared = Legion::Gaia.mind_report(identity: person).fetch(:preparations)
    item = prepared.find { |entry| entry[:goal_id] == checkpoint[:goal_id] }
    raise 'Private preparation missing or duplicated' unless item && prepared.one?

    tick = turn(person: person, text: QUESTION, id: 'question', thread: 'new-release')
    decision = decide(person: person)
    focus, method = decision.values_at(:focus, :method)
    raise 'Expected a decision' unless decision[:status] == :chosen
    raise 'Heartbeat and decision disagree' unless tick.values_at(:focus, :method) == [focus, method]
    raise 'Preparation and decision disagree' unless item.values_at(:focus, :method) == [focus, method]
    raise 'Lost the original goal' unless checkpoint[:goal_id] == decision.dig(:goal, :id)
    raise 'Wrong method history' unless decision.fetch(:scores).values.all? { |row| row[:attempts] == 3 }

    replay_duplicates(person: person, decision: decision)
    { partner: person, checkpoint: checkpoint, first_check: item.fetch(:first_check), focus: focus, method: method,
      missing: ::ReleaseChecks.check(focus: focus, method: method), verbosity: checkpoint[:verbosity] }
  end

  def unfamiliar(person:, **)
    turn(person: person, text: QUESTION, id: 'question', thread: 'new-release')
    raise 'An unseen owner inherited a preference' unless decide(person: person)[:status] == :abstained
    raise 'An unseen owner inherited a goal' unless Legion::Gaia.mind_report(identity: person).fetch(:goals).empty?
  end

  def resume(**)
    # No prompt, task or desired goal is supplied during these idle ticks.
    PEOPLE.size.times do
      raise 'GAIA did not prepare while idle' unless idle_tick.dig(:preparation, :status) == :prepared
    end
    raise 'Idle replay fabricated work' if idle_tick[:preparation]

    decisions = PEOPLE.map { |person| review(person: person) }
    unfamiliar(person: 'new-reader')
    decisions
  end

  def worker(phase:, agent:, history: nil, order: nil, **)
    unless File.identical?(Dir.pwd, Dir.home) && File.basename(Dir.pwd).start_with?('gaia-demo-')
      raise 'Run the example without worker arguments'
    end

    isolate!
    with_agent(agent: agent) do
      case phase
      when 'explore' then ::MindExplorer.step
      when 'learn' then learn(history: history, order: order)
      when 'resume' then resume
      when 'cold' then PEOPLE.each { |person| unfamiliar(person: person) }
      else raise 'Unknown demo phase'
      end
    end
  end
end
