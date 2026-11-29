require "test_helper"

# Each thread holds a connection of its own and really commits, so this runs
# outside the test transaction and puts back what it changes.
class Api::V1::UsersUpdateConcurrencyTest < ActionDispatch::IntegrationTest
  self.use_transactional_tests = false

  WAIT = 20

  teardown do
    User.where(id: users(:admin).id).update_all(information: nil, birthday: nil, name: "관리자")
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

      flunk "the update finished without waiting: #{thread.value.inspect}" unless thread.alive?
      flunk "the update never came to wait for the lock" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    end
  end

  def test_update_waits_for_a_sign_in_and_keeps_what_it_wrote
    holding = Queue.new
    release = Queue.new
    admin = users(:admin)
    admin.set_identity_information(bs_number: "2019-00001", email: "old@snu.ac.kr")
    admin.set_information(is_email_public: false)
    admin.save!
    claims = { "student_id" => "2020-10001", "email" => "new@snu.ac.kr", "name" => "새이름" }
    headers = { "Authorization" => "Token token=\"#{api_keys(:admin_key).access_token}\"" }
    # The threads must not be the ones to autoload what the request and the sign-in use.
    SnucseId::Accounts
    get "/api/v1/users/me", headers: headers
    assert_response :success

    sign_in = Thread.new do
      Thread.current.report_on_exception = false
      ActiveRecord::Base.connection_pool.with_connection do
        User.transaction do
          User.lock.find(admin.id)
          holding << :held
          release.pop
          SnucseId::Accounts.sync_profile_fields!(User.find(admin.id), claims)
        end
      end
    end
    assert_equal :held, holding.pop(timeout: WAIT), "the sign-in never took the lock"

    update = Thread.new do
      Thread.current.report_on_exception = false
      ActiveRecord::Base.connection_pool.with_connection do
        session = open_session
        session.put "/api/v1/users/update", params: { isEmailPublic: true, phoneNumber: "010-1111-2222" }, headers: headers
        session.response.status
      end
    end
    wait_until_blocked(update)
    release << :go

    assert sign_in.join(WAIT), "the sign-in did not finish"
    assert update.join(WAIT), "the update did not finish"
    sign_in.value
    assert_equal 200, update.value
    information = JSON.parse(admin.reload.information)
    assert_equal "2020-10001", information["bs_number"]
    assert_equal [{ "email" => "new@snu.ac.kr", "public" => true }], information["email"]
    assert_equal "010-1111-2222", information["phone_number"].first["phone_number"]
    assert_equal "새이름", admin.name
  ensure
    release << :go
    [sign_in, update].compact.each { |thread| thread.join(WAIT) }
  end
end
