require "test_helper"

# Each thread holds a connection of its own and really commits, so these tests
# run outside the test transaction and remove what they create.
class SnucseIdAccountsConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  CONSENTED_AT = Time.utc(2026, 11, 28, 0, 30, 0)
  DEFAULT_FOLLOWS = [4538, 4760, 4761, 4925, 4759].freeze
  WAIT = 20

  teardown do
    ids = User.where("id_sub LIKE ?", "race-%").ids
    Profile.unscoped.where(admin_id: ids).destroy_all
    Profile.unscoped.where("sid LIKE ?", "Racer%").destroy_all
    Follow.where(user_id: ids).delete_all
    User.where(id: ids).delete_all
    ReservedWord.where("word LIKE ?", "racer%").delete_all
  end

  def claims(sub, username)
    { "sub" => sub, "username" => username, "name" => "경주자", "groups" => ["snucse-web-users"],
      "student_id" => "2026-12345", "email" => "racer@snu.ac.kr" }
  end

  # Runs the block as a request runs: on a connection of its own, with the
  # query cache on. The value of the thread is what the block returns, or the
  # refusal it met.
  def on_own_connection(&work)
    Thread.new do
      Thread.current.report_on_exception = false
      ActiveRecord::Base.connection_pool.with_connection { ActiveRecord::Base.cache(&work) }
    rescue SnucseId::Accounts::Refused => e
      e
    end
  end

  def create_member(sub, username)
    SnucseId::Accounts.create_member!(claims(sub, username), consented_at: CONSENTED_AT)
  end

  def simultaneously(identities)
    gate = Queue.new
    threads = identities.map do |sub, username|
      on_own_connection do
        gate.pop
        create_member(sub, username)
      end
    end
    identities.size.times { gate << :go }
    threads.map { |thread| thread.join(WAIT)&.value }
  end

  # InnoDB refreshes INNODB_TRX only once the table has gone unread for 100 ms,
  # so the reads are spaced further apart than that.
  def wait_until_blocked(thread)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + WAIT
    loop do
      sleep 0.2
      waiting = ActiveRecord::Base.uncached do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          connection.select_value("SELECT COUNT(*) FROM information_schema.INNODB_TRX WHERE trx_state = 'LOCK WAIT'")
        end
      end
      return if waiting.to_i.positive?

      flunk "the request finished without waiting: #{thread.value.inspect}" unless thread.alive?
      flunk "the request never came to wait for a lock" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    end
  end

  # The subject's one account with its profile at the username and its six
  # follows.
  def assert_whole_account(sub, username)
    user = User.where(id_sub: sub).sole
    assert_equal username, user.username
    profile = Profile.unscoped.where(sid: username).sole
    assert_equal [username, user.id], [profile.sid, profile.admin_id]
    assert_equal [*DEFAULT_FOLLOWS, profile.id].sort, Follow.where(user_id: user.id).pluck(:profile_id).sort
    user
  end

  def assert_nothing_of(sub)
    assert_not User.exists?(id_sub: sub), "an account was left behind for #{sub}"
  end

  def test_simultaneous_first_sign_ins_create_one_user
    4.times do |round|
      identity = ["race-same-#{round}", "Racer#{round}"]

      results = simultaneously([identity] * 4)

      assert_equal [assert_whole_account(*identity)] * 4, results
    end
  end

  def test_first_sign_in_blocked_behind_the_winner_signs_in_as_the_winners_user
    sub = "race-blocked"
    inserted = Queue.new
    commit = Queue.new
    winner = on_own_connection do
      User.transaction do
        user = User.create!(username: "RacerBlocked", level: User::LEVEL_ACTIVE, id_sub: sub,
                            privacy_consented_at: CONSENTED_AT)
        inserted << true
        commit.pop
        user
      end
    end
    inserted.pop
    loser = on_own_connection { create_member(sub, "RacerBlocked") }
    wait_until_blocked(loser)
    commit << true

    assert_equal winner.join(WAIT)&.value, loser.join(WAIT)&.value
    account = User.where(id_sub: sub).sole
    assert_equal %w[경주자 racer@snu.ac.kr], [account.name, account.email]
    assert_equal 0, Follow.where(user_id: account.id).count
    assert_not Profile.unscoped.exists?(admin_id: account.id)
  ensure
    commit << true
    [winner, loser].compact.each { |thread| thread.join(WAIT) }
  end

  # Runs `work` as a request and, right after that request has asked for an
  # account by its subject for the first time, runs `meanwhile` as another
  # request to its end: the other request commits between the two questions
  # that one decision asks. Answers what the two requests came to.
  def with_a_request_between_the_questions(meanwhile, &work)
    asking = nil
    other = nil
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |event|
      next unless Thread.current.equal?(asking) && other.nil? && event.payload[:sql].include?("`users`.`id_sub` =")

      other = on_own_connection { meanwhile.call }
      other.join(WAIT)
    end
    request = on_own_connection do
      asking = Thread.current
      work.call
    end
    [request.join(WAIT)&.value, other&.value]
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  # A request under the query cache, as the callback of a sign-in decides.
  def test_decision_that_asked_for_the_account_before_it_was_opened_signs_in_to_it
    identity = claims("race-between", "RacerBetween")

    decision, winner = with_a_request_between_the_questions(-> { create_member("race-between", "RacerBetween") }) do
      SnucseId::LoginDecision.call(identity)
    end

    assert_equal assert_whole_account("race-between", "RacerBetween"), winner
    assert_equal [:sign_in, winner, nil], [decision.outcome, decision.user, decision.reason]
  end

  def test_first_sign_in_that_asked_for_the_account_before_it_was_opened_signs_in_as_the_winner
    loser, winner = with_a_request_between_the_questions(-> { create_member("race-window", "RacerWindow") }) do
      create_member("race-window", "RacerWindow")
    end

    assert_equal assert_whole_account("race-window", "RacerWindow"), winner
    assert_equal winner, loser
  end

  def test_first_sign_in_under_a_username_that_another_subject_took_meanwhile_is_refused
    refusal, winner = with_a_request_between_the_questions(-> { create_member("race-first", "RacerShared") }) do
      create_member("race-second", "RacerShared")
    end

    assert_equal assert_whole_account("race-first", "RacerShared"), winner
    assert_kind_of SnucseId::Accounts::Refused, refusal
    assert_equal "taken", refusal.reason
    assert_nothing_of "race-second"
  end

  def test_decision_that_meets_an_account_opened_meanwhile_that_may_not_sign_in_is_barred
    open = lambda do
      user = User.create!(username: "RacerBarred", level: 0, id_sub: "race-barred")
      Profile.create!(sid: "RacerBarred", name: "대문", profile_type: Profile::TYPE_USER, admin_id: user.id,
                      description: "", rendering_mode: 1)
    end

    decision, opened = with_a_request_between_the_questions(open) do
      SnucseId::LoginDecision.call(claims("race-barred", "RacerBarred"))
    end

    assert_kind_of Profile, opened
    assert_equal [:refuse, nil, "barred"], [decision.outcome, decision.user, decision.reason]
  end

  def test_first_sign_in_that_loses_the_profile_address_meanwhile_is_refused
    inserted = Queue.new
    commit = Queue.new
    admin_id = users(:admin).id
    winner = on_own_connection do
      Profile.transaction do
        profile = Profile.create!(sid: "RacerTaken", name: "모임", profile_type: Profile::TYPE_GROUP,
                                  admin_id: admin_id, description: "", rendering_mode: 1)
        inserted << true
        commit.pop
        profile
      end
    end
    inserted.pop
    loser = on_own_connection { create_member("race-address", "racertaken") }
    wait_until_blocked(loser)
    commit << true

    assert_kind_of Profile, winner.join(WAIT)&.value
    refusal = loser.join(WAIT)&.value
    assert_kind_of SnucseId::Accounts::Refused, refusal
    assert_equal "taken", refusal.reason
    assert_nothing_of "race-address"
    assert_equal ["RacerTaken"], Profile.unscoped.where(sid: "racertaken").pluck(:sid)
  ensure
    commit << true
    [winner, loser].compact.each { |thread| thread.join(WAIT) }
  end

  def test_create_member_decides_on_what_is_stored_not_on_what_the_request_read_before
    identity = claims("race-cached", "RacerCached")

    User.cache do
      assert_equal :consent, SnucseId::LoginDecision.call(identity).outcome
      on_own_connection { ReservedWord.create!(word: "racercached") }.join(WAIT)
      assert_equal :consent, SnucseId::LoginDecision.call(identity).outcome, "the query cache was expected to answer"

      error = assert_raises(SnucseId::Accounts::Refused) do
        SnucseId::Accounts.create_member!(identity, consented_at: CONSENTED_AT)
      end
      assert_equal "taken", error.reason
    end
    assert_nothing_of "race-cached"
  end

  def assert_one_account_and_refusals(identities, results)
    created, refused = results.partition { |result| result.is_a?(User) }
    assert_equal 1, created.size, results.inspect
    assert_equal ["taken"] * (identities.size - 1), refused.map { |result| result.try(:reason) }, results.inspect

    winner = identities.find { |sub, _| sub == created.first.id_sub }
    assert_equal created.first, assert_whole_account(*winner)
    (identities - [winner]).each { |sub, _| assert_nothing_of sub }
  end

  def test_simultaneous_first_sign_ins_of_different_subjects_under_one_username_open_one_account
    4.times do |round|
      identities = Array.new(3) { |index| ["race-name-#{round}-#{index}", "RacerName#{round}"] }

      assert_one_account_and_refusals identities, simultaneously(identities)
    end
  end

  # The unique index of this schema holds addresses equal that differ in
  # letter case only.
  def test_simultaneous_first_sign_ins_under_usernames_differing_in_case_open_one_account
    4.times do |round|
      names = ["RacerCase#{round}", "racercase#{round}", "RACERCASE#{round}"]
      identities = names.each_with_index.map { |username, index| ["race-case-#{round}-#{index}", username] }

      assert_one_account_and_refusals identities, simultaneously(identities)
    end
  end

  # The other request's change is not committed yet when the login starts, so
  # the login waits for the row and then writes onto what that request stored.
  def test_login_waits_for_a_request_that_is_writing_the_account_and_keeps_what_it_wrote
    account = create_member("race-sync", "RacerSync")
    account.set_information(is_email_public: true, phone_number: "010-1111-1111", is_phone_number_public: true)
    account.save!
    written = Queue.new
    commit = Queue.new
    other = on_own_connection do
      User.transaction do
        user = User.find(account.id)
        user.set_information(is_email_public: false, phone_number: "010-2222-2222", is_phone_number_public: false)
        user.save!
        written << true
        commit.pop
      end
    end
    written.pop
    login = on_own_connection do
      SnucseId::Accounts.sync_profile_fields!(User.find(account.id), claims("race-sync", "RacerSync").merge("email" => "new@snu.ac.kr"))
    end
    wait_until_blocked(login)
    commit << true
    [other, login].each { |thread| thread.join(WAIT)&.value }

    stored = JSON.parse(account.reload.information)
    assert_equal [{ "email" => "new@snu.ac.kr", "public" => false }], stored["email"]
    assert_equal [{ "phone_number" => "010-2222-2222", "public" => false }], stored["phone_number"]
  ensure
    commit << true
    [other, login].compact.each { |thread| thread.join(WAIT) }
  end
end
