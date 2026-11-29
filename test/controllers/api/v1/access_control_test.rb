require "test_helper"

# A user of the associate level may sign in, and sees a profile only when it
# follows it, and an article or a comment only when it follows a profile of
# the article. A refused check stops the action before anything is written
# and answers as a missing record does.
class Api::V1::AccessControlTest < ActionDispatch::IntegrationTest
  # How the application answers an error when it serves requests, so that an
  # action that fails shows as the 500 a member would get.
  SERVED = { "action_dispatch.show_exceptions" => :all, "action_dispatch.show_detailed_exceptions" => false }.freeze

  setup do
    @associate = User.create!(username: "associate", name: "준회원", level: User::LEVEL_ASSOCIATE)
    @token = ApiKey.create!(user: @associate).access_token
    @group = profiles(:_16)
    @article = Article.first
    @comment = Comment.first
    @profile_comment = ProfileComment.create!(writer: users(:admin), profile: @group, content: "프로필 댓글")
    @attachment = Attachment.create!(uploader: users(:admin), article: @article)
    @existing = Tag.create!(name: "existing", creator: users(:admin))
    ArticleTag.create!(article: @article, tag: @existing, writer: users(:admin))
    ProfileTag.create!(profile: @group, tag: @existing, writer: users(:admin))
    ImageTag.create!(attachment: @attachment, tag: @existing, writer: users(:admin), left: 1, top: 1, width: 1, height: 1)
    @upload = Tempfile.new(["access", ".txt"])
    @upload.write("첨부")
    @upload.flush
  end

  teardown do
    @upload.close!
  end

  def authorized(token = @token)
    { "Authorization" => "Token token=\"#{token}\"" }
  end

  def serving_requests
    config = Rails.application.env_config
    kept = SERVED.keys.to_h { |key| [key, config.fetch(key, :unset)] }
    config.merge!(SERVED)
    yield
  ensure
    kept.each { |key, value| value == :unset ? config.delete(key) : config[key] = value }
  end

  # Every action that checks access, with the request that reaches the check
  # and, for a user with access, the status it answers today.
  def actions
    image_tag = { attachmentId: @attachment.id, left: 10, top: 10, width: 10, height: 10 }
    [
      ["comments#index", :get, "/api/v1/comments", { articleId: @article.id }, 200],
      ["comments#replies", :get, "/api/v1/comments/replies", { parentCommentId: @comment.id }, 200],
      ["comments#show", :get, "/api/v1/comments/#{@comment.id}", {}, 200],
      ["comments#create", :post, "/api/v1/comments", { articleId: @article.id, content: "새 댓글" }, 201],
      ["comments#recommend", :post, "/api/v1/comments/#{@comment.id}/recommend", {}, 200],
      ["profile_comments#index", :get, "/api/v1/profile_comments", { profileId: @group.sid }, 200],
      ["profile_comments#replies", :get, "/api/v1/profile_comments/replies", { parentCommentId: @profile_comment.id }, 200],
      ["profile_comments#show", :get, "/api/v1/profile_comments/#{@profile_comment.id}", {}, 200],
      ["profile_comments#create", :post, "/api/v1/profile_comments", { profileId: @group.sid, content: "새 댓글" }, 201],
      ["profile_comments#recommend", :post, "/api/v1/profile_comments/#{@profile_comment.id}/recommend", {}, 200],
      ["articles#show", :get, "/api/v1/articles/#{@article.id}", {}, 200],
      ["articles#create", :post, "/api/v1/articles",
       { profileIds: @group.sid, title: "새 글", content: "내용", renderingMode: "text",
         files: [Rack::Test::UploadedFile.new(@upload.path, "text/plain")] }, 201],
      ["articles#add_tag", :post, "/api/v1/articles/#{@article.id}/add_tag", { tag: "new" }, 200],
      ["articles#destroy_tag", :post, "/api/v1/articles/#{@article.id}/destroy_tag", { tag: "existing" }, 200],
      ["articles#add_image_tag", :post, "/api/v1/articles/#{@article.id}/add_image_tag", image_tag.merge(tag: "new"), 200],
      ["articles#destroy_image_tag", :post, "/api/v1/articles/#{@article.id}/destroy_image_tag",
       { attachmentId: @attachment.id, tag: "existing" }, 200],
      ["articles#recommend", :post, "/api/v1/articles/#{@article.id}/recommend", {}, 200],
      ["profiles#show", :get, "/api/v1/profiles/#{@group.sid}", {}, 200],
      ["profiles#add_tag", :post, "/api/v1/profiles/#{@group.sid}/add_tag", { tag: "new" }, 200],
      ["profiles#destroy_tag", :post, "/api/v1/profiles/#{@group.sid}/destroy_tag", { tag: "existing" }, 200]
    ]
  end

  def uploaded_files
    Dir[Rails.root.join("uploads/**/*")].select { |path| File.file?(path) }.sort
  end

  # Everything the actions above could write.
  def written
    { rows: [Comment, ProfileComment, Activity, Article, ArticleTag, ImageTag, ProfileTag, Tag, Attachment,
             RecommendationCount, Follow].to_h { |model| [model.name, model.unscoped.count] },
      articles: Article.order(:id).pluck(:id, :title, :recommendation_count, :updated_at),
      comments: Comment.order(:id).pluck(:id, :recommendation_count),
      profile_comments: ProfileComment.order(:id).pluck(:id, :recommendation_count),
      profiles: Profile.unscoped.order(:id).pluck(:id, :updated_at),
      tags: Tag.order(:id).pluck(:id, :active),
      recommendations: $redis.keys("recommendation:*").sort,
      files: uploaded_files }
  end

  def request_each(headers)
    actions.map do |label, verb, path, params, _status|
      before = written
      serving_requests { process(verb, path, params: params, headers: headers) }
      [label, response.status, response.body, before == written]
    end
  end

  def test_an_associate_without_access_is_refused_before_anything_is_written
    answers = request_each(authorized)
    wrong = answers.reject { |_label, status, body, nothing_written| [status, body, nothing_written] == [404, "{}", true] }

    assert_empty wrong.map { |label, status, _body, nothing_written| "#{label}: #{status}#{' and wrote' unless nothing_written}" }
    assert_equal actions.size, answers.size
  end

  # Two profiles of which the associate follows one: the article is not
  # written to either.
  def test_an_article_is_refused_for_any_profile_without_access
    Follow.create!(user_id: @associate.id, profile_id: @group.id)
    before = written

    serving_requests do
      post "/api/v1/articles", headers: authorized,
                               params: { profileIds: "#{@group.sid},admin", title: "새 글", content: "내용", renderingMode: "text" }
    end

    assert_equal [404, "{}"], [response.status, response.body]
    assert_equal before, written
  end

  def test_an_associate_with_access_is_served_as_before
    Follow.create!(user_id: @associate.id, profile_id: @group.id)

    answers = request_each(authorized).map { |label, status| [label, status] }

    assert_equal actions.map { |label, *, status| [label, status] }, answers
    assert Comment.exists?(writer_id: @associate.id, content: "새 댓글"), "the associate's comment is stored"
    assert ImageTag.joins(:tag).exists?(writer_id: @associate.id, tags: { name: "new" }), "the image tag is stored"
  end

  def test_an_active_member_is_served_as_before
    answers = request_each(authorized(api_keys(:admin_key).access_token)).map { |label, status| [label, status] }

    assert_equal actions.map { |label, *, status| [label, status] }, answers
  end
end
