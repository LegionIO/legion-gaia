# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia, 'cognition summaries' do
  let(:tick) do
    { tick_number: 7, conversation_id: 'thread', exchange_id: 'turn', mode: :full_active,
      results: { memory_retrieval: { count: 1, traces: [{ trace_type: :episodic, content_payload: 'memory' }] } } }
  end

  it 'skips all summary work for filtered active and idle ticks' do
    quiet = Legion::Logging::TaggedLogger.new(segments: ['gaia'], level: :warn)
    ordinary = Legion::Logging::TaggedLogger.new(segments: ['gaia'], level: :info)
    allow(described_class).to receive(:log).and_return(quiet, ordinary)
    expect(described_class).not_to receive(:cognitive_marker_base_parts)

    described_class.send(:log_cognitive_markers, tick, signals: [{ value: 'input' }], observations: [])
    idle = tick.merge(results: { memory_consolidation: {} })
    described_class.send(:log_cognitive_markers, idle, signals: [], observations: [])
  end

  it 'keeps the active signal, scoped identifiers and memory detail without normalizing the full input' do
    entries = []
    logger = instance_double(Legion::Logging::TaggedLogger)
    allow(logger).to receive(:info) { |message = nil, &event| entries << (message || event.call) }
    allow(described_class).to receive(:log).and_return(logger)
    first = '界' * 23
    second = 'é' * 24
    text = "  #{first}\t \n#{second}#{'z' * 100_000}"
    expect(text).not_to receive(:strip)
    expect(text).not_to receive(:gsub)
    signal = { value: text, source_type: :human_direct, salience: 0.4 }
    described_class.send(:log_cognitive_markers, tick, signals: [signal], observations: [{ bond_role: :partner }])

    expect(entries).to contain_exactly(
      include('memory tick=7', 'content="memory"'),
      include('cognition tick=7', 'conversation_id=thread exchange_id=turn', 'mode=full_active',
              'phases=memory_retrieval', 'partner_observations=1', 'src=human_direct salience=0.4',
              "text=\"#{first} #{second}...\"")
    )
  end

  it 'collapses whitespace and adds the ellipsis only when another visible character exists' do
    spaces = " \t\n" * 10_000
    expect(described_class.send(:truncate_text, "#{spaces}a#{spaces}β#{spaces}", 3)).to eq('a β')
    expect(described_class.send(:truncate_text, "a#{spaces}βc", 3)).to eq('a β...')
    expect(described_class.send(:truncate_text, spaces, 3)).to eq('')
    expect(described_class.send(:truncate_text, nil, 3)).to be_nil
  end
end
