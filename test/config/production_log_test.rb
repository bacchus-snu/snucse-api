require "test_helper"

# The suite runs in the test environment, so the production log is pinned by
# reading its configuration.
class ProductionLogTest < ActiveSupport::TestCase
  # A container's log reads standard output through a pipe, which Ruby
  # buffers unless told otherwise: a line would show up late or at exit.
  def test_the_log_on_standard_output_is_written_as_it_comes
    production = Rails.root.join("config/environments/production.rb").read
    branch = production[/^  if ENV\["RAILS_LOG_TO_STDOUT"\]\.present\?\n(.*?)^  end$/m, 1]
    assert branch, "production logs to standard output when RAILS_LOG_TO_STDOUT is set"

    lines = branch.lines.map(&:strip)
    synchronous = lines.index("STDOUT.sync = true")
    logger = lines.index { |line| line.include?("ActiveSupport::Logger.new(STDOUT)") }
    assert synchronous, "standard output is made synchronous"
    assert logger, "the logger writes to standard output"
    assert_operator synchronous, :<, logger, "before the logger is built"
  end
end
