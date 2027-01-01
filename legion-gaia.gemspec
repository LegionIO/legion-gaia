# frozen_string_literal: true

require_relative 'lib/legion/gaia/version'

Gem::Specification.new do |spec|
  spec.name = 'legion-gaia'
  spec.version       = Legion::Gaia::VERSION
  spec.authors       = ['Esity']
  spec.email         = ['matthewdiverson@gmail.com']
  spec.summary       = 'Cognitive coordination layer for the LegionIO framework'
  spec.description   = 'GAIA is the mind that inhabits the Legion body. Coordinates agentic subordinate functions, ' \
                       'drives the tick cycle, and provides channel abstraction for multi-interface communication.'
  spec.homepage      = 'https://github.com/LegionIO/legion-gaia'
  spec.license       = 'Apache-2.0'
  spec.require_paths = ['lib']
  spec.required_ruby_version = '>= 3.4'
  spec.files = `git ls-files -z`.split("\x0").reject { |f| f.match(%r{^(test|spec|features)/}) }
  spec.files |= Dir['lib/**/*.rb', 'examples/earned_individuality/README.md',
                    'examples/earned_individuality{.rb,/*.rb}', 'examples/conversations/rehearsal.json']
  spec.extra_rdoc_files = %w[README.md LICENSE CHANGELOG.md]
  spec.metadata = {
    'bug_tracker_uri' => 'https://github.com/LegionIO/legion-gaia/issues',
    'changelog_uri' => 'https://github.com/LegionIO/legion-gaia/blob/main/CHANGELOG.md',
    'documentation_uri' => 'https://github.com/LegionIO/legion-gaia',
    'homepage_uri' => 'https://github.com/LegionIO/LegionIO',
    'source_code_uri' => 'https://github.com/LegionIO/legion-gaia',
    'wiki_uri' => 'https://github.com/LegionIO/legion-gaia/wiki',
    'rubygems_mfa_required' => 'true'
  }

  spec.add_dependency 'base64'
  spec.add_dependency 'concurrent-ruby', '>= 1.2'
  spec.add_dependency 'legion-json', '>= 1.3.4'
  spec.add_dependency 'legion-llm', '>= 0.16.109'
  spec.add_dependency 'legion-logging', '>= 1.5.6'
  spec.add_dependency 'legion-settings', '>= 1.4.5'
  spec.add_dependency 'openssl'

  # Tick orchestrator — GAIA is inoperable without this
  spec.add_dependency 'lex-tick', '>= 0.1.23'

  # Privacy enforcement — safety layer for the cognitive stack
  spec.add_dependency 'lex-privatecore', '>= 0.2.2'

  # PHASE_MAP operational extensions (required for full tick cycle)
  spec.add_dependency 'legion-apollo', '>= 0.5.21'
  spec.add_dependency 'legion-data', '>= 1.11.12'
  spec.add_dependency 'lex-apollo', '>= 0.4.63'
  spec.add_dependency 'lex-coldstart', '>= 0.1.8'
  spec.add_dependency 'lex-detect'
  spec.add_dependency 'lex-extinction', '>= 0.2.15'
  spec.add_dependency 'lex-knowledge', '>= 0.6.24'
  spec.add_dependency 'lex-llm', '>= 0.8.14'
  spec.add_dependency 'lex-mesh', '>= 0.4.13'
  spec.add_dependency 'lex-mind-growth', '>= 0.3.7'
  spec.add_dependency 'lex-synapse', '>= 0.4.41'
  spec.add_dependency 'sequel', '>= 5.0'

  # Consolidated cognitive domain gems (13 pillars of the mind)
  spec.add_dependency 'lex-agentic-affect', '>= 0.1.16'
  spec.add_dependency 'lex-agentic-attention', '>= 0.1.12'
  spec.add_dependency 'lex-agentic-defense', '>= 0.1.14'
  spec.add_dependency 'lex-agentic-executive', '>= 0.2.33'
  spec.add_dependency 'lex-agentic-homeostasis', '>= 0.1.12'
  spec.add_dependency 'lex-agentic-imagination', '>= 0.1.18'
  spec.add_dependency 'lex-agentic-inference', '>= 0.2.1'
  spec.add_dependency 'lex-agentic-integration', '>= 0.1.8'
  spec.add_dependency 'lex-agentic-language', '>= 0.1.50'
  spec.add_dependency 'lex-agentic-learning', '>= 0.1.27'
  spec.add_dependency 'lex-agentic-memory', '>= 0.2.27'
  spec.add_dependency 'lex-agentic-self', '>= 0.1.21'
  spec.add_dependency 'lex-agentic-social', '>= 0.2.10'
end
