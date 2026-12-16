require "test_helper"

class JobDiscovery::Adapters::BackendBrGithubIssuesAdapterTest < ActiveSupport::TestCase
  class FakeFetcher
    attr_reader :urls

    def initialize(*responses)
      @responses = responses
      @urls = []
    end

    def call(url, headers: {})
      @urls << [ url, headers ]
      response = @responses.shift
      raise response if response.is_a?(Exception)
      raise "unexpected request: #{url}" unless response

      response
    end
  end

  test "requests bounded open verified pages and dedupes repeated issue numbers" do
    scan = build_source_scan(settings: { "max_pages" => 2 })
    issue = issue_record(number: 1)
    fetcher = FakeFetcher.new(Array.new(100, issue).to_json, [ issue_record(number: 2) ].to_json)

    candidates = adapter(fetcher).scan(source_scan: scan, window_days: 180)

    assert_equal %w[1 2], candidates.map { |candidate| candidate[:external_job_id] }
    queries = fetcher.urls.map { |entry| URI.decode_www_form(URI.parse(entry.first).query).to_h }
    assert_equal %w[1 2], queries.map { |query| query.fetch("page") }
    assert queries.all? { |query| query["state"] == "open" && query["labels"] == "verificada" }
    assert_equal "application/vnd.github+json", fetcher.urls.first.last.fetch("Accept")
  end

  test "keeps issue identity and description while extracting only direct HTTP application links" do
    scan = build_source_scan
    issue = issue_record(number: 12, body: <<~BODY)
      Empresa: Acme
      Local: Brasil, remoto
      Senior Rails Engineer. Atuação remota no Brasil.

      https://example.com/not-the-apply-link

      ## Como se candidatar
      Candidate: http://jobs.acme.com/rails

      ## Observações
      https://example.com/after-apply
    BODY
    candidate = adapter(FakeFetcher.new([ issue ].to_json)).scan(source_scan: scan, window_days: 180).first

    assert_equal "https://github.com/backend-br/vagas/issues/12", candidate[:canonical_url]
    assert_equal "https://github.com/backend-br/vagas/issues/12", candidate[:source_url]
    assert_equal "http://jobs.acme.com/rails", candidate[:apply_url]
    assert_equal "Acme", candidate[:company_name]
    assert_equal "Brasil, remoto", candidate[:location_text]
    assert_includes candidate[:description], "not-the-apply-link"
    assert_match(/brasil/i, candidate[:remote_text])
    assert_equal [ "verificada", "remoto" ], candidate[:payload][:labels]
    assert_equal issue["created_at"], candidate[:payload][:created_at]
  end

  test "uses issue identity for forms and ambiguous job category links" do
    rows = [
      issue_record(number: 13, body: "Empresa: Acme\nRemote Ruby on Rails Brasil.\n\n### Como se candidatar\nhttps://docs.google.com/forms/d/e/123/viewform"),
      issue_record(number: 14, body: "Empresa: Acme\nRemote Ruby on Rails Brasil.\n\n### Como se candidatar\nhttps://acme.example/jobs/engineering")
    ]
    candidates = adapter(FakeFetcher.new(rows.to_json)).scan(source_scan: build_source_scan, window_days: 20)

    assert_equal %w[13 14], candidates.map { |candidate| candidate[:external_job_id] }
    assert_equal [ "https://github.com/backend-br/vagas/issues/13", "https://github.com/backend-br/vagas/issues/14" ], candidates.map { |candidate| candidate[:canonical_url] }
    assert_equal "https://docs.google.com/forms/d/e/123/viewform", candidates.first[:apply_url]
  end

  test "preserves stack in title when issue title has multiple separators" do
    issue = issue_record(number: 12445, body: "### Modelo de trabalho\n\nRemoto\n\n### Localização\n\nBrasil\n\n### Como se candidatar\n\nhttps://jobs.example/apply/12445")
    issue["title"] = "[Remoto] Desenvolvedor Fullstack Pleno - Java & Angular - DB1"

    candidate = adapter(FakeFetcher.new([ issue ].to_json)).scan(source_scan: build_source_scan, window_days: 20).first

    assert_equal "DB1", candidate[:company_name]
    assert_equal "[Remoto] Desenvolvedor Fullstack Pleno - Java & Angular", candidate[:title]
  end

  test "drops old, expired and closed-text candidates, PRs, invalid apply hosts and missing links" do
    scan = build_source_scan
    rows = [
      issue_record(number: 20, created_at: 181.days.ago.iso8601),
      issue_record(number: 21, body: "Vaga encerrada.\n\n## Como se candidatar\nhttps://apply.example/21"),
      issue_record(number: 22, body: "Vaga remota Brasil.\n\n## Como se candidatar\nhttps://wa.me/5511999999999"),
      issue_record(number: 23, body: "Vaga remota Brasil.\n\n## Como se candidatar\nmailto:jobs@example.com"),
      issue_record(number: 24, body: "Vaga remota Brasil.\n\n## Como se candidatar\nhttps://apply.example/24\n\n## Validade\nValidade: #{1.day.ago.to_date.iso8601}"),
      issue_record(number: 25, pull_request: { "url" => "https://api.github.com/repos/backend-br/vagas/pulls/25" }),
      issue_record(number: 26, state: "closed"),
      issue_record(number: 27, body: "Vaga remota Brasil sem seção de candidatura")
    ]

    assert_empty adapter(FakeFetcher.new(rows.to_json)).scan(source_scan: scan, window_days: 180)
  end

  test "extracts real Portuguese and English issue sections and avoids description as remote signal" do
    scan = build_source_scan
    portuguese = issue_record(number: 31, body: <<~BODY)
      ### Sobre a empresa
      A Acme desenvolve produtos.

      ### Descrição da vaga
      Nosso cliente anterior trabalhava remoto no Brasil.

      ### Modelo de trabalho
      Híbrido

      ### Localização
      São Paulo - SP

      ### Válida até
      2027-01-31

      ### Como se candidatar
      https://jobs.example/apply/31
    BODY
    portuguese["title"] = "[São Paulo - Híbrido] Senior Rails Engineer na Acme"
    portuguese["labels"] = [ { "name" => "verificada" }, { "name" => "Híbrido" } ]
    english = issue_record(number: 32, body: <<~BODY)
      ### Work model
      Remote

      ### Location
      Brazil

      ### Valid until
      2027-01-31

      ### How to apply
      https://jobs.example/apply/32
    BODY
    english["title"] = "Senior Rails Engineer - Example Labs"

    travel_to Time.zone.parse("2026-12-16 12:00:00") do
      candidates = adapter(FakeFetcher.new([ portuguese, english ].to_json)).scan(source_scan: scan, window_days: 20)
      pt, en = candidates
      assert_equal "Acme", pt[:company_name]
      assert_equal "São Paulo - SP", pt[:location_text]
      assert_includes pt[:remote_text], "Híbrido"
      refute_includes pt[:remote_text], "cliente anterior"
      assert_equal "2027-01-31", pt[:payload][:valid_through]
      assert_equal "Example Labs", en[:company_name]
      assert_equal "Brazil", en[:location_text]
      assert_includes en[:remote_text], "Remote"
      assert_equal "2027-01-31", en[:payload][:valid_through]
    end
  end

  test "rejects expired section dates and disqualifying labels on recent verified issues" do
    scan = build_source_scan
    travel_to Time.zone.parse("2026-12-16 12:00:00") do
      expired = issue_record(number: 33, body: "### Válida até\n\n2026-12-15\n\n### Como se candidatar\n\nhttps://jobs.example/33")
      expired_en = issue_record(number: 34, body: "### Valid until\n\n2026-12-15\n\n### How to apply\n\nhttps://jobs.example/34")
      rejected = %w[Stale link-quebrado triagem-recusada].each_with_index.map do |label, index|
        issue_record(number: 35 + index).tap { |issue| issue["labels"] << { "name" => label } }
      end
      accepted = issue_record(number: 38)
      candidates = adapter(FakeFetcher.new([ expired, expired_en, *rejected, accepted ].to_json)).scan(source_scan: scan, window_days: 20)
      assert_equal [ "38" ], candidates.map { |candidate| candidate[:external_job_id] }
    end
  end

  test "uses the official application field over earlier copied sections" do
    issue = issue_record(number: 40, body: <<~BODY)
      ## Como se candidatar
      https://old.example/other-job

      ### Modelo de trabalho
      Remoto

      ### Como se candidatar
      https://jobs.example/actual-job
    BODY
    candidate = adapter(FakeFetcher.new([ issue ].to_json)).scan(source_scan: build_source_scan, window_days: 20).first
    assert_equal "https://jobs.example/actual-job", candidate[:apply_url]

    issue["body"] = issue["body"].sub("https://jobs.example/actual-job", "jobs@example.com")
    assert_empty adapter(FakeFetcher.new([ issue ].to_json)).scan(source_scan: build_source_scan, window_days: 20)
  end

  test "explicit onsite model is rejected for remote profiles despite unrelated remote description" do
    scan = build_source_scan
    onsite = issue_record(number: 41, body: "### Descrição da vaga\n\nA equipe anterior era remota no Brasil.\n\n### Modelo de trabalho\n\nPresencial\n\n### Localização\n\nSão Paulo - SP\n\n### Como se candidatar\n\nhttps://jobs.example/41")
    onsite["labels"] = [ { "name" => "verificada" } ]
    remote = issue_record(number: 43, body: "### Modelo de trabalho\n\nRemoto\n\n### Localização\n\nBrasil\n\n### Como se candidatar\n\nhttps://jobs.example/43")
    remote["labels"] = [ { "name" => "verificada" } ]
    candidates = adapter(FakeFetcher.new([ onsite, remote ].to_json)).scan(source_scan: scan, window_days: 20).index_by { |c| c[:external_job_id] }
    assert_equal "rejected", candidates["41"][:classification]
    assert_equal "strong", candidates["43"][:classification]

    profile = search_profiles(:default)
    profile.update!(required_remote: false)
    policy = JobDiscovery::Policy.new(search_profile: profile)
    candidates = JobDiscovery::Adapters::BackendBrGithubIssuesAdapter.new(fetcher: FakeFetcher.new([ onsite ].to_json), policy:).scan(source_scan: scan, window_days: 20)
    assert candidates.all? { |c| c[:classification] == "strong" }
  end

  test "invalid JSON and GitHub forbidden or rate-limit errors remain visible" do
    scan = build_source_scan
    error = ->(code) { JobDiscovery::Fetcher::RequestError.new("request failed: GitHub issues -> #{code}", code:) }

    assert_match(/invalid JSON/, assert_raises(RuntimeError) { adapter(FakeFetcher.new("not-json")).scan(source_scan: scan, window_days: 180) }.message)
    [ 403, 429 ].each do |status|
      raised = assert_raises(JobDiscovery::Fetcher::RequestError) { adapter(FakeFetcher.new(error.call(status))).scan(source_scan: scan, window_days: 180) }
      assert_equal status, raised.code
    end
  end

  private
    def adapter(fetcher)
      JobDiscovery::Adapters::BackendBrGithubIssuesAdapter.new(fetcher:)
    end

    def build_source_scan(settings: {})
      source = job_sources(:workable)
      source.update!(adapter_key: "backend_br_github_issues", supports_backfill: false, scan_window_days: 20, settings:)
      run = SearchRun.create!(trigger_source: :manual, status: :running, window_label: "20d", started_at: Time.current)
      run.source_scans.create!(job_source: source, status: :running, started_at: Time.current)
    end

    def issue_record(number:, body: "Empresa: Acme\nSenior Ruby on Rails Engineer. Remote no Brasil.\n\n## Como se candidatar\nhttps://jobs.example/apply/#{number}", created_at: 2.days.ago.iso8601, pull_request: nil, state: "open")
      {
        "number" => number,
        "title" => "Senior Ruby on Rails Engineer",
        "state" => state,
        "created_at" => created_at,
        "html_url" => "https://github.com/backend-br/vagas/issues/#{number}",
        "pull_request" => pull_request,
        "labels" => [ { "name" => "verificada" }, { "name" => "remoto" } ],
        "body" => body
      }.compact
    end
end
