require 'test_helper'

class Api::V1::ProfileCommentsControllerTest < ActionController::TestCase
  test "[profile_comments#recommend] first recommendation succeeds" do
    set_access_token
    profile_comment = ProfileComment.create(
      writer: User.first,
      profile: Profile.last,
      content: "content"
    )
    post :recommend, params: {id: profile_comment.id}, format: :json
    assert_response :success
    post :recommend, params: {id: profile_comment.id}, format: :json
    assert_response :bad_request
  end
end
