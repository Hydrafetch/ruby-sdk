require "minitest/autorun"
require "json"
require "hydrafetch"
require_relative "stub_server"

class ClientTest < Minitest::Test
  def teardown
    @server&.stop
  end

  def serving(&handler)
    @server = StubServer.new(&handler)
    @requests = @server.requests
    @server
  end

  def responding(status = 200, payload = { "success" => true, "data" => {} }, **client_options)
    server = serving { |_req| [status, JSON.generate(payload)] }
    Hydrafetch::Client.new("hf_test", base_url: server.base_url, max_retries: 0, **client_options)
  end

  def test_sends_api_key_header_and_never_bearer
    client = responding(200, { "success" => true, "data" => { "markdown" => "# hi" } })
    client.scrape("https://example.com")

    headers = @requests.first.headers
    assert_equal "hf_test", headers["x-api-key"]
    assert_nil headers["authorization"]
  end

  def test_requires_a_key
    original = ENV.delete("HYDRAFETCH_API_KEY")
    error = assert_raises(Hydrafetch::Error) { Hydrafetch::Client.new(nil) }
    assert_equal "MISSING_API_KEY", error.code
  ensure
    ENV["HYDRAFETCH_API_KEY"] = original if original
  end

  def test_unwraps_the_data_envelope
    client = responding(200, { "success" => true, "data" => { "markdown" => "# hi" } })
    assert_equal "# hi", client.scrape("https://example.com")["markdown"]
  end

  def test_options_ride_alongside_the_url
    client = responding
    client.scrape("https://example.com", formats: ["markdown"], preferStructure: true)

    body = @requests.first.body
    assert_equal "https://example.com", body["url"]
    assert_equal ["markdown"], body["formats"]
    assert_equal true, body["preferStructure"]
  end

  def test_nil_options_are_dropped
    client = responding
    client.scrape("https://example.com", timeout: nil, blockAds: true)

    body = @requests.first.body
    refute body.key?("timeout")
    assert_equal true, body["blockAds"]
  end

  def test_a_single_extract_url_becomes_a_list
    client = responding
    client.extract("https://example.com", prompt: "price")
    assert_equal ["https://example.com"], @requests.first.body["urls"]
  end

  def test_brand_sends_the_domain_as_a_query_parameter
    client = responding
    client.brand("stripe.com")

    assert_equal({ "domain" => "stripe.com" }, @requests.first.query)
    assert_nil @requests.first.body
  end

  def test_brand_sends_include_and_max_age
    client = responding
    client.brand("stripe.com", include: ["styleguide"], maxAge: 0)

    assert_includes @requests.first.raw_query, "include=styleguide"
    query = @requests.first.query
    assert_equal "stripe.com", query["domain"]
    assert_equal "styleguide", query["include"]
    assert_equal "0", query["maxAge"]
  end

  def test_scrape_passes_the_images_format_through
    client = responding
    client.scrape("https://example.com", formats: ["markdown", "images"])
    assert_equal ["markdown", "images"], @requests.first.body["formats"]
  end

  def test_error_carries_code_status_and_request_id
    client = responding(401, {
      "success" => false,
      "error" => { "code" => "UNAUTHORIZED", "message" => "Invalid API key" },
      "meta" => { "requestId" => "abc" }
    })
    error = assert_raises(Hydrafetch::Error) { client.scrape("https://example.com") }
    assert_equal "UNAUTHORIZED", error.code
    assert_equal 401, error.status
    assert_equal "abc", error.request_id
    assert error.auth?
  end

  def test_status_classification
    {
      401 => :auth?,
      402 => :out_of_credits?,
      422 => :invalid_request?,
      429 => :retryable?,
      503 => :retryable?
    }.each do |status, predicate|
      client = responding(status, { "success" => false, "error" => { "message" => "x" } })
      error = assert_raises(Hydrafetch::Error) { client.scrape("https://example.com") }
      assert error.public_send(predicate), "status #{status} should answer #{predicate}"
    end
  end

  def test_does_not_retry_validation_failures
    calls = 0
    server = serving do |_req|
      calls += 1
      [422, JSON.generate({ "success" => false, "error" => { "message" => "bad url" } })]
    end
    client = Hydrafetch::Client.new("hf_test", base_url: server.base_url, max_retries: 3)

    assert_raises(Hydrafetch::Error) { client.scrape("nope") }
    assert_equal 1, calls
  end

  def test_retries_server_errors
    calls = 0
    server = serving do |_req|
      calls += 1
      if calls < 3
        [503, JSON.generate({ "success" => false, "error" => { "message" => "upstream" } })]
      else
        [200, JSON.generate({ "success" => true, "data" => { "markdown" => "ok" } })]
      end
    end
    client = Hydrafetch::Client.new("hf_test", base_url: server.base_url, max_retries: 3)

    assert_equal "ok", client.scrape("https://example.com")["markdown"]
    assert_equal 3, calls
  end

  def test_submit_batch_says_which_urls_were_skipped
    client = responding(201, { "batchId" => "b_1", "status" => "queued", "invalidUrls" => ["htps//a"] })
    accepted = client.submit_batch(["https://a.example", "htps//a"])

    assert_equal ["b_1", ["htps//a"]], accepted.values_at("batchId", "invalidUrls")
  end

  def test_cancel_sends_delete_on_the_job_id
    client = responding(200, { "success" => true, "data" => { "status" => "cancelled" } })
    results = [client.cancel_crawl("c_1"), client.cancel_batch("b_1")]

    assert_equal ["cancelled", "cancelled"], results.map { |r| r["status"] }
    assert_equal [["DELETE", "/v1/web/crawl/c_1"], ["DELETE", "/v1/web/batch/b_1"]],
                 @requests.map { |r| [r.method, r.path] }
  end

  def test_batch_id_comes_from_the_top_level
    client = responding(201, { "batchId" => "b_1", "status" => "pending" })
    assert_equal "b_1", client.start_batch(["https://a.example"])
  end

  def test_per_page_options_nest_under_scrape_options
    client = responding(201, { "batchId" => "b_1" })
    client.start_batch(["https://a.example"], scrapeOptions: { formats: ["markdown"] })

    body = @requests.first.body
    assert_equal({ "formats" => ["markdown"] }, body["scrapeOptions"])
    refute body.key?("formats")
  end

  def test_polls_progress_only_then_collects_every_page
    statuses = ["pending", "running", "completed"]
    pages_at = { "0" => [["a", "b"], 2], "2" => [["c"], nil] }
    reads = []
    server = serving do |req|
      if req.method == "POST"
        [201, JSON.generate({ "batchId" => "b_1" })]
      else
        reads << req.query
        if req.query["limit"] == "0"
          data = { "status" => statuses.shift || "completed", "pages" => [] }
        else
          pages, following = pages_at.fetch(req.query.fetch("offset", "0"))
          data = { "status" => "completed", "pages" => pages, "nextOffset" => following }
        end
        [200, JSON.generate({ "success" => true, "data" => data })]
      end
    end
    client = Hydrafetch::Client.new("hf_test", base_url: server.base_url, max_retries: 0)

    seen = []
    job = client.batch(["https://a.example"], poll_interval: 0.01,
                       on_progress: ->(j) { seen << j["status"] })

    assert_equal ["a", "b", "c"], job["pages"]
    assert_nil job["nextOffset"]
    assert_equal ["pending", "running", "completed"], seen
    assert_equal ["0", "0", "0"], reads.first(3).map { |q| q["limit"] }
    assert_equal ["0", "2"], reads.drop(3).map { |q| q["offset"] }
  end

  def test_polling_times_out
    server = serving do |req|
      if req.method == "POST"
        [201, JSON.generate({ "batchId" => "b_1" })]
      else
        [200, JSON.generate({ "success" => true, "data" => { "status" => "running" } })]
      end
    end
    client = Hydrafetch::Client.new("hf_test", base_url: server.base_url, max_retries: 0)

    assert_raises(Hydrafetch::TimeoutError) do
      client.batch(["https://a.example"], poll_interval: 0.01, job_timeout: 0.02)
    end
  end

  def test_rate_result_posts_the_rating_for_the_last_request
    server = serving do |req|
      if req.path == "/v1/web/feedback"
        [200, JSON.generate({ "success" => true, "data" => { "id" => "f1", "requestId" => "r1", "rating" => "bad" } })]
      else
        [200, JSON.generate({ "success" => true, "data" => {} }), { "X-Request-Id" => "r1" }]
      end
    end
    client = Hydrafetch::Client.new("hf_test", base_url: server.base_url, max_retries: 0)
    client.scrape("https://example.com")
    assert_equal "r1", client.last_request_id

    out = client.rate_result("bad", request_id: client.last_request_id, reasons: ["missing_content"], note: "no prices")

    assert_equal "f1", out["id"]
    assert_equal({ "requestId" => "r1", "rating" => "bad", "reasons" => ["missing_content"], "note" => "no prices" },
                 @requests.last.body)
  end

  def test_rate_result_by_url_and_needs_a_target
    client = responding(200, { "success" => true, "data" => { "id" => "f2" } })
    client.rate_result("good", url: "https://example.com")
    assert_equal({ "url" => "https://example.com", "rating" => "good" }, @requests.last.body)
    assert_raises(Hydrafetch::Error) { client.rate_result("good") }
  end

  def test_search_jobs_posts_the_query_and_returns_the_list
    client = responding(200, { "success" => true, "data" => [{ "title" => "Data Engineer", "domain" => "acme.com" }] })
    jobs = client.search_jobs("data engineer", location: "Berlin", limit: 20, remoteOnly: nil)
    assert_equal "Data Engineer", jobs.first["title"]
    assert_equal "/v1/web/index/jobs/search", @requests.last.path
    assert_equal({ "query" => "data engineer", "location" => "Berlin", "limit" => 20 }, @requests.last.body)
  end

  def test_hiring_changes_takes_one_domain_or_many_and_a_time
    client = responding(200, { "success" => true, "data" => [] })
    client.hiring_changes("stripe.com", Time.utc(2026, 10, 1))
    assert_equal "/v1/web/index/jobs/changes", @requests.last.path
    assert_equal({ "domains" => ["stripe.com"], "since" => "2026-10-01T00:00:00Z" }, @requests.last.body)
    client.hiring_changes(%w[a.com b.com], "2026-10-01", includeDescriptions: true)
    assert_equal({ "domains" => %w[a.com b.com], "since" => "2026-10-01", "includeDescriptions" => true },
                 @requests.last.body)
  end

  def test_news_posts_the_query_and_window
    found = { "query" => "acme raises", "status" => "ok", "results" => [{ "title" => "Acme raises $10M" }] }
    client = responding(200, { "success" => true, "data" => found })
    news = client.news("acme raises", timeRange: "day", limit: 5, country: nil)
    assert_equal "ok", news["status"]
    assert_equal "/v1/web/news", @requests.last.path
    assert_equal({ "query" => "acme raises", "timeRange" => "day", "limit" => 5 }, @requests.last.body)
  end

  def accepted_then(job)
    server = serving do |req|
      if req.path.start_with?("/v1/web/jobs/")
        [200, JSON.generate(job)]
      else
        [202, JSON.generate({ "jobId" => "j-1", "status" => "running", "poll" => "/v1/web/jobs/j-1" })]
      end
    end
    client = Hydrafetch::Client.new("hf_test", base_url: server.base_url, max_retries: 0)
    client.call_job_poll = 0
    client
  end

  def test_a_202_is_followed_until_the_job_completes
    client = accepted_then({ "jobId" => "j-1", "status" => "completed",
                             "result" => { "data" => { "markdown" => "# hi" } } })

    assert_equal({ "markdown" => "# hi" }, client.scrape("https://example.com"))
    assert_equal "/v1/web/jobs/j-1", @requests.last.path
  end

  def test_waits_for_retry_after_before_retrying
    calls = 0
    server = serving do |_req|
      calls += 1
      if calls == 1
        [429, JSON.generate({ "success" => false, "error" => { "message" => "slow" } }), { "Retry-After" => "7" }]
      else
        [200, JSON.generate({ "success" => true, "data" => { "markdown" => "ok" } })]
      end
    end
    client = Hydrafetch::Client.new("hf_test", base_url: server.base_url, max_retries: 2)
    slept = []
    client.define_singleton_method(:sleep) { |seconds| slept << seconds }

    assert_equal({ "markdown" => "ok" }, client.scrape("https://example.com"))
    assert_equal [7], slept
  end

  def test_raises_at_once_when_asked_to_wait_too_long
    calls = 0
    server = serving do |_req|
      calls += 1
      [503, JSON.generate({ "success" => false,
                            "error" => { "message" => "later", "details" => { "retryAfterSeconds" => 900 } } })]
    end
    client = Hydrafetch::Client.new("hf_test", base_url: server.base_url, max_retries: 3)

    err = assert_raises(Hydrafetch::Error) { client.scrape("https://example.com") }
    assert_equal 900, err.retry_after
    assert_equal 1, calls
  end

  def test_a_failed_job_is_never_started_again
    posts = 0
    server = serving do |req|
      if req.path.start_with?("/v1/web/jobs/")
        [200, JSON.generate({ "jobId" => "j-1", "status" => "failed",
                              "error" => { "code" => "SERVICE_UNAVAILABLE", "message" => "walled", "status" => 503 } })]
      else
        posts += 1
        [202, JSON.generate({ "jobId" => "j-1", "status" => "running", "poll" => "/v1/web/jobs/j-1" })]
      end
    end
    client = Hydrafetch::Client.new("hf_test", base_url: server.base_url, max_retries: 2)
    client.call_job_poll = 0

    assert_raises(Hydrafetch::Error) { client.search("q") }
    assert_equal 1, posts
  end

  def test_reuses_one_idempotency_key_across_retries
    keys = []
    server = serving do |req|
      keys << req.headers["idempotency-key"]
      if keys.size == 1
        [503, JSON.generate({ "success" => false, "error" => { "message" => "busy" } })]
      else
        [200, JSON.generate({ "success" => true, "data" => { "markdown" => "ok" } })]
      end
    end
    client = Hydrafetch::Client.new("hf_test", base_url: server.base_url, max_retries: 2)
    client.define_singleton_method(:sleep) { |_s| nil }
    2.times { client.scrape("https://example.com") }

    assert_equal 3, keys.size
    refute_nil keys[0]
    assert_equal keys[0], keys[1]
    refute_equal keys[1], keys[2]
  end

  def test_a_failed_job_raises_the_error_the_call_would_have
    client = accepted_then({ "jobId" => "j-1", "status" => "failed",
                             "error" => { "code" => "SERVICE_UNAVAILABLE", "message" => "walled", "status" => 503 } })

    err = assert_raises(Hydrafetch::Error) { client.search("q") }
    assert_equal "SERVICE_UNAVAILABLE", err.code
    assert_equal 503, err.status
  end

  def test_create_monitor_sends_schedule_targets_and_goal
    client = responding(201, { "success" => true, "data" => { "id" => "mon_1" } })
    out = client.create_monitor(
      "Pricing",
      [{ type: "pages", urls: ["https://acme.com/pricing"], goal: "the price drops" }],
      every: "1h",
      email: "daily"
    )

    assert_equal({ "id" => "mon_1" }, out)
    assert_equal ["POST", "/v1/web/monitors"], [@requests.first.method, @requests.first.path]
    assert_equal({ "every" => "1h" }, @requests.first.body["schedule"])
    assert_equal "the price drops", @requests.first.body["targets"].first["goal"]
    assert_equal "daily", @requests.first.body["email"]
  end

  def test_update_monitor_patches_and_nests_every_under_schedule
    client = responding(200, { "success" => true, "data" => { "id" => "mon_1" } })
    client.update_monitor("mon_1", every: "1d", status: "paused")

    assert_equal ["PATCH", "/v1/web/monitors/mon_1"], [@requests.first.method, @requests.first.path]
    assert_equal({ "schedule" => { "every" => "1d" }, "status" => "paused" }, @requests.first.body)
  end

  def test_monitor_routes
    client = responding(200, { "success" => true, "data" => [] })
    client.list_monitors(limit: 10, offset: 20)
    client.run_monitor("mon_1")
    client.list_monitor_checks("mon_1", limit: 5)
    client.get_monitor_check("mon_1", "chk_1")

    assert_equal [
      ["GET", "/v1/web/monitors", { "limit" => "10", "offset" => "20" }],
      ["POST", "/v1/web/monitors/mon_1/run", {}],
      ["GET", "/v1/web/monitors/mon_1/checks", { "limit" => "5" }],
      ["GET", "/v1/web/monitors/mon_1/checks/chk_1", {}]
    ], @requests.map { |r| [r.method, r.path, r.query] }
  end

  def test_delete_monitor_returns_nil_on_an_empty_204
    client = responding(204, nil)
    assert_nil client.delete_monitor("mon_1")
    assert_equal ["DELETE", "/v1/web/monitors/mon_1"], [@requests.first.method, @requests.first.path]
  end

  def test_enrich_company_by_domain_or_linkedin_page
    company = { "id" => "org_1", "domain" => "stripe.com", "name" => "Stripe" }
    client = responding(200, { "success" => true, "data" => { "company" => company, "enriching" => false } })
    assert_equal({ "company" => company, "enriching" => false }, client.enrich_company("stripe.com"))
    client.enrich_company(linkedin: "https://www.linkedin.com/company/stripe/")
    assert_equal "/v1/web/companies/enrich", @requests.first.path
    assert_equal({ "domain" => "stripe.com" }, @requests.first.query)
    assert_equal({ "linkedin" => "https://www.linkedin.com/company/stripe/" }, @requests.last.query)
  end

  def test_a_company_that_cannot_be_found_is_nil
    client = responding(200, { "success" => true, "data" => nil, "meta" => { "requestId" => "req_1" } })
    assert_nil client.enrich_company("nobody.example")
  end

  def test_search_companies_posts_the_filters_and_returns_the_page
    page = { "results" => [{ "domain" => "acme.de" }], "nextCursor" => "eyJvIjoxfQ", "total" => 184 }
    client = responding(200, { "success" => true, "data" => page })
    assert_equal page, client.search_companies(query: "payroll", countries: ["DE"], includeTotal: true, cursor: nil)
    assert_equal "/v1/web/companies/search", @requests.last.path
    assert_equal({ "query" => "payroll", "countries" => ["DE"], "includeTotal" => true }, @requests.last.body)
  end

  def test_resolve_company_sends_the_name_with_its_hints_and_returns_the_candidates
    candidates = [{ "company" => { "domain" => "stripe.com" }, "score" => 1, "matchedOn" => ["domain"] }]
    client = responding(200, { "success" => true, "data" => { "candidates" => candidates } })
    assert_equal candidates, client.resolve_company("Stripe", country: "US", domain: nil)
    assert_equal "/v1/web/companies/resolve", @requests.last.path
    assert_equal({ "name" => "Stripe", "country" => "US" }, @requests.last.body)
  end

  def test_search_investors_posts_the_filters_and_returns_the_page
    page = { "results" => [{ "id" => "inv_1", "kind" => "investor" }], "nextCursor" => "eyJvIjoxfQ", "total" => 96 }
    client = responding(200, { "success" => true, "data" => page })
    assert_equal page, client.search_investors(types: ["vc"], sort: "portfolioSize", lastInvestedAfter: "2026-01-01", cursor: nil)
    assert_equal ["POST", "/v1/web/investors/search"], [@requests.last.method, @requests.last.path]
    assert_equal({ "types" => ["vc"], "sort" => "portfolioSize", "lastInvestedAfter" => "2026-01-01" }, @requests.last.body)
  end

  def test_get_investor_reads_one_investor_and_nil_for_an_unknown_id
    investor = { "id" => "inv_1", "kind" => "company", "portfolio" => { "companies" => 3 } }
    client = responding(200, { "success" => true, "data" => { "investor" => investor } })
    assert_equal({ "investor" => investor }, client.get_investor("inv_1"))
    assert_equal ["GET", "/v1/web/investors/inv_1"], [@requests.last.method, @requests.last.path]
    missing = responding(200, { "success" => true, "data" => nil })
    assert_nil missing.get_investor("nobody")
  end

  def test_investor_portfolio_sends_the_cursor_and_limit
    page = { "companies" => [{ "company" => { "id" => "org_1", "domain" => "northwind.ai" }, "rounds" => 2 }], "nextCursor" => nil, "total" => 1 }
    client = responding(200, { "success" => true, "data" => page })
    assert_equal page, client.investor_portfolio("inv_1", cursor: "eyJvIjoxMH0", limit: 25)
    assert_equal "/v1/web/investors/inv_1/portfolio", @requests.first.path
    assert_equal({ "cursor" => "eyJvIjoxMH0", "limit" => "25" }, @requests.first.query)
    client.investor_portfolio("inv_1")
    assert_equal({}, @requests.last.query)
  end
end
