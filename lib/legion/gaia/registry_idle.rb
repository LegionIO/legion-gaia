# frozen_string_literal: true

require 'legion/gaia/runner_host'
require 'legion/gaia/settings'
require 'legion/logging/helper'

module Legion
  module Gaia
    # Keep Tick's clock and in-flight journal receipt on a project-specific
    # receiver. Only an accepted human tick or a validated restore retains it.
    module RegistryIdle
      include Legion::Logging::Helper

      def tick_host(**)
        @runner_instances[:Tick_Orchestrator]
      end

      def tick_host_for(identity:, context_key: :latest, **)
        return tick_host unless identity

        runner = runner_instances_for(identity: identity)[:Tick_Orchestrator]
        return runner unless runner && context_key

        host = @mutex.synchronize do
          group = @idle_contexts[identity]
          key = context_key == :latest ? group&.fetch(:latest) : context_key
          group&.dig(:projects, key)
        end
        return host if host && host.runner_module.equal?(runner.runner_module)
        return runner if context_key == :latest

        Legion::Gaia::RunnerHost.new(runner_module: runner.runner_module, identity: identity)
      end

      # Round-robin by owner first. Within that owner's bounded set, skip
      # clocks still backing off and rotate only the project that was due.
      def next_idle_context(**)
        @mutex.synchronize do
          return if @idle_contexts.empty?

          identity, group = @idle_contexts.shift
          @idle_contexts[identity] = group
          projects = group.fetch(:projects)
          projects.size.times do
            key, host = projects.shift
            projects[key] = host
            transition = host.idle_transition
            next unless transition[:due]

            return { identity: identity, context_key: key, mode: transition[:mode] }
          end
          nil
        end
      end

      def restore_idle_context!(identity:, context_key:, clock:, **)
        host = tick_host_for(identity: identity, context_key: context_key)
        return unless host && host.restore_idle_clock(clock: clock)[:success]

        @mutex.synchronize { remember_idle_context!(identity: identity, context_key: context_key, host: host) }
      end

      private

      def remember_idle_context!(identity:, context_key:, host:, **)
        return unless identity

        group = @idle_contexts.delete(identity)
        return unless context_key && host

        projects = group ? group.fetch(:projects) : {}
        projects[context_key] = host
        @idle_contexts[identity] = { latest: context_key, projects: projects }
        excess = @idle_contexts.size - Legion::Settings[:gaia][:tick][:signal_capacity]
        excess.times { @idle_contexts.shift }
      end
    end
  end
end
