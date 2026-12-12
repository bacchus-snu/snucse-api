require "test_helper"

class SnucseIdAccountsTest < ActiveSupport::TestCase
  CONSENTED_AT = Time.utc(2026, 11, 28, 0, 30, 0)
  DEFAULT_FOLLOWS = [4538, 4760, 4761, 4925, 4759].freeze
  TABLES = ["User.count", "Profile.count", "Follow.count"].freeze

  def claims(overrides = {})
    {
      "sub" => "9001",
      "username" => "NewComer",
      "name" => "새내기",
      "groups" => ["snucse-web-users"],
      "student_id" => "2026-12345",
      "email" => "newcomer@snu.ac.kr"
    }.merge(overrides)
  end

  def create_member(overrides = {}, consented_at: CONSENTED_AT)
    SnucseId::Accounts.create_member!(claims(overrides), consented_at: consented_at)
  end

  def sync(user, overrides = {})
    SnucseId::Accounts.sync_profile_fields!(user, claims(overrides))
  end

  def group_profile(sid)
    Profile.create!(sid: sid, name: "모임", profile_type: Profile::TYPE_GROUP, admin_id: users(:admin).id,
                    description: "", rendering_mode: 1)
  end

  def information(user)
    JSON.parse(user.reload.information)
  end

  def followed(user)
    Follow.where(user_id: user.id).pluck(:profile_id).sort
  end

  def assert_refused(reason, message = nil, &block)
    assert_no_difference TABLES, message do
      error = assert_raises(*[SnucseId::Accounts::Refused, message].compact, &block)
      assert_equal reason, error.reason, message
    end
  end

  # Runs the block with a login decision that answers :consent for its first
  # `stale` calls, as one taken before a concurrent writer committed, and
  # decides for real afterwards.
  def with_stale_consent(stale = 1)
    singleton = SnucseId::LoginDecision.singleton_class
    calls = 0
    singleton.alias_method :call_for_real, :call
    singleton.define_method(:call) do |claims|
      next call_for_real(claims) if (calls += 1) > stale

      SnucseId::LoginDecision::Result.new(outcome: :consent, user: nil, reason: nil)
    end
    yield
  ensure
    singleton.alias_method :call, :call_for_real
    singleton.remove_method :call_for_real
  end

  def with_failing_follows(after:, failure: ActiveRecord::StatementInvalid)
    calls = 0
    Follow.define_singleton_method(:create!) do |*args|
      raise failure, "follows are unavailable" if (calls += 1) > after

      super(*args)
    end
    yield
  ensure
    Follow.singleton_class.remove_method :create!
  end

  def test_create_member_builds_profile_and_follows
    user = nil
    assert_difference -> { User.count } => 1, -> { Profile.count } => 1, -> { Follow.count } => 6 do
      user = create_member
    end

    user.reload
    assert_equal "NewComer", user.username
    assert_equal "새내기", user.name
    assert_equal User::LEVEL_ACTIVE, user.level
    assert_equal "9001", user.id_sub
    assert_equal CONSENTED_AT, user.privacy_consented_at
    assert_equal "2026-12345", user.bs_number
    assert_equal "newcomer@snu.ac.kr", user.email
    assert_equal false, information(user)["email"][0]["public"]
    assert_nil user.password_digest

    profile = Profile.find_by!(admin_id: user.id)
    assert_equal "NewComer", profile.sid
    assert_equal "새내기", profile.name
    assert_equal Profile::TYPE_USER, profile.profile_type
    assert_equal 1, profile.rendering_mode
    assert_equal "", profile.description

    assert_equal [*DEFAULT_FOLLOWS, profile.id].sort, followed(user)
  end

  def test_created_member_is_linked_from_then_on
    user = create_member

    result = SnucseId::LoginDecision.call(claims("groups" => [], "username" => "renamed"))

    assert_equal [:sign_in, user], [result.outcome, result.user]
  end

  def test_create_member_without_optional_claims
    user = SnucseId::Accounts.create_member!(claims.except("name", "student_id", "email"), consented_at: CONSENTED_AT)

    user.reload
    assert_nil user.name
    assert_nil user.bs_number
    assert_nil user.email
    assert_equal false, information(user)["email"][0]["public"]
    assert_equal "NewComer", Profile.find_by!(admin_id: user.id).name
  end

  def test_create_member_takes_claims_that_are_not_text_as_absent
    [{ "name" => 7, "student_id" => 202_612_345, "email" => ["newcomer@snu.ac.kr"] },
     { "name" => "\xFF", "student_id" => "2026\xFF", "email" => "\xFFnewcomer@snu.ac.kr" }]
      .each_with_index do |overrides, index|
      user = create_member(overrides.merge("sub" => "91#{index}", "username" => "NewComer#{index}"))

      user.reload
      assert_equal [nil, nil, nil], [user.name, user.bs_number, user.email]
    end
  end

  def test_create_member_takes_the_username_as_it_is
    ["new_comer", "new-comer", "1newcomer", "new comer", "새내기", "a" * User.columns_hash["username"].limit]
      .each_with_index do |username, index|
      user = create_member({ "sub" => "92#{index}", "username" => username })

      assert_equal username, user.reload.username
      assert_equal username, Profile.find_by!(admin_id: user.id).sid
      assert_equal 6, followed(user).size
    end
  end

  def test_username_that_only_accounts_hold_opens_another_account
    held = User.create!(username: "HeldMember", level: User::LEVEL_ACTIVE)
    User.create!(username: "heldmember", level: 0)

    user = nil
    assert_difference -> { User.count } => 1, -> { Profile.count } => 1, -> { Follow.count } => 6 do
      user = create_member({ "sub" => "9301", "username" => "HeldMember" })
    end

    assert_not_equal held, user
    assert_equal "HeldMember", user.reload.username
    assert_equal user.id, Profile.find_by!(sid: "HeldMember").admin_id
    result = SnucseId::LoginDecision.call(claims("sub" => "9301", "groups" => []))
    assert_equal [:sign_in, user], [result.outcome, result.user]
    assert_nil held.reload.id_sub
  end

  def test_create_member_requires_the_time_of_consent
    [nil, true, "2026-11-28", 0].each do |consented_at|
      assert_no_difference TABLES do
        assert_raises(ArgumentError) { create_member(consented_at: consented_at) }
      end
    end
  end

  def test_create_member_refuses_what_the_decision_refuses
    group_profile("Lounge")
    ReservedWord.create!(word: "settings")
    refusals = {
      { "username" => "admin" } => "taken",
      { "username" => "Admin" } => "taken",
      { "username" => "lounge" } => "taken",
      { "username" => "_16" } => "taken",
      { "username" => "Settings" } => "taken",
      { "groups" => [] } => "not_major",
      { "groups" => "major" } => "not_major",
      { "groups" => [], "username" => "admin" } => "not_major",
      { "username" => nil } => "idp",
      { "username" => "a" * 256 } => "idp",
      { "username" => "NewComer\xFF" } => "idp",
      { "sub" => nil } => "idp",
      { "sub" => 9001 } => "idp",
      { "sub" => "9" * 256 } => "idp"
    }

    refusals.each do |overrides, reason|
      assert_refused(reason, overrides.inspect) { create_member(overrides) }
    end
  end

  def test_create_member_for_a_linked_sub_returns_the_linked_account
    admin = users(:admin)
    admin.update_columns(id_sub: "9001")
    kept = %w[username level id_sub password_digest privacy_consented_at birthday]
    before = admin.reload.attributes.slice(*kept)

    assert_no_difference TABLES do
      assert_equal admin, create_member
    end

    admin.reload
    assert_equal before, admin.attributes.slice(*kept)
    assert_nil admin.privacy_consented_at
    assert_equal %w[새내기 2026-12345 newcomer@snu.ac.kr], [admin.name, admin.bs_number, admin.email]
  end

  def test_create_member_for_a_barred_linked_sub_is_refused
    users(:admin).update_columns(id_sub: "9001", level: 0)

    assert_refused("barred") { create_member }
    assert_equal 0, users(:admin).reload.level
  end

  def test_second_create_for_the_same_sub_returns_the_first_account
    first = create_member

    assert_no_difference TABLES do
      assert_equal first, create_member({}, consented_at: CONSENTED_AT + 60)
    end
    assert_equal CONSENTED_AT, first.reload.privacy_consented_at
  end

  # The decision is taken before the rows are written, so a concurrent request
  # may commit in between. The tests with a stale consent put that request's
  # rows in place and let the decision answer as it would have before them.
  def test_create_member_that_lost_the_sub_signs_in_as_the_winner
    winner = create_member

    loser = nil
    assert_no_difference TABLES do
      with_stale_consent { loser = create_member({ "username" => "another" }, consented_at: CONSENTED_AT + 60) }
    end
    assert_equal winner, loser
    assert_equal ["NewComer", CONSENTED_AT], [winner.reload.username, winner.privacy_consented_at]
  end

  def test_create_member_that_lost_the_profile_address_is_refused_and_leaves_nothing_behind
    create_member({ "sub" => "9002", "username" => "newcomer" })

    assert_refused("taken") { with_stale_consent(Float::INFINITY) { create_member } }
    assert_not User.exists?(id_sub: "9001")
    assert_equal 1, User.where(username: "NewComer").count
  end

  def test_create_member_that_lost_the_profile_address_leaves_nothing_to_a_caller_who_goes_on_either
    group_profile("newcomer")

    assert_difference -> { User.count } => 0, -> { Profile.count } => 0, -> { Follow.count } => 0,
                      -> { ReservedWord.count } => 1 do
      User.transaction do
        error = assert_raises(SnucseId::Accounts::Refused) { with_stale_consent { create_member } }
        assert_equal "taken", error.reason
        ReservedWord.create!(word: "written-after")
      end
    end
    assert_not User.exists?(id_sub: "9001")
  end

  def test_create_member_gives_up_on_a_conflict_that_stays
    create_member

    assert_no_difference TABLES do
      assert_raises(ActiveRecord::RecordNotUnique) do
        with_stale_consent(Float::INFINITY) { create_member({ "username" => "another" }) }
      end
    end
  end

  def test_create_member_is_all_or_nothing
    [0, 3, 5].each do |after|
      assert_no_difference TABLES, "failing after #{after} follows" do
        assert_raises(ActiveRecord::StatementInvalid) { with_failing_follows(after: after) { create_member } }
      end
      assert_not User.exists?(id_sub: "9001")
      assert_not Profile.exists?(sid: "NewComer")
    end

    assert_difference -> { User.count } => 1, -> { Profile.count } => 1, -> { Follow.count } => 6 do
      create_member
    end
  end

  def test_create_member_is_all_or_nothing_for_a_caller_who_goes_on_in_its_transaction
    assert_difference -> { User.count } => 0, -> { Profile.count } => 0, -> { Follow.count } => 0,
                      -> { ReservedWord.count } => 1 do
      User.transaction do
        assert_raises(ActiveRecord::StatementInvalid) { with_failing_follows(after: 3) { create_member } }
        ReservedWord.create!(word: "written-after")
      end
    end
  end

  # The profile reaches the search index only from a callback after the
  # commit, so the account is stored whole when the index fails.
  def test_create_member_returns_the_account_when_the_search_index_fails_after_the_commit
    client = Profile.__elasticsearch__.client
    client.define_singleton_method(:index) { |*, **| raise Faraday::ConnectionFailed, "the index is away" }
    output = StringIO.new
    logger = ActiveSupport::Logger.new(output, level: Logger::ERROR)
    Rails.logger.broadcast_to(logger)
    user = nil

    assert_difference -> { User.count } => 1, -> { Profile.count } => 1, -> { Follow.count } => 6 do
      user = create_member
    end

    assert user.persisted?
    assert_equal User.find_by!(id_sub: "9001"), user
    assert_equal [*DEFAULT_FOLLOWS, Profile.find_by!(admin_id: user.id).id].sort, followed(user)
    assert_includes output.string, "SNUCSE ID sign-in: account #{user.id} is opened, but its profile " \
                                   "#{Profile.find_by!(admin_id: user.id).id} is not in the search index (Faraday::ConnectionFailed)"
    refute_includes output.string, "the index is away"
  ensure
    Rails.logger.stop_broadcasting_to(logger)
    client.singleton_class.send(:remove_method, :index)
  end

  def test_create_member_takes_no_failure_inside_its_transaction_for_one_after_the_commit
    assert_no_difference TABLES do
      assert_raises(Faraday::ConnectionFailed) do
        with_failing_follows(after: 3, failure: Faraday::ConnectionFailed) { create_member }
      end
    end
    assert_not User.exists?(id_sub: "9001")
  end

  def test_sync_profile_fields_overwrites_and_empties_absent_claims
    user = users(:admin)
    user.set_identity_information(bs_number: "2013-11111", email: "old@example.com")
    user.set_information(is_email_public: true)
    user.save!
    assert_equal %w[2013-11111 old@example.com], [user.reload.bs_number, user.email]

    sync(user, "name" => "새이름", "student_id" => "2020-54321", "email" => "new@snu.ac.kr")

    user.reload
    assert_equal "새이름", user.name
    assert_equal "2020-54321", user.bs_number
    assert_equal "new@snu.ac.kr", user.email

    SnucseId::Accounts.sync_profile_fields!(user, claims.except("name", "student_id", "email"))

    user.reload
    assert_nil user.name
    assert_nil user.bs_number
    assert_nil user.email
  end

  def test_sync_empties_each_field_on_its_own
    user = users(:admin)

    { "name" => :name, "student_id" => :bs_number, "email" => :email }.each do |claim, reader|
      sync(user)
      SnucseId::Accounts.sync_profile_fields!(user, claims.except(claim))

      user.reload
      present = %i[name bs_number email].select { |field| user.public_send(field) }
      assert_equal %i[name bs_number email] - [reader], present, claim
    end
  end

  def test_sync_takes_claims_that_are_not_text_as_absent
    user = users(:admin)

    [nil, 7, 1.5, true, ["a@snu.ac.kr"], { "value" => "a@snu.ac.kr" }, "", " ", "\u3000", "\xFF",
     "a@snu.ac.kr\xFF"].each do |value|
      sync(user)
      sync(user, "name" => value, "student_id" => value, "email" => value)

      user.reload
      assert_equal [nil, nil, nil], [user.name, user.bs_number, user.email], value.inspect
    end
  end

  def test_sync_takes_a_value_that_does_not_fit_as_absent
    user = users(:admin)
    name_limit = User.columns_hash["name"].limit
    detail_limit = SnucseId::Accounts::DETAIL_LIMIT

    fits = { "name" => "가" * name_limit, "student_id" => "2" * detail_limit, "email" => "e" * detail_limit }
    sync(user, fits)
    user.reload
    assert_equal fits.values, [user.name, user.bs_number, user.email]

    fits.each_key do |claim|
      sync(user, fits)
      sync(user, fits.merge(claim => fits[claim] + fits[claim][0]))

      user.reload
      present = { "name" => user.name, "student_id" => user.bs_number, "email" => user.email }.compact
      assert_equal fits.except(claim), present, claim
    end

    sync(user, "name" => "가" * 70_000, "student_id" => "2" * 70_000, "email" => "e" * 70_000)
    user.reload
    assert_equal [nil, nil, nil], [user.name, user.bs_number, user.email]
  end

  # The student number and the email address are written into the column of
  # the account's details, and are held to what it can store.
  def test_sync_takes_a_value_three_byte_columns_cannot_hold_as_absent
    user = users(:admin)
    beyond = { "name" => "새이름\u{1F600}", "student_id" => "2020-\u{10000}", "email" => "new\u{1F600}@snu.ac.kr" }
    held = { "name" => "새이름\uFFFF", "student_id" => "2020-54321", "email" => "new@snu.ac.kr" }

    with_three_byte_tables(User, Profile) do
      beyond.each_key do |claim|
        sync(user, held)
        sync(user, held.merge(claim => beyond[claim]))

        user.reload
        present = { "name" => user.name, "student_id" => user.bs_number, "email" => user.email }.compact
        assert_equal held.except(claim), present, claim
      end
    end
  end

  def test_create_member_on_three_byte_columns_leaves_out_what_they_cannot_hold
    user = nil

    with_three_byte_tables(User, Profile, ReservedWord) do
      assert_difference -> { User.count } => 1, -> { Profile.count } => 1, -> { Follow.count } => 6 do
        user = create_member({ "name" => "새내기\u{1F600}", "email" => "\u{1F600}@snu.ac.kr" })
      end

      user.reload
      assert_equal ["NewComer", nil, "2026-12345", nil], [user.username, user.name, user.bs_number, user.email]
      assert_equal %w[NewComer NewComer], Profile.where(admin_id: user.id).pick(:sid, :name)
    end
  end

  def test_create_member_on_three_byte_columns_refuses_a_subject_or_username_they_cannot_hold
    with_three_byte_tables(User, Profile, ReservedWord) do
      [{ "sub" => "9001\u{1F600}" }, { "username" => "NewComer\u{1F600}" }, { "username" => "\u{10000}" }]
        .each do |overrides|
        assert_refused("idp", overrides.inspect) { create_member(overrides) }
      end
    end
  end

  def test_sync_keeps_the_public_flag_of_the_email
    user = users(:admin)

    [true, false].each do |flag|
      user.set_identity_information(bs_number: "2013-11111", email: "old@example.com")
      user.set_information(is_email_public: flag)
      user.save!

      sync(user)
      assert_equal({ "email" => "newcomer@snu.ac.kr", "public" => flag }, information(user)["email"][0])

      SnucseId::Accounts.sync_profile_fields!(user, claims.except("email"))
      assert_nil user.reload.email
      assert_equal flag, information(user)["email"][0]["public"]
    end
  end

  def test_sync_replaces_the_stored_email_addresses_by_the_one_of_the_provider
    user = users(:admin)
    user.update_columns(information: JSON.generate(
      "email" => [{ "email" => "first@example.com", "public" => false }, { "email" => "second@example.com", "public" => true }]
    ))

    sync(user.reload)

    assert_equal [{ "email" => "newcomer@snu.ac.kr", "public" => false }], information(user)["email"]
  end

  def test_sync_touches_nothing_but_name_student_number_and_email
    user = users(:admin)
    phones = [{ "phone_number" => "010-1234-5678", "public" => false }, { "phone_number" => "02-880-1234" }]
    user.update_columns(
      id_sub: "1001",
      birthday: Date.new(1995, 3, 1),
      is_birthday_public: false,
      is_birthday_lunar: true,
      signature: "서명",
      information: JSON.generate("phone_number" => phones, "homepage" => "https://example.com", "bs_number" => "x")
    )
    untouched = %w[username level id_sub password_digest birthday is_birthday_public is_birthday_lunar signature
                   privacy_consented_at entrance_year profile_image]
    before = user.reload.attributes.slice(*untouched)

    sync(user)

    assert_equal before, user.reload.attributes.slice(*untouched)
    stored = information(user)
    assert_equal phones, stored["phone_number"]
    assert_equal "https://example.com", stored["homepage"]
    assert_equal "관리자", profiles(:admin).reload.name
  end

  # The account handed in was read before another request changed what it
  # shares the column with.
  def test_sync_writes_onto_the_account_as_it_is_stored_now
    user = users(:admin)
    user.set_identity_information(bs_number: "2013-11111", email: "old@example.com")
    user.set_information(is_email_public: true, phone_number: "010-1111-1111", is_phone_number_public: true)
    user.save!
    read_earlier = User.find(user.id)
    other_request = User.find(user.id)
    other_request.set_information(is_email_public: false, phone_number: "010-2222-2222", is_phone_number_public: false)
    other_request.update!(birthday: Date.new(1995, 3, 1))

    sync(read_earlier)

    stored = information(user)
    assert_equal [{ "email" => "newcomer@snu.ac.kr", "public" => false }], stored["email"]
    assert_equal [{ "phone_number" => "010-2222-2222", "public" => false }], stored["phone_number"]
    assert_equal Date.new(1995, 3, 1), user.reload.birthday
    assert_equal Date.new(1995, 3, 1), read_earlier.birthday
  end

  def test_sync_survives_whatever_the_information_column_holds
    user = users(:admin)

    [nil, "", "not json", "null", "[]", "42", '"text"', '{"email":"a@example.com"}', '{"email":[null]}',
     '{"email":[["a@example.com"]]}', '{"email":{"email":"a@example.com","public":true}}',
     '{"bs_number":["2013-11111"],"email":[]}'].each do |stored|
      user.update_columns(information: stored)

      sync(user.reload)

      user.reload
      assert_equal %w[2026-12345 newcomer@snu.ac.kr], [user.bs_number, user.email], stored.inspect
    end
  end

  def test_sync_is_not_held_up_by_a_rule_the_stored_account_breaks
    checked = Class.new(User) do
      def self.name = "CheckedUser"
      validates :entrance_year, presence: true
    end
    user = checked.find(users(:admin).id)
    assert_not user.valid?

    sync(user)

    assert_equal "새내기", users(:admin).reload.name
  end

  def test_sync_is_not_held_up_by_other_accounts_with_the_same_username
    User.create!(username: "admin", level: User::LEVEL_ACTIVE)
    User.create!(username: "ADMIN", level: 0)

    sync(users(:admin))

    assert_equal "새내기", users(:admin).reload.name
  end

  def test_sync_writes_nothing_when_nothing_differs
    user = users(:admin)
    sync(user)
    written_at = user.reload.updated_at

    travel 1.hour do
      sync(user)
      sync(User.find(user.id))
    end

    assert_equal written_at, user.reload.updated_at
  end

  def test_sync_leaves_accounts_and_profiles_as_they_are
    assert_no_difference TABLES do
      sync(users(:admin), "username" => "renamed", "sub" => "5555", "groups" => [])
    end
    assert_equal "admin", users(:admin).reload.username
    assert_nil users(:admin).id_sub
  end
end
