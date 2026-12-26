# frozen_string_literal: true

RSpec.describe Legion::Gaia::OutputRouter do
  let(:channel_registry) { Legion::Gaia::ChannelRegistry.new }
  let(:cli_adapter) { Legion::Gaia::Channels::CliAdapter.new }

  subject(:router) { described_class.new(channel_registry: channel_registry) }

  before do
    cli_adapter.start
    channel_registry.register(adapter: cli_adapter)
  end

  it 'keeps legacy renderer, gate and registry dispatch contracts while enforcing the original route' do
    renderer = Object.new
    def renderer.render(output) = output.with(content: output.content.upcase)

    channels = Object.new
    def channels.deliver(output) = { delivered: true, received: output.content }

    gate = Class.new(Legion::Gaia::NotificationGate) do
      def evaluate(frame) = frame.metadata[:delay] ? :delay : :deliver
    end.new
    legacy = described_class.new(channel_registry: channels, renderer: renderer, notification_gate: gate)
    output = Legion::Gaia::OutputFrame.new(content: 'hello', channel_id: :cli)
    expect(legacy.route(output_frame: output)).to eq(delivered: true, received: 'HELLO')
    expect(legacy.route_to(output_frame: output.with(metadata: { delay: true }), channel_id: :cli))
      .to include(delivered: false, reason: :delayed, pending: 1)
    expect(gate.delay_queue.pending.first[:frame].content).to eq('hello')
  end

  describe '#route' do
    it 'delivers once to the correct channel with no notification gate' do
      frame = Legion::Gaia::OutputFrame.new(content: 'hello', channel_id: :cli)
      result = router.route(output_frame: frame)
      expect(result[:delivered]).to be true
      expect(cli_adapter.drain_output).to eq(['hello'])
    end

    it 'returns failure for unregistered channel' do
      frame = Legion::Gaia::OutputFrame.new(content: 'hello', channel_id: :teams)
      result = router.route(output_frame: frame)
      expect(result[:delivered]).to be false
    end
  end

  describe '#route with renderer' do
    let(:renderer) { Legion::Gaia::ChannelAwareRenderer.new }

    subject(:router) { described_class.new(channel_registry: channel_registry, renderer: renderer) }

    it 'renders before delivering' do
      frame = Legion::Gaia::OutputFrame.new(content: 'hello', channel_id: :cli)
      result = router.route(output_frame: frame)
      expect(result[:delivered]).to be true
    end
  end

  describe '#route_to' do
    it 'overrides channel_id on the frame' do
      frame = Legion::Gaia::OutputFrame.new(content: 'hello', channel_id: :teams)
      result = router.route_to(output_frame: frame, channel_id: :cli, future_option: true)
      expect(result[:delivered]).to be true
      expect(cli_adapter.last_output).to eq('hello')
    end
  end

  describe 'single-use delayed delivery' do
    let(:gate) { Legion::Gaia::NotificationGate.new }
    let(:frame) do
      Legion::Gaia::OutputFrame.new(
        content: +'reply', channel_id: :cli, in_reply_to: +'request',
        metadata: { identity: +'alice', conversation_id: +'room', route: { tenant: +'tenant' } }
      )
    end

    subject(:router) { described_class.new(channel_registry: channel_registry, notification_gate: gate) }

    before do
      Legion::Gaia::BondRegistry.reset!
      gate.update_presence(availability: 'Busy')
    end
    after { Legion::Gaia::BondRegistry.reset! }

    it 'keeps the original owner, thread, nested destination and content after caller mutation' do
      expect(router.route(output_frame: frame)).to include(reason: :delayed)
      queued = gate.delay_queue.pending.first
      frame.content.replace('different')
      frame.in_reply_to.replace('wrong')
      frame.metadata[:conversation_id].replace('changed')
      frame.metadata[:identity].replace('bob')
      frame.metadata[:route][:tenant].replace('another')
      expect(queued).to be_frozen
      expect(queued[:frame].metadata).to eq(identity: 'alice', conversation_id: 'room', route: { tenant: 'tenant' })
      expect(queued[:frame].in_reply_to).to eq('request')
      gate.update_presence(availability: 'Available')
      expect(router.process_delayed).to contain_exactly(a_hash_including(delivered: true, frame_id: frame.id))
      expect(cli_adapter.drain_output).to eq(['reply'])
    end

    it 'exposes a terminal expiry without sending or requeueing an expired frame' do
      start = Time.utc(2026, 1, 5, 12)
      allow(Time).to receive(:now).and_return(start)
      expect(router.route(output_frame: frame)).to include(reason: :delayed)
      allow(Time).to receive(:now).and_return(start + gate.delay_queue.max_delay)
      gate.update_presence(availability: 'Available')
      expect(router.process_delayed).to contain_exactly(
        a_hash_including(delivered: false, reason: :expired, frame_id: frame.id)
      )
      expect(router.route(output_frame: frame.with(id: 'new-output'))).to include(reason: :duplicate)
      expect(cli_adapter.drain_output).to be_empty
    end

    it 'rechecks the original route before render and before delivery' do
      active = true
      renderer = Legion::Gaia::ChannelAwareRenderer.new
      scoped = described_class.new(channel_registry: channel_registry, notification_gate: gate, renderer: renderer) do
        active
      end
      allow(renderer).to receive(:render).and_wrap_original do |operation, **args|
        active = false
        operation.call(**args)
      end
      expect(scoped.route(output_frame: frame)).to include(reason: :delayed)
      gate.update_presence(availability: 'Available')
      expect(scoped.process_delayed).to contain_exactly(a_hash_including(delivered: false, reason: :stale_reply))
      expect(cli_adapter.drain_output).to be_empty
      expect(scoped.process_delayed).to be_empty
    end

    it 'rejects a projected destination change and never routes a personal frame to another channel' do
      renderer = Legion::Gaia::ChannelAwareRenderer.new
      allow(renderer).to receive(:render) { |output_frame:| output_frame.with(metadata: { identity: 'bob' }) }
      scoped = described_class.new(channel_registry: channel_registry, notification_gate: gate, renderer: renderer)
      expect(scoped.route_to(output_frame: frame, channel_id: :teams)).to include(reason: :channel_mismatch)
      expect(scoped.route(output_frame: frame)).to include(reason: :delayed)
      gate.update_presence(availability: 'Available')
      expect(scoped.process_delayed).to contain_exactly(a_hash_including(reason: :route_changed))
      expect(cli_adapter.drain_output).to be_empty
    end

    it 'retains untouched replies when a mid-pass adapter fails unexpectedly' do
      three = %w[first second third].map { |id| frame.with(id: id, in_reply_to: id, content: id) }
      three.each { |item| router.route(output_frame: item) }
      gate.update_presence(availability: 'Available')
      allow(cli_adapter).to receive(:deliver).and_wrap_original do |deliver, **args|
        raise ArgumentError, 'bad adapter' if args[:rendered_content] == 'second'

        deliver.call(**args)
      end
      expect { router.process_delayed }.to raise_error(ArgumentError, 'bad adapter')
      expect(gate.pending_count).to eq(1)
      expect(router.process_delayed).to contain_exactly(a_hash_including(frame_id: 'third'))
      expect(cli_adapter.drain_output).to eq(%w[first third])
      expect(router.route(output_frame: three[1])).to include(delivered: false, reason: :duplicate)
    end

    it 'never transfers an unbound proactive destination to a delayed reply' do
      unbound = frame.with(in_reply_to: nil, metadata: { proactive: true, target_user: 'named' })
      expect(router.route(output_frame: unbound)).to include(delivered: false, reason: :no_outreach_grant)
      expect(gate.pending_count).to eq(0)
    end
  end

  describe 'delivery after relationship revocation' do
    let(:gate) { Legion::Gaia::NotificationGate.new }
    subject(:router) { described_class.new(channel_registry: channel_registry, notification_gate: gate) }

    before { Legion::Gaia::BondRegistry.reset! }
    after { Legion::Gaia::BondRegistry.reset! }

    it 'discards a terminated owner delayed frame without losing another owner response' do
      allow(gate.schedule_evaluator).to receive(:quiet?).and_return(true)
      alice = Legion::Gaia::OutputFrame.new(content: 'alice private', channel_id: :cli, metadata: { identity: 'alice' })
      bob = Legion::Gaia::OutputFrame.new(content: 'bob private', channel_id: :cli, metadata: { identity: 'bob' })
      expect(router.route(output_frame: alice)[:reason]).to eq(:delayed)
      expect(router.route(output_frame: bob)[:reason]).to eq(:delayed)
      Legion::Gaia::BondRegistry.record_bond_state!(identity: 'alice', state: :terminated)
      allow(gate.schedule_evaluator).to receive(:quiet?).and_return(false)
      router.process_delayed
      expect(cli_adapter.drain_output).to eq(['bob private'])
      expect(gate.pending_count).to eq(0)
      expect(router.route(output_frame: alice)).to eq({ delivered: false, reason: :bond_blocked })
    end

    it 'rechecks the owner after rendering before performing delivery' do
      renderer = double('renderer')
      router = described_class.new(channel_registry: channel_registry, renderer: renderer)
      frame = Legion::Gaia::OutputFrame.new(content: 'private', channel_id: :cli, metadata: { identity: 'alice' })
      allow(renderer).to receive(:render) do |output_frame:, **|
        Legion::Gaia::BondRegistry.record_bond_state!(identity: 'alice', state: :revoked)
        output_frame
      end
      expect(router.route(output_frame: frame)).to eq({ delivered: false, reason: :bond_blocked })
      expect(cli_adapter.drain_output).to be_empty
    end
  end
end
