# What the scheduler and the demo jobs did (the tests read it).
Facet.migration 20261222165656, "create schedule_runs" do
  create_table :schedule_runs do |t|
    t.string :name
    t.integer :tick
    t.timestamps
  end
end
