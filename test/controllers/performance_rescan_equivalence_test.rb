require "test_helper"

class PerformanceRescanEquivalenceTest < ActiveSupport::TestCase
  self.fixture_table_names = []

  test "training creator visibility preserves matching and notices identity edits" do
    controller = ModulesController.new
    identity = { "username" => String.new("First Login"), "name" => "First Owner" }
    controller.define_singleton_method(:current_app_user) { identity }
    controller.define_singleton_method(:target_record_creator_id_matches?) { |_| false }
    match = ->(data) { controller.send(:target_record_created_by_current_user?, ModuleEntry.new(data: data)) }

    assert match.call("created_by_username" => " FIRST LOGIN ")
    assert match.call("trainer_name" => "first owner")
    refute match.call("created_by_username" => "other")
    identity["username"].replace("Second Login")
    refute match.call("created_by_username" => "first login")
    assert match.call("created_by_username" => "second login")
  end

  test "training owner matches retain every identifier and observe in-place edits" do
    controller = ModulesController.new
    owner = Vrp.new(id: 12, name: "Owner", user_name: "login", mobile_no: "123")
    keys = %w[jeevika_jankar_id vrp_id trainer_contact trainer_name jeevika_jankar_name select_vrp vrp_name]
    keys.product([nil, "", " 12 ", "OWNER", "123", "login", "Owner - 123", "Other"]).each do |key, value|
      record = ModuleEntry.new(data: { key => value })
      expected = value.present? && %w[12 owner 123 login].include?(value.to_s.strip.downcase)
      expected ||= value.to_s.strip.downcase == "owner - 123"
      2.times { assert_equal !!expected, controller.send(:training_record_matches_vrp?, record, owner) }
    end
    record = ModuleEntry.new(data: { "trainer_name" => "Owner" })
    assert controller.send(:training_record_matches_vrp?, record, owner)
    owner.name.replace("Changed")
    refute controller.send(:training_record_matches_vrp?, record, owner)
    record.data["trainer_name"].replace("Changed")
    assert controller.send(:training_record_matches_vrp?, record, owner)
    refute controller.send(:training_record_matches_vrp?, ModuleEntry.new(data: {}), owner)
  end

  test "visible JJ identity set is equivalent to testing every JJ individually" do
    controller = ModulesController.new
    owners = [
      Vrp.new(id: 12, name: "First", user_name: "first-login", mobile_no: "111"),
      Vrp.new(id: 13, name: "Second", user_name: "second-login", mobile_no: "222")
    ]
    identity_set = controller.send(:training_vrp_owner_value_set, owners)
    [
      {},
      { "vrp_id" => "12" },
      { "trainer_name" => "second" },
      { "trainer_contact" => "222" },
      { "jeevika_jankar_name" => "missing" },
      { "select_vrp" => "13", "trainer_name" => "missing" }
    ].each do |data|
      record = ModuleEntry.new(data: data)
      previous_rule = owners.any? { |owner| controller.send(:training_record_matches_vrp?, record, owner) }
      assert_equal previous_rule, controller.send(:training_record_matches_owner_values?, record, identity_set)
    end
  end

  test "farmer identity cache handles missing farmers and TraceNet edits" do
    farmer = Afl.create!(farmer_name: "Identity test", tracenet_no: " TRACE-ONE ")
    controller = ModulesController.new
    key = ->(id) { controller.send(:training_participation_target_farmer_key, id) }
    assert_equal "tracenet:trace-one", key.call(farmer.id)
    controller.instance_variable_get(:@training_farmers_by_id_cache)[farmer.id.to_s].tracenet_no.replace("TRACE-TWO")
    assert_equal "tracenet:trace-two", key.call(farmer.id)
    returned = key.call(farmer.id)
    returned.replace("changed by caller")
    assert_equal "tracenet:trace-two", key.call(farmer.id)
    assert_equal "id:999999999", key.call(999999999)
    assert_equal "id:", key.call(nil)
  end

  test "activity label cache retains blank numbered combined and case matching" do
    controller = ModulesController.new
    labels = [nil, "", " Soil ", "soil", "1. Soil", "2) Water", "Soil, 2. Water", "Different", "1. 2. Soil"]
    labels.product(labels).each do |record, target|
      normalize = ->(value) { value.to_s.strip.downcase.sub(/\A\d+[\.)]\s*/, "").gsub(/([,\n;])\s*\d+[\.)]\s*/, "\\1 ").squeeze(" ").strip }
      first, second = [record, target].map(&normalize)
      expected = first.blank? || second.blank? || first == second || second.include?(first) || first.include?(second)
      2.times { assert_equal expected, controller.send(:dashboard_training_activity_text_matches?, record, target) }
    end
    input = String.new("Soil")
    assert controller.send(:dashboard_training_activity_text_matches?, input, "Soil")
    input.replace("Different")
    refute controller.send(:dashboard_training_activity_text_matches?, input, "Soil")
    4200.times { |i| controller.send(:dashboard_training_activity_text_matches?, "label-#{i}", "other") }
    assert_operator controller.instance_variable_get(:@training_activity_label_matches).size, :<=, 4096
  end

  test "bill month aliases keep numeric and invalid parsing including changed input strings" do
    controller = ModulesController.new
    Date::MONTHNAMES.each_with_index do |name, index|
      next if index.zero?
      [name, name.downcase, " #{name.upcase} ", name.first(3), index.to_s, format("%02d", index), index].each do |value|
        2.times { assert_equal index, controller.send(:month_number_value, value) }
      end
    end
    [nil, "", "00", "13", "Sept", "1.0", "November 2026"].each do |value|
      2.times { assert_nil controller.send(:month_number_value, value) }
    end
    input = String.new("October")
    assert_equal 10, controller.send(:month_number_value, input)
    input.replace("November")
    assert_equal 11, controller.send(:month_number_value, input)
    4200.times { |i| controller.send(:month_number_value, "invalid-#{i}") }
    assert_operator controller.instance_variable_get(:@month_number_values).size, :<=, 4096
  end

  test "other target matching follows owner location edits and separate objects with equal IDs" do
    controller = ModulesController.new
    owner = Vrp.new(id: 12, name: "Owner", user_name: "login")
    target = TargetMapping.new(id: 55, month_name: "November", ics_id: "I", village_id: "V",
      main_activity_name: "Other Activity", activity_name: "Soil")
    target.vrp = owner
    match = ->(row) { controller.send(:other_target_record_matches_target?, row, "owner", "november", "i", "v", "other activity", "soil") }
    2.times { assert match.call(target) }
    owner.name.replace("Different")
    refute match.call(target)
    owner.name.replace("Owner")
    assert match.call(target)
    target.ics_id.replace("Changed")
    refute match.call(target)
    second = target.dup
    second.id = target.id
    second.ics_id = "I"
    second.vrp = owner
    assert match.call(second)
    refute match.call(target)
  end

  test "dashboard memberships retain shared farmer totals labels and source order" do
    farmers = 10.times.map { |i| Afl.create!(farmer_name: "Farmer #{i}", tracenet_no: "SCAN-#{i}") }
    owner = Vrp.new(id: 12, name: "Owner", fcoc: "Office", cluster_incharge: "CC")
    targets = %w[Soil Water].each_with_index.map do |activity, index|
      TargetMapping.new(id: index + 1, month_name: "November", ics_name: "ICS", village_name: "Village",
        fco_name: "Office", main_activity_name: "Training", activity_name: activity,
        afl_ids: farmers.map(&:id)).tap { |target| target.vrp = owner }
    end
    controller = ModulesController.new
    registered_calls = 0
    controller.define_singleton_method(:target_mapping_registered_by_name) { |_| registered_calls += 1; "Registrar" }
    rows = controller.send(:training_participation_target_memberships, targets).values
    assert_equal 10, rows.size
    rows.each do |row|
      assert_equal 2, row[:assigned_activity_count]
      assert_equal "Training", row[:main_activities]
      assert_equal "Soil, Water", row[:sub_activities]
      assert_equal "Office", row[:fcoc]
      assert_equal "Owner", row[:vrp]
      assert_equal "Registrar", row[:registered_by]
      assert_equal "ICS", row[:ics]
      assert_equal "Village", row[:village]
    end
    assert_equal farmers.map { |farmer| farmer.id.to_s }, rows.map { |row| row[:source_farmer_ids] }
    assert_equal 2, registered_calls, "Each target's registration label should be derived once, not once per farmer"
  end
end
