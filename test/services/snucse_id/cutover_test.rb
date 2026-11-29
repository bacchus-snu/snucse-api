require "test_helper"
require_relative "cutover_support"

class SnucseIdCutoverTest < ActiveSupport::TestCase
  include CutoverSupport

  # What each column of the schema whose name ends in _id names, written here
  # from the schema and apart from the run's own list, so that a column the
  # run forgets fails a test. Every column in none of these names a user.
  NAMES_NEITHER = %w[article_id tag_id related_tag_id attachment_id survey_id parent_comment_id].freeze
  NAMES_A_PROFILE = %w[profile_id].freeze
  NAMES_BY_TYPE = %w[target_id].freeze
  OWN_ROWS = [%w[api_keys user_id], %w[follows user_id]].freeze
  ADMINISTERS = %w[profiles admin_id].freeze

  setup { have_profile_index }
  teardown { remove_written_files }

  def link(rows, apply: false)
    cutover.link!(rows: rows, apply: apply)
  end

  def delete(rows, apply: false, activated: [])
    cutover.delete_accounts!(rows: rows, apply: apply, activated: activated)
  end

  def columns_naming_a_user
    reference_columns.reject do |table, column|
      (NAMES_NEITHER + NAMES_A_PROFILE + NAMES_BY_TYPE).include?(column) || OWN_ROWS.include?([table, column]) ||
        [table, column] == ADMINISTERS
    end
  end

  def columns_naming_a_profile
    reference_columns.select { |_, column| NAMES_A_PROFILE.include?(column) }
  end

  def tables_naming_by_type
    reference_columns.select { |_, column| NAMES_BY_TYPE.include?(column) }.map(&:first)
  end

  def failing(receiver, name, error)
    receiver.define_singleton_method(name) { |*, **| raise error }
    yield
  ensure
    receiver.singleton_class.send(:remove_method, name)
  end

  # --- link ---

  def test_link_dry_run_writes_nothing
    one = member_account("first")
    two = member_account("second")
    counts = nil
    assert_nothing_written { counts = link(link_rows([one, "9001"], [two, "9002"])) }
    assert_equal({ rows: 2, to_link: 2, already_linked: 0, refused: 0, linked_before: 0, linked_after: 2 }, counts)
  end

  def test_link_applies
    one = member_account("first")
    two = member_account("second")
    counts = link(link_rows([one, "9001"], [two, "9002"]), apply: true)

    assert_equal({ rows: 2, to_link: 2, already_linked: 0, refused: 0, linked_before: 0, linked_after: 2 }, counts)
    assert_equal %w[9001 9002], [one, two].map { |user| user.reload.id_sub }
    assert_nil users(:admin).reload.id_sub
    assert_nil users(:other).reload.id_sub
    [[one, "9001"], [two, "9002"]].each do |user, sub|
      decision = SnucseId::LoginDecision.call({ "sub" => sub })
      assert_equal [:sign_in, user], [decision.outcome, decision.user]
    end
  end

  def test_link_dry_run_and_apply_count_the_same
    linked = member_account("linked", sub: "9000")
    one = member_account("first")
    rows = link_rows([linked, "9000"], [one, "9001"])

    dry = link(rows)
    assert_equal({ rows: 2, to_link: 1, already_linked: 1, refused: 0, linked_before: 1, linked_after: 2 }, dry)
    assert_equal dry, link(rows, apply: true)
  end

  def test_link_changes_the_subject_and_nothing_else
    one = member_account("first")
    one.update!(information: '{"bs_number":"2016-12345"}', signature: "서명")
    before = everything
    travel_to(Time.zone.local(2026, 11, 29, 3, 0, 0)) { link(link_rows([one, "9001"]), apply: true) }
    after = everything

    assert_equal before.except(:database), after.except(:database)
    assert_equal before[:database].except("users"), after[:database].except("users")
    changed = User.find(one.id).attributes.reject { |name, value| one.attributes[name] == value }
    assert_equal({ "id_sub" => "9001", "updated_at" => Time.zone.local(2026, 11, 29, 3, 0, 0) }, changed)
    assert_equal before[:database]["users"].size, after[:database]["users"].size
    assert_equal 1, (after[:database]["users"] - before[:database]["users"]).size
  end

  def test_link_refuses_repeated_sub
    one = member_account("first")
    two = member_account("second")
    three = member_account("third")
    rows = link_rows([one, "9001"], [two, "9001"], [three, "9003"])

    [false, true].each do |apply|
      assert_nothing_written do
        error = assert_refused("row 2: user #{one.id}: the subject is also in row 3",
                               "row 3: user #{two.id}: the subject is also in row 2") { link(rows, apply: apply) }
        assert_equal 2, error.reasons.size
        assert_equal({ rows: 3, to_link: 1, already_linked: 0, refused: 2 }, error.counts)
      end
    end
  end

  def test_link_refuses_repeated_user
    one = member_account("first")
    rows = link_rows([one, "9001"], [one, "9002"])

    [false, true].each do |apply|
      assert_nothing_written do
        error = assert_refused("row 2: user #{one.id}: the user is also in row 3",
                               "row 3: user #{one.id}: the user is also in row 2") { link(rows, apply: apply) }
        assert_equal({ rows: 2, to_link: 0, already_linked: 0, refused: 2 }, error.counts)
      end
    end
  end

  def test_link_counts_an_account_already_linked_to_the_subject
    one = member_account("first")
    two = member_account("second")
    rows = link_rows([one, "9001"], [two, "9002"])
    link(rows.first(1), apply: true)

    assert_equal({ rows: 2, to_link: 1, already_linked: 1, refused: 0, linked_before: 1, linked_after: 2 }, link(rows))
    link(rows, apply: true)
    again = nil
    assert_nothing_written { again = link(rows, apply: true) }
    assert_equal({ rows: 2, to_link: 0, already_linked: 2, refused: 0, linked_before: 2, linked_after: 2 }, again)
  end

  def test_link_refuses_an_account_linked_to_another_subject
    one = member_account("first", sub: "8000")
    two = member_account("second")

    [false, true].each do |apply|
      assert_nothing_written do
        error = assert_refused("row 2: user #{one.id}: the account is linked to another subject") do
          link(link_rows([one, "9001"], [two, "9002"]), apply: apply)
        end
        assert_equal({ rows: 2, to_link: 1, already_linked: 0, refused: 1 }, error.counts)
      end
    end
  end

  def test_link_refuses_a_subject_that_another_account_holds
    holder = member_account("holder", sub: "9001")
    one = member_account("first")

    [false, true].each do |apply|
      assert_nothing_written do
        assert_refused("row 2: user #{one.id}: the subject is linked to user #{holder.id}") do
          link(link_rows([one, "9001"]), apply: apply)
        end
      end
    end
  end

  # A collation may hold full-width digits equal to plain ones, or disregard
  # a trailing space; the stored subject is one that the column's collation
  # holds equal to the plain subject, so the unique index would turn the
  # plain subject away.
  def test_link_refuses_a_subject_the_database_holds_equal_to_one_stored
    holder = member_account("holder")
    held = ["９００１", "9001 "].find do |sub|
      holder.update_columns(id_sub: sub)
      User.exists?(id_sub: "9001")
    end
    assert held, "the collation holds no spelling of the subject equal to it"
    one = member_account("first")

    assert_nothing_written do
      error = assert_refused("user #{holder.id}: holds a subject that the database compares equal to one of the rows") do
        link(link_rows([one, "9001"]), apply: true)
      end
      assert_equal 1, error.reasons.size
    end
  end

  def test_link_refuses_a_user_that_does_not_exist
    one = member_account("first")
    gone = member_account("gone")
    rows = link_rows([one, "9001"], [gone, "9002"])
    gone.destroy!

    assert_nothing_written do
      error = assert_refused("row 3: user #{gone.id}: no such user") { link(rows, apply: true) }
      assert_equal({ rows: 2, to_link: 1, already_linked: 0, refused: 1 }, error.counts)
    end
  end

  def test_link_refuses_a_username_that_is_not_the_stored_one_byte_for_byte
    one = member_account("Renée")
    ["renée", "RENÉE", "Rene\u0301e", "Renée ", " Renée", "Renee", "Renée\n", "", nil, :Renée].each do |username|
      rows = [{ row: 2, snucse_user_id: one.id, username: username, sub: "9001" }]
      assert_nothing_written(username.inspect) do
        error = assert_raises(cutover::Refused, username.inspect) { link(rows, apply: true) }
        expected = username.is_a?(String) && username != "" ? "the username of the row is not the stored one" : "the username is missing"
        assert_equal ["row 2: user #{one.id}: #{expected}"], error.reasons.map(&:to_s), username.inspect
      end
    end
    assert_equal 1, link([{ row: 2, snucse_user_id: one.id, username: "Renée", sub: "9001" }])[:to_link]
  end

  def test_link_refuses_a_subject_that_is_not_a_decimal_number
    one = member_account("first")
    ["9001 ", " 9001", "9001\n", "90 01", "abc", "9001a", "", "09001", "0", "９００１", "9001.0", "-1", "+1", "1e3",
     nil, 9001, "1" * 256].each do |sub|
      assert_nothing_written(sub.inspect) do
        error = assert_raises(cutover::Refused, sub.inspect) { link(link_rows([one, sub]), apply: true) }
        assert_equal ["row 2: user #{one.id}: the subject is not the decimal form of a positive whole number"],
                     error.reasons.map(&:to_s), sub.inspect
      end
    end
    assert_equal 1, link(link_rows([one, "1" * 255]))[:to_link]
  end

  def test_link_refuses_a_user_id_that_is_none
    one = member_account("first")
    ["12a", "", " 5", "5 ", "0", "05", "-3", "1.0", 0, -1, 2**40, (2**40).to_s, nil, 1.5, [one.id]].each do |id|
      rows = [{ row: 2, snucse_user_id: id, username: "first", sub: "9001" }]
      assert_nothing_written(id.inspect) do
        error = assert_raises(cutover::Refused, id.inspect) { link(rows, apply: true) }
        assert_equal ["row 2: the user id is not a positive whole number"], error.reasons.map(&:to_s), id.inspect
      end
    end
  end

  def test_link_takes_a_user_id_written_as_text
    one = member_account("first")
    link([{ row: 2, snucse_user_id: one.id.to_s, username: "first", sub: "9001" }], apply: true)
    assert_equal "9001", one.reload.id_sub
  end

  def test_link_refuses_an_account_whose_level_may_not_sign_in
    pending = pending_account("pending")
    odd = member_account("odd")
    odd.update_columns(level: nil)

    assert_nothing_written do
      assert_refused("row 2: user #{pending.id}: the account's level may not sign in",
                     "row 3: user #{odd.id}: the account's level may not sign in") do
        link(link_rows([pending, "9001"], [odd, "9002"]), apply: true)
      end
    end
  end

  def test_link_lists_every_reason_and_writes_nothing
    good = member_account("good")
    renamed = member_account("renamed")
    linked = member_account("linked", sub: "8000")
    rows = link_rows([good, "9001"], [renamed, "9002"], [linked, "9003"], [good, "9001"])
    rows[1][:username] = "another"
    rows << { row: 6, snucse_user_id: "x", username: "nobody", sub: "12 " }

    assert_nothing_written do
      error = assert_raises(cutover::Refused) { link(rows, apply: true) }
      assert_equal [
        "row 2: user #{good.id}: the user is also in row 5",
        "row 2: user #{good.id}: the subject is also in row 5",
        "row 3: user #{renamed.id}: the username of the row is not the stored one",
        "row 4: user #{linked.id}: the account is linked to another subject",
        "row 5: user #{good.id}: the user is also in row 2",
        "row 5: user #{good.id}: the subject is also in row 2",
        "row 6: the user id is not a positive whole number",
        "row 6: the subject is not the decimal form of a positive whole number"
      ], error.reasons.map(&:to_s)
      assert_equal({ rows: 5, to_link: 0, already_linked: 0, refused: 5 }, error.counts)
    end
  end

  def test_link_decides_on_every_row_before_it_writes_any
    accounts = %w[first second third].map { |username| member_account(username) }
    rows = link_rows(*accounts.zip(%w[9001 9002 9003]))
    rows.last[:username] = "Third"

    sent = statements { assert_raises(cutover::Refused) { link(rows, apply: true) } }
    assert_empty sent.grep(/\A(UPDATE|INSERT|DELETE) /)
    assert_equal 1, sent.count { |sql| sql.end_with?("FOR UPDATE") }
  end

  def test_link_reasons_repeat_nothing_that_a_row_or_an_account_holds
    one = member_account("Secretname")
    one.update!(name: "비밀이름", information: '{"bs_number":"2016-12345","email":[{"email":"secret@snu.ac.kr"}]}')
    rows = [{ row: 2, snucse_user_id: one.id, username: "Givenname", sub: "77 77" },
            { row: 3, snucse_user_id: "Typedname", username: "Othername", sub: "Subname" }]

    error = assert_raises(cutover::Refused) { link(rows) }
    printed = [error.message, *error.reasons.map(&:to_s)].join("\n")
    ["Secretname", "비밀이름", "2016-12345", "secret@snu.ac.kr", "Givenname", "77 77", "Typedname", "Othername",
     "Subname"].each { |held| assert_not_includes printed, held }
  end

  def test_link_numbers_rows_from_one_when_they_carry_no_number
    one = member_account("first")
    rows = [{ snucse_user_id: one.id, username: "first", sub: "9001" }, { snucse_user_id: one.id, username: "first", sub: "9002" }]
    assert_refused("row 1: user #{one.id}: the user is also in row 2") { link(rows) }
  end

  def test_link_applies_only_when_told_true
    one = member_account("first")
    ["true", "false", nil, 1, 0, :true, "yes"].each do |word|
      assert_nothing_written(word.inspect) do
        assert_raises(ArgumentError, word.inspect) { link(link_rows([one, "9001"]), apply: word) }
      end
    end
  end

  def test_link_does_not_apply_inside_a_transaction_of_the_caller
    one = member_account("first")
    assert_nothing_written do
      User.transaction do
        assert_raises(ArgumentError) { link(link_rows([one, "9001"]), apply: true) }
        assert_equal 1, link(link_rows([one, "9001"]))[:to_link]
      end
    end
  end

  def test_link_of_no_rows_does_nothing
    assert_nothing_written do
      assert_equal({ rows: 0, to_link: 0, already_linked: 0, refused: 0, linked_before: 0, linked_after: 0 },
                   link([], apply: true))
    end
  end

  # Runs the block and has `write` called once, after the link in it has
  # decided and before it writes: the last thing a link asks before it
  # writes is how many accounts are linked.
  def writing_after_the_link_decided(write)
    written = false
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |event|
      next if written || !event.payload[:sql].start_with?("SELECT COUNT(*) FROM `users` WHERE `users`.`id_sub` IS NOT NULL")

      written = true
      write.call
    end
    yield
    assert written, "the link did not come to count the linked accounts"
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  def test_link_is_rolled_back_when_an_account_takes_a_subject_before_it_is_written
    one = member_account("first")
    two = member_account("second")
    rows = link_rows([one, "9001"], [two, "9002"])

    assert_nothing_written do
      writing_after_the_link_decided(-> { User.where(id: two.id).update_all(id_sub: "8000") }) do
        error = assert_raises(cutover::Refused) { link(rows, apply: true) }
        assert_equal ["row 3: user #{two.id}: the account changed while the run was writing"], error.reasons.map(&:to_s)
      end
    end
  end

  def test_link_is_rolled_back_when_what_is_stored_afterwards_is_not_what_it_decided
    one = member_account("first")

    assert_nothing_written do
      writing_after_the_link_decided(-> { users(:other).update_columns(id_sub: "8000") }) do
        error = assert_raises(cutover::Refused) { link(link_rows([one, "9001"]), apply: true) }
        assert_equal ["what is stored after writing is not what the rows say"], error.reasons.map(&:to_s)
      end
    end
  end

  # --- delete ---

  def test_delete_removes_own_profile_follows_and_keys
    leaver, profile = activated_account("leaver")
    ApiKey.create!(user_id: leaver.id).revoke!
    idle = pending_account("idle")
    stayer, stayer_profile = activated_account("stayer")
    assert indexed?(profile)
    assert rendering_mode_stored?(leaver)

    counts = delete(delete_rows(leaver, idle), apply: true, activated: [leaver.id])

    assert_equal({ rows: 2, refused: 0, accounts: 2, activated: 1,
                   deleted: { "users" => 2, "profiles" => 1, "follows" => 2, "api_keys" => 2 },
                   profile_ids: [profile.id], rendering_mode_keys: 1, index_documents: 1, left_behind: 0 }, counts)
    assert_empty User.where(id: [leaver.id, idle.id])
    assert_not Profile.unscoped.exists?(profile.id)
    assert_empty Follow.where(user_id: leaver.id)
    assert_empty Follow.where(profile_id: profile.id)
    assert_empty ApiKey.where(user_id: leaver.id)
    assert_not rendering_mode_stored?(leaver)
    assert_not indexed?(profile)

    assert User.exists?(stayer.id)
    assert Profile.unscoped.exists?(stayer_profile.id)
    assert_equal 2, Follow.where(user_id: stayer.id).count
    assert_equal 1, ApiKey.where(user_id: stayer.id).count
    assert rendering_mode_stored?(stayer)
    assert indexed?(stayer_profile)
    assert Profile.unscoped.exists?(profiles(:_16).id)
    assert_equal 2, User.where(id: [users(:admin).id, users(:other).id]).count
  end

  def test_delete_changes_nothing_but_what_it_counts
    leaver, profile = activated_account("leaver")
    idle = pending_account("idle")
    activated_account("stayer")
    before = everything
    delete(delete_rows(leaver, idle), apply: true, activated: [leaver.id])
    after = everything

    assert_equal ["user:#{leaver.id}:rendering_mode"], before[:keys].keys - after[:keys].keys
    assert_equal [profile.id.to_s], before[:index] - after[:index]
    assert_empty after[:keys].keys - before[:keys].keys
    assert_empty after[:index] - before[:index]
    gone = before[:database].to_h { |table, rows| [table, (rows - after[:database][table]).size] }.reject { |_, n| n.zero? }
    assert_equal({ "users" => 2, "profiles" => 1, "follows" => 2, "api_keys" => 1 }, gone)
    after[:database].each { |table, rows| assert_empty rows - before[:database][table], table }
  end

  def test_delete_dry_run_writes_nothing_and_counts_the_same
    leaver, profile = activated_account("leaver")
    idle = pending_account("idle")
    rows = delete_rows(leaver, idle)

    dry = nil
    assert_nothing_written { dry = delete(rows, activated: [leaver.id]) }
    assert_equal({ rows: 2, refused: 0, accounts: 2, activated: 1,
                   deleted: { "users" => 2, "profiles" => 1, "follows" => 2, "api_keys" => 1 },
                   profile_ids: [profile.id], rendering_mode_keys: 1, index_documents: 1, left_behind: nil }, dry)
    assert_equal dry.merge(left_behind: 0), delete(rows, apply: true, activated: [leaver.id])
  end

  def test_delete_of_accounts_that_were_never_activated
    idle = %w[idle1 idle2 idle3].map { |username| pending_account(username) }
    counts = delete(delete_rows(*idle), apply: true)

    assert_equal({ rows: 3, refused: 0, accounts: 3, activated: 0,
                   deleted: { "users" => 3, "profiles" => 0, "follows" => 0, "api_keys" => 0 },
                   profile_ids: [], rendering_mode_keys: 0, index_documents: 0, left_behind: 0 }, counts)
    assert_empty User.where(id: idle.map(&:id))
  end

  def test_delete_refuses_when_someone_else_references_the_account
    idle = pending_account("idle")
    rows = delete_rows(pending_account("other-idle"), idle)
    assert_operator columns_naming_a_user.size, :>=, 17

    columns_naming_a_user.each do |table, column|
      id = insert_row(table, column => idle.id)
      [false, true].each do |apply|
        assert_nothing_written("#{table}.#{column}") do
          error = assert_raises(cutover::Refused, "#{table}.#{column}") { delete(rows, apply: apply) }
          assert_equal ["row 3: user #{idle.id}: #{table}.#{column} names it in 1 row(s)"], error.reasons.map(&:to_s)
          assert_equal({ rows: 2, refused: 1 }, error.counts)
        end
      end
      delete_row(table, id)
    end
    assert_equal 2, delete(rows)[:accounts]
  end

  def test_delete_refuses_when_a_row_names_the_account_by_type_and_id
    idle = pending_account("idle")
    rows = delete_rows(idle)
    assert_equal %w[activities legacy_objects], tables_naming_by_type.sort

    tables_naming_by_type.each do |table|
      id = insert_row(table, "target_type" => "User", "target_id" => idle.id)
      assert_nothing_written(table) do
        error = assert_raises(cutover::Refused, table) { delete(rows, apply: true) }
        assert_equal ["row 2: user #{idle.id}: #{table}.target_id names it in 1 row(s)"], error.reasons.map(&:to_s)
      end
      delete_row(table, id)
    end
  end

  def test_delete_refuses_when_someone_else_references_the_profile
    leaver, profile = activated_account("leaver")
    rows = delete_rows(leaver)
    assert_equal %w[activities articles_profiles follows profile_comments profile_tags], columns_naming_a_profile.map(&:first).sort

    columns_naming_a_profile.each do |table, column|
      values = { column => profile.id }
      values["user_id"] = users(:other).id if table == "follows"
      id = insert_row(table, values)
      [false, true].each do |apply|
        assert_nothing_written("#{table}.#{column}") do
          error = assert_raises(cutover::Refused, "#{table}.#{column}") { delete(rows, apply: apply, activated: [leaver.id]) }
          assert_equal ["row 2: user #{leaver.id}: #{table}.#{column} names its profile #{profile.id} in 1 row(s)"],
                       error.reasons.map(&:to_s)
        end
      end
      delete_row(table, id)
    end

    tables_naming_by_type.each do |table|
      id = insert_row(table, "target_type" => "Profile", "target_id" => profile.id)
      assert_nothing_written(table) do
        error = assert_raises(cutover::Refused, table) { delete(rows, apply: true, activated: [leaver.id]) }
        assert_equal ["row 2: user #{leaver.id}: #{table}.target_id names its profile #{profile.id} in 1 row(s)"],
                     error.reasons.map(&:to_s)
      end
      delete_row(table, id)
    end
  end

  def test_delete_refuses_a_follow_of_the_profile_that_has_no_follower
    leaver, profile = activated_account("leaver")
    insert_row("follows", "profile_id" => profile.id)

    assert_nothing_written do
      assert_refused("row 2: user #{leaver.id}: follows.profile_id names its profile #{profile.id} in 1 row(s)") do
        delete(delete_rows(leaver), apply: true, activated: [leaver.id])
      end
    end
  end

  def test_delete_is_not_stopped_by_a_row_that_names_something_else_by_the_same_number
    leaver, profile = activated_account("leaver")
    idle = pending_account("idle")
    reference_columns.select { |_, column| NAMES_NEITHER.include?(column) }.each do |table, column|
      insert_row(table, column => leaver.id)
      insert_row(table, column => idle.id)
      insert_row(table, column => profile.id)
    end
    tables_naming_by_type.each do |table|
      [leaver.id, idle.id, profile.id].each { |id| insert_row(table, "target_type" => "Article", "target_id" => id) }
      insert_row(table, "target_type" => "Profile", "target_id" => leaver.id)
      insert_row(table, "target_type" => "User", "target_id" => profile.id)
    end
    columns_naming_a_profile.each do |table, column|
      insert_row(table, { column => leaver.id }.merge(table == "follows" ? { "user_id" => 0 } : {}))
    end
    columns_naming_a_user.each { |table, column| insert_row(table, column => profile.id) }
    assert_not_equal leaver.id, profile.id

    counts = delete(delete_rows(leaver, idle), apply: true, activated: [leaver.id])
    assert_equal({ "users" => 2, "profiles" => 1, "follows" => 2, "api_keys" => 1 }, counts[:deleted])
  end

  def test_delete_knows_every_reference_column_of_the_schema
    known = cutover::Deletion::KNOWN
    assert_equal reference_columns.sort, known.sort
    assert_equal known.uniq, known
    naming = cutover::Deletion::CHECKED
    expected = columns_naming_a_user + columns_naming_a_profile + [ADMINISTERS] +
               tables_naming_by_type.map { |table| [table, "target_id"] }
    assert_equal expected.sort, naming.sort
  end

  def test_delete_refuses_an_account_that_administers_another_profile
    idle = pending_account("idle")
    board = Profile.create!(sid: "board", name: "모임", profile_type: Profile::TYPE_GROUP, admin_id: idle.id,
                            description: "", rendering_mode: 1)
    namesake = pending_account("namesake")
    group = Profile.create!(sid: "namesake", name: "모임", profile_type: Profile::TYPE_GROUP, admin_id: namesake.id,
                            description: "", rendering_mode: 1)

    [false, true].each do |apply|
      assert_nothing_written do
        error = assert_raises(cutover::Refused) { delete(delete_rows(idle, namesake), apply: apply) }
        assert_equal ["row 2: user #{idle.id}: it administers profile #{board.id}, which is not its personal profile",
                      "row 3: user #{namesake.id}: it administers profile #{group.id}, which is not its personal profile"],
                     error.reasons.map(&:to_s)
      end
    end
  end

  def test_delete_refuses_when_another_account_administers_the_personal_profile
    leaver, profile = activated_account("leaver")
    profile.update!(admin_id: users(:other).id)

    assert_nothing_written do
      error = assert_raises(cutover::Refused) { delete(delete_rows(leaver), apply: true, activated: [leaver.id]) }
      assert_equal ["row 2: user #{leaver.id}: profile #{profile.id} is the personal profile of its username " \
                    "and another account administers it"], error.reasons.map(&:to_s)
    end
  end

  # A board may bear the username of an account that never signed in, and the
  # profile of another account may differ from it in letter case only.
  def test_delete_leaves_a_profile_that_is_not_the_account_s
    idle = pending_account("Runamu")
    twin, twin_profile = activated_account("runamu")
    boarded = pending_account("boarded")
    board = Profile.create!(sid: "boarded", name: "모임", profile_type: Profile::TYPE_GROUP, admin_id: users(:admin).id,
                            description: "", rendering_mode: 1)

    counts = delete(delete_rows(idle, boarded), apply: true)

    assert_equal({ "users" => 2, "profiles" => 0, "follows" => 0, "api_keys" => 0 }, counts[:deleted])
    assert_equal 0, counts[:index_documents]
    assert User.exists?(twin.id)
    assert Profile.unscoped.exists?(twin_profile.id)
    assert indexed?(twin_profile)
    assert Profile.unscoped.exists?(board.id)
  end

  def test_delete_refuses_an_activated_account_that_is_not_named
    leaver, = activated_account("leaver")
    member = member_account("member")
    associate = member_account("associate")
    associate.update_columns(level: User::LEVEL_ASSOCIATE)
    odd = pending_account("odd")
    odd.update_columns(level: nil)
    idle = pending_account("idle")
    rows = delete_rows(leaver, member, associate, odd, idle)

    [false, true].each do |apply|
      assert_nothing_written do
        error = assert_raises(cutover::Refused) { delete(rows, apply: apply) }
        text = "only an account that was never activated is deleted unless it is named, and this one has"
        assert_equal ["row 2: user #{leaver.id}: #{text} level 2, profiles 1, follows 2, api_keys 1, rendering mode 1",
                      "row 3: user #{member.id}: #{text} level 2",
                      "row 4: user #{associate.id}: #{text} level 1",
                      "row 5: user #{odd.id}: #{text} level nil"], error.reasons.map(&:to_s)
        assert_equal({ rows: 5, refused: 4 }, error.counts)
      end
    end
    assert_equal [5, 4], delete(rows, activated: [leaver, member, associate, odd].map(&:id)).values_at(:accounts, :activated)
  end

  # Whatever an account has of its own shows that someone signed in to it,
  # whatever its level says.
  def test_delete_refuses_an_account_that_has_something_of_its_own_and_is_not_named
    with_profile = pending_account("with-profile")
    profile = Profile.create!(sid: "with-profile", name: "대문", profile_type: Profile::TYPE_USER, admin_id: with_profile.id,
                              description: "", rendering_mode: 1)
    with_follow = pending_account("with-follow")
    Follow.create!(user_id: with_follow.id, profile_id: profiles(:_16).id)
    with_token = pending_account("with-token")
    2.times { ApiKey.create!(user_id: with_token.id) }
    with_mode = pending_account("with-mode")
    with_mode.set_rendering_mode("md")
    idle = pending_account("idle")
    rows = delete_rows(with_profile, with_follow, with_token, with_mode, idle)

    [false, true].each do |apply|
      assert_nothing_written do
        error = assert_raises(cutover::Refused) { delete(rows, apply: apply) }
        text = "only an account that was never activated is deleted unless it is named, and this one has"
        assert_equal ["row 2: user #{with_profile.id}: #{text} profiles 1",
                      "row 3: user #{with_follow.id}: #{text} follows 1",
                      "row 4: user #{with_token.id}: #{text} api_keys 2",
                      "row 5: user #{with_mode.id}: #{text} rendering mode 1"], error.reasons.map(&:to_s)
        assert_equal({ rows: 5, refused: 4 }, error.counts)
      end
    end

    counts = delete(rows, apply: true, activated: [with_profile, with_follow, with_token, with_mode].map(&:id))
    assert_equal({ rows: 5, refused: 0, accounts: 5, activated: 4,
                   deleted: { "users" => 5, "profiles" => 1, "follows" => 1, "api_keys" => 2 },
                   profile_ids: [profile.id], rendering_mode_keys: 1, index_documents: 1, left_behind: 0 }, counts)
    assert_not indexed?(profile)
    assert_not rendering_mode_stored?(with_mode)
  end

  def test_delete_refuses_an_account_named_wrongly
    leaver, = activated_account("leaver")
    idle = pending_account("idle")
    absent = member_account("absent")

    assert_nothing_written do
      error = assert_raises(cutover::Refused) do
        delete(delete_rows(leaver, idle), apply: true, activated: [leaver.id.to_s, idle.id, absent.id, "x7", nil])
      end
      assert_equal ["an account is named by something that is not a user id",
                    "an account is named by something that is not a user id",
                    "the named account #{absent.id} is not one of the rows"], error.reasons.map(&:to_s)
      assert_raises(ArgumentError) { delete(delete_rows(idle), apply: true, activated: idle.id) }
    end
  end

  def test_delete_takes_a_named_account_that_was_never_activated
    idle = pending_account("idle")
    counts = delete(delete_rows(idle), apply: true, activated: [idle.id])
    assert_equal [1, 0], counts.values_at(:accounts, :activated)
    assert_not User.exists?(idle.id)
  end

  def test_delete_refuses_a_linked_account
    linked = pending_account("linked")
    linked.update_columns(id_sub: "9001")
    leaver, = activated_account("leaver")
    leaver.update_columns(id_sub: "9002")

    [false, true].each do |apply|
      assert_nothing_written do
        error = assert_raises(cutover::Refused) { delete(delete_rows(linked, leaver), apply: apply, activated: [leaver.id]) }
        assert_equal ["row 2: user #{linked.id}: the account is linked to a subject",
                      "row 3: user #{leaver.id}: the account is linked to a subject"], error.reasons.map(&:to_s)
      end
    end
  end

  def test_delete_refuses_an_account_that_was_just_linked
    one = member_account("first")
    link(link_rows([one, "9001"]), apply: true)
    assert_refused("row 2: user #{one.id}: the account is linked to a subject") do
      delete(delete_rows(one), apply: true, activated: [one.id])
    end
  end

  def test_delete_refuses_an_account_with_a_profile_image
    idle = pending_account("idle")
    idle.update_columns(profile_image: "face.png")

    assert_nothing_written do
      assert_refused("row 2: user #{idle.id}: the account has a profile image") { delete(delete_rows(idle), apply: true) }
    end
  end

  def test_delete_refuses_rows_that_do_not_name_their_account
    idle = pending_account("idle")
    renamed = pending_account("Renamed")
    gone = pending_account("gone")
    blank = pending_account("blank")
    rows = delete_rows(idle, renamed, gone, idle)
    rows[1][:username] = "renamed"
    rows << { row: 6, snucse_user_id: "12a", username: "someone" } << { row: 7, snucse_user_id: blank.id, username: "" }
    gone.destroy!

    [false, true].each do |apply|
      assert_nothing_written do
        error = assert_raises(cutover::Refused) { delete(rows, apply: apply) }
        assert_equal ["row 2: user #{idle.id}: the user is also in row 5",
                      "row 3: user #{renamed.id}: the username of the row is not the stored one",
                      "row 4: user #{gone.id}: no such user",
                      "row 5: user #{idle.id}: the user is also in row 2",
                      "row 6: the user id is not a positive whole number",
                      "row 7: user #{blank.id}: the username is missing"], error.reasons.map(&:to_s)
        assert_equal({ rows: 6, refused: 6 }, error.counts)
      end
    end
  end

  def test_delete_takes_together_accounts_that_follow_each_other
    one, one_profile = activated_account("one")
    two, two_profile = activated_account("two")
    Follow.create!(user_id: one.id, profile_id: two_profile.id)
    Follow.create!(user_id: two.id, profile_id: one_profile.id)

    assert_refused("row 2: user #{one.id}: follows.profile_id names its profile #{one_profile.id} in 1 row(s)") do
      delete(delete_rows(one), apply: true, activated: [one.id])
    end
    counts = delete(delete_rows(one, two), apply: true, activated: [one.id, two.id])
    assert_equal({ "users" => 2, "profiles" => 2, "follows" => 6, "api_keys" => 2 }, counts[:deleted])
    assert_empty Follow.where(profile_id: [one_profile.id, two_profile.id])
  end

  def test_delete_lists_every_reason_and_writes_nothing
    leaver, profile = activated_account("leaver")
    idle = pending_account("idle")
    writer = pending_account("writer")
    insert_row("comments", "writer_id" => writer.id)
    insert_row("comments", "writer_id" => writer.id)
    insert_row("messages", "receiver_id" => writer.id)
    insert_row("profile_comments", "profile_id" => profile.id, "writer_id" => leaver.id)
    idle.update_columns(id_sub: "9001", profile_image: "face.png")

    assert_nothing_written do
      error = assert_raises(cutover::Refused) { delete(delete_rows(leaver, idle, writer), apply: true, activated: [leaver.id]) }
      assert_equal ["row 2: user #{leaver.id}: profile_comments.writer_id names it in 1 row(s)",
                    "row 2: user #{leaver.id}: profile_comments.profile_id names its profile #{profile.id} in 1 row(s)",
                    "row 3: user #{idle.id}: the account is linked to a subject",
                    "row 3: user #{idle.id}: the account has a profile image",
                    "row 4: user #{writer.id}: comments.writer_id names it in 2 row(s)",
                    "row 4: user #{writer.id}: messages.receiver_id names it in 1 row(s)"], error.reasons.map(&:to_s)
      assert_equal({ rows: 3, refused: 3 }, error.counts)
    end
  end

  def test_delete_decides_on_every_row_before_it_writes_any
    leaver, = activated_account("leaver")
    idle = pending_account("idle")
    writer = pending_account("writer")
    insert_row("votes", "voter_id" => writer.id)
    removals = []
    $redis.define_singleton_method(:del) { |*keys| removals.concat(keys) }
    Profile.__elasticsearch__.client.define_singleton_method(:bulk) { |*, **| removals << :index }

    sent = statements do
      assert_raises(cutover::Refused) { delete(delete_rows(leaver, idle, writer), apply: true, activated: [leaver.id]) }
    end
    assert_empty sent.grep(/\A(UPDATE|INSERT|DELETE) /)
    assert_empty removals
  ensure
    $redis.singleton_class.send(:remove_method, :del)
    Profile.__elasticsearch__.client.singleton_class.send(:remove_method, :bulk)
  end

  def test_delete_reasons_repeat_nothing_that_a_row_or_an_account_holds
    leaver, profile = activated_account("Secretname")
    leaver.update!(name: "비밀이름", information: '{"bs_number":"2016-12345","email":[{"email":"secret@snu.ac.kr"}]}')
    profile.update!(name: "비밀대문", admin_id: users(:other).id)
    rows = [{ row: 2, snucse_user_id: leaver.id, username: "Secretname" },
            { row: 3, snucse_user_id: "Typedname", username: "Othername" },
            { row: 4, snucse_user_id: users(:admin).id, username: "Givenname" }]

    error = assert_raises(cutover::Refused) { delete(rows, activated: ["Membername"]) }
    assert_operator error.reasons.size, :>=, 6
    printed = [error.message, *error.reasons.map(&:to_s)].join("\n")
    %w[Secretname 비밀이름 2016-12345 secret@snu.ac.kr 비밀대문 Typedname Othername Givenname Membername
       관리자].each { |held| assert_not_includes printed, held }
  end

  def test_delete_refuses_when_what_is_kept_outside_the_database_cannot_be_read
    leaver, = activated_account("leaver")
    rows = delete_rows(leaver)

    [false, true].each do |apply|
      assert_nothing_written do
        failing($redis, :mget, Redis::CannotConnectError.new("no route to secret-host")) do
          error = assert_raises(cutover::Refused) { delete(rows, apply: apply, activated: [leaver.id]) }
          assert_equal ["the rendering modes cannot be read (Redis::CannotConnectError)"], error.reasons.map(&:to_s)
        end
        failing(Profile.__elasticsearch__.client, :mget, Faraday::ConnectionFailed.new("no route to secret-host")) do
          error = assert_raises(cutover::Refused) { delete(rows, apply: apply, activated: [leaver.id]) }
          assert_equal ["the profile index cannot be read (Faraday::ConnectionFailed)"], error.reasons.map(&:to_s)
        end
      end
    end
  end

  def test_delete_refuses_when_the_profile_index_does_not_exist
    leaver, = activated_account("leaver")
    idle = pending_account("idle")
    Profile.__elasticsearch__.delete_index!

    error = assert_raises(cutover::Refused) { delete(delete_rows(leaver, idle), apply: true, activated: [leaver.id]) }
    assert_equal ["the profile index cannot be read (index_not_found_exception)"], error.reasons.map(&:to_s)
    assert User.exists?(leaver.id)
    assert_equal 1, delete(delete_rows(idle), apply: true)[:accounts]
  ensure
    reset_search_index(Profile)
  end

  # The index answers for each profile by itself; an answer that fails for
  # one of them, as when its shard is away, is no answer for the run.
  def test_delete_refuses_when_the_index_cannot_answer_for_one_of_the_profiles
    one, one_profile = activated_account("one")
    two, two_profile = activated_account("two")
    answer = { "docs" => [{ "_id" => one_profile.id.to_s, "found" => true },
                          { "_id" => two_profile.id.to_s, "error" => { "type" => "no_shard_available_action_exception" } }] }
    Profile.__elasticsearch__.client.define_singleton_method(:mget) { |*, **| answer }

    [false, true].each do |apply|
      error = assert_raises(cutover::Refused) { delete(delete_rows(one, two), apply: apply, activated: [one.id, two.id]) }
      assert_equal ["the profile index cannot be read (no_shard_available_action_exception)"], error.reasons.map(&:to_s)
    end
    assert_equal 2, User.where(id: [one.id, two.id]).count
  ensure
    Profile.__elasticsearch__.client.singleton_class.send(:remove_method, :mget)
  end

  def test_delete_tells_what_it_could_not_remove_after_the_commit
    leaver, profile = activated_account("leaver")
    idle = pending_account("idle")
    rows = delete_rows(leaver, idle)

    error = failing($redis, :del, Redis::CannotConnectError.new("no route to secret-host")) do
      assert_raises(cutover::Incomplete) { delete(rows, apply: true, activated: [leaver.id]) }
    end

    assert_equal ["Redis keys (Redis::CannotConnectError): user:#{leaver.id}:rendering_mode user:#{idle.id}:rendering_mode"],
                 error.left
    assert_equal({ rows: 2, refused: 0, accounts: 2, activated: 1,
                   deleted: { "users" => 2, "profiles" => 1, "follows" => 2, "api_keys" => 1 },
                   profile_ids: [profile.id], rendering_mode_keys: 0, index_documents: 1, left_behind: 0 }, error.counts)
    assert_empty User.where(id: [leaver.id, idle.id])
    assert_not indexed?(profile)
    assert rendering_mode_stored?(leaver)
  end

  def test_delete_tells_which_index_documents_it_could_not_remove_after_the_commit
    leaver, profile = activated_account("leaver")

    error = failing(Profile.__elasticsearch__.client, :bulk, Faraday::ConnectionFailed.new("no route to secret-host")) do
      assert_raises(cutover::Incomplete) { delete(delete_rows(leaver), apply: true, activated: [leaver.id]) }
    end

    assert_equal ["profile index documents (Faraday::ConnectionFailed): #{profile.id}"], error.left
    assert_equal [1, 0, 0], error.counts.values_at(:rendering_mode_keys, :index_documents, :left_behind)
    assert_not User.exists?(leaver.id)
    assert_not rendering_mode_stored?(leaver)
    assert indexed?(profile)
  end

  def test_delete_tells_the_rows_that_came_to_name_what_it_deleted
    leaver, profile = activated_account("leaver")
    idle = pending_account("idle")
    before_commit = [
      ["profiles", { "admin_id" => idle.id, "sid" => "idle", "profile_type" => Profile::TYPE_USER }],
      ["comments", { "writer_id" => leaver.id }], ["comments", { "writer_id" => leaver.id }],
      ["comments", { "writer_id" => leaver.id }],
      ["activities", { "actor_id" => leaver.id, "target_type" => "User", "target_id" => leaver.id }],
      ["profile_comments", { "profile_id" => profile.id, "writer_id" => users(:other).id }],
      ["legacy_objects", { "target_type" => "Profile", "target_id" => profile.id }],
      ["legacy_objects", { "target_type" => "Article", "target_id" => profile.id }],
      ["comments", { "writer_id" => users(:other).id, "article_id" => leaver.id }]
    ]
    # A row of a table that the run deletes from can only outlast it when it is written after the run deleted.
    after_commit = [
      ["follows", { "user_id" => idle.id, "profile_id" => profile.id }],
      ["follows", { "user_id" => idle.id, "profile_id" => profiles(:_16).id }],
      ["api_keys", { "user_id" => idle.id, "access_token" => "written-meanwhile" }]
    ]

    error = nil
    writing_meanwhile(before_commit: before_commit, after_commit: after_commit) do
      error = assert_raises(cutover::Incomplete) do
        delete(delete_rows(leaver, idle), apply: true, activated: [leaver.id])
      end
    end

    assert_equal ["activities.actor_id names the deleted user #{leaver.id} in 1 row(s)",
                  "comments.writer_id names the deleted user #{leaver.id} in 3 row(s)",
                  "api_keys.user_id names the deleted user #{idle.id} in 1 row(s)",
                  "follows.user_id names the deleted user #{idle.id} in 2 row(s)",
                  "profiles.admin_id names the deleted user #{idle.id} in 1 row(s)",
                  "activities.target_id names the deleted user #{leaver.id} in 1 row(s)",
                  "follows.profile_id names the deleted profile #{profile.id} in 1 row(s)",
                  "profile_comments.profile_id names the deleted profile #{profile.id} in 1 row(s)",
                  "legacy_objects.target_id names the deleted profile #{profile.id} in 1 row(s)"], error.left
    # A row that names two of them, or one of them twice, is one row.
    assert_equal({ rows: 2, refused: 0, accounts: 2, activated: 1,
                   deleted: { "users" => 2, "profiles" => 1, "follows" => 2, "api_keys" => 1 },
                   profile_ids: [profile.id], rendering_mode_keys: 1, index_documents: 1, left_behind: 10 }, error.counts)
    assert_empty User.where(id: [leaver.id, idle.id])
    assert_not rendering_mode_stored?(leaver)
    assert_not indexed?(profile)
  end

  def test_delete_tells_what_it_could_not_remove_and_the_rows_left_behind_together
    leaver, = activated_account("leaver")

    error = nil
    failing($redis, :del, Redis::CannotConnectError.new("no route to secret-host")) do
      writing_meanwhile(before_commit: [["votes", { "voter_id" => leaver.id }]]) do
        error = assert_raises(cutover::Incomplete) { delete(delete_rows(leaver), apply: true, activated: [leaver.id]) }
      end
    end

    assert_equal ["Redis keys (Redis::CannotConnectError): user:#{leaver.id}:rendering_mode",
                  "votes.voter_id names the deleted user #{leaver.id} in 1 row(s)"], error.left
    assert_equal [0, 1, 1], error.counts.values_at(:rendering_mode_keys, :index_documents, :left_behind)
  end

  # A token or a follow written for an account before the run deletes them
  # is deleted with the others, so the run deleted more than it counted.
  def test_delete_is_rolled_back_when_it_would_delete_a_row_it_did_not_count
    idle = pending_account("idle")
    leaver, = activated_account("leaver")
    rows = delete_rows(idle, leaver)

    [["follows", { "user_id" => idle.id, "profile_id" => profiles(:_16).id }],
     ["api_keys", { "user_id" => leaver.id, "access_token" => "written-meanwhile" }]].each do |row|
      assert_nothing_written(row.first) do
        writing_meanwhile(before_commit: [row]) do
          error = assert_raises(cutover::Refused) { delete(rows, apply: true, activated: [leaver.id]) }
          assert_equal ["the rows to delete changed while the run was writing"], error.reasons.map(&:to_s)
        end
      end
    end
    assert_equal 2, delete(rows, apply: true, activated: [leaver.id])[:accounts]
  end

  def test_delete_tells_when_it_could_not_look_for_rows_left_behind
    leaver, profile = activated_account("leaver")
    deleted = false
    lost = ActiveSupport::Notifications.subscribe("sql.active_record") do |event|
      deleted ||= event.payload[:sql].start_with?("DELETE FROM `users`")
      raise ActiveRecord::ConnectionNotEstablished, "no route to secret-host" if deleted && event.payload[:sql].include?("FROM `votes`")
    end

    error = assert_raises(cutover::Incomplete) { delete(delete_rows(leaver), apply: true, activated: [leaver.id]) }

    assert_equal ["the rows left behind could not be looked for (ActiveRecord::ConnectionNotEstablished)"], error.left
    assert_equal [1, 1, nil], error.counts.values_at(:rendering_mode_keys, :index_documents, :left_behind)
    assert_not User.exists?(leaver.id)
    assert_not indexed?(profile)
  ensure
    ActiveSupport::Notifications.unsubscribe(lost)
  end

  def test_delete_dry_run_does_not_look_for_rows_left_behind
    leaver, = activated_account("leaver")
    insert_row("votes", "voter_id" => users(:other).id)

    sent = statements { assert_nil delete(delete_rows(leaver), activated: [leaver.id])[:left_behind] }
    assert_equal 1, sent.count { |sql| sql.start_with?("SELECT") && sql.include?("FROM `votes`") }
    sent = statements { assert_equal 0, delete(delete_rows(leaver), apply: true, activated: [leaver.id])[:left_behind] }
    assert_equal 2, sent.count { |sql| sql.start_with?("SELECT") && sql.include?("FROM `votes`") }
  end

  def test_delete_applies_only_when_told_true
    idle = pending_account("idle")
    ["true", "false", nil, 1, 0, :true, "yes"].each do |word|
      assert_nothing_written(word.inspect) do
        assert_raises(ArgumentError, word.inspect) { delete(delete_rows(idle), apply: word) }
      end
    end
  end

  def test_delete_does_not_apply_inside_a_transaction_of_the_caller
    idle = pending_account("idle")
    assert_nothing_written do
      User.transaction do
        assert_raises(ArgumentError) { delete(delete_rows(idle), apply: true) }
        assert_equal 1, delete(delete_rows(idle))[:accounts]
      end
    end
  end

  def test_delete_answers_the_personal_profiles_it_deletes
    one, one_profile = activated_account("one")
    two, two_profile = activated_account("two")
    idle = pending_account("idle")

    counts = delete(delete_rows(two, idle, one), activated: [one.id, two.id])
    assert_equal [one_profile.id, two_profile.id].sort, counts[:profile_ids]
  end

  def test_delete_tells_an_index_document_whose_removal_the_index_turned_away
    leaver, profile = activated_account("leaver")
    answer = { "items" => [{ "delete" => { "_id" => profile.id.to_s, "status" => 503,
                                           "error" => { "type" => "unavailable_shards_exception" } } }] }
    Profile.__elasticsearch__.client.define_singleton_method(:bulk) { |*, **| answer }

    error = assert_raises(cutover::Incomplete) { delete(delete_rows(leaver), apply: true, activated: [leaver.id]) }

    assert_equal ["profile index documents (unavailable_shards_exception): #{profile.id}"], error.left
    assert_equal [1, 0, 0], error.counts.values_at(:rendering_mode_keys, :index_documents, :left_behind)
    assert_not User.exists?(leaver.id)
  ensure
    Profile.__elasticsearch__.client.singleton_class.send(:remove_method, :bulk)
  end

  # The index is asked before the run takes its locks, about the profiles
  # that are there by then.
  def test_delete_refuses_a_profile_that_was_not_there_when_the_run_began
    member = member_account("member")
    made = nil
    asked = false
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |event|
      next if asked || !event.payload[:sql].start_with?("SELECT `profiles`.`id` FROM `profiles` WHERE `profiles`.`admin_id`")

      asked = true
      made = Profile.create!(sid: "member", name: "대문", profile_type: Profile::TYPE_USER, admin_id: member.id,
                             description: "", rendering_mode: 1)
    end

    error = assert_raises(cutover::Refused) { delete(delete_rows(member), apply: true, activated: [member.id]) }

    assert_equal ["row 2: user #{member.id}: its profile #{made.id} was not there when the run began"],
                 error.reasons.map(&:to_s)
    assert User.exists?(member.id)
    assert Profile.unscoped.exists?(made.id)
    assert_equal [made.id], delete(delete_rows(member), activated: [member.id])[:profile_ids]
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  def test_rows_are_a_list_of_hashes
    [nil, "rows", { row: 1 }, [1], [nil], [[]]].each do |rows|
      [false, true].each do |apply|
        assert_raises(ArgumentError, rows.inspect) { link(rows, apply: apply) }
        assert_raises(ArgumentError, rows.inspect) { delete(rows, apply: apply) }
        assert_raises(ArgumentError, rows.inspect) { leftovers(rows, apply: apply) }
      end
    end
  end

  # --- leftovers ---

  # Raised where a process would stop for good: nothing rescues it.
  class Died < Exception; end # rubocop:disable Lint/InheritException

  def leftovers(rows, apply: false)
    cutover.delete_leftovers!(rows: rows, apply: apply)
  end

  # A deletion that stops right after its commit, before anything outside
  # the database is removed.
  def delete_and_die(rows, activated)
    $redis.define_singleton_method(:del) { |*| raise Died }
    assert_raises(Died) { delete(rows, apply: true, activated: activated) }
  ensure
    $redis.singleton_class.send(:remove_method, :del)
  end

  def test_leftovers_removes_what_a_deletion_that_died_after_its_commit_left
    leaver, profile = activated_account("leaver")
    idle = pending_account("idle")
    stayer, stayer_profile = activated_account("stayer")
    rows = delete_rows(leaver, idle)
    delete_and_die(rows, [leaver.id])
    assert_empty User.where(id: [leaver.id, idle.id])
    assert rendering_mode_stored?(leaver)
    assert indexed?(profile)
    found = { rows: 2, refused: 0, without_account: 2, with_account: 0, rendering_mode_keys: 1, index_documents: 1,
              left_behind: 0 }

    error = nil
    assert_nothing_written { error = assert_raises(cutover::Incomplete) { leftovers(rows) } }
    assert_equal ["Redis keys (a dry run removes none): user:#{leaver.id}:rendering_mode",
                  "profile index documents (a dry run removes none): #{profile.id}"], error.left
    assert_equal found, error.counts

    assert_equal found, leftovers(rows, apply: true)
    assert_not rendering_mode_stored?(leaver)
    assert_not indexed?(profile)
    assert rendering_mode_stored?(stayer)
    assert indexed?(stayer_profile)
    assert User.exists?(stayer.id)

    assert_nothing_written do
      [true, false].each do |apply|
        assert_equal found.merge(rendering_mode_keys: 0, index_documents: 0), leftovers(rows, apply: apply)
      end
    end
  end

  def test_leftovers_tells_the_rows_that_name_a_deleted_account_and_deletes_none
    leaver, = activated_account("leaver")
    rows = delete_rows(leaver)
    delete(rows, apply: true, activated: [leaver.id])
    orphan = insert_row("profiles", "admin_id" => leaver.id, "sid" => "leaver", "profile_type" => Profile::TYPE_USER,
                                    "description" => "")
    Profile.unscoped.find(orphan).__elasticsearch__.index_document
    written = [["follows", insert_row("follows", "user_id" => leaver.id, "profile_id" => orphan)],
               ["follows", insert_row("follows", "user_id" => leaver.id, "profile_id" => profiles(:_16).id)],
               ["api_keys", insert_row("api_keys", "user_id" => leaver.id, "access_token" => "written-later")],
               ["activities", insert_row("activities", "target_type" => "User", "target_id" => leaver.id)],
               ["comments", insert_row("comments", "writer_id" => users(:other).id, "article_id" => leaver.id)]]
    $redis.set("user:#{leaver.id}:rendering_mode", "md")
    lines = ["api_keys.user_id names the deleted user #{leaver.id} in 1 row(s)",
             "follows.user_id names the deleted user #{leaver.id} in 2 row(s)",
             "profiles.admin_id names the deleted user #{leaver.id} in 1 row(s)",
             "activities.target_id names the deleted user #{leaver.id} in 1 row(s)"]
    # The document of a profile that the database still holds is not one to remove.
    kept = "profile index documents left alone (profiles.id is still there): #{orphan}"
    found = { rows: 1, refused: 0, without_account: 1, with_account: 0, rendering_mode_keys: 1, index_documents: 0,
              left_behind: 5 }
    indexed = -> { Profile.__elasticsearch__.client.exists(index: Profile.index_name, id: orphan) }

    error = nil
    assert_nothing_written { error = assert_raises(cutover::Incomplete) { leftovers(rows) } }
    assert_equal ["Redis keys (a dry run removes none): user:#{leaver.id}:rendering_mode", kept, *lines], error.left
    assert_equal found, error.counts

    error = assert_raises(cutover::Incomplete) { leftovers(rows, apply: true) }
    assert_equal [kept, *lines], error.left
    assert_equal found, error.counts
    assert_not $redis.exists?("user:#{leaver.id}:rendering_mode")
    assert indexed.call
    assert Profile.unscoped.exists?(orphan)

    assert_nothing_written do
      error = assert_raises(cutover::Incomplete) { leftovers(rows, apply: true) }
      assert_equal [kept, *lines], error.left
      assert_equal found.merge(rendering_mode_keys: 0), error.counts
    end

    # Once the rows are removed by hand, the document of the profile that is gone is one to remove.
    written.each { |table, id| delete_row(table, id) }
    delete_row("profiles", orphan)
    gone = found.merge(rendering_mode_keys: 0, left_behind: 0)
    error = nil
    assert_nothing_written { error = assert_raises(cutover::Incomplete) { leftovers(rows) } }
    assert_equal ["profile index documents (a dry run removes none): #{orphan}"], error.left
    assert_equal gone.merge(index_documents: 1), error.counts
    assert_equal gone.merge(index_documents: 1), leftovers(rows, apply: true)
    assert_not indexed.call
    assert_nothing_written { assert_equal gone, leftovers(rows, apply: true) }
  end

  # A document may name a deleted account as the admin of a profile that
  # has another admin by now; its row is stored, so it is told and left.
  def test_leftovers_leaves_the_document_of_a_profile_that_is_still_stored
    gone = pending_account("gone")
    board = Profile.create!(sid: "board", name: "모임", profile_type: Profile::TYPE_GROUP, admin_id: gone.id,
                            description: "", rendering_mode: 1)
    board.update_columns(admin_id: users(:admin).id)
    rows = delete_rows(gone)
    gone.delete

    [false, true].each do |apply|
      assert_nothing_written do
        error = assert_raises(cutover::Incomplete) { leftovers(rows, apply: apply) }
        assert_equal ["profile index documents left alone (profiles.id is still there): #{board.id}"], error.left
        assert_equal [0, 0], error.counts.values_at(:index_documents, :left_behind)
      end
    end
    assert indexed?(board)
  end

  def test_leftovers_leaves_an_account_that_is_not_deleted_alone
    stayer, stayer_profile = activated_account("stayer")
    gone = pending_account("gone")
    rows = delete_rows(stayer, gone)
    gone.delete
    $redis.set("user:#{gone.id}:rendering_mode", "md")

    error = assert_raises(cutover::Incomplete) { leftovers(rows) }
    assert_equal ["Redis keys (a dry run removes none): user:#{gone.id}:rendering_mode"], error.left
    assert_equal [1, 1], error.counts.values_at(:without_account, :with_account)

    assert_equal({ rows: 2, refused: 0, without_account: 1, with_account: 1, rendering_mode_keys: 1,
                   index_documents: 0, left_behind: 0 }, leftovers(rows, apply: true))
    assert rendering_mode_stored?(stayer)
    assert indexed?(stayer_profile)
    assert User.exists?(stayer.id)
    assert_equal [0, 2], leftovers(delete_rows(stayer, users(:admin)), apply: true).values_at(:without_account, :with_account)
  end

  def test_leftovers_reads_the_file_of_the_deletion
    idle = pending_account("idle")
    path = delete_file(idle)
    delete(read_delete_file(path), apply: true)

    assert_equal({ rows: 1, refused: 0, without_account: 1, with_account: 0, rendering_mode_keys: 0,
                   index_documents: 0, left_behind: 0 }, leftovers(read_delete_file(path), apply: true))
  end

  def test_leftovers_refuses_rows_that_name_no_account_or_one_twice
    gone = pending_account("gone")
    rows = delete_rows(gone, gone) << { row: 4, snucse_user_id: "x7", username: "someone" }
    gone.delete
    $redis.set("user:#{gone.id}:rendering_mode", "md")

    [false, true].each do |apply|
      assert_nothing_written do
        error = assert_raises(cutover::Refused) { leftovers(rows, apply: apply) }
        assert_equal ["row 2: user #{gone.id}: the user is also in row 3",
                      "row 3: user #{gone.id}: the user is also in row 2",
                      "row 4: the user id is not a positive whole number"], error.reasons.map(&:to_s)
        assert_equal({ rows: 3, refused: 3 }, error.counts)
      end
    end
  end

  def test_leftovers_refuses_when_what_is_kept_outside_the_database_cannot_be_read
    gone = pending_account("gone")
    rows = delete_rows(gone)
    gone.delete
    $redis.set("user:#{gone.id}:rendering_mode", "md")

    [false, true].each do |apply|
      assert_nothing_written do
        failing($redis, :mget, Redis::CannotConnectError.new("no route to secret-host")) do
          error = assert_raises(cutover::Refused) { leftovers(rows, apply: apply) }
          assert_equal ["the rendering modes cannot be read (Redis::CannotConnectError)"], error.reasons.map(&:to_s)
        end
        failing(Profile.__elasticsearch__.client, :search, Faraday::ConnectionFailed.new("no route to secret-host")) do
          error = assert_raises(cutover::Refused) { leftovers(rows, apply: apply) }
          assert_equal ["the profile index cannot be read (Faraday::ConnectionFailed)"], error.reasons.map(&:to_s)
        end
      end
    end
  end

  def test_leftovers_tells_what_it_could_not_remove
    leaver, profile = activated_account("leaver")
    rows = delete_rows(leaver)
    delete_and_die(rows, [leaver.id])

    error = failing($redis, :del, Redis::CannotConnectError.new("no route to secret-host")) do
      assert_raises(cutover::Incomplete) { leftovers(rows, apply: true) }
    end

    assert_equal ["Redis keys (Redis::CannotConnectError): user:#{leaver.id}:rendering_mode"], error.left
    assert_equal [0, 1], error.counts.values_at(:rendering_mode_keys, :index_documents)
    assert_not indexed?(profile)
    assert_equal [1, 0], leftovers(rows, apply: true).values_at(:rendering_mode_keys, :index_documents)
  end

  # Rows written for another database name accounts of this one by chance:
  # an account that is stored must bear the username its row gives.
  def test_leftovers_refuses_rows_whose_stored_account_bears_another_username
    stayer, stayer_profile = activated_account("Stayername")
    gone = pending_account("gone")
    rows = delete_rows(gone, stayer, users(:admin), users(:other))
    rows[1][:username] = "stayername"
    rows[2][:username] = "someone-else"
    rows[3][:username] = nil
    gone.delete
    $redis.set("user:#{gone.id}:rendering_mode", "md")

    [false, true].each do |apply|
      assert_nothing_written do
        error = assert_raises(cutover::Refused) { leftovers(rows, apply: apply) }
        assert_equal ["row 3: user #{stayer.id}: the username of the row is not the stored one",
                      "row 4: user #{users(:admin).id}: the username of the row is not the stored one",
                      "row 5: user #{users(:other).id}: the username is missing"], error.reasons.map(&:to_s)
        assert_equal({ rows: 4, refused: 3 }, error.counts)
      end
    end
    assert $redis.exists?("user:#{gone.id}:rendering_mode")
    assert indexed?(stayer_profile)

    rows = delete_rows(gone, stayer, users(:admin), users(:other))
    rows[0][:username] = "whatever the file said of a row that is gone"
    assert_equal [1, 3], leftovers(rows, apply: true).values_at(:without_account, :with_account)
  end

  # An answer that not every shard gave, or that counts more documents than
  # it holds, is not what the index knows.
  def test_leftovers_takes_no_answer_of_the_index_that_is_less_than_whole
    gone = pending_account("gone")
    rows = delete_rows(gone)
    gone.delete
    $redis.set("user:#{gone.id}:rendering_mode", "md")
    client = Profile.__elasticsearch__.client
    asked = []
    answers = {
      "the profile index cannot be read (1 shard(s) did not answer)" =>
        { "_shards" => { "total" => 5, "successful" => 4, "failed" => 1 }, "hits" => { "total" => { "value" => 0 }, "hits" => [] } },
      "the profile index cannot be read (RangeError)" =>
        { "_shards" => { "total" => 1, "successful" => 1, "failed" => 0 },
          "hits" => { "total" => { "value" => cutover::Leftovers::MOST_DOCUMENTS + 1 }, "hits" => [] } }
    }

    answers.each do |reason, answer|
      client.define_singleton_method(:search) do |*, **options|
        asked << options
        answer
      end
      [false, true].each do |apply|
        error = assert_raises(cutover::Refused, reason) { leftovers(rows, apply: apply) }
        assert_equal [reason], error.reasons.map(&:to_s)
      end
    end
    assert_equal [false] * 4, asked.map { |options| options[:allow_partial_search_results] }
    assert_equal [cutover::Leftovers::MOST_DOCUMENTS] * 4, asked.map { |options| options.dig(:body, :size) }
    assert $redis.exists?("user:#{gone.id}:rendering_mode")
  ensure
    client.singleton_class.send(:remove_method, :search)
  end

  # The search finds what the refresh before it made findable; a refresh
  # that a shard did not carry out leaves that shard's latest documents out.
  def test_leftovers_refuses_when_the_refresh_did_not_reach_every_shard
    gone = pending_account("gone")
    rows = delete_rows(gone)
    gone.delete
    $redis.set("user:#{gone.id}:rendering_mode", "md")
    indices = Profile.__elasticsearch__.client.indices
    indices.define_singleton_method(:refresh) { |*, **| { "_shards" => { "total" => 5, "successful" => 3, "failed" => 2 } } }

    [false, true].each do |apply|
      error = assert_raises(cutover::Refused) { leftovers(rows, apply: apply) }
      assert_equal ["the profile index cannot be read (2 shard(s) did not answer)"], error.reasons.map(&:to_s)
    end
    assert $redis.exists?("user:#{gone.id}:rendering_mode")
  ensure
    indices.singleton_class.send(:remove_method, :refresh)
  end

  def test_leftovers_tells_when_it_could_not_look_for_rows
    leaver, profile = activated_account("leaver")
    rows = delete_rows(leaver)
    delete_and_die(rows, [leaver.id])
    lost = ActiveSupport::Notifications.subscribe("sql.active_record") do |event|
      sql = event.payload[:sql]
      raise ActiveRecord::ConnectionNotEstablished, "no route to secret-host" if sql.start_with?("SELECT") && sql.include?("FROM `votes`")
    end

    error = assert_raises(cutover::Incomplete) { leftovers(rows, apply: true) }

    assert_equal ["the rows left behind could not be looked for (ActiveRecord::ConnectionNotEstablished)"], error.left
    assert_equal [:unseen], error.kinds
    assert_equal [1, 1, nil], error.counts.values_at(:rendering_mode_keys, :index_documents, :left_behind)
    assert_not rendering_mode_stored?(leaver)
    assert_not indexed?(profile)
  ensure
    ActiveSupport::Notifications.unsubscribe(lost)
  end

  # The look reads one column after another, so one that fails late has
  # told the rows of the columns before it: both are left.
  def test_leftovers_tells_the_rows_it_found_before_the_look_failed
    gone = pending_account("gone")
    rows = delete_rows(gone)
    gone.delete
    insert_row("comments", "writer_id" => gone.id)
    lost = ActiveSupport::Notifications.subscribe("sql.active_record") do |event|
      sql = event.payload[:sql]
      raise ActiveRecord::ConnectionNotEstablished, "no route to secret-host" if sql.start_with?("SELECT") && sql.include?("FROM `votes`")
    end

    [false, true].each do |apply|
      error = assert_raises(cutover::Incomplete) { leftovers(rows, apply: apply) }
      assert_equal ["comments.writer_id names the deleted user #{gone.id} in 1 row(s)",
                    "the rows left behind could not be looked for (ActiveRecord::ConnectionNotEstablished)"], error.left
      assert_equal %i[rows unseen], error.kinds
      assert_nil error.counts[:left_behind]
    end
  ensure
    ActiveSupport::Notifications.unsubscribe(lost)
  end

  def test_leftovers_says_of_what_kinds_the_things_left_are
    leaver, = activated_account("leaver")
    rows = delete_rows(leaver)
    delete_and_die(rows, [leaver.id])
    insert_row("comments", "writer_id" => leaver.id)
    orphan = insert_row("profiles", "admin_id" => leaver.id, "sid" => "leaver", "profile_type" => Profile::TYPE_USER,
                                    "description" => "")
    Profile.unscoped.find(orphan).__elasticsearch__.index_document

    assert_equal %i[removable stored rows], assert_raises(cutover::Incomplete) { leftovers(rows) }.kinds
    failed = failing($redis, :del, Redis::CannotConnectError.new("no route to secret-host")) do
      assert_raises(cutover::Incomplete) { leftovers(rows, apply: true) }
    end
    assert_equal %i[removal stored rows], failed.kinds
    assert_equal %i[stored rows], assert_raises(cutover::Incomplete) { leftovers(rows, apply: true) }.kinds
  end

  def test_leftovers_applies_only_when_told_true
    gone = pending_account("gone")
    rows = delete_rows(gone)
    gone.delete
    $redis.set("user:#{gone.id}:rendering_mode", "md")

    ["true", "false", nil, 1, 0, :true, "yes"].each do |word|
      assert_nothing_written(word.inspect) do
        assert_raises(ArgumentError, word.inspect) { leftovers(rows, apply: word) }
      end
    end
  end

  # --- revoke ---

  # An expired token is not usable, yet it is not revoked either: it would
  # count again wherever its expiry is not asked for.
  def test_revoke_all_tokens
    revoked_at = api_keys(:revoked_key).revoked_at
    extra = ApiKey.create!(user_id: users(:other).id)
    assert_equal [3, 4], [ApiKey.usable.count, ApiKey.where(revoked_at: nil).count]
    assert_not api_keys(:expired_key).usable?

    assert_equal({ tokens: 5, to_revoke: 4, usable: 3, usable_after: 0 }, cutover.revoke_all_tokens!(apply: true))

    assert_equal [0, 0], [ApiKey.usable.count, ApiKey.where(revoked_at: nil).count]
    [api_keys(:admin_key), api_keys(:other_key), api_keys(:expired_key), extra].each do |key|
      assert_not_nil key.reload.revoked_at
      assert_not key.usable?
    end
    assert_equal revoked_at, api_keys(:revoked_key).reload.revoked_at
    assert_nothing_written do
      assert_equal({ tokens: 5, to_revoke: 0, usable: 0, usable_after: 0 }, cutover.revoke_all_tokens!(apply: true))
    end
  end

  def test_revoke_dry_run_counts_the_same_and_writes_nothing
    dry = nil
    assert_nothing_written { dry = cutover.revoke_all_tokens!(apply: false) }
    assert_equal({ tokens: 4, to_revoke: 3, usable: 2, usable_after: 0 }, dry)
    assert_equal dry, cutover.revoke_all_tokens!(apply: true)
  end

  def test_revoke_stamps_every_token_with_the_time_of_the_run
    travel_to(Time.zone.local(2026, 11, 29, 3, 0, 0)) { cutover.revoke_all_tokens!(apply: true) }
    [api_keys(:admin_key), api_keys(:other_key), api_keys(:expired_key)].each do |key|
      assert_equal [Time.zone.local(2026, 11, 29, 3, 0, 0)] * 2, key.reload.values_at(:revoked_at, :updated_at)
    end
  end

  # The locking read and the update read the same rows by the same
  # condition, so both take their locks along one path.
  def test_revoke_locks_the_tokens_in_one_read_over_the_rows_it_then_writes
    assert_empty statements { cutover.revoke_all_tokens!(apply: false) }.grep(/FOR UPDATE/)

    sent = statements { cutover.revoke_all_tokens!(apply: true) }
    locking = sent.grep(/FOR UPDATE\z/)
    writing = sent.grep(/\AUPDATE /)
    assert_equal [1, 1], [locking.size, writing.size]
    over_the_unrevoked = "FROM `api_keys` WHERE `api_keys`.`revoked_at` IS NULL FOR UPDATE"
    assert_match(/\ASELECT COALESCE\(SUM\(api_keys\.expires_at > '[-0-9: .]+'\), 0\) #{Regexp.escape(over_the_unrevoked)}\z/,
                 locking.first)
    assert_match(/\AUPDATE `api_keys` SET .* WHERE `api_keys`\.`revoked_at` IS NULL\z/, writing.first)
    assert_operator sent.index(locking.first), :<, sent.index(writing.first)
  end

  def test_revoke_applies_only_when_told_true
    ["true", "false", nil, 1, 0, :true, "yes"].each do |word|
      assert_nothing_written(word.inspect) do
        assert_raises(ArgumentError, word.inspect) { cutover.revoke_all_tokens!(apply: word) }
      end
    end
  end

  def test_revoke_does_not_apply_inside_a_transaction_of_the_caller
    assert_nothing_written do
      ApiKey.transaction do
        assert_raises(ArgumentError) { cutover.revoke_all_tokens!(apply: true) }
        assert_equal 3, cutover.revoke_all_tokens!(apply: false)[:to_revoke]
      end
    end
  end

  # --- files ---

  def test_reads_the_link_file
    one = member_account("first")
    two = member_account("second")
    expected = [{ row: 2, snucse_user_id: one.id.to_s, username: "first", sub: "9001" },
                { row: 3, snucse_user_id: two.id.to_s, username: "second", sub: "9002" }]

    assert_equal expected, read_link_file(link_file([one, "9001"], [two, "9002"]))
    assert_equal expected, read_link_file(link_file([one, "9001"], [two, "9002"], line_end: "\n"))
    assert_equal({ rows: 2, to_link: 2, already_linked: 0, refused: 0, linked_before: 0, linked_after: 2 },
                 link(read_link_file(link_file([one, "9001"], [two, "9002"])), apply: true))
  end

  def test_reads_the_delete_file
    idle = pending_account("idle")
    expected = [{ row: 2, snucse_user_id: idle.id.to_s, username: "idle" }]

    assert_equal expected, read_delete_file(delete_file(idle))
    assert_equal expected, read_delete_file(delete_file(idle, line_end: "\n"))
    assert_equal 1, delete(read_delete_file(delete_file(idle)), apply: true)[:accounts]
  end

  def test_reads_a_file_that_starts_with_a_byte_order_mark
    expected = [{ row: 2, snucse_user_id: "7", username: "이름", sub: "9001" }]
    assert_equal expected, read_link_file(written("\uFEFFsnucse_id,snucse_username,id_sub\r\n7,이름,9001\r\n"))
    assert_equal [{ row: 2, snucse_user_id: "7", username: "이름" }],
                 read_delete_file(written("\uFEFFsnucse_id,username,created_at\n7,이름,2016-07-02 06:34:09\n"))
  end

  def test_reads_a_file_whose_last_line_does_not_end
    assert_equal [{ row: 2, snucse_user_id: "7", username: "name", sub: "9001" }],
                 read_link_file(written("snucse_id,snucse_username,id_sub\n7,name,9001"))
  end

  def test_reads_the_columns_wherever_they_stand_and_passes_over_the_others
    assert_equal [{ row: 2, snucse_user_id: "7", username: "name", sub: "9001" }],
                 read_link_file(written("note,id_sub,snucse_username,more,snucse_id\nx,9001,name,y,7\n"))
  end

  def test_takes_every_field_as_it_is_written
    assert_equal [{ row: 2, snucse_user_id: " 7", username: "na me ", sub: "9001\t" }],
                 read_link_file(written("snucse_id,snucse_username,id_sub\n 7,na me ,9001\t\n"))
  end

  def test_refuses_a_file_that_lacks_a_column
    { "snucse_id" => "snucse_username,id_sub\nname,9001\n",
      "snucse_username" => "snucse_id,id_sub\n7,9001\n",
      "id_sub" => "snucse_id,snucse_username\n7,name\n" }.each do |column, content|
      error = assert_raises(cutover::Refused) { read_link_file(written(content)) }
      assert_equal ["the header does not have the column #{column}"], error.reasons.map(&:to_s)
    end
    error = assert_raises(cutover::Refused) { read_delete_file(written("7,name,2016-07-02 06:34:09\n")) }
    assert_equal ["the header does not have the column snucse_id", "the header does not have the column username"],
                 error.reasons.map(&:to_s)
    error = assert_raises(cutover::Refused) { read_link_file(written("Snucse_id, snucse_username,id_sub \n7,name,9001\n")) }
    assert_equal 3, error.reasons.size
  end

  def test_refuses_a_file_that_has_a_column_twice
    error = assert_raises(cutover::Refused) do
      read_link_file(written("snucse_id,snucse_username,id_sub,snucse_id\n7,name,9001,8\n"))
    end
    assert_equal ["the header has the column snucse_id 2 times"], error.reasons.map(&:to_s)
  end

  def test_refuses_an_empty_value
    error = assert_raises(cutover::Refused) do
      read_link_file(written("snucse_id,snucse_username,kind,id_sub\n7,name,k,9001\n,name,k,9002\n9,,k,9003\n" \
                                     "10,name,k,\n11,name,,9005\n12,,,\n"))
    end
    assert_equal ["row 3: field 1 is empty", "row 4: field 2 is empty", "row 5: field 4 is empty", "row 6: field 3 is empty",
                  "row 7: field 2 is empty", "row 7: field 3 is empty", "row 7: field 4 is empty"], error.reasons.map(&:to_s)
    assert_equal({ rows: 6, refused: 5 }, error.counts)
  end

  def test_refuses_a_row_that_is_not_as_long_as_the_header
    error = assert_raises(cutover::Refused) do
      read_delete_file(written("snucse_id,username,created_at\n7,name\n8,name,2016,more\n\n9,name,2016\n\n"))
    end
    assert_equal ["row 2: the row has 2 field(s) and the header has 3", "row 3: the row has 4 field(s) and the header has 3",
                  "row 4: the row is empty", "row 6: the row is empty"], error.reasons.map(&:to_s)
    assert_equal({ rows: 5, refused: 4 }, error.counts)
  end

  def test_refuses_a_file_that_quotes
    error = assert_raises(cutover::Refused) do
      read_delete_file(written("snucse_id,username,created_at\n7,\"na,me\",2016\n8,na\"me,2016\n9,name,2016\n"))
    end
    assert_equal ["row 2: the row quotes, which this run does not read", "row 3: the row quotes, which this run does not read"],
                 error.reasons.map(&:to_s)
    error = assert_raises(cutover::Refused) do
      read_delete_file(written("\"snucse_id\",\"username\",\"created_at\"\n7,name,2016\n"))
    end
    assert_equal ["row 1: the row quotes, which this run does not read"], error.reasons.map(&:to_s)
  end

  def test_refuses_a_file_it_cannot_take_for_rows
    { written("") => "the file is empty",
      written("\uFEFF") => "the file is empty",
      written("snucse_id,username,created_at\r\n") => "the file has no rows",
      written("snucse_id,username,created_at\n7,\xFF\xFE,2016\n".b) => "the file is not UTF-8",
      File.join(Dir.tmpdir, "cutover-no-such-file.csv") => "the file cannot be read (Errno::ENOENT)",
      Dir.tmpdir => "the file cannot be read (Errno::EISDIR)" }.each do |path, reason|
      error = assert_raises(cutover::Refused, reason) { read_delete_file(path) }
      assert_equal [reason], error.reasons.map(&:to_s)
    end
    [nil, ""].each do |path|
      error = assert_raises(cutover::Refused) { read_link_file(path) }
      assert_equal ["no file is named"], error.reasons.map(&:to_s)
    end
  end

  def test_reasons_about_a_file_repeat_nothing_it_holds
    content = "Headname,Secondhead\nSecretname,비밀이름,2016-12345\nOthername,\"quoted\"\n,Emptyname\n"
    error = assert_raises(cutover::Refused) { read_delete_file(written(content)) }
    printed = [error.message, *error.reasons.map(&:to_s)].join("\n")
    %w[Headname Secondhead Secretname 비밀이름 2016-12345 Othername quoted Emptyname].each do |held|
      assert_not_includes printed, held
    end

    error = assert_raises(cutover::Refused) do
      read_delete_file(written("snucse_id,username\nSecretname,비밀이름,2016-12345\nOthername,\"quoted\"\n,Emptyname\n"))
    end
    assert_equal 3, error.reasons.size
    printed = [error.message, *error.reasons.map(&:to_s)].join("\n")
    %w[Secretname 비밀이름 2016-12345 Othername quoted Emptyname].each { |held| assert_not_includes printed, held }
  end
end
