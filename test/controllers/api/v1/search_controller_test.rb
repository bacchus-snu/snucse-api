require 'test_helper'

class Api::V1::SearchControllerTest < ActionDispatch::IntegrationTest
  PATHS = ["/api/v1/search", "/api/v1/search/article", "/api/v1/search/comment", "/api/v1/search/profile",
           "/api/v1/search/tag"].freeze

  setup do
    [Article, Comment, Profile, Tag].each { |model| reset_search_index(model) }
  end

  def search(path, query, params = {})
    get path, params: { q: query }.merge(params),
              headers: { "Authorization" => "Token token=\"#{api_keys(:admin_key).access_token}\"" }
  end

  # The index refuses these as a query; the keyword is what is wrong.
  def test_a_query_the_index_cannot_parse_answers_400
    PATHS.each do |path|
      ["(", "AND", "\"unbalanced", "title AND", "title:(", "[1 TO", "a)", "\\"].each do |query|
        search(path, query)

        assert_response :bad_request, "#{path} q=#{query.inspect}"
        assert_equal({ "errors" => { "q" => "invalid" } }, JSON.parse(response.body), "#{path} q=#{query.inspect}")
      end
    end
  end

  def logged
    output = StringIO.new
    logger = ActiveSupport::Logger.new(output, level: Logger::WARN)
    Rails.logger.broadcast_to(logger)
    yield
    output.string
  ensure
    Rails.logger.stop_broadcasting_to(logger)
  end

  def test_the_refusal_of_the_index_is_logged_as_a_warning
    PATHS.each do |path|
      output = logged { search(path, "(") }

      assert_response :bad_request, path
      assert_match(/Search index refused the request: Elastic::Transport::Transport::Errors::BadRequest: \[400\]/,
                   output, path)
      assert_operator output.lines.grep(/Search index refused/).first.size, :<, 700, path
    end

    assert_no_match(/Search index refused/, logged { search("/api/v1/search", "title") })
  end

  def test_a_query_the_index_parses_keeps_its_results
    ["title", "title AND content", "title OR nothing", "\"title\"", "titl*", "title content", "content:content",
     "NOT nothing", "title~1", "(title)"].each do |query|
      search("/api/v1/search", query)
      assert_response :success, query
      assert_equal 1, JSON.parse(response.body).dig("articles", "count"), query

      search("/api/v1/search/article", query)
      assert_response :success, query
      assert_equal 1, JSON.parse(response.body).dig("articles", "count"), query
    end

    search("/api/v1/search/article", "nothing")
    assert_response :success
    assert_equal 0, JSON.parse(response.body).dig("articles", "count")
  end

  def test_the_search_without_a_limit_serves_six
    7.times do |index|
      Article.create!(writer: users(:admin), profiles: [profiles(:_16)], title: "many #{index}", content: "many",
                      rendering_mode: 1)
    end
    reset_search_index(Article)

    search("/api/v1/search", "many")

    assert_response :success
    assert_equal 7, JSON.parse(response.body).dig("articles", "count")
    assert_equal 6, JSON.parse(response.body).dig("articles", "data").size
  end
end
