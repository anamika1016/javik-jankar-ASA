require "test_helper"

class UserFormSingleReadTest < ActiveSupport::TestCase
  class LegacyReader < UsersController
    def preload_user_form_module_records!
      @ordered_user_form_records = {}
      @user_form_module_records = ModuleMirror.records_for(FORM_OPTION_SLUGS).group_by(&:module_slug)
    end

    def location_catalogue_records(slug)
      @location_catalogue_records ||= {}
      @location_catalogue_records[slug] ||= begin
        model = ModuleMirror.model_for(slug)
        if model
          projection = LOCATION_PROJECTION_KEYS.map { |key| "#{model.connection.quote(key)}, data -> #{model.connection.quote(key)}" }
          scope = model.active.catalogue_order
          scope = scope.for_slug(slug) if scope.respond_to?(:for_slug)
          scope.pluck(:id, Arel.sql("jsonb_strip_nulls(jsonb_build_object(#{projection.join(', ')}))"))
            .map { |id, data| LocationRecord.new(id, data) }
        else
          active_records_for_location(slug)
        end
      end
    end
  end

  test "one projected read retains complete form output and exact hierarchy order and null handling" do
    timestamp = Time.utc(2026, 11, 1)
    %w[state-master district-master block-master gram-panchayat-master village-master lg-directory-list].each do |slug|
      ["One", "Two"].each do |label|
        ModuleEntry.create!(module_slug: slug, created_at: timestamp, data: {
          "state_name" => "State <&", "district_name" => "District", "block_name" => "Block",
          "gram_panchayat_name" => "123 / 4", "gp_name" => "GP #{label}", "gp_code" => "0#{label}",
          "village_name" => { "en" => "Village #{label}", "missing" => nil, "nested" => [{ "gone" => nil, "keep" => 0 }, nil] },
          "name" => "ग्राम #{label}", "status" => " Active ", "deleted" => false,
          "unrelated_import" => "x" * 100_000
        })
      end
      ModuleEntry.create!(module_slug: slug, data: { "state_name" => "Excluded", "status" => "Inactive" })
    end
    expected = LegacyReader.new.send(:build_user_form_options_payload)
    queries = []
    observer = ->(*args) { queries << args.last[:sql] if args.last[:sql].start_with?("SELECT") }
    actual = nil
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") do
      actual = UsersController.new.send(:build_user_form_options_payload)
    end
    assert_equal expected, actual
    table = ModuleEntry.connection.quote_table_name(ModuleMirror.dedicated_table_for("village-master"))
    assert_equal 1, queries.count { |sql| sql.include?("FROM #{table}") }
    refute actual[:state_options].include?("Excluded")
  end
end
