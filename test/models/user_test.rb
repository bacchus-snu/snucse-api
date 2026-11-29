require 'test_helper'

class UserTest < ActiveSupport::TestCase
  test "bs_number and email read from the information" do
    user = User.new
    user.set_information(bs_number: "2016-12345", email: "a@snu.ac.kr", is_email_public: false)

    assert_equal "2016-12345", user.bs_number
    assert_equal "a@snu.ac.kr", user.email
  end

  test "bs_number and email are nil without information" do
    user = User.new

    assert_nil user.bs_number
    assert_nil user.email
  end

  test "bs_number and email are nil for unparsable information" do
    user = User.new(information: "not json")

    assert_nil user.bs_number
    assert_nil user.email
  end

  test "email is nil when only the public flag was stored" do
    user = User.new
    user.set_information(is_email_public: true)

    assert_nil user.email
  end

  test "bs_number and email are nil, never empty, when stored empty" do
    user = User.new
    user.set_information(bs_number: "", email: "", is_email_public: false)

    assert_nil user.bs_number
    assert_nil user.email
  end

  test "an id_sub links at most one account" do
    users(:admin).update!(id_sub: "sub-1")

    assert_raises(ActiveRecord::RecordNotUnique) { users(:other).update!(id_sub: "sub-1") }
  end

  test "the unique index accepts any number of accounts without an id_sub" do
    first = User.create!(username: "unlinked-1", id_sub: nil)
    second = User.create!(username: "unlinked-2", id_sub: nil)

    assert_nil first.reload.id_sub
    assert_nil second.reload.id_sub
  end

  test "privacy_consented_at is recorded" do
    freeze_time do
      users(:admin).update!(privacy_consented_at: Time.current)

      assert_equal Time.current, users(:admin).reload.privacy_consented_at
    end
  end
end
