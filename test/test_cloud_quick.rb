# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "json"
require "minitest/autorun"
require "kosa8"

# Quick jobs in plain words: a job, a page, and a drafted command that waits.
class CloudQuickTest < Minitest::Test
  HEALTH = { "id" => "health", "kind" => "quick", "command" => "df" }.freeze

  def test_quick
    ran = []
    up = []
    answer = lambda do |method, url, _headers, body, _timeout|
      b = body ? JSON.parse(body) : {}
      out = case "#{method} #{url.sub('https://cp.test/v1/sandboxes/sbx_1', '')}"
            when "GET /quick?after=table%3Aa" then { suggest: "Next" }
            when "GET https://cp.test/v1/start" then { suggest: "Make a quiz" }
            when "POST https://cp.test/v1/start" then { task: b }
            when "GET /quick" then { jobs: [HEALTH, { id: "start", kind: "serve", command: "serve" }] }
            when "POST /quick" then { kind: "command", drafted: true, shown: "rm x", says: "It can delete things.", job: HEALTH }
            when "POST /exec"
              ran << b["cmd"][2]
              up << { port: 3000 } if b["background"]
              b["background"] ? { exec: { id: "bg_1", state: "running" } } : { exit: 0, stdout: "out", stderr: "" }
            when "GET /exec/bg_1" then { exec: { id: "bg_1", state: "running" } }
            when "GET /ports" then { ports: up }
            when "POST /previews" then { preview: { port: 3000, url: "https://x.test/" } }
            when "POST /quick/result" then { ok: true, headline: "Yes, it is healthy" }
            else flunk "#{method} #{url}"
            end
      [200, JSON.generate(out), {}]
    end
    cloud = Kosa8::Cloud.new(api_key: "k8c_live_testkey", base_url: "https://cp.test", env: {}, transport: answer)
    box = Kosa8::CloudSandbox.new(cloud, { "id" => "sbx_1", "state" => "running" })
    assert_equal "Make a quiz", cloud.recommend["suggest"]
    assert_equal({ "say" => "a report", "file" => "a.csv" }, cloud.plan_start("a report", file: "a.csv")["task"])
    assert_equal "Next", box.quick_next(after: "table:a")
    jobs = box.quick_jobs
    r = box.quick_run(jobs[0])
    assert_equal ["Yes, it is healthy", 0, "out"], r.values_at("headline", "exit", "output")
    assert_equal "https://x.test/", box.quick_run(jobs[1])["url"]
    plan = box.quick_plan("delete x")
    assert_raises(Kosa8::Error) { box.quick_run(plan) }
    assert_equal %w[df serve], ran
    assert box.quick_run(plan, confirmed: true)["ok"]
  end

  # The right port, a missed poll, long output, no exit code, the audit words.
  def test_edges
    ran = []
    asked = said = 0
    port = nil
    answer = lambda do |method, url, _headers, body, _timeout|
      b = body ? JSON.parse(body) : {}
      code = 200
      out = case "#{method} #{url.sub('https://cp.test/v1/sandboxes/sbx_1', '')}"
            when "POST /exec"
              ran << b
              b["background"] ? { exec: { id: "bg_1", state: "running" } } : { exit: 0, stdout: "out", stderr: "" }
            when "GET /exec/bg_1?offset=1984000" then { exec: { id: "bg_1", state: "exited", output: "the end" } }
            when "GET /exec/bg_1"
              asked += 1
              code = 404 if asked == 1
              if asked == 1 then { error: "not_found", message: "blink" }
              elsif ran.last["cmd"][2] == "serve" then { exec: { id: "bg_1", state: "running" } }
              else { exec: { id: "bg_1", state: "exited", exit: nil, output: nil, output_truncated: true, output_bytes: 2_000_000 } }
              end
            when "GET /ports" then { ports: [{ port: 5432 }] + (ran.empty? ? [] : [{ port: 9000, loopback: true }, { port: 8080 }]) }
            when "POST /previews"
              port = b["port"]
              { preview: { url: "https://x.test/" } }
            when "POST /quick/result"
              said += 1
              code = 400
              { error: "bad", message: "no" }
            else flunk "#{method} #{url}"
            end
      [code, JSON.generate(out), {}]
    end
    cloud = Kosa8::Cloud.new(api_key: "k8c_live_testkey", base_url: "https://cp.test", env: {}, transport: answer)
    box = Kosa8::CloudSandbox.new(cloud, { "id" => "sbx_1", "state" => "running" })
    box.quick_run({ "id" => "app", "title" => "App", "kind" => "serve", "command" => "serve" }, poll_interval: 0)
    assert_equal 8080, port
    r = box.quick_run({ "id" => "t", "title" => "T", "kind" => "long", "command" => "x" }, poll_interval: 0)
    assert_equal [false, nil, "the end", 0], [r["ok"], r["exit"], r["output"], said]
    job = { "id" => "words", "title" => "delete x", "kind" => "quick", "command" => "rm x", "drafted" => true }
    r = box.quick_run({ "kind" => "command", "drafted" => true, "job" => job }, confirmed: true)
    assert_equal [true, "Done", "out"], r.values_at("ok", "headline", "output")
    assert_equal [true, "delete x"], ran.last.values_at("drafted", "asked")
  end
end
