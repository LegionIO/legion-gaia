# frozen_string_literal: true

RSpec.describe Legion::Gaia::RunnerHost do
  it 'calls singleton methods defined on the runner module' do
    singleton_module = Module.new do
      def self.retrieve(text:, **)
        { text: text, source: :singleton_module }
      end
    end

    singleton_host = described_class.new(runner_module: singleton_module)
    expect(singleton_host.retrieve(text: 'ping')).to eq({ text: 'ping', source: :singleton_module })
  end

  it 'calls instance methods on class-based runners' do
    runner_class = Class.new do
      def reflect(topic:, **)
        { topic: topic, source: :class_instance }
      end
    end

    class_host = described_class.new(runner_module: runner_class)
    expect(class_host.reflect(topic: 'memory')).to eq({ topic: 'memory', source: :class_instance })
  end

  it 'isolates instance state between hosts' do
    stateful_module = Module.new do
      def increment(**)
        @counter ||= 0
        @counter += 1
      end
    end

    host_a = described_class.new(runner_module: stateful_module)
    host_b = described_class.new(runner_module: stateful_module)

    3.times { host_a.increment }
    host_b.increment

    expect(host_a.increment).to eq(4)
    expect(host_b.increment).to eq(2)
  end

  it 'does not mistake catch-all kwargs for explicit provider capability support' do
    old_runner = Module.new do
      def execute_tick(**)
        { completed: true }
      end
    end
    new_runner = Class.new do
      def execute_tick(enabled_optional_phases: [], **)
        { enabled: enabled_optional_phases }
      end
    end
    singleton_runner = Module.new do
      def self.retrieve(identity:, **)
        { owner: identity }
      end
    end

    old_host = described_class.new(runner_module: old_runner)
    new_host = described_class.new(runner_module: new_runner)
    singleton_host = described_class.new(runner_module: singleton_runner)
    expect(old_host.supports_keyword?(method_name: :execute_tick, keyword: :enabled_optional_phases)).to be(false)
    expect(new_host.supports_keyword?(method_name: :execute_tick, keyword: :enabled_optional_phases)).to be(true)
    expect(singleton_host.supports_keyword?(method_name: :retrieve, keyword: :identity)).to be(true)
  end

  it 'checks the operation actually selected when a provider offers two different signatures' do
    provider = Class.new do
      def self.lookup(**)
        :unscoped
      end

      def lookup(identity:, **)
        { owner: identity }
      end
    end

    host = described_class.new(runner_module: provider)
    expect(host.lookup).to eq(:unscoped)
    expect(host.supports_keyword?(method_name: :lookup, keyword: :identity)).to be(false)
  end

  it 'uses the extended module method before its singleton method' do
    provider = Module.new do
      def self.lookup(**)
        :unscoped
      end

      def lookup(identity:, **)
        { owner: identity }
      end
    end

    host = described_class.new(runner_module: provider)
    expect(host.supports_keyword?(method_name: :lookup, keyword: :identity)).to be(true)
    expect(host.lookup(identity: 'owner')).to eq(owner: 'owner')
  end
end
