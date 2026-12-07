# frozen_string_literal: true

# ─── Coverage (must start before loading main.rb) ─────────────────────────────
unless defined?(Coverage) && Coverage.running?
  require 'coverage'
  Coverage.start
end

# ─── Dependencies ─────────────────────────────────────────────────────────────
require 'rspec'
require 'rspec/core/formatters/base_formatter'
require 'open3'
require 'fileutils'
require 'tmpdir'
require 'stringio'

MAIN_RB      = File.expand_path('../main.rb', __dir__)
PROJECT_ROOT = File.dirname(MAIN_RB)

require MAIN_RB

# ─── Custom Formatter ─────────────────────────────────────────────────────────
class ReadableFormatter < RSpec::Core::Formatters::BaseFormatter
  RSpec::Core::Formatters.register(
    self,
    :example_group_started,
    :example_group_finished,
    :example_passed,
    :example_failed,
    :example_pending,
    :dump_summary
  )

  PASS  = "\e[32;1m[ PASS ]\e[0m"
  FAIL  = "\e[31;1m[ FAIL ]\e[0m"
  ERROR = "\e[31;1m[ERROR ]\e[0m"
  SKIP  = "\e[33;1m[ SKIP ]\e[0m"

  DIVIDER     = "\e[90m#{'─' * 72}\e[0m"
  DIVIDER_FAT = "\e[90m#{'═' * 72}\e[0m"

  def initialize(output)
    super
    @depth    = 0
    @failures = []
    @counts   = { passed: 0, failed: 0, pending: 0 }
  end

  # Top-level describe groups cycle through distinct colors
  GROUP_COLORS = [
    "\e[34;1m",  # bold blue
    "\e[35;1m",  # bold magenta
    "\e[36;1m",  # bold cyan
    "\e[33;1m",  # bold yellow
  ].freeze

  def example_group_started(notification)
    group = notification.group
    if group.parent_groups.size <= 1
      output.puts if @depth.zero?
      color = GROUP_COLORS[@depth % GROUP_COLORS.size]
      output.puts "  #{color}#{group.description}\e[0m"
    else
      output.puts "    #{'  ' * (@depth - 1)}\e[90m▸ \e[0m\e[37m#{group.description}\e[0m"
    end
    @depth += 1
  end

  def example_group_finished(_notification)
    @depth -= 1 if @depth > 0
  end

  def example_passed(notification)
    @counts[:passed] += 1
    print_example(PASS, notification.example)
  end

  def example_failed(notification)
    @counts[:failed] += 1
    ex    = notification.example
    exc   = ex.execution_result.exception
    badge = exc.is_a?(RSpec::Expectations::ExpectationNotMetError) ? FAIL : ERROR
    print_example(badge, ex)
    @failures << notification
  end

  def example_pending(notification)
    @counts[:pending] += 1
    ex = notification.example
    output.puts "    #{'  ' * [0, @depth - 1].max}#{SKIP}  #{ex.description}"
  end

  def dump_summary(notification)
    output.puts
    output.puts DIVIDER_FAT

    unless @failures.empty?
      output.puts "\n  \e[1;31mFailures:\e[0m\n"
      @failures.each_with_index do |n, i|
        ex  = n.example
        exc = ex.execution_result.exception
        output.puts "  \e[1m#{i + 1}) #{ex.full_description}\e[0m"
        exc.message.lines.first(6).each do |line|
          output.puts "     \e[31m#{line.rstrip}\e[0m"
        end
        output.puts "     \e[90m# #{ex.location}\e[0m"
        output.puts
      end
      output.puts DIVIDER
    end

    t   = notification.examples.size
    p   = @counts[:passed]
    f   = @counts[:failed]
    s   = @counts[:pending]
    sec = format('%.3fs', notification.duration)

    parts = ["\e[32m#{p} passed\e[0m"]
    parts << "\e[31m#{f} failed\e[0m"  if f > 0
    parts << "\e[33m#{s} pending\e[0m" if s > 0

    overall = f.zero? ? "\e[32;1m✔  All #{t} tests passed\e[0m" : "\e[31;1m✖  #{f} of #{t} tests failed\e[0m"
    output.puts "\n  #{overall}"
    output.puts "  #{parts.join('  |  ')}  \e[90m(#{sec})\e[0m"
    output.puts DIVIDER_FAT
  end

  private

  def print_example(badge, example)
    indent = '  ' * [0, @depth - 1].max
    time   = format('%.3fs', example.execution_result.run_time)
    output.puts "    #{indent}#{badge}  #{example.description}  \e[90m(#{time})\e[0m"
  end
end

# ─── Helpers ──────────────────────────────────────────────────────────────────

REQUIRED_VARS = {
  'AC_FIREBASE_PROJECT_ID' => 'Missing project id property.',
  'AC_FIREBASE_KEY_FILE'   => 'Missing firebase key file.',
  'AC_OUTPUT_DIR'          => 'Missing AC_OUTPUT_DIR variable.'
}.freeze

# Every variable main.rb reads; nil unsets it in the child process so the
# ambient environment never leaks into a test.
CLEAN_ENV = {
  'AC_FIREBASE_PROJECT_ID'  => nil,
  'AC_FIREBASE_KEY_FILE'    => nil,
  'AC_OUTPUT_DIR'           => nil,
  'AC_FIREBASE_BUCKET_NAME' => nil,
  'AC_APK_PATH'             => nil,
  'AC_TEST_APK_PATH'        => nil,
  'AC_FIREBASE_TEST_TYPE'   => nil
}.freeze

# Write fake `gcloud` and `gsutil` executables into bin_dir. Each one appends
# "<tool> <args>" to log_file instead of touching the real toolchain. A tool
# listed in fail_tools prints to stderr and exits 1.
def install_fake_toolchain(bin_dir, log_file, fail_tools: [])
  FileUtils.mkdir_p(bin_dir)
  %w[gcloud gsutil].each do |tool|
    path = File.join(bin_dir, tool)
    body = +"#!/bin/sh\necho \"#{tool} $*\" >> \"#{log_file}\"\n"
    body << "echo \"#{tool} boom\" >&2\nexit 1\n" if fail_tools.include?(tool)
    File.write(path, body)
    File.chmod(0o755, path)
  end
end

# Run main.rb in a subprocess with the fake toolchain first on PATH.
def run_main(env, bin_dir)
  full_env = CLEAN_ENV.merge('PATH' => "#{bin_dir}#{File::PATH_SEPARATOR}#{ENV.fetch('PATH', '')}").merge(env)
  Open3.capture3(full_env, "ruby #{MAIN_RB}")
end

def read_log(log_file)
  File.exist?(log_file) ? File.readlines(log_file, chomp: true) : []
end

# ─── Tests ────────────────────────────────────────────────────────────────────

RSpec.describe '#get_env_variable' do
  around do |example|
    old = ENV['_TEST_VAR']
    example.run
    old.nil? ? ENV.delete('_TEST_VAR') : ENV['_TEST_VAR'] = old
  end

  it 'returns the value when the key is set' do
    ENV['_TEST_VAR'] = 'hello'
    expect(get_env_variable('_TEST_VAR')).to eq('hello')
  end

  it 'returns a whitespace-only value as-is (only "" counts as empty)' do
    ENV['_TEST_VAR'] = '   '
    expect(get_env_variable('_TEST_VAR')).to eq('   ')
  end

  it 'returns nil when the key is missing' do
    ENV.delete('_TEST_VAR')
    expect(get_env_variable('_TEST_VAR')).to be_nil
  end

  it 'returns nil when the value is an empty string' do
    ENV['_TEST_VAR'] = ''
    expect(get_env_variable('_TEST_VAR')).to be_nil
  end

  it 'lets a caller abort on a missing value (error branch)' do
    ENV.delete('_TEST_VAR')
    allow($stderr).to receive(:write)
    expect { get_env_variable('_TEST_VAR') || abort('Missing _TEST_VAR') }
      .to raise_error(SystemExit) { |e| expect(e.message).to eq('Missing _TEST_VAR') }
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#run_command' do
  def capture_stdout
    original = $stdout
    $stdout  = StringIO.new
    yield
    $stdout.string
  ensure
    $stdout = original
  end

  it 'echoes the composed command with the @@[command] prefix' do
    out = capture_stdout { run_command('echo hi') }
    expect(out).to include('@@[command] echo hi')
  end

  it 'streams the command stdout line by line' do
    out = capture_stdout { run_command('printf "one\ntwo\n"') }
    expect(out).to include("one\n").and include("two\n")
  end

  it 'passes the command string to Open3.popen3 unchanged' do
    cmd = 'gcloud firebase test android run --type=robo --app="/tmp/a b.apk"'
    status = instance_double(Process::Status, success?: true)
    expect(Open3).to receive(:popen3).with(cmd)
      .and_yield(StringIO.new, StringIO.new(''), StringIO.new(''), double(value: status))
    capture_stdout { run_command(cmd) }
  end

  it 'handles an empty command string' do
    status = instance_double(Process::Status, success?: true)
    expect(Open3).to receive(:popen3).with('')
      .and_yield(StringIO.new, StringIO.new(''), StringIO.new(''), double(value: status))
    expect(capture_stdout { run_command('') }).to include('@@[command] ')
  end

  it 'raises with the stderr output when the command exits non-zero' do
    expect {
      capture_stdout { run_command('sh -c "echo failure details >&2; exit 1"') }
    }.to raise_error(RuntimeError, /failure details/)
  end

  it 'exits the step non-zero when a command fails (error branch)' do
    allow($stderr).to receive(:write)
    expect {
      capture_stdout do
        run_command('sh -c "exit 3"')
      rescue RuntimeError => e
        abort(e.message)
      end
    }.to raise_error(SystemExit)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe 'main.rb as a script' do
  let(:tmpdir)   { Dir.mktmpdir('firebase_test_lab') }
  let(:bin_dir)  { File.join(tmpdir, 'bin') }
  let(:log_file) { File.join(tmpdir, 'calls.log') }
  let(:base_env) do
    {
      'AC_FIREBASE_PROJECT_ID' => 'my-project',
      'AC_FIREBASE_KEY_FILE'   => File.join(tmpdir, 'key.json'),
      'AC_OUTPUT_DIR'          => File.join(tmpdir, 'out')
    }
  end

  before { install_fake_toolchain(bin_dir, log_file) }
  after  { FileUtils.rm_rf(tmpdir) }

  describe 'environment validation' do
    REQUIRED_VARS.each do |key, message|
      it "exits non-zero when #{key} is missing" do
        _out, err, status = run_main(base_env.merge(key => nil), bin_dir)
        expect(status.success?).to be(false)
        expect(err).to include(message)
        expect(read_log(log_file)).to be_empty
      end

      it "exits non-zero when #{key} is empty" do
        _out, err, status = run_main(base_env.merge(key => ''), bin_dir)
        expect(status.success?).to be(false)
        expect(err).to include(message)
        expect(read_log(log_file)).to be_empty
      end
    end
  end

  describe 'composed commands' do
    it 'authenticates with the project id and key file' do
      _out, _err, status = run_main(base_env, bin_dir)
      expect(status.exitstatus).to eq(0)
      expect(read_log(log_file).first).to eq(
        "gcloud auth activate-service-account --project=my-project --key-file=#{base_env['AC_FIREBASE_KEY_FILE']}"
      )
    end

    it 'defaults the test type to robo' do
      run_main(base_env, bin_dir)
      expect(read_log(log_file)[1]).to eq('gcloud firebase test android run --type=robo')
    end

    it 'defaults the test type to robo when AC_FIREBASE_TEST_TYPE is empty' do
      run_main(base_env.merge('AC_FIREBASE_TEST_TYPE' => ''), bin_dir)
      expect(read_log(log_file)[1]).to eq('gcloud firebase test android run --type=robo')
    end

    it 'passes the app and test APKs for instrumentation tests' do
      out, _err, status = run_main(base_env.merge(
        'AC_FIREBASE_TEST_TYPE' => 'instrumentation',
        'AC_APK_PATH'           => '/builds/app.apk',
        'AC_TEST_APK_PATH'      => '/builds/app-test.apk'
      ), bin_dir)
      expect(status.exitstatus).to eq(0)
      expect(out).to include(
        '@@[command] gcloud firebase test android run --type=instrumentation ' \
        '--app="/builds/app.apk" --test="/builds/app-test.apk"'
      )
    end

    it 'runs only two commands when no bucket is set' do
      run_main(base_env, bin_dir)
      expect(read_log(log_file).size).to eq(2)
      expect(read_log(log_file).grep(/gsutil/)).to be_empty
    end

    it 'adds the results bucket and copies the results to the output dir' do
      out, _err, status = run_main(base_env.merge('AC_FIREBASE_BUCKET_NAME' => 'gs://my-bucket'), bin_dir)
      expect(status.exitstatus).to eq(0)

      run_line = out.lines.find { |l| l.start_with?('@@[command] gcloud firebase test') }
      expect(run_line).to match(/--results-bucket="gs:\/\/my-bucket" --results-dir=(\h{32})$/)
      result_dir = run_line[/--results-dir=(\h{32})/, 1]

      expect(read_log(log_file).last).to eq(
        "gsutil -m cp -r gs://my-bucket/#{result_dir} #{base_env['AC_OUTPUT_DIR']}/firebase-test-results"
      )
    end
  end

  describe 'command failures' do
    it 'exits non-zero with stderr when authentication fails' do
      install_fake_toolchain(bin_dir, log_file, fail_tools: ['gcloud'])
      _out, err, status = run_main(base_env, bin_dir)
      expect(status.success?).to be(false)
      expect(err).to include('gcloud boom')
      expect(read_log(log_file).size).to eq(1)
    end

    it 'exits non-zero when copying results fails' do
      install_fake_toolchain(bin_dir, log_file, fail_tools: ['gsutil'])
      _out, err, status = run_main(base_env.merge('AC_FIREBASE_BUCKET_NAME' => 'gs://b'), bin_dir)
      expect(status.success?).to be(false)
      expect(err).to include('gsutil boom')
    end
  end

  describe 'loading main.rb as a library' do
    it 'does not execute the step when required' do
      out, _err, status = Open3.capture3(CLEAN_ENV, 'ruby', '-e', "require '#{MAIN_RB}'; puts 'loaded'")
      expect(status.exitstatus).to eq(0)
      expect(out).to eq("loaded\n")
    end
  end
end

# ─── Coverage Report ──────────────────────────────────────────────────────────
def print_coverage_report
  return unless defined?(Coverage) && Coverage.running?

  result = begin
    Coverage.result(stop: false, clear: false)
  rescue ArgumentError
    Coverage.result
  end

  main_path = result.keys.find { |p| p&.end_with?('main.rb') }
  return puts("\nCoverage: main.rb not found in results") unless main_path

  data      = result[main_path]
  lines     = data.each_with_index.reject { |c, _| c.nil? }
  total     = lines.size
  covered   = lines.count { |c, _| c.to_i > 0 }
  pct       = total.positive? ? (covered * 100.0 / total).round(1) : 100.0
  uncovered = lines.select { |c, _| c.to_i == 0 }.map { |_, i| i + 1 }

  color = pct == 100 ? "\e[32;1m" : pct >= 80 ? "\e[33m" : "\e[31m"
  bar_filled = (pct / 5).round
  bar = "\e[32m" + '█' * bar_filled + "\e[90m" + '░' * (20 - bar_filled) + "\e[0m"

  puts "\n\e[90m#{'═' * 72}\e[0m"
  puts '  Coverage Report'
  puts "\e[90m#{'─' * 72}\e[0m"
  puts "  main.rb  #{bar}  #{color}#{pct}%\e[0m  (#{covered}/#{total} lines)"
  if uncovered.any? && uncovered.size <= 20
    puts "  Uncovered lines: \e[90m#{uncovered.join(', ')}\e[0m"
  elsif uncovered.any?
    puts "  Uncovered lines: \e[90m#{uncovered.first(15).join(', ')} … (+#{uncovered.size - 15} more)\e[0m"
  end
  puts "\e[90m#{'═' * 72}\e[0m"
end

# ─── Runner ───────────────────────────────────────────────────────────────────
if __FILE__ == $PROGRAM_NAME
  RSpec.configure do |config|
    config.add_formatter ReadableFormatter
    config.color        = true
    config.order        = :defined
  end

  exit_code = RSpec::Core::Runner.run(['--order', 'defined'])
  print_coverage_report
  exit exit_code
end
