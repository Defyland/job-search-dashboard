require "test_helper"

class BackendBrCatalogFlowTest < ActiveSupport::TestCase
  test "seeded backend-br source is scanned and imports an eligible issue in the default cron flow" do
    JobSources::Catalog.seed!
    source = JobSource.find_by!(slug: "backend-br-vagas-github-issues")
    JobSource.where.not(id: source.id).update_all(enabled: false)
    profile = search_profiles(:default)
    issue = {
      number: 941, title: "Senior Ruby on Rails Engineer — Nuvemshop", state: "open",
      labels: [ { name: "verificada" }, { name: "remoto" } ],
      created_at: "2026-11-08T10:00:00Z", html_url: "https://github.com/backend-br/vagas/issues/941",
      body: "### Descrição da vaga\n\nSenior Ruby on Rails Engineer.\n\n### Modelo de trabalho\n\nRemoto\n\n### Localização\n\nBrasil\n\n### Válida até\n\n2026-12-01\n\n### Como se candidatar\n\nhttps://jobs.nuvemshop.com/apply/rails-941"
    }
    fetcher = Object.new
    fetcher.define_singleton_method(:call) { |_url, **| JSON.generate([ issue ]) }
    singleton = JobDiscovery::Fetcher.singleton_class
    original_new = JobDiscovery::Fetcher.method(:new)

    travel_to Time.zone.parse("2026-11-10 12:00:00") do
      singleton.define_method(:new) { |*| fetcher }
      result = JobDiscovery::Orchestrator.new(window_days: 20, trigger_source: :cron, search_profiles: [ profile ]).call
      assert result.success?, result.errors.join("; ")
      scan = result.search_run.source_scans.find_by(job_source: source)
      assert scan, "default source scope must scan the seeded backend-br source"
      assert_equal "succeeded", scan.status
      job = Job.find_by!(source_url: "https://github.com/backend-br/vagas/issues/941")
      assert_equal "https://jobs.nuvemshop.com/apply/rails-941", job.apply_url
      assert JobMatch.exists?(job_id: job.id, search_profile_id: profile.id)
    end
  ensure
    singleton.define_method(:new, original_new) if singleton && original_new
  end

  test "reseeding preserves an existing operator backfill override" do
    JobSources::Catalog.seed!
    source = JobSource.find_by!(slug: "backend-br-vagas-github-issues")
    source.update!(supports_backfill: false)
    JobSources::Catalog.seed!
    assert_not source.reload.supports_backfill?
  end
end
