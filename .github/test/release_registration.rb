# frozen_string_literal: true

require 'yaml'
require 'open3'
require 'tmpdir'

def workflow(name)
  YAML.safe_load(File.read(".github/workflows/#{name}.yml"), aliases: true)
end

release = workflow('release')
job = release.fetch('jobs').fetch('build')
inputs = job.fetch('with')
abort 'Expected immediate registration for a real hybrid release' unless
  inputs['flow-type'] == 'hybrid' && inputs['register-release-immediately'] == true &&
  inputs.fetch('dry-run', false) == false && job['secrets'] == 'inherit'
smoke = workflow('release-smoke').fetch('jobs').fetch('smoke')
abort 'Smoke must use the same workflow without publishing' unless
  smoke['uses'] == job['uses'] && smoke.dig('with', 'dry-run') == true

# Both workflows must route the same publications to the shared registry.
expected = %w[:reporting-automation:maven].sort
[inputs, smoke.fetch('with')].each do |config|
  abort 'Unexpected publication routing' unless config.fetch('github-packages-publications').split(',').map(&:strip).sort == expected &&
    config['github-packages-repository'] == 'octopusden/octopus-maven-packages' && config.fetch('publish-to-nexus', true) == true
end

# Read the exact version selected by release.yml as data. Never run a release.
path = '.github/workflows/common-java-gradle-release.yml'
ref = job.fetch('uses').match(/\Aoctopusden\/octopus-base\/#{Regexp.escape(path)}@(v\d+\.\d+\.\d+)\z/)
abort 'Expected a versioned Gradle release' unless ref
source, status = Open3.capture2('gh', 'api', "repos/octopusden/octopus-base/contents/#{path}?ref=#{ref[1]}",
                               '-H', 'Accept: application/vnd.github.raw+json')
abort 'Cannot read the shared release workflow' unless status.success?
jobs = YAML.safe_load(source, aliases: true).fetch('jobs')
build = 'prepare-build-publish-release'
tag = jobs.fetch('tag-and-release')
registration_workflow = './.github/workflows/common-register-release.yml'
registration_jobs = jobs.select { |_, config| config['uses'] == registration_workflow }
abort "Expected only register-release-in-log to call #{registration_workflow}, got #{registration_jobs.keys.inspect}" unless
  registration_jobs.keys == ['register-release-in-log']
register = registration_jobs.fetch('register-release-in-log')
abort 'Tagging must follow successful publication' unless jobs.key?(build) &&
  Array(tag['needs']) == [build] && tag['if'] == '${{ !inputs.dry-run }}'
abort 'Registration must wait for successful publication and tagging and exclude dry runs' unless
  register.fetch('needs').sort == [build, 'tag-and-release'] &&
  register['if'] == 'inputs.register-release-immediately && !inputs.dry-run' &&
  register.dig('with', 'release-version') == '${{ needs.prepare-build-publish-release.outputs.build-version }}'

# A successful run started before the migration must still have a registration path.
legacy = workflow('check-and-register')
trigger = (legacy['on'] || legacy.fetch(true)).fetch('workflow_run')
abort 'Expected a completion handler for Gradle Release' unless
  trigger['workflows'] == [release.fetch('name')] && trigger['types'] == ['completed']
route = legacy.fetch('jobs').fetch('route')
fallback = legacy.fetch('jobs').fetch('build')
expected_filter = [
  "github.event.workflow_run.conclusion == 'success'",
  "github.event.workflow_run.event == 'repository_dispatch'",
  "github.event.workflow_run.path == '.github/workflows/release.yml'"
].join(' && ')
abort 'Expected only successful release dispatches' unless route.fetch('if').split.join(' ') == expected_filter
abort 'Only successful legacy releases may use the fallback' unless
  fallback['needs'] == 'route' && fallback['if'] == "needs.route.outputs.legacy == 'true'" &&
  fallback.fetch('uses').include?('/common-check-and-register-release.yml@')

# Exercise the real lookup and decision without contacting GitHub for a caller.
lookup, decision = route.fetch('steps')
abort 'Expected the original caller SHA' unless lookup.dig('env', 'CALLER_SHA') == '${{ github.event.workflow_run.head_sha }}'
abort 'Expected the registration decision after lookup' unless decision['id'] == 'registration' &&
  route.dig('outputs', 'legacy') == '${{ steps.registration.outputs.legacy }}'
stub = <<~'BASH'
  gh() {
    [[ "$1" == api && "$2" == "repos/test/repo/contents/.github/workflows/release.yml?ref=$CALLER_SHA" ]] || exit 1
    [[ "$3" == -H && "$4" == 'Accept: application/vnd.github.raw+json' ]] || exit 1
    cat "$RUNNER_TEMP/original.yml"
  }
BASH
Dir.mktmpdir do |dir|
  output = "#{dir}/output"
  env = { 'RUNNER_TEMP' => dir, 'GITHUB_OUTPUT' => output, 'GITHUB_REPOSITORY' => 'test/repo',
          'CALLER_SHA' => 'a' * 40, 'GITHUB_SHA' => 'b' * 40 }
  [true, false, nil].each do |flag|
    inputs['register-release-immediately'] = flag
    inputs.delete('register-release-immediately') if flag.nil?
    File.write("#{dir}/original.yml", YAML.dump(release))
    File.write(output, '')
    system(env, 'bash', '-ec', stub + lookup.fetch('run'), exception: true)
    system(env, 'ruby', '-e', decision.fetch('run'), exception: true)
    abort "Wrong registration route for #{flag.inspect}" unless File.read(output).strip == "legacy=#{!flag}"
  end
end
puts "Release registration checks passed for #{ref[1]}"
