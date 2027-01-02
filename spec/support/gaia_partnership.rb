# frozen_string_literal: true

require 'securerandom'
require 'sequel'
require 'sequel/extensions/migration'
require 'legion/apollo/local'
require 'legion/data/local'
require 'legion/extensions/tick'
require 'legion/extensions/agentic/attention/focus'
require 'legion/extensions/agentic/memory/trace'
require 'legion/extensions/agentic/social/calibration'
require 'legion/llm/inference/response'
require File.join(Gem.loaded_specs.fetch('legion-gaia').full_gem_path, 'examples/earned_individuality/idle_tick')

RSpec.shared_context 'a migrated GAIA database' do
  let(:db) { Sequel.sqlite }

  before do
    allow(Legion::Data::Local).to receive(:connection).and_return(db)
    Sequel::TimestampMigrator.new(db, Legion::Gaia::Mind::Store.migrations_path).run
    require 'legion/gaia/mind/models'
  end

  after { db.disconnect }
end

RSpec.shared_context 'a local GAIA input store' do
  let(:db) { Sequel.sqlite }

  before do
    allow(Legion::LLM).to receive(:started?).and_return(false)
    allow(Legion::Data::Local).to receive(:connected?).and_return(true)
    allow(Legion::Data::Local).to receive(:connection).and_return(db)
    allow(Legion::Data::Local).to receive(:register_migrations) do |name:, path:, **|
      Sequel::TimestampMigrator.new(db, path, table: :"schema_migrations_#{name}").run
    end
    coldstart = Gem.loaded_specs.fetch('lex-coldstart').gem_dir
    Legion::Data::Local.register_migrations(
      name: :coldstart, path: File.join(coldstart, 'lib/legion/extensions/coldstart/local_migrations')
    )
    trace_root = Gem.loaded_specs.fetch('lex-agentic-memory').gem_dir
    Legion::Data::Local.register_migrations(
      name: :memory, path: File.join(trace_root, 'lib/legion/extensions/agentic/memory/trace/local_migrations')
    )
    require 'legion/extensions/agentic/memory/trace/models/trace'
  end

  around do |example|
    example.run
  ensure
    db.disconnect
  end
end

RSpec.shared_context 'a verified GAIA partnership' do
  include_context 'a local GAIA input store'

  let(:person) { 'reader-1' }
  let(:agent) { 'instance-1' }
  let(:task) { 'release_review' }

  before do
    Legion::Apollo::Local.reset!
    Legion::Apollo::Local.start
    Legion::Gaia.boot(agent_id: agent)
    expect(Legion::Gaia.status).to include(persistence_ready: true, learning_ready: true)
  end

  after do
    Legion::Gaia.shutdown if Legion::Gaia.started?
    Legion::Apollo::Local.reset!
    Legion::Gaia::BondRegistry.reset!
    Legion::Gaia::BehavioralSynapse.reset!
    Legion::Gaia::ResponseAttribution.reset!
  end

  def install_worker_principal
    stub_const('Legion::Rbac::Principal', Struct.new(:id, :type, keyword_init: true))
  end

  def restart(id: agent, **)
    Legion::Gaia.shutdown
    Legion::Gaia.boot(agent_id: id)
  end

  def narration(text:, stop: :end_turn, **)
    Legion::LLM::Inference::Response.build(
      request_id: 'request', conversation_id: 'dialogue', message: { role: :assistant, content: text },
      stop: { reason: stop }
    )
  end

  def narrator_prompt(message:, messages:)
    return message if message.is_a?(String)
    return unless messages.is_a?(Array) && messages.one?

    row = messages.first
    return unless row.is_a?(Hash) && row[:role] == :user && row[:content].is_a?(String)

    row[:content]
  end

  # Human interpretation/review uses public chat with messages:, while the
  # existing Dream Narrator identifies itself with caller[:mode] = :narrator.
  # Each spec supplies both replies explicitly; this helper invents neither.
  def stub_gaia_chat(human_reply:, &narrator_reply)
    allow(Legion::LLM).to receive(:chat) do |message: nil, messages: nil, caller: nil, **options|
      if caller&.dig(:mode) == :narrator
        prompt = narrator_prompt(message:, messages:)
        raise ArgumentError, 'missing narrator fixture' unless narrator_reply && prompt

        narrator_reply.call(message: prompt, caller:, **options)
      else
        raise ArgumentError, 'missing GAIA chat fixture' unless human_reply && messages

        human_reply.call(messages:, caller:, **options)
      end
    end
  end

  def submit(text:, user: person, id: SecureRandom.uuid, thread: 'c', **context)
    result = Legion::Gaia.observe_turn(
      identity: user, conversation_id: thread, exchange_id: id, content: text, **context
    )
    expect(result).to include(observed: true)
    Legion::Gaia.heartbeat
  end

  def report(user: person, **scope)
    Legion::Gaia.mind_report(identity: user, **scope)
  end

  def advice(id:, user: person, thread: 'c', **)
    Legion::Gaia.advise(
      caller: { requested_by: { type: :human, principal_id: user } }, conversation_id: thread, exchange_id: id
    )
  end

  def directives(id:, **context)
    Array(advice(id: id, **context)[:partner_directives]).map { |item| item.fetch(:text) }
  end
end

# Deferred-turn examples exercise the explicit asynchronous policy. Keeping
# that override in the fixture makes the production default-on path visible
# elsewhere while preserving coverage of the supported false override.
RSpec.shared_context 'a deferred GAIA interpretation' do
  around do |example|
    Legion::Settings.with_overlay(gaia: { learning: { wait_for_interpretation: false } }) { example.run }
  end
end
