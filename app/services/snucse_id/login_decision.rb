module SnucseId
  # Decides what the claims of a verified ID token lead to; it writes nothing.
  #
  # An account is entered through the subject it is linked to and through
  # nothing else: no other claim ever selects an existing account, and any
  # number of accounts may hold the same username. The claims are taken as
  # untyped, and one of the wrong type counts as absent.
  module LoginDecision
    Result = Data.define(:outcome, :user, :reason)

    # The group whose members may open an account.
    NEW_ACCOUNT_GROUP = "major".freeze

    class << self
      # Answers :sign_in with the linked account, :consent when a new account
      # may be opened once the person agrees, or :refuse with the reason:
      # "barred" for a linked account whose level may not sign in; for a
      # subject without an account, "not_major" outside the group and "taken"
      # when the username, which would be the address of the new account's
      # profile, is the address of a profile or a reserved word already; and
      # "idp" for a subject, or the username of a new account, that cannot
      # be stored as it is.
      def call(claims)
        raise ArgumentError, "claims must be a Hash" unless claims.is_a?(Hash)

        sub = claims["sub"]
        return refuse("idp") unless storable?(sub, [User, "id_sub"])

        user = User.find_by(id_sub: sub)
        user ? linked(user, sub) : unlinked(claims, sub)
      end

      private

      # The lookup compares as the column's collation does, which may hold two
      # subjects equal that differ, in letter case for one. Such a subject is
      # not the account's, and the unique index would not store it beside the
      # account's either.
      def linked(user, sub)
        return refuse("idp") unless user.id_sub == sub
        return refuse("barred") unless user.valid_level?

        Result.new(outcome: :sign_in, user: user, reason: nil)
      end

      # An account is written in one transaction with the profile that takes
      # its username. A request that looked for the subject's account before
      # another request opened it would thus find the username taken by that
      # very account, so before the name is answered as taken the account is
      # looked for once more, past what the query cache keeps of the first
      # look.
      def unlinked(claims, sub)
        return refuse("not_major") unless member?(claims["groups"])

        username = claims["username"]
        return refuse("idp") unless storable?(username, [User, "username"], [Profile, "sid"])

        if taken?(username)
          opened = User.uncached { User.find_by(id_sub: sub) }
          return opened ? linked(opened, sub) : refuse("taken")
        end

        Result.new(outcome: :consent, user: nil, reason: nil)
      end

      # A string of group names is not a list of them: "notmajor" contains
      # "major" and is not it.
      def member?(groups)
        groups.is_a?(Array) && groups.all?(String) && groups.include?(NEW_ACCOUNT_GROUP)
      end

      # Text that is not blank and fits each column it is written to. It is
      # stored as it comes; nothing else is asked of it. Asked before any
      # statement carries it, since a statement with text that does not fit
      # fails or compares something other than the text.
      def storable?(value, *columns)
        return false unless value.is_a?(String) && value.valid_encoding? && value.present?

        columns.all? { |model, name| model.fits_column?(name, value) }
      end

      # Compared as the columns compare, so an address is taken here exactly
      # when the unique index on profile addresses would turn it away. Text
      # that the column of reserved words cannot hold is none of them.
      def taken?(username)
        Profile.unscoped.where(sid: username).exists? ||
          (ReservedWord.fits_column?("word", username) && ReservedWord.where(word: username).exists?)
      end

      def refuse(reason)
        Result.new(outcome: :refuse, user: nil, reason: reason)
      end
    end
  end
end
