require "application_system_test_case"

class BackendBrGithubIssuesAcceptanceTest < ApplicationSystemTestCase
  class DeterministicGitHubFetcher
    attr_accessor :body

    def initialize(body)
      @body = body
    end

    def call(_url, **)
      @body
    end
  end

  test "recent eligible backend-br issue is ingested once and survives board reload" do
    source = JobSource.create!(
      name: "backend-br/vagas (GitHub Issues)",
      slug: "backend-br-vagas-github-issues-acceptance",
      host: "github.com",
      base_url: "https://github.com/backend-br/vagas",
      source_kind: :platform,
      adapter_key: "backend_br_github_issues",
      supports_backfill: false,
      scan_window_days: 20,
      settings: { "repository" => "backend-br/vagas" }
    )
    profile = search_profiles(:default)
    existing = jobs(:ruby_role).dup
    existing.assign_attributes(canonical_url: "https://jobs.nuvemshop.com/apply/rails-941", apply_url: "https://jobs.nuvemshop.com/apply/rails-941", fingerprint: "existing-other-source")
    existing.save!
    issues = github_issues_fixture
    issues << issues.first.merge(number: 945, html_url: "https://github.com/backend-br/vagas/issues/945")
    fake_fetcher = DeterministicGitHubFetcher.new(JSON.generate(issues))

    travel_to Time.zone.parse("2026-11-10 12:00:00") do
      with_deterministic_fetcher(fake_fetcher) do
        2.times do |index|
          if index == 1
            travel 1.day
            existing.reload.update!(fingerprint: "ats-refreshed-fingerprint")
            [ issues.first, issues.last ].each do |issue|
              issue[:title] = "Senior Ruby on Rails Developer — Nuvemshop Updated"
              issue[:body] = issue[:body].sub("rails-941", "rails-941-updated")
            end
            fake_fetcher.body = JSON.generate(issues)
          end
          result = JobDiscovery::Orchestrator.new(
            window_days: index.zero? ? 20 : 1,
            source_scope: JobSource.where(id: source.id),
            search_profiles: [ profile ]
          ).call

          assert result.success?, result.errors.join("; ")
        end
      end
    end

    job = Job.find_by!(canonical_url: "https://jobs.nuvemshop.com/apply/rails-941-updated")
    assert_equal existing.id, job.id
    assert_equal Time.zone.parse("2026-11-11 12:00:00"), job.last_seen_at
    assert_equal Time.zone.parse("2026-11-08 10:00:00 UTC"), job.published_at
    discovered = DiscoveredJob.where(job_source: source, external_job_id: "941").order(:id).last!
    assert_equal job.id, discovered.job_id
    other_discovery = DiscoveredJob.where(job_source: source, external_job_id: "945").order(:id).last
    assert_equal discovered.source_scan_id, other_discovery.source_scan_id
    assert_equal job.id, other_discovery.job_id
    refute_equal discovered.fingerprint, other_discovery.fingerprint
    assert_equal "https://github.com/backend-br/vagas/issues/941", discovered.source_url
    assert_equal "Senior Ruby on Rails Developer", job.title
    assert_equal "Nuvemshop Updated", job.company_name
    assert_equal "https://jobs.nuvemshop.com/apply/rails-941-updated", job.apply_url
    assert_equal 1, Job.where(canonical_url: job.canonical_url).count
    assert JobMatch.exists?(job_id: job.id, search_profile_id: profile.id)

    refute Job.exists?(source_url: "https://github.com/backend-br/vagas/issues/942"), "expired issue must not become a job"
    refute Job.exists?(source_url: "https://github.com/backend-br/vagas/issues/943"), "pull request must not become a job"
    refute Job.exists?(source_url: "https://github.com/backend-br/vagas/issues/944"), "issue without direct application URL must not become a job"

    visit new_session_path
    sign_in_as(users(:one))
    visit jobs_path(search_profile_id: profile.id, user_state: :all)
    assert_text "Senior Ruby on Rails Developer"
    assert_text "Nuvemshop Updated"

    reload_url = page.current_url
    visit reload_url
    assert_text "Senior Ruby on Rails Developer"
    assert_text "Nuvemshop Updated"
  end

  private
    def sign_in_as(user)
      session = user.sessions.create!(user_agent: "System Test", ip_address: "127.0.0.1")
      signed_session_id = ActionDispatch::TestRequest.create.cookie_jar.tap { |cookie_jar| cookie_jar.signed[:session_id] = session.id }[:session_id]

      page.driver.browser.manage.add_cookie(name: "session_id", value: signed_session_id, path: "/")
    end

    def with_deterministic_fetcher(fetcher)
      singleton = JobDiscovery::Fetcher.singleton_class
      original_new = JobDiscovery::Fetcher.method(:new)
      singleton.define_method(:new) { |*| fetcher }
      yield
    ensure
      singleton.define_method(:new, original_new) if original_new
    end

    def github_issues_fixture
      [
        {
          number: 941,
          title: "Senior Ruby on Rails Engineer — Nuvemshop",
          state: "open",
          labels: [ { name: "verificada" }, { name: "remoto" } ],
          created_at: "2026-11-08T10:00:00Z",
          html_url: "https://github.com/backend-br/vagas/issues/941",
          body: "### Descrição da vaga\n\nSenior Ruby on Rails Engineer.\n\n### Modelo de trabalho\n\nRemoto\n\n### Localização\n\nBrasil\n\n### Válida até\n\n2026-12-01\n\n### Como se candidatar\n\nhttps://jobs.nuvemshop.com/apply/rails-941"
        },
        {
          number: 942,
          title: "Senior Rails Engineer — vaga encerrada",
          state: "open",
          labels: [ { name: "verificada" }, { name: "remoto" } ],
          created_at: "2026-11-08T10:00:00Z",
          html_url: "https://github.com/backend-br/vagas/issues/942",
          body: "### Modelo de trabalho\n\nRemoto\n\n### Localização\n\nBrasil\n\n### Válida até\n\n2026-11-09\n\n### Como se candidatar\n\nhttps://acme.example/apply/942"
        },
        {
          number: 943,
          title: "Senior Rails Engineer pull request",
          state: "open",
          labels: [ { name: "verificada" }, { name: "remoto" } ],
          created_at: "2026-11-08T10:00:00Z",
          html_url: "https://github.com/backend-br/vagas/issues/943",
          pull_request: { url: "https://api.github.com/repos/backend-br/vagas/pulls/943" },
          body: "Empresa: Example\nRemote Ruby on Rails.\n\n## Como se candidatar\nhttps://example.com/apply/943"
        },
        {
          number: 944,
          title: "Senior Ruby on Rails Developer — Example Labs",
          state: "open",
          labels: [ { name: "verificada" }, { name: "remoto" } ],
          created_at: "2026-11-08T10:00:00Z",
          html_url: "https://github.com/backend-br/vagas/issues/944",
          body: "Empresa: Example Labs\nSenior Ruby on Rails Engineer. Trabalho remoto no Brasil."
        }
      ]
    end
end
