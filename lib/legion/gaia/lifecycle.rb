# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/extensions/agentic/memory/trace/helpers/snapshot'

module Legion
  module Gaia
    # The current host retains lifecycle ownership until its later handoff.
    module Lifecycle
      include Legion::Logging::Helper

      def after_extensions(**)
        return unless started? && !router_mode? && defined?(Legion::Mode)

        registry.rediscover
        refresh_bootstrap
        bind_owner_memory_snapshot
        if personal_gaia_listener?
          principal = Legion::Identity::Middleware.system_principal(bind: Legion::Settings[:api][:bind])
          identity = principal.to_caller_hash.dig(:requested_by, :principal_id)
          bootstrap_owner(identity: identity) if identity
        end
        nil
      end

      def prepare_shutdown?(**)
        return true if @owner_memory_checkpoint
        return true unless owner_memory_available?

        Legion::Extensions::Agentic::Memory::Trace.bind_maintenance!(boot: nil)
        boot = memory_snapshot_scope
        policy = Legion::Extensions::Agentic::Memory.settings[:snapshot]
        return true unless boot && policy[:enabled] && policy[:auto_save_on_shutdown]

        snapshot = Legion::Extensions::Agentic::Memory::Trace::Helpers::Snapshot
        return false unless snapshot.prepare_checkpoint(boot: boot) == true

        @owner_memory_checkpoint = snapshot
        true
      end
      alias prepare_shutdown prepare_shutdown?
      private :prepare_shutdown?

      def after_extensions_shutdown?(**)
        return true unless @owner_memory_checkpoint

        result = @owner_memory_checkpoint.checkpoint_after_drain
        return false unless result.is_a?(Hash) && result[:success] == true

        @owner_memory_checkpoint = nil
        true
      end
      alias after_extensions_shutdown after_extensions_shutdown?
      private :after_extensions_shutdown?

      def ready?(**)
        return false unless started?
        return true if router_mode? || Legion::Settings[:gaia][:learning][:enabled] != true

        status[:learning_ready] == true
      end

      private

      def owner_source_callback(current_source:, **)
        current_source.nil? ? method(:gaia_current_source) : current_source
      end

      def bind_owner_goal_operations(research:, **)
        research = method(:gaia_research) if research.nil? && personal_gaia_listener?
        bind_goal_operations(research: research)
      end

      def question_access?
        started? && !shutting_down? && @persistence_ready && learning_active? &&
          Legion::Settings[:gaia][:learning][:prepare_on_idle] == true &&
          private_capability?(capability: :learn) && Legion::Gaia::BondRegistry.lifecycle_ready?
      end

      def owner_memory_available?
        defined?(Legion::Mode) && Legion::Extensions.extension_handle('lex-agentic-memory')&.dispatchable?
      end

      def bind_owner_memory_snapshot
        return unless owner_memory_available?

        boot = memory_snapshot_scope
        Legion::Extensions::Agentic::Memory::Trace.bind_maintenance!(boot: boot)
        result = Legion::Extensions::Agentic::Memory::Trace::Helpers::Snapshot.bind_boot!(boot: boot)
        log.warn('Memory could not bind the current snapshot. Its checkpoint stays disabled.') unless result[:success]
        nil
      end

      def personal_gaia_listener?(**)
        return false unless defined?(Legion::Mode) && (Legion::Mode.agent? || Legion::Mode.lite?)
        return false unless Legion::Settings[:gaia][:learning][:enabled] == true

        api = Legion::Settings[:api]
        return false unless api.is_a?(Hash) && api[:enabled] == true

        require 'legion/identity/middleware'
        api[:auth].is_a?(Hash) && api[:auth][:enabled] == false &&
          Legion::Identity::Middleware::LOOPBACK_BINDS.include?(api[:bind])
      end

      def gaia_research(worker_id:, operation_id:, names:, authorized_owner:, **)
        return if names.empty?

        owner = gaia_research_owner
        return unless owner && authorized_owner.call(identity: owner[:user_id])

        require 'legion/mcp'
        identity = owner.slice(:user_id, :tenant_id).compact.merge(worker_id: worker_id)
        Legion::MCP::Server.for_tools(identity: identity, names: names, conversation_id: operation_id) do
          gaia_research_owner == owner && authorized_owner.call(identity: owner[:user_id])
        end
      end

      def gaia_current_source?(worker_id:, authorized_owner:, sources:, spans: nil, **)
        return false unless defined?(Legion::Extensions::Knowledge::Helpers::CorpusReceipts.current_sources?)
        return false unless worker_id && worker_id == Legion::Gaia.agent_id
        return false if spans && !block_given?

        current = gaia_research_owner do |owner, principal|
          next false unless authorized_owner.call(identity: owner[:user_id])

          query = { sources: sources, request_identity: principal }
          query[:spans] = spans if spans
          quotes = nil
          valid = Legion::Extensions::Knowledge::Helpers::CorpusReceipts.current_sources?(**query) { |evidence| quotes = evidence }
          next false unless valid == true && (!spans || quotes)
          unless worker_id == Legion::Gaia.agent_id && gaia_research_owner == owner &&
                 authorized_owner.call(identity: owner[:user_id])
            next false
          end

          yield quotes if spans
          true
        end
        current == true
      end
      alias gaia_current_source gaia_current_source?

      def gaia_research_owner(**)
        return unless personal_gaia_listener? && Legion::Gaia.started? && !Legion::Gaia.router_mode?
        return if Legion::Settings[:client][:shutting_down]

        principal = Legion::Identity::Middleware.system_principal(bind: Legion::Settings[:api][:bind])
        user_id = principal.to_caller_hash.dig(:requested_by, :principal_id)
        return unless user_id

        owner = { user_id: user_id, tenant_id: Legion::Settings[:data][:tenant_id], db_principal_id: Legion::Identity::Process.db_principal_id }
        block_given? ? yield(owner, principal) : owner
      end
    end
  end
end
