require 'test_helper'

# A record id, a count, a page number and a number of days reach the database
# and the search index as they are, so one they cannot take has to be refused
# at the door: 400, never a 500.
class Api::V1::BoundedIntegerParametersTest < ActionDispatch::IntegrationTest
  # Spellings that Integer() or the pagination would read as another number, or
  # refuse.
  GARBAGE = ["1.5", "1e3", "0x10", "", "5\n5", "x", "08", "09", "0008", "010", "007", "00", "+5", "+08", "-0"].freeze
  KINDS = {
    id: { bad: ["-1", "2147483648", "9" * 30, "-#{"9" * 30}"] + GARBAGE, good: ["0", "1", "2147483647"] },
    limit: { bad: ["-1", "1001", "9" * 30, "-#{"9" * 30}"] + GARBAGE, good: ["5", "10", "0", "1000"] },
    page: { bad: ["-1", "0", "1000001", "9" * 30, "-#{"9" * 30}"] + GARBAGE, good: ["1", "2"] },
    days: { bad: ["-1", "3651", "9" * 30, "-#{"9" * 30}"] + GARBAGE, good: ["0", "7", "3650"] }
  }.freeze

  setup do
    [Article, Comment, Profile, Tag].each { |model| reset_search_index(model) }
  end

  # name, path, the other parameters, and [kind, parameter] of each number.
  # These answer for any number inside its bounds.
  def lists
    [
      ["feeds#index", "/api/v1/feeds", {}, [[:limit, "limit"], [:id, "sinceId"], [:id, "maxId"]]],
      ["articles#index", "/api/v1/articles", {}, [[:limit, "limit"], [:id, "sinceId"], [:id, "maxId"]]],
      ["profiles#autocomplete", "/api/v1/profiles/autocomplete", { prefix: "a" }, [[:limit, "limit"]]],
      ["messages#index", "/api/v1/messages", { contactId: "other" },
       [[:limit, "limit"], [:id, "sinceId"], [:id, "maxId"]]],
      ["activities#index", "/api/v1/activities", {}, [[:limit, "limit"], [:page, "page"]]],
      ["search#index", "/api/v1/search", { q: "title" }, [[:limit, "limit"]]],
      ["search#article", "/api/v1/search/article", { q: "title" }, [[:limit, "limit"], [:page, "page"]]],
      ["search#comment", "/api/v1/search/comment", { q: "title" }, [[:limit, "limit"], [:page, "page"]]],
      ["search#profile", "/api/v1/search/profile", { q: "title" }, [[:limit, "limit"], [:page, "page"]]],
      ["search#tag", "/api/v1/search/tag", { q: "title" }, [[:limit, "limit"], [:page, "page"]]],
      ["tags#recent", "/api/v1/tags/recent", {}, [[:days, "offset"]]]
    ]
  end

  # verb, name, path, a request that passes, and [kind, parameter] of each
  # number. These name a record, so only the refusals are checked.
  def records
    article = Article.first.id
    survey = { articleId: article, title: "설문", showResultType: "public", isAnonymous: "false",
               endTime: "2030-02-01 09:00:00", content: [{ question: "하나", type: "select-one", choices: ["1"] }] }
    tag = { attachmentId: 1, tag: "tag", left: 1.0, top: 1.0, width: 1.0, height: 1.0 }
    [
      [:get, "comments#index", "/api/v1/comments", { articleId: article }, [[:id, "articleId"]]],
      [:get, "comments#replies", "/api/v1/comments/replies", { parentCommentId: 1 }, [[:id, "parentCommentId"]]],
      [:get, "profile_comments#replies", "/api/v1/profile_comments/replies", { parentCommentId: 1 },
       [[:id, "parentCommentId"]]],
      [:post, "comments#create", "/api/v1/comments", { articleId: article, content: "c" },
       [[:id, "articleId"], [:id, "parentCommentId"]]],
      [:post, "profile_comments#create", "/api/v1/profile_comments", { profileId: "_16", content: "c" },
       [[:id, "parentCommentId"]]],
      [:post, "surveys#create", "/api/v1/surveys", survey, [[:id, "articleId"]]],
      [:post, "articles#add_image_tag", "/api/v1/articles/#{article}/add_image_tag", tag, [[:id, "attachmentId"]]],
      [:post, "articles#destroy_image_tag", "/api/v1/articles/#{article}/destroy_image_tag",
       { attachmentId: 1, tag: "tag" }, [[:id, "attachmentId"]]]
    ]
  end

  def request_with(verb, path, params)
    headers = { "Authorization" => "Token token=\"#{api_keys(:admin_key).access_token}\"" }
    if verb == :get
      get path, params: params, headers: headers
    else
      process(verb, path, params: params, headers: headers, as: :json)
    end
  end

  def assert_refused(label, parameter)
    assert_response :bad_request, label
    assert_equal({ "errors" => { parameter => "invalid" } }, JSON.parse(response.body), label)
  end

  def test_numbers_outside_their_bounds_are_refused
    lists.each do |name, path, base, numbers|
      numbers.each do |kind, parameter|
        KINDS.fetch(kind)[:bad].each do |bad|
          request_with(:get, path, base.merge(parameter.to_sym => bad))

          assert_refused "#{name} #{parameter}=#{bad.inspect}", parameter
        end
      end
    end
    records.each do |verb, name, path, base, numbers|
      numbers.each do |kind, parameter|
        KINDS.fetch(kind)[:bad].each do |bad|
          request_with(verb, path, base.merge(parameter.to_sym => bad))

          assert_refused "#{name} #{parameter}=#{bad.inspect}", parameter
        end
      end
    end
  end

  def test_numbers_inside_their_bounds_are_served
    lists.each do |name, path, base, numbers|
      request_with(:get, path, base)
      assert_response :success, "#{name} without any number"

      numbers.each do |kind, parameter|
        KINDS.fetch(kind)[:good].each do |good|
          request_with(:get, path, base.merge(parameter.to_sym => good))

          assert_response :success, "#{name} #{parameter}=#{good}"
        end
      end
    end
  end

  def test_the_numbers_the_web_client_sends_are_served
    [["feeds#index", "/api/v1/feeds", { limit: 5 }], ["activities#index", "/api/v1/activities", { page: 1, limit: 10 }],
     ["search#article", "/api/v1/search/article", { q: "title", page: 1, limit: 10 }],
     ["search#comment", "/api/v1/search/comment", { q: "title", page: 2, limit: 10 }],
     ["profiles#autocomplete", "/api/v1/profiles/autocomplete", { prefix: "a", limit: 10 }]].each do |name, path, params|
      request_with(:get, path, params)

      assert_response :success, name
    end
  end

  def image_tag_request(attachment, overrides = {})
    article = Article.first
    request_with(:post, "/api/v1/articles/#{article.id}/add_image_tag",
                 { attachmentId: attachment.id, tag: "tag", left: 10, top: 20.5, width: 30, height: 40 }.merge(overrides))
  end

  def test_percentages_outside_their_bounds_are_refused
    attachment = Attachment.create!(uploader: users(:admin), article: Article.first)

    %i[left top width height].each do |name|
      ["-1", "-0.5", "100.5", "101", "9" * 40, "9" * 400, "-#{"9" * 400}", "1e2", "x", "", "5\n5"].each do |bad|
        assert_no_difference "ImageTag.count" do
          image_tag_request(attachment, name => bad)
        end

        assert_refused "#{name}=#{bad.inspect}", name.to_s
      end
    end
  end

  def test_percentages_inside_their_bounds_are_served
    attachment = Attachment.create!(uploader: users(:admin), article: Article.first)

    [{}, { left: 0, top: 0, width: 100, height: 100 }, { left: "0", top: "99.9", width: "12.25", height: "100" }].each do |shares|
      assert_difference "ImageTag.count", 1 do
        image_tag_request(attachment, shares)
      end

      assert_response :success, shares.inspect
    end
    stored = ImageTag.order(:id).map { |image_tag| image_tag.attributes.values_at("left", "top", "width", "height") }
    assert_equal [[10.0, 20.5, 30.0, 40.0], [0.0, 0.0, 100.0, 100.0], [0.0, 99.9, 12.25, 100.0]], stored
  end

  def test_a_page_beyond_what_the_search_index_serves_is_refused
    %w[article comment profile tag].each do |category|
      path = "/api/v1/search/#{category}"
      # A limit of 0 is no limit to the index: it answers with its default page size of 25.
      [{ page: 11, limit: 1000 }, { page: 1001, limit: 10 }, { page: 1_000_000, limit: 1000 },
       { page: 10_001, limit: 1 }, { page: 401, limit: 0 }, { page: 1_000_000, limit: 0 }].each do |window|
        request_with(:get, path, { q: "title" }.merge(window))

        assert_refused "#{category} #{window}", "page"
      end

      [{ page: 10, limit: 1000 }, { page: 1000, limit: 10 }, { page: 10_000, limit: 1 }, { page: 400, limit: 0 },
       { page: 1, limit: 1000 }].each do |window|
        request_with(:get, path, { q: "title" }.merge(window))

        assert_response :success, "#{category} #{window}"
      end
    end
  end
end
