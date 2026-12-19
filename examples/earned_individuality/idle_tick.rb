# frozen_string_literal: true

require 'legion/events'
require 'legion/runner'
require 'legion/extensions/core'
require 'legion/extensions/agentic/executive/runners/goals'

module IndividualityDemo
  # Drive one step through Runner without starting a service or publishing
  # relationships from the disposable example.
  def self.idle_tick(**)
    result = {}
    Legion::Gaia.heartbeat do |**job|
      execution = Legion::Runner.run(
        runner_class: Legion::Extensions::Agentic::Executive::Runners::Goals,
        function: 'advance', args: job, check_subtask: false
      )
      result = execution.fetch(:result)
    end
    result
  end
end
