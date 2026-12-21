# frozen_string_literal: true

require 'legion/extensions/agentic/executive/runners/goals'
require 'legion/gaia/runner_host'
require 'legion/logging/helper'

module IndividualityDemo
  extend Legion::Logging::Helper

  # Only this offline demonstration drives the local runner synchronously.
  # A running service hands the job to Tick and the LegionIO dispatcher.
  def self.idle_tick(**)
    result = {}
    Legion::Gaia.heartbeat do |**job|
      runner = Legion::Gaia::RunnerHost.new(runner_module: Legion::Extensions::Agentic::Executive::Runners::Goals)
      result = runner.advance(**job)
    end
    result
  end
end
