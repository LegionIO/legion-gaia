# frozen_string_literal: true

require 'open3'
require 'rbconfig'
require 'tmpdir'
require 'legion/json'

# Compare actual native Thor owners in different processes. Neither process
# needs the host application gem or both command implementations.
module GaiaCliContract
  ROOT = File.expand_path('../..', __dir__)
  HOST = File.join(ROOT, '.ci-dependencies', 'legionio-cli')

  def self.projection(command_class:)
    options = lambda do |items|
      items.transform_values do |item|
        { type: item.type, default: item.default, aliases: item.aliases, description: item.description }
      end
    end
    { commands: command_class.all_commands.transform_values do |command|
      { name: command.name, usage: command.usage, description: command.description,
        options: options.call(command.options) }
    end,
      options: options.call(command_class.class_options), default: command_class.default_task,
      helpers: %i[formatter request_dream dream_receipt dream_progress].to_h do |name|
        [name, command_class.public_method_defined?(name)]
      end }
  end

  def self.capture(script:, arguments: [])
    raise 'Qualified immutable Host CLI test input is missing' unless File.file?(File.join(HOST, 'legionio.gemspec'))

    Dir.mktmpdir('gaia-cli-', File.join(ROOT, 'tmp')) do |directory|
      environment = { 'HOME' => directory, 'TMPDIR' => directory, 'LEGION_SETTINGS_DIRS' => directory,
                      'LEGION_DNS_BOOTSTRAP' => 'false' }
      setup = "require 'legion/logging'; " \
              "Legion::Logging.setup(log_file: File::NULL, level: 'fatal', async: false); "
      Open3.capture3(environment, RbConfig.ruby, '-I', File.join(HOST, 'lib'), '-I', File.join(ROOT, 'lib'),
                     '-rbundler/setup', '-e', setup + script, *arguments, chdir: ROOT)
    end
  end

  def self.render(entry:, arguments:, payload:)
    source = Legion::JSON.dump(payload)
    script = <<~RUBY
      require 'stringio'
      require 'rspec/mocks/standalone'
      require #{entry.inspect}
      payload = Legion::JSON.load(#{source.inspect})
      response = instance_double(Net::HTTPOK, code: '200', body: Legion::JSON.dump({ data: payload }))
      http = instance_double(Net::HTTP)
      allow(Net::HTTP).to receive(:new).and_return(http)
      allow(http).to receive(:open_timeout=)
      allow(http).to receive(:read_timeout=)
      allow(http).to receive(:use_ssl=)
      allow(http).to receive(:request).and_return(response)
      previous = $stdout
      $stdout = StringIO.new
      code = 0
      begin
        Legion::CLI::Gaia.start(ARGV)
      rescue SystemExit => error
        code = error.status
      end
      output = $stdout.string
      $stdout = previous
      puts Legion::JSON.dump({ output: output, status: code })
    RUBY
    capture(script:, arguments: [*arguments, '--no-color'])
  end
end
