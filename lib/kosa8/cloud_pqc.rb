# frozen_string_literal: true

require "uri"

# Post-quantum cryptography (cloud.pqc). A job scans a repository of the
# org's connected GitHub in a fresh sandbox (static checks, no AI), probes the
# live TLS endpoints given (did the server negotiate hybrid X25519MLKEM768?),
# runs the chosen pq-* AI agents (a read-only answer or a draft pull request
# each) and writes a report signed with Ed25519 and ML-DSA-65 (FIPS 204). An
# attestation records what kosa8 observed for the whole org. Answers are the
# API's own Hashes.
#
# Reports and attestations are self-assessments with evidence, not
# certifications: no body certifies an application as post-quantum. For
# expert help with a migration see https://kosa8.com/post-quantum-migration.
module Kosa8
  class Cloud
    # Post-quantum scans, signed reports and attestations (a CloudPqc).
    attr_reader :pqc

    alias initialize_without_pqc initialize
    def initialize(**kw)
      initialize_without_pqc(**kw)
      @pqc = CloudPqc.new(self)
    end
  end

  # cloud.pqc: scan, wait, report, attest, verify.
  class CloudPqc
    # The states a job ends in.
    DONE = %w[done failed cancelled].freeze

    # Where a post-quantum service is paid for: CHECKOUT_BASE + item.
    CHECKOUT_BASE = "https://app.kosa8.com/pay/service/"

    # Where the Enterprise service starts: a call with kosa8's people.
    ENTERPRISE_URL = "https://cal.com/kosa8/30min"

    # kosa8's post-quantum services; prices are at https://kosa8.com/pricing/#pq-services.
    SERVICES = [
      { "item" => "pq_review", "name" => "Readiness Review (up to 10 repositories)", "kind" => "one_time" },
      { "item" => "pq_review_large", "name" => "Readiness Review (up to 50 repositories)", "kind" => "one_time" },
      { "item" => "pq_essentials", "name" => "Essentials retainer", "kind" => "monthly" },
      { "item" => "pq_growth", "name" => "Growth retainer (3-month minimum)", "kind" => "monthly" },
      { "item" => "pq_fix_pack", "name" => "5 extra fix pull requests", "kind" => "one_time" },
      { "item" => "enterprise", "name" => "Enterprise", "kind" => "contact" }
    ].map(&:freeze).freeze

    # kosa8's post-quantum services, fresh Hashes each call:
    # [{"item", "name", "kind"}], kind one_time, monthly or contact. No
    # network; no prices here (https://kosa8.com/pricing/#pq-services).
    def self.services
      SERVICES.map(&:dup)
    end

    # The page that pays for one post-quantum service, with no network call:
    # CHECKOUT_BASE + item, with code: (a discount or referral code) and
    # email: as URL-encoded query parameters when given. "enterprise" answers
    # ENTERPRISE_URL. An item not in services raises ArgumentError.
    def self.checkout_url(item, code: nil, email: nil)
      items = SERVICES.map { |s| s["item"] }
      unless items.include?(item)
        raise ArgumentError, "unknown post-quantum service #{item.inspect}; it is one of #{items.join(', ')}"
      end
      return ENTERPRISE_URL if item == "enterprise"

      enc = ->(v) { URI.encode_www_form_component(v.to_s).gsub("+", "%20") }
      q = []
      q << "code=#{enc.call(code)}" unless code.nil? || code.to_s.empty?
      q << "email=#{enc.call(email)}" unless email.nil? || email.to_s.empty?
      q.empty? ? "#{CHECKOUT_BASE}#{item}" : "#{CHECKOUT_BASE}#{item}?#{q.join('&')}"
    end

    def initialize(cloud)
      @cloud = cloud
    end

    def inspect
      "#<Kosa8::CloudPqc>"
    end

    # True when a job (a Hash) has finished: done, failed or cancelled.
    def self.done?(job)
      job.is_a?(Hash) && DONE.include?(job["state"])
    end

    # {"checks" => [{id, area, title}], "agents" => [{id, title, says, read_only, kind}], "statement"}.
    def catalog
      @cloud.request("GET", "/v1/pqc/catalog")
    end

    # Start a job on one repository (owner/name): the scan and live TLS probe,
    # then the agents, then the signed report. Answers the job at once; #wait
    # for the end. +gate+ is {min_score:, fail_on_fail:, require:} for CI;
    # validate: false runs only the agents.
    def scan(repo, ref: nil, endpoints: nil, agents: nil, checks: nil, agent: nil, validate: nil, gate: nil)
      body = { "repo" => BotArgs.need("repo", repo) }
      pick(@cloud.request("POST", "/v1/pqc/jobs", job_body(body, ref, endpoints, agents, checks, agent, validate, gate)), "job")
    end

    # One job per repository (each on its default branch) as one program with
    # a combined report: {id, repos, state, score, gate_passed, pull_requests, jobs, url}.
    def scan_repos(repos, endpoints: nil, agents: nil, checks: nil, agent: nil, validate: nil, gate: nil)
      raise ArgumentError, "repos must be a non-empty Array of owner/name" unless repos.is_a?(Array) && !repos.empty?

      r = @cloud.request("POST", "/v1/pqc/jobs",
                         job_body({ "repos" => repos }, nil, endpoints, agents, checks, agent, validate, gate))
      r.is_a?(Hash) && r["program"].is_a?(Hash) ? r["program"] : pick(r, "job")
    end

    # The org's 30 most recent jobs, newest first.
    def jobs
      r = @cloud.request("GET", "/v1/pqc/jobs")
      (r.is_a?(Hash) && r["jobs"]) || []
    end

    # One job, with each item's summary and, once done, "report" => {content, sha256, signature}.
    def job(id)
      pick(@cloud.request("GET", job_path(id)), "job")
    end

    # Stop a job (Kosa8::ConflictError when it has finished).
    def cancel(id)
      pick(@cloud.request("POST", "#{job_path(id)}/cancel", {}), "job")
    end

    # Poll every +poll_interval+ seconds until the job is done, failed or
    # cancelled; the block (if given) gets each poll's job. Kosa8::TimeoutError
    # after +timeout+ seconds (nil waits as long as it takes); the job keeps running.
    def wait(id, timeout: 3600, poll_interval: 5)
      deadline = timeout.nil? ? nil : Time.now + timeout
      loop do
        j = job(id)
        yield j if block_given?
        return j if CloudPqc.done?(j)
        if deadline && Time.now + poll_interval > deadline
          raise TimeoutError, "post-quantum job #{id} was still #{j['state']} after #{timeout} s"
        end

        @cloud.sleeper.call(poll_interval)
      end
    end

    # A finished job's signed report as Markdown (Kosa8::ConflictError until it finishes).
    def report(id)
      text("#{job_path(id)}/report")
    end

    # A whole-platform run: {"program", "report"?}; the report (signed like a
    # job's) comes once every job is done.
    def program(id)
      @cloud.request("GET", "/v1/pqc/programs/#{Kosa8.enc(BotArgs.need("id", id))}")
    end

    # Each running or sleeping sandbox's post-quantum status: {"sandboxes" =>
    # {id => row}, "swarms", "runs", "agents" (nil without audit:read),
    # "tool_policy", "attestation"}.
    def posture
      @cloud.request("GET", "/v1/pqc/posture")
    end

    # Make and sign a new attestation of the org, valid 30 days; share: true
    # (an admin key) also makes a public link.
    def attest(share: false)
      pick(@cloud.request("POST", "/v1/pqc/attestations", share ? { "share" => true } : {}), "attestation")
    end

    # The org's attestations, newest first (without their content).
    def attestations
      r = @cloud.request("GET", "/v1/pqc/attestations")
      (r.is_a?(Hash) && r["attestations"]) || []
    end

    # One attestation with its signed "content", "sha256" and "signature".
    def attestation(id)
      pick(@cloud.request("GET", att_path(id)), "attestation")
    end

    # One attestation as Markdown.
    def attestation_report(id)
      text("#{att_path(id)}/report")
    end

    # A public link to an attestation until it expires (admin): "share_url".
    def share(id)
      pick(@cloud.request("POST", "#{att_path(id)}/share", {}), "attestation")
    end

    # Remove an attestation's public link (admin).
    def unshare(id)
      pick(@cloud.request("DELETE", "#{att_path(id)}/share"), "attestation")
    end

    # kosa8's public keys, to check a report offline:
    # {"alg", "ed25519", "ml_dsa_65", "encoding", "signs", "both_required"}.
    def key
      @cloud.request("GET", "/v1/pqc/key")
    end

    # Check a report's two signatures: {"valid", "ed25519", "ml_dsa_65",
    # "sha256", "signed"}; valid only when both verify. Pass a report as kosa8
    # gave it (a Hash with "content" and "signature", such as job["report"] or
    # an attestation), or its content and signature.
    def verify(report_or_content, signature = nil)
      content = report_or_content
      if signature.nil? && report_or_content.is_a?(Hash)
        content = report_or_content["content"] || report_or_content[:content]
        signature = report_or_content["signature"] || report_or_content[:signature]
      end
      unless content.is_a?(Hash) && signature.is_a?(Hash)
        raise ArgumentError, "verify needs the report's content and signature (Hashes, as kosa8 gave them)"
      end

      @cloud.request("POST", "/v1/pqc/verify", { "content" => content, "signature" => signature })
    end

    # kosa8's post-quantum services (no network); see CloudPqc.services.
    def services
      self.class.services
    end

    # The page that pays for one service (no network); see CloudPqc.checkout_url.
    def checkout_url(item, code: nil, email: nil)
      self.class.checkout_url(item, code: code, email: email)
    end

    private

    def job_path(id)
      "/v1/pqc/jobs/#{Kosa8.enc(BotArgs.need("id", id))}"
    end

    def att_path(id)
      "/v1/pqc/attestations/#{Kosa8.enc(BotArgs.need("id", id))}"
    end

    def text(path)
      @cloud.request_bytes("GET", path, raw: true).force_encoding(Encoding::UTF_8)
    end

    def pick(r, key)
      r.is_a?(Hash) && r[key].is_a?(Hash) ? r[key] : r
    end

    def job_body(body, ref, endpoints, agents, checks, agent, validate, gate)
      if validate == false && (agents.nil? || agents.empty?)
        raise ArgumentError, "a post-quantum job needs the scan (validate) or at least one agent"
      end

      BotArgs.put(body, ref: ref, endpoints: endpoints, checks: checks, agents: agents, agent: agent, validate: validate)
      body["gate"] = gate_body(gate) unless gate.nil?
      body
    end

    def gate_body(gate)
      raise ArgumentError, "gate must be a Hash (min_score:, fail_on_fail:, require:)" unless gate.is_a?(Hash)

      g = gate.each_with_object({}) { |(k, v), h| h[k.to_s] = v }
      extra = g.keys - %w[min_score fail_on_fail require]
      raise ArgumentError, "gate has no #{extra.join(', ')}; use min_score, fail_on_fail, require" unless extra.empty?
      ms = g["min_score"]
      raise ArgumentError, "gate min_score must be a whole number from 0 to 100" unless ms.nil? || (ms.is_a?(Integer) && ms.between?(0, 100))

      g
    end
  end
end
