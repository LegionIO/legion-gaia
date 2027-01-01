# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::DreamMemory do
  let(:person) { 'reader-a' }
  let(:source) do
    { kind: 'wonder', wonder_id: '6b043c86-ad2a-4124-9776-d7025537ab18',
      domain: 'mechanisms', source_trace_ids: ['root'] }
  end
  let(:cue) do
    { status: :current, source: source, question: 'What changes the mechanism?',
      revision: 'a' * 64, trace_ids: ['root'], support: :known }
  end
  let(:rows) do
    %w[pressure temperature].map do |term|
      { trace_id: term, partition_id: 'agent-a', domain_tags: ['mechanisms', "owner:#{person}"],
        content_payload: { identity: person, context_key: 'global', conversation_id: "prior-#{term}",
                           content: "#{term} regulator" } }
    end
  end
  let(:runner) do
    Class.new do
      attr_reader :queries, :ranks

      def initialize(rows)
        @rows = rows
        @queries = []
        @ranks = []
      end

      def retrieve_by_domain(domain_tag:, limit:, agent_id:, identity:, **)
        @queries << { domain_tag: domain_tag, limit: limit, agent_id: agent_id, identity: identity }
        { success: true, traces: @rows.first(limit) }
      end

      def retrieve_ranked(trace_ids:, agent_id:, identity:, **)
        @ranks << { trace_ids: trace_ids, agent_id: agent_id, identity: identity }
        { success: true, traces: @rows.select { |row| trace_ids.include?(row[:trace_id]) }
                                      .map { |row| { trace: row, score: 0.8 } } }
      end
    end.new(rows)
  end

  before do
    allow(Legion::Gaia).to receive_messages(agent_id: 'agent-a', private_capability?: true)
  end

  def audit(terms:)
    described_class.audit(runner: runner, identity: person, context_key: 'global', cue: cue, query_terms: terms)
  end

  it 'uses the same source and candidate set with a changed current distinction before native ranking' do
    pressure = audit(terms: ['pressure'])
    temperature = audit(terms: ['temperature'])
    expect(pressure).to include(success: true, count: 1, related: false,
                                question_use: { source: source, revision: cue[:revision],
                                                trace_ids: ['pressure'], consumer: :memory_audit })
    expect(temperature.dig(:question_use, :trace_ids)).to eq(['temperature'])
    expect(runner.queries.map { |query| query[:domain_tag] }).to eq(%w[mechanisms mechanisms])
    expect(runner.ranks.map { |query| query[:trace_ids] }).to eq([['pressure'], ['temperature']])
    expect(rows.map { |row| row[:trace_id] }).to eq(%w[pressure temperature])
  end

  it 'does not treat domain membership alone as question relevance or claim use for no match' do
    expect(audit(terms: ['unrelated'])).to include(status: :skipped, reason: :no_candidates)
    expect(runner.queries.size).to eq(1)
    expect(runner.ranks).to be_empty
  end

  it 'independently filters candidate project, identity and partition before ranking' do
    rows << rows.first.merge(trace_id: 'other-project',
                             content_payload: rows.first[:content_payload].merge(context_key: 'another'))
    rows << rows.first.merge(trace_id: 'other-agent', partition_id: 'agent-b')
    rows << rows.first.merge(trace_id: 'other-owner', domain_tags: ['mechanisms', 'owner:another'])
    result = audit(terms: ['pressure'])
    expect(result.dig(:question_use, :trace_ids)).to eq(['pressure'])
    expect(runner.ranks.last[:trace_ids]).to eq(['pressure'])
  end
end
