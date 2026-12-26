# frozen_string_literal: true

RSpec.describe Legion::Gaia::ChannelRegistry do
  subject(:registry) { described_class.new }

  let(:cli_adapter) { Legion::Gaia::Channels::CliAdapter.new }

  describe '#register / #adapter_for' do
    it 'registers and retrieves an adapter' do
      registry.register(adapter: cli_adapter)
      expect(registry.adapter_for(:cli)).to eq(cli_adapter)
    end
  end

  describe '#unregister' do
    it 'removes an adapter and stops it' do
      cli_adapter.start
      registry.register(adapter: cli_adapter)
      removed = registry.unregister(:cli)
      expect(removed).to eq(cli_adapter)
      expect(cli_adapter.started?).to be false
      expect(registry.adapter_for(:cli)).to be_nil
    end

    it 'lets a stopped adapter register its successor without recursively entering a mutex' do
      original = double('old adapter', channel_id: :cli)
      allow(original).to receive(:stop) do
        expect(registry.adapter_for(:cli)).to be_nil
        registry.register(adapter: cli_adapter)
      end
      registry.register(adapter: original)
      expect(registry.unregister(:cli)).to equal(original)
      expect(registry.adapter_for(:cli)).to equal(cli_adapter)
    end

    it 'returns nil for unknown channel' do
      expect(registry.unregister(:unknown)).to be_nil
    end
  end

  describe '#active_channels' do
    it 'returns registered channel ids' do
      registry.register(adapter: cli_adapter)
      expect(registry.active_channels).to eq([:cli])
    end
  end

  describe '#active_adapters' do
    it 'returns only started adapters' do
      registry.register(adapter: cli_adapter)
      expect(registry.active_adapters).to eq([])
      cli_adapter.start
      expect(registry.active_adapters).to eq([cli_adapter])
    end
  end

  describe '#size' do
    it 'returns adapter count' do
      expect(registry.size).to eq(0)
      registry.register(adapter: cli_adapter)
      expect(registry.size).to eq(1)
    end
  end

  describe '#deliver' do
    let(:frame) { Legion::Gaia::OutputFrame.new(content: 'hello', channel_id: :cli) }

    it 'sends a positional adapter the actual frame and a separate rendered value with no extra options' do
      adapter = Object.new
      def adapter.channel_id = :cli
      def adapter.started? = true
      def adapter.translate_outbound(frame) = frame.content.upcase
      def adapter.deliver(value) = { delivered: true, received: value }

      registry.register(adapter: adapter)
      scoped = frame.with(metadata: { conversation_id: 'thread' })
      expect(registry.deliver(output_frame: scoped)).to include(delivered: true, received: 'HELLO')
    end

    it 'honors a required positional frame with optional metadata and preserves an explicit conversation keyword' do
      adapter = Object.new
      def adapter.channel_id = :cli
      def adapter.started? = true
      def adapter.translate_outbound(frame, **) = frame
      def adapter.deliver(rendered, conversation_id: nil) = { delivered: true, seen: [rendered, conversation_id] }

      registry.register(adapter: adapter)
      scoped = frame.with(metadata: { conversation_id: 'topic' })
      result = registry.deliver(output_frame: scoped)
      expect(result[:seen]).to eq([scoped, 'topic'])
      expect(result[:seen].first).to equal(scoped)
    end

    it 'never retries when a keyword-only adapter raises an argument error during delivery' do
      adapter = Object.new
      def adapter.channel_id = :cli
      def adapter.started? = true
      def adapter.translate_outbound(output_frame:) = output_frame.content
      def adapter.calls = @calls || 0

      def adapter.deliver(rendered_content:)
        @calls = calls + 1
        raise ArgumentError, "send failed for #{rendered_content}"
      end

      registry.register(adapter: adapter)
      scoped = frame.with(metadata: { conversation_id: 'not-supported' })
      expect { registry.deliver(output_frame: scoped) }.to raise_error(ArgumentError, 'send failed for hello')
      expect(adapter.calls).to eq(1)
    end

    it 'preserves legacy direct delivery both through the registry and through the proactive entry points' do
      adapter = Object.new
      def adapter.channel_id = :cli
      def adapter.started? = true
      def adapter.frames = @frames ||= []

      def adapter.deliver_proactive(frame)
        frames << frame
        { delivered: true }
      end

      registry.register(adapter: adapter)
      targeted = frame.with(metadata: { proactive: true, target_user: 'person' })
      expect(registry.deliver(output_frame: targeted)).to include(delivered: true)
      allow(Legion::Gaia).to receive(:channel_registry).and_return(registry)
      args = { channel_id: :cli, user_id: 'person', content: 'message' }
      expect(Legion::Gaia::Proactive.send_to_user(**args)).to include(sent: true)
      expect(Legion::Gaia::Proactive.start_conversation(**args)).to include(started: true)
      expect(adapter.frames.size).to eq(3)
      expect(adapter.frames.first).to equal(targeted)
      expect(adapter.frames.map { |entry| entry.metadata[:target_user] }).to eq(%w[person person person])
      expect(adapter.frames.last.metadata).to include(start_conversation: true)
    end

    it 'delivers through the correct adapter' do
      cli_adapter.start
      registry.register(adapter: cli_adapter)
      result = registry.deliver(output_frame: frame)
      expect(result[:delivered]).to be true
      expect(cli_adapter.last_output).to eq('hello')
    end

    it 'returns failure for unknown channel' do
      result = registry.deliver(output_frame: frame)
      expect(result[:delivered]).to be false
      expect(result[:reason]).to eq(:no_adapter)
    end

    it 'returns failure for stopped adapter' do
      registry.register(adapter: cli_adapter)
      result = registry.deliver(output_frame: frame)
      expect(result[:delivered]).to be false
      expect(result[:reason]).to eq(:adapter_stopped)
    end

    %i[stop replace].each do |change|
      it "refuses to deliver after a translation callback changes the binding (#{change})" do
        cli_adapter.start
        registry.register(adapter: cli_adapter)
        allow(cli_adapter).to receive(:translate_outbound) do
          if change == :stop
            cli_adapter.stop
          else
            registry.register(adapter: Legion::Gaia::Channels::CliAdapter.new)
          end
          'private'
        end
        expect(cli_adapter).not_to receive(:deliver)
        reason = change == :stop ? :adapter_stopped : :binding_changed
        expect(registry.deliver(output_frame: frame, expected_adapter: cli_adapter))
          .to include(delivered: false, reason: reason)
      end
    end

    it 'propagates adapter delivery failures' do
      failing_adapter = instance_double(Legion::Gaia::ChannelAdapter,
                                        channel_id: :cli,
                                        started?: true)
      allow(failing_adapter).to receive(:translate_outbound).with(output_frame: frame).and_return('hello')
      allow(failing_adapter).to receive(:deliver).with(rendered_content: 'hello').and_return({ error: :network_error })
      registry.register(adapter: failing_adapter)

      result = registry.deliver(output_frame: frame)
      expect(result[:delivered]).to be false
      expect(result[:error]).to eq(:network_error)
      expect(result[:channel_id]).to eq(:cli)
    end

    it 'requires a positive adapter receipt and respects explicit failures' do
      cli_adapter.start
      registry.register(adapter: cli_adapter)
      [true, { delivered: true }, { success: true }, { ok: true }, { sent: true }].each do |result|
        allow(cli_adapter).to receive(:deliver).and_return(result)
        expect(registry.deliver(output_frame: frame)).to include(delivered: true)
      end

      failures = [false, nil, {}, { status: :queued }, { ok: false }, { success: false }, { delivered: 'yes' },
                  { delivered: true, error: :failed }, { delivered: true, success: false }, { sent: false, ok: true }]
      failures.each do |result|
        allow(cli_adapter).to receive(:deliver).and_return(result)
        expect(registry.deliver(output_frame: frame)).to include(delivered: false)
      end
    end

    it 'honors the Teams client HTTP status without exposing its private response body' do
      teams = Legion::Gaia::Channels::TeamsAdapter.new
      teams.start
      teams.conversation_store.store(conversation_id: 'conversation', tenant_id: 'tenant',
                                     service_url: 'https://tenant.example')
      registry.register(adapter: teams)
      client = double('TeamsClient')
      stub_const('Legion::Extensions::MicrosoftTeams::Client', double('TeamsClientClass', new: client))
      reply = Legion::Gaia::OutputFrame.new(content: 'reply', channel_id: :teams,
                                            metadata: { tenant_id: 'tenant', conversation_id: 'conversation' })
      [401, 500, '302', '200invalid', nil, 200, '201', 204].each do |status|
        allow(client).to receive(:send_text).and_return(status: status, result: { id: 'activity', text: 'private' })
        result = registry.deliver(output_frame: reply)
        expect(result[:delivered]).to eq([200, '201'].include?(status))
        expect(result[:response_id]).to eq('activity') if result[:delivered]
        expect(result).not_to have_key(:result)
      end
      allow(client).to receive(:send_text).and_return(status: 500, delivered: true, success: true)
      expect(registry.deliver(output_frame: reply)).to include(delivered: false, success: false)
    end

    it 'delivers a Teams response only to its explicit tenant and conversation' do
      teams = Legion::Gaia::Channels::TeamsAdapter.new(default_conversation_id: 'wrong-destination')
      teams.start
      %w[tenant-a tenant-b].each do |tenant|
        teams.conversation_store.store(conversation_id: 'conv-a', tenant_id: tenant,
                                       service_url: "https://#{tenant}.example")
      end
      registry.register(adapter: teams)
      client = double('TeamsClient')
      stub_const('Legion::Extensions::MicrosoftTeams::Client', double('TeamsClientClass', new: client))
      expect(client).to receive(:send_text).with(service_url: 'https://tenant-b.example',
                                                 conversation_id: 'conv-a', text: 'private')
                                           .and_return({ delivered: true })
      frame = Legion::Gaia::OutputFrame.new(content: 'private', channel_id: :teams,
                                            metadata: { conversation_id: 'conv-a', tenant_id: 'tenant-b' })
      expect(registry.deliver(output_frame: frame)[:delivered]).to be true
      missing = Legion::Gaia::OutputFrame.new(content: 'private', channel_id: :teams)
      expect(registry.deliver(output_frame: missing)).to include(delivered: false, error: :no_target_conversation)
      unscoped = missing.with(metadata: { conversation_id: 'conv-a' })
      expect(registry.deliver(output_frame: unscoped)).to include(delivered: false, error: :no_target_tenant)
    end

    it 'routes an actual proactive frame to its user rather than the channel default' do
      teams = Legion::Gaia::Channels::TeamsAdapter.new(default_conversation_id: 'wrong-destination')
      teams.start
      %w[alice bob].each do |user|
        teams.conversation_store.store(conversation_id: "#{user}-dm", tenant_id: 'tenant', user_id: user,
                                       service_url: 'https://tenant.example', conversation_type: 'personal')
      end
      registry.register(adapter: teams)
      client = double('TeamsClient')
      stub_const('Legion::Extensions::MicrosoftTeams::Client', double('TeamsClientClass', new: client))
      expect(client).to receive(:send_text).with(service_url: 'https://tenant.example',
                                                 conversation_id: 'bob-dm', text: 'private')
                                           .and_return({ delivered: true })
      frame = Legion::Gaia::OutputFrame.new(content: 'private', channel_id: :teams,
                                            metadata: { proactive: true, target_user: 'bob', tenant_id: 'tenant' })
      expect(registry.deliver(output_frame: frame)[:delivered]).to be true
    end
  end

  describe '#start_all / #stop_all' do
    it 'starts and stops all adapters' do
      registry.register(adapter: cli_adapter)
      registry.start_all
      expect(cli_adapter.started?).to be true
      registry.stop_all
      expect(cli_adapter.started?).to be false
    end
  end
end
