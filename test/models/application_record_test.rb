require "test_helper"

# Whether a text fits a column is asked of MySQL itself: columns of both
# UTF-8 character sets in a temporary table, written over this connection.
class ApplicationRecordTest < ActiveSupport::TestCase
  TABLE = "texts_of_both_widths".freeze
  COLUMNS = {
    "three" => "VARCHAR(255) CHARACTER SET utf8mb3 COLLATE utf8mb3_general_ci",
    "four" => "VARCHAR(255) CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci",
    "three_text" => "TINYTEXT CHARACTER SET utf8mb3 COLLATE utf8mb3_general_ci",
    "four_text" => "TINYTEXT CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci"
  }.freeze
  OTHER_COLUMNS = { "latin" => "VARCHAR(255) CHARACTER SET latin1", "number" => "INT" }.freeze
  SAMPLES = [
    "", "abc", "abc ", "새내기", "abc\uFFFD", "abc\uFFFF", "abc\u{10000}", "\u{1F600}", "a\u{1F600}b",
    "a" * 255, "a" * 256, "가" * 85, "가" * 86, "가" * 255, "가" * 256,
    "\u{1F600}" * 63, "\u{1F600}" * 64, "\u{1F600}" * 255, "\u{1F600}" * 256,
    "새내기".b, "abc\u{1F600}".b, "abc\xFF", "abc\xFF".b, "\xF0\x9F".b
  ].freeze

  class Text < ApplicationRecord
    self.table_name = TABLE
  end

  setup do
    columns = COLUMNS.merge(OTHER_COLUMNS).map { |name, type| "#{name} #{type}" }.join(", ")
    Text.lease_connection.execute("CREATE TEMPORARY TABLE #{TABLE} (id INT AUTO_INCREMENT PRIMARY KEY, #{columns})")
    Text.reset_column_information
  end

  teardown do
    Text.lease_connection.execute("DROP TEMPORARY TABLE IF EXISTS #{TABLE}")
    Text.reset_column_information
  end

  # Whether MySQL stores the text and gives back the very same bytes.
  def stored_unchanged?(column, value)
    Text.transaction(requires_new: true) do
      id = Text.create!(column => value).id
      Text.where(id: id).pick(column).b == value.b
    end
  rescue ActiveRecord::StatementInvalid
    false
  end

  def assert_fits_exactly_what_each_column_stores_unchanged
    COLUMNS.each_key do |column|
      fitting = SAMPLES.select { |value| stored_unchanged?(column, value) }

      SAMPLES.each do |value|
        assert_equal fitting.include?(value), Text.fits_column?(column, value), "#{column}: #{value.inspect}"
      end
      assert_includes fitting, "새내기", column
      assert_operator fitting.size, :<, SAMPLES.size, column
    end
  end

  def test_a_text_fits_a_column_exactly_when_the_column_stores_it_unchanged
    assert_fits_exactly_what_each_column_stores_unchanged
  end

  # A connection of three-byte UTF-8 carries nothing beyond U+FFFF, whatever
  # the column holds. SET NAMES lasts for the session, past the test's
  # transaction, so the character sets of the connection are put back.
  def test_over_a_three_byte_connection_a_four_byte_column_holds_nothing_beyond_u_ffff
    connection = Text.lease_connection
    names = connection.select_rows("SELECT @@character_set_client, @@character_set_results, @@collation_connection").first
    connection.execute("SET NAMES utf8mb3")

    %w[four four_text].each do |column|
      assert Text.fits_column?(column, "새내기\uFFFF"), column
      ["abc\u{10000}", "\u{1F600}", "abc\u{1F600}".b].each do |value|
        assert_not Text.fits_column?(column, value), "#{column}: #{value.inspect}"
      end
    end
    assert_fits_exactly_what_each_column_stores_unchanged
  ensure
    if names
      client, results, collation = names.map { |name| connection.quote(name) }
      connection.execute("SET character_set_client = #{client}, character_set_results = #{results}, " \
                         "collation_connection = #{collation}")
    end
  end

  def test_no_character_beyond_u_ffff_fits_a_three_byte_column
    %w[three three_text].each do |column|
      assert Text.fits_column?(column, "새내기\uFFFF"), column
      ["abc\u{10000}", "\u{1F600}", "a\u{1F600}b", "\u{10FFFF}", "abc\u{1F600}".b].each do |value|
        assert_not Text.fits_column?(column, value), "#{column}: #{value.inspect}"
      end
    end
  end

  # The connection takes the bytes of a string as UTF-8, whatever encoding
  # the string is labelled with.
  def test_the_bytes_are_judged_as_utf8
    COLUMNS.each_key do |column|
      assert Text.fits_column?(column, "새내기".b), column
      ["abc\xFF", "abc\xFF".b, "\xF0\x9F".b, "abc".encode("UTF-16LE")].each do |value|
        assert_not Text.fits_column?(column, value), "#{column}: #{value.inspect}"
      end
    end
  end

  def test_a_string_column_counts_characters_and_a_text_column_bytes
    assert Text.fits_column?("three", "가" * 255)
    assert_not Text.fits_column?("three", "가" * 256)
    assert Text.fits_column?("three_text", "가" * 85)
    assert_not Text.fits_column?("three_text", "가" * 86)
  end

  def test_only_text_fits
    [nil, 1, :abc, ["abc"]].each do |value|
      COLUMNS.each_key { |column| assert_not Text.fits_column?(column, value), "#{column}: #{value.inspect}" }
    end
  end

  def test_a_column_that_is_not_utf8_text_is_not_judged
    OTHER_COLUMNS.each_key do |column|
      assert_raises(ArgumentError, column) { Text.fits_column?(column, "abc") }
    end
    assert_raises(KeyError) { Text.fits_column?("missing", "abc") }
  end
end
