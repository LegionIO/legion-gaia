# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/agentic/executive/runners/goals'
require 'legion/extensions/agentic/language/narrator'
require 'legion/extensions/agentic/self/reflection'
require 'legion/extensions/tick/helpers/heartbeat'

RSpec.describe Legion::Gaia, 'dream and goal logging' do
  include_context 'a verified GAIA partnership'

  let(:events) { Hash.new { |rows, level| rows[level] = [] } }
  let(:project) { 'orchard' }

  before do
    logger = instance_double(Legion::Logging::TaggedLogger)
    %i[debug info warn error].each do |level|
      allow(logger).to receive(level) do |message = nil, **, &event|
        text = message || event.call
        if level == :info && text.match?(/action=(commit_review|release_check) /)
          expect(db.in_transaction?).to be(false)
        end
        events[level] << text
      end
    end
    allow(described_class).to receive(:log).and_return(logger)
    allow(described_class.mind).to receive(:log).and_return(logger)
  end

  def approval(name, purpose)
    path = File.realpath(File.expand_path("../../fixtures/#{name}", __dir__))
    described_class.source_approval(identity: person, project: project, path: path, purpose: purpose, approved: true)
  end

  it 'reports one real manual outcome without describing the unused fallback' do
    expect(described_class.request_dream_review(identity: person, project: project)).to include(reason: :no_signal)
    expect(events[:debug].grep(/action=request_dream_review /)).to contain_exactly(include('reason=no_signal'))
  end

  it 'attributes a rejected queue delivery to its exact operation once' do
    submit(text: 'For releases, always check rollback first.')
    job = nil
    release = nil
    Legion::Extensions::Tick::Helpers::Heartbeat.operation.call do |**args, &callback|
      job = args
      release = callback
      { success: true, status: :queued }
    end
    2.times { release.call }
    id = job.fetch(:operation_id)
    expect(events[:debug].grep(/action=reserve_goal /)).to contain_exactly(include("operation_id=#{id}"))
    warnings = events[:warn].grep(/action=goal status=rejected /)
    expect(warnings).to contain_exactly(include("operation_id=#{id}", 'queued=true'))
    expect(report.dig(:activity, :work)).to include(status: :waiting, last_outcome: :rejected)
  end

  it 'separates the committed proposal from the later measured outcome' do
    sources = [approval('release_review.md', :reference), approval('release_check.json', :release_check)]
    Legion::Settings.with_overlay(extensions: { knowledge: { approved_sources: sources } }) do
      submit(text: 'For releases, always check rollback first.', project: project)
      goal = report(project: project).fetch(:selected_goal)
      described_class.registry.tick_host_for(identity: person).set_mode(mode: :dormant_active)
      allow(Legion::LLM).to receive(:started?).and_return(true)
      allow(Legion::LLM).to receive(:chat).and_return(narration(text: 'A synthetic journal body.'))
      jobs = []
      described_class.heartbeat { |**job| jobs << job }
      reviews = events[:info].grep(/action=commit_review /)
      expect(reviews).to contain_exactly(include('disposition=proposed', "goal_id=#{goal[:id]}", 'elapsed_ms='))
      expect(events[:info].grep(/action=release_check /)).to be_empty

      job = jobs.fetch(0)
      result = Legion::Extensions::Agentic::Executive::Runners::Goals.advance(**job)
      expect(result).to include(success: true, status: :checked)
      checks = events[:info].grep(/action=release_check /)
      expect(checks).to contain_exactly(include('status=checked', "operation_id=#{job[:operation_id]}", 'samples=4'))
      expect((reviews + checks).join).not_to match(/synthetic journal|release_review\.md|release_check\.json/)
    end
  end
end
