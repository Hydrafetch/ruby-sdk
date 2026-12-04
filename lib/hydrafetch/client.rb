require "json"
require "securerandom"
require "net/http"
require "time"
require "uri"

require_relative "errors"

module Hydrafetch
  class Client
    DEFAULT_BASE_URL = "https://api.hydrafetch.com".freeze
    DEFAULT_TIMEOUT = 120
    DEFAULT_MAX_RETRIES = 2
    TERMINAL_STATUSES = %w[completed failed cancelled].freeze
    ACCEPTED = 202
    CALL_JOB_TIMEOUT = 330
    CALL_JOB_POLL = 2
    MAX_RETRY_WAIT = 30
    BACKOFF_CAP = 8.0
    TRANSPORT_ERRORS = [SocketError, IOError, SystemCallError].freeze

    attr_writer :call_job_poll

    attr_reader :base_url, :last_request_id

    def initialize(api_key = nil, base_url: DEFAULT_BASE_URL, timeout: DEFAULT_TIMEOUT,
                   max_retries: DEFAULT_MAX_RETRIES)
      @api_key = api_key || ENV["HYDRAFETCH_API_KEY"]
      if @api_key.nil? || @api_key.empty?
        raise Error.new(
          "No API key. Pass one to Hydrafetch::Client.new or set HYDRAFETCH_API_KEY. " \
          "Create a key at https://app.hydrafetch.com.",
          code: "MISSING_API_KEY", status: 401
        )
      end
      @base_url = base_url.chomp("/")
      @timeout = timeout
      @max_retries = max_retries
    end

    def scrape(url, **options)
      post("/v1/web/scrape", { url: url }.merge(compact(options)))
    end

    def rate_result(rating, request_id: nil, url: nil, reasons: nil, note: nil)
      if request_id.nil? && url.nil?
        raise Error.new("Pass request_id: or url: to say which result you are rating.",
                        code: "VALIDATION_ERROR", status: 400)
      end

      post("/v1/web/feedback", compact(requestId: request_id, url: url, rating: rating,
                                        reasons: reasons, note: note))
    end

    def markdown(url, **options)
      scrape(url, formats: ["markdown"], **options)["markdown"]
    end

    def map(url, **options)
      post("/v1/web/map", { url: url }.merge(compact(options)))
    end

    def search(query, **options)
      post("/v1/web/search", { query: query }.merge(compact(options)))
    end

    def news(query, **options)
      post("/v1/web/news", { query: query }.merge(compact(options)))
    end

    def search_jobs(query, **options)
      post("/v1/web/index/jobs/search", { query: query }.merge(compact(options)))
    end

    def hiring_changes(domains, since, **options)
      list = domains.is_a?(String) ? [domains] : domains.to_a
      at = since.respond_to?(:iso8601) ? since.iso8601 : since
      post("/v1/web/index/jobs/changes", { domains: list, since: at }.merge(compact(options)))
    end

    def enrich_company(domain = nil, linkedin: nil)
      get("/v1/web/companies/enrich", { domain: domain, linkedin: linkedin })
    end

    def search_companies(**filters)
      post("/v1/web/companies/search", compact(filters))
    end

    def resolve_company(name, **hints)
      post("/v1/web/companies/resolve", { name: name }.merge(compact(hints)))["candidates"]
    end

    def search_investors(**filters)
      post("/v1/web/investors/search", compact(filters))
    end

    def get_investor(id)
      get("/v1/web/investors/#{escape(id)}")
    end

    def investor_portfolio(id, cursor: nil, limit: nil)
      get("/v1/web/investors/#{escape(id)}/portfolio", { cursor: cursor, limit: limit })
    end

    def extract(urls, **options)
      list = urls.is_a?(String) ? [urls] : urls.to_a
      post("/v1/web/extract", { urls: list }.merge(compact(options)))
    end

    def brand(domain)
      get("/v1/web/brand", domain: domain)
    end

    def logo(domain, **options)
      get("/v1/web/brand/logo", { domain: domain }.merge(compact(options)))
    end

    def styleguide(domain_or_url, **options)
      key = domain_or_url.match?(%r{\Ahttps?://}i) ? :url : :domain
      get("/v1/web/styleguide", { key => domain_or_url }.merge(compact(options)))
    end

    def screenshot(url, **options)
      post("/v1/web/screenshot", { url: url }.merge(compact(options)))
    end

    def images(url, **options)
      post("/v1/web/images", { url: url }.merge(compact(options)))
    end

    def links(url, **options)
      post("/v1/web/links", { url: url }.merge(compact(options)))
    end

    def start_crawl(url, **options)
      job_id(post("/v1/web/crawl", { url: url }.merge(compact(options))), "crawlId")
    end

    def crawl_status(id, offset: nil, limit: nil)
      get("/v1/web/crawl/#{escape(id)}", { offset: offset, limit: limit })
    end

    def start_batch(urls, **options)
      submit_batch(urls, **options)["batchId"]
    end

    def submit_batch(urls, **options)
      payload = post("/v1/web/batch", { urls: urls.to_a }.merge(compact(options)))
      payload.merge("batchId" => job_id(payload, "batchId"))
    end

    def batch_status(id, offset: nil, limit: nil)
      get("/v1/web/batch/#{escape(id)}", { offset: offset, limit: limit })
    end

    def cancel_crawl(id)
      request(Net::HTTP::Delete, "/v1/web/crawl/#{escape(id)}")
    end

    def cancel_batch(id)
      request(Net::HTTP::Delete, "/v1/web/batch/#{escape(id)}")
    end

    def create_monitor(name, targets, every:, **options)
      post("/v1/web/monitors", { name: name, schedule: { every: every }, targets: targets.to_a }.merge(compact(options)))
    end

    def list_monitors(limit: nil, offset: nil)
      get("/v1/web/monitors", { limit: limit, offset: offset })
    end

    def get_monitor(id)
      get("/v1/web/monitors/#{escape(id)}")
    end

    def update_monitor(id, every: nil, **changes)
      body = compact(changes)
      body[:schedule] = { every: every } if every
      request(Net::HTTP::Patch, "/v1/web/monitors/#{escape(id)}", body: body)
    end

    def delete_monitor(id)
      request(Net::HTTP::Delete, "/v1/web/monitors/#{escape(id)}")
      nil
    end

    def run_monitor(id)
      post("/v1/web/monitors/#{escape(id)}/run", nil)
    end

    def list_monitor_checks(id, limit: nil, offset: nil)
      get("/v1/web/monitors/#{escape(id)}/checks", { limit: limit, offset: offset })
    end

    def get_monitor_check(id, check_id)
      get("/v1/web/monitors/#{escape(id)}/checks/#{escape(check_id)}")
    end

    def crawl(url, poll_interval: 2, job_timeout: 300, on_progress: nil, **options)
      id = start_crawl(url, **options)
      wait(poll_interval, job_timeout, on_progress) { |**page| crawl_status(id, **page) }
    end

    def batch(urls, poll_interval: 2, job_timeout: 300, on_progress: nil, **options)
      id = start_batch(urls, **options)
      wait(poll_interval, job_timeout, on_progress) { |**page| batch_status(id, **page) }
    end

    private

    def compact(hash)
      hash.reject { |_, v| v.nil? }
    end

    def escape(value)
      URI.encode_www_form_component(value.to_s)
    end

    def job_id(payload, key)
      [key, "id"].each do |candidate|
        value = payload[candidate]
        return value if value.is_a?(String) && !value.empty?
      end
      raise Error.new("Job accepted but returned no id.", code: "NO_JOB_ID", status: 502)
    end

    def wait(poll_interval, job_timeout, on_progress, &status)
      deadline = monotonic + job_timeout
      loop do
        job = status.call(limit: 0)
        on_progress&.call(job)
        return every_page(status) if TERMINAL_STATUSES.include?(job["status"].to_s)

        if monotonic + poll_interval > deadline
          raise TimeoutError.new(
            "Job did not finish within #{job_timeout}s. It is still running server-side; " \
            "poll its status directly, or pass a webhook."
          )
        end
        sleep poll_interval
      end
    end

    def every_page(status)
      pages = []
      offset = 0
      loop do
        job = status.call(offset: offset)
        pages.concat(job["pages"] || [])
        following = job["nextOffset"]
        unless following.is_a?(Integer) && following > offset
          return job.merge("pages" => pages, "offset" => 0, "nextOffset" => nil)
        end

        offset = following
      end
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def get(path, query = {})
      request(Net::HTTP::Get, path, query: compact(query))
    end

    def post(path, body)
      request(Net::HTTP::Post, path, body: body)
    end

    def request(verb, path, body: nil, query: {})
      uri = URI.parse(@base_url + path)
      uri.query = URI.encode_www_form(query) unless query.nil? || query.empty?

      attempt = 0
      idempotency_key = verb == Net::HTTP::Post ? SecureRandom.uuid : nil
      begin
        req = verb.new(uri)
        req["X-API-Key"] = @api_key
        req["Accept"] = "application/json"
        req["Idempotency-Key"] = idempotency_key if idempotency_key
        if body
          req["Content-Type"] = "application/json"
          req.body = JSON.generate(body)
        end

        res = http_for(uri).request(req)
        @last_request_id = res["x-request-id"] || @last_request_id
        result = unwrap(res)
      rescue Error => e
        wait = retry_wait(e, attempt)
        raise unless e.retryable? && attempt < @max_retries && wait

        attempt += 1
        sleep wait
        retry
      rescue Net::OpenTimeout, Net::ReadTimeout => e
        raise TimeoutError.new(
          "Request to #{path} timed out after #{@timeout}s. Raise timeout:, " \
          "or use the crawl and batch job endpoints for long work. (#{e.class})"
        )
      rescue *TRANSPORT_ERRORS
        raise unless attempt < @max_retries

        sleep backoff(attempt)
        attempt += 1
        retry
      end
      poll = res.code.to_i == ACCEPTED && result.is_a?(Hash) ? result["poll"] : nil
      poll ? follow_call_job(poll) : result
    end

    def retry_wait(error, attempt)
      return backoff(attempt) if error.retry_after.nil?

      error.retry_after > MAX_RETRY_WAIT ? nil : error.retry_after
    end

    def backoff(attempt)
      rand * [BACKOFF_CAP, 0.5 * (2**attempt)].min
    end

    def retry_after(res, details)
      header = res["retry-after"].to_s.strip
      return header.to_i if header.match?(/\A\d+\z/)
      return nil unless details.is_a?(Hash)

      %w[retryAfterSeconds retryAfter].each do |key|
        value = details[key]
        return value if value.is_a?(Integer) && value >= 0
      end
      nil
    end

    def follow_call_job(poll)
      interval = @call_job_poll || CALL_JOB_POLL
      deadline = monotonic + CALL_JOB_TIMEOUT
      loop do
        sleep interval
        job = request(Net::HTTP::Get, poll)
        case job["status"]
        when "completed"
          result = job["result"]
          return result.is_a?(Hash) && result.key?("data") ? result["data"] : result
        when "failed"
          error = job["error"] || {}
          raise Error.new(
            error["message"] || "The job failed.",
            code: error["code"] || "JOB_FAILED",
            status: error["status"] || 500,
            request_id: job["jobId"],
            details: error["details"]
          )
        end
        if monotonic + interval > deadline
          raise TimeoutError.new("The job did not finish in time; poll #{poll} for its result.")
        end
      end
    end

    def http_for(uri)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = @timeout
      http.read_timeout = @timeout
      http
    end

    def unwrap(res)
      status = res.code.to_i
      payload = begin
        res.body.nil? || res.body.empty? ? nil : JSON.parse(res.body)
      rescue JSON::ParserError
        nil
      end

      failed = status >= 400 || (payload.is_a?(Hash) && payload["success"] == false)
      if failed
        error = payload.is_a?(Hash) ? payload["error"] : nil
        meta = payload.is_a?(Hash) ? payload["meta"] : nil
        raise Error.new(
          (error && error["message"]) || res.body.to_s[0, 300],
          code: (error && error["code"]) || "HTTP_#{status}",
          status: status,
          request_id: meta && meta["requestId"],
          details: error && error["details"],
          retry_after: retry_after(res, error && error["details"])
        )
      end

      return payload["data"] if payload.is_a?(Hash) && payload.key?("data")

      payload
    end
  end
end
