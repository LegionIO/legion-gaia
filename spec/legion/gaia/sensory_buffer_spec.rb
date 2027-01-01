# frozen_string_literal: true

RSpec.describe Legion::Gaia::SensoryBuffer do
  subject(:buffer) { described_class.new }

  describe '#push' do
    it 'adds a signal to the buffer' do
      buffer.push(signal: { salience: 0.5 })
      expect(buffer.size).to eq(1)
    end

    it 'normalizes hash signals with defaults' do
      buffer.push(signal: { value: 'test' })
      signals = buffer.drain
      expect(signals.first).to include(:received_at, :salience, :source_type)
    end

    it 'wraps non-hash signals' do
      buffer.push(signal: 'raw_string')
      signals = buffer.drain
      expect(signals.first[:value]).to eq('raw_string')
    end

    it 'applies a smaller signal capacity on the next write and keeps the latest inputs' do
      3.times { |index| buffer.push(signal: { value: index }) }
      Legion::Settings.with_overlay(gaia: { tick: { signal_capacity: 2 } }) do
        expect(buffer.push(signal: { value: 3 })).to eq(2)
      end
      expect(buffer.drain.map { |signal| signal[:value] }).to eq([2, 3])
    end

    it 'caps at MAX_BUFFER_SIZE' do
      (Legion::Gaia::SensoryBuffer::MAX_BUFFER_SIZE + 10).times { |i| buffer.push(signal: { i: i }) }
      expect(buffer.size).to eq(Legion::Gaia::SensoryBuffer::MAX_BUFFER_SIZE)
    end
  end

  describe '#drain' do
    it 'returns all signals and clears the buffer' do
      buffer.push(signal: { a: 1 })
      buffer.push(signal: { b: 2 })

      signals = buffer.drain
      expect(signals.size).to eq(2)
      expect(buffer.size).to eq(0)
    end

    it 'returns empty array when buffer is empty' do
      expect(buffer.drain).to eq([])
    end
  end

  describe '#empty?' do
    it 'returns true when empty' do
      expect(buffer.empty?).to be true
    end

    it 'returns false when signals present' do
      buffer.push(signal: { x: 1 })
      expect(buffer.empty?).to be false
    end
  end

  describe '#drain_scope' do
    it 'keeps queued private inputs in order while anonymous exchanges continue during a pause' do
      buffer.push(signal: { identity: 'human', value: 'first' })
      buffer.push(signal: { exchange_id: 'ambient', value: 'second' })
      buffer.push(signal: { exchange_id: 'ambient', value: 'third' })
      buffer.push(signal: { principal_id: 'human', value: 'fourth' })
      expect(buffer.drain_scope(allow_private: false).map { |item| item[:value] }).to eq(%w[second third])
      expect(buffer.drain_scope(allow_private: false)).to be_empty
      expect(buffer.drain_scope.first[:value]).to eq('first')
      expect(buffer.drain_scope.first[:value]).to eq('fourth')
    end

    it 'keeps rapid requests separate and preserves arrival order across owners and conversations' do
      buffer.push(signal: { identity: 'A', conversation_id: 'one', exchange_id: 'e1', value: 'a1' })
      buffer.push(signal: { identity: 'A', conversation_id: 'one', exchange_id: 'e2', value: 'a2' })
      buffer.push(signal: { identity: 'B', conversation_id: 'one', exchange_id: 'e2', value: 'b1' })
      buffer.push(signal: { identity: 'A', conversation_id: 'two', exchange_id: 'e2', value: 'a3' })
      buffer.push(signal: { identity: 'A', conversation_id: 'one', exchange_id: 'e2', value: 'a4' })
      expect(buffer.drain_scope.map { |signal| signal[:value] }).to eq(['a1'])
      expect(buffer.drain_scope.map { |signal| signal[:value] }).to eq(['a2'])
      expect(buffer.drain_scope.map { |signal| signal[:value] }).to eq(['b1'])
      expect(buffer.drain_scope.map { |signal| signal[:value] }).to eq(['a3'])
      expect(buffer.drain_scope.map { |signal| signal[:value] }).to eq(['a4'])
      expect(buffer.drain_scope).to eq([])
    end

    it 'groups only adjacent signals with the same known exchange' do
      frame = { principal_id: 'A', session_continuity_id: 's1', exchange_id: 'e1' }
      buffer.push(signal: frame.merge(value: 'message'))
      buffer.push(signal: frame.merge(value: 'attachment'))
      buffer.push(signal: frame.merge(value: 'other', session_continuity_id: 's2'))
      expect(buffer.drain_scope.map { |signal| signal[:value] }).to eq(%w[message attachment])
      expect(buffer.drain_scope.map { |signal| signal[:value] }).to eq(['other'])
    end

    it 'does not assume unrelated frames without exchange IDs belong to one turn' do
      buffer.push(signal: { identity: 'A', value: 'first' })
      buffer.push(signal: { identity: 'A', value: 'second' })
      expect(buffer.drain_scope.map { |signal| signal[:value] }).to eq(['first'])
      expect(buffer.drain_scope.map { |signal| signal[:value] }).to eq(['second'])
    end

    it 'keeps the original owner and exchange when the caller reuses an input hash' do
      owner = +'alice'
      exchange = +'original'
      signal = { identity: owner, exchange_id: exchange, value: 'private' }
      expect(buffer.push(signal: signal)).to eq(1)
      signal[:identity] = 'bob'
      owner.replace('bob')
      exchange.replace('another')
      expect(buffer.drain_scope.first).to include(identity: 'alice', exchange_id: 'original')
    end

    it 'erases only the terminated identity before its queued work can run' do
      buffer.push(signal: { identity: 'A', conversation_id: 'one', value: 'private' })
      buffer.push(signal: { identity: 'B', conversation_id: 'one', value: 'retained' })
      expect(buffer.erase_identity!(identity: 'A')).to eq(1)
      expect(buffer.drain_scope.map { |signal| signal[:value] }).to eq(['retained'])
    end
  end
end
