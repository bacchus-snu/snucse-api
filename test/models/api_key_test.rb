require 'test_helper'

class ApiKeyTest < ActiveSupport::TestCase
  test "new keys expire after thirty days" do
    freeze_time do
      key = ApiKey.create!(user: users(:admin))

      assert_equal 30.days, ApiKey::LIFETIME
      assert_equal Time.current + 30.days, key.reload.expires_at
    end
  end

  test "an expired key is not usable" do
    key = api_keys(:expired_key)

    assert_not key.usable?
    assert_not_includes ApiKey.usable, key
  end

  test "a revoked key is not usable" do
    key = api_keys(:revoked_key)

    assert_not key.usable?
    assert_not_includes ApiKey.usable, key
  end

  test "a key without an expiry is not usable" do
    key = api_keys(:admin_key)
    key.update_columns(expires_at: nil)

    assert_not key.usable?
    assert_not_includes ApiKey.usable, key
  end

  test "a live key is usable" do
    key = api_keys(:admin_key)

    assert key.usable?
    assert_includes ApiKey.usable, key
  end

  test "a key expires once its time has passed" do
    key = ApiKey.create!(user: users(:admin))
    assert key.usable?

    travel_to key.expires_at + 1.second do
      assert_not key.usable?
      assert_not_includes ApiKey.usable, key
    end
  end
end
