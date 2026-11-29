require "test_helper"
require_relative "cutover_support"

# These runs really commit or really roll back, and what is committed is read
# on a second connection, so the tests run outside the test transaction and
# remove what they create.
class SnucseIdCutoverCommitTest < ActiveSupport::TestCase
  include CutoverSupport
  self.use_transactional_tests = false

  setup do
    remove_probes
    have_profile_index
  end

  teardown do
    remove_probes
    remove_cutover_accounts
    remove_written_files
  end

  def connection
    ActiveRecord::Base.lease_connection
  end

  def remove_probes
    connection.execute("DROP TRIGGER IF EXISTS cutover_probe")
    connection.drop_table(:cutover_probes, if_exists: true)
  end

  # Has the database turn away the statement that meets `condition`, for as
  # long as the block runs.
  def turning_away(event, table, condition)
    connection.execute("CREATE TRIGGER cutover_probe BEFORE #{event} ON #{table} FOR EACH ROW " \
                       "IF #{condition} THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'turned away by the test'; END IF")
    yield
  ensure
    connection.execute("DROP TRIGGER IF EXISTS cutover_probe")
  end

  # What a connection other than the run's reads, which is what is committed.
  def elsewhere(&read)
    Thread.new { ActiveRecord::Base.connection_pool.with_connection { ActiveRecord::Base.uncached(&read) } }.value
  end

  def test_link_that_fails_on_its_last_row_leaves_nothing_changed
    accounts = %w[cutover-1 cutover-2 cutover-3].map { |username| member_account(username) }
    rows = link_rows(*accounts.zip(%w[99990001 99990002 99990003]))
    subjects = -> { elsewhere { User.where(id: accounts.map(&:id)).order(:id).pluck(:id_sub) } }
    before = everything

    sent = statements do
      turning_away("UPDATE", "users", "NEW.id_sub = '99990003'") do
        assert_raises(ActiveRecord::StatementInvalid) { cutover.link!(rows: rows, apply: true) }
      end
    end

    assert_equal 3, sent.count { |sql| sql.start_with?("UPDATE `users`") }
    assert_includes sent, "ROLLBACK"
    assert_not_includes sent, "COMMIT"
    assert_equal before, everything
    assert_equal [nil, nil, nil], subjects.call

    sent = statements { assert_equal 3, cutover.link!(rows: rows, apply: true)[:to_link] }
    assert_equal ["BEGIN", "COMMIT"], [sent.first, sent.last]
    assert_equal 1, sent.count { |sql| sql.start_with?("SELECT") && sql.end_with?("FOR UPDATE") }
    assert_equal %w[99990001 99990002 99990003], subjects.call
    assert_equal [0, 3], cutover.link!(rows: rows, apply: true).values_at(:to_link, :already_linked)
  end

  def test_link_dry_run_commits_nothing_and_locks_nothing
    account = member_account("cutover-1")
    sent = statements { assert_equal 1, cutover.link!(rows: link_rows([account, "99990001"]), apply: false)[:to_link] }

    assert_empty sent.grep_v(/\A(SELECT|SHOW) /)
    assert_empty sent.grep(/FOR UPDATE/)
    assert_nil elsewhere { User.find(account.id).id_sub }
  end

  def test_delete_that_fails_on_its_last_statement_leaves_nothing_changed
    leaver, profile = activated_account("cutover-leaver")
    idle = pending_account("cutover-idle")
    rows = delete_rows(leaver, idle)
    removals = []
    before = everything

    sent = statements do
      turning_away("DELETE", "users", "OLD.id = #{idle.id}") do
        watching($redis, :del, -> { removals << :keys }) do
          watching(Profile.__elasticsearch__.client, :bulk, -> { removals << :index }) do
            assert_raises(ActiveRecord::StatementInvalid) do
              cutover.delete_accounts!(rows: rows, apply: true, activated: [leaver.id])
            end
          end
        end
      end
    end

    assert_equal %w[api_keys follows profiles users], sent.filter_map { |sql| sql[/\ADELETE FROM `(\w+)`/, 1] }
    assert_includes sent, "ROLLBACK"
    assert_empty removals
    assert_equal before, everything
    assert elsewhere { User.exists?(leaver.id) && User.exists?(idle.id) && Profile.unscoped.exists?(profile.id) }
    assert rendering_mode_stored?(leaver)
    assert indexed?(profile)
  end

  def test_delete_removes_keys_and_index_documents_only_after_the_commit
    leaver, profile = activated_account("cutover-leaver")
    committed = -> { elsewhere { !User.exists?(leaver.id) && !Profile.unscoped.exists?(profile.id) } }
    seen = {}
    while_deleting = ->(sql) { seen[:rows_deleted] = committed.call if sql.start_with?("DELETE FROM `users`") }

    counts = nil
    sent = statements(while_deleting) do
      watching($redis, :del, -> { seen[:keys] = committed.call }) do
        watching(Profile.__elasticsearch__.client, :bulk, -> { seen[:index] = committed.call }) do
          counts = cutover.delete_accounts!(rows: delete_rows(leaver), apply: true, activated: [leaver.id])
        end
      end
    end

    assert_includes sent, "COMMIT"
    assert_equal %w[users profiles], sent.filter_map { |sql| sql[/\ASELECT .* FROM `(\w+)` .* FOR UPDATE\z/, 1] }
    assert_equal({ rows_deleted: false, keys: true, index: true }, seen)
    assert_equal [1, 1, 0], counts.values_at(:rendering_mode_keys, :index_documents, :left_behind)
    assert_not rendering_mode_stored?(leaver)
    assert_not indexed?(profile)
  end

  # The view in which a transaction reads rows without locking them is taken
  # at its first such read. The run walks the schema and asks Redis and the
  # index before its transaction, and reads nothing in it before its locks.
  def test_delete_asks_everything_that_needs_no_lock_before_its_transaction
    leaver, = activated_account("cutover-leaver")
    sent = []
    asked = {}
    begun = -> { sent.include?("BEGIN") }

    statements(->(sql) { sent << sql }) do
      watching($redis, :mget, -> { asked[:redis] = begun.call }) do
        watching(Profile.__elasticsearch__.client, :mget, -> { asked[:index] = begun.call }) do
          cutover.delete_accounts!(rows: delete_rows(leaver), apply: true, activated: [leaver.id])
        end
      end
    end

    before, inside = sent.take(sent.index("BEGIN")), sent.drop(sent.index("BEGIN") + 1)
    assert_operator before.grep(/\ASHOW FULL FIELDS/).size, :>=, 20
    assert_match(/\ASELECT .* FROM `users` .* FOR UPDATE\z/, inside[0])
    assert_match(/\ASELECT .* FROM `profiles` .* FOR UPDATE\z/, inside[1])
    assert_equal({ redis: false, index: false }, asked)
  end

  # Has another connection commit a comment written by `account`, once,
  # right after the run in the block has sent a statement for which `moment`
  # answers true. Answers the statements that were sent.
  def with_a_comment_committed_after(account, moment)
    written = []
    write = lambda do |sql|
      next unless written.empty? && moment.call(sql)

      written << elsewhere { insert_row("comments", "writer_id" => account.id) }
    end
    sent = statements(write) { yield }
    assert_equal 1, written.size, "the run sent no such statement"
    sent
  ensure
    written.each { |id| delete_row("comments", id) }
  end

  # Whatever is committed before the run has taken its locks and read on is
  # in the view the run decides in.
  def test_delete_refuses_on_a_row_committed_before_it_holds_its_locks_and_reads_on
    idle = pending_account("cutover-idle")
    locking = ->(table) { ->(sql) { sql.start_with?("SELECT `#{table}`") && sql.end_with?("FOR UPDATE") } }
    moments = {
      "after the schema is walked" => ->(sql) { sql.start_with?("SELECT `profiles`.`id` FROM `profiles` WHERE") },
      "after the transaction began" => ->(sql) { sql == "BEGIN" },
      "after the accounts are locked" => locking.call("users"),
      "after the profiles are locked" => locking.call("profiles")
    }

    moments.each do |name, moment|
      sent = with_a_comment_committed_after(idle, moment) do
        error = assert_raises(cutover::Refused, name) do
          cutover.delete_accounts!(rows: delete_rows(idle), apply: true)
        end
        assert_equal ["row 2: user #{idle.id}: comments.writer_id names it in 1 row(s)"], error.reasons.map(&:to_s), name
      end
      assert_includes sent, "ROLLBACK", name
      assert_empty sent.grep(/\ADELETE FROM `(users|profiles|follows|api_keys)`/), name
      assert elsewhere { User.exists?(idle.id) }, name
    end
  end

  # A request on another connection writes rows for the accounts after the
  # run has decided and before it commits. The run cannot see them in time
  # and tells them once it has committed.
  def test_delete_tells_the_rows_that_another_connection_wrote_before_the_commit
    written = []
    leaver, profile = activated_account("cutover-leaver")
    idle = pending_account("cutover-idle")
    meanwhile = lambda do |sql|
      next unless written.empty? && sql.start_with?("DELETE FROM `api_keys`")

      written.concat(elsewhere do
        [["comments", insert_row("comments", "writer_id" => idle.id)],
         ["votes", insert_row("votes", "voter_id" => leaver.id)],
         ["profile_comments", insert_row("profile_comments", "profile_id" => profile.id)]]
      end)
    end

    error = nil
    sent = statements(meanwhile) do
      error = assert_raises(cutover::Incomplete) do
        cutover.delete_accounts!(rows: delete_rows(leaver, idle), apply: true, activated: [leaver.id])
      end
    end

    assert_equal 3, written.size
    assert_includes sent, "COMMIT"
    assert_equal ["comments.writer_id names the deleted user #{idle.id} in 1 row(s)",
                  "votes.voter_id names the deleted user #{leaver.id} in 1 row(s)",
                  "profile_comments.profile_id names the deleted profile #{profile.id} in 1 row(s)"], error.left
    assert_equal 3, error.counts[:left_behind]
    assert elsewhere { User.where(id: [leaver.id, idle.id]).none? && !Profile.unscoped.exists?(profile.id) }
    assert_not rendering_mode_stored?(leaver)
    assert_not indexed?(profile)
  ensure
    written.each { |table, id| delete_row(table, id) }
  end

  def test_delete_dry_run_commits_nothing_and_removes_nothing
    leaver, profile = activated_account("cutover-leaver")
    removals = []

    sent = statements do
      watching($redis, :del, -> { removals << :keys }) do
        watching(Profile.__elasticsearch__.client, :bulk, -> { removals << :index }) do
          assert_equal 1, cutover.delete_accounts!(rows: delete_rows(leaver), apply: false, activated: [leaver.id])[:accounts]
        end
      end
    end

    assert_empty sent.grep_v(/\A(SELECT|SHOW) /)
    assert_empty sent.grep(/FOR UPDATE/)
    assert_empty removals
    assert elsewhere { User.exists?(leaver.id) && Profile.unscoped.exists?(profile.id) }
    assert rendering_mode_stored?(leaver)
    assert indexed?(profile)
  end

  def test_delete_refuses_a_reference_column_it_does_not_know
    idle = pending_account("cutover-idle")
    connection.create_table(:cutover_probes) { |table| table.integer :owner_id }
    before = everything

    [false, true].each do |apply|
      error = assert_raises(cutover::Refused) { cutover.delete_accounts!(rows: delete_rows(idle), apply: apply) }
      assert_equal ["cutover_probes.owner_id is a reference this run does not know"], error.reasons.map(&:to_s)
    end
    assert_equal before, everything
    assert elsewhere { User.exists?(idle.id) }
  end

  # The run over what a deletion left looks through the same columns, so a
  # column it does not know may hide a row from it as well.
  def test_leftovers_refuses_a_reference_column_it_does_not_know
    gone = pending_account("cutover-gone")
    rows = delete_rows(gone)
    gone.delete
    $redis.set("user:#{gone.id}:rendering_mode", "md")
    connection.create_table(:cutover_probes) { |table| table.integer :owner_id }
    before = everything

    [false, true].each do |apply|
      error = assert_raises(cutover::Refused) { cutover.delete_leftovers!(rows: rows, apply: apply) }
      assert_equal ["cutover_probes.owner_id is a reference this run does not know"], error.reasons.map(&:to_s)
    end
    assert_equal before, everything
    connection.drop_table(:cutover_probes)
    assert_equal 1, cutover.delete_leftovers!(rows: rows, apply: true)[:rendering_mode_keys]
  end

  def test_revoke_commits_in_one_transaction_and_a_second_run_revokes_none
    sent = statements do
      assert_equal({ tokens: 4, to_revoke: 3, usable: 2, usable_after: 0 }, cutover.revoke_all_tokens!(apply: true))
    end

    assert_equal ["BEGIN", "COMMIT"], [sent.first, sent.last]
    assert_equal 1, sent.count { |sql| sql.start_with?("UPDATE `api_keys`") }
    assert_equal [0, 0], elsewhere { [ApiKey.usable.count, ApiKey.where(revoked_at: nil).count] }
    assert_equal({ tokens: 4, to_revoke: 0, usable: 0, usable_after: 0 }, cutover.revoke_all_tokens!(apply: true))
  end

  # InnoDB refreshes INNODB_TRX only once the table has gone unread for 100 ms,
  # so the reads are spaced further apart than that.
  def wait_until_blocked(thread)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 20
    loop do
      sleep 0.2
      waiting = elsewhere do
        ActiveRecord::Base.lease_connection.select_value(
          "SELECT COUNT(*) FROM information_schema.INNODB_TRX WHERE trx_state = 'LOCK WAIT'"
        )
      end
      return if waiting.to_i.positive?

      flunk "the request finished without waiting" unless thread.alive?
      flunk "the request never came to wait for a lock" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    end
  end

  # As in production, most tokens are expired and a few are usable. A
  # sign-in that issues its token while the revocation runs must wait for
  # the commit and then keep its token: were the revocation to take its
  # locks along two paths, the two would wait for each other and the
  # database would end one of them.
  def test_revoke_makes_a_token_issued_meanwhile_wait_and_lets_it_commit
    admin = users(:admin).id
    other = users(:other).id
    ApiKey.insert_all(Array.new(5000) { |n| { user_id: admin, access_token: "cutover-expired-#{n}", expires_at: 1.year.ago } })
    issuing = nil
    seen = {}
    meanwhile = lambda do |sql|
      if issuing.nil? && sql.end_with?("FOR UPDATE")
        issuing = Thread.new do
          Thread.current.report_on_exception = false
          ActiveRecord::Base.connection_pool.with_connection { ApiKey.create!(user_id: other) }
        end
        wait_until_blocked(issuing)
      elsif sql.start_with?("UPDATE `api_keys`")
        seen[:still_waiting_after_the_update] = issuing.alive?
      end
    end

    counts = nil
    sent = statements(meanwhile) { counts = cutover.revoke_all_tokens!(apply: true) }
    issued = issuing.join(20)&.value

    assert_includes sent, "COMMIT"
    assert_equal({ still_waiting_after_the_update: true }, seen)
    assert_equal({ tokens: 5004, to_revoke: 5003, usable: 2, usable_after: 0 }, counts)
    assert_kind_of ApiKey, issued
    assert_equal [true, [issued.id]], elsewhere { [ApiKey.find(issued.id).usable?, ApiKey.usable.ids] }
  ensure
    ApiKey.where("access_token LIKE ?", "cutover-expired-%").delete_all
    ApiKey.where(id: issued.id).delete_all if issued.is_a?(ApiKey)
  end
end
