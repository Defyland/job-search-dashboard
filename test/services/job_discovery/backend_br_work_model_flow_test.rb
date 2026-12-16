require "test_helper"

class JobDiscovery::BackendBrWorkModelFlowTest < ActiveSupport::TestCase
  class GithubFetcher
    def initialize(issues)
      @issues = issues
    end

    def call(_url, **)
      JSON.generate(@issues)
    end
  end

  test "canonical backend br source carries its work model through discovery and ingestion" do
    JobSources::Catalog.seed!
    source = JobSource.find_by!(slug: "backend-br-vagas-github-issues")
    profile = search_profiles(:default)
    issues = [ issue(801, "Remoto"), issue(802, "Não remoto"), issue(803, nil), issue(804, "Híbrido") ]

    singleton = JobDiscovery::Fetcher.singleton_class
    original_new = JobDiscovery::Fetcher.method(:new)
    singleton.define_method(:new) { |*| GithubFetcher.new(issues) }
    result = JobDiscovery::Orchestrator.new(
      window_days: 20, source_scope: JobSource.where(id: source.id), search_profiles: [ profile ]
    ).call

    assert result.success?, result.errors.join("; ")
    assert_equal 1, result.summary[:imported_count]
    assert_equal 3, result.summary[:rejected_count]
    job = Job.find_by!(apply_url: "https://jobs.example.com/apply/801")
    assert JobMatch.exists?(job: job, search_profile: profile)
    assert_equal job.id, DiscoveredJob.find_by!(source_scan: result.search_run.source_scans.first, external_job_id: "801").job_id
    %w[802 803 804].each do |number|
      refute Job.exists?(apply_url: "https://jobs.example.com/apply/#{number}"), number
      assert_equal "rejected", DiscoveredJob.find_by!(source_scan: result.search_run.source_scans.first, external_job_id: number).classification
    end
  ensure
    singleton.define_method(:new, original_new) if original_new
  end

  private
    def issue(number, model)
      {
        number:, title: "Senior React Engineer — Acme", state: "open", labels: [ { name: "verificada" } ],
        created_at: 1.day.ago.iso8601, html_url: "https://github.com/backend-br/vagas/issues/#{number}",
        body: "### Descrição da vaga\nNo passado era remoto durante a pandemia.\n\n### Modelo de trabalho\n#{model || '_No response_'}\n\n### Localização\nBrasil\n\n### Como se candidatar\nhttps://jobs.example.com/apply/#{number}"
      }
    end
end
