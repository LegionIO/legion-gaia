# frozen_string_literal: true

require 'legion/logging/helper'
require 'securerandom'

# A local inspector of real decisions. Every action runs under a fresh Ruby VM.
# Text travels over a pipe, never in process arguments or a provider request.
class MindExplorer
  include Legion::Logging::Helper

  class << self
    include Legion::Logging::Helper
  end

  HELP = [
    'Enter a message, or use /agent LABEL, /person LABEL, /new, /idle, /mind, /resolve, /dismiss or /quit.',
    'Try "Can we ship?" followed by "What about the sources?" in three conversations.',
    'Use /new between conversations, then /idle and "Can we ship?" again.'
  ].freeze
  NAME = /\A[a-z0-9][a-z0-9_-]{0,31}\z/i

  def initialize(directory:, **)
    @dir = directory
    @agent = 'one'
    @person = 'reader-a'
    @thread = SecureRandom.uuid
  end

  def run(**)
    say(line: 'GAIA decision explorer · temporary local database · no model or network calls')
    say(line: 'A new process handles each input. Closing the explorer discards the demo data.')
    HELP.each { |line| say(line: line) }
    prompt
    $stdin.each_line do |line|
      text = line.strip
      break if text == '/quit'

      handle(text: text) unless text.empty?
      prompt
    end
  end

  def self.step(**)
    input = Legion::JSON.load($stdin.read)
    user = input.fetch(:person)
    info = case input[:action]
           when 'message'
             ask(identity: user, conversation_id: input.fetch(:thread), text: input.fetch(:text))
           when '/idle' then { idle: ::IndividualityDemo.idle_tick.dig(:preparation, :status) || 'nothing due' }
           when '/resolve', '/dismiss' then close_goal(identity: user, action: input[:action])
           else {}
           end
    info.merge(report: Legion::Gaia.mind_report(identity: user))
  end

  def self.ask(identity:, conversation_id:, text:, **)
    exchange_id = SecureRandom.uuid
    result = Legion::Gaia.observe_turn(identity: identity, conversation_id: conversation_id,
                                       exchange_id: exchange_id, content: text, channel_id: :cli)
    return { reason: result[:reason] } unless result[:observed]

    decision = Legion::Gaia.heartbeat.dig(:individuality, :decision)
    caller = { requested_by: { type: :human, principal_id: identity } }
    proposal = Legion::Gaia.advise(caller: caller, conversation_id: conversation_id, exchange_id: exchange_id)
    { decision: decision, guidance: Array(proposal[:partner_directives]).map { |item| item[:text] } }
  end

  def self.close_goal(identity:, action:, **)
    goal = Legion::Gaia.mind_report(identity: identity)[:selected_goal]
    return { reason: 'no selected goal' } unless goal

    outcome = action == '/resolve' ? 'resolved' : 'abandoned'
    result = Legion::Gaia.record_goal_feedback(identity: identity, goal_id: goal[:id], outcome: outcome,
                                               evidence_id: SecureRandom.uuid)
    { disposition: result[:recorded] ? outcome : result[:reason] }
  end

  private

  def prompt(**)
    $stdout.write("\n#{@agent} / #{@person} > ")
    $stdout.flush
  end

  def handle(text:, **)
    command, name = text.split(' ', 2)
    case command
    when '/agent', '/person'
      return say(line: 'Use a short, non-personal label, such as one or reader-a.') unless name&.match?(NAME)

      command == '/agent' ? @agent = name : @person = name
      @thread = SecureRandom.uuid
      query(action: '/mind')
    when '/new'
      @thread = SecureRandom.uuid
      say(line: 'New conversation. Same agent and person.')
    when '/idle', '/mind', '/resolve', '/dismiss'
      query(action: command)
    else
      return HELP.each { |line| say(line: line) } if text.start_with?('/')

      query(action: 'message', text: text)
    end
  end

  def query(action:, text: nil, **)
    input = { action: action, text: text, person: "demo-#{@person}", thread: @thread }
    result = ::IndividualityProof.child(dir: @dir, phase: 'explore', agent: "demo-#{@agent}",
                                        input: Legion::JSON.dump(input))
    say(line: '') unless $stdin.tty?
    say(line: "Skipped · #{result[:reason]}") if result[:reason]
    say(line: "Goal · #{result[:disposition]}") if result[:disposition]
    say(line: "Idle · #{result[:idle]}") if result[:idle]
    display(report: result.fetch(:report))
    decision = result[:decision]
    say(line: "Decision · #{decision[:focus] || 'no learned priority'} (#{decision[:reason]})") if decision
    Array(result[:guidance]).each { |item| say(line: "Proposed guidance · #{item}") }
  end

  def display(report:, **)
    return say(line: 'No history for this pair.') unless report[:available]

    settings = report[:preferences].map { |field, value| "#{field}=#{value}" }
    count = report[:observations]
    say(line: ["#{count} #{count == 1 ? 'observation' : 'observations'}", *settings].join(' · '))
    goal = report[:selected_goal]
    if goal
      say(line: "Selected goal · #{goal[:content]}")
      Array(report.dig(:decision, :reasons)).each { |reason| say(line: "Why · #{reason}") }
    else
      say(line: 'No selected goal.')
    end
    report[:anticipations].each do |forecast|
      say(line: "Follow-up for #{forecast[:task]} · #{forecast[:focus] || 'uncertain'} " \
                "(#{forecast[:support]} of #{forecast[:opportunities]} independent conversations)")
    end
    report[:preparations].each { |item| say(line: "Prepared · #{item[:first_check]}") }
  end

  def say(line:, **)
    $stdout.write("#{line}\n")
  end
end
