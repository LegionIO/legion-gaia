# frozen_string_literal: true

require 'legion/gaia/cli/gaia_command'

module Legion
  module Gaia
    module CLI
      # Host03 selects these distinct roots after retiring its original owner.
      # Requiring this entry defines commands without registering either mount.
      GROUP_COMMANDS = [
        { path: %w[ai gaia].freeze, command_class: Legion::CLI::Gaia,
          description: 'GAIA cognitive coordination' }.freeze
      ].freeze
      INTERACTIVE_COMMANDS = [
        { path: ['gaia'].freeze, command_class: Legion::CLI::Gaia,
          description: 'Inspect your GAIA goals and give feedback' }.freeze
      ].freeze
    end
  end
end
