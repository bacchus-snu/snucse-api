module SnucseId
  module Cutover
    # Reads a file of rows under a header: text in UTF-8, with or without a
    # byte order mark, in lines that end in LF or CRLF, with commas between
    # the fields.
    #
    # A field is taken as it is written and nothing is trimmed, so that a
    # value is never read as something its writer did not write. A file that
    # quotes a field is therefore refused, as is a row that is not as long
    # as the header or that leaves a field empty.
    module Sheet
      BYTE_ORDER_MARK = "\uFEFF".freeze

      class << self
        def read(path, columns)
          rows(bytes(path), columns)
        end

        # The bytes of the file, read once: what is told of the file and what
        # is read from it are then the same bytes.
        def bytes(path)
          refuse("no file is named") if path.blank?

          File.binread(path)
        rescue SystemCallError => e
          refuse("the file cannot be read (#{e.class})")
        end

        # Answers one Hash per row: its number as :row, counted as the lines
        # of the file are with the header as row 1, and under each key of
        # `columns` the field in the column that the key's value names. The
        # header has each of those columns once, anywhere; its other columns
        # are passed over.
        def rows(bytes, columns)
          lines = lines_of(bytes)
          header = header_of(lines.first, columns.values)
          rows = lines.drop(1)
          refuse("the file has no rows") if rows.empty?

          reasons = []
          read = rows.each_with_index.map do |line, index|
            fields = line.split(",", -1)
            faults = faults_of(line, fields, header.size)
            reasons.concat(faults.map { |fault| Reason.new(index + 2, nil, fault) })
            { row: index + 2 }.merge(columns.transform_values { |name| fields[header.index(name)] })
          end
          return read if reasons.empty?

          raise Refused.new(reasons, { rows: rows.size, refused: reasons.map(&:row).uniq.size })
        end

        private

        def lines_of(bytes)
          text = bytes.dup.force_encoding(Encoding::UTF_8)
          refuse("the file is not UTF-8") unless text.valid_encoding?

          lines = text.delete_prefix(BYTE_ORDER_MARK).split(/\r?\n/, -1)
          # The end of the last line closes that line and opens no other.
          lines.pop if lines.last == ""
          refuse("the file is empty") if lines.empty?
          lines
        end

        def header_of(line, needed)
          raise Refused.new([Reason.new(1, nil, "the row quotes, which this run does not read")]) if line.include?('"')

          header = line.split(",", -1)
          reasons = needed.filter_map do |name|
            times = header.count(name)
            next if times == 1
            next "the header does not have the column #{name}" if times.zero?

            "the header has the column #{name} #{times} times"
          end
          raise Refused.new(reasons.map { |reason| Reason.new(nil, nil, reason) }) if reasons.any?

          header
        end

        def faults_of(line, fields, width)
          return ["the row is empty"] if line.empty?
          return ["the row quotes, which this run does not read"] if line.include?('"')
          return ["the row has #{fields.size} field(s) and the header has #{width}"] if fields.size != width

          fields.each_index.select { |index| fields[index].empty? }.map { |index| "field #{index + 1} is empty" }
        end

        def refuse(reason)
          raise Refused.new([Reason.new(nil, nil, reason)])
        end
      end
    end
  end
end
