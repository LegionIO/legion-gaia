# frozen_string_literal: true

RSpec.describe Legion::Gaia::ChannelAwareRenderer do
  subject(:renderer) { described_class.new }

  describe '#render' do
    it 'follows live channel limits, including partial overrides on an existing renderer' do
      local = described_class.new(settings: { output: { suggest_channel_switch: false } })
      frame = Legion::Gaia::OutputFrame.new(content: 'x' * 5000, channel_id: :teams,
                                            metadata: { device_context: :desktop })
      slack = frame.with(channel_id: :slack)
      voice = frame.with(channel_id: :voice)
      expect(local.render(output_frame: frame).content.length).to eq(4000)
      expect(local.render(output_frame: slack).content.length).to eq(3000)
      expect(local.render(output_frame: voice).content.length).to eq(200)

      limits = { teams_desktop_max_length: 45, slack_max_length: 600, voice_max_length: 40 }
      Legion::Settings.with_overlay(gaia: { output: limits }) do
        expect(local.render(output_frame: frame).content.length).to eq(45)
        expect(local.render(output_frame: slack).content).to eq('x' * 600)
        expect(local.render(output_frame: voice).content.length).to eq(40)
        expect(local.render(output_frame: frame.with(channel_id: :cli)).content.length).to eq(5000)
        expect(renderer.render(output_frame: slack).suggest_richer_channel?).to be(true)
      end
      expect(local.render(output_frame: frame).content.length).to eq(4000)
    end

    it 'passes through CLI output unchanged (no max_length)' do
      frame = Legion::Gaia::OutputFrame.new(content: 'x' * 10_000, channel_id: :cli)
      result = renderer.render(output_frame: frame)
      expect(result.content.length).to eq(10_000)
      expect(result.truncated?).to be false
    end

    it 'truncates Teams mobile output exceeding max_length' do
      long_content = 'x' * 1000
      frame = Legion::Gaia::OutputFrame.new(
        content: long_content,
        channel_id: :teams,
        metadata: { device_context: :mobile }
      )
      result = renderer.render(output_frame: frame)
      expect(result.content.length).to eq(500)
      expect(result.truncated?).to be true
      expect(result.channel_hints[:original_length]).to eq(1000)
    end

    it 'uses the registered mobile length and honors an explicit false suggestion setting' do
      frame = Legion::Gaia::OutputFrame.new(content: 'x' * 100, channel_id: :teams,
                                            metadata: { device_context: :mobile })
      Legion::Settings.with_overlay(gaia: { output: { mobile_max_length: 12, suggest_channel_switch: false } }) do
        result = described_class.new.render(output_frame: frame)
        expect(result.content).to eq('x' * 12)
        expect(result.suggest_richer_channel?).to be(false)
      end
    end

    it 'applies partial constructor overrides without losing other registered options' do
      frame = Legion::Gaia::OutputFrame.new(content: 'x' * 800, channel_id: :teams,
                                            metadata: { device_context: :mobile })
      local = described_class.new(settings: { output: { suggest_channel_switch: false } })
      result = local.render(output_frame: frame)
      expect(result.content.length).to eq(Legion::Settings[:gaia][:output][:mobile_max_length])
      expect(result.suggest_richer_channel?).to be(false)
      expect(renderer.render(output_frame: frame).suggest_richer_channel?).to be(true)
    end

    it 'does not truncate short Teams mobile output' do
      frame = Legion::Gaia::OutputFrame.new(
        content: 'short',
        channel_id: :teams,
        metadata: { device_context: :mobile }
      )
      result = renderer.render(output_frame: frame)
      expect(result.content).to eq('short')
      expect(result.truncated?).to be false
    end

    it 'suggests channel switch for long mobile content' do
      long_content = 'x' * 1000
      frame = Legion::Gaia::OutputFrame.new(
        content: long_content,
        channel_id: :teams,
        metadata: { device_context: :mobile }
      )
      result = renderer.render(output_frame: frame)
      expect(result.suggest_richer_channel?).to be true
    end

    it 'does not suggest channel switch for CLI' do
      long_content = 'x' * 10_000
      frame = Legion::Gaia::OutputFrame.new(content: long_content, channel_id: :cli)
      result = renderer.render(output_frame: frame)
      expect(result.suggest_richer_channel?).to be false
    end

    it 'preserves all non-content fields' do
      frame = Legion::Gaia::OutputFrame.new(
        content: 'x' * 1000,
        channel_id: :teams,
        in_reply_to: 'abc',
        session_continuity_id: 'sess-1',
        metadata: { device_context: :mobile, custom: true }
      )
      result = renderer.render(output_frame: frame)
      expect(result.id).to eq(frame.id)
      expect(result.in_reply_to).to eq('abc')
      expect(result.session_continuity_id).to eq('sess-1')
      expect(result.metadata[:custom]).to be true
    end
  end
end
