module SnucseId
  module Cutover
    # Writes to accounts the subjects they sign in by.
    class Link < Run
      # A subject is the decimal form of the provider's number for a person.
      # Any other spelling could be stored, and no sign-in would ever present
      # it.
      SUBJECT = /\A[1-9][0-9]*\z/

      Plan = Struct.new(:to_link, :counts)

      def call(apply:)
        return decide(lock: false).counts unless apply

        Cutover.transaction do
          plan = decide(lock: true)
          write(plan)
          plan.counts
        end
      end

      private

      def decide(lock:)
        start
        entries.each do |entry|
          check_names(entry)
          refuse(entry, "the subject is not the decimal form of a positive whole number") unless subject?(entry.sub)
        end
        check_repeats("the user", &:user_id)
        check_repeats("the subject") { |entry| entry.sub if subject?(entry.sub) }
        find_accounts(lock: lock)
        check_links

        open = entries.reject { |entry| refused?(entry) }
        to_link = open.select { |entry| entry.account.id_sub.nil? }
        counts = { rows: entries.size, to_link: to_link.size, already_linked: open.size - to_link.size,
                   refused: entries.size - open.size }
        refuse_with(counts)

        linked = User.where.not(id_sub: nil).count
        Plan.new(to_link, counts.merge(linked_before: linked, linked_after: linked + to_link.size))
      end

      def subject?(sub)
        sub.is_a?(String) && sub.valid_encoding? && sub.match?(SUBJECT) &&
          sub.length <= User.columns_hash["id_sub"].limit
      end

      # An account takes the subject of its row when it has none and nobody
      # has that one, and keeps it when it has it already. The holders are
      # found as the column's collation compares, which may hold equal two
      # subjects that differ: the unique index would turn the second away, so
      # a holder of such a subject refuses the run as well.
      def check_links
        subjects = entries.filter_map { |entry| entry.sub if subject?(entry.sub) }
        holders = User.where(id_sub: subjects).pluck(:id_sub, :id).to_h
        holders.except(*subjects).each_value do |id|
          reasons << Reason.new(nil, id, "holds a subject that the database compares equal to one of the rows")
        end

        entries.each do |entry|
          next unless entry.account

          refuse(entry, "the account's level may not sign in") unless may_sign_in?(entry.account.level)
          next unless subject?(entry.sub)

          if entry.account.id_sub.nil?
            holder = holders[entry.sub]
            refuse(entry, "the subject is linked to user #{holder}") if holder
          elsif entry.account.id_sub != entry.sub
            refuse(entry, "the account is linked to another subject")
          end
        end
      end

      # Each write holds only for an account that still has no subject, and
      # what is stored at the end is compared with the rows once more: a run
      # that did not write exactly what it decided is rolled back.
      def write(plan)
        now = Time.current
        plan.to_link.each do |entry|
          next if User.where(id: entry.user_id, id_sub: nil).update_all(id_sub: entry.sub, updated_at: now) == 1

          raise Refused.new([Reason.new(entry.row, entry.user_id, "the account changed while the run was writing")])
        end

        stored = User.where(id: entries.map(&:user_id)).pluck(:id, :id_sub).to_h
        return if stored == entries.to_h { |entry| [entry.user_id, entry.sub] } &&
                  User.where.not(id_sub: nil).count == plan.counts[:linked_after]

        raise Refused.new([Reason.new(nil, nil, "what is stored after writing is not what the rows say")])
      end
    end
  end
end
