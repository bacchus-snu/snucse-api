class ApplicationRecord < ActiveRecord::Base
  self.abstract_class = true

  # MySQL's UTF-8: utf8mb4 holds every character, the three-byte utf8mb3
  # (also named utf8) none beyond U+FFFF.
  FOUR_BYTE_UTF8 = "utf8mb4".freeze
  THREE_BYTE_UTF8 = %w[utf8mb3 utf8].freeze
  BEYOND_THREE_BYTES = /[\u{10000}-\u{10FFFF}]/
  private_constant :FOUR_BYTE_UTF8, :THREE_BYTE_UTF8, :BEYOND_THREE_BYTES

  # Whether a statement can write `value` to the column `name` as it is, and
  # compare the column with it. MySQL refuses to write any other text, and
  # a comparison with it fails or compares something other than the text.
  #
  # The connection is sent the bytes of the string and reads them as UTF-8,
  # so a string labelled binary, as a request header comes, is judged by
  # those bytes, and one in any other encoding is not taken. They must be
  # valid UTF-8 within the column's limit, and every character one that the
  # column's character set and the connection's both hold.
  def self.fits_column?(name, value)
    column = columns_hash.fetch(name.to_s)
    charset = column.collation.to_s[/\A[^_]+/]
    unless charset == FOUR_BYTE_UTF8 || THREE_BYTE_UTF8.include?(charset)
      raise ArgumentError, "#{table_name}.#{name} is not a column of UTF-8 text"
    end
    return false unless value.is_a?(String) &&
                        [Encoding::UTF_8, Encoding::US_ASCII, Encoding::BINARY].include?(value.encoding)

    text = value.dup.force_encoding(Encoding::UTF_8)
    return false unless text.valid_encoding?
    # The limit of a text column counts bytes, that of a string column characters.
    return false if column.limit && (column.type == :text ? text.bytesize : text.length) > column.limit

    !text.match?(BEYOND_THREE_BYTES) || (charset == FOUR_BYTE_UTF8 && connection_holds_four_byte_utf8?)
  end

  def self.connection_holds_four_byte_utf8?
    with_connection do |connection|
      connection.select_rows("SELECT @@character_set_client, @@character_set_connection", "SCHEMA").first
                .all?(FOUR_BYTE_UTF8)
    end
  end
  private_class_method :connection_holds_four_byte_utf8?
end
