require "test_helper"

class JobDiscovery::BackendBrIdentityTest < ActiveSupport::TestCase
  class Fetcher
    attr_accessor :issues

    def call(*)
      issues.to_json
    end
  end

  class Registry
    def initialize(fetcher)
      @fetcher = fetcher
    end

    def supports?(_key) = true
    def fetch(_key) = self
    def new(policy:) = JobDiscovery::Adapters::BackendBrGithubIssuesAdapter.new(fetcher: @fetcher, policy:)
  end

  class NoopSeeder
    def initialize(**); end
    def call = {}
  end

  test "distinct issues sharing a general application page remain distinct and stable across scans" do
    source = source_record
    fetcher = Fetcher.new
    fetcher.issues = [ issue(801, "https://acme.example/careers?utm_source=github", "Ruby on Rails"), issue(802, "https://acme.example/careers?utm_source=other", "React") ]

    2.times do
      result = scan(source, fetcher)
      assert result.success?, result.errors.inspect
    end

    discoveries = source.discovered_jobs.order(:id).group_by(&:external_job_id)
    assert_equal [ "strong" ], discoveries.fetch("801").map(&:classification).uniq, discoveries.fetch("801").map(&:exclusion_reason).inspect
    assert_equal [ "strong" ], discoveries.fetch("802").map(&:classification).uniq, discoveries.fetch("802").map(&:exclusion_reason).inspect
    first = discoveries.fetch("801").map(&:job_id).uniq
    second = discoveries.fetch("802").map(&:job_id).uniq
    assert_equal 1, first.size
    assert_equal 1, second.size
    assert first.first.present?
    assert second.first.present?
    refute_equal first.first, second.first
    assert_equal "https://github.com/backend-br/vagas/issues/801", Job.find(first.first).canonical_url
    assert_equal "https://github.com/backend-br/vagas/issues/802", Job.find(second.first).canonical_url
    assert_equal "https://acme.example/careers", Job.find(first.first).apply_url
  end

  test "a specific application URL still joins an existing job from another source" do
    source = source_record
    existing = jobs(:ruby_role).dup
    existing.assign_attributes(canonical_url: "https://acme.gupy.io/jobs/123", apply_url: "https://acme.gupy.io/jobs/123", fingerprint: "other-source-123")
    existing.save!
    fetcher = Fetcher.new
    fetcher.issues = [ issue(803, "https://acme.gupy.io/candidates/jobs/123/apply?utm_source=github", "Ruby on Rails"), issue(804, "https://acme.gupy.io/candidates/jobs/123/apply?utm_source=other", "Ruby on Rails") ]

    result = scan(source, fetcher)
    assert result.success?, result.errors.inspect
    discovery = result.search_run.discovered_jobs.find_by!(external_job_id: "803")
    assert_equal existing.id, discovery.job_id
    assert_equal existing.id, result.search_run.discovered_jobs.find_by!(external_job_id: "804").job_id
    assert_equal 1, Job.where(canonical_url: "https://acme.gupy.io/jobs/123").count
  end

  test "an edited issue does not overwrite a different job already using its new URL" do
    source = source_record
    fetcher = Fetcher.new
    fetcher.issues = [ issue(805, "https://acme.example/careers", "Ruby on Rails") ]
    initial = scan(source, fetcher)
    assert initial.success?, initial.errors.inspect
    original = initial.search_run.discovered_jobs.find_by!(external_job_id: "805").job
    assert original

    other = jobs(:ruby_role).dup
    other.assign_attributes(canonical_url: "https://acme.gupy.io/jobs/456", apply_url: "https://acme.gupy.io/jobs/456", fingerprint: "other-source-456")
    other.save!
    fetcher.issues = [ issue(805, "https://acme.gupy.io/jobs/456", "Ruby on Rails") ]
    result = scan(source, fetcher)

    assert result.success?, result.errors.inspect
    assert_equal original.id, result.search_run.discovered_jobs.find_by!(external_job_id: "805").job_id
    assert_equal "https://github.com/backend-br/vagas/issues/805", original.reload.canonical_url
    assert_equal "https://acme.gupy.io/jobs/456", original.apply_url
    assert_equal "https://acme.gupy.io/jobs/456", other.reload.canonical_url
  end

  test "two previously linked issues changing to the same new URL preserve both jobs" do
    source = source_record
    fetcher = Fetcher.new
    fetcher.issues = [ issue(806, "https://acme.example/careers", "Ruby on Rails"), issue(807, "https://acme.example/careers", "React") ]
    initial = scan(source, fetcher)
    assert initial.success?, initial.errors.inspect
    initial_jobs = initial.search_run.discovered_jobs.index_by(&:external_job_id).transform_values(&:job_id)
    assert initial_jobs.fetch("806").present?
    assert initial_jobs.fetch("807").present?
    refute_equal initial_jobs.fetch("806"), initial_jobs.fetch("807")

    fetcher.issues = [ issue(806, "https://acme.gupy.io/jobs/789", "Ruby on Rails"), issue(807, "https://acme.gupy.io/jobs/789", "React") ]
    result = scan(source, fetcher)

    assert result.success?, result.errors.inspect
    discoveries = result.search_run.discovered_jobs.index_by(&:external_job_id)
    assert_equal initial_jobs.fetch("806"), discoveries.fetch("806").job_id
    assert_equal initial_jobs.fetch("807"), discoveries.fetch("807").job_id
    assert_equal 2, Job.where(id: initial_jobs.values).count
    assert_equal 1, Job.where(id: initial_jobs.values, canonical_url: "https://acme.gupy.io/jobs/789").count
    assert_equal [ "https://acme.gupy.io/jobs/789" ], Job.where(id: initial_jobs.values).distinct.pluck(:apply_url)
  end

  test "new and previously linked issues sharing a new URL preserve both jobs in either order" do
    source = source_record
    fetcher = Fetcher.new
    [ true, false ].each_with_index do |new_first, index|
      old_number = 810 + index * 2
      new_number = old_number + 1
      target = "https://acme.gupy.io/jobs/#{900 + index}"
      fetcher.issues = [ issue(old_number, "https://acme.example/careers", "Ruby on Rails") ]
      initial = scan(source, fetcher)
      assert initial.success?, initial.errors.inspect
      old_id = initial.search_run.discovered_jobs.find_by!(external_job_id: old_number.to_s).job_id
      assert old_id

      old_issue = issue(old_number, target, "Ruby on Rails")
      new_issue = issue(new_number, target, "React")
      fetcher.issues = new_first ? [ new_issue, old_issue ] : [ old_issue, new_issue ]
      result = scan(source, fetcher)
      assert result.success?, result.errors.inspect
      discoveries = result.search_run.discovered_jobs.index_by(&:external_job_id)
      assert_equal old_id, discoveries.fetch(old_number.to_s).job_id
      new_id = discoveries.fetch(new_number.to_s).job_id
      assert new_id
      refute_equal old_id, new_id
      assert_equal 2, Job.where(id: [ old_id, new_id ]).count
      assert_equal [ target ], Job.where(id: [ old_id, new_id ]).distinct.pluck(:apply_url)
    end
  end

  private
    def source_record
      JobSource.create!(name: "Identity test", slug: "backend-br-identity-test", host: "github.com", base_url: "https://github.com/backend-br/vagas", source_kind: :platform, adapter_key: "backend_br_github_issues", supports_backfill: false, scan_window_days: 20, settings: {})
    end

    def scan(source, fetcher)
      JobDiscovery::Orchestrator.new(window_days: 20, source_scope: JobSource.where(id: source.id), registry: Registry.new(fetcher), search_profiles: [ search_profiles(:default) ], search_index_seeder_class: NoopSeeder).call
    end

    def issue(number, apply_url, stack)
      { number:, title: "Senior #{stack} Engineer na Acme", state: "open", created_at: 2.days.ago.iso8601, html_url: "https://github.com/backend-br/vagas/issues/#{number}", labels: [ { name: "verificada" }, { name: "remoto" } ], body: "Empresa: Acme\nLocal: Brasil, remoto\nSenior #{stack} Engineer. Remote no Brasil.\n\n### Como se candidatar\n#{apply_url}" }
    end
end
