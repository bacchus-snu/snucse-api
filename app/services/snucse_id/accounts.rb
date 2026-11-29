module SnucseId
  # Writes what a login decision leads to: the provider's fields on a linked
  # account, and the account of a new member.
  module Accounts
    DEFAULT_FOLLOWS = [4538, 4760, 4761, 4925, 4759].freeze
    # How often a new account is tried when a concurrent request opens the
    # subject's account first.
    ATTEMPTS = 3
    # Student number and email address share one text column with other
    # details of the member, so no column of their own bounds them. Like a
    # name longer than its column, one longer than this counts as absent.
    DETAIL_LIMIT = 255
    # What the search index client raises when a document cannot be written.
    SEARCH_INDEX_FAILURES = [Faraday::Error, Elastic::Transport::Transport::Error,
                             Elasticsearch::UnsupportedProductError].freeze

    # The claims neither open an account nor enter one.
    class Refused < StandardError
      attr_reader :reason

      def initialize(reason)
        @reason = reason
        super("no account for these claims: #{reason}")
      end
    end

    class << self
      # Name, student number and email address are the provider's: each takes
      # the value of its claim and is emptied when the claim is absent, is not
      # text or does not fit. Nothing else of the account changes.
      #
      # The account is read again under its row lock first: the fields share
      # a column with details that other requests write, and a copy read
      # earlier would put their older values back.
      def sync_profile_fields!(user, claims)
        raise ArgumentError, "claims must be a Hash" unless claims.is_a?(Hash)

        user.with_lock do
          assign_profile_fields(user, claims)
          # Validations guard fields that are not written here, and a rule the
          # stored account already breaks must not keep its owner out.
          user.save!(validate: false)
        end
        user
      end

      # Returns the member account of the claims' subject, opening it when
      # the login decision allows a new one: the account, its profile and its
      # follows are written together or not at all. An account the subject is
      # linked to already is returned with the provider's fields written, as
      # on any other login. Raises Refused when the decision refuses.
      #
      # The decision is taken again here, on what is stored now, and once
      # more after a concurrent request has opened the subject's account
      # first. That second decision needs the caller to be outside a
      # transaction: inside one, what the other request committed may stay
      # out of sight and the database's refusal is raised instead.
      def create_member!(claims, consented_at:)
        raise ArgumentError, "consented_at must be a time" unless consented_at.acts_like?(:time)

        attempts = 0
        begin
          decision = User.uncached { LoginDecision.call(claims) }
          raise Refused, decision.reason if decision.outcome == :refuse
          return sync_profile_fields!(decision.user, claims) if decision.outcome == :sign_in

          insert_member(claims, consented_at)
        rescue ActiveRecord::RecordNotUnique
          raise if (attempts += 1) >= ATTEMPTS

          retry
        end
      end

      private

      # A transaction of its own even inside the caller's, so that a caller
      # who goes on after a refusal or a failure is left with nothing of the
      # account.
      #
      # The profile reaches the search index only from a callback after the
      # commit. When that fails, the account is stored whole and is returned:
      # the profile is left for a reindex to find.
      def insert_member(claims, consented_at)
        user = profile = nil
        User.transaction(requires_new: true) do
          user = User.new(username: claims["username"], level: User::LEVEL_ACTIVE, id_sub: claims["sub"],
                          privacy_consented_at: consented_at)
          user.set_information(is_email_public: false)
          assign_profile_fields(user, claims)
          user.save!
          profile = own_profile(user)
          [*DEFAULT_FOLLOWS, profile.id].each { |id| Follow.create!(user_id: user.id, profile_id: id) }
        end
        user
      rescue *SEARCH_INDEX_FAILURES => e
        # A rolled-back record is new again.
        raise unless user&.persisted?

        Rails.logger.error("SNUCSE ID sign-in: account #{user.id} is opened, but its profile #{profile.id} " \
                           "is not in the search index (#{e.class})")
        user
      end

      # The unique index on profile addresses has the last word on whether
      # the username is free: it also knows of a profile that a concurrent
      # request committed after the decision.
      def own_profile(user)
        Profile.create!(sid: user.username, name: user.name || user.username, profile_type: Profile::TYPE_USER,
                        admin_id: user.id, description: "", rendering_mode: 1)
      rescue ActiveRecord::RecordNotUnique
        raise Refused, "taken"
      end

      def assign_profile_fields(user, claims)
        user.name = text(claims["name"], [User, "name"], [Profile, "name"])
        user.set_identity_information(bs_number: detail(claims["student_id"]), email: detail(claims["email"]))
      end

      # Written into the column of the account's details, so held to what
      # that column stores as well.
      def detail(value)
        held = text(value, [User, "information"])
        held if held && held.length <= DETAIL_LIMIT
      end

      def text(value, *columns)
        return unless value.is_a?(String) && value.valid_encoding? && value.present?

        value if columns.all? { |model, name| model.fits_column?(name, value) }
      end
    end
  end
end
