# frozen_string_literal: true

require 'spec_helper'
require 'legion/gaia/notification_gate/delay_queue'

RSpec.describe Legion::Gaia::NotificationGate::DelayQueue do
  let(:frame) { Legion::Gaia::OutputFrame.new(content: 'test', channel_id: :cli) }
  subject(:queue) { described_class.new }

  describe '#enqueue + #size + #pending' do
    it 'tracks enqueued frames' do
      queue.enqueue(frame: frame)
      expect(queue.size).to eq(1)
    end

    it 'returns entries with expected keys from pending' do
      queue.enqueue(frame: frame)
      entries = queue.pending
      expect(entries.size).to eq(1)
      entry = entries.first
      expect(entry[:frame]).to eq(frame)
      expect(entry[:queued_at]).to be_a(Time)
      expect(entry[:retry_count]).to eq(0)
    end

    it 'enqueues multiple frames' do
      3.times { queue.enqueue(frame: frame) }
      expect(queue.size).to eq(3)
    end
  end

  describe 'eviction when full' do
    subject(:queue) { described_class.new(max_size: 5) }

    it 'does not exceed max_size' do
      6.times { queue.enqueue(frame: frame) }
      expect(queue.size).to eq(5)
    end

    it 'returns the evicted entry on overflow' do
      oldest = Legion::Gaia::OutputFrame.new(content: 'oldest', channel_id: :cli)
      queue.enqueue(frame: oldest)
      4.times { queue.enqueue(frame: frame) }

      evicted = queue.enqueue(frame: frame)
      expect(evicted).not_to be_nil
      expect(evicted[:frame]).to eq(oldest)
    end

    it 'returns nil when queue is not full' do
      result = queue.enqueue(frame: frame)
      expect(result).to be_nil
    end
  end

  describe 'owner capacity and single use' do
    let(:alice) { frame.with(in_reply_to: 'first', metadata: { identity: 'alice' }) }
    let(:bob) { frame.with(in_reply_to: 'first', metadata: { identity: 'bob' }) }
    subject(:queue) { described_class.new(max_pending_per_owner: 1, max_size: 2) }

    it 'declines duplicate and excess replies without evicting the other owner' do
      expect(queue.enqueue(frame: alice)).to be_nil
      expect(queue.enqueue(frame: alice.with(id: 'retry'))).to include(reason: :duplicate)
      expect(queue.enqueue(frame: alice.with(in_reply_to: 'second'))).to include(reason: :owner_limit)
      expect(queue.enqueue(frame: bob)).to be_nil
      expect(queue.enqueue(frame: frame)).to include(reason: :queue_full)
      expect(queue.pending.map { |entry| entry[:frame] }).to eq([alice, bob])
    end

    it 'claims the exact entry once without disturbing the next one' do
      queue.enqueue(frame: alice)
      queue.enqueue(frame: bob)
      first = queue.pending.first
      expect(queue.take(entry: first)).to equal(first)
      expect(queue.take(entry: first)).to be_nil
      expect(queue.pending).to contain_exactly(a_hash_including(frame: bob))
    end

    it 'honors zero total, personal and delay limits without retaining an entry' do
      [{ max_size: 0 }, { max_pending_per_owner: 0 }, { max_delay: 0 }].each do |options|
        bounded = described_class.new(**options)
        expect(bounded.enqueue(frame: alice)).to include(frame: alice, reason: be_a(Symbol))
        expect(bounded.size).to eq(0)
      end
    end
  end

  describe '#drain_expired' do
    it 'returns expired entries and removes them from the queue' do
      start = Time.utc(2026, 1, 5, 12)
      allow(Time).to receive(:now).and_return(start)
      queue.enqueue(frame: frame)
      allow(Time).to receive(:now).and_return(start + 14_401)

      expired = queue.drain_expired
      expect(expired.size).to eq(1)
      expect(queue.size).to eq(0)
    end

    it 'does not remove non-expired entries' do
      queue.enqueue(frame: frame)
      expired = queue.drain_expired
      expect(expired).to be_empty
      expect(queue.size).to eq(1)
    end

    it 'only removes entries older than max_delay' do
      old_frame = Legion::Gaia::OutputFrame.new(content: 'old', channel_id: :cli)
      new_frame = Legion::Gaia::OutputFrame.new(content: 'new', channel_id: :cli)

      start = Time.utc(2026, 1, 5, 12)
      allow(Time).to receive(:now).and_return(start)
      queue.enqueue(frame: old_frame)
      allow(Time).to receive(:now).and_return(start + 14_401)
      queue.enqueue(frame: new_frame)

      expired = queue.drain_expired
      expect(expired.size).to eq(1)
      expect(expired.first[:frame]).to eq(old_frame)
      expect(queue.size).to eq(1)
      expect(queue.pending.first[:frame]).to eq(new_frame)
    end
  end

  describe '#requeue' do
    it 'refuses an expired entry even if a caller explicitly resubmits it' do
      result = queue.requeue(frame: frame, queued_at: Time.now.utc - queue.max_delay, retry_count: 1)
      expect(result).to include(reason: :expired)
      expect(queue.pending).to be_empty
    end

    it 'preserves the original queued_at while incrementing retry_count' do
      queued_at = Time.now.utc - 120
      queue.requeue(frame: frame, queued_at: queued_at, retry_count: 2)

      entry = queue.pending.first
      expect(entry[:queued_at]).to eq(queued_at)
      expect(entry[:retry_count]).to eq(3)
    end
  end

  describe '#flush' do
    it 'returns all entries' do
      3.times { queue.enqueue(frame: frame) }
      all = queue.flush
      expect(all.size).to eq(3)
    end

    it 'clears the queue after flush' do
      3.times { queue.enqueue(frame: frame) }
      queue.flush
      expect(queue.size).to eq(0)
    end

    it 'returns empty array when queue is empty' do
      expect(queue.flush).to eq([])
    end
  end

  describe '#clear' do
    it 'discards all entries' do
      3.times { queue.enqueue(frame: frame) }
      queue.clear
      expect(queue.size).to eq(0)
    end

    it 'returns empty array after clear' do
      3.times { queue.enqueue(frame: frame) }
      queue.clear
      expect(queue.pending).to be_empty
    end
  end
end
