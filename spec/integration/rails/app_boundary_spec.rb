# frozen_string_literal: true

# What reaches Rails.error, as [error, source]. Subscribed once: Rails 7.0 has
# no unsubscribe.
module AppBoundarySpecReports
  class << self
    def collected = (@collected ||= [])
    def report(error, **context) = collected << [error, context[:source]]

    def install!
      @install ||= Rails.error.subscribe(self) || true
      collected.clear
    end
  end
end

# The Rails executor as busybee's host-app boundary, booted through the demo app.
# To run: TEST_RAILS_INTEGRATION=1 bundle exec appraisal rails-8.1-concurrent-1.3 rspec spec/integration/rails/
RSpec.describe "the Rails executor around each unit of work", :rails do
  around do |example|
    next skip("Requires TEST_RAILS_INTEGRATION=1 to boot demo Rails app") unless ENV["TEST_RAILS_INTEGRATION"]

    AppBoundarySpecReports.install!
    without_busybee_hooks(:all) { example.run } # the demo's own hooks
  end

  let(:reported) { AppBoundarySpecReports.collected }

  let(:current) do
    require "active_support/current_attributes"
    stub_const("AppBoundarySpecCurrent", Class.new(ActiveSupport::CurrentAttributes) { attribute :tenant })
  end

  def worker_class(&perform)
    Class.new(Busybee::Worker) do
      job_type "app_boundary"
      define_method(:perform, &perform)
    end
  end

  def at_least?(version) = ActiveSupport.gem_version >= Gem::Version.new(version)

  def three_jobs_on_one_worker(worker)
    client = build_test_client
    execute_worker(worker, jobs: Array.new(3) { |i| build_test_job(type: "app_boundary", client: client, key: 10 + i) })
  end

  it "registers the busybee.app_boundary initializer" do
    expect(Rails.application.initializers.map(&:name)).to include("busybee.app_boundary")
  end

  it "starts each job on one worker with fresh Current attributes" do
    current_class = current
    seen = []
    three_jobs_on_one_worker(worker_class do
      seen << current_class.tenant
      current_class.tenant = "tenant-#{job.key}"
      {}
    end)

    expect(seen).to eq([nil, nil, nil])
  end

  it "runs each job with the query cache on" do
    ActiveRecord::Base.connection # the pool the executor's query-cache hook enables
    cache = []
    three_jobs_on_one_worker(worker_class { (cache << ActiveRecord::Base.connection.query_cache_enabled) && {} })

    expect(cache).to eq([true, true, true])
  end

  # Before 7.2 the executor reports only StandardErrors, so this holds there with or without the carry.
  it "keeps a Shutdown that stops the worker out of the error reporter, which reports every exception from 7.2 on" do
    worker = start_test_worker(worker_class { raise Busybee::Worker::Shutdown, "replica lag" })
    expect { worker.activate([build_test_job(type: "app_boundary", client: worker.client)]) }.
      to raise_error(Busybee::Worker::Shutdown)
    expect([worker.stop_reason, reported]).to eq([:unhealthy, []])
  end

  it "reports an error escaping busybee's own code, naming the boundary's source where Rails takes one" do
    bug = NoMethodError.new("a busybee bug")

    expect { Busybee::Runner::AppBoundary.around("job.busybee") { raise bug } }.to raise_error(be(bug))
    expect(reported).to eq([[bug, at_least?("7.1") ? "job.busybee" : nil]])
  end

  it "reports an error that pulls the fire alarm wherever Rails' executor reports every exception (7.2 on)" do
    alarm = NoMemoryError.new("simulated")

    expect { execute_worker(worker_class { raise alarm }) }.to raise_error(be(alarm))
    expect(reported.map(&:first)).to eq(at_least?("7.2") ? [alarm] : [])
  end
end
