# frozen_string_literal: true

module Kosa8
  # Quick jobs: what a cloud sandbox can do, in plain words. The jobs and the
  # wording are the API's, the same as in the kosa8 web app, desktop app and
  # CLI. A command kosa8 AI wrote never runs without confirmed: true.
  class CloudSandbox
    QUICK_READY = { "ok" => true, "headline" => "It is ready",
                    "detail" => "Only people you give the link to can open it. The link works for one hour." }.freeze

    # Jobs that fit what the sandbox holds (Hashes: "id", "title", "says",
    # "kind", "command"). Runs nothing, wakes nothing.
    def quick_jobs
      @cloud.request("GET", path("/quick"))["jobs"] || []
    end

    # What to suggest next, in words #quick_plan takes, or nil. after: the id
    # of the job that just went well.
    def quick_next(after: nil)
      q = after ? "?after=#{URI.encode_www_form_component(after)}" : ""
      @cloud.request("GET", path("/quick") + q)["suggest"]
    end

    # Plain words to a proposal: "kind" is "job", "command" (show "shown" and
    # "says" to a person first), "agent", or "answer" ("headline" and "says").
    def quick_plan(say)
      @cloud.request("POST", path("/quick"), { "say" => say })
    end

    # Do a job from #quick_jobs or #quick_plan and say how it went: "ok",
    # "headline", "detail", and "exit" with "output", or "url" for a page.
    def quick_run(plan, confirmed: false, timeout: 600, poll_interval: 1)
      raise Error, "this is an answer, not a job: #{plan['says']}" if plan["kind"] == "answer"
      raise Error, "this is a task for the kosa8 AI agent, not a job: start it in the kosa8 app, or with `kosa8 cloud do`" if plan["kind"] == "agent"
      if (plan["drafted"] || plan.dig("job", "drafted")) && !confirmed
        raise Error, "kosa8 AI wrote this command: #{plan['shown'] || plan['command']}. #{plan['says']} Show it to a person, then pass confirmed: true"
      end

      job = plan["job"] || plan
      serve = job["kind"] == "serve"
      listed = serve ? quick_ports : []
      had = quick_reach(listed)
      return quick_ready(job["port"]) if serve && had.include?(job["port"])

      body = { "cmd" => ["sh", "-c", job["command"]] }
      body.merge!("drafted" => true, "asked" => job["title"].to_s) if job["drafted"] # for the audit log
      if job["kind"] == "quick"
        r = @cloud.request("POST", path("/exec"), body)
        return quick_said(job, r["exit"], r["stdout"].to_s + r["stderr"].to_s)
      end
      bg = @cloud.request("POST", path("/exec"), body.merge("background" => true))["exec"]["id"]
      deadline = Time.now + timeout
      misses = 0
      loop do
        begin
          x = background_exec(bg)
          misses = 0
        rescue Error => e # the command goes on without us
          misses += 1
          raise Error, "#{job['title']}: can not tell how #{bg} is doing: #{e.message}" if misses >= 5

          x = { "state" => "running" }
        end
        return quick_said(job, x["exit"], quick_output(bg, x)) if x["state"] != "running"

        now = serve ? quick_ports : []
        open = quick_reach(now)
        up = job["port"] ? open.find { |p| p == job["port"] } : (listed && (open - had).min)
        return quick_ready(up) if up

        if Time.now > deadline
          local = (now || []).any? { |p| p["loopback"] && (job["port"].nil? || p["port"] == job["port"]) }
          raise TimeoutError, "#{job['title']}: still going after #{timeout} s, as #{bg}" \
                              "#{local ? '; its server listens on 127.0.0.1 only, so start it on 0.0.0.0' : ''}"
        end
        Kernel.sleep(poll_interval)
      end
    end

    private

    # nil where the host can not list them.
    def quick_ports
      ports
    rescue Error
      nil
    end

    # One bound to 127.0.0.1 can not be previewed.
    def quick_reach(list)
      (list || []).reject { |p| p["loopback"] }.map { |p| p["port"] }
    end

    def quick_ready(port)
      QUICK_READY.merge("url" => previews.create(port, expires_in_s: 3600)["url"])
    end

    # Past 1 MiB a status carries no output: read its end.
    def quick_output(bg, x)
      return x["output"].to_s unless x["output"].nil? && x["output_truncated"]

      at = [0, x["output_bytes"].to_i - 16_000].max
      @cloud.request("GET", path("/exec/#{Kosa8.enc(bg)}?offset=#{at}"))["exec"]["output"].to_s
    rescue Error
      "(the output is long: read #{x['output_path']})"
    end

    # The command has run: a failure to word it must not look like one of the command.
    def quick_said(job, code, out)
      said = { "ok" => code == 0, "headline" => code == 0 ? "Done" : "That did not work", "detail" => "" }
      if code.nil?
        said = { "ok" => false, "headline" => "It stopped without an answer", "detail" => "Try again." }
      else
        part = out.length > 8000 ? "#{out[0, 4000]}\n#{out[-4000..-1]}" : out
        begin
          said = @cloud.request("POST", path("/quick/result"), { "job" => job["id"], "exit" => code, "output" => part })
        rescue Error
          nil
        end
      end
      said.merge("exit" => code, "output" => out)
    end
  end
end
