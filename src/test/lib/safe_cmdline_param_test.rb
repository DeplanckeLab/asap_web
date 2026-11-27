require "test_helper"
require "open3"

class SafeCmdlineParamTest < ActiveSupport::TestCase
  def esc(value, **kw)
    Basic.send(:safe_cmdline_param, value, **kw)
  end

  # What the program receives when the run's command goes through the same three shell layers as in
  # production: bash runs `<docker_call> "<core>"` (here `sh -c` stands in for `docker run <image> -c`, which
  # hands <core> to the container's /bin/sh -c), <core> runs `sh -c '<body>'`, the body runs the program.
  def received_by_program(value)
    h_cmd = {
      'docker_call' => 'sh -c',
      'host_name' => 'localhost',
      'program' => 'printf %s',
      'opts' => [],
      'args' => [{ 'value' => value }]
    }
    line = Basic.build_docker_cmd(h_cmd, Basic.build_run_core_command(h_cmd))
    out, status = Open3.capture2('bash', '-c', line)
    assert status.success?, "command failed: #{line}"
    "<#{out}>"
  end

  test "keeps existing encoding for ordinary values" do
    assert_equal '10', esc(10)
    assert_equal '/data/x/output.loom', esc('/data/x/output.loom')
    assert_equal '\\"a b\\"', esc('a b')
    assert_equal '\\"/col_attrs/T cells (CD4+)\\"', esc('/col_attrs/T cells (CD4+)')
    assert_equal '\\"[\\"a\\",\\"b\\"]\\"', esc('["a","b"]')
  end

  test "allows single-character delimiters" do
    assert_equal '\\;', esc(';')
    assert_equal '\\|', esc('|')
    assert_equal '\\t', esc('\\t')
  end

  test "values with shell metacharacters reach the program literally through all shell layers" do
    [
      "alpha'/beta' Kenyon cell", "Peyer's patch", "it's", "'", "''",
      '0.1;id', '$(id)', '`id`', "x'; id; '", 'a|b', 'a&b', 'a > /tmp/x', 'a\\b', '\\',
      '$HOME', '${IFS}', 'mix "dq" and \'sq\'', %q(a'"$`\\b), 'T cells & B cells; $5 <CD4+>'
    ].each do |value|
      assert_equal "<#{value}>", received_by_program(value), "value #{value.inspect}"
    end
  end

  test "ordinary values still reach the program unchanged" do
    ['10', '/data/x/output.loom', 'a b', '/col_attrs/T cells (CD4+)'].each do |value|
      assert_equal "<#{value}>", received_by_program(value), "value #{value.inspect}"
    end
  end

  test "line breaks and NUL are still refused" do
    ["a\nid", "a\rb", "a\0b"].each do |value|
      assert_raises(Basic::UnsafeCommandParameterError, "expected rejection of #{value.inspect}") { esc(value) }
    end
  end

  test "rails programs (no docker layer) still refuse shell metacharacters" do
    h_cmd = { 'program' => 'rails runner x.rb', 'opts' => [{ 'opt' => '-f', 'value' => "it's" }], 'args' => [] }
    assert_raises(Basic::UnsafeCommandParameterError) { Basic.build_cmd(h_cmd) }
  end

  test "an injection attempt in an option value runs nothing" do
    marker = Rails.root.join('tmp', "injected_#{SecureRandom.hex(4)}")
    value = "0.1;touch #{marker}|sh $(touch #{marker}) `touch #{marker}`"
    assert_equal "<#{value}>", received_by_program(value)
    assert_not File.exist?(marker), 'the value was executed'
  ensure
    FileUtils.rm_f(marker) if marker
  end
end
