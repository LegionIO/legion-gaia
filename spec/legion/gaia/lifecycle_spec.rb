# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::Lifecycle do
  it 'preserves an explicitly disabled research callback' do
    owner = Object.new.extend(described_class)
    allow(owner).to receive(:personal_gaia_listener?).and_return(true)
    expect(owner).to receive(:bind_goal_operations).with(research: false)
    owner.send(:bind_owner_goal_operations, research: false)
  end

  it 'reads readiness without booting or repairing an owner' do
    expect(Legion::Gaia).not_to receive(:boot)
    allow(Legion::Gaia).to receive(:started?).and_return(false)
    expect(Legion::Gaia.ready?).to be(false)
    allow(Legion::Gaia).to receive_messages(started?: true, router_mode?: false)
    allow(Legion::Gaia).to receive(:status).and_return(learning_ready: false)
    expect(Legion::Gaia.ready?).to be(false)
    allow(Legion::Gaia).to receive(:status).and_return(learning_ready: true)
    expect(Legion::Gaia.ready?).to be(true)
    allow(Legion::Gaia).to receive(:router_mode?).and_return(true)
    expect(Legion::Gaia.ready?).to be(true)
  end

  it 'retains the original prepared checkpoint across failed finalization and retries' do
    owner = Object.new.extend(described_class)
    scope = { agent_id: 'agent-a', generation: Object.new }
    snapshot = Legion::Extensions::Agentic::Memory::Trace::Helpers::Snapshot
    allow(owner).to receive_messages(owner_memory_available?: true, memory_snapshot_scope: scope)
    allow(Legion::Extensions::Agentic::Memory).to receive(:settings).and_return(
      snapshot: { enabled: true, auto_save_on_shutdown: true }
    )
    allow(Legion::Extensions::Agentic::Memory::Trace).to receive(:bind_maintenance!).with(boot: nil)
    allow(snapshot).to receive(:prepare_checkpoint).with(boot: scope).and_return(false, true)
    allow(snapshot).to receive(:checkpoint_after_drain).and_return({ success: false }, { success: true })
    expect(owner.prepare_shutdown).to be(false)
    expect(owner.prepare_shutdown).to be(true)
    expect(owner.prepare_shutdown).to be(true)
    expect(snapshot).to have_received(:prepare_checkpoint).twice
    expect(owner.after_extensions_shutdown).to be(false)
    expect(owner.after_extensions_shutdown).to be(true)
    expect(owner.after_extensions_shutdown).to be(true)
    expect(snapshot).to have_received(:checkpoint_after_drain).twice
  end

  it 'does not prepare or register anything when there is no cooperating host installation' do
    owner = Object.new.extend(described_class)
    allow(owner).to receive(:owner_memory_available?).and_return(false)
    expect(Legion::Extensions::Agentic::Memory::Trace).not_to receive(:bind_maintenance!)
    expect(owner.prepare_shutdown).to be(true)
    expect(owner.after_extensions_shutdown).to be(true)
    expect($LOADED_FEATURES.grep(%r{/legion/gaia/provider\.rb\z})).to be_empty
  end
end
