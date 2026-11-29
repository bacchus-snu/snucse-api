require 'test_helper'

class UserTest < ActiveSupport::TestCase
  # Stored values other than the object with lists of entries that the writers
  # produce.
  UNEXPECTED_INFORMATION = [
    nil, "", "not json", "null", "[]", "42", '"text"', '{"email":"a@example.com"}', '{"email":[null]}',
    '{"email":[]}', '{"email":{"email":"a@example.com","public":true}}', '{"phone_number":"010-1234-5678"}',
    '{"phone_number":[null]}', '{"phone_number":[]}'
  ].freeze

  test "bs_number and email read from the information" do
    user = User.new
    user.set_identity_information(bs_number: "2016-12345", email: "a@snu.ac.kr")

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
    user.set_identity_information(bs_number: "", email: "")

    assert_nil user.bs_number
    assert_nil user.email
  end

  test "set_identity_information replaces the student number and the email" do
    user = User.new
    user.set_identity_information(bs_number: "2013-11111", email: "old@example.com")

    user.set_identity_information(bs_number: "2016-12345", email: "a@snu.ac.kr")

    assert_equal "2016-12345", user.bs_number
    assert_equal "a@snu.ac.kr", user.email
  end

  test "set_identity_information empties what is given as nil" do
    user = User.new
    user.set_identity_information(bs_number: "2013-11111", email: "old@example.com")

    user.set_identity_information(bs_number: nil, email: nil)

    assert_nil user.bs_number
    assert_nil user.email
  end

  test "set_identity_information keeps the public flag and every other entry" do
    phones = [{ "phone_number" => "010-1234-5678", "public" => false }, { "phone_number" => "02-880-1234" }]
    [true, false].each do |flag|
      user = User.new(information: JSON.generate(
        "email" => [{ "email" => "old@example.com", "public" => flag }], "phone_number" => phones, "homepage" => "h"
      ))

      user.set_identity_information(bs_number: "2016-12345", email: "a@snu.ac.kr")

      stored = JSON.parse(user.information)
      assert_equal [{ "email" => "a@snu.ac.kr", "public" => flag }], stored["email"]
      assert_equal phones, stored["phone_number"]
      assert_equal "h", stored["homepage"]

      user.set_identity_information(bs_number: nil, email: nil)

      assert_equal flag, JSON.parse(user.information)["email"][0]["public"]
    end
  end

  test "set_identity_information leaves one email address, with the public flag of the first stored" do
    user = User.new(information: JSON.generate(
      "email" => [{ "email" => "first@example.com", "public" => false }, { "email" => "second@example.com", "public" => true }]
    ))

    user.set_identity_information(bs_number: nil, email: "a@snu.ac.kr")

    assert_equal [{ "email" => "a@snu.ac.kr", "public" => false }], JSON.parse(user.information)["email"]
  end

  test "set_identity_information writes over information of an unexpected shape" do
    UNEXPECTED_INFORMATION.each do |stored|
      user = User.new(information: stored)

      user.set_identity_information(bs_number: "2016-12345", email: "a@snu.ac.kr")

      assert_equal %w[2016-12345 a@snu.ac.kr], [user.bs_number, user.email], stored.inspect
    end
  end

  test "set_information writes over information of an unexpected shape" do
    UNEXPECTED_INFORMATION.each do |stored|
      user = User.new(information: stored)

      user.set_information(is_email_public: true, phone_number: "010-0000-0000", is_phone_number_public: false)

      assert_equal [{ "public" => true }], JSON.parse(user.information)["email"], stored.inspect
      assert_equal [{ "phone_number" => "010-0000-0000", "public" => false }],
                   JSON.parse(user.information)["phone_number"], stored.inspect
    end
  end

  test "set_information refuses the student number and the email" do
    user = User.new
    user.set_identity_information(bs_number: "2016-12345", email: "a@snu.ac.kr")
    stored = user.information

    assert_raises(ArgumentError) { user.set_information(bs_number: "2000-00000", is_email_public: true) }
    assert_raises(ArgumentError) { user.set_information(email: "other@example.com", is_email_public: true) }
    assert_raises(ArgumentError) { user.set_information({ is_email_public: true }) }

    assert_equal stored, user.information
    assert_equal %w[2016-12345 a@snu.ac.kr], [user.bs_number, user.email]
  end

  test "set_information with nothing to set writes over information of an unexpected shape" do
    UNEXPECTED_INFORMATION.each do |stored|
      user = User.new(information: stored)

      user.set_information

      assert_kind_of Hash, JSON.parse(user.information), stored.inspect
      assert_nil user.email, stored.inspect
    end
  end

  test "accounts may share a username" do
    twin = User.create!(username: "admin")
    variant = User.create!(username: "ADMIN")

    assert_equal 3, User.where(id: [users(:admin).id, twin.id, variant.id]).count
    assert users(:admin).update(name: "새이름")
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
