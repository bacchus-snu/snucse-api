module SnucseId
  # The one-time changes that move the stored accounts to sign-in by subject:
  # linking accounts to their subjects, deleting accounts that were never
  # activated, and revoking every access token.
  #
  # A run decides on all it was given before it writes anything, and whatever
  # is not as it expects refuses the whole run, with every reason and nothing
  # written. Only a run told to apply writes, in one transaction of its own;
  # a run that is not reads the same, takes no lock and answers the same
  # counts. One such run does more than read: the one over what a deletion
  # left has the search index refreshed before it searches, which changes no
  # document.
  module Cutover
    # Why a run refused. A row and an account are named by their numbers only,
    # and nothing that a row or an account holds is repeated.
    Reason = Data.define(:row, :user_id, :text) do
      def to_s
        [("row #{row}" if row), ("user #{user_id}" if user_id), text].compact.join(": ")
      end
    end

    # The run wrote nothing. `counts` holds what it had counted by then.
    class Refused < StandardError
      attr_reader :reasons, :counts

      def initialize(reasons, counts = {})
        @reasons = reasons
        @counts = counts
        super("refused for #{reasons.size} reason(s), nothing was written")
      end
    end

    # The accounts are deleted and the deletion is committed, but something
    # of them is left: what is kept outside the database could not be
    # removed, or rows have come to name them since the run decided. `left`
    # names each, and `kinds` says of what kinds they are when the run that
    # raises tells them apart.
    class Incomplete < StandardError
      attr_reader :counts, :left, :kinds

      def initialize(counts, left, kinds = [])
        @counts = counts
        @left = left
        @kinds = kinds
        super("the accounts are deleted, and something of them is left in #{left.size} place(s)")
      end
    end

    LINK_COLUMNS = { snucse_user_id: "snucse_id", username: "snucse_username", sub: "id_sub" }.freeze
    DELETE_COLUMNS = { snucse_user_id: "snucse_id", username: "username" }.freeze

    class << self
      # The bytes of a file of rows. A caller that tells which file it read,
      # by its digest for one, tells it of these bytes and reads the rows
      # from them.
      def read_file(path)
        Sheet.bytes(path)
      end

      def link_rows(bytes)
        Sheet.rows(bytes, LINK_COLUMNS)
      end

      def delete_rows(bytes)
        Sheet.rows(bytes, DELETE_COLUMNS)
      end

      def read_link_file(path)
        link_rows(read_file(path))
      end

      def read_delete_file(path)
        delete_rows(read_file(path))
      end

      # Writes to each account of `rows` the subject it signs in by. A row is
      # a Hash of :snucse_user_id, :username, :sub and, to name it in a
      # reason, its number as :row.
      #
      # The run is refused unless every row names, by id and by username byte
      # for byte, an existing account that may sign in, and gives it a
      # subject that no other row and no other account has. An account that
      # holds the subject of its row already is counted and left as it is,
      # so a run may be repeated; one that holds another subject is refused.
      def link!(rows:, apply:)
        Link.new(rows).call(apply: told(apply))
      end

      # Deletes each account of `rows` with what is its own: its access
      # tokens, its follows, its personal profile with the profile's index
      # document, and its rendering mode. A row is a Hash of :snucse_user_id,
      # :username and its number as :row.
      #
      # The run is refused unless every row names, by id and by username byte
      # for byte, an account that was never activated, or one of those that
      # `activated` lists by id; that is linked to no subject; and that no
      # row of another account refers to, nor to its personal profile.
      #
      # Raises Incomplete when the accounts are deleted and something of them
      # is left: what is kept outside the database could not be removed
      # after them, or a row names one of them that named none when the run
      # decided. The count of such rows is nil for a run that does not apply.
      def delete_accounts!(rows:, apply:, activated: [])
        Deletion.new(rows, activated).call(apply: told(apply))
      end

      # Does once more what a deletion does after its commit, for the ids of
      # `rows` under which no account is stored: whether an account ever was
      # is more than the run can tell. A row whose account is stored must
      # give its username byte for byte, or the run is refused: the rows are
      # then not of this database. Such an account is counted and left alone.
      #
      # The run tells the rendering modes and the index documents that are
      # kept under the other ids and, when it applies, removes them; it tells
      # the rows of the database that name those ids and never deletes one,
      # nor the index document of a profile whose row is still stored. It may
      # be repeated at will. A run that does not apply changes nothing; it
      # does have the index refreshed, so that what was written a moment ago
      # is found.
      #
      # Raises Incomplete, with all that it found, when something is left at
      # its end: anything at all for a run that does not apply; rows of the
      # database, documents of stored profiles or a removal that failed for
      # one that does.
      def delete_leftovers!(rows:, apply:)
        Leftovers.new(rows).call(apply: told(apply))
      end

      # Revokes every access token that is not revoked, the expired ones as
      # well: an expired token would count again wherever its expiry is not
      # asked for. Answers how many tokens there are, how many of them the
      # run revokes, how many of those were usable, and how many are usable
      # after it.
      def revoke_all_tokens!(apply:)
        unrevoked = ApiKey.where(revoked_at: nil)
        unless told(apply)
          return { tokens: ApiKey.count, to_revoke: unrevoked.count, usable: ApiKey.usable.count, usable_after: 0 }
        end

        now = Time.current
        transaction do
          # The usable tokens are counted in one locking read over the rows
          # that the statement after it writes, read as that statement reads
          # them. A token issued meanwhile then waits for the commit; were
          # the rows locked along another index, its insert would hold a
          # record the update needs while it waits for one this read holds.
          usable_then = ApiKey.sanitize_sql_array(["COALESCE(SUM(api_keys.expires_at > ?), 0)", now])
          usable = unrevoked.lock.pluck(Arel.sql(usable_then)).first.to_i
          revoked = unrevoked.update_all(revoked_at: now, updated_at: now)
          { tokens: ApiKey.count, to_revoke: revoked, usable: usable, usable_after: ApiKey.usable.count }
        end
      end

      # Runs the block in a transaction that is the run's alone: when this
      # returns, what the block wrote is committed, and when it raises,
      # nothing of it is. Inside a caller's transaction neither would hold.
      def transaction(&block)
        ApplicationRecord.with_connection do |connection|
          if connection.current_transaction.joinable?
            raise ArgumentError, "a run that applies commits by itself and cannot run inside a transaction"
          end
        end
        ApplicationRecord.transaction(&block)
      end

      private

      # Nothing but true applies and nothing but false is a dry run: a value
      # that merely counts as true must not write.
      def told(apply)
        return apply if [true, false].include?(apply)

        raise ArgumentError, "apply must be true or false"
      end
    end
  end
end
