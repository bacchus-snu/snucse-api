module SnucseId
  module Cutover
    # What a deletion does after its commit, for the ids of its rows under
    # which no account is stored. It may be run any number of times: when a
    # deletion stopped before that part, when a removal failed, or when a
    # request that was under way may have written for a deleted account after
    # the deletion had looked.
    #
    # An id without an account is all the run knows of a deleted account, so
    # what ties the rows to this database is the accounts that are stored:
    # each must bear the username its row gives, and is then counted and left
    # alone. Under the other ids the run removes what is kept outside the
    # database, and it tells the rows of the database that name them without
    # ever deleting one: what such a row is worth is for a person to say.
    # Nor does it remove what the database still holds a row for: the
    # document of a profile that is still stored is told and left, and goes
    # in a later run once the profile is gone.
    class Leftovers < Run
      include Traces

      # More documents than this for the ids of one run are not what a
      # deletion leaves; the index is then taken as unreadable.
      MOST_DOCUMENTS = 10_000

      def call(apply:)
        start
        entries.each { |entry| check_names(entry) }
        check_repeats("the user", &:user_id)
        refuse_unknown_references
        with_account = stored_accounts
        vacant = entries.filter_map(&:user_id).uniq - with_account
        keyed = rendering_modes(vacant).keys
        documents = documents_of(vacant)
        stored = Profile.unscoped.where(id: documents).pluck(:id).sort
        refuse_with({ rows: entries.size, refused: entries.count { |entry| refused?(entry) } })

        left = []
        outside = apply ? remove(vacant, documents - stored, left) : tell(keyed, documents - stored, left)
        kinds = left.empty? ? [] : [apply ? :removal : :removable]
        if stored.any?
          left << "profile index documents left alone (profiles.id is still there): #{stored.join(' ')}"
          kinds << :stored
        end
        told = left.size
        rows = rows_naming(vacant, left)
        # A look that fails has told the columns it read by then, and adds one line of its own.
        kinds << :rows if left.size - told > (rows ? 0 : 1)
        kinds << :unseen unless rows
        counts = { rows: entries.size, refused: 0, without_account: vacant.size, with_account: with_account.size,
                   **outside, left_behind: rows }
        raise Incomplete.new(counts, left, kinds) if left.any?

        counts
      end

      private

      # The ids of the rows under which an account is stored. A row that
      # gives another username than its account bears is refused: rows that
      # were written for another database would name accounts of this one by
      # chance, and ids that are vacant here for no deletion.
      def stored_accounts
        usernames = User.where(id: entries.filter_map(&:user_id).uniq).pluck(:id, :username).to_h
        entries.each do |entry|
          next unless usernames.key?(entry.user_id) && named?(entry)
          next if same_bytes?(usernames[entry.user_id], entry.username)

          refuse(entry, "the username of the row is not the stored one")
        end
        usernames.keys
      end

      # How many rows name one of the ids, each column told in `left`; nil
      # when they could not be looked for.
      def rows_naming(user_ids, left)
        found = Hash.new { |rows, table| rows[table] = Set.new }
        tell_rows_naming(columns_naming_a_user, user_ids, "user", left, found)
        found.each_value.sum(&:size)
      rescue StandardError => e
        left << "the rows left behind could not be looked for (#{e.class})"
        nil
      end

      def remove(user_ids, documents, left)
        { rendering_mode_keys: remove_rendering_modes(user_ids, left),
          index_documents: remove_index_documents(documents, left) }
      end

      def tell(keyed, documents, left)
        left << "Redis keys (a dry run removes none): #{keys_of(keyed).join(' ')}" if keyed.any?
        left << "profile index documents (a dry run removes none): #{documents.join(' ')}" if documents.any?
        { rendering_mode_keys: keyed.size, index_documents: documents.size }
      end

      # The documents of the index whose profile belongs to one of the ids:
      # of a profile that was deleted with its account, or of one that was
      # written for the account afterwards. The index is refreshed first, so
      # that a document written a moment ago is found. An answer that not
      # every shard gave is not the answer of the index, and neither is one
      # that holds fewer documents than it counts.
      def documents_of(user_ids)
        return [] if user_ids.empty?

        refreshed = index.indices.refresh(index: Profile.index_name)
        found = index.search(index: Profile.index_name, allow_partial_search_results: false, body: {
                               query: { terms: { admin_id: user_ids } }, _source: false, size: MOST_DOCUMENTS,
                               track_total_hits: true
                             })
        silent = [refreshed, found].sum { |answer| answer.dig("_shards", "failed").to_i }
        if silent.positive?
          refuse(nil, "the profile index cannot be read (#{silent} shard(s) did not answer)")
          return []
        end
        hits = found["hits"]
        raise RangeError, "more documents than a deletion leaves" if hits["total"]["value"] > hits["hits"].size

        hits["hits"].map { |hit| hit["_id"].to_i }.sort
      rescue StandardError => e
        refuse(nil, "the profile index cannot be read (#{e.class})")
        []
      end
    end
  end
end
