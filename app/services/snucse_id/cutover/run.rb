module SnucseId
  module Cutover
    # What the runs over rows of accounts share: how a row names its account,
    # and the reasons a run collects before it refuses.
    class Run
      Entry = Struct.new(:row, :user_id, :username, :sub, :account)
      Account = Struct.new(:id, :username, :level, :id_sub, :profile_image)
      USER_ID = /\A[1-9][0-9]*\z/

      # The id of an account written as a whole number or as its decimal
      # form, and nil for anything else.
      def self.user_id(value)
        value = value.to_i if value.is_a?(String) && value.valid_encoding? && value.match?(USER_ID)
        value if value.is_a?(Integer) && value.positive? && User.type_for_attribute("id").serializable?(value)
      end

      def initialize(rows)
        raise ArgumentError, "rows must be a list of Hashes" unless rows.is_a?(Array) && rows.all?(Hash)

        @rows = rows
      end

      private

      attr_reader :entries, :reasons

      # Takes the rows anew, numbered from 1 where they carry no number, with
      # no reason against any of them yet.
      def start
        @reasons = []
        @refused = Set.new.compare_by_identity
        @entries = @rows.each_with_index.map do |row, index|
          Entry.new(row.fetch(:row, index + 1), Run.user_id(row[:snucse_user_id]), row[:username], row[:sub])
        end
      end

      def refuse(entry, text)
        @refused << entry if entry
        reasons << Reason.new(entry&.row, entry&.user_id, text)
      end

      def refused?(entry)
        @refused.include?(entry)
      end

      # Raises Refused when there is any reason. The reasons that hold for the
      # whole run come first; the others follow by row.
      def refuse_with(counts)
        return if reasons.empty?

        ordered = reasons.each_with_index.sort_by { |reason, index| [reason.row || 0, index] }.map(&:first)
        raise Refused.new(ordered, counts)
      end

      def check_names(entry)
        refuse(entry, "the user id is not a positive whole number") unless entry.user_id
        refuse(entry, "the username is missing") unless named?(entry)
      end

      def named?(entry)
        entry.username.is_a?(String) && !entry.username.empty?
      end

      # Refuses each row that shares what the block answers for it with
      # another row; a row for which the block answers nil shares nothing.
      def check_repeats(what)
        entries.group_by { |entry| yield entry }.each do |shared, group|
          next if shared.nil? || group.one?

          group.each do |entry|
            other = group.find { |candidate| !candidate.equal?(entry) }
            refuse(entry, "#{what} is also in row #{other.row}")
          end
        end
      end

      # Gives each row the account it names, as the account is stored now and
      # under a lock that lasts to the end of the transaction when `lock`. A
      # row is refused when there is no such account, or when the username it
      # gives is not, byte for byte, the stored one.
      def find_accounts(lock:)
        users = User.where(id: entries.filter_map(&:user_id).uniq).order(:id)
        users = users.lock if lock
        accounts = users.pluck(:id, :username, :level, :id_sub, :profile_image).to_h do |values|
          [values.first, Account.new(*values)]
        end
        entries.select(&:user_id).each do |entry|
          entry.account = accounts[entry.user_id]
          next refuse(entry, "no such user") unless entry.account
          next if !named?(entry) || same_bytes?(entry.account.username, entry.username)

          refuse(entry, "the username of the row is not the stored one")
        end
      end

      def same_bytes?(stored, given)
        stored.is_a?(String) && given.is_a?(String) && stored.b == given.b
      end

      def may_sign_in?(level)
        User.new(level: level).valid_level?
      end
    end
  end
end
