#!/bin/bash
# The weekly sync runs upstream code in rebase and test jobs and holds a secret
# only in fix and publish jobs; no job does both.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
ruby -ryaml -e '
  wf = YAML.load_file(ARGV[0])
  jobs = wf.fetch("jobs")
  on = wf[true] || wf["on"]
  fails = []
  fails << "the workflow grants more than contents: read by default" unless wf["permissions"] == { "contents" => "read" }
  fails << "a token is in the workflow-wide env" if wf["env"].to_s =~ /token|secrets\./
  fails << "the cron is not Monday 09:00 UTC" unless Array(on["schedule"]).map { |s| s["cron"] } == ["0 9 * * 1"]
  inputs = (on["workflow_dispatch"] || {})["inputs"] || {}
  %w[dry_run retest_sha source].each { |i| fails << "no #{i} dispatch input" unless inputs.key?(i) }
  expected_env = { "publish" => "ms-land" }
  (1..3).each { |n| expected_env["fix-#{n}"] = "ms-agent" }
  (0..3).each { |n| fails << "no test-#{n} job" unless jobs.key?("test-#{n}") }
  expected_env.each_key { |n| fails << "no #{n} job" unless jobs.key?(n) }
  jobs.each do |name, job|
    text = job.to_yaml
    env = job["environment"].is_a?(Hash) ? job["environment"]["name"] : job["environment"]
    if text.include?("secrets.")
      fails << "#{name} reads a secret outside its environment (#{env.inspect})" unless env && env == expected_env[name]
    end
    fails << "#{name} names environment #{env} but should not" if env && env != expected_env[name]
    fails << "#{name} has no environment" if expected_env[name] && env != expected_env[name]
    fails << "#{name} has a job-wide token" if job["env"].to_s =~ /github\.token|secrets\./
    fails << "#{name} uses actions/checkout, whose post step gets the job token" if (job["steps"] || []).any? { |s| s["uses"].to_s.start_with?("actions/checkout") }
    next unless name.start_with?("test-") || name == "rebase"
    fails << "#{name} runs upstream code with an environment" if env
    fails << "#{name} runs upstream code next to a secret or the job token" if text =~ /secrets\.|github\.token|GH_TOKEN/
    fails << "#{name} is granted a token scope" unless job["permissions"] == {}
  end
  (0..3).each do |n|
    test_run = (jobs.dig("test-#{n}", "steps") || []).map { |s| s["run"].to_s }.join
    fails << "test-#{n} runs the live handoff tests upstream skips on macOS" unless test_run.include?("not binary(live_handoff)")
    fails << "test-#{n} checks the format after the tests ran" unless test_run.index("ms/sync-check.sh fmt").to_i.between?(1, test_run.index("cargo nextest").to_i)
    fails << "test-#{n} passes a tree the tests changed" unless test_run.include?("git status --porcelain --untracked-files=no")
    zig = (jobs.dig("test-#{n}", "steps") || []).find { |s| s["uses"].to_s.start_with?("mlugg/setup-zig") }
    fails << "test-#{n} setup-zig saves a cache after upstream code ran" unless zig && zig.dig("with", "use-cache") == false
  end
  (1..3).each do |n|
    steps = jobs.dig("fix-#{n}", "steps") || []
    fails << "fix-#{n} uses an agent action instead of ms/sync-agent.sh" if steps.any? { |s| s["uses"].to_s.include?("claude") }
    agent = steps.find { |s| s["run"].to_s.include?("ms/sync-agent.sh") } || {}
    fails << "fix-#{n} does not run ms/sync-agent.sh from the fork tooling" unless agent["run"].to_s.include?(%q("$RUNNER_TEMP/trusted/ms/sync-agent.sh"))
    fails << "fix-#{n} does not pass the token from ms-agent to the agent step" unless agent.dig("env", "MS_CLAUDE_TOKEN") == "${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}"
    others = steps.reject { |s| s.equal?(agent) }
    fails << "fix-#{n} hands the Claude token to another step" if others.any? { |s| s.to_yaml.include?("secrets.") }
    install = steps.find { |s| s["run"].to_s.include?("@anthropic-ai/claude-code") }
    fails << "fix-#{n} does not pin the Claude CLI" unless install && install["run"] =~ /@anthropic-ai\/claude-code@\d+\.\d+\.\d+(\s|$)/
    fails << "fix-#{n} does not turn git hooks off" unless jobs.dig("fix-#{n}", "env").to_s.include?("core.hooksPath")
    fails << "fix-#{n} reads the GitHub token" if jobs["fix-#{n}"].to_yaml =~ /github\.token|GH_TOKEN/
  end
  # The outputs of a skipped job are null, and GitHub compares null with a quoted
  # number as 0 == 0, so a code test alone is true for a skipped rebase.
  jobs.each do |name, job|
    cond = job["if"].to_s
    cond.scan(/needs\.([\w-]+)\.outputs\.\w+ == \x27\d+\x27/).flatten.uniq.each do |dep|
      fails << "#{name} tests a number from #{dep} without #{dep} succeeding" unless cond.include?("needs.#{dep}.result == \x27success\x27")
    end
    (job["steps"] || []).each do |st|
      st["if"].to_s.scan(/needs\.([\w-]+)\.outputs\.\w+ == \x27\d+\x27/).flatten.uniq.each do |dep|
        fails << "a #{name} step tests a number from #{dep} without #{dep} succeeding" unless st["if"].to_s.include?("needs.#{dep}.result == \x27success\x27")
      end
    end
  end
  publish = jobs["publish"] || {}
  fails << "publish runs on a dry run" unless publish["if"].to_s.include?("dry_run")
  (0..3).each { |n| fails << "publish can use test-#{n} without it succeeding" unless publish["if"].to_s.include?("needs.test-#{n}.result == \x27success\x27") }
  fails << "the retest skip trusts any tested artifact" unless jobs.dig("find", "steps").map { |s| s["run"].to_s }.join.include?("head_branch")
  steps = publish["steps"] || []
  guard = steps.index { |s| s["run"].to_s.include?("ms/sync-check.sh\" guard") }
  push = steps.index { |s| s["run"].to_s.include?("git push") }
  fails << "publish does not run the guard before it pushes" unless guard && push && guard < push
  fails << "publish runs upstream code" if steps.any? { |s| s.to_yaml =~ /cargo |ms\/tests|setup-zig|install-action/ }
  fails << "publish pushes without a lease" unless steps[push.to_i].to_s.include?("--force-with-lease=")
  fails << "publish does not keep ms/sync-base at upstream master" unless steps[push.to_i].to_s.include?("refs/heads/ms/sync-base")
  fails << "a step still runs ms/upstream-issue.sh" if jobs.to_yaml.include?("upstream-issue")
  if fails.empty?
    puts "PASS: the weekly sync keeps secrets away from upstream code and publishes only a guarded, tested tree"
  else
    fails.each { |f| warn "FAIL #{f}" }
    exit 1
  end
' "$ROOT/.github/workflows/ms-upstream.yml" || exit 1

# The signal runs from the PR's branch or ms/sync, whose files upstream and the
# agent can change: it holds no secret and only asks the default branch's
# workflows to look. Land runs only from a dispatch, and checks before it pushes.
ruby -ryaml -e '
  signal = YAML.load_file(ARGV[0])
  land = YAML.load_file(ARGV[1])
  fails = []
  son = signal[true] || signal["on"]
  fails << "the signal does not run on approvals and ms/sync pushes" unless son.keys.sort == %w[pull_request_review push] &&
    Array(son.dig("pull_request_review", "types")) == ["submitted"] && Array(son.dig("push", "branches")) == ["ms/sync"]
  fails << "the signal grants more than contents: read by default" unless signal["permissions"] == { "contents" => "read" }
  signal.fetch("jobs").each do |name, job|
    text = job.to_yaml
    fails << "signal job #{name} has an environment" if job["environment"]
    fails << "signal job #{name} reads a secret" if text.include?("secrets.")
    fails << "signal job #{name} may do more than dispatch workflows" unless job["permissions"] == { "actions" => "write" }
    fails << "signal job #{name} checks out code" if text =~ /actions\/checkout|git clone|git fetch/
    (job["steps"] || []).each do |s|
      s["run"].to_s.scan(/\bgh\s+(.*)$/).flatten.each do |cmd|
        fails << "signal job #{name} runs gh #{cmd}" unless cmd =~ /\Aworkflow run (ms-sync-land\.yml|ms-upstream\.yml) /
      end
    end
  end
  lon = land[true] || land["on"]
  fails << "land runs on something other than workflow_dispatch" unless lon.keys == ["workflow_dispatch"]
  fails << "land grants more than contents: read by default" unless land["permissions"] == { "contents" => "read" }
  ljobs = land.fetch("jobs")
  fails << "land has more than one job" unless ljobs.size == 1
  job = ljobs.values.first
  env = job["environment"].is_a?(Hash) ? job["environment"]["name"] : job["environment"]
  fails << "land is not in environment ms-land" unless env == "ms-land"
  fails << "land is not tied to the default branch" unless job["if"].to_s.include?("github.event.repository.default_branch")
  fails << "land uses actions/checkout" if job["steps"].any? { |s| s["uses"].to_s.start_with?("actions/checkout") }
  runs = job["steps"].map { |s| s["run"].to_s }
  check = runs.index { |r| r.include?("ms/land-check.sh") }
  push = runs.index { |r| r.include?("git push") }
  fails << "land does not run ms/land-check.sh before it pushes" unless check && push && check < push
  if push
    fails << "land pushes without a lease" unless runs[push].include?("--force-with-lease=")
    fails << "land force-pushes without a lease" if runs[push] =~ /\s(--force|-f)(\s|$)/
  end
  release = runs.index { |r| r =~ /gh workflow run ms-release\.yml .*--ref / }
  fails << "land does not dispatch ms-release.yml with --ref" unless release && push && release > push
  fails << "land does not bind the release to the head it landed" unless release && runs[release].include?(%q(-f expect_sha="$HEAD"))
  fails << "land claims the release is building" if runs.any? { |r| r.include?("ms-release is building") }
  comment = runs.index { |r| r.include?("gh pr comment") }
  fails << "land comments before it releases, so a failed comment blocks the release" unless release && comment && release < comment
  fails << "land runs upstream code" if job.to_yaml =~ /cargo |ms\/tests|setup-zig|install-action/
  if fails.empty?
    puts "PASS: the signal holds nothing and decides nothing; land checks, pushes with a lease, then releases"
  else
    fails.each { |f| warn "FAIL #{f}" }
    exit 1
  end
' "$ROOT/.github/workflows/ms-sync-signal.yml" "$ROOT/.github/workflows/ms-sync-land.yml" || exit 1

# A release dispatched by land must build the commit land pushed, not
# whatever the branch points at by the time the version job checks it out.
ruby -ryaml -e '
  wf = YAML.load_file(ARGV[0])
  inputs = ((wf[true] || wf["on"])["workflow_dispatch"] || {})["inputs"] || {}
  pick = (wf.dig("jobs", "version", "steps") || []).find { |s| s["id"] == "version" } || {}
  fails = []
  fails << "ms-release has no optional expect_sha input" unless inputs.dig("expect_sha", "required") == false
  fails << "ms-release does not refuse a branch tip other than expect_sha" unless pick.dig("env", "EXPECT_SHA") == "${{ inputs.expect_sha }}" &&
    pick["run"].to_s =~ /\[ -n "\$EXPECT_SHA" \] && \[ "\$\(git rev-parse HEAD\)" != "\$EXPECT_SHA" \]; then\n.*exit 1\n\s*fi/
  %w[build publish].each do |job|
    refs = (wf.dig("jobs", job, "steps") || []).select { |s| s["uses"].to_s.start_with?("actions/checkout") }.map { |s| s.dig("with", "ref") }
    fails << "ms-release #{job} does not build the commit the version job picked" unless refs.any? && refs.all? { |r| r == "${{ needs.version.outputs.sha }}" }
  end
  if fails.empty?
    puts "PASS: ms-release builds the commit it was asked for"
  else
    fails.each { |f| warn "FAIL #{f}" }
    exit 1
  end
' "$ROOT/.github/workflows/ms-release.yml" || exit 1

# The runner registers with --no-default-labels, so the release job may ask
# only for labels install.sh gives it, or it queues forever.
ruby -ryaml -e '
  jobs = YAML.load_file(ARGV[0]).fetch("jobs")
  wanted = Array(jobs.dig("build", "runs-on"))
  hosted = jobs.reject { |name, _| name == "build" }.map { |name, job| [name, job["runs-on"]] }
  unless wanted == ["herdr-signer"] && hosted.all? { |_, on| on == "ubuntu-latest" }
    warn "FAIL only the build job may run on herdr-signer (build: #{wanted}, others: #{hosted})"
    exit 1
  end
  given = File.read(ARGV[1])[/--labels (\S+)/, 1].to_s.split(",")
  missing = wanted - given
  if missing.empty?
    puts "PASS: only the build job runs on the signing Mac, and it asks only for labels the runner has"
  else
    warn "FAIL the release job asks for #{missing.join(", ")}, which install.sh never registers"
    exit 1
  end
' "$ROOT/.github/workflows/ms-release.yml" "$ROOT/ms/runner/install.sh" || exit 1

# Build code in a release job runs as herdr-signer, so the signing key is
# root-only: the job signs through the root-owned helper and no step reads the key.
ruby -ryaml -e '
  steps = YAML.load_file(ARGV[0]).dig("jobs", "build", "steps")
  sign = (steps.find { |s| s["name"] == "Sign and notarize" } || {})["run"].to_s
  plist = File.read(ARGV[1])[/<plist.*<\/plist>/m].to_s
  fails = []
  fails << "no Sign and notarize step calls sudo -n /usr/local/herdr-signer/sign.sh" unless sign =~ %r{sudo -n /usr/local/herdr-signer/sign\.sh}
  %w[herdr-macos-aarch64 herdr-macos-x86_64].each do |asset|
    fails << "the Sign and notarize step does not hand the helper #{asset}" unless sign =~ %r{"\$PWD/dist/#{asset}"}
  end
  key = /developer-id\.p12|p12-password|\.herdr-signing|HERDR_SIGNING|herdr-signer\/keys|notary-api-key|rcodesign/
  steps.each do |s|
    fails << "#{s["name"] || s["uses"]} references the signing key or rcodesign" if s.to_yaml =~ key
  end
  fails << "the runner launchd job hands jobs a signing key path" if plist =~ key
  fails << "a release step still uses the keychain" if steps.any? { |s| s["run"].to_s =~ /security |codesign --force|KEYCHAIN/ }
  if fails.empty?
    puts "PASS: release jobs sign through the root-owned helper and never read the key"
  else
    fails.each { |f| warn "FAIL #{f}" }
    exit 1
  end
' "$ROOT/.github/workflows/ms-release.yml" "$ROOT/ms/runner/install.sh" || exit 1

# codesign --verify --strict alone passes ad-hoc and non-runtime signatures, so
# Verify runs ms/verify-release.sh on each asset.
ruby -ryaml -e '
  steps = YAML.load_file(ARGV[0]).dig("jobs", "build", "steps")
  verify = (steps.find { |s| s["name"].to_s.start_with?("Verify") } || {})["run"].to_s
  missing = %w[herdr-macos-aarch64:arm64 herdr-macos-x86_64:x86_64].reject do |pair|
    asset, arch = pair.split(":")
    verify.include?("ms/verify-release.sh \"dist/$asset\" \"$arch\"") && verify.include?(pair)
  end
  if verify =~ /verify-release\.sh.*(\|\||;)/ || verify !~ /^set -euo pipefail/
    warn "FAIL a refused binary does not fail the Verify step"
    exit 1
  end
  if missing.empty?
    puts "PASS: Verify checks each asset for a notarized Developer ID signature"
  else
    warn "FAIL Verify does not run ms/verify-release.sh on #{missing.join(", ")}"
    exit 1
  end
' "$ROOT/.github/workflows/ms-release.yml" || exit 1

# Build code must not get a token that can push to the branch (the installer it
# holds runs with sudo) or publish: only the publish job, on a fresh machine that
# runs no build, can write, and it publishes only the binaries the build hashed.
ruby -ryaml -e '
  wf = YAML.load_file(ARGV[0])
  jobs = wf.fetch("jobs")
  fails = []
  fails << "the release workflow grants more than contents: read by default" unless wf["permissions"] == { "contents" => "read" }
  jobs.each do |name, job|
    fails << "#{name} has a job-wide token" if job["env"].to_s =~ /github\.token|secrets\./
    job["steps"].each do |s|
      next unless s["uses"].to_s.start_with?("actions/checkout")
      fails << "#{name} keeps credentials in .git/config" unless s.dig("with", "persist-credentials") == false
    end
  end
  build, publish = jobs["build"], jobs["publish"]
  fails << "the build job can write to the repo" unless build["permissions"] == { "contents" => "read" }
  fails << "a build step gets a token" if build["steps"].any? { |s| s.to_yaml =~ /github\.token|secrets\.|GH_TOKEN/ }
  writers = jobs.select { |_, job| (job["permissions"] || {}).values.include?("write") }.keys
  fails << "jobs that can write: #{writers}, expected only publish" unless writers == ["publish"]
  if publish
    fails << "the publish job does not wait for the build" unless (Array(publish["needs"]) & %w[version build]).size == 2
    fails << "the publish job builds" if publish["steps"].any? { |s| s["run"].to_s =~ /cargo|ms\/build|sign\.sh|rustup/ }
    names = publish["steps"].map { |s| s["name"].to_s }
    check = publish["steps"].find { |s| s["run"].to_s.include?("shasum -a 256 -c") } || {}
    fails << "the publish job does not check the binaries against the hashes the build reported" unless
      check["env"].to_s.include?("needs.build.outputs.arm64_sha256") && check["env"].to_s.include?("needs.build.outputs.x86_64_sha256")
    fails << "the hash check lets an empty or malformed hash through" unless check["run"].to_s.include?("^[0-9a-f]{64}$")
    fails << "the hash check comes after the manifests" unless names.index(check["name"].to_s).to_i.between?(1, names.index("Write manifests").to_i - 1)
    order = build["steps"].map { |s| s["name"].to_s }
    fails << "the build hashes before it verifies" unless order.index("Report the hashes").to_i > order.index { |n| n.start_with?("Verify") }.to_i
  else
    fails << "no publish job"
  end
  if fails.empty?
    puts "PASS: build code gets no write token, and publish takes only the binaries the build hashed"
  else
    fails.each { |f| warn "FAIL #{f}" }
    exit 1
  end
' "$ROOT/.github/workflows/ms-release.yml" || exit 1

# A fixed heredoc delimiter in GITHUB_OUTPUT lets output that contains it end
# the value early and inject outputs of its own.
ruby -ryaml -e '
  fails = []
  ARGV.each do |path|
    YAML.load_file(path).fetch("jobs").each_value do |job|
      (job["steps"] || []).each do |s|
        s["run"].to_s.scan(/<<([^\s"$]+)/).flatten.each do |delim|
          next if delim.start_with?("\x27", "-")
          fails << "#{File.basename(path)}: #{s["name"] || s["id"]} ends a multi-line output with the fixed delimiter #{delim}" if s["run"].include?("GITHUB_OUTPUT")
        end
      end
    end
  end
  if fails.empty?
    puts "PASS: multi-line step outputs use a random delimiter"
  else
    fails.each { |f| warn "FAIL #{f}" }
    exit 1
  end
' "$ROOT/.github/workflows/ms-upstream.yml" "$ROOT/.github/workflows/ms-release.yml" "$ROOT/.github/workflows/ms-sync-signal.yml" "$ROOT/.github/workflows/ms-sync-land.yml" || exit 1

# A tag can be moved to other code; the fork's workflows pin third-party actions
# by full commit SHA, with the version in a comment.
ruby -e '
  fails = []
  ARGV.each do |path|
    File.readlines(path).each_with_index do |line, i|
      next unless line =~ /^\s*(-\s+)?uses:\s*(\S+)(.*)$/
      ref, rest = $2, $3
      next if ref.start_with?("./")
      fails << "#{File.basename(path)}:#{i + 1} #{ref} is not pinned by a full commit SHA" unless ref =~ /@[0-9a-f]{40}$/
      fails << "#{File.basename(path)}:#{i + 1} #{ref} has no # vX.Y.Z comment" unless rest =~ /#\s*v\d+\.\d+\.\d+/
    end
  end
  if fails.empty?
    puts "PASS: third-party actions are pinned by commit SHA"
  else
    fails.each { |f| warn "FAIL #{f}" }
    exit 1
  end
' "$ROOT/.github/workflows/ms-upstream.yml" "$ROOT/.github/workflows/ms-release.yml" "$ROOT/.github/workflows/ms-sync-signal.yml" "$ROOT/.github/workflows/ms-sync-land.yml" || exit 1
