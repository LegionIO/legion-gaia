# frozen_string_literal: true

require 'spec_helper'
require File.join(Gem.loaded_specs.fetch('legion-gaia').full_gem_path, 'examples/earned_individuality')

RSpec.describe IndividualityProof do
  def check_worker(**)
    Dir.mktmpdir('gaia-worker-') do |home|
      expect(Open3).to receive(:capture3) do |env, *command, **opts|
        expect(command).to include('-rbundler/setup', '--worker')
        expect(opts).to include(chdir: home, unsetenv_others: true)
        expect(env).to include('HOME' => home, 'TMPDIR' => home, 'BUNDLE_IGNORE_CONFIG' => 'true',
                               'BUNDLE_FROZEN' => 'true', 'LEGION_DNS_BOOTSTRAP' => 'false')
        allowed = %w[HOME TMPDIR PATH LANG LEGION_DNS_BOOTSTRAP LEGION_MODE BUNDLE_GEMFILE BUNDLE_LOCKFILE
                     BUNDLE_IGNORE_CONFIG BUNDLE_FROZEN BUNDLE_PATH]
        expect(env.keys - allowed).to be_empty
        yield env
        ['{}', '', instance_double(Process::Status, success?: true)]
      end
      described_class.child(dir: home, phase: 'cold', agent: 'fresh')
    end
  end

  it 'expands the unscoped install path against the parent Gemfile directory' do
    root = Bundler.root.join('example-project')
    allow(Bundler).to receive(:root).and_return(root)
    Bundler.settings.temporary(path: 'vendor/bundle') do
      check_worker { |env| expect(env.fetch('BUNDLE_PATH')).to eq(root.join('vendor/bundle').to_s) }
    end
  end

  it 'leaves system gem selection to the isolated worker' do
    Bundler.settings.temporary('path.system' => true) do
      check_worker { |env| expect(env).not_to have_key('BUNDLE_PATH') }
    end
  end
end
