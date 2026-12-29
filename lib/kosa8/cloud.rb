# frozen_string_literal: true

require "json"
require "net/http"
require "openssl"
require "socket"
require "securerandom"
require "time"
require "uri"

module Kosa8
  # The outcome of a cloud exec. +woke_ms+ is set when the sandbox was asleep
  # and woke for this command.
  # +failure_class+ is "ok" (exit 0), "exit_nonzero" (the command failed) or
  # "infra" (the host gave no exit code; +retryable+ true).
  # A buffered exec keeps the first and last 1 MiB of each stream:
  # +stdout_truncated+ / +stderr_truncated+ are true when the middle was
  # dropped, and +stdout_bytes+ / +stderr_bytes+ count what the command
  # wrote, kept or not (nil when the server did not say).
  CloudExecResult = Struct.new(:exit_code, :stdout, :stderr, :woke_ms, :failure_class, :retryable,
                               :stdout_truncated, :stderr_truncated, :stdout_bytes, :stderr_bytes,
                               keyword_init: true) do
    def ok?
      exit_code == 0 # exit_code is nil when the command never ran
    end

    def retryable?
      retryable == true
    end
  end

  # One page of CloudSandboxes#list_page. +next_cursor+ is nil on the last page,
  # and always on a server that does not page yet (it then answers every
  # sandbox in one page).
  CloudSandboxPage = Struct.new(:sandboxes, :next_cursor, keyword_init: true)

  # What CloudSandbox#rewind answers: the +checkpoint+ it went back to, the
  # automatic +backup+ checkpoint of the sandbox as it was just before, and +ms+.
  CloudRewindResult = Struct.new(:checkpoint, :backup, :ms, keyword_init: true)

  # kosa8 Cloud: the same sandboxes, run on kosa8's hosts (or your own, with
  # bring-your-own-cloud) instead of the local daemon.
  #
  #   cloud = Kosa8::Cloud.new            # KOSA8_API_KEY, else your `kosa8 login`
  #   box = cloud.sandboxes.create(template: "python", ttl_s: 3600)
  #   box.exec(["python3", "-c", "print(6 * 7)"]).stdout  # => "42\n"
  #   box.delete
  #
  # Authentication is an API key (k8c_live_...) made in the cloud dashboard.
  # Errors are the SDK's usual typed errors; each carries the cloud's stable
  # +code+ (for example payment_required, quota_exceeded). Standard library only.
  #
  # Each exec is a fresh process; files in /workspace persist for the
  # sandbox's life; installed packages need persistent: true. A buffered
  # exec runs at most 90 s (ExecTimeoutError), and a request body is at
  # most 64 KiB.
  class Cloud
    DEFAULT_URL = "https://api.kosa8.com"
    KEY_PREFIX = "k8c_live_"
    # A capability token from cloud.tokens.create works as a key too.
    TOKEN_PREFIX = "k8c_tok_"
    LOCAL_HOSTS = %w[localhost 127.0.0.1 ::1].freeze
    # A ttl_s is from 60 seconds to 90 days.
    MIN_TTL_S = 60
    MAX_TTL_S = 7_776_000
    # sleep_after_s is from 0 (never) to 7 days.
    MAX_SLEEP_AFTER_S = 604_800
    # A fork makes from 1 to 1000 copies in one call.
    MAX_FORK = 1000
    # The limit kosa8 Cloud puts on a buffered exec, in seconds (504 exec_timeout past it).
    EXEC_LIMIT_S = 90
    # Where a person makes and revokes API keys.
    KEYS_URL = "https://app.kosa8.com/app#keys"
    # Added to a 401 from the API: the key is the usual cause.
    AUTH_HINT = "check KOSA8_API_KEY (or api_key:) is a current key; make a new one at #{KEYS_URL}"

    EXEC_HINT = "a buffered exec is stopped after #{EXEC_LIMIT_S} s; run long work in the background, " \
                "writing to /workspace, and poll it"

    attr_reader :base_url, :timeout, :sandboxes, :functions
    # The RetryPolicy applied to every request where trying again is safe.
    attr_accessor :retry_policy
    # How retries and polls wait: a callable taking seconds (default Kernel#sleep).
    attr_accessor :sleeper
    # Set by Kosa8::RL::Run while it is open: {"run_id" => id, "lease_s" => s}
    # given to every create, batch, fork and grade that does not name its own.
    attr_accessor :run_defaults

    # transport: an optional callable (method, url, headers, body_or_nil, timeout) -> [status, body_string]
    # or [status, body_string, response_headers], used instead of Net::HTTP (tests, proxies).
    #
    # retry_policy: (default RetryPolicy.new: 3 tries, backoff with full
    # jitter) is applied where trying again is safe: reads, PUTs, deletes,
    # heartbeats and drains on infra failures; the calls that make sandboxes
    # (create, batch, fork, grade), job submits and rollout records, which
    # carry an Idempotency-Key (the SDK's own is reused after no answer, a
    # 429 or a 409, and renewed after a 5xx; yours is never changed); and
    # any request the
    # server refused before running it (429, 503 database_busy, 409
    # template_building), waiting at least its Retry-After (or the body's
    # retry_after / retry_after_s). An answer with retryable: false is never
    # retried. RetryPolicy::NONE turns it off. sleeper: replaces
    # Kernel#sleep for those waits (tests).
    # Where `kosa8 login` keeps the kosa8 Cloud key: ~/.kosa8/cloud.json.
    # With an +env+ other than ENV, its HOME decides (none: no file).
    def self.credentials_path(env = ENV)
      home = env["HOME"] || env["USERPROFILE"]
      if (home.nil? || home.empty?) && env.equal?(ENV)
        home = begin
          Dir.home
        rescue ArgumentError
          nil
        end
      end
      return nil if home.nil? || home.empty?

      File.join(home, ".kosa8", "cloud.json")
    end

    # [key, api_url] that `kosa8 login` saved, or ["", nil] when none.
    def self.saved_login(env = ENV)
      path = credentials_path(env)
      return ["", nil] unless path && File.file?(path)

      data = JSON.parse(File.read(path))
      return ["", nil] unless data.is_a?(Hash)

      key = (data["key"] || data["api_key"]).to_s.strip
      url = data["api_url"].to_s.strip
      [key, url.empty? ? nil : url]
    rescue StandardError
      ["", nil]
    end

    def initialize(api_key: nil, base_url: nil, env: ENV, timeout: 120, transport: nil, retry_policy: nil,
                   sleeper: nil)
      key = (api_key.nil? ? env["KOSA8_API_KEY"].to_s : api_key.to_s).strip
      saved_url = nil
      if key.empty? && api_key.nil?
        # Signed in with `kosa8 login`: the CLI keeps the key in ~/.kosa8/cloud.json.
        key, saved_url = Cloud.saved_login(env)
      end
      if key.empty?
        raise Error, "no kosa8 Cloud API key: run `kosa8 login`, set KOSA8_API_KEY or pass api_key:; " \
                     "make one at #{KEYS_URL}"
      end
      unless key.start_with?(KEY_PREFIX) || key.start_with?(TOKEN_PREFIX)
        raise Error, "a kosa8 Cloud API key starts with #{KEY_PREFIX} (a capability token with #{TOKEN_PREFIX}); " \
                     "check KOSA8_API_KEY or api_key:, or make a key at #{KEYS_URL}"
      end

      @key = key
      base = [base_url, env["KOSA8_CLOUD_URL"], saved_url].find { |v| v && !v.to_s.empty? } || DEFAULT_URL
      @base_url = Cloud.check_base(base.to_s)
      @timeout = timeout
      @transport = transport || method(:net_http)
      @retry_policy = retry_policy || RetryPolicy.new
      @sleeper = sleeper || Kernel.method(:sleep)
      @run_defaults = nil
      @sandboxes = CloudSandboxes.new(self)
      @functions = CloudFunctions.new(self)
    end

    # Never the key.
    def inspect
      "#<Kosa8::Cloud base_url=#{@base_url.inspect}>"
    end
    alias to_s inspect

    # The org, the key in use and, for a member's key, the member.
    def me
      request("GET", "/v1/me")
    end

    # This month's usage, bill estimate and whether work is paused for payment.
    def usage
      request("GET", "/v1/usage")
    end

    # What to do next: "recommended" (each with its reason, from your own use),
    # "suggest" and every ready job under "jobs". Starts nothing.
    def recommend
      request("GET", "/v1/start")
    end

    # Everything that works by itself (agent tasks, bots, schedules, evals,
    # your own agents), those that need a person first; or one sandbox's.
    def helpers(sandbox_id: nil)
      q = sandbox_id ? "?sandbox_id=#{URI.encode_www_form_component(sandbox_id)}" : ""
      r = request("GET", "/v1/helpers#{q}")
      r.is_a?(Hash) ? (r["helpers"] || []) : []
    end

    # Plain words to the calls that do them: "needs" (ask for it first),
    # "create" for a sandbox and "task" for the AI agent. Starts nothing.
    def plan_start(say, file: nil)
      request("POST", "/v1/start", { "say" => say, "file" => file }.compact)
    end

    # The templates the org can start: "key", "cpus", "mem_mb", "image", "regions", "warm".
    def templates
      r = request("GET", "/v1/templates")
      r.is_a?(Hash) ? (r["templates"] || []) : []
    end

    # One JSON request, retried as retry_policy allows; raises the typed
    # error for an error answer. A call that makes sandboxes (Cloud.keyed?)
    # sends +idempotency_key+ (a new UUID when not given), so it may be
    # retried after a timeout or a 5xx too. A given key goes unchanged with
    # every retry; the SDK's own is kept after no answer, a 429 or a 409 and
    # replaced after a 5xx (Cloud.renews_idempotency_key?).
    #
    # +opts+ (a Hash, not keywords, so an empty body Hash stays the body):
    # :idempotency_key and :retry_policy.
    def request(method, path, body = nil, opts = nil)
      opts ||= {}
      perform(method, path, body, nil, false, opts[:idempotency_key], opts[:retry_policy])
    end

    # One request whose body is +data+ (raw bytes, application/octet-stream)
    # when given; with +raw+ a successful answer's bytes come back as a binary
    # String instead of parsed JSON. +headers+ are sent too (such as Range).
    # Raises the typed error for an error answer.
    def request_bytes(method, path, data: nil, raw: false, retry_policy: nil, headers: nil)
      perform(method, path, nil, data, raw, nil, retry_policy, headers)
    end

    # Methods safe to send twice. Other POSTs are retried only when the
    # server refused them before doing anything (PRE_EXECUTION_CODES, any
    # 429), unless they carry an Idempotency-Key.
    IDEMPOTENT_METHODS = %w[GET HEAD PUT DELETE].freeze
    IDEMPOTENT_POSTS = %w[/v1/sandboxes/heartbeat /v1/sandboxes/drain].freeze
    # Refusals made before the request ran, so any request may be sent again:
    # 503 database_busy (the API's database was overloaded) and 409
    # template_building (the environment is still being built). Both carry
    # retryable: true and when to try again (retry_after / Retry-After).
    PRE_EXECUTION_CODES = %w[database_busy template_building].freeze
    # The POSTs kosa8 Cloud keeps an Idempotency-Key for (24 hours).
    KEYED_POSTS = %r{\A/v1/(sandboxes(/batch|/[A-Za-z0-9_%]{1,64}/(fork|grade))?|jobs|rl/runs/[A-Za-z0-9_%]{1,64}/rollouts)\z}.freeze
    IDEMPOTENCY_KEY = /\A[\x21-\x7e]{1,255}\z/.freeze

    # Whether kosa8 Cloud honours an Idempotency-Key on this call.
    def self.keyed?(method, path)
      method == "POST" && KEYED_POSTS.match?(path.to_s.split("?", 2)[0])
    end

    # Whether +e+ is a refusal made before the request ran (any 429, 503
    # database_busy, 409 template_building), so even a POST may be resent.
    def self.pre_execution?(e)
      e.is_a?(Error) && (e.status == 429 || PRE_EXECUTION_CODES.include?(e.code))
    end

    # Whether a retry after +e+ gets a new SDK-made Idempotency-Key: only
    # when kosa8 Cloud answered with a 5xx (502 host_failed, 503
    # no_capacity, ...), so each retry of a server-side failure is a new
    # attempt. No answer (a timeout or a dropped connection: the first try
    # may still be running and may have made the sandbox), a 429 and a 409
    # (idempotency_in_progress, template_building) keep the key.
    def self.renews_idempotency_key?(e)
      e.is_a?(Error) && e.status.is_a?(Integer) && e.status >= 500
    end

    # Whether +path+ is a file write with append= (not safe to send twice).
    def self.append_write?(path)
      q = path.to_s.split("?", 2)[1].to_s
      URI.decode_www_form(q).any? { |k, v| k == "append" && %w[1 true].include?(v) }
    rescue ArgumentError
      false
    end

    def self.check_idempotency_key(key)
      return if key.nil? || (key.is_a?(String) && IDEMPOTENCY_KEY.match?(key))

      raise ArgumentError, "idempotency_key must be 1-255 printable ASCII characters, e.g. a UUID"
    end

    private def perform(method, path, body, data, raw, idempotency_key, policy, headers = nil)
      Cloud.check_idempotency_key(idempotency_key)
      extra = (headers || {}).map { |k, v| [k.to_s, v.to_s] }.to_h
      own_key = idempotency_key.nil? && Cloud.keyed?(method, path)
      if !idempotency_key.nil? || own_key
        extra["Idempotency-Key"] = idempotency_key || SecureRandom.uuid
      end
      policy ||= @retry_policy
      bare = path.to_s.split("?", 2)[0]
      safe = extra.key?("Idempotency-Key") || IDEMPOTENT_METHODS.include?(method) || IDEMPOTENT_POSTS.include?(bare)
      # An append adds the body again if sent twice: retried only when refused before it ran.
      safe = false if method == "PUT" && Cloud.append_write?(path)
      attempt = 1
      loop do
        begin
          return perform_once(method, path, body, data, raw, extra)
        rescue Error => e
          raise unless policy.retry?(e, attempt) && (safe || Cloud.pre_execution?(e))

          @sleeper.call(policy.delay(e, attempt))
          extra["Idempotency-Key"] = SecureRandom.uuid if own_key && Cloud.renews_idempotency_key?(e)
          attempt += 1
        end
      end
    end

    private def perform_once(method, path, body, data, raw, extra)
      headers = { "Authorization" => "Bearer #{@key}", "User-Agent" => "kosa8-ruby/#{VERSION}",
                  "Accept" => raw ? "application/octet-stream" : "application/json" }
      headers.update(extra)
      payload = nil
      if !data.nil?
        headers["Content-Type"] = "application/octet-stream"
        payload = data.to_s.b
      elsif !body.nil?
        headers["Content-Type"] = "application/json"
        payload = JSON.generate(body)
      end
      begin
        status, content, resp_headers = @transport.call(method, @base_url + path, headers, payload, @timeout)
      rescue Net::OpenTimeout, Net::ReadTimeout, Timeout::Error => e
        if Cloud.exec_path?(path)
          raise ExecTimeoutError.new("kosa8 Cloud did not answer within #{@timeout} s (#{EXEC_HINT})",
                                     method: method, path: path, code: "exec_timeout")
        end
        raise TimeoutError.new("kosa8 Cloud did not answer #{method} #{path.split("?", 2)[0]} within #{@timeout} s " \
                               "(#{e.message}); try again, or give Kosa8::Cloud.new a longer timeout:",
                               method: method, path: path)
      rescue SystemCallError, IOError, SocketError, OpenSSL::SSL::SSLError => e
        raise ConnectionError.new("could not reach kosa8 Cloud at #{@base_url}: #{e.message}; " \
                                  "check the network connection and KOSA8_CLOUD_URL (or base_url:), then try again",
                                  method: method, path: path)
      end
      return content.to_s.b if raw && status.to_i < 400

      text = content.to_s.dup.force_encoding(Encoding::UTF_8)
      text = text.scrub unless text.valid_encoding?
      parsed = begin
        text.strip.empty? ? nil : JSON.parse(text)
      rescue JSON::ParserError
        text
      end
      raise Cloud.error(status.to_i, parsed, method, path, resp_headers) if status.to_i >= 400

      parsed
    end

    # The cloud answers {"error": code, "message": sentence}: the sentence is
    # the message, and the code is kept.
    def self.error(status, body, method, path, headers = nil)
      code = nil
      msg_body = body
      if body.is_a?(Hash)
        code = body["error"] if body["error"].is_a?(String)
        m = body["message"]
        msg_body = { "error" => m.is_a?(String) && !m.empty? ? m : body["error"] }
      end
      message = (msg_body.is_a?(Hash) ? msg_body["error"] : msg_body).to_s
      e = if exec_timeout?(status, code, message, path)
            said = message.empty? ? nil : message
            # Its own timeout_s (exec(..., timeout_s:)) needs no hint about the 90 s limit.
            hint = message.include?("timeout_s") ? "" : " (#{EXEC_HINT})"
            ExecTimeoutError.new("#{said || "request failed with HTTP #{status}"}#{hint}",
                                 status: status, daemon_message: said, method: method, path: path,
                                 code: code || "exec_timeout")
          else
            Kosa8.error_from_response(status, msg_body, method: method, path: path, code: code)
          end
      e.instance_variable_set(:@body, body)
      e.retry_after = retry_after(headers)
      if e.retry_after.nil? && body.is_a?(Hash)
        # e.g. 409 idempotency_in_progress, 503 no_capacity (retry_after_s),
        # 503 database_busy (retry_after too).
        ra = body["retry_after_s"]
        ra = body["retry_after"] unless ra.is_a?(Numeric) && ra.positive?
        e.retry_after = ra.to_f if ra.is_a?(Numeric) && ra.positive?
      end
      e.request_id = header(headers, "x-request-id") || header(headers, "cf-ray")
      e.detail = detail(e, message)
      e
    end

    # The context after the sentence of an API error:
    # "[HTTP 503 no_capacity; retry in 10 s; request 8e1a-SJC]", with the
    # place to pay for a 402 and what to check for a 401.
    def self.detail(e, sentence)
      parts = ["HTTP #{e.status}#{e.code ? " #{e.code}" : ""}"]
      if e.retry_after
        n = e.retry_after
        parts << "retry in #{n == n.round ? n.round : n.round(1)} s"
      elsif e.retryable?
        parts << "retryable"
      end
      up = Kosa8.body_str(e.body, "upgrade_url")
      parts << "upgrade: #{up}" if e.status == 402 && up && !sentence.include?(up)
      parts << AUTH_HINT if e.status == 401
      parts << "request #{e.request_id}" if e.request_id
      "[#{parts.join("; ")}]"
    end

    # A response header's value by case-insensitive name, or nil.
    def self.header(headers, name)
      return nil unless headers.respond_to?(:each)

      v = nil
      headers.each { |k, val| v = val if k.to_s.casecmp(name).zero? }
      v = v.first if v.is_a?(Array)
      s = v.to_s.strip
      s.empty? ? nil : s
    end

    def self.exec_path?(path)
      path.to_s.split("?", 2)[0].end_with?("/exec")
    end

    # 504, code exec_timeout, or today's 502 host_failed "... timed out" on /exec.
    def self.exec_timeout?(status, code, message, path)
      return true if status == 504 || code == "exec_timeout"

      status == 502 && exec_path?(path) && message.downcase.include?("timed out")
    end

    # Retry-After in seconds (delta-seconds or an HTTP date), or nil.
    def self.retry_after(headers, now: Time.now)
      return nil unless headers.respond_to?(:each)

      v = nil
      headers.each { |k, val| v = val if k.to_s.casecmp("retry-after").zero? }
      v = v.first if v.is_a?(Array)
      return nil if v.nil?

      s = v.to_s.strip
      begin
        Float(s)
      rescue ArgumentError, TypeError
        begin
          [Time.httpdate(s) - now, 0.0].max
        rescue ArgumentError
          nil
        end
      end
    end

    # Argument checks shared by create and update; raise ArgumentError before any request.
    def self.check_lifetime(ttl_s, delete_after)
      raise ArgumentError, "give ttl_s or delete_after, not both" if !ttl_s.nil? && !delete_after.nil?
      if !ttl_s.nil? && !(ttl_s.is_a?(Integer) && ttl_s.between?(MIN_TTL_S, MAX_TTL_S))
        raise ArgumentError, "ttl_s must be a whole number of seconds from #{MIN_TTL_S} to #{MAX_TTL_S}"
      end
      return if delete_after.nil? || delete_after.is_a?(Integer)

      raise ArgumentError, "delete_after must be a Unix time in milliseconds"
    end

    def self.check_sleep_after(sleep_after_s)
      return if sleep_after_s.nil? || (sleep_after_s.is_a?(Integer) && sleep_after_s.between?(0, MAX_SLEEP_AFTER_S))

      raise ArgumentError, "sleep_after_s must be a whole number of seconds from 0 (never) to #{MAX_SLEEP_AFTER_S}"
    end

    def self.check_base(url)
      u = begin
        URI.parse(url)
      rescue URI::InvalidURIError
        nil
      end
      raise Error, "kosa8 Cloud address is not a URL: #{url}" if u.nil? || u.scheme.nil? || u.host.nil? || u.host.empty?

      local = LOCAL_HOSTS.include?(u.hostname)
      # The API key travels in every request.
      unless u.scheme == "https" || (u.scheme == "http" && local)
        raise Error, "kosa8 Cloud address must use https: #{url}"
      end

      url.sub(%r{/+\z}, "")
    end

    private

    def net_http(method, url, headers, body, timeout)
      u = URI.parse(url)
      http = Net::HTTP.new(u.hostname, u.port)
      http.use_ssl = u.scheme == "https"
      if timeout
        http.open_timeout = [timeout, 30].min
        http.read_timeout = timeout
        http.write_timeout = timeout if http.respond_to?(:write_timeout=)
      end
      req = Net::HTTPGenericRequest.new(method, !body.nil?, true, u.request_uri)
      headers.each { |k, v| req[k] = v }
      req.body = body unless body.nil?
      http.start do |h|
        resp = h.request(req)
        [resp.code.to_i, resp.body.to_s, resp.to_hash]
      end
    end
  end

  # cloud.sandboxes
  class CloudSandboxes
    def initialize(cloud)
      @cloud = cloud
    end

    def inspect
      "#<Kosa8::CloudSandboxes>"
    end

    # Start a sandbox; returns once it is running. Unset options take the org's settings.
    #
    # +template+ is a key from Cloud#templates (default the org's default,
    # "base": Alpine, busybox sh, no bash or python) or a kosa8 Store item,
    # "creator/name" or "creator/name@1.2.3". +ttl_s+ (60 s to 90 days) or
    # +delete_after+ (Unix ms) deletes it automatically: set one so a crashed
    # script cannot leave it running. +sleep_after_s+ is the idle time before it
    # sleeps (0 never; default 300). +accept_price+ is a paid Store item's
    # current price in USD, which the person agreed to. Bad arguments raise
    # ArgumentError before any request.
    def create(template: nil, region: nil, sleep_after_s: nil, ttl_s: nil, delete_after: nil, accept_price: nil)
      Cloud.check_lifetime(ttl_s, delete_after)
      Cloud.check_sleep_after(sleep_after_s)
      if !accept_price.nil? && !accept_price.is_a?(Numeric)
        raise ArgumentError, "accept_price must be a number (USD)"
      end

      body = {}
      body["template"] = template unless template.nil?
      body["region"] = region unless region.nil?
      body["sleep_after_s"] = sleep_after_s unless sleep_after_s.nil?
      body["ttl_s"] = ttl_s unless ttl_s.nil?
      body["delete_after"] = delete_after unless delete_after.nil?
      body["accept_price"] = accept_price unless accept_price.nil?
      CloudSandbox.new(@cloud, @cloud.request("POST", "/v1/sandboxes", body)["sandbox"])
    end

    # The org's sandboxes, newest first, as an Array; with all: true, deleted
    # ones too. With +limit:+ or +cursor:+ this is one page: #list_page also
    # gives the next cursor, and #each walks every page.
    def list(all: false, limit: nil, cursor: nil)
      list_page(all: all, limit: limit, cursor: cursor).sandboxes
    end

    # One page of sandboxes (a CloudSandboxPage) and the cursor of the next
    # (nil at the end).
    def list_page(all: false, limit: nil, cursor: nil)
      q = []
      q << %w[all 1] if all
      unless limit.nil?
        raise ArgumentError, "limit must be a positive whole number" unless limit.is_a?(Integer) && limit.positive?

        q << ["limit", limit.to_s]
      end
      q << ["cursor", cursor.to_s] if cursor && !cursor.to_s.empty?
      r = @cloud.request("GET", "/v1/sandboxes" + (q.empty? ? "" : "?#{URI.encode_www_form(q)}"))
      r = {} unless r.is_a?(Hash)
      nxt = r["next_cursor"]
      CloudSandboxPage.new(sandboxes: (r["sandboxes"] || []).map { |s| CloudSandbox.new(@cloud, s) },
                           next_cursor: nxt.is_a?(String) && !nxt.empty? ? nxt : nil)
    end

    # Every sandbox, following next_cursor page by page; stops if the server
    # sends a cursor it already sent. Without a block, an Enumerator. A server
    # that does not page answers everything at once, which is then the only page.
    def each(all: false, page_size: nil)
      return enum_for(:each, all: all, page_size: page_size) unless block_given?

      cursor = nil
      seen = {}
      loop do
        page = list_page(all: all, limit: page_size, cursor: cursor)
        page.sandboxes.each { |s| yield s }
        break if page.next_cursor.nil? || seen[page.next_cursor]

        seen[page.next_cursor] = true
        cursor = page.next_cursor
      end
      self
    end

    def get(id)
      CloudSandbox.new(@cloud, @cloud.request("GET", "/v1/sandboxes/#{Kosa8.enc(id)}")["sandbox"])
    end
  end

  # One cloud sandbox. +info+ is its state as of the last call (a Hash with
  # "id", "state", "template", "parent_id", "delete_after", "sleep_after_s",
  # "source", "region", "cost_usd", ... as the Cloud API's Sandbox schema).
  #
  # #checkpoint, #checkpoints, #rewind, #fork, #ports and #files need the host's
  # data plane. On hosts without it the API answers 501 (not_available /
  # not_supported), raised as Kosa8::UnsupportedError; not every kosa8 Cloud
  # host has it yet.
  #
  # A sandbox kosa8 placed on its overflow capacity (Cloudflare) has no
  # fork, checkpoint, rewind or sleep: those answer 501 not_available, raised
  # as Kosa8::UnsupportedError with the server's sentence. The SDK does not
  # retry or imitate them.
  class CloudSandbox
    attr_reader :info

    def initialize(cloud, info)
      @cloud = cloud
      @info = info
    end

    def id
      @info["id"]
    end

    def state
      @info["state"].to_s
    end

    def inspect
      "#<Kosa8::CloudSandbox id=#{id.inspect} state=#{state.inspect}>"
    end

    # Run a command and wait for it. A String runs through sh -c, an Array is
    # the argv. A sleeping sandbox wakes for it.
    #
    # Only /workspace is sure to persist: an exec may run in a fresh
    # container (unless the sandbox is persistent), so cd, export and packages
    # installed elsewhere may be gone by the next one. kosa8 Cloud stops a
    # buffered exec after 90 s, raised as Kosa8::ExecTimeoutError; run long
    # work in the background (nohup sh -c '...' > /workspace/job.log 2>&1 &)
    # and poll it. +timeout_s+ (1 to 90 whole seconds) stops the command in
    # the sandbox sooner, also as Kosa8::ExecTimeoutError. The request
    # (command and env) is at most 64 KiB (413 too_large).
    def exec(cmd, image: nil, env: nil, timeout_s: nil)
      argv = cmd.is_a?(String) ? ["sh", "-c", cmd] : cmd.to_a
      body = { "cmd" => argv }
      body["image"] = image unless image.nil?
      body["env"] = env.map { |k, v| "#{k}=#{v}" } if env && !env.empty?
      unless timeout_s.nil?
        unless timeout_s.is_a?(Integer) && timeout_s.between?(1, Cloud::EXEC_LIMIT_S)
          raise ArgumentError, "timeout_s must be a whole number of seconds from 1 to #{Cloud::EXEC_LIMIT_S}"
        end
        body["timeout_s"] = timeout_s
      end
      r = @cloud.request("POST", path("/exec"), body)
      fc, rt = Kosa8.exec_failure(r["exit"])
      fc = r["failure_class"] if r["failure_class"].is_a?(String)
      rt = r["retryable"] if r["retryable"] == true || r["retryable"] == false
      CloudExecResult.new(exit_code: r["exit"], stdout: r["stdout"] || "", stderr: r["stderr"] || "",
                          woke_ms: r["woke_ms"], failure_class: fc, retryable: rt,
                          stdout_truncated: r["stdout_truncated"] == true, stderr_truncated: r["stderr_truncated"] == true,
                          stdout_bytes: r["stdout_bytes"], stderr_bytes: r["stderr_bytes"])
    end

    # Snapshot it and free its VM; it then costs only snapshot storage.
    def sleep
      @info = @cloud.request("POST", path("/sleep"))["sandbox"]
      self
    end

    # Restore a sleeping sandbox, files and all.
    def wake
      @info = @cloud.request("POST", path("/wake"))["sandbox"]
      self
    end

    def refresh
      @info = @cloud.request("GET", path)["sandbox"]
      self
    end

    def delete
      @cloud.request("DELETE", path)
      nil
    end

    # Change its lifetime or sleep timer (PATCH). +ttl_s+ counts from now;
    # +clear_lifetime: true+ removes the automatic delete (sends ttl_s: null).
    # A new +sleep_after_s+ is recorded; the host keeps the idle time the
    # sandbox started with until it can change it in place. +notes+ holds the
    # server's notes, if any. Raises ArgumentError when nothing is given.
    def update(ttl_s: nil, delete_after: nil, sleep_after_s: nil, clear_lifetime: false)
      if clear_lifetime && !(ttl_s.nil? && delete_after.nil?)
        raise ArgumentError, "clear_lifetime cannot be combined with ttl_s or delete_after"
      end

      Cloud.check_lifetime(ttl_s, delete_after)
      Cloud.check_sleep_after(sleep_after_s)
      body = {}
      body["ttl_s"] = nil if clear_lifetime
      body["ttl_s"] = ttl_s unless ttl_s.nil?
      body["delete_after"] = delete_after unless delete_after.nil?
      body["sleep_after_s"] = sleep_after_s unless sleep_after_s.nil?
      raise ArgumentError, "give ttl_s:, delete_after:, sleep_after_s: or clear_lifetime: true" if body.empty?

      r = @cloud.request("PATCH", path, body)
      @info = r["sandbox"]
      @notes = r["notes"].is_a?(Array) ? r["notes"] : []
      self
    end

    # The server's notes from the last #update (an Array of sentences).
    def notes
      @notes || []
    end

    # Files in the sandbox: a CloudFiles. Needs the host's data plane; on hosts
    # without it the API answers 501 (not_available/not_supported), raised as
    # Kosa8::UnsupportedError. Not every kosa8 Cloud host has it yet.
    def files
      CloudFiles.new(@cloud, self)
    end

    # Save memory, processes and disk as a checkpoint and return it (a Hash:
    # "id", "label", "auto", "created_at", "bytes"). The newest 10 are kept.
    #
    # Needs the host's data plane; on hosts without it the API answers 501
    # (not_available/not_supported), raised as Kosa8::UnsupportedError. Not
    # every kosa8 Cloud host has it yet.
    def checkpoint(label = nil)
      body = {}
      unless label.nil?
        raise ArgumentError, "a checkpoint label is at most 200 characters" if label.to_s.length > 200

        body["label"] = label.to_s
      end
      @cloud.request("POST", path("/checkpoints"), body)["checkpoint"]
    end

    # Its checkpoints, oldest first. Does not wake a sleeping sandbox.
    #
    # Needs the host's data plane; on hosts without it the API answers 501
    # (not_available/not_supported), raised as Kosa8::UnsupportedError. Not
    # every kosa8 Cloud host has it yet.
    def checkpoints
      r = @cloud.request("GET", path("/checkpoints"))
      r.is_a?(Hash) ? (r["checkpoints"] || []) : []
    end

    # Go back to a checkpoint (its id, or the Hash #checkpoint returned). The
    # sandbox as it was is first saved as an automatic checkpoint, returned as
    # +backup+ in a CloudRewindResult.
    #
    # Needs the host's data plane; on hosts without it the API answers 501
    # (not_available/not_supported), raised as Kosa8::UnsupportedError. Not
    # every kosa8 Cloud host has it yet.
    def rewind(checkpoint_id)
      checkpoint_id = checkpoint_id["id"] if checkpoint_id.is_a?(Hash)
      raise ArgumentError, "rewind needs a checkpoint id" if checkpoint_id.nil? || checkpoint_id.to_s.empty?

      r = @cloud.request("POST", path("/rewind"), { "checkpoint_id" => checkpoint_id.to_s })
      r = {} unless r.is_a?(Hash)
      @info = r["sandbox"] if r["sandbox"].is_a?(Hash)
      CloudRewindResult.new(checkpoint: r["checkpoint"] || {}, backup: r["backup"], ms: r["ms"])
    end

    # +n+ (1 to 1000) live copies of the sandbox as it is now, on its host, as
    # a SandboxBatch (an Array of CloudSandbox with +failed+). Each is held to
    # the rules of a create (payment, quotas).
    #
    # labels: go on every copy, run_id: labels them kosa8.run=<run_id>
    # (heartbeat and drain select by it), lease_s: (60..86400) deletes each
    # lease_s from now unless heartbeats extend it, prefix: names them
    # <prefix>-0001, ... With partial_ok: true copies that could not be made
    # (no room on the host, the running limit) are listed in +failed+ instead
    # of failing the call; false is all or nothing. The API's default is true
    # when a fan-out option is given or n is over 100. A fork that made none
    # raises the first refusal. The call carries an Idempotency-Key
    # (+idempotency_key+, default a new UUID; see Cloud#request for retries).
    #
    # Needs the host's data plane; on hosts without it the API answers 501
    # (not_available/not_supported), raised as Kosa8::UnsupportedError. Not
    # every kosa8 Cloud host has it yet.
    def fork(n = 1, labels: nil, run_id: nil, lease_s: nil, prefix: nil, partial_ok: nil, idempotency_key: nil)
      unless n.is_a?(Integer) && n.between?(1, Cloud::MAX_FORK)
        raise ArgumentError, "n must be a whole number from 1 to #{Cloud::MAX_FORK}"
      end

      body = { "n" => n }.merge(Cloud.fanout_body(@cloud, labels: labels, run_id: run_id, lease_s: lease_s,
                                                          prefix: prefix, partial_ok: partial_ok))
      Cloud.check_idempotency_key(idempotency_key)
      r = @cloud.request("POST", path("/fork"), body, idempotency_key: idempotency_key)
      SandboxBatch.from(@cloud, r, n)
    end

    # TCP ports listening in its running containers (Hashes: "port",
    # "address", "container", "loopback").
    #
    # Needs the host's data plane; on hosts without it the API answers 501
    # (not_available/not_supported), raised as Kosa8::UnsupportedError. Not
    # every kosa8 Cloud host has it yet.
    def ports
      r = @cloud.request("GET", path("/ports"))
      r.is_a?(Hash) ? (r["ports"] || []) : []
    end

    # "/v1/sandboxes/{id}" plus +suffix+.
    def path(suffix = "")
      "/v1/sandboxes/#{Kosa8.enc(id)}#{suffix}"
    end
  end

  # sandbox.files: files in a cloud sandbox. Paths are absolute, such as
  # /workspace/app.py; only /workspace outlives an exec. A sleeping sandbox
  # wakes first. File info Hashes have "name", "path", "type" ("file" or
  # "dir"), "size", "mode" and "mod_time".
  #
  # The bytes stream to and from the sandbox's host, so a file has no size
  # cap but its disk; one request body is at most 100 MB through the API
  # (#upload sends a bigger one in parts). Hosts without streamed files
  # take at most 8 MiB a file (413 too_large).
  #
  # Needs the host's data plane; on hosts without it the API answers 501
  # (not_available/not_supported), raised as Kosa8::UnsupportedError. Not every
  # kosa8 Cloud host has it yet.
  class CloudFiles
    def initialize(cloud, sandbox)
      @cloud = cloud
      @sandbox = sandbox
    end

    def inspect
      "#<Kosa8::CloudFiles sandbox=#{@sandbox.id.inspect}>"
    end

    # The file's bytes, as a binary (ASCII-8BIT) String. +range+ reads part
    # of it: a Range of byte offsets (100..199, 100..), a negative Integer
    # for the last bytes (-500), or "bytes=a-b" as sent.
    def read(path, range: nil)
      @cloud.request_bytes("GET", query("/files", path), raw: true, headers: CloudFiles.range_header(range))
    end

    # The file as text (UTF-8 by default).
    def read_text(path, encoding: Encoding::UTF_8)
      read(path).force_encoding(encoding)
    end

    # Create or replace a file with +content+ (a String; sent as raw bytes).
    # Returns its info Hash. +offset:+ writes it at that byte, keeping the
    # rest of the file (parts of a big file, in any order); +append: true+
    # adds it at the end (never retried after no answer, so it is not added
    # twice); +mode:+ sets permission bits ("755" or 0o755).
    def write(path, content, offset: nil, append: false, mode: nil)
      r = @cloud.request_bytes("PUT", query("/files", path, CloudFiles.put_params(offset, append, mode)),
                               data: content.to_s)
      r.is_a?(Hash) ? (r["file"] || {}) : {}
    end

    # The Range header for +range+ (see #read), or nil.
    def self.range_header(range)
      return nil if range.nil?

      v = case range
          when String then range
          when Integer
            raise ArgumentError, "range: a negative Integer reads the last bytes, e.g. -500" unless range.negative?

            "bytes=#{range}"
          when Range
            first = range.begin
            last = range.end
            unless first.is_a?(Integer) && first >= 0 && (last.nil? || (last.is_a?(Integer) && last >= first))
              raise ArgumentError, "range: byte offsets from 0, e.g. 0..1023 or 1024.."
            end

            last -= 1 if !last.nil? && range.exclude_end?
            raise ArgumentError, "range: an empty Range" if !last.nil? && last < first

            "bytes=#{first}-#{last}"
          else raise ArgumentError, "range: a Range of byte offsets, a negative Integer or \"bytes=a-b\""
          end
      raise ArgumentError, "range: one byte range, bytes=a-b, a- or -n" unless /\Abytes=(\d+-\d*|-\d+)\z/.match?(v)

      { "Range" => v }
    end

    # The query parameters of a write (offset=, append=, mode=).
    def self.put_params(offset, append, mode)
      out = []
      raise ArgumentError, "give offset: or append: true, not both" if !offset.nil? && append

      unless offset.nil?
        raise ArgumentError, "offset: a whole number of bytes, 0 or more" unless offset.is_a?(Integer) && offset >= 0

        out << ["offset", offset.to_s]
      end
      out << %w[append 1] if append
      unless mode.nil?
        m = mode.is_a?(Integer) ? format("%o", mode) : mode.to_s
        raise ArgumentError, 'mode: permission bits in octal, e.g. "755" or 0o755' unless /\A[0-7]{3,4}\z/.match?(m)

        out << ["mode", m]
      end
      out
    end

    # A folder's entries (default /workspace), as info Hashes.
    def list(path = "/workspace")
      r = @cloud.request("GET", query("/files/list", path))
      r.is_a?(Hash) ? (r["files"] || []) : []
    end

    # Make a folder and its parents; returns its info Hash.
    def mkdir(path)
      raise ArgumentError, "a path is required, e.g. /workspace/data" if path.nil? || path.to_s.empty?

      r = @cloud.request("POST", @sandbox.path("/files/mkdir"), { "path" => path.to_s })
      r.is_a?(Hash) ? (r["file"] || {}) : {}
    end

    # Remove a file, or a folder and everything in it with +recursive: true+.
    def delete(path, recursive: false)
      @cloud.request("DELETE", query("/files", path, recursive ? [%w[recursive 1]] : []))
      nil
    end

    private

    def query(suffix, path, extra = [])
      raise ArgumentError, "a path is required, e.g. /workspace/app.py" if path.nil? || path.to_s.empty?

      "#{@sandbox.path(suffix)}?#{URI.encode_www_form([["path", path.to_s]] + extra).gsub('+', '%20')}"
    end
  end

  # cloud.functions
  class CloudFunctions
    def initialize(cloud)
      @cloud = cloud
    end

    def inspect
      "#<Kosa8::CloudFunctions>"
    end

    # Deploy (create or replace) a function; every deploy bumps its version.
    def deploy(name, spec)
      @cloud.request("PUT", path(name), spec.to_h)
    end

    def list
      @cloud.request("GET", "/v1/functions")["functions"]
    end

    def get(name)
      @cloud.request("GET", path(name))
    end

    def delete(name)
      @cloud.request("DELETE", path(name))
      nil
    end

    # Call it once. A handler that raises answers "ok" => false, not an exception.
    def invoke(name, event = nil)
      @cloud.request("POST", path(name, "/invoke"), { "event" => event })
    end

    # One call per event, results in input order.
    def map(name, events, concurrency: nil)
      body = { "events" => events.to_a }
      body["concurrency"] = concurrency unless concurrency.nil?
      @cloud.request("POST", path(name, "/map"), body)
    end

    private

    def path(name, suffix = "")
      "/v1/functions/#{Kosa8.enc(name)}#{suffix}"
    end
  end
end
