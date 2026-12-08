# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
$LOAD_PATH.unshift __dir__
require "minitest/autorun"
require "kosa8"
require "fake_cloud"

# Post-quantum cryptography: cloud.pqc against a fake API.
class CloudPqcTest < Minitest::Test
  SIG = { "alg" => "Ed25519+ML-DSA-65", "signed" => "kosa8-pqc-report-v1:abc",
          "ed25519" => { "public_key" => "E", "sig" => "e" }, "ml_dsa_65" => { "public_key" => "M", "sig" => "m" } }.freeze
  PQA = { "id" => "pqa_1", "score" => 90, "shared" => true, "share_url" => "https://app.kosa8.com/attest/t",
          "content" => { "format" => "kosa8.pq-attestation.v1" }, "sha256" => "def", "signature" => SIG }.freeze

  def self.job(state)
    j = { "id" => "pqc_1", "repo" => "acme/api", "ref" => "main", "state" => state, "score" => 80,
          "counts" => { "pass" => 6, "warn" => 2, "fail" => 1, "na" => 3 }, "fix" => ["go_version"] }
    if state == "done"
      j["report"] = { "content" => { "format" => "kosa8.pqc-report.v1" }, "sha256" => "abc", "signature" => SIG }
    end
    j
  end

  def teardown
    @fake&.close
  end

  def cloud(&handler)
    @fake = FakeCloud.new(&handler)
    @fake.cloud(retry_policy: Kosa8::RetryPolicy::NONE)
  end

  def default_cloud
    cloud do |req|
      p = req[:path]
      m = req[:method]
      if p == "/v1/pqc/catalog"
        [200, { "checks" => [{ "id" => "go_version", "area" => "Dependencies", "title" => "Go 1.24+" }],
                "agents" => [{ "id" => "pq-inventory", "kind" => "assess", "read_only" => true }], "statement" => "Self-assessment" }]
      elsif p == "/v1/pqc/jobs" && m == "POST" && req[:body].key?("repos")
        [202, { "program" => { "id" => "pqp_1", "repos" => 2, "state" => "queued", "jobs" => [] } }]
      elsif p == "/v1/pqc/jobs" && m == "POST" then [202, { "job" => self.class.job("queued") }]
      elsif p == "/v1/pqc/jobs" then [200, { "jobs" => [self.class.job("running")] }]
      elsif p.end_with?("/cancel") then [200, { "job" => self.class.job("cancelled") }]
      elsif p == "/v1/pqc/jobs/pqc_1/report" then [200, "# Post-quantum cryptography report: acme/api\n"]
      elsif p == "/v1/pqc/jobs/pqc_2/report"
        [409, { "error" => "no_report", "message" => "the report is written when the job finishes" }]
      elsif p.start_with?("/v1/pqc/jobs/") then [200, { "job" => self.class.job("done") }]
      elsif p.start_with?("/v1/pqc/programs/")
        [200, { "program" => { "id" => "pqp_1", "state" => "done" }, "report" => { "sha256" => "p" } }]
      elsif p == "/v1/pqc/posture"
        [200, { "sandboxes" => { "sbx_1" => { "status" => "pass" } }, "swarms" => {}, "runs" => {}, "agents" => nil,
                "tool_policy" => nil, "attestation" => { "id" => "pqa_1" } }]
      elsif p == "/v1/pqc/attestations" && m == "GET" then [200, { "attestations" => [PQA] }]
      elsif p.end_with?("/report") then [200, "# Attestation\n"]
      elsif p.start_with?("/v1/pqc/attestations") then [p == "/v1/pqc/attestations" ? 201 : 200, { "attestation" => PQA }]
      elsif p == "/v1/pqc/key"
        [200, { "alg" => "Ed25519+ML-DSA-65", "ed25519" => "E", "ml_dsa_65" => "M", "both_required" => true }]
      elsif p == "/v1/pqc/verify"
        [200, { "valid" => true, "ed25519" => true, "ml_dsa_65" => true, "sha256" => "abc", "signed" => true }]
      else [404, { "error" => "not_found", "message" => p }]
      end
    end
  end

  def test_every_pqc_call_uses_the_contract
    q = default_cloud.pqc
    assert_equal "go_version", q.catalog["checks"][0]["id"]
    assert_equal "queued", q.scan("acme/api", ref: "main", endpoints: ["api.acme.com"], agents: ["pq-inventory"])["state"]
    q.scan("acme/api", checks: ["go_version"], agent: "claude", gate: { min_score: 70, fail_on_fail: true, require: ["go_version"] })
    assert_equal "pqp_1", q.scan_repos(%w[acme/api acme/web])["id"]
    assert_equal 1, q.jobs.size
    done = q.job("pqc_1")
    assert Kosa8::CloudPqc.done?(done)
    assert_equal "abc", done["report"]["sha256"]
    assert_equal "cancelled", q.cancel("pqc_1")["state"]
    md = q.report("pqc_1")
    assert_equal "# Post-quantum cryptography report: acme/api\n", md
    assert_equal Encoding::UTF_8, md.encoding
    assert_raises(Kosa8::ConflictError) { q.report("pqc_2") }
    assert_equal "p", q.program("pqp_1")["report"]["sha256"]
    assert_equal "pqa_1", q.posture["attestation"]["id"]
    assert q.attest(share: true)["shared"]
    q.attest
    assert_equal 1, q.attestations.size
    assert_equal "def", q.attestation("pqa_1")["sha256"]
    assert_equal "# Attestation\n", q.attestation_report("pqa_1")
    q.share("pqa_1")
    q.unshare("pqa_1")
    assert q.key["both_required"]
    assert q.verify(done["report"])["valid"]
    assert q.verify(PQA["content"], PQA["signature"])["ml_dsa_65"]

    seen = @fake.seen.map { |s| [s[:method], s[:path]] }
    assert_equal [
      %w[GET /v1/pqc/catalog], %w[POST /v1/pqc/jobs], %w[POST /v1/pqc/jobs], %w[POST /v1/pqc/jobs], %w[GET /v1/pqc/jobs],
      %w[GET /v1/pqc/jobs/pqc_1], %w[POST /v1/pqc/jobs/pqc_1/cancel], %w[GET /v1/pqc/jobs/pqc_1/report],
      %w[GET /v1/pqc/jobs/pqc_2/report], %w[GET /v1/pqc/programs/pqp_1], %w[GET /v1/pqc/posture],
      %w[POST /v1/pqc/attestations], %w[POST /v1/pqc/attestations], %w[GET /v1/pqc/attestations],
      %w[GET /v1/pqc/attestations/pqa_1], %w[GET /v1/pqc/attestations/pqa_1/report],
      %w[POST /v1/pqc/attestations/pqa_1/share], %w[DELETE /v1/pqc/attestations/pqa_1/share], %w[GET /v1/pqc/key],
      %w[POST /v1/pqc/verify], %w[POST /v1/pqc/verify]
    ], seen
    bodies = @fake.seen.map { |s| s[:body] }
    assert_equal({ "repo" => "acme/api", "ref" => "main", "endpoints" => ["api.acme.com"], "agents" => ["pq-inventory"] }, bodies[1])
    assert_equal({ "repo" => "acme/api", "checks" => ["go_version"], "agent" => "claude",
                   "gate" => { "min_score" => 70, "fail_on_fail" => true, "require" => ["go_version"] } }, bodies[2])
    assert_equal({ "repos" => %w[acme/api acme/web] }, bodies[3])
    assert_equal({ "share" => true }, bodies[11])
    assert_equal({}, bodies[12])
    assert_equal({ "content" => { "format" => "kosa8.pqc-report.v1" }, "signature" => SIG }, bodies[19])
    assert_nil bodies[18]
  end

  def test_arguments_are_checked_before_sending
    q = default_cloud.pqc
    assert_raises(ArgumentError) { q.scan(nil) }
    assert_raises(ArgumentError) { q.scan("a/b", validate: false) }
    assert_raises(ArgumentError) { q.scan("a/b", gate: { min_score: 101 }) }
    assert_raises(ArgumentError) { q.scan("a/b", gate: { nope: 1 }) }
    assert_raises(ArgumentError) { q.scan_repos([]) }
    assert_raises(ArgumentError) { q.job("") }
    assert_raises(ArgumentError) { q.verify({ "content" => {} }) }
    assert_raises(ArgumentError) { q.verify(nil) }
    assert_empty @fake.seen
  end

  def test_wait_polls_until_done_and_times_out
    n = 0
    sleeps = []
    @fake = FakeCloud.new do |_req|
      n += 1
      [200, { "job" => self.class.job(n < 3 ? "running" : "done") }]
    end
    c = Kosa8::Cloud.new(api_key: FakeCloud::KEY, base_url: @fake.url, env: {}, timeout: 10,
                         sleeper: ->(s) { sleeps << s }, retry_policy: Kosa8::RetryPolicy::NONE)
    states = []
    j = c.pqc.wait("pqc_1", poll_interval: 2) { |x| states << x["state"] }
    assert_equal "done", j["state"]
    assert_equal %w[running running done], states
    assert_equal [2, 2], sleeps

    n = -100
    err = assert_raises(Kosa8::TimeoutError) { c.pqc.wait("pqc_1", timeout: 1, poll_interval: 5) }
    assert_match(/still running/, err.message)
  end

  def test_services_and_checkout_url_send_nothing
    c = default_cloud
    svc = c.pqc.services
    assert_equal %w[pq_review pq_review_large pq_essentials pq_growth pq_fix_pack enterprise], svc.map { |x| x["item"] }
    assert_equal({ "item" => "pq_review", "name" => "Readiness Review (up to 10 repositories)", "kind" => "one_time" }, svc[0])
    assert_equal %w[contact monthly one_time], svc.map { |x| x["kind"] }.uniq.sort
    svc[0]["item"] = "changed"
    assert_equal "pq_review", Kosa8::CloudPqc.services[0]["item"]
    assert_equal "https://app.kosa8.com/pay/service/pq_review", c.pqc.checkout_url("pq_review")
    assert_equal "https://app.kosa8.com/pay/service/pq_growth?code=SPRING%2025&email=a%2Bb%40acme.com",
                 c.pqc.checkout_url("pq_growth", code: "SPRING 25", email: "a+b@acme.com")
    assert_equal "https://app.kosa8.com/pay/service/pq_fix_pack?email=x%40y.io",
                 Kosa8::CloudPqc.checkout_url("pq_fix_pack", email: "x@y.io")
    assert_equal "https://cal.com/kosa8/30min", c.pqc.checkout_url("enterprise", code: "X")
    ["nope", "", "PQ_REVIEW", nil].each { |bad| assert_raises(ArgumentError) { c.pqc.checkout_url(bad) } }
    assert_empty @fake.seen
  end
end
