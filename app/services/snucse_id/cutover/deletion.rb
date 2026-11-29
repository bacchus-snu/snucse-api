module SnucseId
  module Cutover
    # Deletes accounts with what is their own, and only accounts that nothing
    # else refers to.
    #
    # An account was never activated when its level is that of one that never
    # signed in and it has nothing of its own. Any other account is deleted
    # only when the caller names it, so that a member is never deleted for
    # being listed by mistake.
    class Deletion < Run
      include Traces

      NEVER_SIGNED_IN = 0

      Plan = Struct.new(:user_ids, :profile_ids, :counts)

      def initialize(rows, activated)
        super(rows)
        raise ArgumentError, "activated must be a list" unless activated.is_a?(Array)

        @activated = activated
      end

      def call(apply:)
        survey
        return decide(lock: false).counts unless apply

        plan = Cutover.transaction { decide(lock: true).tap { |decided| delete(decided) } }
        clean_up(plan)
      end

      private

      # What the run learns before it takes a lock: the form of its rows, the
      # columns of the schema, and what Redis and the index hold. No lock is
      # then held across a call to another store, and the transaction reads
      # nothing before its locking reads, so the view in which it looks for
      # rows of other accounts is taken once the locks are held.
      def survey
        start
        entries.each { |entry| check_names(entry) }
        check_repeats("the user", &:user_id)
        @named = named_accounts
        refuse_unknown_references
        ids = entries.filter_map(&:user_id).uniq
        @modes = rendering_modes(ids)
        @surveyed = Profile.unscoped.where(admin_id: ids).pluck(:id)
        @indexed = indexed(@surveyed)
      end

      def decide(lock:)
        find_accounts(lock: lock)
        @owners = entries.select(&:account).uniq(&:user_id).index_by(&:user_id)

        profiles = profiles_of_owners(lock: lock)
        personal = profiles.fetch(:personal)
        own = own_things(personal)
        @owners.each_value { |entry| check_account(entry, own.fetch(entry.user_id)) }
        check_references(User, NAMING_A_USER, @owners) { |column, _id, rows| "#{column} names it in #{rows} row(s)" }
        profiles.fetch(:refused).each { |entry, reason| refuse(entry, reason) }
        check_references(Profile, NAMING_A_PROFILE, personal) do |column, id, rows|
          "#{column} names its profile #{id} in #{rows} row(s)"
        end
        # The index was asked about the profiles of the survey only.
        (personal.keys - @surveyed).each do |id|
          refuse(personal.fetch(id), "its profile #{id} was not there when the run began")
        end
        refuse_with({ rows: entries.size, refused: entries.count { |entry| refused?(entry) } })

        Plan.new(@owners.keys, personal.keys, counts_of(own, personal.keys))
      end

      def counts_of(own, profile_ids)
        sum = ->(thing) { own.each_value.sum { |things| things.fetch(thing) } }
        { rows: entries.size, refused: 0, accounts: @owners.size,
          activated: @owners.each_value.count { |entry| activated?(entry.account, own.fetch(entry.user_id)) },
          deleted: { "users" => @owners.size, "profiles" => sum.call("profiles"), "follows" => sum.call("follows"),
                     "api_keys" => sum.call("api_keys") },
          profile_ids: profile_ids, rendering_mode_keys: sum.call("rendering mode"),
          index_documents: profile_ids.count { |id| @indexed.include?(id) }, left_behind: nil }
      end

      # The ids of the accounts that the caller deletes knowing that they
      # were activated. Each must be an account of the rows.
      def named_accounts
        named = @activated.filter_map do |account|
          id = Run.user_id(account)
          refuse(nil, "an account is named by something that is not a user id") unless id
          id
        end
        (named - entries.filter_map(&:user_id)).each do |id|
          refuse(nil, "the named account #{id} is not one of the rows")
        end
        named
      end

      # The profiles of the accounts. The personal profile of an account
      # bears its username as its address, byte for byte, and belongs to it;
      # those are answered under :personal, each row by the id of its
      # profile. Under :refused are the rows whose account has any other
      # profile, or whose username is the address of a personal profile that
      # belongs to another account, each with the reason.
      def profiles_of_owners(lock:)
        profiles = Profile.unscoped.where(admin_id: @owners.keys).order(:id)
        profiles = profiles.lock if lock
        personal = {}
        refused = []
        profiles.pluck(:id, :sid, :profile_type, :admin_id).each do |id, sid, type, admin_id|
          entry = @owners.fetch(admin_id)
          next personal[id] = entry if type == Profile::TYPE_USER && same_bytes?(sid, entry.account.username)

          refused << [entry, "it administers profile #{id}, which is not its personal profile"]
        end

        usernames = @owners.each_value.filter_map { |entry| entry.account.username }
        Profile.unscoped.where(profile_type: Profile::TYPE_USER, sid: usernames).pluck(:id, :sid).each do |id, sid|
          next if personal.key?(id)

          reason = "profile #{id} is the personal profile of its username and another account administers it"
          @owners.each_value.select { |entry| same_bytes?(sid, entry.account.username) }.each do |entry|
            refused << [entry, reason]
          end
        end
        { personal: personal, refused: refused }
      end

      # How much each account has of its own, by the id of the account.
      def own_things(personal)
        ids = @owners.keys
        profiles = personal.each_value.map(&:user_id).tally
        rows = OWN.to_h { |table, column| [table, rows_of(table).where(column => ids).group(column).count] }
        ids.to_h do |id|
          [id, { "profiles" => profiles.fetch(id, 0), "follows" => rows["follows"].fetch(id, 0),
                 "api_keys" => rows["api_keys"].fetch(id, 0), "rendering mode" => @modes.fetch(id, 0) }]
        end
      end

      def activated?(account, own)
        account.level != NEVER_SIGNED_IN || own.values.any?(&:positive?)
      end

      def check_account(entry, own)
        account = entry.account
        if activated?(account, own) && !@named.include?(account.id)
          has = own.select { |_, count| count.positive? }.map { |thing, count| "#{thing} #{count}" }
          has.unshift("level #{account.level.inspect}") unless account.level == NEVER_SIGNED_IN
          refuse(entry, "only an account that was never activated is deleted unless it is named, " \
                        "and this one has #{has.join(', ')}")
        end
        refuse(entry, "the account is linked to a subject") unless account.id_sub.nil?
        # The image is a file kept beside the database, where this run cannot follow.
        refuse(entry, "the account has a profile image") if account.profile_image.present?
      end

      # Refuses the owner of each record of `model`, among the keys of
      # `owners`, that a row of another account names in one of `columns` or
      # by type and id.
      def check_references(model, columns, owners)
        (columns + typed(model)).each do |table, column, conditions|
          referring(table, column, owners.keys, conditions || {}).each do |id, rows|
            refuse(owners.fetch(id), yield("#{table}.#{column}", id, rows))
          end
        end
      end

      # How many rows of `table` name each of `ids` in `column`. A row that
      # goes with one of the accounts is not a row of another account.
      def referring(table, column, ids, conditions)
        rows = rows_of(table)
        naming = rows.where(conditions).where(column => ids)
        own = OWN[table]
        naming = naming.merge(rows.where.not(own => @owners.keys).or(rows.where(own => nil))) if own
        naming.group(column).count
      end

      # Which of the profiles have a document in the index. An index that
      # cannot answer for each of them refuses the run: the documents could
      # not be removed from it afterwards either.
      def indexed(profile_ids)
        return Set.new if profile_ids.empty?

        found = index.mget(index: Profile.index_name, body: { ids: profile_ids.map(&:to_s) }, _source: false)
        fault = found["docs"].filter_map { |document| document.dig("error", "type") }.first
        refuse(nil, "the profile index cannot be read (#{fault})") if fault
        found["docs"].select { |document| document["found"] }.to_set { |document| document["_id"].to_i }
      rescue StandardError => e
        refuse(nil, "the profile index cannot be read (#{e.class})")
        Set.new
      end

      # Deletes exactly the rows that were counted; a run that would delete
      # more or fewer is rolled back.
      def delete(plan)
        deleted = {
          "api_keys" => ApiKey.where(user_id: plan.user_ids).delete_all,
          "follows" => Follow.where(user_id: plan.user_ids).delete_all,
          "profiles" => Profile.unscoped.where(id: plan.profile_ids).delete_all,
          "users" => User.where(id: plan.user_ids).delete_all
        }
        return if deleted == plan.counts[:deleted]

        raise Refused.new([Reason.new(nil, nil, "the rows to delete changed while the run was writing")])
      end

      # Removes what is kept of the deleted accounts outside the database, and
      # looks for what has been left of them inside it. The deletion is
      # committed by now and cannot be taken back, so a step that fails does
      # not stop the next one, and all that is left is told at the end.
      def clean_up(plan)
        left = []
        counts = plan.counts.merge(rendering_mode_keys: remove_rendering_modes(plan.user_ids, left),
                                   index_documents: remove_index_documents(plan.profile_ids, left),
                                   left_behind: rows_left_behind(plan, left))
        raise Incomplete.new(counts, left) if left.any?

        counts
      end

      # How many rows name a deleted account or a deleted profile now. The
      # run saw none in the view it decided in, which it took once it held
      # its locks. A request that had read an account before that may have
      # written rows for it since: a lock of the run only makes such a write
      # wait for the commit. Rows that are there by now are told here, each
      # column with the id it names, to be removed by hand; a request that
      # writes later still is out of this look's sight. Answers nil when the
      # rows could not be looked for.
      def rows_left_behind(plan, left)
        found = Hash.new { |rows, table| rows[table] = Set.new }
        tell_rows_naming(columns_naming_a_user, plan.user_ids, "user", left, found)
        tell_rows_naming(columns_naming_a_profile, plan.profile_ids, "profile", left, found)
        found.each_value.sum(&:size)
      rescue StandardError => e
        left << "the rows left behind could not be looked for (#{e.class})"
        nil
      end
    end
  end
end
