# frozen_string_literal: true

# shutdown_on against a real ActiveRecord adapter, which raises its own wrapper
# with the driver's error as the cause.
#
# To run: TEST_RAILS_INTEGRATION=1 bundle exec appraisal rails-8.1-concurrent-1.3 \
#   rspec spec/integration/rails/shutdown_on_spec.rb
RSpec.describe "shutdown_on under ActiveRecord", :rails do
  before do
    skip "Requires TEST_RAILS_INTEGRATION=1 to boot demo Rails app" unless ENV["TEST_RAILS_INTEGRATION"]
  end

  around { |example| without_busybee_hooks(:all) { example.run } } # the demo's hooks write to its Postgres

  let(:worker_class) do
    stub_const("ShutdownOnWorker", Class.new(Busybee::Worker) do
      job_type "shutdown_on_rails"
      shutdown_on SQLite3::Exception

      def perform
        ActiveRecord::Base.connection.select_all("SELECT * FROM no_such_table")
      end
    end)
  end

  it "stops the worker on the driver's error inside the adapter's wrapper, failing the job with the wrapper" do
    job = build_test_job(type: "shutdown_on_rails")

    expect { execute_worker(worker_class, job: job) }.to raise_error(Busybee::Worker::Shutdown) do |shutdown|
      aggregate_failures do
        expect(shutdown.cause).to be_a(ActiveRecord::StatementInvalid)
        expect(shutdown.cause.cause).to be_a(SQLite3::Exception)
        expect([job.status, job.error]).to match([:failed, an_instance_of(shutdown.cause.class)])
      end
    end
  end
end
