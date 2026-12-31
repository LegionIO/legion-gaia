# frozen_string_literal: true

source 'https://rubygems.org'

gemspec

# CI checks out pinned companion revisions. A local bundle can use sibling repositories.
companions = File.expand_path('.ci-dependencies', __dir__)
{
  '..' => %w[legion-apollo legion-data legion-llm legion-mcp] +
    (File.directory?(companions) ? ['legion-cache'] : []),
  '../extensions-ai' => %w[lex-llm],
  '../extensions' => %w[lex-apollo lex-knowledge],
  '../extensions-framework' => %w[lex-detect],
  '../extensions-agentic' => %w[lex-agentic-affect lex-agentic-attention lex-agentic-defense lex-agentic-executive
                                lex-agentic-homeostasis lex-agentic-imagination lex-agentic-inference
                                lex-agentic-integration lex-agentic-language lex-agentic-learning lex-agentic-memory
                                lex-agentic-self lex-agentic-social lex-coldstart lex-extinction lex-mind-growth
                                lex-mesh lex-privatecore lex-synapse lex-tick]
}.each do |directory, names|
  root = File.directory?(companions) ? companions : File.expand_path(directory, __dir__)
  names.each do |name|
    path = File.join(root, name)
    gem name, path: path, require: false if File.directory?(path) && File.file?(File.join(path, "#{name}.gemspec"))
  end
end

gem 'rake'
gem 'rspec'
gem 'rubocop'
gem 'rubocop-legion'

group :test do
  gem 'legion-logging', '>= 1.5.19', require: false
  gem 'simplecov'
  # Preview Ruby needs a SQLite extension compiled against its own ABI.
  gem 'sqlite3', '>= 2.0', force_ruby_platform: RUBY_VERSION.start_with?('4.1.') && RUBY_PATCHLEVEL.negative?
end
