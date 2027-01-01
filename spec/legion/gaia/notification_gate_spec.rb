# frozen_string_literal: true

RSpec.describe Legion::Gaia::NotificationGate do
  let(:frame_normal) do
    Legion::Gaia::OutputFrame.new(content: 'hello', channel_id: :cli, metadata: {})
  end

  let(:frame_urgent) do
    Legion::Gaia::OutputFrame.new(content: 'urgent', channel_id: :cli, metadata: { priority: :urgent })
  end

  let(:frame_critical) do
    Legion::Gaia::OutputFrame.new(content: 'critical', channel_id: :cli, metadata: { priority: :critical })
  end

  let(:frame_low) do
    Legion::Gaia::OutputFrame.new(content: 'low', channel_id: :cli, metadata: { priority: :low })
  end

  describe 'outside quiet hours' do
    subject(:gate) { described_class.new }

    before { allow(gate.schedule_evaluator).to receive(:quiet?).and_return(false) }

    it 'returns :deliver for normal priority' do
      expect(gate.evaluate(frame: frame_normal)).to eq(:deliver)
    end

    it 'returns :deliver for urgent priority' do
      expect(gate.evaluate(frame: frame_urgent)).to eq(:deliver)
    end
  end

  describe 'during quiet hours' do
    subject(:gate) { described_class.new }

    before { allow(gate.schedule_evaluator).to receive(:quiet?).and_return(true) }

    it 'honors the configured string priority and preserves unrelated notification defaults' do
      local = described_class.new(settings: { notifications: { priority_override: 'critical' } })
      allow(local.schedule_evaluator).to receive(:quiet?).and_return(true)
      expect(local.evaluate(frame: frame_urgent)).to eq(:delay)
      expect(local.evaluate(frame: frame_critical)).to eq(:deliver)
      expect(local.delay_queue.max_size).to eq(Legion::Settings[:gaia][:notifications][:delay_queue_max])
      expect(gate.evaluate(frame: frame_urgent)).to eq(:deliver)
    end

    it 'returns :delay for normal priority' do
      expect(gate.evaluate(frame: frame_normal)).to eq(:delay)
    end

    it 'keeps an unreachable low priority out of the delay queue' do
      expect(gate.evaluate(frame: frame_low)).to eq(:withheld)
    end

    it 'returns :deliver for urgent priority (priority override)' do
      expect(gate.evaluate(frame: frame_urgent)).to eq(:deliver)
    end

    it 'returns :deliver for critical priority (always overrides)' do
      expect(gate.evaluate(frame: frame_critical)).to eq(:deliver)
    end
  end

  describe '#enqueue and #pending_count' do
    subject(:gate) { described_class.new }

    it 'increases pending_count after enqueue' do
      expect { gate.enqueue(frame: frame_normal) }.to change(gate, :pending_count).from(0).to(1)
    end

    it 'tracks multiple enqueued frames' do
      gate.enqueue(frame: frame_normal)
      gate.enqueue(frame: frame_urgent)
      expect(gate.pending_count).to eq(2)
    end
  end

  describe '#process_delayed' do
    subject(:gate) { described_class.new }

    context 'when quiet hours end' do
      before do
        allow(gate.schedule_evaluator).to receive(:quiet?).and_return(false)
        gate.enqueue(frame: frame_normal)
        gate.enqueue(frame: frame_urgent)
      end

      it 'returns all pending frames' do
        result = gate.process_delayed
        expect(result).to contain_exactly(frame_normal, frame_urgent)
      end

      it 'drops pending_count to 0' do
        gate.process_delayed
        expect(gate.pending_count).to eq(0)
      end
    end

    context 'while still quiet' do
      before do
        allow(gate.schedule_evaluator).to receive(:quiet?).and_return(true)
        gate.enqueue(frame: frame_normal)
      end

      it 'returns empty array' do
        expect(gate.process_delayed).to be_empty
      end

      it 'leaves pending_count unchanged' do
        expect { gate.process_delayed }.not_to change(gate, :pending_count)
      end
    end

    context 'when presence still blocks delivery after quiet hours end' do
      before do
        allow(gate.schedule_evaluator).to receive(:quiet?).and_return(false)
        gate.update_presence(availability: 'DoNotDisturb')
        gate.enqueue(frame: frame_normal)
      end

      it 'requeues the frame instead of flushing it' do
        result = gate.process_delayed
        expect(result).to be_empty
        expect(gate.pending_count).to eq(1)
      end
    end
  end

  describe '#flush!' do
    subject(:gate) { described_class.new }

    it 'returns all enqueued frames and clears the queue' do
      gate.enqueue(frame: frame_normal)
      gate.enqueue(frame: frame_urgent)
      result = gate.flush!
      expect(result).to contain_exactly(frame_normal, frame_urgent)
      expect(gate.pending_count).to eq(0)
    end
  end

  describe 'identity-scoped lifecycle barriers' do
    subject(:gate) do
      Legion::Settings.with_overlay(gaia: { notifications: { enabled: false } }) { described_class.new }
    end

    before { Legion::Gaia::BondRegistry.reset! }
    after { Legion::Gaia::BondRegistry.reset! }

    it 'erases only the requested owner while preserving other pending work' do
      alice = frame_normal.with(metadata: { identity: 'Alice' })
      bob = frame_normal.with(metadata: { identity: 'alice' })
      gate.enqueue(frame: alice)
      gate.enqueue(frame: bob)
      gate.enqueue(frame: frame_normal)
      expect(gate.erase_identity!(identity: 'Alice')).to eq(1)
      expect(gate.flush!).to contain_exactly(bob, frame_normal)
    end

    it 'retains the original owner even if the caller edits the metadata or its strings' do
      owner = +'alice'
      metadata = { identity: owner }
      gate.enqueue(frame: frame_normal.with(metadata: metadata))
      owner.replace('bob')
      metadata.clear
      expect(gate.erase_identity!(identity: 'alice')).to eq(1)
      expect(gate.pending_count).to eq(0)
    end

    it 'does not let priority or disabled notifications bypass a terminated owner' do
      Legion::Gaia::BondRegistry.record_bond_state!(identity: 'alice', state: :terminated)
      blocked = frame_critical.with(metadata: { identity: 'alice', priority: :critical })
      gate.enqueue(frame: blocked)
      allow(gate.schedule_evaluator).to receive(:quiet?).and_return(false)
      expect(gate.evaluate(frame: blocked)).to eq(:discard)
      expect(gate.process_delayed).to be_empty
      expect(gate.pending_count).to eq(0)
    end
  end

  describe 'scoped decisions' do
    subject(:gate) { described_class.new }

    let(:alice) { frame_normal.with(metadata: { identity: 'alice' }) }
    let(:bob) { frame_normal.with(metadata: { identity: 'bob' }) }

    before { Legion::Gaia::BondRegistry.reset! }
    after { Legion::Gaia::BondRegistry.reset! }

    it 'keeps both independent observations when workers register the same channel together' do
      subject_gate = gate
      first = Queue.new
      device = { identity: 'alice', channel_id: :cli }
      workers = [
        Thread.new { first.pop && subject_gate.update_behavioral(**device, arousal: 1.0, idle_seconds: 0) },
        Thread.new { first.pop && subject_gate.update_presence(**device, availability: 'Busy') }
      ]
      workers.size.times { first << true }
      workers.each(&:value)
      gate.update_presence(**device, availability: 'Available')
      expect(gate.evaluate(frame: alice)).to eq(:delay)
      gate.update_presence(**device, availability: 'Busy')
      gate.update_behavioral(**device, arousal: 0.0, idle_seconds: 7200)
      expect(gate.evaluate(frame: alice)).to eq(:delay)
      expect(gate.evaluate(frame: bob)).to eq(:deliver)
    end

    it 'retires the queue without waiting on a submission that has not reached it' do
      proceed = writer = retirement = nil
      entered = Queue.new
      proceed = Queue.new
      allow(gate.delay_queue).to receive(:enqueue).and_wrap_original do |operation, **args|
        entered << true
        proceed.pop
        operation.call(**args)
      end
      writer = Thread.new { gate.enqueue(frame: alice) }
      expect(entered.pop(timeout: 5)).to be(true)
      retirement = Thread.new { gate.clear! }
      expect(retirement.join(5)).to be(retirement)
      proceed << true
      expect(writer.value).to eq(:retired)
      expect(gate.pending_count).to eq(0)
      expect(gate.evaluate(frame: alice)).to eq(:retired)
    ensure
      proceed << true if proceed
      writer&.join
      retirement&.join
    end

    it 'never upgrades a quiet notification or delays an impossible priority indefinitely' do
      %w[Available Busy DoNotDisturb].each do |state|
        gate.update_presence(availability: state, identity: 'alice')
        %i[ambient low].each do |priority|
          expect(gate.evaluate(frame: alice.with(metadata: alice.metadata.merge(priority: priority)))).to eq(:withheld)
        end
        %i[urgent critical].each do |priority|
          expect(gate.evaluate(frame: alice.with(metadata: alice.metadata.merge(priority: priority)))).to eq(:deliver)
        end
        expect(gate.evaluate(frame: alice)).to eq(state == 'Available' ? :deliver : :delay)
        expect(gate.evaluate(frame: bob)).to eq(:deliver)
      end
    end

    it 'keeps behavioral evidence local to the original owner and channel' do
      gate.update_behavioral(identity: 'alice', channel_id: :cli, arousal: 1.0, idle_seconds: 0)
      expect(gate.evaluate(frame: alice)).to eq(:delay)
      expect(gate.evaluate(frame: alice.with(channel_id: :teams))).to eq(:deliver)
      expect(gate.evaluate(frame: bob)).to eq(:deliver)
      gate.erase_identity!(identity: 'alice')
      expect(gate.evaluate(frame: alice)).to eq(:deliver)
    end

    it 'derives reachability from the configured thresholds, including for previously normal work' do
      policy = { behavioral_thresholds: { low: 0.2, normal: 0.6, ambient: 0.0 } }
      local = described_class.new(settings: { notifications: policy })
      local.update_behavioral(identity: 'alice', arousal: 0.0)
      expect(local.evaluate(frame: alice)).to eq(:withheld)
      expect(local.evaluate(frame: alice.with(metadata: alice.metadata.merge(priority: :low)))).to eq(:deliver)
      expect(local.evaluate(frame: alice.with(metadata: alice.metadata.merge(priority: :ambient)))).to eq(:deliver)
      expect(gate.evaluate(frame: alice)).to eq(:deliver)
      expect(gate.evaluate(frame: frame_low)).to eq(:withheld)
    end

    it 'keeps quiet hours, presence and owner pause independent of behavioral value' do
      local = described_class.new(settings: { notifications: { priority_values: { low: 1.0 } } })
      low = alice.with(metadata: alice.metadata.merge(priority: 'low'))
      allow(local.schedule_evaluator).to receive(:quiet?).and_return(true)
      expect(local.evaluate(frame: low)).to eq(:delay)
      allow(local.schedule_evaluator).to receive(:quiet?).and_return(false)
      local.update_presence(identity: 'alice', availability: 'DoNotDisturb')
      expect(local.evaluate(frame: low)).to eq(:delay)
      local.update_presence(identity: 'alice', availability: 'Available')
      expect(local.evaluate(frame: low)).to eq(:deliver)
      Legion::Settings.with_overlay(gaia: { learning: { enabled: false } }) do
        expect(local.evaluate(frame: low)).to eq(:paused)
      end
    end

    it 'discards expired entries even if the schedule is still quiet' do
      start = Time.utc(2026, 1, 5, 12)
      allow(Time).to receive(:now).and_return(start)
      allow(gate.schedule_evaluator).to receive(:quiet?).and_return(true)
      gate.enqueue(frame: alice)
      allow(Time).to receive(:now).and_return(start + gate.delay_queue.max_delay)
      expect(gate.process_delayed).to be_empty
      expect(gate.pending_count).to eq(0)
      allow(gate.schedule_evaluator).to receive(:quiet?).and_return(false)
      expect(gate.process_delayed).to be_empty
    end

    it 'expires status per device without forgetting a second owner' do
      start = Time.utc(2026, 1, 5, 12)
      allow(Time).to receive(:now).and_return(start)
      gate.update_presence(availability: 'Busy', identity: 'alice', channel_id: :cli)
      expect(gate.evaluate(frame: alice)).to eq(:delay)
      allow(Time).to receive(:now).and_return(start + Legion::Settings[:gaia][:notifications][:presence_ttl])
      gate.update_presence(availability: 'Offline', identity: 'bob', channel_id: :cli)
      expect(gate.evaluate(frame: alice)).to eq(:deliver)
      expect(gate.evaluate(frame: bob)).to eq(:delay)
    end

    it 'never resumes a paused personal reply after priority changes or a restart' do
      gate.enqueue(frame: alice)
      Legion::Settings.with_overlay(gaia: { learning: { enabled: false } }) do
        expect(gate.process_delayed).to be_empty
        expect(gate.pending_count).to eq(0)
        urgent = alice.with(metadata: alice.metadata.merge(priority: :critical))
        expect(gate.evaluate(frame: urgent)).to eq(:paused)
      end
      gate.clear!
      expect(gate.enqueue(frame: alice)).to eq(:retired)
      expect(gate.evaluate(frame: alice)).to eq(:retired)
      expect(gate.pending_count).to eq(0)
    end
  end

  describe '#status' do
    subject(:gate) { described_class.new }

    it 'returns schedule, presence, and behavioral gate state for /api/gaia/status' do
      allow(gate.schedule_evaluator).to receive(:quiet?).and_return(false)
      gate.update_presence(availability: 'Away')
      gate.update_behavioral(arousal: 0.4)

      expect(gate.status).to eq({
                                  schedule: true,
                                  presence: 'Away',
                                  behavioral: 0.4
                                })
    end
  end

  describe 'when enabled: false' do
    subject(:gate) do
      Legion::Settings.with_overlay(gaia: { notifications: { enabled: false } }) { described_class.new }
    end

    before { allow(gate.schedule_evaluator).to receive(:quiet?).and_return(true) }

    it 'always returns :deliver regardless of schedule' do
      expect(gate.evaluate(frame: frame_normal)).to eq(:deliver)
    end

    it 'always returns :deliver for low priority' do
      expect(gate.evaluate(frame: frame_low)).to eq(:deliver)
    end
  end
end
