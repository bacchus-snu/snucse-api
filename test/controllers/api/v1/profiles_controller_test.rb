require 'test_helper'

class Api::V1::ProfilesControllerTest < ActionController::TestCase
  setup do
    reset_search_index(Profile)
  end

  def client
    Elasticsearch::Model.client
  end

  def indexed_source(profile)
    client.get(index: Profile.index_name, id: profile.id)["_source"]
  end

  # The actions sent to the index while the block runs.
  def requests_to_the_index
    sent = []
    actions = %i[index update]
    actions.each do |action|
      client.define_singleton_method(action) do |*arguments, **options|
        sent << action
        super(*arguments, **options)
      end
    end
    yield
    sent
  ensure
    actions.each { |action| client.singleton_class.send(:remove_method, action) }
  end

  # Writing a profile's document fails when the index is away as the
  # profile is made, at a sign-in for one; the profile is edited all the same.
  test "[profiles#update] 검색 색인에 문서가 없는 프로필도 수정되고 문서가 다시 생긴다" do
    profile = profiles(:admin)
    client.delete(index: Profile.index_name, id: profile.id, refresh: true)
    set_access_token

    sent = requests_to_the_index do
      put :update, params: { id: "admin", description: "새 소개", renderingMode: "md" }, format: :json
    end

    assert_response :success
    assert_equal %i[update index], sent
    assert_equal ["새 소개", 2], [profile.reload.description, profile.rendering_mode]
    assert_equal ["새 소개", 2], indexed_source(profile).values_at("description", "rendering_mode")
  end

  test "[profiles#update] 검색 색인에 문서가 있는 프로필은 바뀐 값만 고친다" do
    profile = profiles(:admin)
    set_access_token

    sent = requests_to_the_index do
      put :update, params: { id: "admin", description: "새 소개", renderingMode: "md" }, format: :json
    end

    assert_response :success
    assert_equal %i[update], sent
    assert_equal ["새 소개", 2], indexed_source(profile).values_at("description", "rendering_mode")
  end
end
