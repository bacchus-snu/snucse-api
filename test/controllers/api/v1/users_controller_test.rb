require 'test_helper'

class Api::V1::UsersControllerTest < ActionController::TestCase
  test "[users#sign_up] 필수 parameter가 없는 경우 실패" do
    post :sign_up, params: {password: "password", name: "이름"}
    assert_response :bad_request
    post :sign_up, params: {username: "username", name: "이름"}
    assert_response :bad_request
    post :sign_up, params: {username: "username", password: "password"}
    assert_response :bad_request
  end

  test "[users#sign_up] 이미 가입한 username으로 가입 시도하는 경우 실패" do
    post :sign_up, params: {username: "admin", password: "password", name: "관리자"}
    assert_response :bad_request
  end

  test "[users#sign_up] 프로필이 없는 계정의 username으로 가입 시도하는 경우 실패" do
    User.create!(username: "waiting", level: 0)

    assert_no_difference "User.count" do
      post :sign_up, params: {username: "waiting", password: "password", name: "대기자"}
      assert_response :bad_request
      post :sign_up, params: {username: "Waiting", password: "password", name: "대기자"}
      assert_response :bad_request
    end
  end

  test "[users#sign_up] 이미 만들어진 프로필 sid로 가입 시도하는 경우 실패" do
    post :sign_up, params: {username: "_16", password: "_16", name: "16학번"}
    assert_response :bad_request
  end

  test "[users#sign_up] 가입 성공" do
    post :sign_up, params: {username: "username", password: "password", name: "가입자"}
    assert_response :success
  end

  test "[users#sign_in] 필수 parameter가 없는 경우 실패" do
    post :sign_in, params: {password: "password"}
    assert_response :bad_request
    post :sign_in, params: {username: "username"}
    assert_response :bad_request
  end

  test "[users#sign_in] 존재하지 않는 username으로 시도하면 실패" do
    post :sign_in, params: {username: "username", password: "password"}
    assert_response :forbidden
  end

  test "[users#sign_in] 비밀번호가 틀리면 실패" do
    post :sign_in, params: {username: "admin", password: "password"}
    assert_response :forbidden
  end

  test "[users#sign_in] 성공 시 access token을 전달" do
    post :sign_in, params: {username: "admin", password: "admin"}
    assert_response :success
    response = JSON.parse @response.body
    api_key = ApiKey.where(access_token: response["accessToken"]).first
    assert_not_nil api_key
    assert_equal api_key.user.username, "admin"
    assert_nil api_key.revoked_at
  end

  # --- users#me and users#update ------------------------------------------

  def stored_information(user = users(:admin))
    JSON.parse(user.reload.information)
  end

  def store_information(user = users(:admin), bs_number: "2020-10001", email: "gildong@snu.ac.kr", email_public: true,
                        phone_number: "010-1234-5678", phone_number_public: true, **others)
    user.set_identity_information(bs_number: bs_number, email: email)
    user.set_information(is_email_public: email_public, phone_number: phone_number,
                         is_phone_number_public: phone_number_public)
    user.information = JSON.generate(JSON.parse(user.information).merge(others.transform_keys(&:to_s)))
    user.save!
  end

  def test_me_includes_student_number_and_email
    store_information(email_public: false)
    set_access_token

    get :me, format: :json

    assert_response :success
    body = JSON.parse(@response.body)
    assert_equal "2020-10001", body["bsNumber"]
    assert_equal "gildong@snu.ac.kr", body["email"]
    assert_equal %w[bsNumber email id level name profileImageUri renderingMode username], body.keys.sort
    assert_equal [users(:admin).id, "admin", "관리자"], body.values_at("id", "username", "name")
  end

  def test_me_shows_null_for_identity_fields_the_account_lacks
    set_access_token

    get :me, format: :json
    assert_response :success
    body = JSON.parse(@response.body)
    assert body.key?("bsNumber") && body.key?("email")
    assert_nil body["bsNumber"]
    assert_nil body["email"]

    users(:admin).update_columns(information: JSON.generate("bs_number" => "", "email" => [{ "email" => "", "public" => false }]))
    get :me, format: :json
    body = JSON.parse(@response.body)
    assert_nil body["bsNumber"]
    assert_nil body["email"]
  end

  def test_update_ignores_student_number_and_email
    store_information
    set_access_token

    put :update, params: { bsNumber: "2021-00001", email: "someone@else.example", phoneNumber: "010-9999-8888" }

    assert_response :success
    information = stored_information
    assert_equal "2020-10001", information["bs_number"]
    assert_equal "gildong@snu.ac.kr", information["email"].first["email"]
    assert_equal "010-9999-8888", information["phone_number"].first["phone_number"]
    assert_equal "2020-10001", users(:admin).bs_number
    assert_equal "gildong@snu.ac.kr", users(:admin).email
  end

  def test_update_ignores_student_number_and_email_whatever_they_hold
    store_information
    set_access_token

    [{ bsNumber: "nonsense", email: "" }, { bsNumber: "", email: "not an address" }, { bsNumber: "2021-00001" },
     { email: "someone@else.example" }].each do |ignored|
      put :update, params: ignored.merge(birthday: "1999-12-31")

      assert_response :success, ignored.inspect
      assert_equal "2020-10001", users(:admin).reload.bs_number, ignored.inspect
      assert_equal "gildong@snu.ac.kr", users(:admin).email, ignored.inspect
      assert_equal Date.new(1999, 12, 31), users(:admin).birthday, ignored.inspect
    end
  end

  def test_update_ignores_identity_fields_of_an_account_without_any
    set_access_token

    put :update, params: { bsNumber: "2021-00001", email: "someone@else.example", isEmailPublic: "true" }

    assert_response :success
    assert_nil users(:admin).reload.bs_number
    assert_nil users(:admin).email
  end

  def test_update_applies_birthday_phone_and_switches_and_keeps_the_rest
    store_information(email_public: false, phone_number_public: false, homepage: "https://example.test")
    users(:admin).update_columns(is_birthday_public: false)
    set_access_token

    put :update, params: { birthday: "1999-12-31", phoneNumber: "02-123-4567", isBirthdayPublic: "true",
                           isEmailPublic: "true", isPhoneNumberPublic: "true" }

    assert_response :success
    user = users(:admin).reload
    assert_equal Date.new(1999, 12, 31), user.birthday
    assert user.is_birthday_public
    information = stored_information
    assert_equal [{ "email" => "gildong@snu.ac.kr", "public" => true }], information["email"]
    assert_equal [{ "phone_number" => "02-123-4567", "public" => true }], information["phone_number"]
    assert_equal "2020-10001", information["bs_number"]
    assert_equal "https://example.test", information["homepage"]
  end

  def test_update_can_turn_birthday_public_off
    set_access_token
    assert users(:admin).is_birthday_public

    put :update, params: { isBirthdayPublic: false }, as: :json

    assert_response :success
    assert_not users(:admin).reload.is_birthday_public
  end

  def test_update_reads_booleans_in_every_spelling
    switches = {
      isBirthdayPublic: ->(user) { user.is_birthday_public },
      isEmailPublic: ->(user) { JSON.parse(user.information)["email"].first["public"] },
      isPhoneNumberPublic: ->(user) { JSON.parse(user.information)["phone_number"].first["public"] }
    }
    spellings = { false => ["false", false, "0", 0], true => ["true", true, "1", 1] }
    set_access_token

    switches.each do |name, read|
      spellings.each do |meaning, forms|
        forms.each do |spelling|
          [true, false].each do |stored|
            [{ as: :json }, {}].each do |encoding|
              store_information(email_public: stored, phone_number_public: stored)
              users(:admin).update_columns(is_birthday_public: stored)

              put :update, params: { name => spelling }, **encoding

              assert_response :success, "#{name}: #{spelling.inspect} #{encoding}"
              assert_equal meaning, read.call(users(:admin).reload), "#{name}: #{spelling.inspect} #{encoding} over #{stored}"
            end
          end
        end
      end
    end
  end

  def test_update_keeps_switches_that_are_absent
    store_information(email_public: false, phone_number_public: true)
    users(:admin).update_columns(is_birthday_public: false)
    set_access_token

    put :update, params: { birthday: "1999-12-31" }

    assert_response :success
    user = users(:admin).reload
    assert_not user.is_birthday_public
    assert_equal false, stored_information["email"].first["public"]
    assert_equal true, stored_information["phone_number"].first["public"]

    users(:admin).update_columns(is_birthday_public: true)
    put :update, params: { isEmailPublic: true }, as: :json
    assert users(:admin).reload.is_birthday_public
    assert_equal true, stored_information["phone_number"].first["public"]
  end

  def test_update_keeps_birthday_and_phone_number_that_are_absent
    store_information(phone_number: "010-1234-5678")
    users(:admin).update_columns(birthday: Date.new(1990, 1, 1))
    set_access_token

    [{ isBirthdayPublic: false }, { isEmailPublic: false }, { isPhoneNumberPublic: false }].each do |only|
      put :update, params: only, as: :json

      assert_response :success, only.inspect
      assert_equal Date.new(1990, 1, 1), users(:admin).reload.birthday, only.inspect
      assert_equal "010-1234-5678", stored_information["phone_number"].first["phone_number"], only.inspect
      assert_equal "2020-10001", stored_information["bs_number"], only.inspect
    end
  end

  def test_update_refuses_a_switch_that_is_no_boolean
    store_information(email_public: false)
    set_access_token

    put :update, params: { isEmailPublic: "maybe", birthday: "1999-12-31" }

    assert_response :bad_request
    assert_equal false, stored_information["email"].first["public"]
    assert_nil users(:admin).reload.birthday
  end

  def test_update_refuses_a_birthday_that_is_no_date
    users(:admin).update_columns(birthday: Date.new(1990, 1, 1))
    set_access_token

    ["2020-13-45", "2020-02-30", "1999-12-31\n", "2020-01-01\n#{"x" * 200}"].each do |birthday|
      put :update, params: { birthday: birthday, phoneNumber: "010-1111-2222" }

      assert_response :bad_request, birthday.inspect
      assert_equal({ "errors" => { "birthday" => "invalid" } }, JSON.parse(@response.body), birthday.inspect)
      assert_equal Date.new(1990, 1, 1), users(:admin).reload.birthday, birthday.inspect
      assert_nil users(:admin).information, birthday.inspect
    end
  end

  def test_update_refuses_a_phone_number_that_is_more_than_a_phone_number
    store_information(phone_number: "010-1234-5678")
    set_access_token

    ["010-1111-2222\n<b>anything</b>", "x\n010-1111-2222", "010-1111-2222\n"].each do |phone_number|
      put :update, params: { phoneNumber: phone_number }

      assert_response :bad_request, phone_number.inspect
      assert_equal "010-1234-5678", stored_information["phone_number"].first["phone_number"], phone_number.inspect
    end
  end

  def test_update_needs_a_usable_token
    store_information
    [nil, "0123456789abcdef", api_keys(:revoked_key).access_token, api_keys(:expired_key).access_token].each do |token|
      set_access_token(token) if token
      put :update, params: { birthday: "1999-12-31" }
      assert_response :unauthorized, token.inspect
    end

    assert_nil users(:admin).reload.birthday
    assert_nil users(:other).reload.birthday
  end

  def test_update_works_for_an_account_whose_username_repeats
    User.create!(username: "admin", level: 2)
    User.create!(username: "ADMIN", level: 2)
    set_access_token

    put :update, params: { birthday: "1999-12-31" }

    assert_response :success
    assert_equal Date.new(1999, 12, 31), users(:admin).reload.birthday
  end

  # A request reads its account before it waits for the lock, so what the
  # sign-in wrote meanwhile has to be read again under the lock.
  def test_update_does_not_put_back_what_a_sign_in_wrote_in_between
    store_information(bs_number: "2019-00001", email: "old@snu.ac.kr", email_public: false)
    claims = { "student_id" => "2020-10001", "email" => "new@snu.ac.kr", "name" => "새이름" }
    admin = users(:admin)
    @controller.define_singleton_method(:check_api_key) do
      super()
      SnucseId::Accounts.sync_profile_fields!(User.find(admin.id), claims)
    end
    set_access_token

    put :update, params: { isEmailPublic: "true", phoneNumber: "010-1111-2222" }

    assert_response :success
    information = stored_information
    assert_equal "2020-10001", information["bs_number"]
    assert_equal [{ "email" => "new@snu.ac.kr", "public" => true }], information["email"]
    assert_equal "010-1111-2222", information["phone_number"].first["phone_number"]
    assert_equal "새이름", admin.reload.name
  end
end
