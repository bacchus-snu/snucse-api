require "test_helper"

class SnucseIdLoginDecisionTest < ActiveSupport::TestCase
  # Neither a subject nor a username: not text, blank, or not valid in its
  # encoding.
  NOT_A_NAME = [nil, 12345, 1.5, true, false, ["newcomer"], { "name" => "newcomer" }, "", " ", "\u3000", "\n\t",
                "newcomer\xFF", "\xFF"].freeze

  def claims(overrides = {})
    {
      "sub" => "9001",
      "username" => "newcomer",
      "name" => "새내기",
      "groups" => ["snucse-web-users"],
      "student_id" => "2026-12345",
      "email" => "newcomer@snu.ac.kr"
    }.merge(overrides)
  end

  def decide(overrides = {})
    SnucseId::LoginDecision.call(claims(overrides))
  end

  def link(user, sub)
    user.update_columns(id_sub: sub)
    user
  end

  def group_profile(sid)
    Profile.create!(sid: sid, name: "모임", profile_type: Profile::TYPE_GROUP, admin_id: users(:admin).id,
                    description: "", rendering_mode: 1)
  end

  def assert_signs_in(user, result)
    assert_equal :sign_in, result.outcome
    assert_equal user, result.user
    assert_nil result.reason
  end

  def assert_consent(result, message = nil)
    assert_equal [:consent, nil, nil], [result.outcome, result.user, result.reason], message
  end

  def assert_refused(reason, result, message = nil)
    assert_equal [:refuse, nil, reason], [result.outcome, result.user, result.reason], message
  end

  def test_linked_user_signs_in_without_group_check
    admin = link(users(:admin), "1001")

    assert_signs_in admin, decide("sub" => "1001", "groups" => [])
    assert_signs_in admin, SnucseId::LoginDecision.call(claims("sub" => "1001").except("groups"))
    assert_signs_in admin, decide("sub" => "1001", "groups" => "none")
  end

  def test_linked_user_is_found_by_sub_whatever_the_username_claim
    admin = link(users(:admin), "1001")

    ["admin", "other", "renamed", "Admin", "_16", "a" * 300, *NOT_A_NAME].each do |username|
      assert_signs_in admin, decide("sub" => "1001", "username" => username)
    end
    assert_signs_in admin, SnucseId::LoginDecision.call(claims("sub" => "1001").except("username"))
  end

  def test_linked_associate_signs_in
    other = link(users(:other), "1002")
    other.update_columns(level: User::LEVEL_ASSOCIATE)

    assert_signs_in other, decide("sub" => "1002", "groups" => [])
  end

  def test_barred_level_refused
    admin = link(users(:admin), "1001")

    [3, -1, 9, nil].each do |level|
      admin.update_columns(level: level)

      assert_refused "barred", decide("sub" => "1001"), "level #{level.inspect}"
    end
  end

  def test_linked_pending_user_is_refused_and_stays_pending
    admin = link(users(:admin), "1001")
    admin.update_columns(level: 0)

    assert_no_difference ["User.count", "Profile.count", "Follow.count"] do
      assert_refused "barred", decide("sub" => "1001", "username" => "newcomer", "groups" => ["snucse-web-users"])
    end
    assert_equal 0, admin.reload.level
  end

  # Each differs from the subject "abc1001" only in what a collation may
  # disregard: letter case, an accent, width, a zero-width space, NUL or a
  # trailing space.
  SUBS_LIKE_ABC1001 = ["ABC1001", "Abc1001", "\u00E1bc1001", "abc1001\u200B", "abc1001\u0000", "\uFF41\uFF42\uFF431001",
                       "abc1001 "].freeze
  # Of those, by collation, the ones that the collation holds equal to it.
  SUBS_HELD_EQUAL = {
    "utf8mb4_0900_ai_ci" => ["ABC1001", "Abc1001", "\u00E1bc1001", "abc1001\u200B", "abc1001\u0000",
                             "\uFF41\uFF42\uFF431001"],
    "utf8mb3_general_ci" => ["ABC1001", "Abc1001", "\u00E1bc1001", "abc1001 "]
  }.freeze
  # Each differs from the address "admin" or "Lounge" in the same way.
  USERNAMES_LIKE_AN_ADDRESS = ["Admin", "ADMIN", "lounge", "LOUNGE", "L\u00F3unge",
                               "\uFF2C\uFF4F\uFF55\uFF4E\uFF47\uFF45", "admin "].freeze
  USERNAMES_HELD_EQUAL = {
    "utf8mb4_0900_ai_ci" => ["Admin", "ADMIN", "lounge", "LOUNGE", "L\u00F3unge", "\uFF2C\uFF4F\uFF55\uFF4E\uFF47\uFF45"],
    "utf8mb3_general_ci" => ["Admin", "ADMIN", "lounge", "LOUNGE", "L\u00F3unge", "admin "]
  }.freeze

  # Answers the samples that the collation of `column` holds equal to what
  # is stored, and the others, as `held_equal` lists them for that
  # collation; the block asks the database, which must agree.
  def split_by_collation(column, samples, held_equal)
    equal = held_equal.fetch(column.collation) { flunk "no samples are known for the collation #{column.collation}" }
    assert_equal equal, samples.select { |sample| yield sample }, "held equal by #{column.collation}"
    [equal, samples - equal]
  end

  # One the column's collation holds equal to the stored subject is not the
  # account's, and the unique index would not store it beside the account's;
  # any other is another subject.
  def test_sub_that_only_the_collation_holds_equal_is_not_the_account
    link(users(:admin), "abc1001")
    equal, different = split_by_collation(User.columns_hash["id_sub"], SUBS_LIKE_ABC1001, SUBS_HELD_EQUAL) do |sub|
      User.exists?(id_sub: sub)
    end

    equal.each { |sub| assert_refused "idp", decide("sub" => sub), sub.inspect }
    different.each do |sub|
      assert_consent decide("sub" => sub), sub.inspect
      assert_refused "not_major", decide("sub" => sub, "groups" => []), sub.inspect
    end
  end

  def test_sub_that_differs_is_another_subject
    link(users(:admin), "abc1001")

    [" abc1001", "abc1001\n", "abc1002", "abc100", "abc10011"].each do |sub|
      assert_not User.exists?(id_sub: sub), sub.inspect
      assert_consent decide("sub" => sub), sub.inspect
      assert_refused "not_major", decide("sub" => sub, "groups" => []), sub.inspect
    end
  end

  # Handed to the query as they are, nil finds an account without a link, a
  # number or a list of one the account whose sub reads the same, and true the
  # account whose sub is "1".
  def test_sub_that_is_not_text_selects_no_account
    link(users(:admin), "1001")
    link(users(:other), "1")
    User.create!(username: "unlinked", level: User::LEVEL_ACTIVE)

    [1001, 1, [1001], ["1"], { "sub" => "1001" }, *NOT_A_NAME].each do |sub|
      assert_refused "idp", decide("sub" => sub), sub.inspect
      assert_refused "idp", decide("sub" => sub, "groups" => []), sub.inspect
    end
    assert_refused "idp", SnucseId::LoginDecision.call(claims.except("sub"))
  end

  def test_sub_may_be_as_long_as_its_column
    limit = User.columns_hash["id_sub"].limit

    assert_consent decide("sub" => "9" * limit)
    assert_refused "idp", decide("sub" => "9" * (limit + 1))
  end

  def test_sub_is_taken_as_it_is
    ["9001", "user-9001", "a b", "가나다", "auth0|9001", "9001@id.snucse.org"].each do |sub|
      assert_consent decide("sub" => sub), sub.inspect
    end
  end

  def test_claims_must_be_a_hash
    [nil, "9001", [["sub", "9001"]]].each do |claims|
      assert_raises(ArgumentError) { SnucseId::LoginDecision.call(claims) }
    end
  end

  def test_new_web_group_member_gets_consent
    assert_no_difference ["User.count", "Profile.count", "Follow.count"] do
      assert_consent decide
    end
    assert_consent decide("groups" => %w[undergraduate snucse-web-users])
    assert_consent decide("groups" => %w[snucse-legacy snucse-web-users])
  end

  def test_new_user_without_web_group_refused
    assert_refused "not_major", decide("groups" => [])
    assert_refused "not_major", decide("groups" => %w[undergraduate major snucse-legacy])
    assert_refused "not_major", SnucseId::LoginDecision.call(claims.except("groups"))
  end

  def test_only_an_array_element_equal_to_web_group_counts
    ["snucse-web-users", "notsnucse-web-users", "snucse-web-users minor", nil, true, 1,
     { "snucse-web-users" => true }, { "0" => "snucse-web-users" },
     ["notsnucse-web-users"], ["snucse-web-user"], ["SNUCSE-WEB-USERS"], [" snucse-web-users"],
     ["snucse-web-users "], ["snucse-web-users\n"], ["snucse-web-users\u0000"],
     [["snucse-web-users"]], [{ "snucse-web-users" => true }], [nil], [:"snucse-web-users"],
     ["snucse-web-users", 1], ["snucse-web-users", nil], ["snucse-web-users", ["cse"]]].each do |groups|
      assert_refused "not_major", decide("groups" => groups), groups.inspect
    end
  end

  def test_username_that_only_accounts_hold_refuses_nothing
    User.create!(username: "HeldMember", level: User::LEVEL_ACTIVE)
    User.create!(username: "waiting", level: 0)

    %w[HeldMember heldmember HELDMEMBER waiting Waiting].each do |username|
      assert_consent decide("username" => username), username
    end
  end

  def test_new_user_refused_on_profile_sid_collision
    group_profile("Lounge")

    %w[admin other _16 Lounge].each do |username|
      assert_refused "taken", decide("username" => username), username
    end
  end

  def test_new_user_refused_on_reserved_word
    ReservedWord.create!(word: "settings")

    assert_refused "taken", decide("username" => "settings")
  end

  # Runs the block and has `write` called once, right after the first time
  # the block asked for an account by its subject: where another request
  # commits between the two questions of one decision.
  def writing_after_the_first_question(write)
    asked = false
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |event|
      next if asked || !event.payload[:sql].include?("`users`.`id_sub` =")

      asked = true
      write.call
    end
    yield
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  def own_profile(user)
    Profile.create!(sid: user.username, name: "대문", profile_type: Profile::TYPE_USER, admin_id: user.id,
                    description: "", rendering_mode: 1)
  end

  # An account is written together with the profile that takes its username,
  # so the subject may meet its own account's profile as a taken name.
  def test_account_opened_between_the_two_questions_is_signed_in_to
    opened = nil
    open = lambda do
      opened = User.create!(username: "newcomer", level: User::LEVEL_ACTIVE, id_sub: "9001")
      own_profile(opened)
    end

    result = writing_after_the_first_question(open) { decide }

    assert_signs_in opened, result
  end

  def test_account_opened_between_the_two_questions_that_may_not_sign_in_is_barred
    open = -> { own_profile(User.create!(username: "newcomer", level: 0, id_sub: "9001")) }

    assert_refused "barred", writing_after_the_first_question(open) { decide }
  end

  def test_name_taken_between_the_two_questions_by_another_subject_stays_taken
    open = -> { own_profile(User.create!(username: "newcomer", level: User::LEVEL_ACTIVE, id_sub: "9002")) }

    assert_refused "taken", writing_after_the_first_question(open) { decide }
  end

  def test_the_account_is_asked_for_again_only_before_the_name_is_answered_as_taken
    ReservedWord.create!(word: "settings")
    link(users(:other), "1001")
    questions = lambda do |overrides|
      asked = []
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |event| asked << event.payload[:sql] }
      decide(overrides)
      asked.count { |sql| sql.include?("`users`.`id_sub` =") }
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end

    assert_equal 2, questions.call("username" => "admin")
    assert_equal 2, questions.call("username" => "settings")
    assert_equal 1, questions.call({})
    assert_equal 1, questions.call("sub" => "1001", "username" => "admin")
    assert_equal 1, questions.call("username" => "admin", "groups" => [])
  end

  # The username would be the address of a profile, and the unique index on
  # addresses is the judge of whether two of them are the same one.
  def test_new_user_refused_on_what_the_index_holds_equal_to_a_profile_address
    group_profile("Lounge")
    ReservedWord.create!(word: "settings")
    equal, different = split_by_collation(Profile.columns_hash["sid"], USERNAMES_LIKE_AN_ADDRESS,
                                          USERNAMES_HELD_EQUAL) { |username| Profile.unscoped.exists?(sid: username) }

    equal.each { |username| assert_refused "taken", decide("username" => username), username.inspect }
    different.each { |username| assert_consent decide("username" => username), username.inspect }
    %w[Settings SETTINGS].each do |username|
      assert_refused "taken", decide("username" => username), username
    end
  end

  def test_only_the_whole_username_collides
    group_profile("Lounge")
    ReservedWord.create!(word: "settings")

    ["adm", "admi", "admin2", "xadmin", "loung", "lounge2", "setting", "settingss", " admin", "_1", "16"]
      .each do |username|
      assert_consent decide("username" => username), username.inspect
    end
  end

  def test_username_is_taken_as_it_is
    ["a", "new_comer", "new-comer", "new.comer", "1newcomer", "_newcomer", "new comer", " newcomer ",
     "newcomer\n", "n\u00E9wcomer", "새내기", "new\u200Bcomer", "%", "a%", "_"].each do |username|
      assert_consent decide("username" => username), username.inspect
    end
  end

  def test_username_that_cannot_be_stored_is_refused
    NOT_A_NAME.each do |username|
      assert_refused "idp", decide("username" => username), username.inspect
    end
    assert_refused "idp", SnucseId::LoginDecision.call(claims.except("username"))
  end

  def test_username_may_be_as_long_as_its_columns
    limit = [User.columns_hash["username"].limit, Profile.columns_hash["sid"].limit].min

    assert_consent decide("username" => "a" * limit)
    assert_refused "idp", decide("username" => "a" * (limit + 1))
  end

  def test_without_major_the_username_is_not_looked_at
    [*NOT_A_NAME, "a" * 300, "admin", "_16"].each do |username|
      assert_refused "not_major", decide("username" => username, "groups" => []), username.inspect
    end
  end

  def test_optional_claims_play_no_part
    assert_consent SnucseId::LoginDecision.call(claims.except("name", "student_id", "email"))
    assert_consent decide("name" => 1, "student_id" => ["2026-12345"], "email" => { "a" => "b" })
    assert_consent decide("name" => "\xFF", "student_id" => "\xFF", "email" => "\xFF")
    assert_consent decide("name" => "새내기\u{1F600}", "student_id" => "\u{1F600}", "email" => "a\u{1F600}@snu.ac.kr")
  end

  # A statement that carries text its column cannot hold fails, or compares
  # the text cut short, so such a subject or username is refused before any
  # statement carries it.
  def test_subject_or_username_that_three_byte_columns_cannot_hold_is_refused_unasked
    link(users(:admin), "1001")

    with_three_byte_tables(User, Profile, ReservedWord) do
      [{ "sub" => "1001\u{1F600}" }, { "sub" => "9001\u{10000}" }, { "sub" => "9001\u{1F600}", "groups" => [] },
       { "username" => "newcomer\u{1F600}" }, { "username" => "\u{1F600}" }].each do |overrides|
        statements = statements_during { assert_refused "idp", decide(overrides), overrides.inspect }

        assert_empty statements.select { |sql| sql.b.include?("\u{1F600}".b) || sql.b.include?("\u{10000}".b) },
                     overrides.inspect
      end
      assert_signs_in users(:admin), decide("sub" => "1001", "username" => "admin\u{1F600}")
      assert_consent decide("username" => "새내기\uFFFF")
    end
  end

  # An address that the reserved words' column cannot hold is none of them.
  # The account's own columns hold it only where they and the connection
  # are of four-byte UTF-8.
  def test_username_is_looked_for_among_reserved_words_only_as_their_column_holds_it
    username = "newcomer\u{1F600}"
    columns = [User.columns_hash["username"], Profile.columns_hash["sid"]]
    session = User.lease_connection.select_rows("SELECT @@character_set_client, @@character_set_connection").first
    four_byte = columns.all? { |column| column.collation.start_with?("utf8mb4_") } && session == %w[utf8mb4 utf8mb4]
    result = nil

    with_three_byte_tables(ReservedWord) do
      statements = statements_during { result = decide("username" => username) }

      assert_empty statements.select { |sql| sql.include?("reserved_words") && sql.b.include?(username.b) }
      four_byte ? assert_consent(result) : assert_refused("idp", result)
    end
  end
end
