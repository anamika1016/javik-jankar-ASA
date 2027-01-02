require "fileutils"
require "securerandom"
require "csv"
require "set"
require "net/http"
require "uri"

class ModulesController < ApplicationController
  include RequestLabelMatchCache
  LocationRecord = Struct.new(:id, :data)
  GRAM_PANCHAYAT_NAME_KEYS = %w[gram_panchayat_name gram_panchayat gram_panchayat_id gp_name gram_name name gp_code gram_code].freeze
  LOCATION_ALIAS_KEYS = %w[state_name state_id state_code district_name district_id district_code
       block_name cd_block_name block_id block_code cd_block_code
       gram_panchayat_name gram_panchayat_id gram_panchayat_code gp_code gram_code
       gp_name gram_name village_name village_id village_code].to_h { |key| [key.freeze, key.to_sym] }.freeze
  LOCATION_DATA_KEYS = (LOCATION_ALIAS_KEYS.keys + %w[
    state state_id state_code district district_id district_code block block_id block_code cd_block_name cd_block_code
    gram_panchayat gram_panchayat_id gram_panchayat_code gp_name gp_code gram_name gram_code
    village village_id village_code sub_district_name sub_district_code name deleted is_deleted discarded status
  ]).uniq.freeze
  LOCATION_MODULE_SLUGS = %w[state-master district-master block-master gram-panchayat-master village-master lg-directory-list].freeze
  # These shared, read-mostly option rows can be large. In production Rails.cache
  # is Solid Cache (database backed), so using it for each form reintroduces a
  # database round-trip even when the catalogue has not changed. A process-local
  # copy avoids that read; the revision in location_hierarchy_mappings still
  # invalidates immediately after any location row changes.
  # This store now also holds the escaped form of the browser catalogue, which
  # is roughly twice the size of the JSON it is built from. At 24MB the two
  # together no longer fit, and the store would evict one to make room for the
  # other on every request - turning a cache into a rebuild loop. The headroom
  # below keeps the projections, the master rows and both forms of the
  # catalogue resident together.
  LOCATION_CATALOGUE_MEMORY_CACHE = ImmutableCatalogueStore.new(size: 96.megabytes)
  # The LG directory is assembled from the same six location sources, but its
  # compaction and code lookups are considerably more CPU intensive than a
  # dropdown. Keep that derived, read-only table separate so a large directory
  # cannot evict the form catalogue.
  LG_DIRECTORY_MEMORY_CACHE = ImmutableCatalogueStore.new(size: 32.megabytes)
  # Dashboard count keys include source table revisions. Keep their short-lived
  # values local so an ordinary cache hit does not contend on Solid Cache's DB.
  DASHBOARD_READ_MEMORY_CACHE = ActiveSupport::Cache::MemoryStore.new(size: 32.megabytes)
  before_action :authorize_farmer_target_access
  before_action :authorize_jeevika_payment_module_access
  before_action :authorize_bill_process_deadline_access
  before_action :block_jeevika_jankar_bill_changes, only: [:edit, :update, :destroy, :send_bill_for_approval, :set_bill_state]

  helper_method :module_field_options, :module_field_reference_options, :module_select_field?, :static_field_options, :role_management_mappings,
                :access_control_role_mappings, :access_control_field_options,
                :location_hierarchy_mappings, :location_hierarchy_browser_json, :location_hierarchy_browser_attribute, :office_category_mappings, :training_target_mappings,
                :training_activity_setup_mappings, :training_target_month_options, :user_hierarchy_cc_to_head_map,
                :training_activity_mappings, :approval_user_mappings, :approval_user_options,
                :parent_office_mappings, :user_hierarchy_list_rows, :jeevika_jankar_cluster_rows,
                :jeevika_bill_status_label, :jeevika_bill_status_class, :jeevika_bill_rows, :jeevika_bill_list_candidates,
                :jeevika_bill_detail_rows, :jeevika_bill_display_items, :jeevika_bill_current_approval_step,
                :jeevika_bill_approval_history, :jeevika_bill_current_approval_history, :jeevika_bill_step_history, :jeevika_bill_final_approval_recorded?, :jeevika_bill_current_approver?,
                :jeevika_bill_approval_steps, :jeevika_bill_summary,
                :jeevika_bill_attachment_rows, :jeevika_bill_other_activity_uploads, :jeevika_bill_training_uploads, :jeevika_jankar_display_name,
                :jeevika_jankar_vrp_label, :jeevika_bill_time_slot_rows, :bill_process_deadline_day, :jeevika_bill_rebill_months, :bill_process_deadline_setting, :jeevika_bill_item_working_period, :jeevika_bill_working_period,
                :jeevika_bill_block_name,
                :jeevika_bill_description_rows, :jeevika_bill_bank_rows,
                :jeevika_bill_prepared_by, :jeevika_bill_approved_by_rows,
                :jeevika_bill_payment_month_options, :jeevika_bill_payment_rows, :jeevika_jankar_to_name_for,
                :approval_user_office_for,
                :jeevika_payment_bill_date_options, :jeevika_payment_selectable_rows,
                :jeevika_payment_detail_rows, :jeevika_completed_payment_rows,
                :jeevika_completed_payment_month_options, :jeevika_completed_payment_date_options,
                :jeevika_payment_transaction_types,
                :jeevika_payment_month_key, :jeevika_payment_month_label, :jeevika_payment_month_options,
                :jeevika_bill_vrp, :jeevika_bill_cc_name, :bill_display_date, :bill_display_datetime,
                :approval_sequence_from_level, :module_record_field_value, :module_upload_public_url,
                :module_upload_public_urls,
                :approval_level_display_label, :approval_level_label_for_sequence, :approval_user_display_label,
                :training_participation_status_label, :training_participation_status_caption,
                :training_target_status_label, :training_target_status_caption, :training_target_status_for_percent,
                :training_trainee_department_default, :training_record_trainer_identity, :training_saved_farmers,
                :seed_distribution_target_mappings, :seed_distribution_target_browser_payload,
                :seed_distribution_target_month_options, :current_seed_target_vrp_option,
                :add_farmer_form_mappings, :dashboard_vrp_previous_status, :dashboard_vrp_status_label,
                :training_edit_revision_for, :dashboard_weekly_report_filter_params,
                :jeevika_bill_observation_row, :jeevika_bill_fcoc_name, :training_target_browser_payload,
                :jeevika_bill_image_upload?,
                :jeevika_jankar_transfer_office_keys, :crop_type_season_mappings, :seed_variety_crop_mappings,
                :normalize_dashboard_text, :user_hierarchy_user_options, :resolve_user_hierarchy_ref

  APPROVAL_REGISTRATION_MODULES = ["Farmer Registration", "VRP Registration", "Jeevika Jankar Registration"].freeze
  OTHER_TARGET_MODULE_SLUGS = ["seed-distribution-target", "papl360-target", "other-target", "other-target-with-farmer"].freeze
  # Which saved list a bill's daily worksheet lines are read from, first match wins.
  BILL_PROCESS_DEADLINE_SLUG = "bill-process-deadline".freeze
  BILL_PROCESS_DEADLINE_SETTING = "bill_process_deadline_day".freeze
  # Month-wise last dates saved on the Bill Process Deadline page.
  BILL_PROCESS_MONTH_DATES_SETTING = "bill_process_month_deadlines".freeze
  # Months opened for new bills beyond the current one, for now (YYYY-MM).
  # Empty this list to go back to the current month only.
  TEMPORARY_EXTRA_BILL_MONTHS = %w[].freeze
  # A month's bill can be made until this day of the next month unless the
  # Bill Process Deadline master says otherwise.
  DEFAULT_BILL_PROCESS_DEADLINE_DAY = 3
  OTHER_TARGET_DAILY_SOURCE_ORDER = ["other-target", "other-target-with-farmer", "seed-distribution-target", "papl360-target"].freeze
  TARGET_RECORD_MODULE_SLUGS = (["training-form", "add-farmer-form"] + OTHER_TARGET_MODULE_SLUGS).freeze
  OTHER_TARGET_PROGRESS_DATA_KEYS = %w[
    target_mapping_id jeevika_jankar_id jeevika_jankar_name select_vrp month ics village
    training_topic main_activity training_subject sub_activity deleted is_deleted discarded
    approval_status approval_state status achievement achievement_date selected_farmer_ids
    completion_date date
  ].freeze
  # Columns of the "Main Major Work Indicator - Other" drill-down list.
  OTHER_INDICATOR_LIST_HEADERS = {
    "Jeevika Jankar" => "jeevika_jankar_name", "FCO Name" => "fco_name",
    "Month" => "month", "Main Major Work Indicator" => "main_activity",
    "Sub Major Work Indicator" => "sub_activity", "Target" => "target",
    "Achievement" => "achievement"
  }.freeze
  JEEVIKA_JANKAR_BILL_FIXED_TOTAL = 5000.0
  JEEVIKA_JANKAR_PAYMENT_DETAIL_SLUG = "jeevika-jankar-payment-detail".freeze
  JEEVIKA_PAYMENT_TRANSACTION_TYPES = ["NEFT", "RTGS", "IMPS"].freeze
  # Observation sheet captured on the Jeevika Jankar bill. Labels are stored in
  # English so the existing language switcher can translate them like the rest
  # of the UI; only the option key is persisted.
  # The keys are what every saved bill stores and what OBSERVATION_SCORE_POINTS
  # scores, so they are left untouched; only the wording shown on screen moves
  # to the agreed scale. "no_progress" is the bottom of that scale and now reads
  # as such.
  JEEVIKA_JANKAR_OBSERVATION_OPTIONS = [
    { key: "good", label: "Good - meets standard with minor gaps" },
    { key: "needs_improvement", label: "Needs improvement - clear gaps" },
    { key: "no_progress", label: "Poor - standard not met" }
  ].freeze
  # Only the short_label changes here; the stored key stays as it is so every
  # observation already saved against a bill keeps resolving to its parameter.
  JEEVIKA_JANKAR_OBSERVATION_PARAMETERS = [
    { key: "timing",
      short_label: "Timely Activity & Reporting",
      label: "Delivery target / training was started and completed at the scheduled time" },
    { key: "farmer_behaviour",
      short_label: "Farmer Engagement Skill",
      label: "Behaviour with farmers was good and local, simple language was used in question-answer / discussion" },
    { key: "subject_clarity",
      short_label: "Module / Subject Knowledge",
      label: "Subject information was explained clearly and correctly as per the given target / topic, and by asking questions / discussing with farmers it was ensured that they understood the main subject" },
    { key: "iec_material",
      short_label: "IEC / Demo Material Usage",
      label: "Required IEC material / poster / flip chart / other material was used effectively as per the given target / topic and, where necessary, farmers were explained through subject related Practical / Field Demonstration" },
    { key: "technology",
      short_label: "Training (Module) Delivery",
      label: "Status of JJ in operating technology (all APP / Web / Mobile / Scanner / Photo Capture) etc." }
  ].freeze
  DASHBOARD_CARDS = [
    ["Total VRP", "0", "Registered field resources"],
    ["Active VRP", "0", "Currently active"],
    ["Pending Approvals", "0", "Waiting for action"],
    ["Approved Bills", "0", "Cleared bill records"],
    ["Pending Payments", "0", "Finance queue"],
    ["Weekly Target Status", "0%", "Completion ratio"],
    ["Activity Progress", "0%", "Field activity progress"],
    ["Training Status", "0%", "Training completion"]
  ].freeze

  DASHBOARD_REPORTS = [
    "Weekly Activity Progress",
    "Approval Status Summary",
    "Payment Status Report"
  ].freeze

  MODULES = {
    "state-master" => {
      title: "State Master",
      group: "LG Master",
      purpose: "Location hierarchy maintain karne ke liye.",
      fields: ["State Name", "State Code", "Status"]
    },
    "district-master" => {
      title: "District Master",
      group: "LG Master",
      purpose: "District level location master maintain karne ke liye.",
      fields: ["State", "District Name", "District Code", "Status"]
    },
    "block-master" => {
      title: "Block Master",
      group: "LG Master",
      purpose: "Block level location master maintain karne ke liye.",
      fields: ["State", "District", "Block Name", "Block Code", "Status"]
    },
    "gram-panchayat-master" => {
      title: "Gram Panchayat Master",
      group: "LG Master",
      purpose: "Gram Panchayat master maintain karne ke liye.",
      fields: ["State", "District", "Block", "Gram Panchayat Name", "GP Code", "Status"]
    },
    "village-master" => {
      title: "Village Master",
      group: "LG Master",
      purpose: "Village master maintain karne ke liye.",
      fields: ["State", "District", "Block", "Gram Panchayat", "Village Name", "Village Code", "Status"]
    },
    "lg-directory-list" => {
      title: "All List",
      group: "LG Directory",
      purpose: "State, District, Block, GP, Village ek sath maintain karne ke liye.",
      fields: ["State Name", "State Code", "District Name", "District Code", "Block Name", "Block Code", "Gram Name", "Gram Code", "Village Name", "Village Code"]
    },
    "stakeholder-master" => {
      title: "Stakeholder Master",
      group: "Masters",
      purpose: "Stakeholder name aur logo maintain karna.",
      fields: ["Stakeholder Name in English", "Stakeholder Name in Hindi", "Logo Upload", "Status"]
    },
    "stakeholder-profile" => {
      title: "Stakeholder Profile",
      group: "Masters",
      purpose: "Stakeholder profile aur logo details maintain karna.",
      fields: ["Stakeholder Name", "Profile Name", "CIN", "Phone Number", "Email", "Website", "Full Address", "Logo Upload", "Status"]
    },
    "training-form" => {
      title: "Training Form",
      group: "Farmer Target",
      purpose: "Farmer target details save karne ke liye.",
      fields: [
        "Month",
        "ICS / Block",
        "Gram Name",
        "FCO Name",
        "Trainer Name",
        "Trainer Contact",
        "Cluster Coordinator Name",
        "Agronomist Name",
        "PAPL Staff Name",
        "External Input",
        "Training Date",
        "Training Location",
        "Main Activity",
        "Sub Activity",
        "Training Method",
        "Training Description",
        "Farmer Count",
        "Male Count",
        "Female Count",
        "Total Farmer Count",
        "Other Farmer Count",
        "Next Farmer Training Date",
        "Training Register Upload",
        *TrainingEditApproval::PHOTO_VIEW_FIELDS.values
      ]
    },
    "training-form-list" => {
      title: "Training Form List",
      group: "Farmer Target",
      purpose: "Saved farmer target records dekhne ke liye.",
      fields: [
        "Month",
        "FCO Name",
        "ICS / Block",
        "Gram Name",
        "Trainer Name",
        "Cluster Coordinator Name",
        "Agronomist Name",
        "PAPL Staff Name",
        "External Input",
        "Training Date",
        "Training Location",
        "Main Activity",
        "Sub Activity",
        "Training Method",
        "Farmer Count",
        "Total Farmer Count",
        "Selected Farmers",
        "Male Count",
        "Female Count",
        "Next Farmer Training Date",
        "Evidence/Documentation Pdf",
        "Opening/Introduction Photo",
        "Training Major Work Indicator Photo",
        "Farmer Interaction Photo",
        "Wide Group Photo"
      ]
    },
    "seed-distribution-target" => {
      title: "Seed Distribution Target",
      group: "Farmer Target",
      purpose: "Other activity ke seed distribution target aur achievement save karne ke liye.",
      fields: [
        "Jeevika Jankar Name",
        "Contact Number",
        "Department",
        "Month",
        "ICS",
        "Village",
        "Main Activity",
        "Sub Activity",
        "Completion Date",
        "Farmer Count",
        "Target",
        "Achievement",
        "Attachment Upload",
        "Field Photo"
      ]
    },
    "seed-distribution-target-list" => {
      title: "Seed Distribution Target List",
      group: "Farmer Target",
      purpose: "Saved seed distribution target records dekhne ke liye.",
      fields: [
        "Jeevika Jankar Name",
        "Contact Number",
        "Department",
        "Month",
        "ICS",
        "Village",
        "Main Activity",
        "Sub Activity",
        "Completion Date",
        "Farmer Count",
        "Target",
        "Achievement",
        "Attachment Upload",
        "Field Photo",
        "Status"
      ]
    },
    "papl360-target" => {
      title: "ASA360 Target",
      group: "Farmer Target",
      purpose: "Other activity ke ASA360 target aur achievement save karne ke liye.",
      fields: [
        "Jeevika Jankar Name",
        "Contact Number",
        "Department",
        "Month",
        "ICS",
        "Village",
        "Main Activity",
        "Sub Activity",
        "Completion Date",
        "Target",
        "Achievement",
        "Excel Upload",
        "Attachment Upload"
      ]
    },
    "papl360-target-list" => {
      title: "ASA360 Target List",
      group: "Farmer Target",
      purpose: "Saved ASA360 target records dekhne ke liye.",
      fields: [
        "Jeevika Jankar Name",
        "Contact Number",
        "Department",
        "Month",
        "ICS",
        "Village",
        "Main Activity",
        "Sub Activity",
        "Completion Date",
        "Target",
        "Achievement",
        "Excel Upload",
        "Attachment Upload",
        "Status"
      ]
    },
    "other-target" => {
      title: "Other Target",
      group: "Farmer Target",
      purpose: "Other target aur achievement save karne ke liye.",
      fields: [
        "Jeevika Jankar Name",
        "Contact Number",
        "Department",
        "Month",
        "ICS",
        "Village",
        "Main Activity",
        "Sub Activity",
        "Completion Date",
        "Target",
        "Achievement",
        "Attachment Upload",
        "Field Photo"
      ]
    },
    "other-target-with-farmer" => {
      title: "Other Target with Farmer",
      group: "Farmer Target",
      purpose: "Other target with farmer ke liye -- village ke farmer chunkar target aur achievement save karne ke liye.",
      fields: [
        "Jeevika Jankar Name",
        "Contact Number",
        "Department",
        "Month",
        "ICS",
        "Village",
        "Main Activity",
        "Sub Activity",
        "Completion Date",
        "Target",
        "Achievement",
        "Attachment Upload",
        "Field Photo"
      ]
    },
    "other-target-with-farmer-list" => {
      title: "Other Target with Farmer List",
      group: "Farmer Target",
      purpose: "Saved other target with farmer records dekhne ke liye.",
      fields: [
        "Jeevika Jankar Name",
        "Contact Number",
        "Department",
        "Month",
        "ICS",
        "Village",
        "Main Activity",
        "Sub Activity",
        "Completion Date",
        "Target",
        "Achievement",
        "Attachment Upload",
        "Field Photo"
      ]
    },
    "other-target-list" => {
      title: "Other Target List",
      group: "Farmer Target",
      purpose: "Saved other target records dekhne ke liye.",
      fields: [
        "Jeevika Jankar Name",
        "Contact Number",
        "Department",
        "Month",
        "ICS",
        "Village",
        "Main Activity",
        "Sub Activity",
        "Completion Date",
        "Target",
        "Achievement",
        "Attachment Upload",
        "Field Photo",
        "Status"
      ]
    },
    "add-farmer-form" => {
      title: "Add Farmer Form",
      group: "Farmer Target",
      purpose: "New Farmer Target ke against No. Farmer save karne ke liye.",
      fields: [
        "Mapped Village",
        "New Farmer Target",
        "No. Farmer"
      ]
    },
    "training-topic-mapping" => {
      title: "Farmer Training Topic Mapping",
      group: "Farmer Training",
      purpose: "Department, training topic aur training subject mapping maintain karne ke liye.",
      fields: ["Department", "Training Topic", "Training Subject", "Status"]
    },
    "bank-master" => {
      title: "Bank Master",
      group: "Masters",
      purpose: "Bank details maintain karna.",
      fields: ["Bank Name", "Branch Name", "IFSC Code", "Status"]
    },
    "month-master" => {
      title: "Month Master",
      group: "Masters",
      purpose: "Financial months maintain karna.",
      fields: ["Month Name", "Financial Year"]
    },
    "project-master" => {
      title: "Project Add",
      group: "Activity Setup",
      purpose: "Project details maintain karna.",
      fields: ["Project Name", "Status"]
    },
    "activity-master" => {
      title: "Activity Master",
      group: "Activity Master",
      purpose: "All activities maintain karna.",
      fields: ["Activity Name", "Status"]
    },
    "parent-office-add" => {
      title: "Parent Office Add",
      group: "Office Setup",
      purpose: "Parent office category maintain karne ke liye.",
      fields: ["Stakeholder Category", "Parent Office Type", "Parent Office", "Parent Office Name", "Office Level", "Status"]
    },
    "office-category-add" => {
      title: "Office Category Add",
      group: "Office Setup",
      purpose: "Office category aur office level maintain karne ke liye.",
      fields: ["Stakeholder Category", "Parent Category", "Office Name", "Office Level", "Status"]
    },
    "office-mapping-add" => {
      title: "Sub Office Add",
      group: "Office Setup",
      purpose: "Office name wise sub office maintain karne ke liye.",
      fields: ["Stakeholder Category", "Parent Category", "Office Name", "Sub Office Name", "Office Level", "Status"]
    },
    "office-list" => {
      title: "Office List",
      group: "Office Setup",
      purpose: "Office detail list dekhne aur export karne ke liye.",
      fields: ["ID", "Office Name", "Description", "Parent Office", "Office Category", "Office Level", "State", "District", "Block", "Gram Panchayat", "Village"]
    },
    "add-vrp-type" => {
      title: "Add Jeevika Jankar Type",
      group: "Stakeholder",
      purpose: "Jeevika Jankar type add karne ke liye.",
      fields: ["Jeevika Jankar Type Name", "Status"]
    },
    "add-activity-group" => {
      title: "Main Activity",
      group: "Activity Setup",
      purpose: "Main activity add karne ke liye.",
      fields: ["Main Activity Name", "Main Activity Type", "Achievement Fill", "Status"]
    },
    "activity-group-list" => {
      title: "Main Activity List",
      group: "Activity Setup",
      purpose: "Saved main activities dekhne ke liye.",
      fields: ["Main Activity Name", "Main Activity Type", "Achievement Fill", "Status"]
    },
    "add-vrp-activity" => {
      title: "Sub Activity",
      group: "Activity Setup",
      purpose: "Sub activity add karne ke liye.",
      fields: ["Main Activity", "Sub Activity Name", "Unit", "Status"]
    },
    "vrp-activity-list" => {
      title: "Sub Activity List",
      group: "Activity Setup",
      purpose: "Saved sub activities dekhne ke liye.",
      fields: ["Main Activity", "Sub Activity Name", "Unit", "Status"]
    },
    "task-completion-indicator" => {
      title: "Task Completion Indicator",
      group: "Activity Setup",
      purpose: "Activity completion indicators maintain karne ke liye.",
      fields: ["Select Activity", "TCI Name", "Select Mandatory", "Status"]
    },
    "task-completion-indicator-list" => {
      title: "Task Completion Indicator List",
      group: "Activity Setup",
      purpose: "Saved task completion indicators dekhne ke liye.",
      fields: ["Select Activity", "TCI Name", "Select Mandatory", "Status"]
    },
    "task-indicator-master" => {
      title: "Task Indicator Master",
      group: "Task Indicator Master",
      purpose: "Activity ke behalf me tasks define karna.",
      fields: ["Activity", "Task Indicator Name", "Unit", "Status"]
    },
    "approval-master" => {
      title: "VRP Approval Form",
      group: "VRP Registration",
      purpose: "VRP registration aur bill approval ke approver maintain karne ke liye.",
      fields: ["Module Name", "Stakeholder Name", "Approval Level", "Approver (Approved By)", "Status", "User Name"]
    },
    "approval-list" => {
      title: "VRP Approval List",
      group: "VRP Registration",
      purpose: "Saved approval mappings dekhne ke liye.",
      fields: ["Module Name", "Stakeholder Name", "Approval Level", "Approver (Approved By)", "Status", "User Name"]
    },
    "ics-master" => {
      title: "ICS Master",
      group: "Masters",
      purpose: "ICS details maintain karne ke liye.",
      fields: ["ICS Name", "Status"]
    },
    "vrp-registration-list" => {
      title: "VRP Registration List",
      group: "VRP Registration",
      purpose: "Registered VRP records manage karne ke liye.",
      fields: ["Search", "Filter", "Export Excel/PDF", "Active/Inactive Status"],
      features: ["View VRP", "Edit VRP", "Delete VRP", "Approval Status", "Document Download"]
    },
    "vrp-bill-add" => {
      title: "Add VRP Bill",
      group: "VRP Bills",
      purpose: "VRP bill submit karne ke liye.",
      fields: ["Select VRP", "Select Financial Year", "Select Bill Month", "Select ICS", "Select Main Activity", "Grand Total", "Status"]
    },
    "vrp-bill-list" => {
      title: "VRP Bill List",
      group: "VRP Bills",
      purpose: "Bills aur payment status track karne ke liye.",
      fields: ["Select VRP", "Select Financial Year", "Select Bill Month", "Select ICS", "Select Main Activity", "Grand Total", "Status"]
    },
    "jeevika-jankar-bill-process" => {
      title: "Jeevika Jankar Bill Process",
      group: "Jeevika Jankar Bill",
      purpose: "Approved VRP ke target, achievement, farmer training aur invoice wise timesheet generate karne ke liye.",
      fields: ["Bill Month", "Jeevika Jankar Name", "Total Target", "Total Achievement"]
    },
    "target-mapping-deadline" => {
      title: "Target Mapping Deadline",
      group: "Target Mapping",
      purpose: "Last day of the month for giving that month's targets.",
      fields: ["Deadline Day"]
    },
    "bill-approval-deadline" => {
      title: "Bill Approval Deadline",
      group: "Jeevika Jankar Bill",
      purpose: "Day of the next month until which a month's bill can be approved.",
      fields: ["Deadline Day"]
    },
    "bill-process-deadline" => {
      title: "Bill Process Deadline",
      group: "Jeevika Jankar Bill",
      purpose: "Day of the next month until which a month's bill can be made.",
      fields: ["Deadline Day"]
    },
    "jeevika-jankar-bill-list" => {
      title: "Jeevika Jankar Bill List",
      group: "Jeevika Jankar Bill",
      purpose: "Saved Jeevika Jankar bill aur invoice records dekhne ke liye.",
      fields: ["Jeevika Jankar Name", "Bill Month", "Total Target", "Total Achievement"]
    },
    "jeevika-jankar-observation-list" => {
      title: "Jeevika Jankar Observation List",
      group: "Jeevika Jankar Bill",
      purpose: "Bill ke saath save hui observation rating Jeevika Jankar wise dekhne ke liye.",
      fields: ["Jeevika Jankar Name", "Bill Month"]
    },
    "jeevika-jankar-payment-list" => {
      title: "Jeevika Jankar Payment List",
      group: "Jeevika Jankar Bill",
      purpose: "Month wise Jeevika Jankar bills aur bank payment details dekhne ke liye.",
      fields: ["Jeevika Jankar ID", "Status", "Name", "Financial Year", "Bill Month", "Activity Group", "Total Payment", "Activity Name", "Total Target", "Total Achievement", "Bank Name", "IFSC Code", "Account Number", "Bank Passbook", "Download Bill"]
    },
    "jeevika-jankar-payment-list-detail" => {
      title: "Jeevika Jankar Payment List Detail",
      group: "Jeevika Jankar Bill",
      purpose: "",
      fields: ["Approval Date", "Jeevika Jankar", "Payment Amount", "Transaction ID", "Transaction Type", "Transaction Date", "Transaction File", "Excel File"]
    },
    "jeevika-jankar-completed-payment-list" => {
      title: "Completed Payment List",
      group: "Jeevika Jankar Bill",
      purpose: "Submitted Jeevika Jankar payment details dekhne ke liye.",
      fields: ["Bill Month", "Approval Date", "Jeevika Jankar ID", "Name", "Mobile", "Financial Year", "Amount", "Transaction ID", "Transaction Type", "Transaction Date", "Transaction File", "Excel File"]
    },
    "weekly-target-add" => {
      title: "Add Weekly Target",
      group: "Weekly Target Allocation",
      purpose: "VRP wise weekly target assign karne ke liye.",
      fields: ["Financial Year", "Month", "Week", "Select VRP", "Select VRP Type", "Select ICS", "State", "District", "Block", "Gram Panchayat", "Village", "Activity", "Task Indicator", "Target Quantity", "Unit", "Start Date", "End Date", "Priority", "Remarks", "Assigned By", "Assigned Date", "Status"]
    },
    "weekly-target-list" => {
      title: "Weekly Target List",
      group: "Weekly Target Allocation",
      purpose: "Weekly target records manage karne ke liye.",
      fields: ["View Target", "Edit Target", "Delete Target", "Approval Status", "Completion Status", "Export Excel/PDF"]
    },
    "weekly-progress-report" => {
      title: "Weekly Progress Report",
      group: "Weekly Target Allocation",
      purpose: "Target progress report dekhne ke liye.",
      fields: ["Completed Target", "Pending Target", "Overdue Target", "VRP Wise Progress", "Activity Wise Progress"]
    },
    "monthly-bill-summary" => {
      title: "Monthly Bill Summary",
      group: "Dashboard Reports",
      purpose: "Month wise bill amount, approval, aur payment summary.",
      fields: ["Financial Year", "Month", "Total Bills", "Approved Bills", "Pending Bills", "Paid Amount", "Status"]
    },
    "weekly-activity-progress" => {
      title: "Weekly Activity Progress",
      group: "Dashboard Reports",
      purpose: "Week wise activity aur target progress dekhne ke liye.",
      fields: ["Week", "VRP", "Activity", "Target", "Completed", "Pending", "Status"]
    },
    "approval-status-summary" => {
      title: "Approval Status Summary",
      group: "Dashboard Reports",
      purpose: "Module wise approval pending/approved/rejected status.",
      fields: ["Module Name", "L1 Status", "L2 Status", "Finance Status", "Pending With", "Status"]
    },
    "payment-status-report" => {
      title: "Payment Status Report",
      group: "Dashboard Reports",
      purpose: "Bill payment status aur finance queue report.",
      fields: ["VRP", "Bill Month", "Approved Amount", "Payment Status", "Transaction ID", "Payment Date"]
    },
    "new-user" => {
      title: "New User",
      group: "User Register",
      purpose: "System login user create karne ke liye.",
      fields: ["Stakeholder Category", "Stakeholder Role", "Role", "User Management Role", "Person Type", "State", "District", "Block", "Gram Panchayat", "Village", "Office Name", "Sub Office Name", "Full Address", "Pincode", "First Name", "Last Name", "Gender", "Email", "Password", "Confirmed Password", "User Name", "Mobile No", "User Type", "Status"]
    },
    "all-user" => {
      title: "All User",
      group: "User Register",
      purpose: "Registered users dekhne ke liye.",
      fields: ["Stakeholder Category", "Stakeholder Role", "Role", "User Management Role", "Person Type", "State", "District", "Block", "Gram Panchayat", "Village", "Office Name", "Sub Office Name", "Full Address", "Pincode", "First Name", "Last Name", "Gender", "Email", "Password", "Confirmed Password", "User Name", "Mobile No", "User Type", "Status"]
    },
    "jeevika-jankar-transfer" => {
      title: "Jeevika Jankar Transfer",
      group: "User Mapping",
      purpose: "Apne registered Jeevika Jankar kisi doosre user ko transfer karne ke liye, taaki wo unka target map kar sake.",
      fields: ["Sidebar Menu", "Stakeholder Category", "FCOC", "User Name", "Jeevika Jankar Names", "Status"]
    },
    "jeevika-jankar-transfer-list" => {
      title: "Jeevika Jankar Transfer List",
      group: "User Mapping",
      purpose: "Saved Jeevika Jankar transfer mappings dekhne ke liye.",
      fields: ["Sidebar Menu", "Stakeholder Category", "FCOC", "User Name", "Jeevika Jankar Names", "Status"]
    },
    "user-hierarchy-mapping" => {
      title: "User Hierarchy Mapping",
      group: "User Mapping",
      purpose: "Kis user ke under kaun user kaam karega map karne ke liye.",
      fields: ["Stakeholder Category", "Level 1 User", "Level 2 User", "Status"]
    },
    "user-hierarchy-list" => {
      title: "Cluster Incharge Under Jeevika Jankar User",
      group: "User Mapping",
      purpose: "Saved user hierarchy aur Jeevika Jankar cluster incharge mapping dekhne ke liye.",
      fields: ["Stakeholder Category", "Level 1 User", "Level 2 User", "Status"]
    },
    "stakeholder-role" => {
      title: "Stakeholder Person Type",
      group: "Stakeholder",
      purpose: "Stakeholder category wise stakeholder person type maintain karne ke liye.",
      fields: ["Stakeholder Category", "Office Name", "Stakeholder Role", "Status"]
    },
    # "role-management" => {
    #   title: "Resource Person Type",
    #   group: "Resource Person Type",
    #   purpose: "Resource person type maintain karne ke liye.",
    #   fields: ["Stakeholder Category", "Stakeholder Role", "Role", "Status"]
    # },
    "role-name" => {
      title: "Role",
      group: "Stakeholder",
      purpose: "Stakeholder category wise role maintain karne ke liye.",
      fields: ["Stakeholder Category", "Stakeholder Role", "Role Name", "Status"]
    },
    # "user-management-role" => {
    #   title: "User Management Person Type",
    #   group: "Resource Person Type",
    #   purpose: "Resource person type wise user management person type maintain karne ke liye.",
    #   fields: ["Stakeholder Category", "Stakeholder Role", "Role", "User Management Role", "Status"]
    # },
    # "person-type" => {
    #   title: "Person Type",
    #   group: "Resource Person Type",
    #   purpose: "User management person type wise person type maintain karne ke liye.",
    #   fields: ["Stakeholder Category", "Stakeholder Role", "Role", "User Management Role", "Person Type", "Status"]
    # },
    "access-control" => {
      title: "Access Control",
      group: "Resource Person Type",
      purpose: "Role wise module access dene ke liye.",
      fields: ["Stakeholder", "Stakeholder Role", "Role Name", "Jeevika Jankar Type", "Module Name", "Sub Module Name", "Can View", "Can Create", "Can Edit", "Can Delete", "Status"]
    },
    "access-control-list" => {
      title: "Access Control List",
      group: "Resource Person Type",
      purpose: "Saved access control records dekhne ke liye.",
      fields: ["Stakeholder", "Stakeholder Role", "Role Name", "Jeevika Jankar Type", "Module Name", "Sub Module Name", "Status"]
    },
    # Crop masters: Season -> Type (per season) -> Crop (per season + type).
    "crop-season-master" => {
      title: "Crop Season",
      group: "Crop",
      purpose: "",
      fields: ["Crop Season Name", "Status"]
    },
    "crop-type-master" => {
      title: "Crop Type",
      group: "Crop",
      purpose: "",
      fields: ["Crop Season", "Crop Type Name", "Status"]
    },
    "crop-master" => {
      title: "Crop",
      group: "Crop",
      purpose: "",
      fields: ["Crop Season", "Crop Type", "Crop Name", "Grade", "Status"]
    },
    # Seed masters: Seed Crop -> its varieties.
    "seed-crop-master" => {
      title: "Seed Crop Name",
      group: "Seed",
      purpose: "",
      fields: ["Seed Crop Name", "Status"]
    },
    "seed-variety-master" => {
      title: "Seed Variety",
      group: "Seed",
      purpose: "",
      fields: ["Seed Crop", "Seed Variety Name", "Status"]
    },
    # Amount Status / Subsidy Status: Active = the farmer is shown that value.
    "seed-product-master" => {
      title: "Seed Product Name",
      group: "Seed",
      purpose: "",
      fields: ["Seed Crop", "Seed Variety", "Seed Brand Name", "FPO", "Supplier/Company Name", "Description",
               "Product Photo Upload", "Amount", "Amount Status", "Subsidy", "Subsidy Status", "Status"]
    },
    "unit-master" => {
      title: "Unit Master",
      group: "Unit",
      purpose: "",
      fields: ["Unit Name", "Status"]
    }
  }.freeze

  RECORD_SOURCE_SLUGS = {
    "activity-group-list" => "add-activity-group",
    "vrp-activity-list" => "add-vrp-activity",
    "task-completion-indicator-list" => "task-completion-indicator",
    "approval-list" => "approval-master",
    "access-control-list" => "access-control",
    "vrp-bill-list" => "vrp-bill-add",
    "jeevika-jankar-bill-list" => "jeevika-jankar-bill-process",
    "jeevika-jankar-payment-list" => "jeevika-jankar-bill-process",
    "jeevika-jankar-payment-list-detail" => "jeevika-jankar-bill-process",
    "jeevika-jankar-completed-payment-list" => "jeevika-jankar-payment-detail",
    "training-form-list" => "training-form",
    "seed-distribution-target-list" => "seed-distribution-target",
    "papl360-target-list" => "papl360-target",
    "other-target-list" => "other-target",
    "other-target-with-farmer-list" => "other-target-with-farmer",
    "user-hierarchy-list" => "user-hierarchy-mapping",
    "jeevika-jankar-transfer-list" => "jeevika-jankar-transfer",
    "all-user" => "new-user"
  }.freeze

  def dashboard
    if vrp_login_user?
      prepare_vrp_dashboard
      return
    end

    # 1. Load unfiltered VRPs and Targets in the user's visible scope first
    unfiltered_vrps = dashboard_vrps
    unfiltered_targets = dashboard_target_mappings

    # Start with all targets and VRPs in user scope
    t_scope = unfiltered_targets.to_a
    v_scope = unfiltered_vrps.to_a

    # Apply search filter (if search query is present)
    search_query = dashboard_filter_param(:search)
    if search_query.present?
      q = search_query.to_s.downcase.strip
      v_scope = v_scope.select do |v|
        v.name.to_s.downcase.include?(q) ||
          v.mobile_no.to_s.include?(q) ||
          v.role.to_s.downcase.include?(q) ||
          v.fcoc.to_s.downcase.include?(q) ||
          v.cluster_incharge.to_s.downcase.include?(q)
      end
      t_scope = t_scope.select do |t|
        t.vrp&.name.to_s.downcase.include?(q) ||
          t.month_name.to_s.downcase.include?(q) ||
          t.village_name.to_s.downcase.include?(q) ||
          t.main_activity_name.to_s.downcase.include?(q) ||
          t.activity_name.to_s.downcase.include?(q)
      end
    end

    # ─── CASCADING FILTER DROPDOWNS ───
    # 1. Activity Filter — scoped to the selected month (same default rule as
    # dashboard_filter_sub_activity_options) so a Main/Sub Activity combo with
    # zero mappings for that month is never offered as a dead end.
    activity_filter_month = params.key?(:month) ? dashboard_filter_param(:month) : Date.current.strftime("%B")
    month_scoped_activity_targets = activity_filter_month.present? ?
      t_scope.select { |t| normalize_dashboard_text(t.month_name) == normalize_dashboard_text(activity_filter_month) } : t_scope
    @filter_main_activity_options = month_scoped_activity_targets.map(&:main_activity_name).uniq.compact_blank.sort
    # Open the dashboard on the farmer-training view whenever it exists at all,
    # even if the default month happens to have no mappings for it yet — the
    # default activity should not depend on the default month having data.
    # An explicitly selected activity always takes precedence.
    @dashboard_main_activity_filter_value = dashboard_filter_param(:main_activity) ||
      t_scope.map(&:main_activity_name).uniq.compact_blank.find do |activity|
        normalize_dashboard_text(activity) == normalize_dashboard_text("Farmer Activity") ||
          normalize_dashboard_text(activity) == normalize_dashboard_text("Farmers' Training") ||
          normalize_dashboard_text(activity) == normalize_dashboard_text("Farmers Training")
      end
    if @dashboard_main_activity_filter_value.present? && @filter_main_activity_options.exclude?(@dashboard_main_activity_filter_value)
      @filter_main_activity_options = (@filter_main_activity_options + [@dashboard_main_activity_filter_value]).sort
    end
    normalized_dashboard_main_activity = normalize_dashboard_text(@dashboard_main_activity_filter_value)
    @dashboard_farmer_activity_mode = [
      "Farmer Activity",
      "Farmers' Training",
      "Farmers Training"
    ].any? { |value| normalized_dashboard_main_activity == normalize_dashboard_text(value) } ||
      normalized_dashboard_main_activity.include?(normalize_dashboard_text("Training"))
    selected_main_activity = @dashboard_main_activity_filter_value
    selected_sub_activity = dashboard_filter_param(:sub_activity)
    legacy_activity = dashboard_filter_param(:activity)
    if selected_main_activity.present?
      normalized_selected_main_activity = normalize_dashboard_text(selected_main_activity)
      main_activity_matches = t_scope.select { |t| normalize_dashboard_text(t.main_activity_name) == normalized_selected_main_activity }
      t_scope = main_activity_matches
    elsif legacy_activity.present?
      t_scope = t_scope.select { |t| t.main_activity_name == legacy_activity || t.activity_name == legacy_activity }
    end
    @filter_sub_activity_options = dashboard_filter_sub_activity_options(t_scope)
    selected_sub_activity = nil unless @filter_sub_activity_options.any? { |value| normalize_dashboard_text(value) == normalize_dashboard_text(selected_sub_activity) }
    if selected_sub_activity.nil?
      params.delete(:sub_activity)
      @dashboard_filter_param_cache = {}
    end

    if selected_sub_activity.present?
      t_scope = t_scope.select { |t| normalize_dashboard_text(t.activity_name) == normalize_dashboard_text(selected_sub_activity) }
    end
    if selected_main_activity.present? || selected_sub_activity.present? || legacy_activity.present?
      v_ids = t_scope.map(&:vrp_id).uniq.to_set
      v_scope = v_scope.select { |v| v_ids.include?(v.id) }
    end

    # 2. FCO Filter (depends on selected Activity)
    vrp_fcos = unfiltered_vrps.map(&:fcoc)
    target_fcos = unfiltered_targets.map(&:fco_name)
    afl_fcos = ModuleMirror.read_scope("add-farmer-form").pluck(Arel.sql("data::jsonb ->> 'fco_name'"))
    all_fcos = (vrp_fcos + target_fcos + afl_fcos).compact_blank.map { |f| f.to_s.strip }.reject(&:blank?)
    @filter_fcoc_options = all_fcos.group_by { |f| normalize_dashboard_text(f.sub(/\Afco\s*-\s*c\s+/i, "")) }.map { |_key, names| names.max_by(&:length) }.sort
    # A posted user only works in their own FCO, so the picker offers just that
    # one and comes pre-selected. Admin keeps the full list.
    unless dashboard_global_view_user?
      own_office_keys = dashboard_current_user_office_keys
      if own_office_keys.any?
        own_options = @filter_fcoc_options.select do |name|
          own_office_keys.include?(AgreementVrpScope.office_key(name))
        end
        # Their posting is authoritative: show it even when no Jeevika Jankar or
        # target carries that office yet, otherwise the picker comes up empty.
        own_options = dashboard_current_user_office_names if own_options.blank?
        @filter_fcoc_options = own_options if own_options.any?
      end
    end
    default_visible_fcoc = dashboard_default_visible_fcoc(@filter_fcoc_options)
    @dashboard_fcoc_filter_value = dashboard_filter_param(:fcoc) || default_visible_fcoc
    if @dashboard_fcoc_filter_value.present?
      f = normalize_dashboard_text(@dashboard_fcoc_filter_value)
      v_scope = v_scope.select { |v| normalize_dashboard_text(v.fcoc) == f }
      v_ids = v_scope.map(&:id).to_set
      t_scope = t_scope.select { |t| t.vrp_id.present? && v_ids.include?(t.vrp_id) }
    else
      default_fco_values = dashboard_summary_fco_filter_values
      v_scope = v_scope.select { |v| (training_fcoc_filter_values(v.fcoc) & default_fco_values).any? }
      t_scope = t_scope.select do |t|
        target_values = training_fcoc_filter_values(t.fco_name, t.fco_id, t.vrp&.fcoc)
        (target_values & default_fco_values).any?
      end
    end

    # 3. Cluster Incharge Filter (depends on selected Activity & FCO)
    current_cluster_labels = hierarchy_cluster_incharge_labels
    @filter_cluster_incharge_options = v_scope.filter_map do |vrp|
      saved_label = vrp.cluster_incharge.to_s.strip
      next if saved_label.blank?

      canonical_label = current_cluster_labels.find { |label| cluster_label_matches?(label, saved_label) }
      (canonical_label.presence || saved_label).sub(/\s*\([^)]*\)\s*\z/, "").strip
    end.uniq { |label| normalize_dashboard_text(label) }.sort
    selected_cluster_incharge = dashboard_filter_param(:cluster_incharge)
    if selected_cluster_incharge.present?
      ci = selected_cluster_incharge.to_s
      v_scope = v_scope.select { |v| cluster_label_matches?(ci, v.cluster_incharge) }
      v_ids = v_scope.map(&:id).to_set
      t_scope = t_scope.select { |t| t.vrp_id.present? && v_ids.include?(t.vrp_id) }
    end

    # 4. ICS Filter
    # Targets only cover mapped work, but the summary counts ICS from the farmer
    # master, so offer every ICS the selected FCO has there as well.
    afl_ics_options = if model_ready?(:Afl)
      dashboard_total_afl_scope.where.not(ics_name: [nil, ""]).distinct.pluck(:ics_name)
    else
      []
    end
    @filter_ics_options = (t_scope.map { |t| t.ics_name.presence || t.ics_id } + afl_ics_options)
      .uniq.compact_blank.sort
    selected_ics_filter = dashboard_filter_param(:ics)
    if selected_ics_filter.present?
      selected_ics = selected_ics_filter.to_s
      t_scope = t_scope.select { |t| (t.ics_name.presence || t.ics_id).to_s == selected_ics }
      v_ids = t_scope.map(&:vrp_id).uniq.to_set
      v_scope = v_scope.select { |v| v_ids.include?(v.id) }
    end

    # 5. Month Filter (depends on Activity, FCO, Cluster Incharge, ICS)
    @filter_month_options = (t_scope.map(&:month_name) + month_master_month_options)
      .uniq
      .compact_blank
      .sort_by { |m| dashboard_month_index(m) || 0 }
    weekly_target_scope = t_scope.dup
    # Monthly dashboard summary opens on the current month by default. Users
    # can still choose All Months or another month from the filter.
    default_dashboard_month = Date.current.strftime("%B")
    @dashboard_month_filter_value = params.key?(:month) ? dashboard_filter_param(:month) : default_dashboard_month
    if @dashboard_month_filter_value.present?
      m = normalize_dashboard_text(@dashboard_month_filter_value)
      t_scope = t_scope.select { |t| normalize_dashboard_text(t.month_name) == m }
      v_ids = t_scope.map(&:vrp_id).uniq.to_set
      v_scope = v_scope.select { |v| v_ids.include?(v.id) }
    end

    # 6. Post Filter (depends on all above)
    @filter_post_options = v_scope.map(&:role).uniq.compact_blank.sort
    selected_post_filter = dashboard_filter_param(:post)
    if selected_post_filter.present?
      p_filter = selected_post_filter.to_s
      v_scope = v_scope.select { |v| v.role == p_filter }
      v_ids = v_scope.map(&:id).to_set
      t_scope = t_scope.select { |t| t.vrp_id.present? && v_ids.include?(t.vrp_id) }
    end

    # 7. VRP Name Filter (depends on all above)
    @filter_vrp_options = v_scope.map { |v| [v.name, v.id] }.uniq.sort_by(&:first)
    selected_vrp_filter = dashboard_filter_param(:vrp_id)
    if selected_vrp_filter.present?
      vid = selected_vrp_filter.to_i
      v_scope = v_scope.select { |v| v.id == vid }
      t_scope = t_scope.select { |t| t.vrp_id == vid }
    end

    @filtered_vrps = v_scope
    @filtered_targets = t_scope
    @demonstration_method_report = DemonstrationMethodReport.new(targets: t_scope, month: @dashboard_month_filter_value)
    if params[:demonstration_list] == "true"
      @demonstration_method_rows = @demonstration_method_report.rows
      respond_to do |format|
        format.html { render :demonstration_method_list }
        format.json { render json: { success: true, records: @demonstration_method_rows, count: @demonstration_method_rows.size } }
        format.xlsx do
          send_xlsx(headers: DemonstrationMethodReport::HEADERS,
            rows: @demonstration_method_rows.map { |row| DemonstrationMethodReport::HEADERS.map { |key| row[key] } },
            filename: "demonstration-method.xlsx", sheet_name: "Demonstration Method")
        end
      end
      return
    end
    # View List behind the "Main Major Work Indicator - Other" box.
    if params[:other_indicator_list] == "true"
      @other_indicator_rows = dashboard_other_target_entry_rows
      # Month dropdown comes from the Month Master, with any month that already
      # has entries added so a saved record is never unreachable.
      @other_indicator_month_options = (
        month_master_month_options + @other_indicator_rows.filter_map { |row| row["month"].presence }
      ).uniq { |month| normalize_dashboard_text(month) }.sort_by { |month| [dashboard_month_index(month) || 99, month] }
      respond_to do |format|
        format.html { render :other_indicator_list }
        format.json { render json: { success: true, records: @other_indicator_rows, count: @other_indicator_rows.size } }
        format.xlsx do
          send_xlsx(headers: OTHER_INDICATOR_LIST_HEADERS.keys,
            rows: @other_indicator_rows.map { |row| OTHER_INDICATOR_LIST_HEADERS.values.map { |key| row[key] } },
            filename: "main-major-work-indicator-other.xlsx", sheet_name: "Other Indicator")
        end
      end
      return
    end
    @cc_jj_work_status_report = CcJjWorkStatusReport.new(calculator: self)
    @dashboard_fco_names = dashboard_fco_names
    if params[:work_status_list] == "true"
      @work_status_rows = @cc_jj_work_status_report.rows
      respond_to do |format|
        format.html { render :cc_jj_work_status_list }
        format.json { render json: { success: true, records: @work_status_rows, count: @work_status_rows.size } }
        format.xlsx do
          send_xlsx(headers: CcJjWorkStatusReport::HEADERS,
            rows: @work_status_rows.map { |row| CcJjWorkStatusReport::HEADERS.map { |key| row[key] } },
            filename: "cc-jj-work-status.xlsx", sheet_name: "CC and JJ Work Status")
        end
      end
      return
    end
    preload_dashboard_vrp_identity_records!(@filtered_vrps)

    # ─── BILL FILTERING ───
    filtered_vrp_ids = @filtered_vrps.map { |v| v.id.to_s }
    dashboard_filters_active = [
      dashboard_filter_param(:search), dashboard_filter_param(:activity), dashboard_filter_param(:main_activity),
      dashboard_filter_param(:sub_activity), dashboard_filter_param(:fcoc), dashboard_filter_param(:cluster_incharge),
      dashboard_filter_param(:ics), dashboard_filter_param(:month), dashboard_filter_param(:post), dashboard_filter_param(:vrp_id)
    ].any?(&:present?) || [
      @dashboard_main_activity_filter_value, selected_sub_activity, @dashboard_fcoc_filter_value,
      selected_cluster_incharge, selected_ics_filter, @dashboard_month_filter_value, selected_post_filter, selected_vrp_filter
    ].any?(&:present?)

    bill_scope = ModuleMirror.read_scope("jeevika-jankar-bill-process")
    if dashboard_filters_active || module_cluster_incharge_login?
      bill_scope = filtered_vrp_ids.any? ? bill_scope.where("data::jsonb ->> 'select_vrp' IN (?)", filtered_vrp_ids) : ModuleEntry.none
    end
    bill_records = bill_scope.to_a
    unless admin_dashboard_user?
      bill_records = bill_records.select { |r| jeevika_jankar_bill_record_visible?(r) }
    end
    bill_records = bill_records.select { |r| jeevika_jankar_bill_blocks_duplicate?(r) }

    # A cluster incharge dashboard is a roll-up of the VRPs mapped below that
    # incharge. Approval visibility can legitimately include unrelated bills,
    # but those records must not leak into the cluster dashboard totals.
    if module_cluster_incharge_login?
      bill_records = bill_records.select do |record|
        bill_vrp = jeevika_bill_vrp(record)
        bill_vrp.present? && filtered_vrp_ids.include?(bill_vrp.id.to_s)
      end
    end

    bill_records = bill_records.select do |r|
      next false unless r.data.present?

      # Keep bills mapped to currently visible/filtered VRPs.
      next true if filtered_vrp_ids.include?(r.data["select_vrp"].to_s)

      # Approver/creator bills must still count even when VRP is outside dashboard VRP scope.
      next true unless dashboard_filters_active

      false
    end

    # Restrict bills by Selected Activity
    selected_bill_activity = dashboard_filter_param(:activity)
    selected_bill_main_activity = dashboard_filter_param(:main_activity)
    selected_bill_sub_activity = dashboard_filter_param(:sub_activity)
    if selected_bill_activity.present? || selected_bill_main_activity.present? || selected_bill_sub_activity.present?
      act = selected_bill_activity.to_s
      main_activity = selected_bill_main_activity.to_s
      sub_activity = selected_bill_sub_activity.to_s
      bill_records = bill_records.select do |r|
        items = jeevika_bill_detail_rows(r)
        items.any? do |item|
          legacy_matches = act.blank? || item["main_activity"] == act || item["activity"] == act
          main_matches = main_activity.blank? || normalize_dashboard_text(item["main_activity"]) == normalize_dashboard_text(main_activity)
          sub_matches = sub_activity.blank? || normalize_dashboard_text(item["activity"]) == normalize_dashboard_text(sub_activity)
          legacy_matches && main_matches && sub_matches
        end
      end
    end

    @filtered_bills = bill_records

    targets = @filtered_targets
    @training_month_options = dashboard_month_options_for_targets(targets)
    selected_month = dashboard_selected_training_month_name.presence || @dashboard_month_filter_value.presence || default_vrp_dashboard_month(@training_month_options, targets)
    month_targets = dashboard_targets_for_month(targets, selected_month)
    @training_sub_activity_options = dashboard_sub_activity_options_for_targets(month_targets, selected_month)
    requested_sub_activity = dashboard_selected_training_sub_activity_name
    selected_sub_activity = @training_sub_activity_options.find do |option|
      normalize_dashboard_text(option) == normalize_dashboard_text(requested_sub_activity)
    end || @training_sub_activity_options.first
    @dashboard_title = admin_dashboard_user? ? "Admin Dashboard" : dashboard_current_user_title
    @dashboard_caption = admin_dashboard_user? ? "Live complete system summary." : "Live summary for your mapped records."
    @training_selected_month = selected_month
    @training_selected_sub_activity = selected_sub_activity
    default_status_month = default_vrp_dashboard_month(@training_month_options, targets)
    @participation_month_filter_value = @dashboard_month_filter_value.presence || default_status_month
    @participation_selected_month = @participation_month_filter_value == "all" ? nil : @participation_month_filter_value
    @participation_fcoc_filter_value = @dashboard_fcoc_filter_value.presence || dashboard_default_visible_fcoc(@filter_fcoc_options)
    @participation_week_filter_value = dashboard_filter_param(:weekly_target_week).to_i if dashboard_filter_param(:weekly_target_week).present?
    @participation_week_filter_value = nil unless (1..4).include?(@participation_week_filter_value)
    if @dashboard_farmer_activity_mode
      participation_dashboard_counts = cached_training_participation_dashboard_counts(
        month_name: @participation_selected_month,
        fcoc_name: @participation_fcoc_filter_value,
        week_number: @participation_week_filter_value
      )
      mapped_count, mapped_popups = farmer_training_mapped_farmer_count_and_popups(
        month_name: @participation_selected_month,
        fcoc_name: @participation_fcoc_filter_value
      )
      no_training_count, no_training_popups, red_fco_details = farmer_training_no_training_count_and_popups(
        month_name: @participation_selected_month,
        fcoc_name: @participation_fcoc_filter_value
      )
      yellow_count, yellow_popups = farmer_training_yellow_farmer_count_and_popups(
        month_name: @participation_selected_month,
        fcoc_name: @participation_fcoc_filter_value
      )
      green_count, green_popups = farmer_training_green_farmer_count_and_popups(
        month_name: @participation_selected_month,
        fcoc_name: @participation_fcoc_filter_value
      )
      participation_dashboard_counts[:red] = no_training_count if participation_dashboard_counts.is_a?(Hash)
      participation_dashboard_counts[:yellow] = yellow_count if participation_dashboard_counts.is_a?(Hash)
      participation_dashboard_counts[:green] = green_count if participation_dashboard_counts.is_a?(Hash)
      participation_dashboard_counts[:total] = mapped_count if participation_dashboard_counts.is_a?(Hash)

      @training_participation_status_cards = training_participation_dashboard_status_cards(
        participation_dashboard_counts,
        month_name: @participation_selected_month,
        fcoc_name: @participation_fcoc_filter_value,
        week_number: @participation_week_filter_value
      )
      @training_registered_farmer_count = participation_dashboard_counts[:registered_farmer_total].to_i
      @training_unique_farmer_count = mapped_count
      @training_mapped_farmer_count = mapped_count
      @training_mapped_farmer_popups = mapped_popups
      @training_no_training_popups = no_training_popups
      @training_red_fco_details = red_fco_details
      @training_yellow_farmer_popups = yellow_popups
      @training_green_farmer_popups = green_popups
      @training_total_training_farmer_count = participation_dashboard_counts[:target_map_total].to_i
      @training_completed_target_map_count = participation_dashboard_counts[:completed_target_map_total].to_i
      visible_vrp_ids = @filtered_vrps.map(&:id)
      ics_mappings = model_ready?(:VrpIcsMapping) ? VrpIcsMapping.where(vrp_id: visible_vrp_ids).to_a : []
      if selected_ics_filter.present?
        selected_ics = normalize_dashboard_text(selected_ics_filter)
        ics_mappings.select! do |mapping|
          normalize_dashboard_text(mapping.ics_name.presence || mapping.ics_id) == selected_ics
        end
      end
      # Full target/participation rows are available on their dedicated report
      # pages. The dashboard renders summary boxes only, so building those large
      # unused datasets here needlessly multiplies queries and memory usage.
      @ics_farmer_report_month_value = @participation_month_filter_value
      @ics_farmer_report_selected_month = @ics_farmer_report_month_value == "all" ? nil : @ics_farmer_report_month_value
      ics_report_targets = training_participation_targets_for_dashboard(
        month_name: @ics_farmer_report_selected_month,
        fcoc_name: @participation_fcoc_filter_value
      )
      @ics_farmer_report_options = ics_farmer_report_options([], ics_report_targets)
      @ics_farmer_report_selected_ics = dashboard_filter_param(:ics_report_ics)
      @ics_farmer_report_summary = ics_farmer_report_summary([], selected_ics: @ics_farmer_report_selected_ics)
      @weekly_target_month_filter_value = @dashboard_month_filter_value.presence || default_status_month
      @weekly_dashboard_selected_month = @weekly_target_month_filter_value == "all" ? nil : @weekly_target_month_filter_value
      @weekly_target_fcoc_filter_value = @dashboard_fcoc_filter_value.presence || dashboard_default_visible_fcoc(@filter_fcoc_options)
      @weekly_target_week_filter_value = @participation_week_filter_value
      weekly_dashboard_targets = dashboard_targets_for_month(weekly_target_scope, @weekly_dashboard_selected_month)
      if selected_post_filter.present?
        selected_post = selected_post_filter.to_s
        weekly_dashboard_targets = weekly_dashboard_targets.select { |target| target.vrp&.role.to_s == selected_post }
      end
      if selected_vrp_filter.present?
        selected_vrp_id = selected_vrp_filter.to_s
        weekly_dashboard_targets = weekly_dashboard_targets.select { |target| target.vrp_id.to_s == selected_vrp_id }
      end
      weekly_dashboard_targets = filter_weekly_activity_targets(
        weekly_dashboard_targets,
        activity: dashboard_filter_param(:activity, :main_activity),
        sub_activity: dashboard_filter_param(:training_sub_activity, :sub_activity),
        fcoc: @weekly_target_fcoc_filter_value
      )
      @dashboard_weekly_target_cards = weekly_activity_target_status_cards(
        weekly_dashboard_targets,
        month_name: @weekly_dashboard_selected_month,
        fcoc_name: @weekly_target_fcoc_filter_value,
        week_number: @weekly_target_week_filter_value,
        participation_counts: participation_dashboard_counts
      )
    end
    @dashboard_other_activity_totals ||= dashboard_other_activity_totals(t_scope)
    summary_targets = training_participation_active_vrp_targets(t_scope)
    @dashboard_summary_cards = dashboard_summary_cards(summary_targets)
    @demonstration_method_cards = @dashboard_farmer_activity_mode ? demonstration_method_cards : []
    @dashboard_cards = @dashboard_farmer_activity_mode ? dashboard_cards : []
    @dashboard_generated_at = Time.current

    respond_to do |format|
      format.html
      format.xlsx do
        export_rows = dashboard_filter_export_rows
        send_xlsx(
          headers: export_rows.shift || [],
          rows: export_rows,
          filename: "dashboard-export-#{Time.current.strftime("%Y%m%d%H%M")}.xlsx",
          sheet_name: "Dashboard Export"
        )
      end
    end
  end


  def farmer_training_participation
    selected_month = dashboard_filter_param(:training_month, :month)
    selected_sub_activity = dashboard_filter_param(:training_sub_activity, :sub_activity)
    selected_fcoc = dashboard_filter_param(:training_fcoc, :fcoc)
    selected_fcoc = Array(params[:fco_id]).reject(&:blank?) if selected_fcoc.blank? && params[:fco_id].present?
    selected_main_activity = dashboard_filter_param(:main_activity, :activity)
    selected_training_method = params[:training_method].to_s.strip
    selected_week_param = params[:week].presence || params[:weekly_target_week].presence
    selected_week = selected_week_param.to_i if selected_week_param.present?
    selected_week = nil unless (1..4).include?(selected_week)
    selected_status = normalize_training_participation_status(params[:status]) || "green"
    training_records = dashboard_training_participation_records(month_name: selected_month, main_activity_name: selected_main_activity, sub_activity_name: selected_sub_activity, fcoc_name: selected_fcoc)
    training_records = training_records.select { |record| training_record_week_number(record) == selected_week } if selected_week.present?
    if selected_training_method.present?
      training_records = training_records.select do |record|
        normalize_dashboard_text(record.data["training_method"]) == normalize_dashboard_text(selected_training_method)
      end
    end
    participation_targets = training_participation_targets_for_dashboard(
      month_name: selected_month,
      fcoc_name: selected_fcoc,
      main_activity_name: selected_main_activity,
      sub_activity_name: selected_sub_activity
    )
    participation_targets = training_participation_targets_for_week(participation_targets, selected_week) if selected_week.present?
    participation_dashboard_counts = training_participation_dashboard_counts(
      month_name: selected_month,
      fcoc_name: selected_fcoc,
      records: training_records,
      targets: participation_targets,
      week_number: selected_week
    )
    population_rows = nil
    target_map_rows = nil
    record_rows = nil

    @training_participation_status = selected_status
    @training_participation_title = training_participation_status_label(selected_status)
    @training_participation_caption = training_participation_status_caption(selected_status)
    @training_participation_rows = if selected_status == "unique" || selected_status == "mapped"
      farmer_training_participation_rows_from_sql(
        "unique",
        month_name: selected_month,
        fcoc_name: selected_fcoc
      )
    elsif %w[no_activity no_training_mapping no_training training_mapped_no_entry no_entry red total_red pending].include?(selected_status)
      farmer_training_participation_rows_from_sql(
        selected_status,
        month_name: selected_month,
        fcoc_name: selected_fcoc
      )
    elsif selected_status == "yellow" || selected_status == "only_1_training" || selected_status == "1_training"
      farmer_training_participation_rows_from_sql(
        "yellow",
        month_name: selected_month,
        fcoc_name: selected_fcoc
      )
    elsif selected_status == "green" || selected_status == "1_plus_trainings" || selected_status == "more_than_1"
      farmer_training_participation_rows_from_sql(
        "green",
        month_name: selected_month,
        fcoc_name: selected_fcoc
      )
    elsif selected_status == "training_unique"
      record_rows = training_participation_farmer_rows_from_records(training_records)
    elsif selected_status == "completed_map"
      target_map_rows = training_participation_target_map_rows(participation_targets, month_name: selected_month)
      target_map_rows.select { |row| row[:completed_activity_count].to_i.positive? }
    elsif selected_status == "pending_achievement"
      target_map_rows = training_participation_target_map_rows(participation_targets, month_name: selected_month)
      target_map_rows.select { |row| row[:completed_activity_count].to_i < row[:assigned_activity_count].to_i }
    elsif selected_status == "total"
      target_map_rows = training_participation_target_map_rows(participation_targets, month_name: selected_month)
      target_map_rows
    else
      record_rows = training_participation_farmer_rows_from_records(training_records)
      record_rows.select { |row| row[:status] == selected_status }
    end
    mapped_sql_count, mapped_sql_popups = farmer_training_mapped_farmer_count_and_popups(
      month_name: selected_month,
      fcoc_name: selected_fcoc
    )
    no_training_sql_count, no_training_sql_popups = farmer_training_no_training_count_and_popups(
      month_name: selected_month,
      fcoc_name: selected_fcoc
    )
    yellow_sql_count, yellow_sql_popups = farmer_training_yellow_farmer_count_and_popups(
      month_name: selected_month,
      fcoc_name: selected_fcoc
    )
    green_sql_count, green_sql_popups = farmer_training_green_farmer_count_and_popups(
      month_name: selected_month,
      fcoc_name: selected_fcoc
    )

    @training_participation_totals = participation_dashboard_counts.slice(:green, :yellow, :red, :pending, :total)
    @training_selected_week = selected_week
    @training_unique_farmer_count = mapped_sql_count
    @training_mapped_farmer_count = mapped_sql_count
    @training_mapped_farmer_popups = mapped_sql_popups
    @training_no_training_popups = no_training_sql_popups
    @training_yellow_farmer_popups = yellow_sql_popups
    @training_green_farmer_popups = green_sql_popups
    @training_total_training_farmer_count = participation_dashboard_counts[:target_map_total].to_i
    @training_completed_target_map_count = participation_dashboard_counts[:completed_target_map_total].to_i
    @training_participation_totals[:unique] = mapped_sql_count
    @training_participation_totals[:red] = no_training_sql_count
    @training_participation_totals[:pending] = no_training_sql_count
    @training_participation_totals[:yellow] = yellow_sql_count
    @training_participation_totals[:green] = green_sql_count
    @training_participation_totals[:total] = @training_total_training_farmer_count
    @training_participation_totals[:completed_map] = @training_completed_target_map_count
    @training_selected_month = selected_month
    @training_selected_sub_activity = selected_sub_activity
    @training_selected_fcoc = selected_fcoc
    @training_selected_method = selected_training_method
    @training_participation_total_count = @training_participation_rows.size
    @training_participation_page = [params[:page].to_i, 1].max
    per_page_value = params[:per_page].present? ? params[:per_page].to_i : 20
    @training_participation_per_page = [[per_page_value, 20].max, 500].min
    @training_participation_total_pages = [(@training_participation_total_count.to_f / @training_participation_per_page).ceil, 1].max
    @training_participation_page = @training_participation_total_pages if @training_participation_page > @training_participation_total_pages
    @training_participation_page_rows = @training_participation_rows.slice((@training_participation_page - 1) * @training_participation_per_page, @training_participation_per_page) || []

    respond_to do |format|
      format.html
      format.csv do
        send_data(
          training_participation_rows_csv(@training_participation_rows),
          filename: "farmer-training-#{selected_status}-#{Time.current.strftime("%Y%m%d%H%M")}.csv",
          type: "text/csv"
        )
      end
      format.xlsx do
        send_xlsx(
          headers: training_participation_export_headers,
          rows: training_participation_export_rows(@training_participation_rows),
          filename: "farmer-training-#{selected_status}-#{Time.current.strftime("%Y%m%d%H%M")}.xlsx",
          sheet_name: "Training Participation"
        )
      end
      format.zip do
        send_data(
          training_participation_attachments_zip(@training_participation_rows),
          filename: "farmer-training-attachments-#{selected_status}-#{Time.current.strftime("%Y%m%d%H%M")}.zip",
          type: "application/zip"
        )
      end
    end
  end

  def ics_wise_farmer_report
    selected_month_value = params[:training_month].presence || params[:ics_report_month].presence || params[:month].presence
    selected_month = selected_month_value == "all" ? nil : selected_month_value
    selected_fcoc = params[:training_fcoc].presence || params[:participation_fcoc].presence || params[:fcoc].presence
    selected_fcoc = Array(params[:fco_id]).reject(&:blank?) if selected_fcoc.blank? && params[:fco_id].present?
    selected_main_activity = params[:main_activity].presence || params[:activity].presence
    selected_sub_activity = params[:training_sub_activity].presence || params[:sub_activity].presence
    selected_ics = params[:ics].presence || params[:ics_report_ics].presence

    targets = training_participation_targets_for_dashboard(
      month_name: selected_month,
      fcoc_name: selected_fcoc,
      main_activity_name: selected_main_activity,
      sub_activity_name: selected_sub_activity
    )
    records = selected_ics.present? ? dashboard_training_participation_records(month_name: selected_month, main_activity_name: selected_main_activity, sub_activity_name: selected_sub_activity, fcoc_name: selected_fcoc) : []

    @ics_report_month_options = dashboard_month_options_for_targets(dashboard_participation_targets)
    @ics_report_fcoc_options = @filter_fcoc_options || Array(dashboard_participation_targets).filter_map { |target| target.vrp&.fcoc.to_s.strip.presence }.uniq.sort
    @ics_report_options = ics_farmer_report_options([], targets)
    @ics_report_selected_month_value = selected_month_value.presence || "all"
    @ics_report_selected_month = selected_month
    @ics_report_selected_fcoc = selected_fcoc
    @ics_report_selected_ics = selected_ics
    @ics_report_rows = selected_ics.present? ? ics_farmer_report_rows(targets, records, selected_ics: selected_ics) : []
    @ics_report_summary = ics_farmer_report_summary(@ics_report_rows, selected_ics: selected_ics)

    respond_to do |format|
      format.html
      format.xlsx do
        send_xlsx(
          headers: ics_farmer_report_export_headers,
          rows: ics_farmer_report_export_rows(@ics_report_rows),
          filename: "ics-wise-farmer-report-#{Time.current.strftime("%Y%m%d%H%M")}.xlsx",
          sheet_name: "ICS Farmer Report"
        )
      end
    end
  end

  def vrp_dashboard_list
    redirect_to dashboard_path, alert: "VRP dashboard list is available only for VRP login." and return unless vrp_login_user?

    @vrp = current_vrp_record
    redirect_to dashboard_path, alert: "VRP record not found." and return unless @vrp

    mappings = vrp_dashboard_mappings(@vrp)
    targets = vrp_dashboard_targets(@vrp)
    targets = dashboard_targets_for_month(targets, params[:training_month]) if params[:training_month].present?
    bills = vrp_dashboard_detail_uses_progress?(params[:list_type]) ? vrp_dashboard_bills(@vrp) : []
    @vrp_dashboard_detail = vrp_dashboard_detail_payload(params[:list_type], @vrp, mappings, targets, bills, params)

    respond_to do |format|
      format.html
      format.csv do
        send_data(
          dashboard_detail_rows_csv(@vrp_dashboard_detail),
          filename: "#{@vrp_dashboard_detail[:key]}-#{Time.current.strftime("%Y%m%d%H%M")}.csv",
          type: "text/csv"
        )
      end
      format.xlsx do
        send_xlsx(
          rows: dashboard_detail_rows_csv(@vrp_dashboard_detail),
          filename: "#{@vrp_dashboard_detail[:key]}-#{Time.current.strftime("%Y%m%d%H%M")}.xlsx",
          sheet_name: @vrp_dashboard_detail[:key].to_s.titleize
        )
      end
    end
  end

  def destroy_vrp_mapped_village
    target = dashboard_vrp_target_scope&.find_by(id: params[:id])
    unless target
      redirect_back fallback_location: vrp_dashboard_list_path("mapped_villages"), alert: "Mapped village not found."
      return
    end

    dashboard_vrp_target_scope.where(village_id: target.village_id).destroy_all
    redirect_back fallback_location: vrp_dashboard_list_path("mapped_villages"), notice: "Mapped village deleted successfully."
  end

  def show
    load_module!
    redirect_to users_path and return if @slug == "all-user"
    redirect_to new_user_path and return if @slug == "new-user"

    @records = module_records_required_for_show? ? ReadStageTrace.measure("module_records") { module_records } : []
    return render(partial: "modules/saved_records") if master_saved_records_frame_request?
    @jeevika_bill_user_filters = !admin_dashboard_user? if @slug == "jeevika-jankar-bill-list"
    if @slug == "office-list"
      @deferred_office_list = request.format.html? && params[:load_offices] != "1" && request.headers["Turbo-Frame"] != "office_list_content"
      unless @deferred_office_list
        prepare_office_list_data
        return render(partial: "modules/office_list_frame") if request.headers["Turbo-Frame"] == "office_list_content"
      end
    end
    prepare_lg_directory_data if @slug == "lg-directory-list"
    prepare_vrp_bill_data if @slug == "vrp-bill-add"
    prepare_jeevika_jankar_bill_data if @slug == "jeevika-jankar-bill-process"
    ReadStageTrace.measure("bill.list_prepare") { prepare_jeevika_jankar_bill_list } if @slug == "jeevika-jankar-bill-list"
    prepare_jeevika_jankar_observation_list if @slug == "jeevika-jankar-observation-list"
  end

  def edit
    load_module!
    @record = ModuleEntry.find(params[:id])
    unless module_record_visible_for_current_context?(@record)
      redirect_to module_path(module_redirect_slug), alert: "You are not allowed to view this record."
      return
    end
    @records = module_records_required_for_show? ? module_records : []
    return render(partial: "modules/saved_records") if master_saved_records_frame_request?
    prepare_approval_channel_form(@record) if record_source_slug == "approval-master"
    prepare_vrp_bill_data if @slug == "vrp-bill-add"
    prepare_jeevika_jankar_bill_data if @slug == "jeevika-jankar-bill-process"
    if @slug == "training-form"
      # The edit form renders one training, not the training list. Use the
      # existing indexed latest-revision lookup only for that selected record.
      @training_edit_revision_record_ids = [@record.id.to_s]
      @training_edit_revision = training_edit_revision_for(@record)
    end
    render :show
  end

  def create
    load_module!
    return if reject_invalid_training_view_uploads
    return if reject_invalid_other_target_uploads

    if record_source_slug == "approval-master" && approval_channel_params?
      create_approval_channel
      return
    end

    if record_source_slug == BILL_PROCESS_DEADLINE_SLUG
      save_bill_process_deadline
      return
    end

    if record_source_slug == TargetMappingDeadline::SLUG
      save_target_mapping_deadline
      return
    end

    if record_source_slug == BillApprovalDeadline::SLUG
      save_bill_approval_deadline
      return
    end

    record = ModuleEntry.new(
      module_slug: record_source_slug,
      data: normalized_module_data
    )

    # Crop: "A, B, C" in Grade saves one crop row per grade.
    if record_source_slug == "crop-master" && crop_grades(record.data).size > 1
      create_crop_grades(record.data)
      return
    end

    data_errors = module_data_error_messages(record.data)
    if data_errors.any?
      @records = module_records_required_for_show? ? module_records : []
      prepare_jeevika_jankar_bill_data if @slug == "jeevika-jankar-bill-process"
      flash.now[:alert] = data_errors.to_sentence
      render :show, status: :unprocessable_entity
      return
    end

    if duplicate_access_control_record?(record.data)
      @records = module_records_required_for_show? ? module_records : []
      prepare_jeevika_jankar_bill_data if @slug == "jeevika-jankar-bill-process"
      flash.now[:alert] = access_control_duplicate_message(record.data)
      render :show, status: :unprocessable_entity
      return
    end

    if record.save
      sync_vrp_master_record(record)
      sync_asa360_master(record)
      redirect_to module_path(module_redirect_slug), notice: "#{@module[:title]} saved successfully."
    else
      @records = module_records_required_for_show? ? module_records : []
      prepare_jeevika_jankar_bill_data if @slug == "jeevika-jankar-bill-process"
      flash.now[:alert] = record.errors.full_messages.to_sentence
      render :show, status: :unprocessable_entity
    end
  end

  def create_payment_detail
    load_module!
    unless @slug == "jeevika-jankar-payment-list-detail" && jeevika_jankar_payment_module_access?(@slug)
      redirect_to module_path(@slug), alert: "You are not allowed to submit payment details."
      return
    end

    raw_data = module_record_params.to_h
    selected_bill_ids = Array(raw_data["selected_bill_ids"]).map(&:to_s).map(&:strip).reject(&:blank?).uniq
    selected_records = ModuleMirror.read_scope("jeevika-jankar-bill-process")
      .where(id: selected_bill_ids)
      .index_by { |record| record.id.to_s }
      .values_at(*selected_bill_ids)
      .compact

    paid_ids = jeevika_paid_bill_ids
    selected_records = selected_records.select do |record|
      jeevika_bill_final_approved?(record) &&
        jeevika_jankar_bill_downloadable?(record) &&
        !paid_ids.include?(record.id.to_s)
    end

    data_errors = jeevika_payment_detail_error_messages(raw_data, selected_bill_ids, selected_records)
    if data_errors.any?
      redirect_to module_path("jeevika-jankar-payment-list-detail", payment_month: raw_data["payment_month"].presence), alert: data_errors.to_sentence
      return
    end

    selected_month = raw_data["payment_month"].presence
    apply_jeevika_payment_month_data!(raw_data, selected_records)

    ModuleEntry.create!(
      module_slug: JEEVIKA_JANKAR_PAYMENT_DETAIL_SLUG,
      data: normalized_jeevika_payment_detail_data(raw_data, selected_records)
    )

    sms_summary = send_jeevika_payment_advice_sms(raw_data, selected_records)
    mail_summary = send_jeevika_payment_emails(raw_data, selected_records)
    notice = "Jeevika Jankar payment detail saved successfully."
    notice = "#{notice} #{sms_summary}" if sms_summary.present?
    notice = "#{notice} #{mail_summary}" if mail_summary.present?

    redirect_to module_path("jeevika-jankar-payment-list-detail", payment_month: selected_month), notice: notice
  end

  # Excel bulk upload for "Jeevika Jankar Payment List Detail". Each sheet row
  # is one bill; rows sharing a Transaction ID/Type/Date become one payment
  # detail record, exactly like selecting those bills on the screen and saving.
  # All-or-nothing: if any row is wrong, nothing is saved.
  def upload_payment_details
    load_module!
    return if performed?

    redirect_path = module_path("jeevika-jankar-payment-list-detail", payment_month: params[:payment_month].presence)
    unless @slug == "jeevika-jankar-payment-list-detail" && jeevika_jankar_payment_module_access?(@slug)
      redirect_to redirect_path, alert: "You are not allowed to submit payment details."
      return
    end

    file = params[:payment_excel_file]
    unless file.respond_to?(:original_filename)
      redirect_to redirect_path, alert: "Upload karne ke liye Excel file select karein."
      return
    end

    upload = JeevikaPaymentBulkUpload.new(file, transaction_types: JEEVIKA_PAYMENT_TRANSACTION_TYPES)
    rows = upload.rows
    errors = upload.errors.dup
    errors << "Excel me koi row payment details ke saath nahi mili." if errors.empty? && rows.empty?

    bills = ModuleMirror.read_scope("jeevika-jankar-bill-process").where(id: rows.map(&:bill_id).select { |id| id.match?(/\A\d+\z/) })
      .index_by { |record| record.id.to_s }
    preload_jeevika_payment_bill_histories!(bills.values)
    paid_ids = jeevika_paid_bill_ids
    seen = {}
    rows.each do |row|
      bill = bills[row.bill_id]
      if seen[row.bill_id]
        errors << "Row #{row.row_number}: Bill ID #{row.bill_id} Excel me ek se zyada baar hai (row #{seen[row.bill_id]})."
      elsif bill.nil?
        errors << "Row #{row.row_number}: Bill ID #{row.bill_id} nahi mila."
      elsif paid_ids.include?(row.bill_id)
        errors << "Row #{row.row_number}: Bill ID #{row.bill_id} ki payment pehle se update hai."
      elsif !(jeevika_bill_final_approved?(bill) && jeevika_jankar_bill_downloadable?(bill))
        errors << "Row #{row.row_number}: Bill ID #{row.bill_id} final approved nahi hai."
      end
      seen[row.bill_id] ||= row.row_number
    end

    if errors.any?
      shown = errors.first(8)
      shown << "aur #{errors.size - shown.size} errors." if errors.size > shown.size
      redirect_to redirect_path, alert: "Kuch save nahi hua. #{shown.join(' ')}"
      return
    end

    excel_path = store_uploaded_module_file(file)
    groups = rows.group_by { |row| [row.transaction_id, row.transaction_type, row.transaction_date] }
    saved = []
    ModuleEntry.transaction do
      groups.each do |(transaction_id, transaction_type, transaction_date), group_rows|
        selected_records = group_rows.map { |row| bills[row.bill_id] }
        raw_data = {
          "transaction_id" => transaction_id,
          "transaction_type" => transaction_type,
          "transaction_date" => transaction_date,
          "upload_source" => "excel"
        }
        apply_jeevika_payment_month_data!(raw_data, selected_records)
        data = normalized_jeevika_payment_detail_data(raw_data, selected_records)
        data["excel_file"] = excel_path if excel_path.present?
        ModuleEntry.create!(module_slug: JEEVIKA_JANKAR_PAYMENT_DETAIL_SLUG, data: data)
        saved << [raw_data, selected_records]
      end
    end

    sms_summaries = saved.map { |raw_data, selected_records| send_jeevika_payment_advice_sms(raw_data, selected_records) }
    notice = "Excel se #{rows.size} Jeevika Jankar ki payment update ho gayi (#{groups.size} transaction)."
    sms_summary = jeevika_payment_sms_total(sms_summaries)
    notice = "#{notice} #{sms_summary}" if sms_summary.present?
    mail_summary = jeevika_payment_mail_total(
      saved.map { |raw_data, selected_records| send_jeevika_payment_emails(raw_data, selected_records) }
    )
    notice = "#{notice} #{mail_summary}" if mail_summary.present?
    redirect_to module_path("jeevika-jankar-payment-list-detail", payment_tab: "updated", payment_month: params[:payment_month].presence), notice: notice
  end

  # Downloads the bulk upload format: every not-updated (unpaid, final approved)
  # bill, optionally for one month, with blank transaction columns to fill.
  def payment_details_format
    load_module!
    return if performed?

    unless @slug == "jeevika-jankar-payment-list-detail"
      redirect_to module_path(@slug), alert: "Format is page ke liye available nahi hai."
      return
    end

    rows = jeevika_payment_selectable_rows(module_records)
    month_key = params[:payment_month].to_s
    rows = rows.select { |row| jeevika_payment_month_key(row[:bill_month], row[:financial_year]) == month_key } if month_key.present?
    headers = ["Bill ID", "Jeevika Jankar ID", "Name", "Mobile", "Email", "Financial Year", "Bill Month", "Approval Date", "Amount",
               "Transaction ID", "Transaction Type (#{JEEVIKA_PAYMENT_TRANSACTION_TYPES.join('/')})", "Transaction Date (DD/MM/YYYY)"]
    sheet_rows = rows.map do |row|
      [row[:id], row[:vrp_id], row[:name], row[:mobile_no], row[:email], row[:financial_year], row[:bill_month],
       row[:approval_date_label], row[:amount], "", "", ""]
    end
    suffix = month_key.present? ? month_key.parameterize : "all"
    workbook = JeevikaPaymentUploadFormat.generate(
      headers: headers, rows: sheet_rows,
      transaction_columns: { id: 10, type: 11, date: 12 },
      transaction_types: JEEVIKA_PAYMENT_TRANSACTION_TYPES
    )
    send_data workbook,
      filename: "jeevika-jankar-payment-upload-#{suffix}.xlsx",
      type: XlsxExporter::MIME_TYPE,
      disposition: "attachment"
  end

  def update
    load_module!
    record = ModuleEntry.find(params[:id])
    unless module_record_visible_for_current_context?(record)
      redirect_to module_path(module_redirect_slug), alert: "You are not allowed to update this record."
      return
    end

    if record_source_slug == "approval-master" && approval_channel_params?
      update_approval_channel(record)
      return
    end

    @record = record
    previous_data = record.data.deep_dup
    return if reject_invalid_training_view_uploads
    return if reject_invalid_other_target_uploads

    next_data = record.data.merge(normalized_module_data)
    next_data = reset_jeevika_bill_approval_for_edit(record, next_data) if record_source_slug == "jeevika-jankar-bill-process"
    next_data = preserve_training_uploads(record.data, next_data) if record_source_slug == "training-form"

    data_errors = module_data_error_messages(next_data)
    if data_errors.any?
      @record = record
      @records = module_records_required_for_show? ? module_records : []
      prepare_jeevika_jankar_bill_data if @slug == "jeevika-jankar-bill-process"
      flash.now[:alert] = data_errors.to_sentence
      render :show, status: :unprocessable_entity
      return
    end

    if duplicate_access_control_record?(next_data, except_id: record.id, previous_data: previous_data)
      @record = record
      @records = module_records_required_for_show? ? module_records : []
      prepare_jeevika_jankar_bill_data if @slug == "jeevika-jankar-bill-process"
      flash.now[:alert] = access_control_duplicate_message(next_data, except_id: record.id, previous_data: previous_data)
      render :show, status: :unprocessable_entity
      return
    end

    if record_source_slug == "training-form" && module_cluster_incharge_login? && !admin_dashboard_user?
      begin
        revision = TrainingEditApproval.submit!(record: record, proposed: next_data, actor: current_app_user)
        redirect_to module_path("training-form-list"), notice: "Training changes submitted for approval. #{TrainingEditApproval.status_label(revision)}."
      rescue TrainingEditApproval::InvalidTransition => error
        redirect_to module_path("training-form-list"), alert: error.message
      end
      return
    end

    if record.update(data: next_data)
      sync_stakeholder_name_change(previous_data, next_data)
      sync_vrp_master_record(record)
      sync_asa360_master(record)
      redirect_to module_path(module_redirect_slug), notice: "#{@module[:title]} updated successfully."
    else
      @record = record
      @records = module_records_required_for_show? ? module_records : []
      prepare_jeevika_jankar_bill_data if @slug == "jeevika-jankar-bill-process"
      flash.now[:alert] = record.errors.full_messages.to_sentence
      render :show, status: :unprocessable_entity
    end
  end

  # The Delete button fetches this and treats a redirect as failure, so JSON
  # callers get a JSON answer. Redirecting at them deleted the record but still
  # reported "Delete failed" and left the row on screen.
  def destroy
    load_module!
    record = ModuleEntry.find(params[:id])
    unless module_record_visible_for_current_context?(record)
      message = "You are not allowed to delete this record."
      respond_to do |format|
        format.json { render json: { error: message }, status: :forbidden }
        # Turbo-stream and plain form posts both still want the redirect.
        format.any { redirect_to module_path(@slug), alert: message, status: :see_other }
      end
      return
    end

    record.destroy
    respond_to do |format|
      format.json { render json: { ok: true } }
      format.any { redirect_to module_path(@slug), notice: "#{@module[:title]} deleted successfully.", status: :see_other }
    end
  end

  def selected_farmers
    load_module!
    @record = ModuleEntry.find(params[:id])
    unless module_record_visible_for_current_context?(@record)
      redirect_to module_path(module_redirect_slug), alert: "You are not allowed to view this record."
      return
    end
    @selected_farmer_rows = selected_farmer_rows_for(@record)
  end

  def export_selected_farmers
    load_module!
    record = ModuleEntry.find(params[:id])
    unless module_record_visible_for_current_context?(record)
      redirect_to module_path(module_redirect_slug), alert: "You are not allowed to export this record."
      return
    end
    rows = selected_farmer_rows_for(record)

    send_xlsx(
      headers: ["Farmer ID", "Farmer Name", "Father Name", "Tracenet No", "Mobile No", "Khasara No"],
      rows: rows.map do |row|
        [
          row[:id],
          row[:farmer_name],
          row[:father_name],
          row[:tracenet_no],
          row[:mobile_no],
          row[:khasara_no]
        ]
      end,
      filename: "#{record.module_slug}_selected_farmers_#{record.id}_#{Date.current}.xlsx",
      sheet_name: "Selected Farmers"
    )
  end

  def selected_farmer
    load_module!
    record = ModuleEntry.find(params[:id])
    unless module_record_visible_for_current_context?(record)
      redirect_to module_path(module_redirect_slug), alert: "You are not allowed to update this record."
      return
    end
    farmer_id = params[:farmer_id].to_s
    selected_ids = Array(record.data["selected_farmer_ids"]).map(&:to_s).reject(&:blank?)
    next_ids = selected_ids - [farmer_id]
    next_data = record.data.merge(
      "selected_farmer_ids" => next_ids,
      "selected_farmer_names" => training_farmer_names(next_ids),
      "farmer_count" => next_ids.size.to_s
    )

    if record.update(data: next_data)
      redirect_to selected_farmers_module_record_path(@slug, record), notice: "Farmer removed successfully."
    else
      redirect_to selected_farmers_module_record_path(@slug, record), alert: record.errors.full_messages.to_sentence
    end
  end

  def toggle_status
    load_module!
    record = ModuleEntry.find(params[:id])
    current_status = record.data["status"].presence || "Active"
    next_status = current_status == "Active" ? "Inactive" : "Active"

    if record.update(data: record.data.merge("status" => next_status))
      sync_vrp_master_record(record)
    end
    redirect_to module_path(@slug), notice: "Status changed to #{next_status}."
  end

  def import
    load_module!
    if @slug == "lg-directory-list"
      result = LgDirectoryImporter.import(params[:file])
      counts = lg_directory_import_notice_counts(result[:counts])
      notice = "LG Directory uploaded successfully. #{result[:imported]} records created"
      notice = "#{notice} (#{counts})" if counts.present?
      redirect_to module_path(@slug), notice: "#{notice}."
      return
    end

    result = import_module_records(params[:file])
    notice = "#{@module[:title]} uploaded successfully. #{result[:imported]} records created."
    if result[:skipped_jj_types].present?
      notice += " Skipped Jeevika Jankar Type #{result[:skipped_jj_types].to_sentence}: access already exists, edit that record instead."
    end
    redirect_to module_path(@slug), notice: notice
  rescue ArgumentError, ActiveRecord::RecordInvalid => e
    redirect_to module_path(@slug), alert: e.message
  end

  def export
    load_module!

    respond_to do |format|
      format.xlsx do
        if @slug == "jeevika-jankar-observation-list"
          prepare_jeevika_jankar_observation_list
          headers, rows = jeevika_jankar_observation_export_rows
          month_suffix = @observation_selected_month.presence&.parameterize&.underscore
          send_xlsx(headers: headers,
            rows: rows,
            filename: ["jeevika_jankar_observation", month_suffix, Date.current].compact.join("_") + ".xlsx",
            sheet_name: "Observation") and return
        end

        if @slug == "office-list"
          prepare_office_list_data
          csv_data = office_list_csv(@office_list_rows)
          filename = "office_detail_list_#{Date.current}.xlsx"
        elsif @slug == "lg-directory-list"
          prepare_lg_directory_data
          csv_data = lg_directory_csv(@lg_directory_rows)
          filename = "lg_directory_all_list_#{Date.current}.xlsx"
        else
          csv_data = module_records_csv(module_records)
          filename = "#{record_source_slug.tr("-", "_")}_records_#{Date.current}.xlsx"
        end

        send_xlsx rows: csv_data, filename: filename, sheet_name: @module[:title]
      end

      format.zip do
        unless @slug == "training-form-list"
          redirect_to module_path(@slug), alert: "Attachment download is available only for Training Form List." and return
        end

        send_data(
          module_records_attachments_zip(module_records),
          filename: "training_form_attachments_#{Time.current.strftime("%Y%m%d%H%M")}.zip",
          type: "application/zip"
        )
      end
    end
  end

  def training_target_farmers
    ids = Array(params[:target_mapping_ids].presence || params[:target_mapping_id])
      .flat_map { |value| value.to_s.split(",") }
      .map(&:strip)
      .reject(&:blank?)
      .uniq
    return render json: { farmers: [] } if ids.blank? || !model_ready?(:TargetMapping)

    load_module!
    if params[:record_id].present?
      @record = ModuleMirror.read_scope("training-form").find(params[:record_id])
      return head :forbidden unless module_record_visible_for_current_context?(@record)
    end
    saved_ids = @record ? Array(@record.data["target_mapping_ids"].presence || @record.data["target_mapping_id"]) : []
    targets = training_target_scope.or(TargetMapping.where(id: saved_ids)).where(id: ids).includes(:vrp).to_a
    preload_live_target_farmers!(targets)
    # Offer every farmer the villages hold today. The mapped quantity stays the
    # target; it does not cap who the Jeevika Jankar may pick.
    farmer_ids = targets.flat_map { |target| target_live_farmer_ids(target) }.map(&:to_s).reject(&:blank?).uniq
    existing_ids = @record ? training_record_selected_farmer_ids(@record) : []
    farmer_ids = (farmer_ids + existing_ids).uniq
    completed_ids = targets.flat_map { |target| completed_training_farmer_ids_for(target, target_live_farmer_ids(target)) }.map(&:to_s).uniq
    completed_lookup = completed_ids.index_with(true)

    # Which farmers the targets were actually mapped against, so the form can
    # show them apart from the rest of the village it also offers.
    mapped_lookup = targets.flat_map { |target| target_farmer_ids(target) }.map(&:to_s).index_with(true)

    farmers = training_farmers_for_ids(farmer_ids).map do |farmer|
      farmer.merge(
        already_included: completed_lookup.key?(farmer[:id].to_s),
        in_target: mapped_lookup.key?(farmer[:id].to_s)
      )
    end

    missing_external = farmers.select { |f| f[:record_missing] && f[:id].to_s !~ /\A\d+\z/ }
    if missing_external.any?
      missing_ids_set = Set.new(missing_external.map { |f| f[:id].to_s })
      village_ids = targets.flat_map do |target|
        ids_for_target = Array(target.afl_ids).flat_map { |v| v.to_s.split(",") }.map(&:strip)
        next [] unless ids_for_target.any? { |fid| missing_ids_set.include?(fid) }
        raw_vid = target.village_id
        vids = raw_vid.is_a?(String) && raw_vid.start_with?("[") ? (JSON.parse(raw_vid) rescue []) : Array(raw_vid)
        vids.flatten.map(&:to_s).reject(&:blank?)
      end.uniq

      if village_ids.any?
        external_lookup = fetch_training_external_farmer_names(village_ids, missing_ids_set)
        farmers = farmers.map do |farmer|
          ext = farmer[:record_missing] && external_lookup[farmer[:id].to_s]
          ext ? farmer.merge(ext).merge(record_missing: false) : farmer
        end
      end
    end

    render json: { farmers: farmers }
  end

  def jeevika_jankar_bill_target_rows
    return render json: { rows: [], achievement_summary: {}, target_summary: {} } unless current_slug == "jeevika-jankar-bill-process"

    # A new bill does not need the full cross-JJ achievement aggregate to
    # render its form. Loading it in the initial HTML request made this page
    # wait behind every target/activity query and caused the reverse proxy to
    # time out. The form asks for this eligibility index only after a month is
    # selected, then keeps the JJ selector disabled until it arrives.
    # Edit screens still embed their index so their selected JJ is available
    # synchronously.
    if params[:achievement_keys_only] == "true"
      return render json: { achievement_keys: jeevika_jankar_achievement_keys }
    end

    rows = jeevika_jankar_bill_rows(
      vrp_id: params[:vrp_id].presence,
      month_name: params[:month].presence
    )

    render json: {
      rows: rows,
      achievement_summary: jeevika_jankar_achievement_summary(rows),
      target_summary: jeevika_jankar_target_summary_from_rows(rows)
    }
  end

  def seed_target_farmers
    return render json: { farmers: [], completed_farmer_ids: [] } unless model_ready?(:TargetMapping)

    target = training_target_scope.find_by(id: params[:target_mapping_id])
    return render json: { farmers: [], completed_farmer_ids: [] } unless target

    # Other with Farmer has always offered the live village list, including
    # farmers registered after the target was created. Keep that exact list on
    # the deferred request instead of serialising every village's farmers into
    # the initial form HTML.
    farmer_ids = record_source_slug == "other-target-with-farmer" ? target_live_farmer_ids(target) : target_farmer_ids(target)
    completed_ids = other_target_completed_farmer_ids_for(target.id)
    farmers = record_source_slug == "other-target-with-farmer" ?
      resolve_target_farmer_details(target, farmer_ids) : training_farmers_for_ids(farmer_ids)

    render json: {
      farmers: farmers,
      completed_farmer_ids: completed_ids
    }
  end

  def bulk_update
    load_module!
    redirect_to module_path(@slug), alert: "Bulk action is available only for LG Directory All List." and return unless @slug == "lg-directory-list"

    selected_records = lg_directory_selected_records
    redirect_to module_path(@slug), alert: "Please select at least one LG Directory row." and return if selected_records.blank?

    case params[:bulk_action]
    when "edit"
      redirect_to module_path(@slug), alert: "Please select one row only for edit." and return unless selected_records.one?

      edit_record = lg_directory_edit_record(selected_records.first)
      redirect_to module_path(@slug), alert: "This LG Directory row cannot be edited from All List." and return unless edit_record

      redirect_to edit_module_record_path(edit_record.module_slug, edit_record)
    when "active", "inactive"
      next_status = params[:bulk_action] == "active" ? "Active" : "Inactive"
      records_to_update = lg_directory_matching_records(selected_records)
      records_to_update.each { |record| record.update!(data: record.data.merge("status" => next_status)) }
      redirect_to module_path(@slug), notice: "#{selected_records.size} LG Directory row(s) marked #{next_status}."
    when "delete"
      records_to_delete = lg_directory_matching_records(selected_records)
      records_to_delete.each(&:destroy!)
      redirect_to module_path(@slug), notice: "#{selected_records.size} LG Directory row(s) deleted."
    else
      redirect_to module_path(@slug), alert: "Please choose a valid action."
    end
  end

  def set_status
    load_module!
    record = ModuleEntry.find(params[:id])
    next_status = params[:status].presence_in(["Active", "Inactive"]) || "Active"
    # Activating a second access record for a Jeevika Jankar Type would add its
    # menus to every login of that type.
    if next_status == "Active" && record_source_slug == "access-control" &&
        normalized_access_value(record.data["status"].presence || "Active") != "active" &&
        jeevika_jankar_type_access_record(record.data.merge("status" => "Active"), except_id: record.id)
      redirect_to module_path(@slug), status: :see_other, alert: access_control_duplicate_message(record.data.merge("status" => "Active"), except_id: record.id)
      return
    end

    if record.update(data: record.data.merge("status" => next_status))
      sync_vrp_master_record(record)
      redirect_to module_path(@slug), status: :see_other, notice: "Status changed to #{next_status}."
    else
      redirect_to module_path(@slug), status: :see_other, alert: record.errors.full_messages.to_sentence
    end
  end

  def send_bill_for_approval
    load_module!
    record = ModuleEntry.find(params[:id])
    unless ["jeevika-jankar-bill-process", "jeevika-jankar-bill-list"].include?(record.module_slug) || record_source_slug == "jeevika-jankar-bill-process"
      redirect_to module_path(@slug), status: :see_other, alert: "Send for approval is available only for Jeevika Jankar bills." and return
    end
    redirect_to module_path("jeevika-jankar-bill-list"), status: :see_other, alert: "You are not allowed to view this bill." and return unless jeevika_jankar_bill_record_visible?(record)

    step = jeevika_bill_approval_steps(record).first
    redirect_to module_path("jeevika-jankar-bill-list"), status: :see_other, alert: "Please create Jeevika Jankar Bill approval channel first." and return unless step

    update_bill_status!(record, "Pending at #{step.data["approver_approved_by"]}", current_sequence: approval_sequence_from_level(step.data["approval_level"]))
    create_bill_approval_history(record, "Sent for Approval", step)
    redirect_to module_path("jeevika-jankar-bill-list"), status: :see_other, notice: "Jeevika Jankar bill sent for approval."
  end

  def set_bill_state
    load_module!
    record = ModuleEntry.find(params[:id])
    redirect_to module_path("jeevika-jankar-bill-list"), status: :see_other, alert: "You are not allowed to update this bill." and return unless jeevika_jankar_bill_record_visible?(record)
    state = params[:state].presence_in(["Active", "Inactive"]) || "Active"
    record.update!(data: record.data.merge("record_state" => state))
    redirect_to module_path("jeevika-jankar-bill-list"), status: :see_other, notice: "Bill marked #{state}."
  end

  def approve_bill
    update_bill_approval("Approved")
  end

  def reject_bill
    update_bill_approval("Rejected")
  end

  def return_bill
    update_bill_approval("Returned")
  end

  def download_bill
    load_module!
    @record = ModuleEntry.find(params[:id])
    @jeevika_bill_history_record_ids = [@record.id.to_s]
    redirect_to module_path("jeevika-jankar-bill-list"), alert: "You are not allowed to view this bill." and return unless jeevika_jankar_bill_downloadable?(@record)
    @bill_print_mode = true
    @records = []
    render :show, layout: "bill_print"
  end

  # Every photo on one bill row, as a single archive. PDFs and spreadsheets stay
  # out of it so they keep opening straight from their own links.
  def download_bill_attachments
    load_module!
    record = ModuleEntry.find(params[:id])
    @jeevika_bill_history_record_ids = [record.id.to_s]
    list_path = module_path("jeevika-jankar-bill-list")
    unless jeevika_jankar_bill_downloadable?(record)
      redirect_to list_path, alert: "You are not allowed to download these attachments.", status: :see_other and return
    end

    item = jeevika_bill_display_items(record)[params[:item].to_i]
    images = item ? jeevika_bill_item_uploads(item).select { |url| jeevika_bill_image_upload?(url) } : []
    files = images.filter_map { |url| module_upload_attachment_file(url) }
    if files.empty?
      redirect_to list_path, alert: "No photo is saved on this row.", status: :see_other and return
    end

    send_data attachment_files_zip(files),
      filename: "bill_#{record.id}_row_#{params[:item].to_i + 1}_photos.zip",
      type: "application/zip"
  end

  private

  # A Jeevika Jankar login can only view bills: no edit, delete, send for
  # approval or Active/Inactive, whatever menus Access Control gives it.
  def block_jeevika_jankar_bill_changes
    return unless vrp_login_user?

    bill_slugs = %w[jeevika-jankar-bill-process jeevika-jankar-bill-list]
    bill = bill_slugs.include?((params[:module_slug].presence || params[:slug]).to_s) ||
      (params[:id].present? && bill_slugs.include?(ModuleEntry.find_by(id: params[:id])&.module_slug.to_s))
    return unless bill

    message = "Jeevika Jankar login can only view bills."
    respond_to do |format|
      format.json { render json: { ok: false, error: message, message: message }, status: :forbidden }
      format.any { redirect_to module_path("jeevika-jankar-bill-list"), alert: message, status: :see_other }
    end
  end

  # Only an admin, or a user given the Bill Process Deadline menu in Access
  # Control, may open or change the deadline.
  def authorize_bill_process_deadline_access
    slug = current_slug.to_s
    return unless [BILL_PROCESS_DEADLINE_SLUG, TargetMappingDeadline::SLUG, BillApprovalDeadline::SLUG].include?(slug)
    return if jeevika_jankar_payment_module_access?(slug)

    redirect_to dashboard_path, alert: "You are not allowed to access this menu."
  end

  def authorize_jeevika_payment_module_access
    payment_slugs = %w[
      jeevika-jankar-payment-list
      jeevika-jankar-payment-list-detail
      jeevika-jankar-completed-payment-list
    ]
    requested_slug = current_slug.to_s
    return unless payment_slugs.include?(requested_slug)
    return if jeevika_jankar_payment_module_access?(requested_slug)

    redirect_to dashboard_path, alert: "You are not allowed to access this menu."
  end

  def prepare_vrp_dashboard
    @vrp_dashboard = true
    @dashboard_generated_at = Time.current
    @vrp = current_vrp_record
    selected_sub_activity = dashboard_selected_training_sub_activity_name

    unless @vrp
      @dashboard_cards = []
      @vrp_target_rows = []
      @vrp_village_rows = []
      @vrp_farmer_followup = empty_vrp_farmer_followup
      return
    end

    mappings = vrp_dashboard_mappings(@vrp)
    targets = vrp_dashboard_targets(@vrp)
    @training_month_options = dashboard_month_options_for_targets(targets)
    selected_month = dashboard_selected_training_month_name.presence || default_vrp_dashboard_month(@training_month_options, targets)
    filtered_targets = dashboard_targets_for_month(targets, selected_month)
    @training_sub_activity_options = dashboard_sub_activity_options_for_targets(filtered_targets, selected_month)
    requested_sub_activity = dashboard_selected_training_sub_activity_name
    selected_sub_activity = @training_sub_activity_options.find do |option|
      normalize_dashboard_text(option) == normalize_dashboard_text(requested_sub_activity)
    end || @training_sub_activity_options.first
    training_targets = dashboard_targets_for_filters(targets, selected_month, selected_sub_activity)
    bills = vrp_dashboard_bills(@vrp)
    main_activity_count = filtered_targets.map { |target| normalize_dashboard_text(target.main_activity_name) }.reject(&:blank?).uniq.size
    sub_activity_count = filtered_targets.map { |target| normalize_dashboard_text(target.activity_name) }.reject(&:blank?).uniq.size
    target_total = filtered_targets.sum { |target| target.target_quantity.to_f }
    @vrp_village_rows = vrp_dashboard_village_rows(@vrp, mappings, filtered_targets)
    @training_selected_month = selected_month
    @training_selected_sub_activity = selected_sub_activity
    @participation_month_filter_value = params[:participation_month].presence || default_vrp_dashboard_month(@training_month_options, targets)
    @participation_selected_month = @participation_month_filter_value == "all" ? nil : @participation_month_filter_value
    @participation_fcoc_filter_value = params[:participation_fcoc].presence
    @participation_week_filter_value = params[:weekly_target_week].to_i if params[:weekly_target_week].present?
    @participation_week_filter_value = nil unless (1..4).include?(@participation_week_filter_value)
    participation_records = dashboard_training_participation_records(month_name: @participation_selected_month, fcoc_name: @participation_fcoc_filter_value)
    participation_records = participation_records.select { |record| training_record_week_number(record) == @participation_week_filter_value } if @participation_week_filter_value.present?
    participation_targets = training_participation_targets_for_dashboard(month_name: @participation_selected_month, fcoc_name: @participation_fcoc_filter_value)
    participation_targets = training_participation_targets_for_week(participation_targets, @participation_week_filter_value) if @participation_week_filter_value.present?
    participation_dashboard_counts = training_participation_dashboard_counts(
      month_name: @participation_selected_month,
      fcoc_name: @participation_fcoc_filter_value,
      records: participation_records,
      targets: participation_targets,
      week_number: @participation_week_filter_value
    )
    @training_participation_status_cards = training_participation_dashboard_status_cards(
      participation_dashboard_counts,
      month_name: @participation_selected_month,
      fcoc_name: @participation_fcoc_filter_value,
      week_number: @participation_week_filter_value
    )
    @training_registered_farmer_count = participation_dashboard_counts[:registered_farmer_total].to_i
    @training_unique_farmer_count = participation_dashboard_counts[:total]
    @training_mapped_farmer_count = participation_dashboard_counts[:total]
    @training_total_training_farmer_count = participation_dashboard_counts[:target_map_total].presence || training_total_farmer_count_from_records(participation_records)
    @training_completed_target_map_count = participation_dashboard_counts[:completed_target_map_total].to_i
    village_count = @vrp_village_rows.size
    mapped_village_farmer_count = vrp_dashboard_afl_farmer_rows_for_target_villages(filtered_targets).size
    preload_training_farmers_for_targets!(filtered_targets)
    @vrp_target_rows = vrp_dashboard_target_progress_rows(filtered_targets, bills)
    target_totals = vrp_dashboard_target_totals(@vrp_target_rows)
    assigned_target_total = target_totals[:assigned]
    achieved_target_total = target_totals[:achieved]
    pending_target_total = target_totals[:pending]
    assigned_farmer_total = @vrp_target_rows.flat_map { |row| Array(row[:assigned_farmer_ids]).map(&:to_s) }.reject(&:blank?).uniq.size
    month_caption = selected_month.presence || "selected month"

    @dashboard_cards = [
      dashboard_card("Mapped Villages", village_count, "Villages assigned in #{month_caption}", vrp_dashboard_list_path("mapped_villages", training_month: selected_month)),
      dashboard_card("Main Activities", main_activity_count, "Main activities mapped in #{month_caption}", vrp_dashboard_list_path("main_activities", training_month: selected_month)),
      dashboard_card("Sub Activities", sub_activity_count, "Sub activities mapped in #{month_caption}", vrp_dashboard_list_path("sub_activities", training_month: selected_month)),
      dashboard_card("Assigned Farmers", assigned_farmer_total, "Farmers assigned in #{month_caption}", vrp_dashboard_list_path("assigned_farmers", training_month: selected_month)),
      dashboard_card("Assigned Target", dashboard_quantity(assigned_target_total), "Target quantity assigned in #{month_caption}", vrp_dashboard_list_path("assigned_target", training_month: selected_month)),
      dashboard_card("Achieved Target", dashboard_quantity(achieved_target_total), "Target completed in #{month_caption}", vrp_dashboard_list_path("achieved_target", training_month: selected_month)),
      dashboard_card("Pending Target", dashboard_quantity(pending_target_total), "Target pending in #{month_caption}", vrp_dashboard_list_path("pending_target", training_month: selected_month))
    ]
    @dashboard_summary_cards = vrp_dashboard_summary_cards(
      @vrp_target_rows,
      village_count: village_count,
      main_activity_count: main_activity_count,
      sub_activity_count: sub_activity_count,
      mapped_village_farmer_count: mapped_village_farmer_count,
      assigned_target_total: assigned_target_total,
      achieved_target_total: achieved_target_total,
      pending_target_total: pending_target_total,
      selected_month: selected_month
    )
    @vrp_farmer_followup = empty_vrp_farmer_followup
  end

  def vrp_login_user?
    current_app_user&.dig("record_type").to_s == "Vrp"
  end

  def current_vrp_record
    return unless model_ready?(:Vrp)

    return @current_vrp_record if defined?(@current_vrp_record)

    @current_vrp_record = begin
      user = current_app_user || {}
      id_values = [user["id"], user["vrp_id"]].compact_blank.map(&:to_s).select { |value| value.match?(/\A\d+\z/) }
      user_names = [user["username"], user["user_name"], user["name"]].compact_blank.map { |value| value.to_s.strip.downcase }.uniq
      mobile_values = [user["mobile_no"], user["mobile"], user["phone"]].compact_blank.map { |value| value.to_s.gsub(/\D/, "").last(10) }.reject(&:blank?).uniq
      email = user["email"].to_s.strip.downcase

      vrp = Vrp.where(id: id_values).first if vrp_login_user? && id_values.any?
      vrp ||= Vrp.where("LOWER(user_name) IN (?)", user_names).first if user_names.any? && Vrp.column_names.include?("user_name")
      vrp ||= Vrp.where(mobile_no: mobile_values).first if mobile_values.any? && Vrp.column_names.include?("mobile_no")
      vrp ||= Vrp.where("LOWER(email) = ?", email).first if email.present? && Vrp.column_names.include?("email")
      vrp ||= Vrp.where(id: id_values).first if vrp.blank? && id_values.any?
      vrp
    end
  end

  def vrp_dashboard_mappings(vrp)
    return [] unless model_ready?(:VrpIcsMapping)

    VrpIcsMapping.where(vrp_id: vrp.id).order(:village_name, :id).to_a
  end

  def dashboard_vrp_target_scope
    klass = "TargetMapping".safe_constantize
    return unless klass&.table_exists?

    vrp = current_vrp_record
    return klass.none unless vrp

    klass.includes(:vrp).where(vrp_id: vrp.id)
  end

  def module_record_label_for_dashboard(module_slug, id, field_key)
    return "" if id.blank? || !model_ready?(:ModuleEntry)

    @module_record_label_cache ||= {}
    cache_key = [module_slug.to_s, id.to_s, field_key.to_s]
    return @module_record_label_cache[cache_key] if @module_record_label_cache.key?(cache_key)

    record = ModuleMirror.read_scope(module_slug).find_by(id: id)
    label = module_record_display_label_for_dashboard(module_slug, record, field_key)
    label = id.to_s.match?(/\A\d+\z/) ? "" : id.to_s if label.blank?

    @module_record_label_cache[cache_key] = label
  end

  def module_record_labels_for_dashboard(module_slug, ids, field_key)
    Array(ids)
      .filter_map { |id| module_record_label_for_dashboard(module_slug, id, field_key).presence }
      .join(", ")
  end

  def module_record_display_label_for_dashboard(module_slug, record, field_key)
    return "" unless record

    case module_slug
    when "gram-panchayat-master"
      gram_panchayat_name_from_record(record)
    when "village-master"
      first_present_data(record, "village_name", "village", "name")
    else
      Array(field_key).filter_map { |key| record.data[key].presence }.first
    end.to_s
  end

  def gram_panchayat_label_for_village(village_id)
    return "" if village_id.blank? || !model_ready?(:ModuleEntry)

    # village-master kept its module_records ids as the primary key of
    # lg_villages, so a stored village_id resolves against either.
    village_record = if ModuleMirror.covers?("village-master")
      LgVillage.for_slug("village-master").find_by(id: village_id)
    else
      ModuleMirror.read_scope("village-master").find_by(id: village_id)
    end
    return "" unless village_record

    gram_panchayat = first_non_code_data(village_record, "gram_panchayat_name", "gram_panchayat", "gp_name", "gram_name", "gp_code", "gram_code")
    return module_record_label_for_dashboard("gram-panchayat-master", gram_panchayat, "gram_panchayat_name") if gram_panchayat.to_s.match?(/\A\d+\z/)

    gram_panchayat.to_s
  end

  def vrp_dashboard_village_rows(_vrp, _mappings, targets)
    Array(targets).group_by { |target| dashboard_target_village_key(target) }.filter_map do |_village_key, village_targets|
      target = village_targets.first
      next unless target

      farmer_ids = village_targets.flat_map { |row| row.respond_to?(:afl_ids) ? Array(row.afl_ids).map(&:to_s) : [] }.reject(&:blank?).uniq
      village_id = target.village_id.to_s
      village = target.village_name.presence || module_record_label_for_dashboard("village-master", village_id, "village_name")

      {
        mapping_id: target.id,
        village_id: village_id,
        fco: village_targets.filter_map { |row| row.fco_name.presence || row.fco_id.presence }.uniq.join(", ").presence || "-",
        gram_panchayat: gram_panchayat_label_for_village(village_id),
        village: village.presence || village_id,
        farmers: farmer_ids.any? ? farmer_ids.size : village_targets.sum { |row| row.farmer_count.to_i },
        targets: village_targets.size,
        target_quantity: village_targets.sum { |row| row.target_quantity.to_f }
      }
    end
  end

  def dashboard_target_village_key(target)
    village_id = target.village_id.to_s
    return "id:#{village_id}" if village_id.present?

    "name:#{normalize_dashboard_text(target.village_name)}"
  end

  def vrp_dashboard_targets(vrp)
    return [] unless model_ready?(:TargetMapping)

    preload_target_vrps!(TargetMapping.where(vrp_id: vrp.id).order(Arel.sql("completion_date ASC NULLS LAST"), :month_name, :main_activity_name, :activity_name, :id).to_a)
  end

  def vrp_dashboard_bills(vrp)
    return [] unless model_ready?(:ModuleEntry)

    labels = vrp_bill_match_labels(vrp)
    ModuleMirror.read_scope("vrp-bill-add").order(created_at: :desc).select do |record|
      labels.include?(normalize_dashboard_text(record.data["select_vrp"]))
    end
  end

  def vrp_bill_match_labels(vrp)
    [
      vrp.id,
      vrp.name,
      vrp.user_name,
      vrp.mobile_no,
      [vrp.name, vrp.mobile_no.presence].compact_blank.join(" - ")
    ].map { |value| normalize_dashboard_text(value) }.reject(&:blank?).uniq
  end

  def vrp_mapped_farmer_count(mappings)
    direct_farmer_ids = mappings.flat_map { |mapping| Array(mapping.afl_ids).map(&:to_s) }.reject(&:blank?).uniq
    return direct_farmer_ids.size unless model_ready?(:Afl)

    fallback_farmer_ids = mappings.each_with_object([]) do |mapping, ids|
      next if Array(mapping.afl_ids).any?

      ids.concat(vrp_mapping_afl_ids(mapping))
    end

    (direct_farmer_ids | fallback_farmer_ids.map(&:to_s)).size
  end

  def vrp_afl_farmer_count(mappings, targets: [], vrps: [])
    return 0 unless model_ready?(:Afl)

    fco_ids = Array(targets).filter_map { |target| target.fco_id.to_s.strip.presence }.uniq
    fco_names = (
      Array(targets).filter_map { |target| target.fco_name.to_s.strip.presence } +
      Array(vrps).filter_map { |vrp| vrp.fcoc.to_s.strip.presence }
    ).uniq
    ics_values = Array(mappings).filter_map { |mapping| mapping.ics_name.presence || mapping.ics_id.presence }.uniq

    scope = Afl.all
    scope = vrp_filter_afl_mapping_scope(scope, :fco_id, :fco, fco_ids, fco_names) if fco_ids.any? || fco_names.any?
    scope = vrp_filter_afl_mapping_scope(scope, :ics_id, :ics_name, ics_values, ics_values) if params[:ics].present? && ics_values.any?

    rows = scope.distinct.pluck(:id, :tracenet_no)
    rows.map do |id, tracenet_no|
      tracenet = dashboard_text_value(tracenet_no)
      tracenet.present? && tracenet.casecmp("NULL") != 0 ? "tracenet:#{tracenet}" : "afl:#{id}"
    end.uniq.size
  end

  def vrp_mapping_afl_ids(mapping)
    return [] unless mapping

    scope = Afl.all
    scope = vrp_filter_afl_mapping_scope(scope, :fco_id, :fco, mapping.fco_id, mapping.fco_name)
    scope = vrp_filter_afl_mapping_scope(scope, :ics_id, :ics_name, mapping.ics_id, mapping.ics_name)
    scope = vrp_filter_afl_mapping_scope(scope, :village_id, :village_name, mapping.village_id, mapping.village_name)
    scope.distinct.pluck(:id).map(&:to_s)
  end

  def vrp_filter_afl_mapping_scope(scope, id_column, name_column, id_value, name_value)
    id_values = vrp_dashboard_location_values(id_value).map { |value| normalize_dashboard_text(value) }.reject(&:blank?).uniq
    label_values = vrp_dashboard_location_values(name_value).map { |value| normalize_dashboard_text(value) }.reject(&:blank?).uniq
    return scope.none if id_values.blank? && label_values.blank?

    conditions = []
    bind_values = {}

    if id_values.any?
      conditions << "LOWER(BTRIM(COALESCE(#{Afl.connection.quote_column_name(id_column)}::text, ''))) IN (:ids)"
      bind_values[:ids] = id_values
    end

    if label_values.any?
      conditions << "LOWER(BTRIM(COALESCE(#{Afl.connection.quote_column_name(name_column)}, ''))) IN (:labels)"
      bind_values[:labels] = label_values
    end

    scope.where(conditions.join(" OR "), bind_values)
  end

  def vrp_dashboard_location_values(value)
    Array(value).flat_map do |item|
      text = item.to_s.strip
      next [] if text.blank?

      parsed = begin
        JSON.parse(text) if text.start_with?("[")
      rescue JSON::ParserError
        nil
      end

      parsed.is_a?(Array) ? parsed : text.split(",")
    end.map { |item| item.to_s.strip }.reject(&:blank?)
  end

  def vrp_targeted_farmer_ids(targets)
    targets.flat_map { |target| target.respond_to?(:afl_ids) ? Array(target.afl_ids).map(&:to_s) : [] }.reject(&:blank?).uniq
  end

  def vrp_dashboard_target_progress_rows(targets, bills)
    activity_settings = jeevika_jankar_main_activity_settings
    sub_activity_settings = jeevika_jankar_sub_activity_settings(activity_settings)
    other_target_achievement_index = approved_other_target_achievement_index
    group_key_counts = dashboard_target_mapping_group_key_counts(targets)
    batch_keys = dashboard_target_batch_keys(targets)

    raw_rows = Array(targets).map do |target|
      assigned_farmer_ids = target_farmer_ids(target)
      completed_farmer_ids = vrp_dashboard_completed_farmer_ids_for_target(target)
      # Only narrow to the mapped list when there is one. assigned_farmer_ids is
      # left untouched because the target quantity is derived from it -- filling
      # it in here shrank the target to the number of farmers trained.
      completed_farmer_ids &= assigned_farmer_ids if assigned_farmer_ids.any?
      activity_setting = jeevika_jankar_activity_setting_for(target, activity_settings, sub_activity_settings)
      training_completion = activity_setting.blank? || training_main_activity_type?(activity_setting[:main_activity_type])
      completion_uses_farmer_ids = activity_setting.blank? || training_main_activity_type?(activity_setting[:main_activity_type]) || completed_farmer_ids.any?
      target_quantity = target.target_quantity.to_f
      effective_target = assigned_farmer_ids.any? ? assigned_farmer_ids.size.to_f : target_quantity
      completed = if training_completion && assigned_farmer_ids.any?
        completed_farmer_ids.size.to_f
      else
        vrp_target_completed_quantity(
          target,
          bills,
          activity_settings: activity_settings,
          sub_activity_settings: sub_activity_settings,
          other_target_achievement_index: other_target_achievement_index,
          other_target_achievement_index_complete: true
        )
      end
      training_records = []
      if training_completion
        training_records = dashboard_training_candidates_for_target(target)
          .select { |record| training_record_matches_dashboard_target?(record, target, []) }
        training_completion_count = training_achievement_for_records(training_records)
        completed = training_completion_count if training_records.any?
      end
      other_achievement = if training_completion
        0.0
      else
        indexed_achievement = other_target_achievement_index.dig(target.id.to_s, :achievement)
        indexed_achievement.nil? ? completed.to_f : indexed_achievement.to_f
      end
      full_training_achievement = training_completion ? completed.to_f : other_achievement
      full_achievement = training_completion ? completed.to_f : other_achievement
      completed = [completed.to_f, effective_target].min
      pending = [effective_target - completed, 0].max
      if @jeevika_bill_totals_progress_only
        next {
          month: target.month_name, completion_date_sort: target.completion_date,
          fco: target.fco_name.presence || target.fco_id, village: target.village_name.presence || target.village_id,
          target_type: vrp_dashboard_target_type_label(activity_setting&.[](:main_activity_type)),
          target_mapping_id: target.id.to_s, target_record: target,
          assigned_farmer_ids: assigned_farmer_ids, completed_farmer_ids: completed_farmer_ids,
          training_completion: training_completion, completion_uses_farmer_ids: completion_uses_farmer_ids,
          training_records: training_records,
          target: effective_target, completed: full_achievement,
          full_training_achievement: full_training_achievement
        }
      end
      week_targets = target.respond_to?(:weekly_target_values) ? target.weekly_target_values : [0, 0, 0, 0]
      weekly_completed_farmer_ids = training_weekly_achievement_farmer_ids(target, assigned_farmer_ids)

      {
        month: target.month_name,
        completion_date: target.completion_date&.strftime("%d-%m-%Y") || "-",
        completion_date_sort: target.completion_date,
        fco: target.fco_name.presence || target.fco_id,
        ics: target.ics_name.presence || target.ics_id,
        village: target.village_name.presence || target.village_id,
        target_type: vrp_dashboard_target_type_label(activity_setting&.[](:main_activity_type)),
        farmers: assigned_farmer_ids.any? ? assigned_farmer_ids.size : target.farmer_count,
        main_activity: target.main_activity_name == "__common__" ? "All Activities" : target.main_activity_name,
        activity: target.activity_name == "__common__" ? "All Activities" : target.activity_name,
        target_mapping_id: target.id.to_s,
        target_record: target,
        assigned_farmer_ids: assigned_farmer_ids,
        completed_farmer_ids: completed_farmer_ids,
        training_records: training_records,
        weekly_completed_farmer_ids: weekly_completed_farmer_ids,
        training_completion: training_completion,
        completion_uses_farmer_ids: completion_uses_farmer_ids,
        target: effective_target,
        week_1: week_targets[0],
        week_2: week_targets[1],
        week_3: week_targets[2],
        week_4: week_targets[3],
        week_1_achieved: Array(weekly_completed_farmer_ids[0]).size,
        week_2_achieved: Array(weekly_completed_farmer_ids[1]).size,
        week_3_achieved: Array(weekly_completed_farmer_ids[2]).size,
        week_4_achieved: Array(weekly_completed_farmer_ids[3]).size,
        opg_training: target.opg_training_target,
        general_training: target.week_wise_opg_target,
        input_demo_inm: target.input_demo_inm_target,
        input_demo_pm: target.input_demo_pm_target,
        ffs: target.ffs_target,
        completed: completed,
        full_training_achievement: full_achievement,
        pending: pending,
        progress: percentage(completed, effective_target)
      }
    end

    raw_rows.group_by do |row|
      record = row[:target_record]
      next row[:target_mapping_id] if record.blank?

      # Sub activities picked in one submission are saved as one record each, so
      # the progress table shows that submission back as a single assigned target.
      batch_keys[record.id] || dashboard_target_assignment_key(record, group_key_counts)
    end.values.map do |rows|
      first = rows.first
      unless @jeevika_bill_totals_progress_only
        main_activities = rows.map { |row| row[:main_activity].to_s.strip }.reject(&:blank?).uniq
        sub_activities = rows.map { |row| row[:activity].to_s.strip }.reject(&:blank?).uniq
      end
      effective_target = first[:target].to_f
      assigned_farmer_ids = rows.flat_map { |row| Array(row[:assigned_farmer_ids]).map(&:to_s) }.reject(&:blank?).uniq
      unless @jeevika_bill_totals_progress_only
        weekly_completed_farmer_ids = 4.times.map do |index|
          unique_training_farmer_ids(rows.flat_map { |row| Array(row[:weekly_completed_farmer_ids])[index] || [] }) & assigned_farmer_ids
        end
      end
      training_completion_rows = rows.select { |row| row[:training_completion] }
      farmer_completion_rows = training_completion_rows.presence || rows.select { |row| row[:completion_uses_farmer_ids] }
      completed_farmer_ids = unique_training_farmer_ids(
        farmer_completion_rows.flat_map { |row| Array(row[:completed_farmer_ids]) }
      ) & assigned_farmer_ids
      training_targets = training_completion_rows.filter_map { |row| row[:target_record] }
      training_records = training_completion_rows.flat_map { |row| Array(row[:training_records]) }.uniq(&:id)
      training_form_farmer_ids = unique_training_farmer_ids(training_records.flat_map { |record| training_record_selected_farmer_ids(record) })
      training_form_total = if @jeevika_bill_progress_date_rows
        training_records.sum { |training| training_form_achievement_count(training) }
      else
        training_achievement_for_records(training_records)
      end
      has_training_records = training_targets.any? && training_records.any?
      completed_farmer_ids = training_form_farmer_ids & assigned_farmer_ids if has_training_records
      training_form_completed_total = training_form_total
      completed_total = if has_training_records
        training_form_total
      elsif assigned_farmer_ids.any? && farmer_completion_rows.any?
        completed_farmer_ids.size.to_f
      else
        # Combined activity rows represent one mapped target. Without farmer IDs,
        # use the greatest achieved value instead of multiplying it per activity.
        rows.map { |row| row[:completed].to_f }.max.to_f
      end
      completed_total = [completed_total, effective_target].min unless has_training_records
      if @jeevika_bill_totals_progress_only
        # Bill totals need the submitted training participant count even when
        # it exceeds the mapped target roll; dashboard progress remains capped.
        bill_completed_total = if has_training_records
          training_form_completed_total
        else
          completed_total
        end
        next first.merge(completed: bill_completed_total, assigned_farmer_ids: assigned_farmer_ids,
          target_mapping_ids: rows.map { |row| row[:target_mapping_id].to_s }.uniq,
          completed_farmer_ids: completed_farmer_ids)
      end

      full_training_achievement = if has_training_records
        training_form_completed_total
      else
        # These rows share one assigned quantity. Use the same grouping rule as
        # completed_total above so summary cards do not multiply achievement
        # while the progress row still shows a single target.
        rows.map { |row| row[:full_training_achievement].to_f }.max.to_f
      end

      first.merge(
        main_activity: main_activities.join("\n"),
        activity: sub_activities.join("\n"),
        main_activities: main_activities,
        sub_activities: sub_activities,
        target_mapping_ids: rows.map { |row| row[:target_mapping_id].to_s }.reject(&:blank?).uniq,
        assigned_farmer_ids: assigned_farmer_ids,
        completed_farmer_ids: completed_farmer_ids,
        week_1: rows.map { |row| row[:week_1].to_f }.max,
        week_2: rows.map { |row| row[:week_2].to_f }.max,
        week_3: rows.map { |row| row[:week_3].to_f }.max,
        week_4: rows.map { |row| row[:week_4].to_f }.max,
        week_1_achieved: weekly_completed_farmer_ids[0].size,
        week_2_achieved: weekly_completed_farmer_ids[1].size,
        week_3_achieved: weekly_completed_farmer_ids[2].size,
        week_4_achieved: weekly_completed_farmer_ids[3].size,
        opg_training: rows.map { |row| row[:opg_training].to_f }.max,
        general_training: rows.map { |row| row[:general_training].to_f }.max,
        input_demo_inm: rows.map { |row| row[:input_demo_inm].to_f }.max,
        input_demo_pm: rows.map { |row| row[:input_demo_pm].to_f }.max,
        ffs: rows.map { |row| row[:ffs].to_f }.max,
        completed: training_completion_rows.any? ? full_training_achievement : completed_total,
        full_training_achievement: full_training_achievement,
        pending: [effective_target - [completed_total, effective_target].min, 0].max,
        progress: percentage([completed_total, effective_target].min, effective_target)
      )
    end.sort_by do |row|
      [
        dashboard_month_index(row[:month]),
        row[:completion_date_sort] || Date.new(1900, 1, 1),
        row[:fco].to_s,
        row[:village].to_s
      ]
    end
  end

  def vrp_dashboard_target_type_label(value)
    case value.to_s.strip.downcase
    when "other with farmer" then "Other with Farmer"
    when "other" then "Other Target"
    else "Training"
    end
  end

  # Mapped Farmers is a distinct headcount, but target progress is activity-wise.
  # A farmer assigned to two different activities contributes once to each
  # activity target, so these totals must remain additive across dashboard rows.
  def vrp_dashboard_target_totals(rows)
    rows = Array(rows)
    assigned = rows.sum { |row| row[:target].to_f }
    achieved = rows.sum { |row| row[:full_training_achievement].nil? ? row[:completed].to_f : row[:full_training_achievement].to_f }

    # Extra work on one target cannot complete work pending on another target.
    pending = rows.sum do |row|
      completed = row[:full_training_achievement].nil? ? row[:completed].to_f : row[:full_training_achievement].to_f
      [row[:target].to_f - completed, 0].max
    end

    { assigned: assigned, achieved: achieved, pending: pending }
  end

  def vrp_dashboard_farmer_status_totals(rows)
    sets = vrp_dashboard_farmer_status_sets(rows)
    sets.transform_values(&:size)
  end

  def vrp_dashboard_farmer_status_sets(rows)
    farmer_states = Hash.new { |hash, farmer_id| hash[farmer_id] = { complete: 0, pending: 0 } }

    Array(rows).each do |row|
      assigned_ids = Array(row[:assigned_farmer_ids]).map(&:to_s).reject(&:blank?).uniq
      completed_ids = Array(row[:completed_farmer_ids]).map(&:to_s).reject(&:blank?).to_set

      assigned_ids.each do |farmer_id|
        state = farmer_states[farmer_id]
        if completed_ids.include?(farmer_id)
          state[:complete] += 1
        else
          state[:pending] += 1
        end
      end
    end

    {
      mapped: farmer_states.keys,
      pending: farmer_states.filter_map { |farmer_id, state| farmer_id if state[:pending].positive? },
      complete: farmer_states.filter_map { |farmer_id, state| farmer_id if state[:complete].positive? },
      red: farmer_states.filter_map { |farmer_id, state| farmer_id if state[:pending].positive? && state[:complete].zero? },
      green: farmer_states.filter_map { |farmer_id, state| farmer_id if state[:complete].positive? && state[:pending].zero? },
      yellow: farmer_states.filter_map { |farmer_id, state| farmer_id if state[:complete].positive? && state[:pending].positive? }
    }
  end

  def vrp_dashboard_summary_cards(rows, village_count:, main_activity_count:, sub_activity_count:, mapped_village_farmer_count:, assigned_target_total:, achieved_target_total:, pending_target_total:, selected_month:)
    status_sets = vrp_dashboard_farmer_status_sets(rows)
    mapped_farmer_count = status_sets[:mapped].size
    month_params = { training_month: selected_month }.compact_blank

    [
      dashboard_card("Total Mapped Villages", village_count, "Filtered mapped villages", vrp_dashboard_list_path("mapped_villages", month_params)),
      dashboard_card("Mapped Farmer", mapped_village_farmer_count, "AFL farmers in filtered mapped villages", vrp_dashboard_list_path("mapped_village_farmers", month_params)),
      dashboard_card("Targeted Farmers", mapped_farmer_count, "Unique targeted farmers", vrp_dashboard_list_path("mapped_farmers", month_params)),
      dashboard_card("Total Mapped Main Activities", main_activity_count, "Filtered main activities", vrp_dashboard_list_path("main_activities", month_params)),
      dashboard_card("Total Mapped Sub-Activities", sub_activity_count, "Filtered sub-activities", vrp_dashboard_list_path("sub_activities", month_params))
    ]
  end

  def vrp_dashboard_completed_farmer_count(status_sets)
    (Array(status_sets[:green]) + Array(status_sets[:yellow])).uniq.size
  end

  def vrp_dashboard_pending_farmer_count(status_sets)
    (Array(status_sets[:red]) + Array(status_sets[:yellow])).uniq.size
  end

  def vrp_activity_overview_totals(targets, bills: [])
    rows = vrp_dashboard_target_progress_rows(targets, bills)
    farmer_states = Hash.new { |hash, farmer_id| hash[farmer_id] = { complete: 0, pending: 0 } }
    target_map = Array(rows).sum { |row| Array(row[:assigned_farmer_ids]).map(&:to_s).reject(&:blank?).size.nonzero? || row[:target].to_f }
    completed_target_map = Array(rows).sum do |row|
      assigned_ids = Array(row[:assigned_farmer_ids]).map(&:to_s).reject(&:blank?)
      completed_ids = Array(row[:completed_farmer_ids]).map(&:to_s).reject(&:blank?)
      assigned_ids.any? ? completed_ids.size.to_f : row[:completed].to_f
    end

    Array(rows).each do |row|
      assigned_ids = Array(row[:assigned_farmer_ids]).map(&:to_s).reject(&:blank?).uniq
      completed_ids = Array(row[:completed_farmer_ids]).map(&:to_s).reject(&:blank?).uniq.to_set

      assigned_ids.each do |farmer_id|
        state = farmer_states[farmer_id]
        if completed_ids.include?(farmer_id)
          state[:complete] += 1
        else
          state[:pending] += 1
        end
      end
    end

    {
      mapped_farmers: farmer_states.keys.size,
      target_map: target_map,
      pending_farmers: farmer_states.count { |_farmer_id, state| state[:pending].positive? },
      complete_farmers: farmer_states.count { |_farmer_id, state| state[:complete].positive? },
      pending_target_map: [target_map - completed_target_map, 0].max,
      completed_target_map: completed_target_map,
      red_farmers: farmer_states.count { |_farmer_id, state| state[:pending].positive? && state[:complete].zero? },
      green_farmers: farmer_states.count { |_farmer_id, state| state[:complete].positive? && state[:pending].zero? },
      yellow_farmers: farmer_states.count { |_farmer_id, state| state[:complete].positive? && state[:pending].positive? } + farmer_states.count { |_farmer_id, state| state[:pending] > 1 && state[:complete].zero? }
    }
  end

  # A farmer can occur in multiple target rows (for different activities).
  # Keep one state per farmer so the activity overview always reports distinct
  # farmers for both an individual month and the "All" month selection.
  def activity_overview_farmer_totals(target_rows)
    farmer_states = Hash.new { |hash, farmer_id| hash[farmer_id] = { completed: false, pending: false } }
    target_map = 0
    completed_target_map = 0
    pending_target_map = 0
    farmer_key_lookup = training_farmer_status_key_lookup(Array(target_rows).flat_map do |row|
      Array(row[:assigned_farmer_ids]) + Array(row[:completed_farmer_ids])
    end)

    Array(target_rows).each do |row|
      assigned_ids = unique_training_farmer_ids(row[:assigned_farmer_ids])
      completed_ids = unique_training_farmer_ids(row[:completed_farmer_ids])
      assigned_keys = assigned_ids.map { |farmer_id| farmer_key_lookup[farmer_id.to_s] || farmer_id.to_s }.reject(&:blank?).uniq
      completed_keys = completed_ids.map { |farmer_id| farmer_key_lookup[farmer_id.to_s] || farmer_id.to_s }.reject(&:blank?).uniq.to_set

      assigned_keys.each do |farmer_key|
        state = farmer_states[farmer_key]
        if completed_keys.include?(farmer_key)
          state[:completed] = true
          completed_target_map += 1
        else
          state[:pending] = true
          pending_target_map += 1
        end
        target_map += 1
      end
    end

    {
      mapped_farmers: farmer_states.size,
      target_map: target_map,
      pending_target_map: pending_target_map,
      completed_target_map: completed_target_map,
      pending_farmers: farmer_states.count { |_farmer_id, state| state[:pending] },
      complete_farmers: farmer_states.count { |_farmer_id, state| state[:completed] },
      red_farmers: farmer_states.count { |_farmer_id, state| state[:pending] && !state[:completed] },
      green_farmers: farmer_states.count { |_farmer_id, state| state[:completed] && !state[:pending] },
      yellow_farmers: farmer_states.count { |_farmer_id, state| state[:completed] && state[:pending] }
    }
  end

  def training_farmer_status_key_lookup(farmer_ids)
    farmer_ids = Array(farmer_ids).map(&:to_s).reject(&:blank?).uniq
    return {} if farmer_ids.blank?

    tracenet_by_id = model_ready?(:Afl) ? Afl.where(id: farmer_ids).pluck(:id, :tracenet_no).to_h : {}
    farmer_ids.index_with do |farmer_id|
      tracenet = tracenet_by_id[farmer_id.to_i].presence || tracenet_by_id[farmer_id].presence
      normalized_tracenet = dashboard_text_value(tracenet)
      normalized_tracenet.present? && normalized_tracenet.casecmp("NULL") != 0 ? "tracenet:#{normalized_tracenet}" : "afl:#{farmer_id}"
    end
  end

  def activity_overview_afl_master_count(targets)
    return 0 unless model_ready?(:Afl)

    targets = Array(targets)
    return Afl.distinct.count(:id) if targets.blank?

    fco_ids = targets.filter_map { |target| target.fco_id.to_s.strip.presence }.uniq
    fco_names = targets.filter_map { |target| target.fco_name.to_s.strip.presence }.uniq
    ics_ids = targets.filter_map { |target| target.ics_id.to_s.strip.presence }.uniq
    ics_names = targets.filter_map { |target| target.ics_name.to_s.strip.presence }.uniq
    village_ids = targets.filter_map { |target| target.village_id.to_s.strip.presence }.uniq
    village_names = targets.filter_map { |target| target.village_name.to_s.strip.presence }.uniq

    scope = Afl.all
    scope = vrp_filter_afl_mapping_scope(scope, :fco_id, :fco, fco_ids, fco_names) if fco_ids.any? || fco_names.any?
    scope = vrp_filter_afl_mapping_scope(scope, :ics_id, :ics_name, ics_ids, ics_names) if ics_ids.any? || ics_names.any?
    scope = vrp_filter_afl_mapping_scope(scope, :village_id, :village_name, village_ids, village_names) if village_ids.any? || village_names.any?
    scope.distinct.count(:id)
  end

  def activity_overview_farmer_path_params(status:)
    {
      status: status,
      training_month: @activity_overview_selected_month.presence,
      training_fcoc: @activity_overview_fcoc_filter_value.presence
    }.compact_blank
  end

  def dashboard_training_form_total_farmer_count(targets, assigned_farmer_ids)
    assigned_farmer_ids = Array(assigned_farmer_ids).map(&:to_s).reject(&:blank?).uniq
    records = dashboard_training_form_records(targets, assigned_farmer_ids)
    completed_farmer_ids = dashboard_training_form_completed_farmer_ids(targets, assigned_farmer_ids)
    return completed_farmer_ids.size.to_f if completed_farmer_ids.any?

    # Legacy forms may have only the saved total and no farmer-id array. Each
    # training event contributes its own total, so separate submissions add up.
    # Deduplicating by record first keeps a combined activity form -- one event
    # listed once per activity/topic -- from being counted more than once.
    records.uniq(&:id).sum { |record| dashboard_numeric(record.data["total_farmer_count"]) }.to_f
  end

  def dashboard_training_form_completed_farmer_ids(targets, assigned_farmer_ids)
    assigned_farmer_ids = Array(assigned_farmer_ids).map(&:to_s).reject(&:blank?).uniq
    completed_ids = dashboard_training_form_all_completed_farmer_ids(targets)
    completed_ids & assigned_farmer_ids
  end

  def dashboard_training_form_all_completed_farmer_ids(targets)
    targets = Array(targets)
    return [] if targets.blank?

    month_name = normalize_dashboard_text(targets.first.month_name)
    vrp_id = targets.first.vrp_id.to_s
    target_ids = targets.map { |target| target.id.to_s }.reject(&:blank?).sort
    @dashboard_training_form_farmer_ids_by_scope ||= {}
    cache_key = [month_name, vrp_id, target_ids]
    @dashboard_training_form_farmer_ids_by_scope[cache_key] ||= dashboard_training_form_records_for_targets(targets)
      .flat_map { |record| training_record_selected_farmer_ids(record) }
      .uniq
  end

  def dashboard_training_form_records(targets, assigned_farmer_ids)
    targets = Array(targets)
    assigned_farmer_ids = Array(assigned_farmer_ids).map(&:to_s).reject(&:blank?).uniq
    return [] if targets.blank?

    month_name = targets.first.month_name
    vrp = targets.first.vrp
    @dashboard_training_form_records_by_scope ||= {}
    cache_key = [normalize_dashboard_text(month_name), targets.first.vrp_id.to_s, assigned_farmer_ids.sort.join(",")]
    return @dashboard_training_form_records_by_scope[cache_key] if @dashboard_training_form_records_by_scope.key?(cache_key)

    candidates = if assigned_farmer_ids.blank?
      dashboard_training_candidates_for_target(targets.first)
    else
      dashboard_training_form_records_for_month(month_name, farmer_ids: assigned_farmer_ids)
    end
    @dashboard_training_form_records_by_scope[cache_key] ||= candidates
      .select do |record|
        # With no assigned farmer list there is nothing to intersect against, so
        # the month/VRP scope alone decides. Intersecting an empty list here hid
        # every training from targets that were mapped without farmers.
        farmer_scope_ok = assigned_farmer_ids.blank? ||
          (training_record_selected_farmer_ids(record) & assigned_farmer_ids).any?

        farmer_scope_ok && training_record_vrp_scope_matches?(record, vrp)
      end
      .uniq(&:id)
  end

  def dashboard_training_form_records_for_targets(targets)
    targets = Array(targets)
    return [] if targets.blank?

    targets.group_by { |target| normalize_dashboard_text(target.month_name) }.flat_map do |_month, month_targets|
      farmer_ids = month_targets.flat_map { |target| target_farmer_ids(target) }.map(&:to_s).reject(&:blank?).uniq
      candidate_records = dashboard_training_form_records_for_month(month_targets.first.month_name, farmer_ids: farmer_ids)
      month_targets.flat_map do |target|
        assigned_ids = target_farmer_ids(target)
        candidate_records.select { |record| training_record_matches_dashboard_target?(record, target, assigned_ids) }
      end
    end.uniq(&:id)
  end

  def dashboard_training_form_records_for_month(month_name, farmer_ids: nil)
    month = normalize_dashboard_text(month_name)
    farmer_ids = Array(farmer_ids).map(&:to_s).reject(&:blank?).uniq
    records = dashboard_training_form_records_by_month(month)
    return records if farmer_ids.blank?

    record_ids = farmer_ids.flat_map { |farmer_id| dashboard_training_form_record_ids_by_farmer_for_month(month)[farmer_id] }.compact.uniq
    return [] if record_ids.blank?

    @dashboard_training_form_records_index_by_month ||= {}
    records_by_id = @dashboard_training_form_records_index_by_month[month] ||= records.index_by(&:id)
    record_ids.filter_map { |record_id| records_by_id[record_id] }
  end

  # Index positions, rather than record IDs, to preserve the source order and
  # duplicate rows. Blank owner metadata retains the original match-all fallback.
  # This cache is request-local; final target/assignment checks remain unchanged.
  def dashboard_training_candidates_for_target(target)
    records = dashboard_training_form_records_for_month(target.month_name)
    return records unless target.vrp

    @dashboard_training_owner_indexes ||= {}.compare_by_identity
    index = @dashboard_training_owner_indexes[records] ||= begin
      positions = Hash.new { |hash, key| hash[key] = [] }
      blank = []
      records.each_with_index do |record, position|
        values = training_record_owner_values(record)
        if values.empty?
          blank << position
        else
          values.uniq.each { |value| positions[value] << position }
        end
      end
      { positions: positions, blank: blank }
    end
    # Multiple activities for one JJ reuse the same owner/month candidates.
    # Cache by the complete normalized identity, so a changed name/mobile does
    # not reuse the old owner's selection. Return a fresh outer array as before.
    owner_values = training_vrp_owner_values(target.vrp)
    cache = index[:candidates] ||= {}
    return cache[owner_values].dup if cache.key?(owner_values)

    positions = index[:blank] + owner_values.flat_map { |value| index[:positions].fetch(value, []) }
    candidates = positions.uniq.sort.map { |position| records[position] }
    # Legacy blank-owner rows can match every JJ. Bound retained references as
    # well as identities so a large archive cannot multiply request memory.
    if candidates.size <= 100_000
      if cache.size >= 1024 || index[:candidate_references].to_i + candidates.size > 100_000
        cache.clear
        index[:candidate_references] = 0
      end
      cache[owner_values] = candidates
      index[:candidate_references] = index[:candidate_references].to_i + candidates.size
    end
    candidates.dup
  end

  def training_achievement_for_records(records)
    records = Array(records).uniq(&:id)
    records.sum { |record| training_form_achievement_count(record) }
  end

  def dashboard_training_form_records_by_month(month)
    @dashboard_training_form_records_by_month ||= {}
    return @dashboard_training_form_records_by_month[month] if @dashboard_training_form_records_by_month.key?(month)

    scope = active_module_records_scope("training-form").order(created_at: :desc)
    scope = scope.where("LOWER(BTRIM(data::jsonb ->> 'month')) = ?", month) if month.present?
    # Reject blocked revisions before decoding full photos/participant data.
    # Keep the original Ruby status semantics for the surviving records.
    @unapproved_training_record_ids ||= TrainingEditApproval.unapproved_record_ids.to_set
    countable_scope = ModuleRecordReadQuery.training_progress_records(
      ModuleRecordReadQuery.without_unapproved_training_records(scope, @unapproved_training_record_ids)
    )
    records = countable_scope
      .select { |record| training_record_status_countable?(record) }
    preload_training_target_mappings_for_records!(records)
    @dashboard_training_form_records_by_month[month] = records
  end

  def dashboard_training_form_record_ids_by_farmer_for_month(month)
    @dashboard_training_form_record_ids_by_farmer_by_month ||= {}
    @dashboard_training_form_record_ids_by_farmer_by_month[month] ||= dashboard_training_form_records_by_month(month)
      .each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |record, index|
        training_record_selected_farmer_ids(record).each { |farmer_id| index[farmer_id] << record.id }
      end
  end

  def vrp_dashboard_detail_uses_progress?(list_type)
    !%w[target_farmers mapped_farmers mapped_village_farmers ics_mapped_farmers mapped_villages].include?(list_type.to_s)
  end

  def vrp_dashboard_detail_payload(list_type, vrp, mappings, targets, bills, filters = {})
    key = list_type.to_s.presence || "assigned_target"
    # Mapping/location lists do not display achievement calculations. The
    # target-farmers branch computes only its selected target below.
    target_rows = vrp_dashboard_detail_uses_progress?(key) ? vrp_dashboard_target_progress_rows(targets, bills) : []
    farmer_status_sets = vrp_dashboard_farmer_status_sets(target_rows) if %w[complete_farmers red_farmers green_farmers yellow_farmers].include?(key)

    case key
    when "target_farmers"
      vrp_dashboard_target_farmer_payload(targets, filters)
    when "mapped_farmers"
      rows = vrp_dashboard_mapped_farmer_rows(mappings, targets, include_mapping_fallback: filters[:training_month].blank?)
      dashboard_detail_payload(key, "Mapped Farmers", "Unique farmers linked to your target rows.", rows.size, vrp_dashboard_farmer_list_headers, rows)
    when "mapped_village_farmers"
      rows = vrp_dashboard_afl_farmer_rows_for_target_villages(targets)
      dashboard_detail_payload(key, "Mapped Farmer", "AFL farmers available in filtered mapped villages.", rows.size, vrp_dashboard_farmer_list_headers, rows)
    when "ics_mapped_farmers"
      rows = vrp_dashboard_mapped_farmer_rows(mappings, [], include_mapping_fallback: true)
      dashboard_detail_payload(key, "AFL", "Distinct farmers mapped to you through ICS.", rows.size, ["Farmer", "Father Name", "Mobile", "TraceNet No", "ICS", "Village", "Status"], rows)
    when "pending_farmers"
      rows = vrp_dashboard_pending_farmer_rows(target_rows)
      dashboard_detail_payload(key, "Pending Farmers", "Pending mapped farmers for the selected month.", rows.size, vrp_target_farmer_headers, rows)
    when "complete_farmers", "red_farmers", "green_farmers", "yellow_farmers"
      status_key = key.delete_suffix("_farmers").to_sym
      farmer_ids = farmer_status_sets.fetch(status_key, [])
      rows = vrp_dashboard_mapped_farmer_rows(mappings, targets, include_mapping_fallback: false, farmer_ids: farmer_ids)
      title = key.titleize
      dashboard_detail_payload(key, title, "Distinct #{title.downcase} for the selected month.", rows.size, vrp_dashboard_farmer_list_headers, rows)
    when "mapped_villages"
      village_rows = vrp_dashboard_village_rows(vrp, mappings, targets)
      rows = village_rows.map do |row|
        [row[:fco], row[:village], dashboard_quantity(row[:farmers]), dashboard_quantity(row[:targets]), dashboard_quantity(row[:target_quantity])]
      end
      dashboard_detail_payload(key, "Mapped Villages", "Villages assigned for field work.", rows.size, ["FCO", "Village", "Mapped Farmers", "Targets", "Target Quantity"], rows)
    when "main_activities"
      rows = vrp_dashboard_grouped_target_rows(target_rows, :main_activity)
      dashboard_detail_payload(key, "Main Activities", "Main activities mapped to your targets.", rows.size, ["Main Activity", "Targets", "Target", "Completed", "Pending", "Progress"], rows)
    when "sub_activities"
      rows = vrp_dashboard_grouped_target_rows(target_rows, :activity)
      dashboard_detail_payload(key, "Sub Activities", "Sub activities mapped to your targets.", rows.size, ["Main Activity", "Sub Activity", "Targets", "Target", "Completed", "Pending", "Progress"], rows)
    when "assigned_farmers"
      farmer_ids = target_rows.flat_map { |row| Array(row[:assigned_farmer_ids]).map(&:to_s) }.reject(&:blank?).uniq
      rows = vrp_dashboard_mapped_farmer_rows(mappings, targets, include_mapping_fallback: false, farmer_ids: farmer_ids)
      dashboard_detail_payload(key, "Assigned Farmer", "Farmers assigned to your targets.", rows.size, vrp_dashboard_farmer_list_headers, rows)
    when "achieved_target"
      total = vrp_dashboard_target_totals(target_rows)[:achieved]
      rows = target_rows.select { |row| row[:completed].to_f.positive? }
      dashboard_detail_payload(key, "Achieved Target", "Target completed so far.", dashboard_quantity(total), vrp_target_detail_headers, vrp_target_detail_rows(rows, farmer_scope: "completed"))
    when "pending_target"
      total = vrp_dashboard_target_totals(target_rows)[:pending]
      rows = target_rows.select { |row| row[:pending].to_f.positive? }
      dashboard_detail_payload(key, "Pending Target", "Target left to complete.", dashboard_quantity(total), vrp_target_detail_headers, vrp_target_detail_rows(rows, farmer_scope: "pending"))
    else
      rows = target_rows
      dashboard_detail_payload("assigned_target", "Assigned Target", "Total target quantity assigned to you.", dashboard_quantity(vrp_dashboard_target_totals(rows)[:assigned]), vrp_target_detail_headers, vrp_target_detail_rows(rows, farmer_scope: "assigned"))
    end
  end

  def dashboard_detail_payload(key, title, caption, total, headers, rows)
    {
      key: key,
      title: title,
      caption: caption,
      total: total,
      headers: headers,
      rows: rows
    }
  end

  def vrp_dashboard_farmer_list_headers
    ["ICS", "Village", "Farmer", "Father Name", "TraceNet No"]
  end

  def vrp_dashboard_mapped_farmer_rows(mappings, targets, include_mapping_fallback: true, farmer_ids: nil)
    farmer_ids = Array(farmer_ids).map(&:to_s).reject(&:blank?).uniq if farmer_ids
    farmer_ids ||= vrp_targeted_farmer_ids(targets)
    if farmer_ids.blank? && include_mapping_fallback
      farmer_ids = mappings.flat_map { |mapping| Array(mapping.afl_ids).map(&:to_s) }.reject(&:blank?).uniq
    end
    farmers_by_id = model_ready?(:Afl) && farmer_ids.any? ? Afl.where(id: farmer_ids).index_by { |farmer| farmer.id.to_s } : {}

    farmer_ids.filter_map do |farmer_id|
      farmer = farmers_by_id[farmer_id.to_s]
      next unless farmer

      [
        dashboard_text_value(farmer.ics_name).presence || dashboard_text_value(farmer.ics_id).presence || "-",
        dashboard_text_value(farmer.village_name).presence || dashboard_text_value(farmer.village_id).presence || "-",
        dashboard_text_value(farmer.farmer_name).presence || "-",
        dashboard_text_value(farmer.father_name).presence || "-",
        dashboard_text_value(farmer.tracenet_no).presence || "-"
      ]
    end
  end

  def vrp_dashboard_afl_farmer_rows_for_target_villages(targets)
    return [] unless model_ready?(:Afl)

    targets = Array(targets)
    return [] if targets.blank?

    village_ids = targets.filter_map { |target| target.village_id.to_s.strip.presence }.uniq
    village_names = targets.filter_map { |target| target.village_name.to_s.strip.presence }.uniq
    return [] if village_ids.blank? && village_names.blank?

    scope = vrp_filter_afl_mapping_scope(Afl.all, :village_id, :village_name, village_ids, village_names)

    seen_keys = Set.new
    scope.order(:village_name, :farmer_name, :id).filter_map do |farmer|
      tracenet = dashboard_text_value(farmer.tracenet_no)
      key = tracenet.present? && tracenet.casecmp("NULL") != 0 ? "tracenet:#{tracenet.downcase}" : "afl:#{farmer.id}"
      next if seen_keys.include?(key)

      seen_keys << key
      [
        dashboard_text_value(farmer.ics_name).presence || dashboard_text_value(farmer.ics_id).presence || "-",
        dashboard_text_value(farmer.village_name).presence || dashboard_text_value(farmer.village_id).presence || "-",
        dashboard_text_value(farmer.farmer_name).presence || "Farmer ##{farmer.id}",
        dashboard_text_value(farmer.father_name).presence || "-",
        tracenet.presence || "-"
      ]
    end
  end

  def vrp_dashboard_target_farmer_payload(targets, filters)
    requested_ids = filters[:target_ids].to_s.split(",").map(&:strip).reject(&:blank?)
    requested_ids = [filters[:target_id].to_s] if requested_ids.blank? && filters[:target_id].present?
    selected_targets = Array(targets).select { |row| requested_ids.include?(row.id.to_s) }
    target = selected_targets.first
    scope = filters[:farmer_scope].presence_in(%w[assigned completed pending]) || "assigned"
    return dashboard_detail_payload("target_farmers", "Target Farmers", "Target record not found.", 0, vrp_target_farmer_headers, []) unless target

    assigned_ids = selected_targets.flat_map { |row| target_farmer_ids(row) }.map(&:to_s).reject(&:blank?).uniq
    training_mapping_farmer_ids = vrp_target_farmer_ids_from_training_mappings(selected_targets)
    assigned_ids = training_mapping_farmer_ids if assigned_ids.blank? && training_mapping_farmer_ids.any?
    activity_settings = jeevika_jankar_main_activity_settings
    sub_activity_settings = jeevika_jankar_sub_activity_settings(activity_settings)
    training_targets = selected_targets.select do |row|
      setting = jeevika_jankar_activity_setting_for(row, activity_settings, sub_activity_settings)
      setting.blank? || training_main_activity_type?(setting[:main_activity_type])
    end
    completed_ids = if training_targets.any?
      dashboard_training_form_all_completed_farmer_ids(training_targets)
    else
      unique_training_farmer_ids(selected_targets.flat_map { |row| vrp_dashboard_completed_farmer_ids_for_target(row) }) & assigned_ids
    end
    training_mapping_completed_ids = vrp_target_completed_farmer_ids_from_training_mappings(selected_targets)
    completed_ids = training_mapping_completed_ids & assigned_ids if completed_ids.blank? && training_mapping_completed_ids.any?
    pending_ids = assigned_ids - completed_ids
    farmer_ids = case scope
    when "completed" then completed_ids
    when "pending" then pending_ids
    else assigned_ids
    end

    rows = if farmer_ids.any?
      vrp_target_farmer_rows(target, farmer_ids, completed_ids)
    else
      vrp_target_farmer_fallback_rows(selected_targets, scope)
    end
    title = {
      "assigned" => "Assigned Farmers",
      "completed" => "Completed Farmers",
      "pending" => "Pending Farmers"
    }[scope]
    caption = [
      target.month_name,
      target.village_name.presence || target.village_id,
      selected_targets.map(&:main_activity_name).compact_blank.uniq.join(", "),
      selected_targets.map(&:activity_name).compact_blank.uniq.join(", ")
    ].compact_blank.join(" | ")

    dashboard_detail_payload("target_farmers", title, caption, rows.size, vrp_target_farmer_headers, rows)
  end

  def vrp_dashboard_pending_farmer_rows(target_rows)
    Array(target_rows).flat_map do |row|
      target = row[:target_record]
      completed_ids = Array(row[:completed_farmer_ids]).map(&:to_s).reject(&:blank?).uniq
      pending_ids = Array(row[:assigned_farmer_ids]).map(&:to_s).reject(&:blank?).uniq - completed_ids
      next [] if pending_ids.blank?

      target ? vrp_target_farmer_rows(target, pending_ids, completed_ids) : []
    end
  end

  def vrp_target_farmer_fallback_rows(_targets, _scope, fallback_count: nil)
    []
  end

  def vrp_target_farmer_ids_from_training_mappings(targets)
    vrp_target_training_mappings(targets)
      .flat_map { |mapping| Array(mapping[:farmers]).filter_map { |farmer| farmer[:id].presence } }
      .map(&:to_s)
      .reject(&:blank?)
      .uniq
  end

  def vrp_target_completed_farmer_ids_from_training_mappings(targets)
    vrp_target_training_mappings(targets)
      .flat_map { |mapping| Array(mapping[:completed_farmer_ids]) }
      .map(&:to_s)
      .reject(&:blank?)
      .uniq
  end

  def vrp_target_training_mappings(targets)
    targets = Array(targets)
    return [] if targets.blank?

    target_ids = targets.map { |target| target.id.to_s }.reject(&:blank?).uniq
    mappings = training_target_mappings.select { |mapping| target_ids.include?(mapping[:target_mapping_id].to_s) }
    return mappings if mappings.any?

    targets.flat_map do |target|
      training_target_mappings.select do |mapping|
        normalize_dashboard_text(mapping[:month]) == normalize_dashboard_text(target.month_name) &&
          normalize_dashboard_text(mapping[:ics]) == normalize_dashboard_text(target.ics_name.presence || target.ics_id) &&
          normalize_dashboard_text(mapping[:village]) == normalize_dashboard_text(target.village_name.presence || target.village_id) &&
          dashboard_training_activity_text_matches?(mapping[:main_activity], normalize_dashboard_text(target.main_activity_name)) &&
          dashboard_training_activity_text_matches?(mapping[:sub_activity], normalize_dashboard_text(target.activity_name))
      end
    end.uniq { |mapping| mapping[:target_mapping_id].to_s }
  end

  def vrp_dashboard_completed_farmer_ids_for_target(target)
    farmer_ids = target_farmer_ids(target)
    (
      completed_training_farmer_ids_for(target, farmer_ids) +
      approved_other_target_completed_farmer_ids_for(target.id)
    ).map(&:to_s).reject(&:blank?).uniq
  end

  def approved_other_target_completed_farmer_ids_for(target_mapping_id)
    return [] unless model_ready?(:ModuleEntry)

    approved_other_target_completed_farmer_ids_by_target[target_mapping_id.to_s] || []
  end

  def other_target_progress_records_scope
    keys = OTHER_TARGET_PROGRESS_DATA_KEYS.map { |key| ModuleEntry.connection.quote(key) }.join(", ")
    ModuleMirror.read_scope(OTHER_TARGET_MODULE_SLUGS)
      .select(:id, :module_slug, :created_at, :updated_at)
      .select(<<~SQL.squish).readonly
        (SELECT COALESCE(jsonb_object_agg(field.key, field.value), '{}'::jsonb)
         FROM jsonb_each(#{jsonb_object_or_empty("module_entries.data")}) AS field(key, value)
         WHERE field.key IN (#{keys}))::text AS data
      SQL
  end

  def approved_other_target_completed_farmer_ids_by_target
    return @approved_other_target_completed_farmer_ids_by_target if defined?(@approved_other_target_completed_farmer_ids_by_target)

    @approved_other_target_completed_farmer_ids_by_target = Hash.new { |hash, key| hash[key] = [] }
    return @approved_other_target_completed_farmer_ids_by_target unless model_ready?(:ModuleEntry)

    records = other_target_calculation_candidates(other_target_records_for_calculation(created_at: :asc))
      .select { |record| approved_other_target_record?(record) }

    index_other_target_records_by_target(records, @approved_other_target_completed_farmer_ids_by_target)
  end

  def index_other_target_records_by_target(records, result, target_ids: nil)
    allowed_ids = Array(target_ids).map(&:to_s).reject(&:blank?)

    Array(records).each do |record|
      matched_target_ids = other_target_record_target_mapping_ids(record)
      matched_target_ids &= allowed_ids if allowed_ids.present?
      next if matched_target_ids.blank?

      farmer_ids = Array(record.data["selected_farmer_ids"]).map(&:to_s).reject(&:blank?)
      matched_target_ids.each { |target_mapping_id| result[target_mapping_id] |= farmer_ids }
    end

    result
  end

  def vrp_target_farmer_headers
    ["ICS", "Village", "Farmer", "Father Name", "TraceNet No", "Target Month", "Main Activity", "Sub Activity"]
  end

  def vrp_target_farmer_rows(target, farmer_ids, completed_ids)
    farmers_by_id = model_ready?(:Afl) && farmer_ids.any? ? Afl.where(id: farmer_ids).index_by { |farmer| farmer.id.to_s } : {}

    Array(farmer_ids).filter_map do |farmer_id|
      farmer = farmers_by_id[farmer_id.to_s]
      next unless farmer

      completed = completed_ids.include?(farmer_id.to_s)
      [
        dashboard_text_value(farmer.ics_name).presence || dashboard_text_value(farmer.ics_id).presence || dashboard_text_value(target.ics_name).presence || dashboard_text_value(target.ics_id).presence || "-",
        dashboard_text_value(farmer.village_name).presence || dashboard_text_value(farmer.village_id).presence || dashboard_text_value(target.village_name).presence || dashboard_text_value(target.village_id).presence || "-",
        dashboard_text_value(farmer.farmer_name).presence || "-",
        dashboard_text_value(farmer.father_name).presence || "-",
        dashboard_text_value(farmer.tracenet_no).presence || "-",
        dashboard_text_value(target.month_name).presence || "-",
        dashboard_text_value(target.main_activity_name).presence || "-",
        dashboard_text_value(target.activity_name).presence || "-"
      ]
    end
  end

  def vrp_dashboard_grouped_target_rows(target_rows, group_type)
    grouped = Array(target_rows).group_by do |row|
      if group_type == :activity
        [normalize_dashboard_text(row[:main_activity]), normalize_dashboard_text(row[:activity])]
      else
        normalize_dashboard_text(row[:main_activity])
      end
    end

    grouped.values.map do |rows|
      target_total = rows.sum { |row| row[:target].to_f }
      completed_total = rows.sum { |row| row[:full_training_achievement].nil? ? row[:completed].to_f : row[:full_training_achievement].to_f }
      pending_total = rows.sum { |row| row[:pending].to_f }

      if group_type == :activity
        [
          rows.first[:main_activity].presence || "-",
          rows.first[:activity].presence || "-",
          rows.size,
          dashboard_quantity(target_total),
          dashboard_quantity(completed_total),
          dashboard_quantity(pending_total),
          percentage(rows.sum { |row| row[:completed].to_f }, target_total)
        ]
      else
        [
          rows.first[:main_activity].presence || "-",
          rows.size,
          dashboard_quantity(target_total),
          dashboard_quantity(completed_total),
          dashboard_quantity(pending_total),
          percentage(rows.sum { |row| row[:completed].to_f }, target_total)
        ]
      end
    end.sort_by { |row| row.first.to_s }
  end

  def vrp_target_detail_headers
    ["Month", "Completion Date", "FCO", "ICS", "Village", "Farmers", "Main Activity", "Sub Activity", "Target", "Week 1", "Week 2", "Week 3", "Week 4", "OPG Training", "General Training/Meeting", "Input Demo INM", "Input Demo PM", "FFS", "Completed", "Pending", "Progress", "Farmer List"]
  end

  def vrp_target_detail_rows(rows, farmer_scope:)
    Array(rows).map do |row|
      [
        row[:month].presence || "-",
        row[:completion_date].presence || "-",
        row[:fco].presence || "-",
        row[:ics].presence || "-",
        row[:village].presence || "-",
        dashboard_quantity(row[:farmers]),
        row[:main_activity].presence || "-",
        row[:activity].presence || "-",
        dashboard_quantity(row[:target]),
        dashboard_quantity(row[:week_1]),
        dashboard_quantity(row[:week_2]),
        dashboard_quantity(row[:week_3]),
        dashboard_quantity(row[:week_4]),
        row[:opg_training].present? ? dashboard_quantity(row[:opg_training]) : "-",
        row[:general_training].present? ? dashboard_quantity(row[:general_training]) : "-",
        row[:input_demo_inm].present? ? dashboard_quantity(row[:input_demo_inm]) : "-",
        row[:input_demo_pm].present? ? dashboard_quantity(row[:input_demo_pm]) : "-",
        row[:ffs].present? ? dashboard_quantity(row[:ffs]) : "-",
        dashboard_quantity(row[:full_training_achievement].nil? ? row[:completed] : row[:full_training_achievement]),
        dashboard_quantity(row[:pending]),
        row[:progress],
        {
          label: "View List",
          path: vrp_dashboard_list_path(
            "target_farmers",
            target_id: row[:target_mapping_id],
            target_ids: Array(row[:target_mapping_ids].presence || row[:target_mapping_id]).join(","),
            farmer_scope: farmer_scope,
            training_month: row[:month]
          )
        }
      ]
    end
  end

  def dashboard_detail_rows_csv(detail)
    CSV.generate(headers: true) do |csv|
      csv << detail[:headers]
      Array(detail[:rows]).each { |row| csv << row.map { |cell| dashboard_detail_cell_text(cell) } }
    end
  end

  def dashboard_detail_cell_text(cell)
    cell.is_a?(Hash) && cell[:label].present? ? cell[:label] : cell
  end

  def vrp_farmer_followup(mappings)
    mapped_farmer_ids = mappings.flat_map { |mapping| Array(mapping.afl_ids).map(&:to_s) }.reject(&:blank?).uniq
    vrp_farmer_followup_for_ids(mapped_farmer_ids)
  end

  def vrp_farmer_followup_for_ids(mapped_farmer_ids)
    return empty_vrp_farmer_followup if mapped_farmer_ids.blank? || !model_ready?(:Afl)

    farmers = Afl.where(id: mapped_farmer_ids).to_a
    work_dates = farmers.filter_map { |farmer| afl_work_date(farmer) }
    current_month = work_dates.max&.beginning_of_month || Date.current.beginning_of_month
    previous_month = current_month.prev_month
    mapped_farmer_keys = farmers.map { |farmer| farmer_identity_key(farmer) }.reject(&:blank?).uniq
    current_farmer_keys = farmers.select { |farmer| date_in_month?(afl_work_date(farmer), current_month) }.map { |farmer| farmer_identity_key(farmer) }.reject(&:blank?).uniq
    previous_farmer_keys = farmers.select { |farmer| date_in_month?(afl_work_date(farmer), previous_month) }.map { |farmer| farmer_identity_key(farmer) }.reject(&:blank?).uniq

    {
      current_month: current_month,
      previous_month: previous_month,
      repeat: farmer_rows_for_keys(current_farmer_keys & previous_farmer_keys, farmers),
      new: farmer_rows_for_keys(current_farmer_keys - previous_farmer_keys, farmers),
      pending: farmer_rows_for_keys(mapped_farmer_keys - current_farmer_keys, farmers)
    }
  end

  def empty_vrp_farmer_followup
    {
      current_month: Date.current.beginning_of_month,
      previous_month: Date.current.prev_month.beginning_of_month,
      repeat: [],
      new: [],
      pending: []
    }
  end

  def afl_work_date(afl)
    afl.purchase_date || afl.date || afl.qrcode_date&.to_date
  end

  def date_in_month?(date, month_start)
    return false unless date

    date >= month_start && date < month_start.next_month
  end

  def farmer_identity_key(farmer)
    farmer.tracenet_no.presence ||
      farmer.mobile_no.presence ||
      farmer.aadhar.presence ||
      [farmer.farmer_name, farmer.father_name, farmer.village_id].map { |value| normalize_dashboard_text(value) }.join("|")
  end

  def farmer_rows_for_keys(keys, farmers)
    farmer_by_key = farmers.group_by { |farmer| farmer_identity_key(farmer) }
    keys.filter_map do |key|
      farmer = farmer_by_key[key.to_s]&.max_by { |row| afl_work_date(row) || Date.new(1900, 1, 1) }
      next unless farmer

      {
        name: dashboard_text_value(farmer.farmer_name).presence || "Farmer ##{farmer.id}",
        father_name: dashboard_text_value(farmer.father_name),
        village: dashboard_text_value(farmer.village_name).presence || dashboard_text_value(farmer.village_id),
        mobile_no: dashboard_text_value(farmer.mobile_no),
        tracenet_no: dashboard_text_value(farmer.tracenet_no),
        work_date: afl_work_date(farmer)
      }
    end.sort_by { |row| [row[:village].to_s, row[:name].to_s] }
  end

  def vrp_target_completed_quantity(target, bills, activity_settings: nil, sub_activity_settings: nil, other_target_achievement_index: nil, other_target_achievement_index_complete: false)
    activity_settings ||= jeevika_jankar_main_activity_settings
    sub_activity_settings ||= jeevika_jankar_sub_activity_settings(activity_settings)
    activity_setting = jeevika_jankar_activity_setting_for(target, activity_settings, sub_activity_settings)

    if activity_setting.present? && !training_main_activity_type?(activity_setting[:main_activity_type])
      other_target_achievement = other_target_achievement_index&.dig(target.id.to_s)
      # The progress reader already loaded the complete index for this exact
      # candidate set. A missing entry is a real miss, not a reason to sort all
      # candidate IDs again for each target. Partial caller indexes retain the
      # original fallback.
      if !other_target_achievement && !other_target_achievement_index_complete
        other_target_achievement = approved_other_target_achievement_index[target.id.to_s]
      end
      return capped_target_achievement(target, other_target_achievement[:achievement]) if other_target_achievement.present?
    elsif activity_setting.blank? || training_main_activity_type?(activity_setting[:main_activity_type])
      # Older/renamed activity-master rows may not resolve to a setting. Matching
      # training submissions are still authoritative completion evidence and must
      # keep the dashboard's achieved/pending figures live.
      assigned_ids = target_farmer_ids(target)
      completed_farmer_count = if assigned_ids.any?
        # With a mapped farmer list the achievement stays the distinct farmers
        # of that list who were trained -- unchanged.
        completed_training_farmer_ids_for(target, assigned_ids).size
      else
        # Without one there is no roll to count against, so each training
        # contributes the farmers it recorded, matching the Training Form List.
        matching_training_records_for_target(target, []).sum do |record|
          training_record_selected_farmer_ids(record).size
        end
      end
      return capped_target_achievement(target, completed_farmer_count) if completed_farmer_count.positive?
    end

    relevant_bills = bills.select do |record|
      target.month_name.blank? || normalize_dashboard_text(record.data["select_bill_month"]) == normalize_dashboard_text(target.month_name)
    end

    bill_achievement = relevant_bills.sum do |record|
      matching_items = vrp_bill_items(record).select do |item|
        normalize_dashboard_text(item["activity"]) == normalize_dashboard_text(target.activity_name)
      end

      if matching_items.any?
        matching_items.sum { |item| dashboard_numeric(item["no_of_unit"]) }
      elsif Array(record.data["select_activity_group"]).any? { |activity| normalize_dashboard_text(activity) == normalize_dashboard_text(target.main_activity_name) }
        dashboard_numeric(record.data["grand_units"])
      else
        0
      end
    end

    capped_target_achievement(target, bill_achievement)
  end

  def capped_target_achievement(target, achievement)
    [[achievement.to_f, 0].max, target.target_quantity.to_f].min
  end

  def vrp_bill_items(record)
    raw_items = record.data["bill_items"]
    items = raw_items.is_a?(Hash) ? raw_items.values : Array(raw_items)
    items.select { |item| item.respond_to?(:[]) }
  end

  def dashboard_numeric(value)
    value.to_s.gsub(",", "").to_f
  end

  def dashboard_quantity(value)
    value = value.to_f
    value == value.to_i ? value.to_i : format("%.2f", value)
  end

  def normalize_dashboard_text(value)
    value.to_s.strip.downcase
  end

  def dashboard_text_value(value)
    value.to_s.strip.presence
  end

  def dashboard_farmer_profiles_by_id(farmer_ids)
    ids = Array(farmer_ids).map(&:to_s).reject(&:blank?).uniq
    return {} if ids.empty?

    @dashboard_farmer_profiles_by_id_cache ||= {}
    cache_key = ids.sort.join("|")
    return @dashboard_farmer_profiles_by_id_cache[cache_key] if @dashboard_farmer_profiles_by_id_cache.key?(cache_key)

    afls = model_ready?(:Afl) ? Afl.where(id: ids).index_by { |farmer| farmer.id.to_s } : {}
    @dashboard_farmer_profiles_by_id_cache[cache_key] = ids.to_h do |id|
      afl = afls[id]
      [id, {
        id: id,
        farmer_name: dashboard_text_value(afl&.farmer_name).presence || "Farmer ##{id}",
        father_name: dashboard_text_value(afl&.father_name),
        mobile_no: dashboard_text_value(afl&.mobile_no),
        tracenet_no: dashboard_text_value(afl&.tracenet_no),
        khasara_no: dashboard_text_value(afl&.khasara_no),
        ics_name: dashboard_text_value(afl&.ics_name),
        ics_id: dashboard_text_value(afl&.ics_id),
        village_name: dashboard_text_value(afl&.village_name),
        village_id: dashboard_text_value(afl&.village_id),
        status: dashboard_text_value(afl&.status),
        work_date: afl ? afl_work_date(afl) : nil
      }]
    end
  end

  def dashboard_cards
    vrps = dashboard_vrps
    active_vrps = vrps.select do |vrp|
      is_act = vrp.respond_to?(:is_active) ? (vrp.is_active == true || vrp.is_active == 1) : true
      is_del = vrp.respond_to?(:is_deleted) ? (vrp.is_deleted == true || vrp.is_deleted == 1) : false
      is_act && !is_del
    end
    approved_vrps = dashboard_approved_vrps(active_vrps).size
    pending_approvals = dashboard_pending_approval_vrps(active_vrps).size

    bill_records = ModuleMirror.read_scope("jeevika-jankar-bill-process")
    bill_records = bill_records.to_a
    bill_records = bill_records.select { |record| jeevika_jankar_bill_record_visible?(record) } unless admin_dashboard_user?
    bill_records = bill_records.select { |record| jeevika_jankar_bill_blocks_duplicate?(record) }
    if @dashboard_month_filter_value.present? && @dashboard_month_filter_value != "all"
      m = normalize_dashboard_text(@dashboard_month_filter_value)
      bill_records = bill_records.select { |r| normalize_dashboard_text(r.data["bill_month"].to_s) == m }
    end
    approved_bills = bill_records.count { |r| dashboard_bill_approved?(r) }
    pending_bills = bill_records.count { |r| dashboard_bill_pending?(r) }
    billing_items = [
      { title: "Bill Approved", value: approved_bills, path: module_path("jeevika-jankar-bill-list", bill_status: "final-approved", record_state: "Active") },
      { title: "Bill Pending", value: pending_bills, path: module_path("jeevika-jankar-bill-list", bill_status: "pending", record_state: "Active") }
    ]

    cards = [
      dashboard_group_card("Jeevika Jankar Registration", [
        { title: "Total Registered", value: active_vrps.size, path: vrps_path(active_status: "active") },
        { title: "Final Approved", value: approved_vrps, path: vrps_path(approval_status: "final-approved", active_status: "active") },
        { title: "Pending Approval", value: pending_approvals, path: approvals_vrps_path }
      ], style: "registration"),
      dashboard_group_card("Jeevika Jankar Billing", billing_items, style: "billing")
    ]
    fco_names = (Array(@filter_fcoc_options).presence || active_vrps.map(&:fcoc)).compact_blank.uniq.sort
    gender_items = fco_names.flat_map do |fco_name|
      fco_vrps = active_vrps.select { |vrp| training_fcoc_text_matches?(vrp.fcoc, fco_name) }
      [
        { title: "#{fco_name} Male", value: fco_vrps.count { |vrp| normalize_dashboard_text(vrp.gender) == "male" }, path: vrps_path(gender: "male", fcoc: fco_name, active_status: "active") },
        { title: "#{fco_name} Female", value: fco_vrps.count { |vrp| normalize_dashboard_text(vrp.gender) == "female" }, path: vrps_path(gender: "female", fcoc: fco_name, active_status: "active") }
      ]
    end
    cards << dashboard_group_card("Gender Count", gender_items, style: "registration")
    preload_dashboard_fco_active_vrp_counts(fco_names, params[:month].presence || "August")
    cards << dashboard_group_card("FCO-wise JJ Requirement", fco_names.flat_map { |fco_name| dashboard_jj_requirement_items(fco_name, vrps, defined?(@filtered_targets) ? @filtered_targets : nil) }, style: "fco")

    cards
  end

  def dashboard_summary_cards(targets)
    summary_counts = dashboard_summary_login_counts(targets)
    main_activity_popup_items = dashboard_summary_activity_popup_items(:main_activity)
    sub_activity_popup_items = dashboard_summary_activity_popup_items(:sub_activity)

    [
      dashboard_summary_card("Total ICS Count", summary_counts[:ics_count], "Total ICS for selected login and filters", afls_path(dashboard_summary_afl_params.merge(summary_mode: "ics")), dashboard_path(dashboard_summary_target_params.merge(format: :xlsx))),
      dashboard_summary_card("Total Villages Count", summary_counts[:village_count], "Total villages for selected login and filters", afls_path(dashboard_summary_afl_params.merge(summary_mode: "village")), dashboard_path(dashboard_summary_target_params.merge(format: :xlsx))),
      dashboard_summary_card("Total Farmer Count", summary_counts[:farmer_count], "Total registered farmers for selected login and filters", afls_path(dashboard_summary_afl_params.merge(summary_mode: "farmer")), dashboard_path(dashboard_summary_target_params.merge(format: :xlsx))),
      dashboard_summary_card("Total Mapped Main Activities", summary_counts[:main_activity_count], "Filtered main activities", target_mappings_path(dashboard_summary_target_params.merge(summary_mode: "main_activity")), dashboard_path(dashboard_summary_target_params.merge(format: :xlsx)), popup_items: main_activity_popup_items),
      dashboard_summary_card("Total Mapped Sub-Activities", summary_counts[:sub_activity_count], "Filtered sub-activities", target_mappings_path(dashboard_summary_target_params.merge(summary_mode: "sub_activity")), dashboard_path(dashboard_summary_target_params.merge(format: :xlsx)), popup_items: sub_activity_popup_items)
    ]
  end

  def dashboard_summary_login_counts(targets)
    query_counts = dashboard_summary_query_counts
    return query_counts if query_counts.present?

    targets = Array(targets)
    {
      ics_count: dashboard_total_afl_ics_count,
      village_count: dashboard_total_afl_village_count,
      farmer_count: dashboard_total_afl_farmer_count,
      mapped_farmer_count: dashboard_distinct_target_array_count(targets, :afl_ids),
      main_activity_count: targets.map { |t| normalize_dashboard_text(t.main_activity_name) }.reject(&:blank?).uniq.size,
      sub_activity_count: targets.map { |t| normalize_dashboard_text(t.activity_name) }.reject(&:blank?).uniq.size
    }
  end

  def dashboard_summary_query_counts
    return nil unless model_ready?(:TargetMapping)

    target_conditions, binds = dashboard_summary_target_sql_filters
    target_where = target_conditions.join(" AND ")
    sql = <<~SQL.squish
      WITH mapped_rows AS (
        SELECT
          t.main_activity_name,
          t.activity_name,
          j.value AS afl_id
        FROM target_mappings t
        LEFT JOIN vrps v ON v.id = t.vrp_id
        CROSS JOIN LATERAL jsonb_array_elements_text(
          CASE
            WHEN jsonb_typeof(t.afl_ids::jsonb) = 'array' THEN t.afl_ids::jsonb
            ELSE jsonb_build_array(t.afl_ids::jsonb)
          END
        ) AS j(value)
        WHERE #{target_where}
      )
      SELECT
        COUNT(DISTINCT NULLIF(BTRIM(a.ics_id::text), '')) AS ics_count,
        COUNT(DISTINCT NULLIF(BTRIM(a.village_id::text), '')) AS village_count,
        COUNT(DISTINCT NULLIF(BTRIM(a.tracenet_no::text), '')) AS farmer_count,
        COUNT(DISTINCT mapped_rows.afl_id) AS mapped_farmer_count
      FROM mapped_rows
      LEFT JOIN afls a ON a.id::text = mapped_rows.afl_id
    SQL

    row = ActiveRecord::Base.connection.exec_query(
      ActiveRecord::Base.send(:sanitize_sql_array, [sql, binds])
    ).first || {}

    activity_counts = dashboard_summary_activity_counts_direct

    {
      ics_count: dashboard_total_afl_ics_count,
      village_count: dashboard_total_afl_village_count,
      farmer_count: dashboard_total_afl_farmer_count,
      mapped_farmer_count: row["mapped_farmer_count"].to_i,
      main_activity_count: activity_counts[:main_activity_count],
      sub_activity_count: activity_counts[:sub_activity_count]
    }
  rescue StandardError => e
    Rails.logger.warn("Dashboard summary query counts failed: #{e.class} - #{e.message}")
    nil
  end

  def dashboard_summary_activity_counts_direct
    return { main_activity_count: 0, sub_activity_count: 0 } unless model_ready?(:TargetMapping)

    target_conditions, binds = dashboard_summary_target_sql_filters_base(include_activity_filters: false)
    target_where = target_conditions.join(" AND ")
    sql = <<~SQL.squish
      SELECT
        COUNT(DISTINCT NULLIF(LOWER(BTRIM(t.main_activity_name)), '')) AS main_activity_count,
        COUNT(DISTINCT NULLIF(LOWER(BTRIM(t.activity_name)), '')) AS sub_activity_count
      FROM target_mappings t
      LEFT JOIN vrps v ON v.id = t.vrp_id
      WHERE #{target_where}
    SQL

    row = ActiveRecord::Base.connection.exec_query(
      ActiveRecord::Base.send(:sanitize_sql_array, [sql, binds])
    ).first || {}

    {
      main_activity_count: row["main_activity_count"].to_i,
      sub_activity_count: row["sub_activity_count"].to_i
    }
  rescue StandardError => e
    { main_activity_count: 0, sub_activity_count: 0 }
  end

  def dashboard_summary_target_sql_filters_base(include_activity_filters: true)
    conditions = ["1=1"]
    binds = {}

    if @dashboard_month_filter_value.present?
      conditions << "LOWER(BTRIM(t.month_name)) = :summary_month"
      binds[:summary_month] = normalize_dashboard_text(@dashboard_month_filter_value)
    end

    if include_activity_filters
      main_activity_value = @dashboard_main_activity_filter_value.presence || dashboard_filter_param(:main_activity)
      if main_activity_value.present?
        conditions << "LOWER(BTRIM(t.main_activity_name)) = :summary_main_activity"
        binds[:summary_main_activity] = normalize_dashboard_text(main_activity_value)
      end

      sub_activity_value = dashboard_filter_param(:sub_activity)
      if sub_activity_value.present?
        conditions << "LOWER(BTRIM(t.activity_name)) = :summary_sub_activity"
        binds[:summary_sub_activity] = normalize_dashboard_text(sub_activity_value)
      end
    end

    fcoc_value = @dashboard_fcoc_filter_value.presence || dashboard_filter_param(:fcoc, :fco)
    fco_values = dashboard_summary_fco_filter_values(fcoc_value)
    if fco_values.any?
      conditions << "(LOWER(BTRIM(t.fco_name)) IN (:summary_fco_values) OR LOWER(BTRIM(t.fco_id)) IN (:summary_fco_values) OR LOWER(BTRIM(v.fcoc)) IN (:summary_fco_values))"
      binds[:summary_fco_values] = fco_values
    end

    ics_value = dashboard_filter_param(:ics, :ics_name)
    if ics_value.present?
      conditions << "(LOWER(BTRIM(t.ics_name)) = :summary_ics OR LOWER(BTRIM(t.ics_id)) = :summary_ics)"
      binds[:summary_ics] = normalize_dashboard_text(ics_value)
    end

    selected_vrp_id = dashboard_filter_param(:vrp_id)
    if selected_vrp_id.present?
      conditions << "t.vrp_id = :summary_vrp_id"
      binds[:summary_vrp_id] = selected_vrp_id.to_i
    elsif vrp_login_user? && current_vrp_record.present?
      conditions << "t.vrp_id = :summary_vrp_id"
      binds[:summary_vrp_id] = current_vrp_record.id
    elsif dashboard_agronomics_login? && dashboard_registered_vrp_ids_for_current_user.any?
      conditions << "t.vrp_id IN (:summary_registered_vrp_ids)"
      binds[:summary_registered_vrp_ids] = dashboard_registered_vrp_ids_for_current_user
    elsif dashboard_cc_vrp_scope_active? && module_cluster_visible_vrp_ids.any?
      conditions << "t.vrp_id IN (:summary_visible_vrp_ids)"
      binds[:summary_visible_vrp_ids] = module_cluster_visible_vrp_ids
    end

    [conditions, binds]
  end

  def dashboard_summary_target_sql_filters
    conditions, binds = dashboard_summary_target_sql_filters_base
    [["j.value <> ''"] + conditions[1..-1], binds]
  end

  def dashboard_summary_direct_afl_total?
    !vrp_login_user? && !dashboard_agronomics_login?
  end

  def dashboard_agronomics_login?
    [
      current_app_user&.dig("role"),
      current_app_user&.dig("role_name"),
      current_app_user&.dig("stakeholder_role"),
      current_app_user&.dig("user_management_role"),
      current_app_user&.dig("person_type"),
      current_app_user&.dig("designation")
    ].compact_blank.any? { |value| normalize_dashboard_text(value).include?("agronom") }
  end

  def dashboard_registered_vrp_ids_for_current_user
    @dashboard_registered_vrp_ids_for_current_user ||= dashboard_own_vrps_list.map(&:id).compact
  end

  def dashboard_cc_vrp_scope_active?
    return false if dashboard_global_view_user? || vrp_login_user? || dashboard_agronomics_login?
    return false if dashboard_source_fcoc_login?

    module_mapped_vrp_scope_active?
  end

  def dashboard_source_fcoc_login?
    values = [
      current_app_user&.dig("role"),
      current_app_user&.dig("role_name"),
      current_app_user&.dig("stakeholder_role"),
      current_app_user&.dig("user_management_role"),
      current_app_user&.dig("person_type"),
      current_app_user&.dig("designation")
    ].compact_blank.map { |value| normalize_dashboard_text(value) }

    values.any? { |value| value.include?("fcoc") || value.include?("fco-c") || value.include?("fco c") || value == "fco" || value.include?("source") }
  end

  def demonstration_method_cards
    report = @demonstration_method_report || DemonstrationMethodReport.new(
      targets: @filtered_targets || dashboard_target_mappings,
      month: params.key?(:month) ? dashboard_filter_param(:month) : Date.current.strftime("%B"))
    cards = DemonstrationMethodReport::METRICS.map do |metric|
      dashboard_summary_card({ "OPG Target" => "OPG Training Target", "FFS" => "Exposer" }.fetch(metric, metric),
        dashboard_quantity(report.summary.sum { |row| row[metric] }), "Training method entries",
        demonstration_method_list_path(request.query_parameters),
        demonstration_method_list_path(request.query_parameters.merge(format: :xlsx)))
    end
    cards
  end

  def dashboard_opg_achievement_count
    return 0 unless model_ready?(:ModuleEntry)

    month_value = @participation_selected_month.presence || @dashboard_month_filter_value.presence
    fcoc_value = @participation_fcoc_filter_value.presence || @dashboard_fcoc_filter_value.presence || dashboard_filter_param(:fcoc, :fco)
    selected_vrp_id = dashboard_filter_param(:vrp_id)

    training_conditions = ["mr.module_slug = 'training-form'", "sf.farmer_id <> ''"]
    training_binds = {}

    if month_value.present?
      training_conditions << "LOWER(COALESCE(mr.data::jsonb ->> 'month', '')) = :training_month"
      training_binds[:training_month] = normalize_dashboard_text(month_value)
    end

    if selected_vrp_id.present?
      training_conditions << "mr.data::jsonb ->> 'created_by_id' = :created_by_id"
      training_binds[:created_by_id] = selected_vrp_id.to_s
    elsif vrp_login_user? && current_vrp_record.present?
      training_conditions << "mr.data::jsonb ->> 'created_by_id' = :created_by_id"
      training_binds[:created_by_id] = current_vrp_record.id.to_s
    elsif dashboard_agronomics_login? && dashboard_registered_vrp_ids_for_current_user.any?
      training_conditions << "COALESCE(mr.data::jsonb ->> 'created_by_id', '') IN (:created_by_ids)"
      training_binds[:created_by_ids] = dashboard_registered_vrp_ids_for_current_user.map(&:to_s)
    elsif dashboard_cc_vrp_scope_active? && module_cluster_visible_vrp_ids.any?
      training_conditions << "COALESCE(mr.data::jsonb ->> 'created_by_id', '') IN (:created_by_ids)"
      training_binds[:created_by_ids] = module_cluster_visible_vrp_ids.map(&:to_s)
    end

    fco_values = dashboard_summary_fco_filter_values(fcoc_value)
    if fco_values.present?
      training_conditions << "LOWER(COALESCE(mr.data::jsonb ->> 'trainee_department', '')) IN (:fco_values)"
      training_binds[:fco_values] = fco_values
    end

    sql = <<~SQL.squish
      SELECT COUNT(DISTINCT sf.farmer_id)
      FROM (#{ModuleMirror.read_scope("training-form").to_sql}) mr
      CROSS JOIN LATERAL jsonb_array_elements_text(
        COALESCE(mr.data::jsonb -> 'selected_farmer_ids', '[]'::jsonb)
      ) AS sf(farmer_id)
      WHERE #{training_conditions.join(' AND ')}
    SQL

    ActiveRecord::Base.connection.select_value(
      ActiveRecord::Base.send(:sanitize_sql_array, [sql, training_binds])
    ).to_i
  rescue StandardError => e
    Rails.logger.warn("OPG achievement count failed: #{e.class} - #{e.message}")
    0
  end

  def dashboard_training_method_counts
    return training_method_count_defaults unless model_ready?(:TargetMapping) && model_ready?(:ModuleEntry)

    month_value = @participation_selected_month.presence || @dashboard_month_filter_value.presence
    fcoc_value = @participation_fcoc_filter_value.presence || @dashboard_fcoc_filter_value.presence || dashboard_filter_param(:fcoc, :fco)
    selected_vrp_id = dashboard_filter_param(:vrp_id)
    target_conditions = ["j.value <> ''"]
    target_binds = {}
    if month_value.present?
      target_conditions << "LOWER(BTRIM(t.month_name)) = :target_month"
      target_binds[:target_month] = normalize_dashboard_text(month_value)
    end
    target_conditions << "LOWER(BTRIM(t.main_activity_name)) = :target_main_activity"
    target_binds[:target_main_activity] = normalize_dashboard_text("Farmers' Training")
    if dashboard_filter_param(:sub_activity).present?
      target_conditions << "LOWER(BTRIM(t.activity_name)) = :target_sub_activity"
      target_binds[:target_sub_activity] = normalize_dashboard_text(dashboard_filter_param(:sub_activity))
    end
    fco_values = dashboard_summary_fco_filter_values(fcoc_value)
    target_conditions << "(LOWER(BTRIM(t.fco_name)) IN (:fco_values) OR LOWER(BTRIM(t.fco_id)) IN (:fco_values) OR LOWER(BTRIM(v.fcoc)) IN (:fco_values))"
    target_binds[:fco_values] = fco_values
    if selected_vrp_id.present?
      target_conditions << "t.vrp_id = :target_vrp_id"
      target_binds[:target_vrp_id] = selected_vrp_id.to_i
    elsif vrp_login_user? && current_vrp_record.present?
      target_conditions << "t.vrp_id = :target_vrp_id"
      target_binds[:target_vrp_id] = current_vrp_record.id
    elsif dashboard_agronomics_login? && dashboard_registered_vrp_ids_for_current_user.any?
      target_conditions << "t.vrp_id IN (:target_registered_vrp_ids)"
      target_binds[:target_registered_vrp_ids] = dashboard_registered_vrp_ids_for_current_user
    elsif dashboard_cc_vrp_scope_active? && module_cluster_visible_vrp_ids.any?
      target_conditions << "t.vrp_id IN (:target_visible_vrp_ids)"
      target_binds[:target_visible_vrp_ids] = module_cluster_visible_vrp_ids
    end
    if dashboard_filter_param(:ics, :ics_name).present?
      target_conditions << "(LOWER(BTRIM(t.ics_name)) = :target_ics OR LOWER(BTRIM(t.ics_id)) = :target_ics)"
      target_binds[:target_ics] = normalize_dashboard_text(dashboard_filter_param(:ics, :ics_name))
    end

    training_conditions = ["mr.module_slug = 'training-form'", "sf.farmer_id <> ''"]
    training_binds = {}
    if month_value.present?
      training_conditions << "LOWER(COALESCE(mr.data::jsonb ->> 'month', '')) = :training_month"
      training_binds[:training_month] = normalize_dashboard_text(month_value)
    end
    if selected_vrp_id.present?
      training_conditions << "mr.data::jsonb ->> 'created_by_id' = :created_by_id"
      training_binds[:created_by_id] = selected_vrp_id.to_s
    elsif vrp_login_user? && current_vrp_record.present?
      training_conditions << "mr.data::jsonb ->> 'created_by_id' = :created_by_id"
      training_binds[:created_by_id] = current_vrp_record.id.to_s
    elsif dashboard_agronomics_login? && dashboard_registered_vrp_ids_for_current_user.any?
      training_conditions << "COALESCE(mr.data::jsonb ->> 'created_by_id', '') IN (:created_by_ids)"
      training_binds[:created_by_ids] = dashboard_registered_vrp_ids_for_current_user.map(&:to_s)
    end

    sql = <<~SQL.squish
      WITH mapped_farmers AS (
        SELECT DISTINCT j.value AS afl_id
        FROM target_mappings t
        LEFT JOIN vrps v ON v.id = t.vrp_id
        CROSS JOIN LATERAL jsonb_array_elements_text(
          CASE
            WHEN jsonb_typeof(t.afl_ids::jsonb) = 'array' THEN t.afl_ids::jsonb
            ELSE jsonb_build_array(t.afl_ids::jsonb)
          END
        ) AS j(value)
        WHERE #{target_conditions.join(' AND ')}
      ),
      training_entries AS (
        SELECT DISTINCT
          sf.farmer_id,
          BTRIM(mr.data::jsonb ->> 'training_method') AS training_method
        FROM (#{ModuleMirror.read_scope("training-form").to_sql}) mr
        CROSS JOIN LATERAL jsonb_array_elements_text(
          COALESCE(mr.data::jsonb -> 'selected_farmer_ids', '[]'::jsonb)
        ) AS sf(farmer_id)
        WHERE #{training_conditions.join(' AND ')}
      )
      SELECT
        COUNT(DISTINCT mf.afl_id) FILTER (WHERE te.training_method = 'General Training/Meeting') AS general_training_meeting,
        COUNT(DISTINCT mf.afl_id) FILTER (WHERE te.training_method = 'Input Demo INM') AS input_demo_inm,
        COUNT(DISTINCT mf.afl_id) FILTER (WHERE te.training_method = 'FFS') AS ffs,
        COUNT(DISTINCT mf.afl_id) FILTER (WHERE UPPER(te.training_method) = 'INPUT DEMO PM') AS input_demo_pm,
        COUNT(DISTINCT mf.afl_id) FILTER (WHERE UPPER(te.training_method) = 'OPG') AS opg
      FROM mapped_farmers mf
      LEFT JOIN training_entries te ON te.farmer_id = mf.afl_id
    SQL

    row = ActiveRecord::Base.connection.exec_query(
      ActiveRecord::Base.send(:sanitize_sql_array, [sql, target_binds.merge(training_binds)])
    ).first || {}
    {
      "General Training/Meeting" => row["general_training_meeting"].to_i,
      "Input Demo INM" => row["input_demo_inm"].to_i,
      "FFS" => row["ffs"].to_i,
      "Input Demo PM" => row["input_demo_pm"].to_i,
      "OPG" => row["opg"].to_i
    }
  rescue StandardError => e
    Rails.logger.warn("Dashboard training method counts failed: #{e.class} - #{e.message}")
    training_method_count_defaults
  end

  def training_method_count_defaults
    {
      "General Training/Meeting" => 0,
      "Input Demo INM" => 0,
      "FFS" => 0,
      "Input Demo PM" => 0,
      "OPG" => 0
    }
  end

  def dashboard_total_afl_village_count
    dashboard_total_afl_distinct_count(:village)
  end

  def dashboard_total_afl_farmer_count
    dashboard_total_afl_distinct_count(:farmer)
  end

  def dashboard_total_afl_ics_count
    dashboard_total_afl_distinct_count(:ics)
  end

  def dashboard_total_afl_distinct_count(kind)
    return 0 unless model_ready?(:Afl)

    case kind
    when :village
      # Matches: SELECT fco_id, fco, fpo_id, fpo_name, ics_id, ics_name, village_id, village_name, COUNT(tracenet_no) FROM afls WHERE fco_id = '1004' OR fco_id = '1006' GROUP BY fco_id, fco, fpo_id, fpo_name, ics_id, ics_name, village_id, village_name
      scope = dashboard_total_afl_farmer_scope.where.not(village_id: [nil, ""])
      scope.group(:fco_id, :fco, :fpo_id, :fpo_name, :ics_id, :ics_name, :village_id, :village_name).count.size
    when :ics
      # Matches: SELECT fco_id, fco, fpo_id, fpo_name, ics_id, ics_name, COUNT(tracenet_no) FROM afls WHERE fco_id = '1004' OR fco_id = '1006' GROUP BY fco_id, fco, fpo_id, fpo_name, ics_id, ics_name
      scope = dashboard_total_afl_farmer_scope.where.not(ics_id: [nil, ""])
      scope.group(:fco_id, :fco, :fpo_id, :fpo_name, :ics_id, :ics_name).count.size
    else
      # Farmer count: COUNT(tracenet_no) using fco_id ONLY — no name matching
      # Matches: SELECT COUNT(tracenet_no) FROM afls WHERE (fco_id = '1004' OR fco_id = '1006')
      farmer_scope = dashboard_total_afl_farmer_scope
      farmer_scope.count("NULLIF(BTRIM(tracenet_no), '')")
    end
  rescue StandardError => e
    Rails.logger.warn("Dashboard total AFL #{kind} count failed: #{e.class} - #{e.message}")
    0
  end

  # AFL stores the bare FCO name ("Sausar", "Bhawanipatna") while a login's
  # office is spelled "FCO-C Sausar", "FCO-Bhawanipatna" or "Bhawanipatna - FCO".
  # Comparing the shared office key makes every spelling resolve to the same
  # FCO. This works for every office -- there is no hard-coded FCO list.
  # Rows behind the "Main Major Work Indicator - Other" box: the saved Other
  # Target entries it totals, for the same month and FCO. No FCO is hard-coded
  # here; the scope is simply the offices the signed-in user can already see.
  def dashboard_other_target_entry_rows
    return [] unless model_ready?(:ModuleEntry)

    conditions = ["module_slug = 'other-target'"]
    binds = {}

    month = normalize_dashboard_text(@dashboard_month_filter_value)
    if month.present?
      conditions << "LOWER(BTRIM(data::jsonb->>'month')) = :month"
      binds[:month] = month
    end

    selected_fco = dashboard_filter_param(:fcoc, :fco).presence || @dashboard_fcoc_filter_value
    fco_values = dashboard_summary_fco_filter_values(selected_fco)
    if fco_values.any?
      # The office is stored as "Sausar", "FCO-C Sausar" or "FCO-Bhawanipatna",
      # so compare the raw value, the prefix-stripped value and the shared
      # office key. An empty list means "every office this user can see".
      binds[:fco_values] = (
        fco_values + fco_values.filter_map { |value| AgreementVrpScope.office_key(value).presence }
      ).uniq
      conditions << <<~COND.squish
        (LOWER(BTRIM(REGEXP_REPLACE(COALESCE(data::jsonb->>'fcoc_name', ''), '^fco[- ]*c?[- ]*', '', 'i'))) IN (:fco_values)
          OR LOWER(BTRIM(COALESCE(data::jsonb->>'fcoc_name', ''))) IN (:fco_values))
      COND
    end

    sql = <<~SQL.squish
      SELECT data::jsonb->>'jeevika_jankar_name' AS jeevika_jankar_name,
             data::jsonb->>'fcoc_name' AS fco_name,
             data::jsonb->>'month' AS month,
             data::jsonb->>'main_activity' AS main_activity,
             data::jsonb->>'sub_activity' AS sub_activity,
             COALESCE(NULLIF(BTRIM(data::jsonb->>'target'), '')::numeric, 0) AS target,
             COALESCE(NULLIF(BTRIM(data::jsonb->>'achievement'), '')::numeric, 0) AS achievement,
             COALESCE(NULLIF(BTRIM(data::jsonb->>'approval_status'), ''),
                      NULLIF(BTRIM(data::jsonb->>'status'), ''), '-') AS status,
             data::jsonb->>'target_mapping_id' AS target_mapping_id
      FROM (#{ModuleMirror.read_scope("other-target").to_sql}) module_entries
      WHERE #{conditions.join(' AND ')}
      ORDER BY 2, 1, 4, 5
    SQL

    ActiveRecord::Base.connection.exec_query(
      ActiveRecord::Base.send(:sanitize_sql_array, [sql, binds])
    ).to_a
  rescue StandardError => e
    Rails.logger.warn("Other target entry rows failed: #{e.class} - #{e.message}")
    []
  end

  def dashboard_afl_fco_pairs
    @dashboard_afl_fco_pairs ||= model_ready?(:Afl) ? Afl.distinct.pluck(:fco_id, :fco) : []
  end

  def dashboard_afl_fco_ids_for(values)
    keys = Array(values).filter_map { |value| AgreementVrpScope.office_key(value).presence }
      .reject { |key| key == "null" }.to_set
    return [] if keys.empty?

    dashboard_afl_fco_pairs.filter_map do |fco_id, fco_name|
      id = fco_id.to_s.strip
      next if id.blank? || id.casecmp("null").zero?

      matched = keys.include?(AgreementVrpScope.office_key(fco_name)) ||
        keys.include?(AgreementVrpScope.office_key(id)) ||
        keys.include?(id.downcase)
      id if matched
    end.uniq
  end

  # Farmer-count scope: filter strictly by fco_id, not by fco name. This
  # prevents name-based double-counting when some AFL rows have fco =
  # 'FCO-C Sausar' but a different fco_id, which would inflate the count.
  def dashboard_total_afl_farmer_scope
    scope = Afl.where.not(id: nil)
    fcoc_value = @dashboard_fcoc_filter_value.presence || dashboard_filter_param(:fcoc, :fco)
    fco_values = dashboard_summary_fco_filter_values(fcoc_value)
    return scope if fco_values.blank?

    fco_ids = dashboard_afl_fco_ids_for(fco_values)
    scope = if fco_ids.any?
      scope.where("BTRIM(COALESCE(fco_id, '')) IN (:fco_ids)", fco_ids: fco_ids)
    else
      # Nothing resolved by office key; keep the previous literal matching.
      scope.where(
        "LOWER(BTRIM(COALESCE(fco, ''))) IN (:fco_values) OR LOWER(BTRIM(COALESCE(fco_id, ''))) IN (:fco_values)",
        fco_values: fco_values
      )
    end

    ics_value = dashboard_filter_param(:ics, :ics_name)
    if ics_value.present?
      normalized_ics = normalize_dashboard_text(ics_value)
      scope = scope.where(
        "LOWER(BTRIM(COALESCE(ics_name, ''))) = :ics OR LOWER(BTRIM(COALESCE(ics_id, ''))) = :ics",
        ics: normalized_ics
      )
    end

    scope
  end

  def dashboard_total_afl_scope
    scope = Afl.where.not(id: nil)
    fcoc_value = @dashboard_fcoc_filter_value.presence || dashboard_filter_param(:fcoc, :fco)
    fco_values = dashboard_summary_fco_filter_values(fcoc_value)
    if fco_values.any?
      fco_ids = dashboard_afl_fco_ids_for(fco_values)
      scope = if fco_ids.any?
        scope.where("BTRIM(COALESCE(fco_id, '')) IN (:fco_ids)", fco_ids: fco_ids)
      else
        scope.where(
          "LOWER(BTRIM(COALESCE(fco, ''))) IN (:fco_values) OR LOWER(BTRIM(COALESCE(fco_id, ''))) IN (:fco_values)",
          fco_values: fco_values
        )
      end
    end

    ics_value = dashboard_filter_param(:ics, :ics_name)
    if ics_value.present?
      normalized_ics = normalize_dashboard_text(ics_value)
      scope = scope.where(
        "LOWER(BTRIM(COALESCE(ics_name, ''))) = :ics OR LOWER(BTRIM(COALESCE(ics_id, ''))) = :ics",
        ics: normalized_ics
      )
    end

    scope
  end

  def dashboard_summary_fco_filter_values(fcoc_value = nil)
    fcoc_value = nil if normalize_dashboard_text(fcoc_value) == "all fco"
    selected_values = training_fcoc_filter_values(fcoc_value)
    return selected_values if selected_values.any?
    return [] if dashboard_global_view_user?

    dashboard_visible_fco_filter_values
  end

  # Build this from the currently logged-in user's visible JJ/cluster scope.
  # The old implementation permanently limited non-admin dashboards to Sausar
  # and Turekela, which also leaked into counts, exports and list links.
  def dashboard_visible_fco_filter_values
    return [] if dashboard_global_view_user?

    @dashboard_visible_fco_filter_values ||= begin
      values = dashboard_vrps.flat_map { |vrp| [vrp.fcoc] }
      values.concat(dashboard_target_mappings.flat_map { |target| [target.fco_id, target.fco_name, target.vrp&.fcoc] })
      training_fcoc_filter_values(values)
    end
  end

  def dashboard_visible_fco_ids
    return [] if dashboard_global_view_user?

    @dashboard_visible_fco_ids ||= begin
      ids = dashboard_target_mappings.filter_map do |target|
        value = target.fco_id.to_s.strip
        value if value.match?(/\A\d+\z/)
      end
      names = dashboard_visible_fco_filter_values.reject { |value| value.match?(/\A\d+\z/) }
      # Resolve by office key so "FCO-Bhawanipatna" also finds AFL's "Bhawanipatna".
      ids.concat(dashboard_afl_fco_ids_for(names)) if names.any?
      ids.map { |value| value.to_s.strip.downcase }.reject(&:blank?).uniq
    end
  end

  def dashboard_fco_active_vrp_count(fco_name_or_id, month_name = "August", vrps = nil)
    return 0 if fco_name_or_id.blank?

    key = [dashboard_fco_count_key(fco_name_or_id), month_name.presence || "August"]
    preload_dashboard_fco_active_vrp_counts([fco_name_or_id], key.last) unless @dashboard_fco_active_counts&.key?(key)
    count = @dashboard_fco_active_counts.fetch(key)

    return count if count > 0

    if vrps.present?
      matching_vrps = Array(vrps).select do |vrp|
        training_fcoc_text_matches?(vrp.fcoc, fco_name_or_id) &&
          (vrp.respond_to?(:is_active) ? (vrp.is_active == true || vrp.is_active == 1) : true) &&
          !(vrp.respond_to?(:is_deleted) && (vrp.is_deleted == true || vrp.is_deleted == 1))
      end
      return matching_vrps.count { |vrp| dashboard_vrp_active_for_requirement?(vrp) }
    end

    0
  rescue StandardError => e
    Rails.logger.warn("dashboard_fco_active_vrp_count SQL failed: #{e.message}")
    if vrps.present?
      matching_vrps = Array(vrps).select do |vrp|
        training_fcoc_text_matches?(vrp.fcoc, fco_name_or_id) &&
          (vrp.respond_to?(:is_active) ? (vrp.is_active == true || vrp.is_active == 1) : true) &&
          !(vrp.respond_to?(:is_deleted) && (vrp.is_deleted == true || vrp.is_deleted == 1))
      end
      matching_vrps.count { |vrp| dashboard_vrp_active_for_requirement?(vrp) }
    else
      0
    end
  end

  def dashboard_fco_count_key(value)
    normalized = normalize_dashboard_text(value)
    return normalized if normalized.blank?

    # The data carries an FCO as either its id or its name, so map both onto the
    # id using whatever AFL holds — no fixed pair of FCOs.
    match = dashboard_fco_id_names.find do |id, name|
      normalized.include?(id.to_s.downcase) || (name.present? && normalized.include?(name.to_s.downcase))
    end
    match ? match.first.to_s.downcase : normalized
  end

  def preload_dashboard_fco_active_vrp_counts(fco_names, month_name)
    @dashboard_fco_active_counts ||= {}
    keys = fco_names.compact_blank.map { |name| dashboard_fco_count_key(name) }.uniq
      .reject { |key| @dashboard_fco_active_counts.key?([key, month_name]) }
    return if keys.empty?

    connection = ActiveRecord::Base.connection
    counts = keys.each_with_index.map do |key, index|
      fco_name = dashboard_fco_id_names[key.to_s] || dashboard_fco_id_names[key.to_s.upcase]
      parts = [
        "LOWER(TRIM(t.fco_id)) = #{connection.quote(key)}",
        "LOWER(TRIM(t.fco_name)) = #{connection.quote(key)}"
      ]
      if fco_name.present?
        parts << "LOWER(TRIM(t.fco_id)) = #{connection.quote(fco_name.to_s.downcase)}"
        parts << "LOWER(TRIM(t.fco_name)) LIKE #{connection.quote("%#{fco_name.to_s.downcase}%")}"
      end
      condition = parts.join(" OR ")
      "COUNT(DISTINCT t.vrp_id) FILTER (WHERE #{condition}) AS fco_#{index}"
    end
    result = connection.select_one(<<~SQL)
      SELECT #{counts.join(', ')} FROM public.target_mappings t
      WHERE LOWER(TRIM(t.month_name)) = LOWER(#{connection.quote(month_name)}) AND t.vrp_id IS NOT NULL
    SQL
    keys.each_with_index { |key, index| @dashboard_fco_active_counts[[key, month_name]] = result["fco_#{index}"].to_i }
  rescue ActiveRecord::ActiveRecordError => e
    # Let the existing per-FCO fallback handle unavailable target data.
    Rails.logger.warn("Dashboard FCO count preload failed: #{e.message}")
  end

  def dashboard_jj_requirement_items(fco_name, vrps, targets = nil)
    normalized_fco = normalize_dashboard_text(fco_name)

    # Every FCO is measured the same way: required strength from the villages it
    # has targets in, active JJ from the month's distinct target-mapping VRPs.
    selected_month = params[:month].presence || "August"
    active_count   = dashboard_fco_active_vrp_count(fco_name, selected_month, vrps)
    fco_targets    = Array(targets).select { |t| normalize_dashboard_text(t.fco_name).include?(normalized_fco) }
    req            = fco_targets.map { |t| normalize_dashboard_text(t.village_name) }.reject(&:blank?).uniq.size
    required_count = [req, active_count].max

    vacant_count = [required_count - active_count, 0].max

    [
      { title: "#{fco_name} Required", value: required_count, path: target_mappings_path(fcoc: fco_name) },
      { title: "#{fco_name} Active", value: active_count, path: vrps_path(fcoc: fco_name, active_status: "active", approval_status: "final-approved") },
      { title: "#{fco_name} Vacant", value: vacant_count, path: vrps_path(fcoc: fco_name, active_status: "vacant") }
    ]
  end

  def dashboard_vrp_active_for_requirement?(vrp)
    return false unless vrp
    return false if vrp.respond_to?(:is_active) && !vrp.is_active
    return false if vrp.respond_to?(:is_deleted) && vrp.is_deleted

    dashboard_approved_vrps([vrp]).any?
  end

  def dashboard_distinct_target_array_count_for_fco(column_name, fco_name, targets: nil)
    conditions = []
    binds = {}
    target_ids = Array(targets).filter_map { |target| target.id if target.respond_to?(:id) }.uniq
    if targets
      return 0 if target_ids.blank?

      conditions << "t.id IN (:target_ids)"
      binds[:target_ids] = target_ids
    end
    if fco_name.present?
      normalized_fco = normalize_dashboard_text(fco_name)
      conditions << "(LOWER(BTRIM(t.fco_name)) LIKE :fco_name OR LOWER(BTRIM(v.fcoc)) LIKE :fco_name)"
      binds[:fco_name] = "%#{ActiveRecord::Base.sanitize_sql_like(normalized_fco)}%"
    end
    dashboard_distinct_target_array_count_sql(column_name, conditions, binds)
  end

  def dashboard_distinct_target_array_count(targets, column_name)
    target_ids = Array(targets).filter_map { |target| target.id if target.respond_to?(:id) }.uniq
    return 0 if target_ids.blank?

    dashboard_distinct_target_array_count_sql(column_name, ["t.id IN (:target_ids)"], target_ids: target_ids)
  end

  def dashboard_distinct_target_scalar_count(targets, column_name)
    target_ids = Array(targets).filter_map { |target| target.id if target.respond_to?(:id) }.uniq
    return 0 if target_ids.blank?

    sql = <<~SQL.squish
      SELECT COUNT(DISTINCT NULLIF(BTRIM(t.#{column_name}), ''))
      FROM target_mappings t
      WHERE t.id IN (:target_ids)
    SQL
    ActiveRecord::Base.connection.select_value(
      ActiveRecord::Base.send(:sanitize_sql_array, [sql, { target_ids: target_ids }])
    ).to_i
  end

  def dashboard_distinct_target_array_count_sql(column_name, conditions, binds)
    column_name = column_name.to_s
    return 0 unless %w[village_id afl_ids].include?(column_name)

    where_sql = Array(conditions).presence&.join(" AND ") || "1=1"
    sql = <<~SQL.squish
      SELECT COUNT(DISTINCT NULLIF(BTRIM(j.value), ''))
      FROM target_mappings t
      LEFT JOIN vrps v ON v.id = t.vrp_id
      CROSS JOIN LATERAL jsonb_array_elements_text(
        CASE
          WHEN BTRIM(COALESCE(t.#{column_name}, '')) LIKE '[%' THEN t.#{column_name}::jsonb
          ELSE jsonb_build_array(t.#{column_name})
        END
      ) AS j(value)
      WHERE #{where_sql}
    SQL
    ActiveRecord::Base.connection.select_value(
      ActiveRecord::Base.send(:sanitize_sql_array, [sql, binds])
    ).to_i
  rescue StandardError => e
    Rails.logger.warn("Dashboard distinct #{column_name} count failed: #{e.class} - #{e.message}")
    0
  end

  def dashboard_summary_farmer_status_counts(targets)
    farmer_states = Hash.new { |hash, farmer_id| hash[farmer_id] = { complete: 0, pending: 0 } }

    Array(targets).each do |target|
      assigned_ids = target_farmer_ids(target).map(&:to_s).reject(&:blank?).uniq
      next if assigned_ids.blank?

      completed_ids = completed_training_farmer_ids_for(target, assigned_ids).map(&:to_s).to_set
      assigned_ids.each do |farmer_id|
        state = farmer_states[farmer_id]
        if completed_ids.include?(farmer_id)
          state[:complete] += 1
        else
          state[:pending] += 1
        end
      end
    end

    {
      mapped: farmer_states.keys.size,
      complete: farmer_states.count { |_farmer_id, state| state[:complete].positive? },
      pending: farmer_states.count { |_farmer_id, state| state[:pending].positive? }
    }
  end

  def dashboard_summary_activity_entries(targets)
    Array(targets).flat_map do |target|
      entries = training_participation_target_activity_entries(target)
      entries.presence || [{ main_activity: target.main_activity_name.to_s, sub_activity: target.activity_name.to_s }]
    end.map do |entry|
      {
        main_activity_key: normalize_dashboard_text(entry[:main_activity]),
        sub_activity_key: normalize_dashboard_text(entry[:sub_activity])
      }
    end
  end

  def dashboard_summary_card(title, value, caption, path, export_path, popup_items: nil)
    dashboard_card(title, value, caption, path).merge(export_path: export_path, popup_items: Array(popup_items).compact_blank)
  end

  def dashboard_summary_activity_popup_items(summary_mode)
    return [] unless model_ready?(:TargetMapping)

    target_conditions, binds = dashboard_summary_target_sql_filters_base(include_activity_filters: false)
    select_clause = if summary_mode.to_sym == :main_activity
      "NULLIF(BTRIM(t.main_activity_name), '') AS activity_name, NULL AS parent_activity"
    else
      "NULLIF(BTRIM(t.activity_name), '') AS activity_name, NULLIF(BTRIM(t.main_activity_name), '') AS parent_activity"
    end

    sql = <<~SQL.squish
      SELECT #{select_clause}
      FROM target_mappings t
      LEFT JOIN vrps v ON v.id = t.vrp_id
      WHERE #{target_conditions.join(' AND ')}
      ORDER BY activity_name
    SQL

    items_by_key = {}
    ActiveRecord::Base.connection.exec_query(
      ActiveRecord::Base.send(:sanitize_sql_array, [sql, binds])
    ).map do |row|
      activity_name = row["activity_name"].to_s.strip
      next if activity_name.blank?

      parent_activity = row["parent_activity"].to_s.strip
      label = parent_activity.present? ? "#{activity_name} (#{parent_activity})" : activity_name
      key = [
        normalize_dashboard_text(activity_name),
        summary_mode.to_sym == :sub_activity ? normalize_dashboard_text(parent_activity) : nil
      ].compact.join("|")
      items_by_key[key] ||= label
    end

    items_by_key.values.compact.sort_by { |item| normalize_dashboard_text(item) }
  rescue StandardError => e
    Rails.logger.warn("Dashboard summary activity popup items failed: #{e.class} - #{e.message}")
    []
  end

  def dashboard_summary_target_params
    @dashboard_summary_target_params ||= begin
      target_params = params.permit(:main_activity, :sub_activity, :fcoc, :ics, :month, :vrp_id).to_h
        .reverse_merge(
        "month" => @dashboard_month_filter_value,
        "fcoc" => @dashboard_fcoc_filter_value
      )
      .compact_blank
      target_params["fco_id"] = dashboard_visible_fco_ids if target_params["fcoc"].blank? && !dashboard_global_view_user? && dashboard_visible_fco_ids.any?
      target_params
    end
  end

  def dashboard_summary_participation_params(status:, format: nil)
    params_hash = {
      status: status,
      training_month: @participation_selected_month,
      training_fcoc: @participation_fcoc_filter_value,
      main_activity: @dashboard_main_activity_filter_value.presence || dashboard_filter_param(:main_activity),
      training_sub_activity: dashboard_filter_param(:sub_activity),
      format: format
    }.compact_blank
    params_hash[:fco_id] = dashboard_visible_fco_ids if params_hash[:training_fcoc].blank? && !dashboard_global_view_user? && dashboard_visible_fco_ids.any?
    params_hash
  end

  def dashboard_summary_afl_params
    params_hash = {}
    fcoc_value = @dashboard_fcoc_filter_value.presence || dashboard_filter_param(:fcoc, :fco)
    if fcoc_value.present?
      params_hash[:fcoc] = fcoc_value
    elsif !dashboard_global_view_user? && dashboard_visible_fco_ids.any?
      params_hash[:fco_id] = dashboard_visible_fco_ids
    end
    params_hash[:ics] = dashboard_filter_param(:ics, :ics_name) if dashboard_filter_param(:ics, :ics_name).present?
    params_hash
  end

  def dashboard_summary_weekly_params(status:, format: nil)
    {
      status: status,
      training_month: @weekly_dashboard_selected_month,
      training_fcoc: @weekly_target_fcoc_filter_value,
      week: @weekly_target_week_filter_value,
      format: format
    }.compact_blank
  end

  # A target assignment can create one TargetMapping row per selected activity.
  # The Target Mapping list combines those rows into a single assignment, so the
  # dashboard uses the same assignment fields and stays in sync dynamically.
  def dashboard_target_record_count(targets)
    dashboard_target_assignment_groups(targets).size
  end

  def dashboard_target_assignment_groups(targets)
    group_key_counts = dashboard_target_mapping_group_key_counts(targets)
    Array(targets).group_by { |target| dashboard_target_assignment_key(target, group_key_counts) }.values
  end

  def dashboard_filter_sub_activity_options(targets)
    month = params.key?(:month) ? dashboard_filter_param(:month) : Date.current.strftime("%B")
    fcoc = dashboard_filter_param(:fcoc, :fco)
    fco_values = training_fcoc_filter_values(fcoc) if fcoc.present?
    ics = dashboard_filter_param(:ics, :ics_name)
    cluster = dashboard_filter_param(:cluster_incharge)
    vrp_id = dashboard_filter_param(:vrp_id)
    post = dashboard_filter_param(:post)
    Array(targets).select do |target|
      (month.blank? || normalize_dashboard_text(target.month_name) == normalize_dashboard_text(month)) &&
        (fco_values.blank? || (training_fcoc_filter_values(target.fco_name, target.fco_id, target.vrp&.fcoc) & fco_values).any?) &&
        (ics.blank? || (target.ics_name.presence || target.ics_id).to_s == ics) &&
        (cluster.blank? || cluster_label_matches?(cluster, target.vrp&.cluster_incharge)) &&
        (vrp_id.blank? || target.vrp_id.to_s == vrp_id) &&
        (post.blank? || target.vrp&.role.to_s == post)
    end.map(&:activity_name).uniq.compact_blank.sort
  end
  def dashboard_other_activity_totals(targets)
    rows = dashboard_other_activity_rows(targets)
    activities = rows.filter_map { |row| row["main_activity_name"].presence }.uniq
    achievement_farmer = rows.sum { |row| row["achievement_farmer"].to_i }
    mapped_farmer_by_activity = rows.each_with_object(Hash.new(0)) do |row, memo|
      activity = row["main_activity_name"].presence
      memo[activity] += row["mapped_farmer"].to_i if activity
    end
    # A farmer mapped to two Other activities counts once on the card but twice
    # in the per-activity totals, so the card and the ratio use different bases.
    mapped_farmer = rows.first&.[]("distinct_mapped_farmer").to_i
    mapped_farmer_sum = mapped_farmer_by_activity.values.sum

    {
      main_major_work_indicator: activities.size,
      mapped_farmer: mapped_farmer,
      achievement_farmer: achievement_farmer,
      pending_farmer: rows.sum { |row| row["pending_farmer"].to_i },
      achieved: mapped_farmer_sum.positive? ? (achievement_farmer * 100.0 / mapped_farmer_sum).round(2) : 0,
      main_major_work_indicator_popups: activities.map { |activity| "#{activity} = #{mapped_farmer_by_activity[activity]}" }
    }
  end
  def dashboard_other_activity_rows(targets)
    # Never widen an empty scope to every mapping: an empty scope means the
    # filters matched nothing, so this panel must stay empty too.
    other_targets = Array(targets).reject do |target|
      target.main_activity_name.to_s.strip.casecmp("Farmers' Training").zero?
    end
    # The dashboard commonly opens in Farmers' Training mode, which empties this
    # panel's scope. Rebuild it from the full list, but keep every non-activity
    # filter: @filtered_vrps already carries the FCO/cluster/post/VRP selections,
    # so only the target-level month and ICS filters need reapplying here.
    if other_targets.empty?
      visible_vrp_ids = @filtered_vrps ? Array(@filtered_vrps).map(&:id).to_set : nil
      selected_month = normalize_dashboard_text(@dashboard_month_filter_value)
      selected_ics = dashboard_filter_param(:ics)
      other_targets = dashboard_target_mappings.select do |target|
        !target.main_activity_name.to_s.strip.casecmp("Farmers' Training").zero? &&
          (visible_vrp_ids.nil? || (target.vrp_id.present? && visible_vrp_ids.include?(target.vrp_id))) &&
          (selected_month.blank? || normalize_dashboard_text(target.month_name) == selected_month) &&
          (selected_ics.blank? || (target.ics_name.presence || target.ics_id).to_s == selected_ics)
      end
    end

    target_ids = other_targets.filter_map(&:id).uniq
    return [] if target_ids.empty? || !model_ready?(:TargetMapping) || !model_ready?(:ModuleEntry)

    sql = <<~SQL
      WITH mapping_detail AS (
        SELECT DISTINCT TRIM(t.fco_id) AS fco_id, TRIM(t.fco_name) AS fco_name,
          TRIM(t.main_activity_name) AS main_activity_name, f.farmer_id
        FROM target_mappings t
        CROSS JOIN LATERAL (
          SELECT TRIM(value) AS farmer_id
          FROM jsonb_array_elements_text(COALESCE(NULLIF(TRIM(t.afl_ids), '')::jsonb, '[]'::jsonb))
        ) f
        WHERE t.id IN (:target_ids) AND t.main_activity_name IS NOT NULL
          AND TRIM(t.main_activity_name) <> ''
          AND LOWER(TRIM(t.main_activity_name)) <> 'farmers'' training'
      ), mapping_data AS (
        SELECT TRIM(t.fco_id) AS fco_id, TRIM(t.fco_name) AS fco_name,
          TRIM(t.main_activity_name) AS main_activity_name,
          COUNT(DISTINCT md.farmer_id) AS mapped_farmer
        FROM target_mappings t
        LEFT JOIN mapping_detail md ON md.fco_id = TRIM(t.fco_id)
          AND LOWER(TRIM(md.main_activity_name)) = LOWER(TRIM(t.main_activity_name))
        WHERE t.id IN (:target_ids) AND t.main_activity_name IS NOT NULL
          AND TRIM(t.main_activity_name) <> ''
          AND LOWER(TRIM(t.main_activity_name)) <> 'farmers'' training'
        GROUP BY TRIM(t.fco_id), TRIM(t.fco_name), TRIM(t.main_activity_name)
      ), achievement_detail AS (
        SELECT DISTINCT LOWER(TRIM((m.data::jsonb)->>'fco_name')) AS fco_key,
          TRIM((m.data::jsonb)->>'main_activity') AS main_activity_name, f.farmer_id
        FROM (#{ModuleMirror.projection_scope(slugs: OTHER_TARGET_MODULE_SLUGS).to_sql}) m
        CROSS JOIN LATERAL (
          SELECT TRIM(value) AS farmer_id
          FROM jsonb_array_elements_text(COALESCE((m.data::jsonb)->'selected_farmer_ids', '[]'::jsonb))
        ) f
        WHERE LOWER(TRIM((m.data::jsonb)->>'month')) IN (
          SELECT DISTINCT LOWER(TRIM(month_name)) FROM target_mappings WHERE id IN (:target_ids)
        ) AND (m.data::jsonb)->>'main_activity' IS NOT NULL
          AND TRIM((m.data::jsonb)->>'main_activity') <> ''
          AND LOWER(TRIM((m.data::jsonb)->>'main_activity')) <> 'farmers'' training'
      ), achievement_data AS (
        SELECT fco_key, main_activity_name, COUNT(DISTINCT farmer_id) AS achievement_farmer
        FROM achievement_detail GROUP BY fco_key, main_activity_name
      )
      SELECT md.fco_id, md.fco_name, md.main_activity_name,
        md.mapped_farmer, COALESCE(ad.achievement_farmer, 0) AS achievement_farmer,
        GREATEST(md.mapped_farmer - COALESCE(ad.achievement_farmer, 0), 0) AS pending_farmer,
        ROUND(COALESCE(ad.achievement_farmer, 0) * 100.0 / NULLIF(md.mapped_farmer, 0), 2) AS achievement_percentage,
        (SELECT COUNT(DISTINCT farmer_id) FROM mapping_detail) AS distinct_mapped_farmer
      FROM mapping_data md
      LEFT JOIN achievement_data ad ON (
        ad.fco_key = LOWER(TRIM(md.fco_name)) OR
        ad.fco_key = LOWER('FCO-C ' || TRIM(md.fco_name))
      ) AND LOWER(TRIM(ad.main_activity_name)) = LOWER(TRIM(md.main_activity_name))
      ORDER BY md.fco_name, md.main_activity_name
    SQL

    ActiveRecord::Base.connection.exec_query(
      ActiveRecord::Base.send(:sanitize_sql_array, [sql, { target_ids: target_ids }])
    ).to_a
  end
  # The CC and JJ Work Status card used to list two hard-coded FCOs. Names now
  # come from the data so every FCO the report returns is shown.
  def dashboard_fco_names
    names = {}
    if model_ready?(:TargetMapping)
      TargetMapping.where.not(fco_id: nil).distinct.pluck(:fco_id, :fco_name).each do |id, name|
        names[id.to_s] = name.presence if names[id.to_s].blank?
      end
    end
    if model_ready?(:Afl)
      Afl.where.not(fco_id: nil).distinct.pluck(:fco_id, :fco).each do |id, name|
        names[id.to_s] = name.presence if names[id.to_s].blank?
      end
    end
    names
  end

  def dashboard_target_assignment_key(target, group_key_counts = nil)
    group_key = target.mapping_group_key.to_s.strip if target.respond_to?(:mapping_group_key)
    # Most persisted target mappings do not have a mapping_group_key.  In that
    # normal case the fallback key below is all that is used, so loading every
    # mapping in the system merely to calculate an empty tally is unnecessary.
    # This was especially costly on the payment pages, where it turned a
    # record-local comparison into an unbounded TargetMapping + VRP load.
    #
    # Keep the grouping rule exactly the same when a group key does exist.
    if group_key.present?
      group_key_counts ||= dashboard_target_mapping_group_key_counts(dashboard_target_mappings)
      return [:mapping_group_key, group_key] if group_key_counts[group_key].to_i > 1
    end

    dashboard_target_assignment_signature(target) + [
      normalize_dashboard_text(target.main_activity_name),
      normalize_dashboard_text(target.activity_name)
    ]
  end

  # A submission saves every one of its sub activities in the same moment, and
  # updating it re-saves them all again, so updated_at is what ties a batch
  # together — created_at drifts once a sub activity is added later.
  DASHBOARD_TARGET_BATCH_WINDOW = 10.seconds

  def dashboard_target_batch_keys(targets)
    Array(targets).group_by { |target| dashboard_target_batch_signature(target) }
      .each_with_object({}) do |(signature, records), keys|
        records
          .sort_by { |target| dashboard_target_batch_time(target) }
          .slice_when { |previous, current| dashboard_target_batch_time(current) - dashboard_target_batch_time(previous) > DASHBOARD_TARGET_BATCH_WINDOW }
          .each_with_index do |batch, index|
            batch.each { |target| keys[target.id] = [:target_batch, signature, index] }
          end
      end
  end

  # The assignment signature minus the sub activity: everything that must match
  # for two records to have come from the same submission.
  def dashboard_target_batch_signature(target)
    dashboard_target_assignment_signature(target) + [normalize_dashboard_text(target.main_activity_name)]
  end

  def dashboard_target_batch_time(target)
    target.updated_at || target.created_at || Time.zone.at(0)
  end

  # training_record_target_assignment_matches? compares one target's signature
  # against every target a training record names, so this is rebuilt O(targets
  # x mappings) times while a bill list renders - on 271 targets it ran 352,891
  # times and accounted for most of that screen's Ruby time. The value is a pure
  # function of the target's own columns, which do not change while a request
  # renders, so it is memoised per target the same way target_farmer_ids is.
  def dashboard_target_assignment_signature(target)
    @dashboard_target_assignment_signature_cache ||= {}
    cache_key = target.respond_to?(:id) && target.id.present? ? target.id : target.object_id
    return @dashboard_target_assignment_signature_cache[cache_key] if @dashboard_target_assignment_signature_cache.key?(cache_key)

    @dashboard_target_assignment_signature_cache[cache_key] = build_dashboard_target_assignment_signature(target)
  end

  def build_dashboard_target_assignment_signature(target)
    [
      target.vrp_id,
      target.fco_name.presence || target.fco_id,
      target.ics_name.presence || target.ics_id,
      target.village_name.presence || target.village_id,
      target.month_name,
      target.completion_date,
      target.opg_training_target.to_s,
      target.week_wise_opg_target.to_s,
      target.input_demo_inm_target.to_s,
      target.input_demo_pm_target.to_s,
      target.ffs_target.to_s,
      Array(target.afl_ids).map(&:to_s).reject(&:blank?).sort
    ]
  end

  def dashboard_target_mapping_group_key_counts(targets)
    targets = Array(targets)
    @dashboard_target_mapping_group_key_counts_cache ||= {}
    cache_key = targets.map { |target| target.respond_to?(:id) ? target.id : target.object_id }.join(":")
    return @dashboard_target_mapping_group_key_counts_cache[cache_key] if @dashboard_target_mapping_group_key_counts_cache.key?(cache_key)

    @dashboard_target_mapping_group_key_counts_cache[cache_key] = targets.filter_map do |target|
      target.mapping_group_key.to_s.strip.presence if target.respond_to?(:mapping_group_key)
    end.tally
  end

  def dashboard_reports
    targets = @filtered_targets || dashboard_target_mappings
    hierarchy_summary = user_hierarchy_dashboard_summary

    reports = [
      {
        title: "VRP Target Summary",
        headers: ["Month", "Targets", "Target Quantity"],
        rows: dashboard_target_summary_rows(targets)
      },
      {
        title: "Live Clock",
        clock: true
      }
    ]

    reports.insert(0, user_hierarchy_dashboard_report(hierarchy_summary)) if hierarchy_summary[:total].positive?
    if admin_dashboard_user?
      reports.insert(0, vrp_assigned_target_report.merge(collapsible: true, collapsed: true))
      reports.insert(0, vrp_declaration_acceptance_report.merge(collapsible: true, collapsed: true))
    end
    reports
  end

  def dashboard_card(title, value, caption, path = nil)
    {
      title: title,
      value: value,
      caption: caption,
      path: path.presence || dashboard_path
    }
  end

  def dashboard_group_card(title, items, style: nil)
    {
      title: title,
      items: items,
      style: style
    }
  end

  def dashboard_bill_approved?(record)
    jeevika_bill_status_label(record).to_s.downcase.include?("final approved")
  end

  def dashboard_bill_pending?(record)
    status = jeevika_bill_status_label(record).to_s
    return false unless status.downcase.include?("pending")
    return true if admin_dashboard_user?

    jeevika_bill_current_approver?(record)
  end

  def weekly_activity_target_status_cards(targets, month_name: nil, fcoc_name: nil, week_number: nil, include_activity_filters: true, participation_counts: nil)
    if week_number.blank? && !weekly_activity_other_targets?(targets)
      participation_counts ||= training_participation_dashboard_counts(
        month_name: month_name,
        fcoc_name: fcoc_name,
        records: dashboard_training_participation_records(month_name: month_name, fcoc_name: fcoc_name)
      )
      target_quantity = participation_counts[:total]
      completed_quantity = participation_counts[:green]
      partial_quantity = participation_counts[:yellow]
      pending_quantity = participation_counts[:red]
    else
      rows = weekly_activity_target_farmer_status_rows(targets, month_name: month_name, fcoc_name: fcoc_name, week_number: week_number)
      totals = weekly_activity_target_status_counts_for_rows(rows)
      target_quantity = training_mapped_farmer_distinct_count_for_participation(
        month_name: month_name,
        fcoc_name: fcoc_name,
        targets: targets
      )
      completed_quantity = totals[:green]
      partial_quantity = totals[:yellow]
      pending_quantity = totals[:red]
    end
    filter_params = dashboard_weekly_report_filter_params
    filter_params.except!(:activity, :training_sub_activity) unless include_activity_filters
    filter_params.delete(:training_month)
    filter_params[:training_month] = month_name if month_name.present?
    filter_params[:training_fcoc] = fcoc_name if fcoc_name.present?

    filter_params[:week] = week_number if week_number.present?

    [
      {
        status: "total",
        title: "Target Assigned",
        value: target_quantity.to_i,
        caption: "Distinct mapped farmers.",
        path: nil
      },
      {
        status: "green",
        title: "1+ Trainings",
        value: completed_quantity.to_i,
        caption: "Farmer attended more than 1 training.",
        path: nil
      },
      {
        status: "yellow",
        title: "Only 1 Training",
        value: partial_quantity.to_i,
        caption: "Farmer attended only 1 training.",
        path: nil
      },
      {
        status: "red",
        title: "No Training",
        value: pending_quantity.to_i,
        caption: "Farmer not attended training. Missing training.",
        path: nil
      }
    ]
  end

  def filter_weekly_activity_targets(targets, activity: nil, sub_activity: nil, fcoc: nil)
    filtered_targets = Array(targets)
    if activity.present?
      selected_activity = normalize_dashboard_text(activity)
      filtered_targets = filtered_targets.select do |target|
        dashboard_training_activity_text_matches?(selected_activity, normalize_dashboard_text(target.main_activity_name)) ||
          dashboard_training_activity_text_matches?(selected_activity, normalize_dashboard_text(target.activity_name)) ||
          dashboard_training_activity_text_matches?(normalize_dashboard_text(target.main_activity_name), selected_activity) ||
          dashboard_training_activity_text_matches?(normalize_dashboard_text(target.activity_name), selected_activity)
      end
    end
    if sub_activity.present?
      selected_sub_activity = normalize_dashboard_text(sub_activity)
      filtered_targets = filtered_targets.select do |target|
        normalize_dashboard_text(target.activity_name) == selected_sub_activity
      end
    end
    if fcoc.present?
      filtered_targets = filtered_targets.select do |target|
        training_target_matches_fcoc?(target, fcoc)
      end
    end
    filtered_targets
  end

  def weekly_activity_target_status_totals(targets, week_number: nil)
    weekly_activity_target_groups(targets).each_with_object({ target: 0.0, completed: 0.0, pending: 0.0 }) do |group, totals|
      assigned_ids = group.flat_map { |target| target_farmer_ids(target) }.map(&:to_s).reject(&:blank?).uniq
      if week_number.present?
        index = week_number - 1
        target_quantity = group.map { |target| Array(target.weekly_target_values)[index].to_f }.max.to_f
        completed_ids = unique_training_farmer_ids(group.flat_map do |target|
          Array(training_weekly_achievement_farmer_ids(target, target_farmer_ids(target)))[index] || []
        end) & assigned_ids
      else
        target_quantity = assigned_ids.any? ? assigned_ids.size.to_f : group.map { |target| weekly_activity_target_quantity(target) }.max.to_f
        completed_ids = unique_training_farmer_ids(group.flat_map do |target|
          completed_training_farmer_ids_for(target, target_farmer_ids(target))
        end) & assigned_ids
      end
      completed_quantity = [completed_ids.size.to_f, target_quantity].min
      totals[:target] += target_quantity
      totals[:completed] += completed_quantity
      totals[:pending] += [target_quantity - completed_quantity, 0].max
    end
  end

  def dashboard_weekly_activity_summary_totals(targets, participation_counts, week_number: nil)
    return weekly_activity_target_status_totals(targets, week_number: week_number) if week_number.present?
    return weekly_activity_target_status_totals(targets, week_number: week_number) if weekly_activity_other_targets?(targets)

    {
      target: participation_counts[:total].to_f,
      completed: participation_counts[:green].to_f + participation_counts[:yellow].to_f,
      pending: participation_counts[:red].to_f
    }
  end

  def weekly_activity_target_groups(targets)
    Array(targets).group_by do |target|
      dashboard_target_assignment_key(target) + [
        normalize_dashboard_text(target.main_activity_name),
        normalize_dashboard_text(target.activity_name)
      ]
    end.values
  end

  def weekly_activity_target_quantity(target)
    [
      target.target_quantity.to_f,
      target.farmer_count.to_f,
      Array(target.weekly_target_values).sum(&:to_f)
    ].max
  end

  def dashboard_weekly_report_filter_params
    params_hash = {
      training_month: params[:month].presence || params[:training_month].presence,
      main_activity: params[:main_activity].presence || @dashboard_main_activity_filter_value.presence,
      activity: params[:activity].presence || params[:main_activity].presence || @dashboard_main_activity_filter_value.presence,
      training_sub_activity: params[:training_sub_activity].presence || params[:sub_activity].presence,
      training_fcoc: params[:weekly_target_fcoc].presence || params[:fcoc].presence,
      week: params[:weekly_target_week].presence,
      cluster_incharge: params[:cluster_incharge].presence,
      post: params[:post].presence,
      vrp_id: params[:vrp_id].presence
    }.compact_blank
    params_hash[:fco_id] = dashboard_visible_fco_ids if params_hash[:training_fcoc].blank? && !dashboard_global_view_user? && dashboard_visible_fco_ids.any?
    params_hash
  end

  def weekly_activity_target_farmer_status_rows(targets, month_name: nil, fcoc_name: nil, week_number: nil)
    targets = Array(targets)
    if weekly_activity_other_targets?(targets)
      other_targets, training_targets = weekly_activity_partition_targets(targets)
      other_rows = weekly_activity_other_target_status_rows(other_targets, week_number: week_number)
      return other_rows if training_targets.blank?

      return other_rows + weekly_activity_target_farmer_status_rows(
        training_targets,
        month_name: month_name,
        fcoc_name: fcoc_name,
        week_number: week_number
      )
    end

    records = dashboard_training_participation_records(month_name: month_name, fcoc_name: fcoc_name)
    rows = training_participation_population_rows(
      month_name: month_name,
      fcoc_name: fcoc_name,
      records: records,
      targets: targets,
      week_number: week_number
    )
    week_label = week_number.present? ? "Week #{week_number}" : "All Weeks"

    rows.map do |row|
      assigned_count = row[:assigned_activity_count].to_i
      completed_count = row[:completed_activity_count].to_i
      progress_percent = assigned_count.positive? ? ((completed_count.to_f / assigned_count) * 100).round : 0
      status_class = row[:status].to_s
      target_quantity = 1
      completed_quantity = %w[green yellow].include?(status_class) ? 1 : 0
      pending_quantity = status_class == "red" ? 1 : 0

      row.merge(
        week: week_label,
        month: row[:months],
        completion_date: "-",
        vrp: row[:vrp],
        main_activity: row[:main_activities],
        sub_activity: row[:sub_activities],
        fco: row[:fcoc],
        cluster_incharge: row[:cluster_incharge],
        post: row[:jeevika_jankar_name],
        target_owner: row[:jeevika_jankar_name],
        registered_by: row[:registered_by],
        target_quantity: target_quantity,
        completed_quantity: completed_quantity,
        pending_quantity: pending_quantity,
        progress_percent: progress_percent,
        status_class: status_class,
        status_label: training_target_status_label(status_class),
        training_register_urls: row[:training_register_urls],
        training_photo_urls: row[:training_photo_urls]
      )
    end
  end

  def weekly_activity_other_targets?(targets)
    Array(targets).any? { |target| weekly_activity_other_target?(target) }
  end

  def weekly_activity_partition_targets(targets)
    Array(targets).partition { |target| weekly_activity_other_target?(target) }
  end

  def weekly_activity_other_target?(target)
    activity_settings = jeevika_jankar_main_activity_settings
    sub_activity_settings = jeevika_jankar_sub_activity_settings(activity_settings)
    setting = jeevika_jankar_activity_setting_for(target, activity_settings, sub_activity_settings)
    setting.present? && !training_main_activity_type?(setting[:main_activity_type])
  end

  def weekly_activity_other_target_status_rows(targets, week_number: nil)
    week_label = week_number.present? ? "Week #{week_number}" : "All Weeks"
    achievement_index = approved_other_target_achievement_index

    Array(targets).filter_map do |target|
      farmer_ids = target_farmer_ids(target)
      weekly_targets = target.respond_to?(:weekly_target_values) ? target.weekly_target_values.map(&:to_f) : [0, 0, 0, 0]
      target_quantity = if week_number.present?
        weekly_targets[week_number.to_i - 1].to_f
      else
        farmer_ids.size.nonzero? || target.target_quantity.to_f
      end
      target_quantity = target.target_quantity.to_f if target_quantity.to_f.zero? && week_number.blank?
      next if target_quantity.to_f.zero?

      achievement = weekly_other_target_achievement_for(target, achievement_index[target.id.to_s], week_number: week_number)
      completed_quantity = [achievement.to_f, target_quantity.to_f].min
      pending_quantity = [target_quantity.to_f - completed_quantity, 0].max
      status_class = if target_quantity.to_f.positive? && completed_quantity >= target_quantity.to_f
        "green"
      elsif completed_quantity.positive?
        "yellow"
      else
        "red"
      end

      {
        week: week_label,
        farmer_id: "-",
        farmer_name: "-",
        father_name: nil,
        mobile_no: nil,
        tracenet_no: nil,
        khasara_no: nil,
        ics: target_ics_label(target).presence || "-",
        village: target_village_label(target).presence || "-",
        vrp: target.vrp&.name.presence || "-",
        month: target.month_name.presence || "-",
        completion_date: target.completion_date&.strftime("%d-%m-%Y") || "-",
        main_activity: target.main_activity_name.presence || "-",
        sub_activity: target.activity_name.presence || "-",
        fco: target.fco_name.presence || target.fco_id.presence || "-",
        cluster_incharge: target.vrp&.cluster_incharge.presence || "-",
        post: target.vrp&.name.presence || "-",
        target_owner: target.vrp&.name.presence || "-",
        registered_by: target_mapping_registered_by_name(target),
        target_quantity: target_quantity,
        completed_quantity: completed_quantity,
        pending_quantity: pending_quantity,
        progress_percent: target_quantity.to_f.positive? ? ((completed_quantity / target_quantity.to_f) * 100).round : 0,
        status_class: status_class,
        status_label: training_target_status_label(status_class),
        training_register_urls: [],
        training_photo_urls: []
      }
    end
  end

  def weekly_other_target_achievement_for(target, achievement, week_number: nil)
    return 0.0 if achievement.blank?
    return achievement[:achievement].to_f if week_number.blank?

    dates = achievement[:achieved_at].to_s.split(",").map { |date| parse_module_date(date.strip) }.compact
    return 0.0 if dates.blank?

    dates.any? { |date| [((date.day - 1) / 7) + 1, 4].min == week_number.to_i } ? achievement[:achievement].to_f : 0.0
  end

  def weekly_activity_target_status_counts_for_rows(rows)
    Array(rows).each_with_object({ green: 0.0, yellow: 0.0, red: 0.0, total: 0.0 }) do |row, counts|
      counts[:total] += row[:target_quantity].to_f
      status = row[:status_class].to_s.to_sym
      next unless counts.key?(status)

      counts[status] += if status == :green
        row[:completed_quantity].to_f
      elsif status == :yellow
        row[:completed_quantity].to_f
      elsif status == :red
        row[:pending_quantity].to_f
      else
        0.0
      end
    end
  end

  def weekly_progress_export_value(row, index)
    achieved = Array(row[:weekly_achievements])[index].to_f
    target = Array(row[:weekly_targets])[index].to_f
    "#{dashboard_quantity(achieved)} / #{dashboard_quantity(target)}"
  end

  def dashboard_participation_targets
    if vrp_login_user?
      current_vrp_record.present? ? vrp_dashboard_targets(current_vrp_record) : []
    else
      dashboard_target_mappings
    end
  end

  def training_participation_targets_for_dashboard(month_name: nil, fcoc_name: nil, main_activity_name: nil, sub_activity_name: nil)
    @training_participation_targets_cache ||= {}
    cache_key = [normalize_dashboard_text(month_name), normalize_dashboard_text(fcoc_name), normalize_dashboard_text(main_activity_name), normalize_dashboard_text(sub_activity_name)]
    return @training_participation_targets_cache[cache_key] if @training_participation_targets_cache.key?(cache_key)

    targets = dashboard_participation_targets
    targets = training_participation_active_vrp_targets(targets)
    targets = dashboard_targets_for_month(targets, month_name) if month_name.present?
    if fcoc_name.present?
      targets = Array(targets).select { |target| training_target_matches_fcoc?(target, fcoc_name) }
    end
    if main_activity_name.present?
      normalized_main_activity = normalize_dashboard_text(main_activity_name)
      targets = Array(targets).select { |target| normalize_dashboard_text(target.main_activity_name) == normalized_main_activity }
    end
    if sub_activity_name.present?
      normalized_sub_activity = normalize_dashboard_text(sub_activity_name)
      targets = Array(targets).select { |target| normalize_dashboard_text(target.activity_name) == normalized_sub_activity }
    end
    @training_participation_targets_cache[cache_key] = targets
  end

  def training_participation_active_vrp_targets(targets)
    Array(targets).select do |target|
      vrp = target.respond_to?(:vrp) ? target.vrp : nil
      dashboard_vrp_active_for_requirement?(vrp)
    end
  end

  def dashboard_training_participation_records(month_name: nil, main_activity_name: nil, sub_activity_name: nil, fcoc_name: nil)
    return [] unless model_ready?(:ModuleEntry)

    @dashboard_training_participation_records_cache ||= {}
    cache_key = [normalize_dashboard_text(month_name), normalize_dashboard_text(main_activity_name), normalize_dashboard_text(sub_activity_name), normalize_dashboard_text(fcoc_name)]
    return @dashboard_training_participation_records_cache[cache_key] if @dashboard_training_participation_records_cache.key?(cache_key)

    targets = training_participation_targets_for_dashboard(month_name: month_name, fcoc_name: fcoc_name, main_activity_name: main_activity_name, sub_activity_name: sub_activity_name)
    farmer_ids = training_participation_valid_farmer_ids_for_targets(targets)
    records = active_module_records_scope("training-form").order(created_at: :desc)
    if month_name.present?
      records = records.where("LOWER(BTRIM(data::jsonb ->> 'month')) = ?", month_name.to_s.strip.downcase)
    end
    records = training_record_scope_for_farmer_ids(records, farmer_ids) if farmer_ids.any?
    records = records
      .select { |record| training_record_countable?(record) }
      .select { |record| module_record_visible_for_current_context?(record) }
      .select { |record| training_record_main_activity_type?(record) }
      .select { |record| training_record_selected_farmer_ids(record).any? }
      .select { |record| month_name.blank? || normalize_dashboard_text(training_record_month_name(record)) == normalize_dashboard_text(month_name) }
      .select { |record| main_activity_name.blank? || normalize_dashboard_text(training_summary(record)[:training_topic]) == normalize_dashboard_text(main_activity_name) }
      .select { |record| sub_activity_name.blank? || normalize_dashboard_text(training_summary(record)[:training_subject]) == normalize_dashboard_text(sub_activity_name) }
      .select { |record| fcoc_name.blank? || training_record_matches_fcoc?(record, fcoc_name) }

    if vrp_login_user?
      vrp = current_vrp_record
      records = vrp ? records.select { |record| training_record_matches_vrp?(record, vrp) } : []
    end

    if @filtered_vrps.present?
      # The previous loop compared every training record with every visible JJ.
      # Both sides use the exact same normalized owner identifiers, therefore a
      # record is visible iff one of its identifiers is in the union of visible
      # JJ identifiers. Build that union once instead of repeating O(records ×
      # JJs) comparisons; this does not alter ownership or staff visibility.
      visible_owner_values = training_vrp_owner_value_set(@filtered_vrps)
      records = records.select do |record|
        training_record_matches_owner_values?(record, visible_owner_values)
      end
    end

    preload_training_target_mappings_for_records!(records)
    @dashboard_training_participation_records_cache[cache_key] = records
  end

  def training_record_scope_for_farmer_ids(scope, farmer_ids)
    farmer_ids = Array(farmer_ids).map(&:to_s).reject(&:blank?).uniq
    return scope if farmer_ids.blank?

    scope.where(
      "EXISTS (
        SELECT 1
        FROM jsonb_array_elements_text(data::jsonb -> 'selected_farmer_ids') AS selected_farmer(value)
        WHERE selected_farmer.value IN (?)
      )",
      farmer_ids
    )
  end

  def training_afl_farmer_rows_for_participation(month_name: nil, fcoc_name: nil)
    return [] unless model_ready?(:Afl)

    @training_afl_farmer_rows_cache ||= {}
    cache_key = [normalize_dashboard_text(month_name), normalize_dashboard_text(fcoc_name)]
    return @training_afl_farmer_rows_cache[cache_key] if @training_afl_farmer_rows_cache.key?(cache_key)

    targets = training_participation_targets_for_dashboard(
      month_name: month_name,
      fcoc_name: fcoc_name
    )

    assigned_farmer_ids = training_participation_valid_farmer_ids_for_targets(targets)
    return [] if assigned_farmer_ids.blank?

    # Participation belongs to the farmers assigned to the visible VRPs.
    farmer_scope = Afl.where(id: assigned_farmer_ids)
    assignments_by_farmer_key = Hash.new do |hash, key|
      hash[key] = {
        assigned_activity_keys: [],
        main_activities: [],
        sub_activities: [],
        months: [],
        vrp: []
      }
    end
    targets.each do |target|
      training_participation_target_farmer_ids(target).each do |farmer_id|
        farmer_key = training_participation_target_farmer_key(farmer_id)
        assignments_by_farmer_key[farmer_key][:assigned_activity_keys] |= training_participation_target_activity_keys(target)
        assignments_by_farmer_key[farmer_key][:main_activities] |= [target.main_activity_name.to_s.strip].reject(&:blank?)
        assignments_by_farmer_key[farmer_key][:sub_activities] |= [target.activity_name.to_s.strip].reject(&:blank?)
        assignments_by_farmer_key[farmer_key][:months] |= [target.month_name.to_s.strip].reject(&:blank?)
        assignments_by_farmer_key[farmer_key][:vrp] |= [target.vrp&.name.to_s.strip].reject(&:blank?)
      end
    end

    rows = farmer_scope.order(:id).each_with_object({}) do |farmer, rows_by_key|
      farmer_key = training_participation_target_farmer_key(farmer.id)
      rows_by_key[farmer_key] ||= {
        farmer_key: farmer_key,
        farmer_id: farmer.id.to_s,
        source_farmer_ids: [],
        farmer_name: dashboard_text_value(farmer.farmer_name).presence || "Farmer ##{farmer.id}",
        father_name: dashboard_text_value(farmer.father_name),
        mobile_no: dashboard_text_value(farmer.mobile_no),
        tracenet_no: dashboard_text_value(farmer.tracenet_no),
        khasara_no: dashboard_text_value(farmer.khasara_no),
        ics: dashboard_text_value(farmer.ics_name).presence || dashboard_text_value(farmer.ics_id).presence || "-",
        village: dashboard_text_value(farmer.village_name).presence || dashboard_text_value(farmer.village_id).presence || "-",
        vrp: assignments_by_farmer_key[farmer_key][:vrp].join(", ").presence || "-",
        months: assignments_by_farmer_key[farmer_key][:months].join(", ").presence || month_name.presence || "-",
        main_activities: assignments_by_farmer_key[farmer_key][:main_activities].join(", ").presence || "-",
        sub_activities: assignments_by_farmer_key[farmer_key][:sub_activities].join(", ").presence || "-",
        attendance_count: 0,
        assigned_activity_count: assignments_by_farmer_key[farmer_key][:assigned_activity_keys].size,
        completed_activity_count: 0,
        status: "unique",
        status_label: "AFL Farmer",
        training_dates: "-",
        last_training_date: "-",
        training_register_urls: [],
        training_photo_urls: []
      }
      rows_by_key[farmer_key][:source_farmer_ids] |= [farmer.id.to_s]
    end.values.sort_by { |row| row[:farmer_name].to_s.downcase }
    @training_afl_farmer_rows_cache[cache_key] = rows
  end

  def training_participation_population_rows(month_name:, fcoc_name:, records:, targets: nil, week_number: nil)
    targets ||= training_participation_targets_for_dashboard(month_name: month_name, fcoc_name: fcoc_name)
    targets = training_participation_targets_for_week(targets, week_number) if week_number.present?
    memberships = training_participation_target_memberships(targets)
    return [] if memberships.blank?

    attendance_details = training_attendance_details_for_targets(targets, month_name: month_name, week_number: week_number)
    farmers_by_id = training_farmers_by_id(training_participation_valid_farmer_ids_for_targets(targets))

    rows = memberships.map do |membership_key, membership|
      farmer_id = membership[:farmer_id].to_s
      farmer = farmers_by_id[farmer_id]
      details = attendance_details[membership_key] || { attendance_count: 0, training_dates: "", completed_activity_keys: [] }
      assigned_activity_count = membership[:assigned_activity_count].to_i
      completed_activity_count = [Array(details[:completed_activity_keys]).size, assigned_activity_count].min
      attendance_count = details[:attendance_count].to_i

      # Green: completed > 0 AND has repeat training (attendance > 1)
      # Yellow: completed > 0 AND no repeat training
      # Red: no completed activity
      status = if membership[:pending_available] && assigned_activity_count.zero?
                 "pending"
               elsif completed_activity_count.zero?
                 "red"
               elsif attendance_count > 1
                 "green"
               else
                 "yellow"
               end
      {
        farmer_key: membership_key,
        farmer_id: farmer_id,
        source_farmer_ids: Array(membership[:source_farmer_ids].to_s.split(",")).map(&:strip).reject(&:blank?),
        farmer_name: dashboard_text_value(farmer&.farmer_name).presence || "Farmer ##{farmer_id}",
        father_name: dashboard_text_value(farmer&.father_name),
        mobile_no: dashboard_text_value(farmer&.mobile_no),
        tracenet_no: dashboard_text_value(farmer&.tracenet_no),
        khasara_no: dashboard_text_value(farmer&.khasara_no),
        ics: membership[:ics].presence || dashboard_text_value(farmer&.ics_name).presence || dashboard_text_value(farmer&.ics_id).presence || "-",
        village: membership[:village].presence || dashboard_text_value(farmer&.village_name).presence || dashboard_text_value(farmer&.village_id).presence || "-",
        vrp: membership[:vrp].presence || "-",
        fcoc: membership[:fcoc].presence || "-",
        cluster_incharge: membership[:cluster_incharge].presence || "-",
        jeevika_jankar_name: membership[:jeevika_jankar_name].presence || membership[:vrp].presence || "-",
        target_owner: membership[:jeevika_jankar_name].presence || membership[:vrp].presence || "-",
        registered_by: membership[:registered_by].presence || "-",
        months: membership[:months].presence || month_name.presence || "-",
        main_activities: membership[:main_activities].presence || "-",
        sub_activities: membership[:sub_activities].presence || "-",
        attendance_count: attendance_count,
        assigned_activity_count: assigned_activity_count,
        completed_activity_count: completed_activity_count,
        status: status,
        status_label: training_participation_status_label(status),
        training_dates: details[:training_dates].presence || "-",
        last_training_date: details[:last_training_date].presence || "-",
        training_register_urls: [],
        training_photo_urls: []
      }
    end

    rows = rows.select { |row| row[:attendance_count].to_i.positive? } if week_number.present?
    rows.sort_by { |row| [row[:status], -row[:completed_activity_count].to_i, row[:farmer_name].to_s.downcase] }
  end

  def training_participation_targets_for_week(targets, week_number)
    week_index = week_number.to_i - 1
    return Array(targets) unless (0..3).include?(week_index)

    Array(targets).select do |target|
      Array(target.weekly_target_values)[week_index].to_i.positive?
    end
  end

  # Dashboard boxes only need counts. Avoid materializing thousands of AFL
  # objects and their display hashes; the dedicated list page still builds the
  # full farmer rows when the user opens a box.
  def cached_training_participation_dashboard_counts(month_name:, fcoc_name:, week_number: nil)
    cache_key = training_participation_dashboard_counts_cache_key(month_name: month_name, fcoc_name: fcoc_name, week_number: week_number)
    return training_participation_dashboard_counts_uncached(month_name: month_name, fcoc_name: fcoc_name, week_number: week_number) if cache_key.blank?

    dashboard_read_cache.fetch(cache_key, expires_in: 30.minutes) do
      training_participation_dashboard_counts_uncached(month_name: month_name, fcoc_name: fcoc_name, week_number: week_number)
    end
  end

  def training_participation_dashboard_counts_uncached(month_name:, fcoc_name:, week_number: nil)
    participation_records = dashboard_training_participation_records(month_name: month_name, fcoc_name: fcoc_name)
    participation_records = participation_records.select { |record| training_record_week_number(record) == week_number.to_i } if week_number.present?
    participation_targets = training_participation_targets_for_dashboard(month_name: month_name, fcoc_name: fcoc_name)
    participation_targets = training_participation_targets_for_week(participation_targets, week_number) if week_number.present?
    training_participation_dashboard_counts(
      month_name: month_name,
      fcoc_name: fcoc_name,
      records: participation_records,
      targets: participation_targets,
      week_number: week_number
    )
  end

  def training_participation_dashboard_counts_cache_key(month_name:, fcoc_name:, week_number: nil)
    return unless model_ready?(:TargetMapping) && model_ready?(:ModuleEntry)

    scope_signature = [
      current_app_user&.dig("record_type"),
      current_app_user&.dig("id"),
      current_app_user&.dig("username"),
      admin_dashboard_user?,
      vrp_login_user?,
      module_mapped_vrp_scope_active? ? module_cluster_visible_vrp_id_strings.sort.join(",") : nil
    ].join(":")
    target_version = dashboard_table_version(TargetMapping)
    training_version = dashboard_module_record_version("training-form")
    afl_version = dashboard_table_version(Afl)
    vrp_version = dashboard_table_version(Vrp)

    [
      "dashboard/training-participation-counts/v6",
      normalize_dashboard_text(month_name),
      normalize_dashboard_text(fcoc_name),
      week_number.presence,
      scope_signature,
      target_version,
      training_version,
      afl_version,
      vrp_version
    ].join("/")
  rescue StandardError => e
    Rails.logger.warn("Dashboard counts cache key failed: #{e.class} - #{e.message}")
    nil
  end

  def dashboard_table_version(model_class)
    return unless model_ready?(model_class.name)

    dashboard_read_cache.fetch(["dashboard/table-version", model_class.table_name], expires_in: 1.minute) do
      version = model_class.pick(Arel.sql("COUNT(*)"), Arel.sql("COALESCE(MAX(id), 0)"), Arel.sql("COALESCE(EXTRACT(EPOCH FROM MAX(updated_at))::bigint, 0)"))
      version.join(":")
    end
  end

  def dashboard_module_record_version(module_slug)
    return unless model_ready?(:ModuleEntry)

    dashboard_read_cache.fetch(["dashboard/module-record-version", module_slug], expires_in: 1.minute) do
      version = ModuleMirror.read_scope(module_slug).pick(Arel.sql("COUNT(*)"), Arel.sql("COALESCE(MAX(id), 0)"), Arel.sql("COALESCE(EXTRACT(EPOCH FROM MAX(updated_at))::bigint, 0)"))
      version.join(":")
    end
  end

  def dashboard_read_cache
    Rails.env.test? ? Rails.cache : DASHBOARD_READ_MEMORY_CACHE
  end

  # Kept here because the same participation counts are shown on both the
  # dashboard and the Farmer 360/report routes. DashboardReportsController
  # overrides this with the identical request-local instance.
  def dashboard_sql_cache
    @dashboard_sql_cache ||= DashboardSqlCache.new
  end

  def training_participation_dashboard_counts(month_name:, fcoc_name:, records:, targets: nil, week_number: nil)
    targets ||= training_participation_targets_for_dashboard(month_name: month_name, fcoc_name: fcoc_name)
    targets = training_participation_targets_for_week(targets, week_number) if week_number.present?
    sql_counts = training_participation_dashboard_counts_from_sql(month_name: month_name, fcoc_name: fcoc_name, targets: targets) if week_number.blank?
    return sql_counts if sql_counts.present?

    if week_number.present?
      rows = training_participation_population_rows(
        month_name: month_name,
        fcoc_name: fcoc_name,
        records: records,
        targets: targets,
        week_number: week_number
      )

      return {
        green: rows.count { |row| row[:status] == "green" },
        yellow: rows.count { |row| row[:status] == "yellow" },
        red: rows.count { |row| row[:status] == "red" },
        pending: 0,
        completed: rows.count { |row| row[:status] == "green" },
        completed_target_map_total: rows.sum { |row| row[:completed_activity_count].to_i },
        registered_farmer_total: training_registered_afl_farmer_count_for_participation(targets, fcoc_name: fcoc_name),
        total: rows.size,
        target_map_total: rows.sum { |row| row[:assigned_activity_count].to_i }
      }
    end

    memberships = training_participation_target_memberships(targets)
    mapped_farmer_total = training_mapped_farmer_distinct_count_for_participation(
      month_name: month_name,
      fcoc_name: fcoc_name,
      targets: targets
    )
    if memberships.blank?
      counts = { green: 0, yellow: 0, red: 0, pending: 0, completed: 0, total: 0 }
      counts[:registered_farmer_total] = training_registered_afl_farmer_count_for_participation(targets, fcoc_name: fcoc_name)
      counts[:target_map_total] = 0
      counts[:completed_target_map_total] = 0
      counts[:total] = mapped_farmer_total
      return counts
    end

    completed_activity_keys = Hash.new { |hash, key| hash[key] = [] }
    attendance_record_ids = Hash.new { |hash, key| hash[key] = Set.new }
    target_sets = Array(targets).filter_map do |target|
      farmer_ids = training_participation_target_farmer_ids(target)
      farmer_ids.blank? ? nil : [target, farmer_ids]
    end
    target_sets_by_farmer_id = Hash.new { |hash, key| hash[key] = [] }
    target_sets.each do |target_set|
      _target, farmer_ids = target_set
      farmer_ids.each { |farmer_id| target_sets_by_farmer_id[farmer_id.to_s] << target_set }
    end

    Array(records).each do |record|
      selected_farmer_ids = training_record_selected_farmer_ids(record)
      candidate_target_sets = selected_farmer_ids.flat_map { |farmer_id| target_sets_by_farmer_id[farmer_id.to_s] }.uniq
      candidate_target_sets.each do |target, farmer_ids|
        next unless training_record_matches_dashboard_target?(record, target, farmer_ids)

        (selected_farmer_ids & farmer_ids).each do |farmer_id|
          farmer_key = training_participation_target_farmer_key(farmer_id)
          membership_key = training_participation_membership_key(farmer_key, target.month_name)
          attendance_record_ids[membership_key] << record.id.to_s
          completed_activity_keys[membership_key] |= training_record_completed_activity_keys_for_target(record, target)
        end
      end
    end

    counts = {
      green: 0,
      yellow: 0,
      red: 0,
      pending: 0,
      completed: 0,
      completed_target_map_total: 0,
      registered_farmer_total: training_registered_afl_farmer_count_for_participation(targets, fcoc_name: fcoc_name),
      total: mapped_farmer_total,
      target_map_total: memberships.values.sum { |membership| membership[:assigned_activity_count].to_i }
    }
    memberships.each do |membership_key, membership|
      assigned_count = membership[:assigned_activity_count].to_i
      completed_count = [completed_activity_keys[membership_key].size, assigned_count].min
      attendance_count = attendance_record_ids[membership_key].size
      counts[:completed_target_map_total] += completed_count

      # Green: completed at least 1 activity AND has repeat training (attended >1 times)
      # Yellow: completed at least 1 activity but NO repeat training
      # Red: no completed activity at all
      status = if membership[:pending_available] && assigned_count.zero?
                 "pending"
               elsif completed_count.zero?
                 "red"
               elsif attendance_count > 1
                 "green"
               else
                 "yellow"
               end
      counts[status.to_sym] += 1 if counts.key?(status.to_sym)
    end
    counts
  end

  def training_participation_dashboard_counts_from_sql(month_name:, fcoc_name:, targets:)
    return nil unless model_ready?(:TargetMapping) && model_ready?(:ModuleEntry)

    target_conditions = ["j.value <> ''"]
    target_binds = {}

    if month_name.present?
      target_conditions << "LOWER(TRIM(t.month_name)) = :participation_month"
      target_binds[:participation_month] = normalize_dashboard_text(month_name)
    end

    if fcoc_name.present?
      fco_values = training_fcoc_filter_values(fcoc_name)
      target_conditions << "(LOWER(BTRIM(t.fco_name)) IN (:participation_fco_values) OR LOWER(BTRIM(t.fco_id)) IN (:participation_fco_values) OR LOWER(BTRIM(v.fcoc)) IN (:participation_fco_values))"
      target_binds[:participation_fco_values] = fco_values
    end

    if vrp_login_user? && current_vrp_record.present?
      target_conditions << "t.vrp_id = :participation_vrp_id"
      target_binds[:participation_vrp_id] = current_vrp_record.id
    elsif dashboard_agronomics_login? && dashboard_registered_vrp_ids_for_current_user.any?
      target_conditions << "t.vrp_id IN (:participation_vrp_ids)"
      target_binds[:participation_vrp_ids] = dashboard_registered_vrp_ids_for_current_user
    end

    # training_records conditions: only training-form with main_activity_type='training' and main_activity='farmers'' training'
    training_conditions = [
      "mr.module_slug = 'training-form'",
      "LOWER(TRIM(COALESCE(mr.data::jsonb ->> 'main_activity_type', ''))) = 'training'",
      "(LOWER(TRIM(COALESCE(mr.data::jsonb ->> 'main_activity', ''))) = 'farmers'' training' OR (jsonb_typeof(mr.data::jsonb -> 'main_activity') = 'array' AND EXISTS (SELECT 1 FROM jsonb_array_elements_text(mr.data::jsonb -> 'main_activity') AS ma(activity) WHERE LOWER(TRIM(ma.activity)) = 'farmers'' training')))"
    ]
    completed_binds = {}
    if month_name.present?
      training_conditions << "LOWER(TRIM(COALESCE(mr.data::jsonb ->> 'month', ''))) = :completed_month"
      completed_binds[:completed_month] = normalize_dashboard_text(month_name)
    end

    creator_ids = dashboard_participation_completion_creator_ids
    if creator_ids.any?
      training_conditions << "COALESCE(mr.data::jsonb ->> 'created_by_id', '') IN (:completed_creator_ids)"
      completed_binds[:completed_creator_ids] = creator_ids
    end

    sql = <<~SQL.squish
      WITH assigned AS (
        SELECT DISTINCT
          t.id::text AS target_mapping_id,
          TRIM(j.value) AS afl_id
        FROM target_mappings t
        LEFT JOIN vrps v ON v.id = t.vrp_id
        CROSS JOIN LATERAL jsonb_array_elements_text(
          CASE
            WHEN jsonb_typeof(t.afl_ids::jsonb) = 'array' THEN t.afl_ids::jsonb
            ELSE jsonb_build_array(t.afl_ids::jsonb)
          END
        ) AS j(value)
        WHERE #{target_conditions.join(' AND ')}
      ),
      training_records AS (
        SELECT mr.id, mr.data::jsonb AS data
        FROM (#{ModuleMirror.read_scope("training-form").to_sql}) mr
        WHERE #{training_conditions.join(' AND ')}
      ),
      completed_raw AS (
        SELECT
          TRIM(sf.farmer_id) AS farmer_id,
          TRIM(tm.mapping_id) AS target_mapping_id,
          tr.id AS module_record_id
        FROM training_records tr
        CROSS JOIN LATERAL jsonb_array_elements_text(
          COALESCE(tr.data -> 'selected_farmer_ids', '[]'::jsonb)
        ) AS sf(farmer_id)
        CROSS JOIN LATERAL jsonb_array_elements_text(
          CASE
            WHEN jsonb_typeof(tr.data -> 'target_mapping_ids') = 'array'
              THEN tr.data -> 'target_mapping_ids'
            WHEN NULLIF(TRIM(tr.data ->> 'target_mapping_id'), '') IS NOT NULL
              THEN jsonb_build_array(TRIM(tr.data ->> 'target_mapping_id'))
            ELSE '[]'::jsonb
          END
        ) AS tm(mapping_id)
      ),
      completion_count AS (
        SELECT
          farmer_id,
          target_mapping_id,
          COUNT(DISTINCT module_record_id) AS entry_count
        FROM completed_raw
        GROUP BY farmer_id, target_mapping_id
      ),
      farmer_status AS (
        SELECT
          a.afl_id,
          COUNT(DISTINCT a.target_mapping_id) AS assigned_activity,
          COUNT(DISTINCT CASE WHEN cc.entry_count >= 1 THEN a.target_mapping_id END) AS completed_activity,
          MAX(CASE WHEN cc.entry_count > 1 THEN 1 ELSE 0 END) AS has_repeat_training
        FROM assigned a
        LEFT JOIN completion_count cc
          ON cc.farmer_id = a.afl_id
         AND cc.target_mapping_id = a.target_mapping_id
        GROUP BY a.afl_id
      )
      SELECT
        COUNT(*) AS total_mapped_farmer,
        COUNT(*) FILTER (
          WHERE completed_activity > 0
            AND has_repeat_training = 1
        ) AS green_count,
        COUNT(*) FILTER (
          WHERE completed_activity > 0
            AND has_repeat_training = 0
        ) AS yellow_count,
        COUNT(*) FILTER (
          WHERE completed_activity = 0
        ) AS red_count,
        COALESCE(SUM(assigned_activity), 0) AS target_map_total,
        COALESCE(SUM(completed_activity), 0) AS completed_target_map_total
      FROM farmer_status
    SQL

    # This is the dashboard's heaviest aggregation.  Run it through the same
    # revision-aware cache used by the other dashboard reports: it is invalidated
    # immediately when afl/target/vrp/dedicated module data changes, while a
    # repeated dashboard visit never expands the JSON arrays again.
    #
    # The lateral JSON expansion cannot be represented faithfully by the normal
    # relation builder, but `select_all` is still Active Record's database API
    # (not a separate MySQL/raw client).  The scope inside the query is the
    # dedicated `module_entry_payloads` projection, never module_records.
    statement = ActiveRecord::Base.send(
      :sanitize_sql_array,
      [sql, target_binds.merge(completed_binds)]
    )
    row = dashboard_sql_cache.select_all(statement).first || {}

    {
      green: row["green_count"].to_i,
      yellow: row["yellow_count"].to_i,
      red: row["red_count"].to_i,
      pending: row["red_count"].to_i,
      completed: row["green_count"].to_i,
      completed_target_map_total: row["completed_target_map_total"].to_i,
      registered_farmer_total: training_registered_afl_farmer_count_for_participation(targets, fcoc_name: fcoc_name),
      total: row["total_mapped_farmer"].to_i,
      target_map_total: row["target_map_total"].to_i
    }
  rescue StandardError => e
    Rails.logger.warn("Dashboard participation SQL counts failed: #{e.class} - #{e.message}")
    nil
  end

  def dashboard_participation_completion_creator_ids
    if vrp_login_user?
      dashboard_current_app_user_ids.map(&:to_s)
    elsif dashboard_agronomics_login?
      dashboard_registered_vrp_ids_for_current_user.map(&:to_s)
    else
      []
    end
  end

  def training_mapped_farmer_distinct_count_for_participation(month_name:, fcoc_name:, targets:)
    return 0 unless model_ready?(:TargetMapping)

    @training_mapped_farmer_distinct_count_cache ||= {}
    fco_ids = Array(targets).filter_map { |target| target.fco_id.to_s.strip.presence }.uniq
    fco_names = Array(targets).flat_map do |target|
      training_fcoc_filter_values(
        target.fco_name.to_s.strip.presence,
        target.vrp&.fcoc.to_s.strip.presence
      )
    end.compact_blank.uniq
    if fcoc_name.present?
      fco_names = (fco_names + training_fcoc_filter_values(fcoc_name)).compact_blank.uniq
    end

    target_ids = Array(targets).filter_map { |target| target.respond_to?(:id) ? target.id : nil }.uniq
    cache_key = [
      normalize_dashboard_text(month_name),
      fco_ids.sort.join(","),
      fco_names.sort.join(","),
      module_mapped_vrp_scope_active? ? target_ids.sort.join(",") : nil
    ].join("|")
    return @training_mapped_farmer_distinct_count_cache[cache_key] if @training_mapped_farmer_distinct_count_cache.key?(cache_key)

    conditions = ["t.afl_ids IS NOT NULL", "j.value <> ''"]
    binds = {}
    if module_mapped_vrp_scope_active? && target_ids.any?
      conditions << "t.id IN (:target_ids)"
      binds[:target_ids] = target_ids
    end
    if month_name.present?
      conditions << "LOWER(BTRIM(t.month_name)) = :month_name"
      binds[:month_name] = normalize_dashboard_text(month_name)
    end
    fcoc_conditions = []
    if fco_ids.any?
      fcoc_conditions << "t.fco_id IN (:fco_ids)"
      binds[:fco_ids] = fco_ids
    end
    if fco_names.any?
      fcoc_conditions << "(LOWER(BTRIM(t.fco_name)) IN (:fco_names) OR LOWER(BTRIM(v.fcoc)) IN (:fco_names))"
      binds[:fco_names] = fco_names.map { |name| normalize_dashboard_text(name) }.reject(&:blank?).uniq
    end
    conditions << "(#{fcoc_conditions.join(' OR ')})" if fcoc_conditions.any?

    sql = <<~SQL.squish
      SELECT COUNT(DISTINCT CASE
        WHEN LOWER(BTRIM(COALESCE(a.tracenet_no, ''))) NOT IN ('', 'null') THEN CONCAT('tracenet:', LOWER(BTRIM(a.tracenet_no)))
        ELSE CONCAT('id:', a.id::text)
      END) AS unique_farmer_count
      FROM target_mappings t
      CROSS JOIN LATERAL jsonb_array_elements_text(t.afl_ids::jsonb) AS j(value)
      JOIN afls a ON a.id::text = j.value
      LEFT JOIN vrps v ON v.id = t.vrp_id
      WHERE #{conditions.join(' AND ')}
    SQL

    sanitized_sql = ActiveRecord::Base.send(:sanitize_sql_array, [sql, binds])
    @training_mapped_farmer_distinct_count_cache[cache_key] = ActiveRecord::Base.connection.select_value(sanitized_sql).to_i
  end

  def training_registered_afl_farmer_count_for_participation(targets, fcoc_name: nil)
    return 0 unless model_ready?(:Afl)

    fco_ids = Array(targets).filter_map { |target| target.fco_id.to_s.strip.presence }.uniq
    fco_names = Array(targets).flat_map do |target|
      training_fcoc_filter_values(
        target.fco_name.to_s.strip.presence,
        target.vrp&.fcoc.to_s.strip.presence
      )
    end.compact_blank.uniq

    if fcoc_name.present?
      selected_values = training_fcoc_filter_values(fcoc_name)
      fco_names = (fco_names + selected_values).compact_blank.uniq
    end

    @training_registered_afl_count_cache ||= {}
    cache_key = [fco_ids.sort.join(","), fco_names.sort.join(",")].join("|")
    return @training_registered_afl_count_cache[cache_key] if @training_registered_afl_count_cache.key?(cache_key)

    scope = Afl.where.not(id: nil)
    if fco_ids.any? || fco_names.any?
      conditions = []
      binds = {}
      if fco_ids.any?
        conditions << "afls.fco_id IN (:fco_ids)"
        binds[:fco_ids] = fco_ids
      end
      if fco_names.any?
        conditions << "LOWER(BTRIM(afls.fco)) IN (:fco_names)"
        binds[:fco_names] = fco_names.map { |name| normalize_dashboard_text(name) }.reject(&:blank?).uniq
      end
      scope = scope.where(conditions.join(" OR "), binds)
    end

    @training_registered_afl_count_cache[cache_key] = scope.count(:id)
  end

  def training_fcoc_ids_from_param(fcoc_name)
    raw_values = Array(fcoc_name).flatten.map(&:to_s).reject(&:blank?)
    return dashboard_global_fco_ids if raw_values.blank? && dashboard_global_view_user?
    return dashboard_visible_fco_ids if raw_values.blank?

    normalized_values = training_fcoc_filter_values(raw_values)
    ids = normalized_values.select { |value| value.match?(/\A\d+\z/) }
    if model_ready?(:Afl) && normalized_values.any?
      ids.concat(
        Afl.where(
          "LOWER(BTRIM(COALESCE(fco_id, ''))) IN (:values) OR LOWER(BTRIM(COALESCE(fco, ''))) IN (:values)",
          values: normalized_values
        ).where.not(fco_id: [nil, ""]).distinct.pluck(:fco_id)
      )
    end
    ids.map { |value| value.to_s.strip.downcase }.reject(&:blank?).uniq
  end

  # FCO id -> name straight from the AFL data. The dashboard used to carry a
  # fixed Sausar/Turekela pair here, which hid every other FCO.
  def dashboard_fco_id_names
    return {} unless model_ready?(:Afl)

    @dashboard_fco_id_names ||= Afl.where.not(fco_id: [nil, ""]).distinct.pluck(:fco_id, :fco)
      .each_with_object({}) do |(id, name), memo|
        key = id.to_s.strip
        memo[key] = name.presence if key.present? && memo[key].blank?
      end
  end

  def dashboard_global_fco_ids
    return [] unless model_ready?(:Afl)

    @dashboard_global_fco_ids ||= Afl.where.not(fco_id: [nil, ""]).distinct.pluck(:fco_id)
      .map { |value| value.to_s.strip.downcase }.reject(&:blank?).uniq
  end

  def farmer_training_mapped_farmer_count_and_popups(month_name:, fcoc_name:)
    selected_month = month_name.presence || "August"
    fco_ids = training_fcoc_ids_from_param(fcoc_name)
    fco_filter_sql = "AND LOWER(BTRIM(t.fco_id)) IN (:fco_ids)"

    sql = <<~SQL.squish
      SELECT
          t.fco_id,
          COALESCE(MAX(NULLIF(BTRIM(t.fco_name), '')), t.fco_id) AS fco_name,
          COUNT(DISTINCT v.afl_id) AS farmer_count
      FROM public.target_mappings t
      CROSS JOIN LATERAL jsonb_array_elements_text(
          CASE
            WHEN jsonb_typeof(t.afl_ids::jsonb) = 'array' THEN t.afl_ids::jsonb
            ELSE jsonb_build_array(t.afl_ids::jsonb)
          END
      ) AS v(afl_id)
      WHERE LOWER(BTRIM(t.month_name)) = :month_name
        #{fco_filter_sql}
      GROUP BY t.fco_id
      ORDER BY t.fco_id;
    SQL

    binds = { month_name: selected_month.strip.downcase, fco_ids: fco_ids.map(&:downcase) }
    rows = ActiveRecord::Base.connection.exec_query(
      ActiveRecord::Base.send(:sanitize_sql_array, [sql, binds])
    ).to_a

    total_count = rows.sum { |r| r["farmer_count"].to_i }
    popups = format_fco_popups(rows, fco_ids, "farmer_count")

    [total_count, popups]
  rescue StandardError => e
    Rails.logger.warn("Mapped farmer count SQL failed: #{e.message}")
    [0, format_fco_popups([], fco_ids, "farmer_count")]
  end

  def farmer_training_no_training_count_and_popups(month_name:, fcoc_name:)
    selected_month = month_name.presence || "August"
    fco_ids = training_fcoc_ids_from_param(fcoc_name)
    fco_filter_sql = "AND LOWER(BTRIM(a.fco_id)) IN (:fco_ids)"
    fco_filter_t = "AND LOWER(BTRIM(t.fco_id)) IN (:fco_ids)"

    sql = <<~SQL.squish
      WITH august_any_mapping AS (
          SELECT DISTINCT v.afl_id
          FROM public.target_mappings t
          CROSS JOIN LATERAL jsonb_array_elements_text(
              CASE
                WHEN jsonb_typeof(t.afl_ids::jsonb) = 'array' THEN t.afl_ids::jsonb
                ELSE jsonb_build_array(t.afl_ids::jsonb)
              END
          ) AS v(afl_id)
          WHERE LOWER(TRIM(t.month_name)) = :month_name
            #{fco_filter_t}
      ),
      august_training_mapping AS (
          SELECT DISTINCT v.afl_id
          FROM public.target_mappings t
          CROSS JOIN LATERAL jsonb_array_elements_text(
              CASE
                WHEN jsonb_typeof(t.afl_ids::jsonb) = 'array' THEN t.afl_ids::jsonb
                ELSE jsonb_build_array(t.afl_ids::jsonb)
              END
          ) AS v(afl_id)
          WHERE LOWER(TRIM(t.month_name)) = :month_name
            #{fco_filter_t}
            AND LOWER(COALESCE(t.main_activity_name, '')) LIKE '%farmers'' training%'
      ),
      august_training_done AS (
          SELECT DISTINCT sf.farmer_id
          FROM (#{ModuleMirror.read_scope("training-form").to_sql}) mr
          CROSS JOIN LATERAL jsonb_array_elements_text(
              COALESCE(
                  mr.data::jsonb -> 'selected_farmer_ids',
                  '[]'::jsonb
              )
          ) AS sf(farmer_id)
          WHERE mr.module_slug = 'training-form'
            AND LOWER(TRIM(mr.data::jsonb ->> 'month')) = :month_name
            AND LOWER(COALESCE(mr.data::jsonb ->> 'main_activity', '')) LIKE '%farmers'' training%'
      )
      SELECT
          a.fco_id,
          COALESCE(MAX(NULLIF(BTRIM(a.fco), '')), a.fco_id) AS fco_name,
          COUNT(DISTINCT a.id) AS total_farmer_count,
          COUNT(DISTINCT CASE WHEN am.afl_id IS NOT NULL THEN a.id END) AS total_mapped_farmer_count,
          COUNT(DISTINCT CASE WHEN am.afl_id IS NULL THEN a.id END) AS no_activity_mapping_count,
          COUNT(DISTINCT CASE WHEN am.afl_id IS NOT NULL AND tm.afl_id IS NULL THEN a.id END) AS no_training_mapping_count,
          COUNT(DISTINCT CASE WHEN tm.afl_id IS NOT NULL AND td.farmer_id IS NULL THEN a.id END) AS training_mapped_but_no_entry_count,
          COUNT(DISTINCT a.id) FILTER (WHERE td.farmer_id IS NULL) AS red_farmer_count
      FROM public.afls a
      LEFT JOIN august_any_mapping am ON am.afl_id = a.id::text
      LEFT JOIN august_training_mapping tm ON tm.afl_id = a.id::text
      LEFT JOIN august_training_done td ON td.farmer_id = a.id::text
      WHERE 1=1
        #{fco_filter_sql}
      GROUP BY a.fco_id
      ORDER BY a.fco_id;
    SQL

    binds = { month_name: selected_month.strip.downcase, fco_ids: fco_ids.map(&:downcase) }
    rows = ActiveRecord::Base.connection.exec_query(
      ActiveRecord::Base.send(:sanitize_sql_array, [sql, binds])
    ).to_a

    total_count = rows.sum { |r| r["red_farmer_count"].to_i }
    popups = format_red_fco_popups(rows, fco_ids)
    details = format_red_fco_details(rows, fco_ids)

    [total_count, popups, details]
  rescue StandardError => e
    Rails.logger.warn("No training count SQL failed: #{e.message}")
    [0, format_fco_popups([], fco_ids, "red_farmer_count"), []]
  end

  def format_red_fco_popups(rows, fco_ids)
    fco_name_map = dashboard_fco_id_names
    target_ids = Array(fco_ids).presence || dashboard_global_fco_ids
    rows_by_id = Array(rows).index_by { |r| r["fco_id"].to_s.strip.downcase }

    target_ids.flat_map do |id|
      row = rows_by_id[id.to_s.strip.downcase]
      raw_name = row&.dig("fco_name").presence || fco_name_map[id.to_s] || "FCO #{id}"
      name = raw_name.to_s.titleize
      total_red = row ? row["red_farmer_count"].to_i : 0
      no_activity = row ? row["no_activity_mapping_count"].to_i : 0
      no_training = row ? row["no_training_mapping_count"].to_i : 0
      no_entry = row ? row["training_mapped_but_no_entry_count"].to_i : 0

      [
        "#{name} (#{id}): #{total_red}",
        "  • कुल मेप नहीं किये गये किसान: #{no_activity}",
        "  • कुल फार्मर ट्रेनिंग से मेप नहीं किये गये किसान: #{no_training}",
        "  • कुल फार्मर ट्रेनिंग में किसान की एंट्री नहीं हुई: #{no_entry}"
      ]
    end
  end

  def format_red_fco_details(rows, fco_ids)
    fco_name_map = dashboard_fco_id_names
    target_ids = Array(fco_ids).presence || dashboard_global_fco_ids
    rows_by_id = Array(rows).index_by { |r| r["fco_id"].to_s.strip.downcase }

    target_ids.map do |id|
      row = rows_by_id[id.to_s.strip.downcase]
      raw_name = row&.dig("fco_name").presence || fco_name_map[id.to_s] || "FCO #{id}"
      name = raw_name.to_s.titleize
      total_red = row ? row["red_farmer_count"].to_i : 0
      no_activity = row ? row["no_activity_mapping_count"].to_i : 0
      no_training = row ? row["no_training_mapping_count"].to_i : 0
      no_entry = row ? row["training_mapped_but_no_entry_count"].to_i : 0

      {
        fco_id: id,
        name: name,
        total_red: total_red,
        no_activity: no_activity,
        no_training: no_training,
        no_entry: no_entry
      }
    end
  end

  def farmer_training_yellow_farmer_count_and_popups(month_name:, fcoc_name:)
    selected_month = month_name.presence || "August"
    fco_ids = training_fcoc_ids_from_param(fcoc_name)
    fco_filter_sql = "WHERE LOWER(BTRIM(a.fco_id)) IN (:fco_ids)"

    sql = <<~SQL.squish
      WITH august_training AS (
          SELECT
              sf.farmer_id,
              mr.id AS training_id
          FROM (#{ModuleMirror.read_scope("training-form").to_sql}) mr
          CROSS JOIN LATERAL jsonb_array_elements_text(
              COALESCE(
                  mr.data::jsonb -> 'selected_farmer_ids',
                  '[]'::jsonb
              )
          ) AS sf(farmer_id)
          WHERE mr.module_slug = 'training-form'
            AND LOWER(TRIM(mr.data::jsonb ->> 'month')) = :month_name
            AND LOWER(COALESCE(mr.data::jsonb ->> 'main_activity', '')) LIKE '%farmers'' training%'
      ),
      only_one_training AS (
          SELECT farmer_id FROM august_training
          GROUP BY farmer_id
          HAVING COUNT(DISTINCT training_id) = 1
      )
      SELECT
          a.fco_id,
          COALESCE(MAX(NULLIF(BTRIM(a.fco), '')), a.fco_id) AS fco_name,
          COUNT(DISTINCT a.id) AS farmer_count
      FROM only_one_training o
      INNER JOIN public.afls a ON a.id::text = o.farmer_id
      #{fco_filter_sql}
      GROUP BY a.fco_id
      ORDER BY a.fco_id;
    SQL

    binds = { month_name: selected_month.strip.downcase, fco_ids: fco_ids.map(&:downcase) }
    rows = ActiveRecord::Base.connection.exec_query(
      ActiveRecord::Base.send(:sanitize_sql_array, [sql, binds])
    ).to_a

    total_count = rows.sum { |r| r["farmer_count"].to_i }
    popups = format_fco_popups(rows, fco_ids, "farmer_count")

    [total_count, popups]
  rescue StandardError => e
    Rails.logger.warn("Yellow farmer count SQL failed: #{e.message}")
    [0, format_fco_popups([], fco_ids, "farmer_count")]
  end

  def farmer_training_green_farmer_count_and_popups(month_name:, fcoc_name:)
    selected_month = month_name.presence || "August"
    fco_ids = training_fcoc_ids_from_param(fcoc_name)
    fco_filter_sql = "WHERE LOWER(BTRIM(a.fco_id)) IN (:fco_ids)"

    sql = <<~SQL.squish
      WITH august_training AS (
          SELECT
              sf.farmer_id,
              mr.id AS training_id
          FROM (#{ModuleMirror.read_scope("training-form").to_sql}) mr
          CROSS JOIN LATERAL jsonb_array_elements_text(
              COALESCE(
                  mr.data::jsonb -> 'selected_farmer_ids',
                  '[]'::jsonb
              )
          ) AS sf(farmer_id)
          WHERE mr.module_slug = 'training-form'
            AND LOWER(TRIM(mr.data::jsonb ->> 'month')) = :month_name
            AND LOWER(COALESCE(mr.data::jsonb ->> 'main_activity', '')) LIKE '%farmers'' training%'
      ),
      farmer_training_count AS (
          SELECT
              farmer_id,
              COUNT(DISTINCT training_id) AS training_count
          FROM august_training
          GROUP BY farmer_id
          HAVING COUNT(DISTINCT training_id) > 1
      )
      SELECT
          a.fco_id,
          COALESCE(MAX(NULLIF(BTRIM(a.fco), '')), a.fco_id) AS fco_name,
          COUNT(DISTINCT a.id) AS green_farmer_count
      FROM farmer_training_count ft
      INNER JOIN public.afls a ON a.id::text = ft.farmer_id
      #{fco_filter_sql}
      GROUP BY a.fco_id
      ORDER BY a.fco_id;
    SQL

    binds = { month_name: selected_month.strip.downcase, fco_ids: fco_ids.map(&:downcase) }
    rows = ActiveRecord::Base.connection.exec_query(
      ActiveRecord::Base.send(:sanitize_sql_array, [sql, binds])
    ).to_a

    total_count = rows.sum { |r| r["green_farmer_count"].to_i }
    popups = format_fco_popups(rows, fco_ids, "green_farmer_count")

    [total_count, popups]
  rescue StandardError => e
    Rails.logger.warn("Green farmer count SQL failed: #{e.message}")
    [0, format_fco_popups([], fco_ids, "green_farmer_count")]
  end

  def format_fco_popups(rows, fco_ids, count_key)
    fco_name_map = dashboard_fco_id_names
    target_ids = Array(fco_ids).presence || dashboard_global_fco_ids
    rows_by_id = Array(rows).index_by { |r| r["fco_id"].to_s.strip.downcase }

    target_ids.map do |id|
      row = rows_by_id[id.to_s.strip.downcase]
      count = row ? row[count_key].to_i : 0
      raw_name = row&.dig("fco_name").presence || fco_name_map[id.to_s] || "FCO #{id}"
      name = raw_name.to_s.titleize
      "#{name} (#{id}): #{count}"
    end
  end

  def farmer_training_participation_rows_from_sql(status, month_name:, fcoc_name:)
    selected_month = month_name.presence || "August"
    fco_ids = training_fcoc_ids_from_param(fcoc_name)

    if status.to_s == "green" || status.to_s == "1_plus_trainings" || status.to_s == "more_than_1"
      fco_filter_sql = "AND LOWER(BTRIM(a.fco_id)) IN (:fco_ids)"
      sql = <<~SQL.squish
        WITH august_training AS (
            SELECT
                sf.farmer_id,
                mr.id AS training_id,
                mr.created_at,
                mr.data::jsonb ->> 'training_date' AS training_date,
                mr.data::jsonb -> 'sub_activity' AS sub_activity,
                mr.data::jsonb ->> 'training_method' AS training_method,
                mr.data::jsonb ->> 'trainer_name' AS trainer_name
            FROM (#{ModuleMirror.read_scope("training-form").to_sql}) mr
            CROSS JOIN LATERAL jsonb_array_elements_text(
                COALESCE(
                    mr.data::jsonb -> 'selected_farmer_ids',
                    '[]'::jsonb
                )
            ) AS sf(farmer_id)
            WHERE mr.module_slug = 'training-form'
              AND LOWER(TRIM(mr.data::jsonb ->> 'month')) = :month_name
              AND LOWER(COALESCE(mr.data::jsonb ->> 'main_activity', '')) LIKE '%farmers'' training%'
        )
        SELECT
            a.id AS farmer_id,
            a.fco_id,
            a.fco,
            a.fpo_id,
            a.fpo_name,
            a.ics_id,
            a.ics_name,
            a.village_id,
            a.village_name,
            a.tracenet_no,
            a.farmer_name,
            a.father_name,
            a.mobile_no,
            COUNT(DISTINCT at.training_id) AS training_count,
            MIN(at.training_date) AS training_date,
            MIN(at.sub_activity::text) AS sub_activity,
            MIN(at.training_method) AS training_method,
            MIN(at.trainer_name) AS trainer_name
        FROM august_training at
        INNER JOIN public.afls a
            ON a.id::text = at.farmer_id
        WHERE LOWER(BTRIM(a.fco_id)) IN (:fco_ids)
        GROUP BY
            a.id,
            a.fco_id,
            a.fco,
            a.fpo_id,
            a.fpo_name,
            a.ics_id,
            a.ics_name,
            a.village_id,
            a.village_name,
            a.tracenet_no,
            a.farmer_name,
            a.father_name,
            a.mobile_no
        HAVING COUNT(DISTINCT at.training_id) > 1
        ORDER BY
            a.fco_id,
            a.village_name,
            a.farmer_name;
      SQL

      binds = { month_name: selected_month.strip.downcase, fco_ids: fco_ids.map(&:downcase) }
      raw_rows = ActiveRecord::Base.connection.exec_query(
        ActiveRecord::Base.send(:sanitize_sql_array, [sql, binds])
      )

      return raw_rows.map do |row|
        {
          farmer_id: row["farmer_id"].to_s,
          farmer_name: row["farmer_name"].to_s.presence || "Farmer ##{row['farmer_id']}",
          father_name: row["father_name"].to_s,
          mobile_no: row["mobile_no"].to_s,
          tracenet_no: row["tracenet_no"].to_s,
          ics: row["ics_name"].to_s.presence || row["ics_id"].to_s.presence || "-",
          village: row["village_name"].to_s.presence || row["village_id"].to_s.presence || "-",
          fcoc: row["fco"].to_s.presence || row["fco_id"].to_s.presence || "-",
          cluster_incharge: "-",
          jeevika_jankar_name: row["trainer_name"].to_s.presence || "-",
          vrp: row["trainer_name"].to_s.presence || "-",
          registered_by: row["trainer_name"].to_s.presence || "-",
          months: selected_month,
          main_activities: "Farmers' Training",
          sub_activities: row["sub_activity"].to_s.presence || "-",
          attendance_count: row["training_count"].to_i,
          status: "green",
          status_label: "1+ Trainings",
          training_dates: row["training_date"].to_s.presence || "-",
          last_training_date: row["training_date"].to_s.presence || "-",
          training_register_urls: [],
          training_photo_urls: []
        }
      end
    end

    if status.to_s == "yellow" || status.to_s == "only_1_training"
      sql = <<~SQL.squish
        WITH august_training AS (
            SELECT
                sf.farmer_id,
                mr.id AS training_id,
                mr.created_at,
                mr.data::jsonb ->> 'training_date' AS training_date,
                mr.data::jsonb ->> 'training_method' AS training_method,
                mr.data::jsonb ->> 'trainer_name' AS trainer_name
            FROM (#{ModuleMirror.read_scope("training-form").to_sql}) mr
            CROSS JOIN LATERAL jsonb_array_elements_text(
                COALESCE(
                    mr.data::jsonb -> 'selected_farmer_ids',
                    '[]'::jsonb
                )
            ) AS sf(farmer_id)
            WHERE mr.module_slug = 'training-form'
              AND LOWER(TRIM(mr.data::jsonb ->> 'month')) = :month_name
              AND LOWER(COALESCE(mr.data::jsonb ->> 'main_activity', '')) LIKE '%farmers'' training%'
        )
        SELECT
            a.id AS farmer_id,
            a.fco_id,
            a.fco,
            a.fpo_id,
            a.fpo_name,
            a.ics_id,
            a.ics_name,
            a.village_id,
            a.village_name,
            a.tracenet_no,
            a.farmer_name,
            a.father_name,
            a.mobile_no,
            COUNT(at.training_id) AS training_count,
            MIN(at.training_date) AS training_date,
            MIN(at.training_method) AS training_method,
            MIN(at.trainer_name) AS trainer_name
        FROM august_training at
        INNER JOIN public.afls a
            ON a.id::text = at.farmer_id
        WHERE LOWER(BTRIM(a.fco_id)) IN (:fco_ids)
        GROUP BY
            a.id,
            a.fco_id,
            a.fco,
            a.fpo_id,
            a.fpo_name,
            a.ics_id,
            a.ics_name,
            a.village_id,
            a.village_name,
            a.tracenet_no,
            a.farmer_name,
            a.father_name,
            a.mobile_no
        HAVING COUNT(at.training_id) = 1
        ORDER BY
            a.fco_id,
            a.village_name,
            a.farmer_name;
      SQL

      binds = { month_name: selected_month.strip.downcase, fco_ids: fco_ids.map(&:downcase) }
      raw_rows = ActiveRecord::Base.connection.exec_query(
        ActiveRecord::Base.send(:sanitize_sql_array, [sql, binds])
      )

      return raw_rows.map do |row|
        {
          farmer_id: row["farmer_id"].to_s,
          farmer_name: row["farmer_name"].to_s.presence || "Farmer ##{row['farmer_id']}",
          father_name: row["father_name"].to_s,
          mobile_no: row["mobile_no"].to_s,
          tracenet_no: row["tracenet_no"].to_s,
          ics: row["ics_name"].to_s.presence || row["ics_id"].to_s.presence || "-",
          village: row["village_name"].to_s.presence || row["village_id"].to_s.presence || "-",
          fcoc: row["fco"].to_s.presence || row["fco_id"].to_s.presence || "-",
          cluster_incharge: "-",
          jeevika_jankar_name: row["trainer_name"].to_s.presence || "-",
          vrp: row["trainer_name"].to_s.presence || "-",
          registered_by: row["trainer_name"].to_s.presence || "-",
          months: selected_month,
          main_activities: "Farmers' Training",
          sub_activities: "-",
          attendance_count: row["training_count"].to_i,
          status: "yellow",
          status_label: "Only 1 Training",
          training_dates: row["training_date"].to_s.presence || "-",
          last_training_date: row["training_date"].to_s.presence || "-",
          training_register_urls: [],
          training_photo_urls: []
        }
      end
    end

    fco_filter_t  = "AND t.fco_id IN (:fco_ids)"
    fco_filter_a  = "AND a.fco_id IN (:fco_ids)"

    sql = case status.to_s
    when "unique", "mapped"
      <<~SQL.squish
        WITH august_any_mapping AS (
            SELECT DISTINCT v.afl_id
            FROM public.target_mappings t
            CROSS JOIN LATERAL jsonb_array_elements_text(
                CASE
                  WHEN jsonb_typeof(t.afl_ids::jsonb) = 'array' THEN t.afl_ids::jsonb
                  ELSE jsonb_build_array(t.afl_ids::jsonb)
                END
            ) AS v(afl_id)
            WHERE LOWER(TRIM(t.month_name)) = :month_name
              #{fco_filter_t}
        )
        SELECT a.id, a.fco_id, a.fco, a.fpo_id, a.fpo_name, a.ics_id, a.ics_name, a.village_id, a.village_name, a.tracenet_no, a.farmer_name, a.father_name, a.mobile_no
        FROM public.afls a
        INNER JOIN august_any_mapping am ON am.afl_id = a.id::text
        WHERE 1=1 #{fco_filter_a}
        ORDER BY a.fco_id, a.id;
      SQL
    when "no_activity"
      <<~SQL.squish
        WITH august_any_mapping AS (
            SELECT DISTINCT v.afl_id
            FROM public.target_mappings t
            CROSS JOIN LATERAL jsonb_array_elements_text(
                CASE
                  WHEN jsonb_typeof(t.afl_ids::jsonb) = 'array' THEN t.afl_ids::jsonb
                  ELSE jsonb_build_array(t.afl_ids::jsonb)
                END
            ) AS v(afl_id)
            WHERE LOWER(TRIM(t.month_name)) = :month_name
              #{fco_filter_t}
        )
        SELECT a.id, a.fco_id, a.fco, a.fpo_id, a.fpo_name, a.ics_id, a.ics_name, a.village_id, a.village_name, a.tracenet_no, a.farmer_name, a.father_name, a.mobile_no
        FROM public.afls a
        LEFT JOIN august_any_mapping am ON am.afl_id = a.id::text
        WHERE am.afl_id IS NULL #{fco_filter_a}
        ORDER BY a.fco_id, a.id;
      SQL
    when "no_training_mapping", "no_training"
      <<~SQL.squish
        WITH august_any_mapping AS (
            SELECT DISTINCT v.afl_id
            FROM public.target_mappings t
            CROSS JOIN LATERAL jsonb_array_elements_text(
                CASE
                  WHEN jsonb_typeof(t.afl_ids::jsonb) = 'array' THEN t.afl_ids::jsonb
                  ELSE jsonb_build_array(t.afl_ids::jsonb)
                END
            ) AS v(afl_id)
            WHERE LOWER(TRIM(t.month_name)) = :month_name
              #{fco_filter_t}
        ),
        august_training_mapping AS (
            SELECT DISTINCT v.afl_id
            FROM public.target_mappings t
            CROSS JOIN LATERAL jsonb_array_elements_text(
                CASE
                  WHEN jsonb_typeof(t.afl_ids::jsonb) = 'array' THEN t.afl_ids::jsonb
                  ELSE jsonb_build_array(t.afl_ids::jsonb)
                END
            ) AS v(afl_id)
            WHERE LOWER(TRIM(t.month_name)) = :month_name
              #{fco_filter_t}
              AND LOWER(COALESCE(t.main_activity_name, '')) LIKE '%farmers'' training%'
        )
        SELECT a.id, a.fco_id, a.fco, a.fpo_id, a.fpo_name, a.ics_id, a.ics_name, a.village_id, a.village_name, a.tracenet_no, a.farmer_name, a.father_name, a.mobile_no
        FROM public.afls a
        INNER JOIN august_any_mapping am ON am.afl_id = a.id::text
        LEFT JOIN august_training_mapping tm ON tm.afl_id = a.id::text
        WHERE tm.afl_id IS NULL #{fco_filter_a}
        ORDER BY a.fco_id, a.id;
      SQL
    when "training_mapped_no_entry", "no_entry"
      <<~SQL.squish
        WITH august_training_mapping AS (
            SELECT DISTINCT v.afl_id
            FROM public.target_mappings t
            CROSS JOIN LATERAL jsonb_array_elements_text(
                CASE
                  WHEN jsonb_typeof(t.afl_ids::jsonb) = 'array' THEN t.afl_ids::jsonb
                  ELSE jsonb_build_array(t.afl_ids::jsonb)
                END
            ) AS v(afl_id)
            WHERE LOWER(TRIM(t.month_name)) = :month_name
              #{fco_filter_t}
              AND LOWER(COALESCE(t.main_activity_name, '')) LIKE '%farmers'' training%'
        ),
        august_training_done AS (
            SELECT DISTINCT sf.farmer_id
            FROM (#{ModuleMirror.read_scope("training-form").to_sql}) mr
            CROSS JOIN LATERAL jsonb_array_elements_text(
                COALESCE(
                    mr.data::jsonb -> 'selected_farmer_ids',
                    '[]'::jsonb
                )
            ) AS sf(farmer_id)
            WHERE mr.module_slug = 'training-form'
              AND LOWER(TRIM(mr.data::jsonb ->> 'month')) = :month_name
              AND LOWER(COALESCE(mr.data::jsonb ->> 'main_activity', '')) LIKE '%farmers'' training%'
        )
        SELECT a.id, a.fco_id, a.fco, a.fpo_id, a.fpo_name, a.ics_id, a.ics_name, a.village_id, a.village_name, a.tracenet_no, a.farmer_name, a.father_name, a.mobile_no
        FROM public.afls a
        INNER JOIN august_training_mapping tm ON tm.afl_id = a.id::text
        LEFT JOIN august_training_done td ON td.farmer_id = a.id::text
        WHERE td.farmer_id IS NULL #{fco_filter_a}
        ORDER BY a.fco_id, a.id;
      SQL
    else # "red", "total_red", "pending"
      <<~SQL.squish
        WITH august_training_done AS (
            SELECT DISTINCT sf.farmer_id
            FROM (#{ModuleMirror.read_scope("training-form").to_sql}) mr
            CROSS JOIN LATERAL jsonb_array_elements_text(
                COALESCE(
                    mr.data::jsonb -> 'selected_farmer_ids',
                    '[]'::jsonb
                )
            ) AS sf(farmer_id)
            WHERE mr.module_slug = 'training-form'
              AND LOWER(TRIM(mr.data::jsonb ->> 'month')) = :month_name
              AND LOWER(COALESCE(mr.data::jsonb ->> 'main_activity', '')) LIKE '%farmers'' training%'
        )
        SELECT a.id, a.fco_id, a.fco, a.fpo_id, a.fpo_name, a.ics_id, a.ics_name, a.village_id, a.village_name, a.tracenet_no, a.farmer_name, a.father_name, a.mobile_no
        FROM public.afls a
        LEFT JOIN august_training_done td ON td.farmer_id = a.id::text
        WHERE td.farmer_id IS NULL #{fco_filter_a}
        ORDER BY a.fco_id, a.village_name, a.farmer_name;
      SQL
    end

    binds = { month_name: selected_month.strip.downcase, fco_ids: fco_ids.flat_map { |id| [id.to_s, id.to_s.downcase] }.uniq }
    raw_rows = ActiveRecord::Base.connection.exec_query(
      ActiveRecord::Base.send(:sanitize_sql_array, [sql, binds])
    )

    raw_rows.map do |row|
      {
        farmer_id: row["id"].to_s,
        farmer_name: row["farmer_name"].to_s.presence || "Farmer ##{row['id']}",
        father_name: row["father_name"].to_s,
        mobile_no: row["mobile_no"].to_s,
        tracenet_no: row["tracenet_no"].to_s,
        ics: row["ics_name"].to_s.presence || row["ics_id"].to_s.presence || "-",
        village: row["village_name"].to_s.presence || row["village_id"].to_s.presence || "-",
        fcoc: row["fco"].to_s.presence || row["fco_id"].to_s.presence || "-",
        cluster_incharge: "-",
        jeevika_jankar_name: "-",
        vrp: "-",
        registered_by: "-",
        months: selected_month,
        main_activities: "Farmers' Training",
        sub_activities: "-",
        attendance_count: 0,
        status: status.to_s,
        status_label: training_participation_status_label(status),
        training_dates: "-",
        last_training_date: "-",
        training_register_urls: [],
        training_photo_urls: []
      }
    end
  rescue StandardError => e
    Rails.logger.warn("Farmer training participation rows SQL failed: #{e.message}")
    []
  end

  def training_participation_dashboard_status_cards(counts, month_name:, fcoc_name:, week_number: nil)
    %w[red yellow green].map do |status|
      path_params = { status: status }
      path_params[:training_month] = month_name if month_name.present?
      path_params[:training_fcoc] = fcoc_name if fcoc_name.present?
      path_params[:week] = week_number if week_number.present?
      {
        status: status,
        title: status == "red" ? "No Training" : training_participation_status_label(status),
        value: counts[status.to_sym].to_i,
        caption: status == "red" ? "August me koi training entry nahi hui." : training_participation_status_caption(status),
        path: farmer_training_participation_path(path_params)
      }
    end
  end

  def training_activity_status_cards(totals, month_name:, fcoc_name:)
    [
      ["red", "Red", :red_farmers, "Kisi selected activity me completion nahi hua."],
      ["green", "Green", :green_farmers, "Har selected activity me completion hua."],
      ["yellow", "Yellow", :yellow_farmers, "Kuch activities complete aur kuch pending hain."]
    ].map do |status, title, key, caption|
      path_params = { status: status }
      path_params[:training_month] = month_name if month_name.present?
      path_params[:training_fcoc] = fcoc_name if fcoc_name.present?
      {
        status: status,
        title: title,
        value: totals[key].to_i,
        caption: caption,
        path: farmer_training_participation_path(path_params)
      }
    end
  end

  def training_record_matches_fcoc?(record, fcoc_name)
    selected_values = training_fcoc_filter_values(fcoc_name)
    return true if selected_values.blank?

    summary = training_summary(record)
    record_values = training_fcoc_filter_values(
      summary[:department],
      record.data["fco"],
      record.data["fcoc"],
      record.data["fco_name"],
      record.data["department"]
    )
    return true if (record_values & selected_values).any?

    training_fcoc_vrps(fcoc_name).any? { |vrp| training_record_matches_vrp?(record, vrp) }
  end

  def training_target_matches_fcoc?(target, fcoc_name)
    selected_values = training_fcoc_filter_values(fcoc_name)
    return true if selected_values.blank?

    target_values = training_fcoc_filter_values(
      target.fco_id,
      target.fco_name,
      target.vrp&.fcoc
    )
    (target_values & selected_values).any?
  end

  def training_fcoc_vrps(fcoc_name)
    return [] unless model_ready?(:Vrp)

    @training_fcoc_vrps_cache ||= {}
    cache_key = normalize_dashboard_text(fcoc_name)
    fcoc_values = training_fcoc_filter_values(fcoc_name)
    @training_fcoc_vrps_cache[cache_key] ||= begin
      patterns = fcoc_values.map { |value| "%#{ActiveRecord::Base.sanitize_sql_like(value)}%" }
      conditions = patterns.map { "LOWER(BTRIM(COALESCE(fcoc, ''))) LIKE ?" }.join(" OR ")
      Vrp.where(conditions, *patterns).select { |vrp| training_fcoc_text_matches?(vrp.fcoc, cache_key) }
    end
  end

  def training_fcoc_filter_values(*values)
    Array(values).flatten.filter_map do |value|
      text = value.to_s.strip
      next if text.blank?

      short_name = text.sub(/\Afco\s*-\s*c\s+/i, "").strip
      [text, short_name]
    end.flatten.map { |value| normalize_dashboard_text(value) }.reject(&:blank?).uniq
  end

  def training_fcoc_text_matches?(value, selected_fcoc)
    selected_values = training_fcoc_filter_values(selected_fcoc)
    value_values = training_fcoc_filter_values(value)
    selected_values.any? && value_values.any? && (selected_values & value_values).any?
  end

  def farmer_participation_entries
    return [] unless model_ready?(:ModuleEntry) && model_ready?(:Afl)

    visible_vrps = farmer_participation_visible_vrps
    visible_vrp_ids = visible_vrps.map { |vrp| vrp.id.to_s }
    vrps_by_farmer_id = Hash.new { |hash, key| hash[key] = [] }
    visible_targets = if model_ready?(:TargetMapping)
      scope = TargetMapping.includes(:vrp)
      admin_dashboard_user? ? scope.to_a : scope.where(vrp_id: visible_vrp_ids).to_a
    else
      []
    end
    visible_targets.each do |target|
      next unless target.vrp

      Array(target.afl_ids).each do |farmer_id|
        vrps_by_farmer_id[farmer_id.to_s] |= [target.vrp]
      end
    end

    records = active_module_records_scope("training-form")
      .order(created_at: :desc)
      .select { |record| active_module_record?(record) }
      .select { |record| training_record_countable?(record) }
      .select { |record| training_record_selected_farmer_ids(record).any? }
    if vrp_login_user?
      records = records.select { |record| module_record_visible_for_current_context?(record) }
    end

    farmer_ids = records.flat_map { |record| training_record_selected_farmer_ids(record) }.uniq
    farmers_by_id = Afl.where(id: farmer_ids).index_by { |farmer| farmer.id.to_s }

    records.flat_map do |record|
      summary = training_summary(record)
      record_vrp_id = record.data["jeevika_jankar_id"].presence || record.data["vrp_id"].presence
      explicitly_matched_vrp = visible_vrps.find { |vrp| vrp.id.to_s == record_vrp_id.to_s } if record_vrp_id.present?
      explicitly_matched_vrp ||= visible_vrps.find { |vrp| training_record_matches_vrp?(record, vrp) }

      selected_farmer_names = Array(record.data["selected_farmer_names"]).map(&:to_s)
      training_record_selected_farmer_ids(record).each_with_index.filter_map do |farmer_id, farmer_index|
        farmer = farmers_by_id[farmer_id]
        vrp = explicitly_matched_vrp || vrps_by_farmer_id[farmer_id].find { |candidate| visible_vrp_ids.include?(candidate.id.to_s) }
        next if !admin_dashboard_user? && vrp.blank?

        farmer_name = farmer&.farmer_name.presence || selected_farmer_names[farmer_index].presence || "Farmer ##{farmer_id}"
        farmer_context = [farmer&.tracenet_no.presence, farmer&.village_name.presence || record.data["gram_name"].presence].compact.join(" | ")

        {
          farmer_id: farmer_id,
          farmer_name: farmer_name,
          farmer_label: [farmer_name, farmer_context.presence].compact.join(" — "),
          tracenet_no: farmer&.tracenet_no.presence || "-",
          village: record.data["gram_name"].presence || farmer&.village_name.presence || "-",
          main_activity: summary[:training_topic].presence || "-",
          sub_activity: summary[:training_subject].presence || "-",
          training_method: Array(record.data["training_method"]).map(&:to_s).compact_blank.join(", ").presence || "Not Recorded",
          month: summary[:month].presence || parse_module_date(summary[:training_date])&.strftime("%B") || "-",
          training_date: bill_display_date(summary[:training_date]).presence || bill_display_date(record.created_at),
          training_register_urls: module_upload_public_urls(record.data["training_register_upload"]),
          training_photo_urls: module_upload_public_urls(record.data["training_photo_upload_with_geo_tag"]),
          fcoc: summary[:department].presence || vrp&.fcoc.presence || "-",
          cluster_incharge: vrp&.cluster_incharge.presence || "-",
          role: vrp&.role.presence || "-",
          vrp_id: vrp&.id&.to_s,
          vrp_name: record.data["trainer_name"].presence || record.data["jeevika_jankar_name"].presence || vrp&.name.presence || "-"
        }
      end
    end
  end

  def farmer_participation_visible_vrps
    return [] unless model_ready?(:Vrp)
    return [current_vrp_record].compact if vrp_login_user?

    dashboard_vrps
  end

  def participation_text_filter_options(entries, key)
    entries.map { |entry| entry[key] }.compact_blank.reject { |value| value == "-" }.uniq.sort
  end

  def training_record_main_activity_type?(record)
    normalize_dashboard_text(record.data["main_activity_type"].presence || "Training") == normalize_dashboard_text("Training")
  end

  def training_participation_status_cards(targets, month_name: nil, sub_activity_name: nil, fcoc_name: nil)
    counts = training_participation_status_counts(targets, month_name: month_name)

    %w[green yellow red pending].map do |status|
      path_params = { status: status }
      path_params[:training_month] = month_name if month_name.present?
      path_params[:training_sub_activity] = sub_activity_name if sub_activity_name.present?
      path_params[:training_fcoc] = fcoc_name if fcoc_name.present?

      {
        status: status,
        title: training_participation_status_label(status),
        value: counts[status.to_sym].to_i,
        caption: training_participation_status_caption(status),
        path: farmer_training_participation_path(path_params)
      }
    end
  end

  def training_participation_status_cards_from_records(records, month_name: nil, sub_activity_name: nil, fcoc_name: nil, population_rows: nil)
    counts = training_participation_status_counts_from_records(records)
    population_counts = population_rows.nil? ? {} : training_participation_status_counts_from_rows(population_rows)

    %w[green yellow red pending].map do |status|
      path_params = { status: status }
      path_params[:training_month] = month_name if month_name.present?
      path_params[:training_sub_activity] = sub_activity_name if sub_activity_name.present?
      path_params[:training_fcoc] = fcoc_name if fcoc_name.present?

      {
        status: status,
        title: training_participation_status_label(status),
        value: population_counts.fetch(status.to_sym, counts[status.to_sym]).to_i,
        caption: training_participation_status_caption(status),
        path: farmer_training_participation_path(path_params)
      }
    end
  end

  def training_participation_status_counts_from_records(records)
    rows = training_participation_farmer_rows_from_records(records)

    {
      unique: rows.size,
      green: rows.count { |row| row[:status] == "green" },
      yellow: rows.count { |row| row[:status] == "yellow" },
      red: rows.count { |row| row[:status] == "red" },
      pending: rows.count { |row| row[:status] == "pending" },
      total: training_total_farmer_count_from_records(records)
    }
  end

  def training_participation_status_counts_from_rows(rows)
    Array(rows).each_with_object({ green: 0, yellow: 0, red: 0, pending: 0 }) do |row, counts|
      status = row[:status].to_sym
      counts[status] += 1 if counts.key?(status)
    end
  end

  def training_unique_farmer_count_from_records(records)
    training_participation_farmer_rows_from_records(records).size
  end

  def training_record_unique_farmer_keys(records)
    farmer_ids = Array(records).flat_map { |record| training_record_selected_farmer_ids(record) }.map(&:to_s).reject(&:blank?).uniq
    training_farmers_by_id(farmer_ids)
    farmer_ids.map { |farmer_id| training_participation_target_farmer_key(farmer_id) }.uniq
  end

  def training_total_farmer_count_from_records(records)
    Array(records).sum { |record| training_record_selected_farmer_ids(record).size }
  end

  def training_participation_farmer_unique_key(farmer_id, farmer: nil, saved_name: nil, location_key: nil)
    tracenet = normalize_dashboard_text(farmer&.tracenet_no)
    normalized_name = normalize_dashboard_text(saved_name.presence || farmer&.farmer_name)
    normalized_location = location_key.presence

    if tracenet.present?
      "tracenet:#{tracenet}"
    elsif normalized_name.present?
      "name:#{normalized_name}|#{normalized_location}"
    else
      "id:#{farmer_id}"
    end
  end

  def training_participation_target_farmer_key(farmer_id)
    farmer_id = farmer_id.to_s.strip
    return "id:#{farmer_id}" if farmer_id.blank?

    # Membership construction calls this once for each target/farmer pair.
    # The caller has already bulk-loaded the farmer IDs; reaching the helper
    # again used to rebuild a one-element lookup Hash thousands of times.
    farmer_cache = @training_farmers_by_id_cache
    unless farmer_cache&.key?(farmer_id)
      training_farmers_by_id([farmer_id])
      farmer_cache = @training_farmers_by_id_cache
    end
    farmer = farmer_cache&.[](farmer_id)
    inputs = [farmer_id, farmer&.tracenet_no.to_s]
    @training_participation_target_farmer_key_cache ||= {}
    cached = @training_participation_target_farmer_key_cache[farmer_id]
    return cached.last.dup if cached && cached.first == inputs

    tracenet = normalize_dashboard_text(farmer&.tracenet_no)
    key = tracenet.present? && tracenet != "null" ? "tracenet:#{tracenet}" : "id:#{farmer_id}"
    @training_participation_target_farmer_key_cache[farmer_id] = [inputs.map(&:dup), key.dup]
    key
  end

  def training_participation_farmer_rows_from_records(records)
    records = Array(records)
    return [] if records.blank?

    farmer_ids = records.flat_map { |record| training_record_selected_farmer_ids(record) }.uniq
    farmers_by_id = training_farmers_by_id(farmer_ids)
    memberships = Hash.new do |hash, farmer_key|
      hash[farmer_key] = {
        farmer_key: farmer_key,
        farmer_id: nil,
        months: [],
        ics: [],
        village: [],
        vrp: [],
        fcoc: [],
        cluster_incharge: [],
        jeevika_jankar_name: [],
        target_owner: [],
        registered_by: [],
        main_activities: [],
        sub_activities: [],
        training_dates: [],
        training_register_urls: [],
        training_photo_urls: [],
        attendance_count: 0
      }
    end

    records.each do |record|
      summary = training_summary(record)
      training_date = bill_display_date(summary[:training_date]).presence || bill_display_date(record.created_at)
      saved_names = Array(record.data["selected_farmer_names"]).map(&:to_s)
      location_key = [record.data["ics_block"], record.data["gram_name"]]
        .map { |value| normalize_dashboard_text(value) }
        .reject(&:blank?)
        .join("|")

      training_record_selected_farmer_ids(record).each_with_index do |farmer_id, index|
        farmer = farmers_by_id[farmer_id]
        farmer_key = training_participation_farmer_unique_key(
          farmer_id,
          farmer: farmer,
          saved_name: saved_names[index],
          location_key: location_key
        )
        membership = memberships[farmer_key]
        membership[:farmer_id] ||= farmer_id
        membership[:months] |= [summary[:month].to_s.strip].reject(&:blank?)
        membership[:ics] |= [record.data["ics_block"].presence || record.data["ics"]].map(&:to_s).map(&:strip).reject(&:blank?)
        membership[:village] |= [record.data["gram_name"].presence || record.data["village"]].map(&:to_s).map(&:strip).reject(&:blank?)
        membership[:vrp] |= [record.data["trainer_name"].presence || record.data["jeevika_jankar_name"].presence || record.data["vrp_name"]].map(&:to_s).map(&:strip).reject(&:blank?)
        membership[:fcoc] |= [summary[:department].presence || record.data["fco"].presence || record.data["fcoc"].presence || record.data["fco_name"]].map(&:to_s).map(&:strip).reject(&:blank?)
        membership[:cluster_incharge] |= [record.data["cluster_incharge"].presence || record.data["cluster_coordinator"]].map(&:to_s).map(&:strip).reject(&:blank?)
        membership[:jeevika_jankar_name] |= [record.data["trainer_name"].presence || record.data["jeevika_jankar_name"].presence || record.data["vrp_name"]].map(&:to_s).map(&:strip).reject(&:blank?)
        membership[:target_owner] |= [record.data["trainer_name"].presence || record.data["jeevika_jankar_name"].presence || record.data["vrp_name"]].map(&:to_s).map(&:strip).reject(&:blank?)
        membership[:registered_by] |= [record.data["created_by_name"].presence || record.data["created_by_username"]].map(&:to_s).map(&:strip).reject(&:blank?)
        membership[:main_activities] |= [summary[:training_topic].to_s.strip].reject(&:blank?)
        membership[:sub_activities] |= [summary[:training_subject].to_s.strip].reject(&:blank?)
        membership[:training_dates] |= [training_date].reject(&:blank?)
        membership[:training_register_urls] |= module_upload_public_urls(record.data["training_register_upload"])
        membership[:training_photo_urls] |= module_upload_public_urls(record.data["training_photo_upload_with_geo_tag"])
        membership[:attendance_count] += 1
      end
    end

    memberships.values.map do |membership|
      farmer_id = membership[:farmer_id]
      farmer = farmers_by_id[farmer_id]
      attendance_count = membership[:attendance_count].to_i
      status = training_participation_status_for_count(attendance_count)
      dates = membership[:training_dates].sort_by { |date| parse_module_date(date)&.to_time || Time.zone.local(1900, 1, 1) }

      {
        farmer_id: farmer_id,
        farmer_name: dashboard_text_value(farmer&.farmer_name).presence || "Farmer ##{farmer_id}",
        father_name: dashboard_text_value(farmer&.father_name),
        mobile_no: dashboard_text_value(farmer&.mobile_no),
        tracenet_no: dashboard_text_value(farmer&.tracenet_no),
        khasara_no: dashboard_text_value(farmer&.khasara_no),
        ics: membership[:ics].presence&.join(", ") || dashboard_text_value(farmer&.ics_name).presence || dashboard_text_value(farmer&.ics_id).presence || "-",
        village: membership[:village].presence&.join(", ") || dashboard_text_value(farmer&.village_name).presence || dashboard_text_value(farmer&.village_id).presence || "-",
        vrp: membership[:vrp].presence&.join(", ") || "-",
        fcoc: membership[:fcoc].presence&.join(", ") || "-",
        cluster_incharge: membership[:cluster_incharge].presence&.join(", ") || "-",
        jeevika_jankar_name: membership[:jeevika_jankar_name].presence&.join(", ") || membership[:vrp].presence&.join(", ") || "-",
        target_owner: membership[:jeevika_jankar_name].presence&.join(", ") || membership[:target_owner].presence&.join(", ") || membership[:vrp].presence&.join(", ") || "-",
        registered_by: membership[:registered_by].presence&.join(", ") || "-",
        months: membership[:months].presence&.join(", ") || "-",
        main_activities: membership[:main_activities].presence&.join(", ") || "-",
        sub_activities: membership[:sub_activities].presence&.join(", ") || "-",
        attendance_count: attendance_count,
        status: status,
        status_label: training_participation_status_label(status),
        training_dates: dates.join(", ").presence || "-",
        last_training_date: dates.last.presence || "-",
        training_register_urls: membership[:training_register_urls],
        training_photo_urls: membership[:training_photo_urls]
      }
    end.sort_by { |row| [row[:status], -row[:attendance_count], row[:farmer_name].to_s.downcase] }
  end

  def training_participation_status_counts(targets, month_name: nil)
    rows = training_participation_farmer_rows(targets, month_name: month_name)

    {
      green: rows.count { |row| row[:status] == "green" },
      yellow: rows.count { |row| row[:status] == "yellow" },
      red: rows.count { |row| row[:status] == "red" },
      pending: rows.count { |row| row[:status] == "pending" },
      total: rows.size
    }
  end

  def training_participation_farmer_rows(targets, month_name: nil)
    targets = Array(targets)
    return [] if targets.blank?

    memberships = training_participation_target_memberships(targets)
    return [] if memberships.blank?

    attendance_details = training_attendance_details_for_targets(targets, month_name: month_name)
    farmers_by_id = training_farmers_by_id(memberships.values.map { |membership| membership[:farmer_id] })

    memberships.map do |membership_key, membership|
      farmer_id = membership[:farmer_id]
      farmer = farmers_by_id[farmer_id]
      details = attendance_details[membership_key] || { attendance_count: 0, training_dates: [] }
      completed_activity_count = details.fetch(:completed_activity_count, 0).to_i
      attendance_count = training_participation_effective_attendance_count(details[:attendance_count], completed_activity_count)
      status = training_participation_status_for_activity_progress(
        attendance_count,
        completed_activity_count,
        membership[:assigned_activity_count].to_i,
        pending_available: membership[:pending_available]
      )

      {
        farmer_id: farmer_id,
        farmer_name: dashboard_text_value(farmer&.farmer_name).presence || "Farmer ##{farmer_id}",
        father_name: dashboard_text_value(farmer&.father_name),
        mobile_no: dashboard_text_value(farmer&.mobile_no),
        tracenet_no: dashboard_text_value(farmer&.tracenet_no),
        khasara_no: dashboard_text_value(farmer&.khasara_no),
        ics: membership[:ics].presence || dashboard_text_value(farmer&.ics_name).presence || dashboard_text_value(farmer&.ics_id).presence || "-",
        village: membership[:village].presence || dashboard_text_value(farmer&.village_name).presence || dashboard_text_value(farmer&.village_id).presence || "-",
        vrp: membership[:vrp].presence || "-",
        fcoc: membership[:fcoc].presence || "-",
        cluster_incharge: membership[:cluster_incharge].presence || "-",
        jeevika_jankar_name: membership[:jeevika_jankar_name].presence || membership[:vrp].presence || "-",
        target_owner: membership[:jeevika_jankar_name].presence || membership[:target_owner].presence || membership[:vrp].presence || "-",
        registered_by: membership[:registered_by].presence || "-",
        months: membership[:months].presence || "-",
        main_activities: membership[:main_activities].presence || "-",
        sub_activities: membership[:sub_activities].presence || "-",
        attendance_count: attendance_count,
        assigned_activity_count: membership[:assigned_activity_count].to_i,
        completed_activity_count: completed_activity_count,
        status: status,
        status_label: training_participation_status_label(status),
        training_dates: details[:training_dates].presence || "-",
        last_training_date: details[:last_training_date].presence || "-"
      }
    end.sort_by { |row| [row[:status], -row[:attendance_count], row[:farmer_name].to_s.downcase] }
  end

  def training_participation_target_memberships(targets)
    targets = Array(targets)
    cache_key = targets.map { |target| target.id.to_s }.sort.join(":")
    @training_participation_target_memberships_cache ||= {}
    return @training_participation_target_memberships_cache[cache_key] if @training_participation_target_memberships_cache.key?(cache_key)

    # Prime all farmer IDs in one query. Without this, each target mapping can
    # issue its own AFL existence query while the memberships are built.
    valid_farmer_ids = training_participation_existing_farmer_id_set(targets).to_a
    # Farmer identity keys use TraceNet numbers where available. Load those
    # farmers in batches before the target loop instead of one SELECT per ID.
    training_farmers_by_id(valid_farmer_ids)
    memberships = targets.each_with_object({}) do |target, memberships|
      farmer_ids = training_participation_target_farmer_ids(target)
      next if farmer_ids.empty?

      # These labels and activity keys belong to the target, not to each farmer.
      # Compute them once while retaining the original membership/union order.
      labels = {
        months: [target.month_name.to_s.strip].reject(&:blank?),
        ics: [target_ics_label(target).to_s.strip].reject(&:blank?),
        village: [target_village_label(target).to_s.strip].reject(&:blank?),
        vrp: [target.vrp&.name.to_s.strip].reject(&:blank?),
        fcoc: [target.fco_name.to_s.strip, target.vrp&.fcoc.to_s.strip].reject(&:blank?),
        cluster_incharge: [target.vrp&.cluster_incharge.to_s.strip].reject(&:blank?),
        jeevika_jankar_name: [target.vrp&.name.to_s.strip].reject(&:blank?),
        target_owner: [target.vrp&.name.to_s.strip].reject(&:blank?),
        registered_by: [target_mapping_registered_by_name(target)].reject(&:blank?),
        main_activities: [target.main_activity_name.to_s.strip].reject(&:blank?),
        sub_activities: [target.activity_name.to_s.strip].reject(&:blank?),
        assigned_activity_keys: training_participation_target_activity_keys(target)
      }
      pending_available = training_participation_month_open?(target.month_name)
      farmer_ids.each do |farmer_id|
        unique_farmer_key = training_participation_target_farmer_key(farmer_id)
        membership_key = training_participation_membership_key(unique_farmer_key, target.month_name)
        memberships[membership_key] ||= {
          farmer_id: farmer_id.to_s,
          source_farmer_ids: [],
          months: [],
          ics: [],
          village: [],
          vrp: [],
          fcoc: [],
          cluster_incharge: [],
          jeevika_jankar_name: [],
          target_owner: [],
          registered_by: [],
          main_activities: [],
          sub_activities: [],
          assigned_activity_keys: [],
          assigned_activity_count: 0,
          pending_available: false
        }

        labels.each { |key, values| memberships[membership_key][key] |= values }
        memberships[membership_key][:pending_available] ||= pending_available
        memberships[membership_key][:source_farmer_ids] |= [farmer_id.to_s]
      end
    end.transform_values do |membership|
      membership[:assigned_activity_count] = membership[:assigned_activity_keys].size
      membership.delete(:assigned_activity_keys)
      membership.transform_values do |values|
        values.is_a?(Array) ? values.uniq.join(", ") : values
      end
    end
    @training_participation_target_memberships_cache[cache_key] = memberships
  end

  def training_participation_target_map_rows(targets, month_name: nil)
    targets = Array(targets)
    return [] if targets.blank?

    attendance_details = training_attendance_details_for_targets(targets, month_name: month_name)
    memberships = training_participation_target_memberships(targets)
    farmers_by_id = training_farmers_by_id(training_participation_valid_farmer_ids_for_targets(targets))

    rows_by_map_key = {}
    targets.each do |target|
      training_participation_target_activity_entries(target).each_with_index do |activity_entry, activity_index|
        activity_key = activity_entry[:key]
        training_participation_target_farmer_ids(target).each do |farmer_id|
          farmer_key = training_participation_target_farmer_key(farmer_id)
          membership_key = training_participation_membership_key(farmer_key, target.month_name)
          details = attendance_details[membership_key] || { attendance_count: 0, training_dates: "", completed_activity_keys: [] }
          completed_keys = Array(details[:completed_activity_keys])
          farmer = farmers_by_id[farmer_id.to_s]
          assigned_count = memberships.dig(membership_key, :assigned_activity_count).to_i
          completed_count = [completed_keys.size, assigned_count].min
          attendance_count = training_participation_effective_attendance_count(details[:attendance_count], completed_count)
          completed = completed_keys.include?(activity_key)
          status = if completed_count >= assigned_count && assigned_count.positive?
            "green"
          elsif completed_count.positive?
            "yellow"
          else
            "red"
          end
          map_key = [membership_key, activity_key].join("::")
          next if rows_by_map_key.key?(map_key)

          rows_by_map_key[map_key] = {
            farmer_id: farmer_id.to_s,
            farmer_name: dashboard_text_value(farmer&.farmer_name).presence || "Farmer ##{farmer_id}",
            father_name: dashboard_text_value(farmer&.father_name),
            mobile_no: dashboard_text_value(farmer&.mobile_no),
            tracenet_no: dashboard_text_value(farmer&.tracenet_no),
            khasara_no: dashboard_text_value(farmer&.khasara_no),
            ics: target_ics_label(target).presence || dashboard_text_value(farmer&.ics_name).presence || dashboard_text_value(farmer&.ics_id).presence || "-",
            village: target_village_label(target).presence || dashboard_text_value(farmer&.village_name).presence || dashboard_text_value(farmer&.village_id).presence || "-",
            vrp: target.vrp&.name.presence || "-",
            fcoc: target.fco_name.presence || target.vrp&.fcoc.presence || target.fco_id.presence || "-",
            cluster_incharge: target.vrp&.cluster_incharge.presence || "-",
            jeevika_jankar_name: target.vrp&.name.presence || "-",
            target_owner: target.vrp&.name.presence || "-",
            registered_by: target_mapping_registered_by_name(target),
            months: target.month_name.to_s.presence || "-",
            main_activities: activity_entry[:main_activity].presence || target.main_activity_name.to_s.presence || "-",
            sub_activities: activity_entry[:sub_activity].presence || target.activity_name.to_s.presence || "-",
            attendance_count: completed ? 1 : 0,
            assigned_activity_count: 1,
            completed_activity_count: completed ? 1 : 0,
            status: status,
            status_label: training_participation_status_label(status),
            training_dates: completed ? details[:training_dates].presence || "-" : "-",
            last_training_date: completed ? details[:last_training_date].presence || "-" : "-",
            training_register_urls: [],
            training_photo_urls: []
          }
        end
      end
    end
    rows_by_map_key.values.sort_by { |row| [row[:status], row[:farmer_name].to_s.downcase, row[:sub_activities].to_s.downcase] }
  end

  def target_mapping_registered_by_name(target)
    return "-" unless target.respond_to?(:created_by_id) && target.created_by_id.present?

    creator_type = target.created_by_type.to_s
    user = if creator_type == "User" && model_ready?(:User)
      cached_user_find_by(id: target.created_by_id)
    end
    if user
      return [user.try(:first_name), user.try(:last_name)].compact_blank.join(" ").presence ||
        user.try(:full_name).presence ||
        user.try(:user_name).presence ||
        "User ##{target.created_by_id}"
    end

    record = if creator_type == "ModuleRecord" && model_ready?(:ModuleEntry)
      cached_module_record_find_by_id(target.created_by_id)
    end
    if record
      return [
        record.data["name"],
        [record.data["first_name"], record.data["last_name"]].compact_blank.join(" "),
        record.data["user_name"],
        record.data["email"]
      ].compact_blank.first || "User ##{target.created_by_id}"
    end

    "User ##{target.created_by_id}"
  end

  def training_attendance_details_for_targets(targets, month_name: nil, week_number: nil)
    return {} unless model_ready?(:ModuleEntry)

    target_sets = Array(targets).filter_map do |target|
      farmer_ids = training_participation_target_farmer_ids(target)
      farmer_ids.blank? ? nil : [target, farmer_ids]
    end
    return {} if target_sets.blank?

    target_sets_by_farmer_id = Hash.new { |hash, key| hash[key] = [] }
    target_sets.each do |target_set|
      _target, farmer_ids = target_set
      farmer_ids.each { |farmer_id| target_sets_by_farmer_id[farmer_id.to_s] << target_set }
    end
    target_farmer_ids = target_sets_by_farmer_id.keys

    records = ModuleMirror.read_scope("training-form")
      .order(created_at: :desc)
    if month_name.present?
      records = records.where("LOWER(BTRIM(data::jsonb ->> 'month')) = ?", month_name.to_s.strip.downcase)
    end
    records = training_record_scope_for_farmer_ids(records, target_farmer_ids) if target_farmer_ids.any?
    records = records
      .select { |record| week_number.blank? || training_record_week_number(record) == week_number.to_i }

    preload_training_target_mappings_for_records!(records)
    records.each_with_object(Hash.new { |hash, key| hash[key] = { attendance_count: 0, training_dates: [], completed_activity_keys: [] } }) do |record, details|
        selected_farmer_ids = training_record_selected_farmer_ids(record)
        candidate_target_sets = selected_farmer_ids.flat_map { |farmer_id| target_sets_by_farmer_id[farmer_id.to_s] }.uniq
        matching_membership_keys = candidate_target_sets.each_with_object({}) do |(target, farmer_ids), keys|
          next unless training_record_matches_dashboard_target?(record, target, farmer_ids)

          (selected_farmer_ids & farmer_ids).each do |farmer_id|
            unique_farmer_key = training_participation_target_farmer_key(farmer_id)
            membership_key = training_participation_membership_key(unique_farmer_key, target.month_name)
            keys[membership_key] ||= []
            keys[membership_key] |= training_record_completed_activity_keys_for_target(record, target)
          end
        end
        next if matching_membership_keys.blank?

        training_date = bill_display_date(training_summary(record)[:training_date]).presence || bill_display_date(record.created_at)
        matching_membership_keys.each do |membership_key, activity_keys|
          details[membership_key][:attendance_count] += 1
          details[membership_key][:training_dates] |= [training_date].reject(&:blank?)
          details[membership_key][:completed_activity_keys] |= Array(activity_keys)
        end
      end.transform_values do |detail|
        dates = detail[:training_dates].sort_by { |date| parse_module_date(date)&.to_time || Time.zone.local(1900, 1, 1) }
        detail.merge(
          training_dates: dates.join(", "),
          last_training_date: dates.last,
          completed_activity_count: detail[:completed_activity_keys].size,
          completed_activity_keys: detail[:completed_activity_keys]
        )
      end
  end

  def training_farmers_by_id(farmer_ids)
    return {} unless model_ready?(:Afl)

    ids = Array(farmer_ids).map(&:to_s).reject(&:blank?).uniq
    return {} if ids.blank?

    @training_farmers_by_id_cache ||= {}
    missing_ids = ids.reject { |id| @training_farmers_by_id_cache.key?(id) }
    load_training_farmers_in_batches(missing_ids).each do |farmer|
      @training_farmers_by_id_cache[farmer.id.to_s] = farmer
    end
    missing_ids.each { |id| @training_farmers_by_id_cache[id] = nil unless @training_farmers_by_id_cache.key?(id) }

    ids.index_with { |id| @training_farmers_by_id_cache[id] }.compact
  end

  def preload_training_farmers_for_targets!(targets)
    farmer_ids = training_participation_valid_farmer_ids_for_targets(targets)
    training_farmers_by_id(farmer_ids)
  end

  def load_training_farmers_in_batches(farmer_ids)
    Array(farmer_ids).each_slice(5_000).flat_map do |ids|
      Afl
        .where(id: ids)
        .select(:id, :farmer_name, :father_name, :mobile_no, :tracenet_no, :khasara_no, :ics_name, :ics_id, :village_name, :village_id)
        .to_a
    end
  end

  def training_participation_membership_key(farmer_id, month_name)
    [farmer_id.to_s, normalize_dashboard_text(month_name)].join("|")
  end

  def training_participation_target_location_key(target)
    [
      target_ics_label(target).to_s.strip,
      target_village_label(target).to_s.strip
    ].reject(&:blank?).join("|")
  end

  def training_participation_target_activity_key(target)
    training_participation_target_activity_keys(target).first
  end

  def training_participation_target_activity_keys(target)
    training_participation_target_activity_entries(target).map { |entry| entry[:key] }
  end

  def training_participation_target_activity_entries(target)
    main_activity = target.main_activity_name.to_s.strip
    sub_activities = training_activity_values(target.activity_name, normalize: false)
    sub_activities = [target.activity_name.to_s.strip] if sub_activities.blank?

    sub_activities.map do |sub_activity|
      {
        main_activity: main_activity,
        sub_activity: sub_activity,
        key: [
          normalize_dashboard_text(main_activity),
          normalize_dashboard_text(sub_activity)
        ].join("|")
      }
    end.uniq { |entry| entry[:key] }
  end

  def training_record_completed_activity_keys_for_target(record, target)
    summary = training_summary(record)
    record_subjects = training_activity_values(record.data["sub_activities"].presence || summary[:training_subject])
    target_entries = training_participation_target_activity_entries(target)
    matched_entries = target_entries.select do |entry|
      target_subject = normalize_dashboard_text(entry[:sub_activity])
      record_subjects.any? { |subject| dashboard_training_activity_text_matches?(subject, target_subject) }
    end
    if matched_entries.blank? && target_entries.one? && training_record_matches_dashboard_target?(record, target, training_participation_target_farmer_ids(target))
      matched_entries = target_entries
    end
    matched_entries.map { |entry| entry[:key] }
  end

  def training_participation_status_for_activity_progress(attendance_count, completed_count, assigned_count, pending_available: false)
    completed_count = completed_count.to_i
    assigned_count = assigned_count.to_i
    return "pending" if pending_available && assigned_count.zero?
    return "red" if completed_count.zero?
    return "green" if assigned_count.positive? && completed_count >= assigned_count

    "yellow"
  end

  def training_participation_effective_attendance_count(attendance_count, completed_activity_count)
    [attendance_count.to_i, completed_activity_count.to_i].max
  end

  def training_participation_status_for_count(count, pending_available: false)
    count = count.to_i
    return "green" if count >= 2
    return "yellow" if count == 1

    "red"
  end

  def normalize_training_participation_status(status)
    value = status.to_s.strip.downcase
    %w[total unique training_unique completed_map green yellow red pending pending_achievement].include?(value) ? value : nil
  end

  def training_participation_status_label(status)
    {
      "total" => "Multiple Total Target Map",
      "unique" => "Mapped Farmer",
      "no_activity" => "No Activity Mapping",
      "no_training_mapping" => "No Training Mapping",
      "no_training" => "No Training Mapping",
      "training_mapped_no_entry" => "Training Mapped But No Entry",
      "no_entry" => "Training Mapped But No Entry",
      "training_unique" => "Total Complete Farmers",
      "completed_map" => "Multiple Total Complete Training",
      "green" => "1+ Trainings",
      "yellow" => "Only 1 Training",
      "red" => "No Training",
      "pending" => "Pending",
      "pending_achievement" => "Pending Achievement",
      "completed" => "Completed"
    }[status.to_s] || "Farmer"
  end

  def training_participation_status_caption(status)
    {
      "total" => "Farmer x mapped activity target entries.",
      "unique" => "Unique mapped farmers for the selected filters.",
      "no_activity" => "Farmers not mapped to any activity.",
      "no_training_mapping" => "Farmers mapped to activity but not mapped to Farmers' Training.",
      "no_training" => "Farmers mapped to activity but not mapped to Farmers' Training.",
      "training_mapped_no_entry" => "Farmers mapped to Farmers' Training but with zero training entries.",
      "no_entry" => "Farmers mapped to Farmers' Training but with zero training entries.",
      "training_unique" => "Mapped farmers with at least one completed training.",
      "completed_map" => "Multiple total target map me completed training count.",
      "green" => "Farmer attended more than 1 training.",
      "yellow" => "Farmer attended only 1 training.",
      "red" => "Farmer not attended training. Missing training.",
      "pending" => "Month open and farmer training is still pending.",
      "pending_achievement" => "Red and yellow farmer achievement rows."
    }[status.to_s] || "Farmer training participation status."
  end

  def training_participation_rows_csv(rows)
    CSV.generate(headers: true) do |csv|
      csv << training_participation_export_headers
      training_participation_export_rows(rows).each { |row| csv << row }
    end
  end

  def training_participation_export_headers
    [
      "Farmer ID",
      "Farmer",
      "Father Name",
      "Mobile",
      "TraceNet No",
      "ICS",
      "Village",
      "FCOC",
      "ClusterCoordinator",
      "Jeevika Jankar Name",
      "Registered By",
      "Target Months",
      "Main Activities",
      "Sub Activities",
      "Training Count",
      "Status",
      "Training Dates",
      "Last Training Date",
      "Training Register Upload",
      "Training Photo Upload with Geo Tag"
    ]
  end

  def training_participation_export_rows(rows)
    Array(rows).map do |row|
      [
        row[:farmer_id],
        row[:farmer_name],
        row[:father_name],
        row[:mobile_no],
        row[:tracenet_no],
        row[:ics],
        row[:village],
        row[:fcoc],
        row[:cluster_incharge],
        row[:jeevika_jankar_name].presence || row[:target_owner].presence || row[:vrp],
        row[:registered_by],
        row[:months],
        row[:main_activities],
        row[:sub_activities],
        row[:attendance_count],
        row[:status_label],
        row[:training_dates],
        row[:last_training_date],
        Array(row[:training_register_urls]).join(", "),
        Array(row[:training_photo_urls]).join(", ")
      ]
    end
  end

  def training_participation_attachments_zip(rows)
    files = training_participation_attachment_files(rows)

    Zip::OutputStream.write_buffer do |zip|
      files.each do |file|
        zip.put_next_entry(file[:name])
        zip.write(file[:content])
      end
    end.string
  end

  def training_participation_attachment_files(rows)
    used_names = Hash.new(0)

    Array(rows).flat_map do |row|
      attachment_urls = Array(row[:training_register_urls]) + Array(row[:training_photo_urls])
      attachment_urls.filter_map do |url|
        attachment = module_upload_attachment_file(url)
        next if attachment.blank?

        base_name = attachment[:name].presence || "attachment"
        used_names[base_name] += 1
        file_name = if used_names[base_name] > 1
          extension = File.extname(base_name)
          stem = File.basename(base_name, extension)
          "#{stem}-#{used_names[base_name]}#{extension}"
        else
          base_name
        end

        { name: file_name, content: attachment[:content] }
      end
    end
  end

  # A bill row can carry a dozen photos. Those are bundled into one download so
  # the row stays readable, while PDFs and spreadsheets keep their own links
  # because people open those directly.
  BILL_IMAGE_EXTENSIONS = %w[jpg jpeg png gif webp].freeze

  def jeevika_bill_image_upload?(url)
    extension = File.extname(URI.parse(url.to_s).path).delete_prefix(".").downcase
    BILL_IMAGE_EXTENSIONS.include?(extension)
  rescue URI::InvalidURIError
    false
  end

  def jeevika_bill_item_uploads(item)
    other = item["main_activity_type"].to_s.casecmp("other").zero?
    other ? jeevika_bill_other_activity_uploads(item) : jeevika_bill_training_uploads(item)
  end

  def module_upload_attachment_file(url)
    return if url.blank?

    uri = URI.parse(url.to_s)
    path = uri.path.to_s
    return if path.blank?

    public_path = Rails.root.join("public", path.delete_prefix("/"))
    name = File.basename(public_path.to_s)
    return { name: name, content: public_path.binread } if public_path.exist? && public_path.file?

    # Uploads often live on the shared server rather than this machine, which is
    # why UploadsController redirects there. Follow the same fallback so the
    # archive is not silently empty.
    content = remote_module_upload_body(name)
    content.present? ? { name: name, content: content } : nil
  rescue URI::InvalidURIError
    nil
  end

  def remote_module_upload_body(filename)
    origin = UploadsController::MODULE_UPLOAD_FALLBACK_ORIGIN
    return nil unless Rails.env.development? && origin.present?

    uri = URI.parse("#{origin}/uploads/module_records/#{ERB::Util.url_encode(filename)}")
    response = Net::HTTP.start(uri.hostname, uri.port, use_ssl: uri.scheme == "https",
      open_timeout: 4, read_timeout: 15) do |http|
      http.get(uri.request_uri)
    end
    response.is_a?(Net::HTTPSuccess) ? response.body : nil
  rescue StandardError => error
    Rails.logger.warn("Remote module upload fetch failed for #{filename}: #{error.class} - #{error.message}")
    nil
  end

  def training_target_status_cards(targets, month_name: nil, sub_activity_name: nil)
    counts = training_target_status_counts(targets)

    %w[green yellow red].map do |status|
      path_params = { status: status }
      path_params[:training_month] = month_name if month_name.present?
      path_params[:training_sub_activity] = sub_activity_name if sub_activity_name.present?

      {
        status: status,
        title: training_target_status_label(status),
        value: counts[status.to_sym].to_i,
        caption: training_target_status_caption(status),
        path: nil
      }
    end
  end

  def training_target_status_rows(targets)
    dashboard_target_assignment_groups(targets)
      .map { |group| combined_training_target_detail_row(group) }
      .sort_by do |row|
        [
          dashboard_month_index(row[:month]),
          row[:completion_date_sort].presence || Date.new(9999, 12, 31),
          row[:vrp].to_s,
          row[:ics].to_s,
          row[:village].to_s,
          row[:main_activity].to_s,
          row[:sub_activity].to_s
        ]
      end
  end

  def combined_training_target_detail_row(targets)
    targets = Array(targets)
    rows = targets.map { |target| training_target_detail_row(target) }
    first = rows.first
    return first if rows.one?

    main_activities = rows.map { |row| row[:main_activity].to_s.strip }.reject(&:blank?).uniq
    sub_activities = rows.map { |row| row[:sub_activity].to_s.strip }.reject(&:blank?).uniq
    assigned_ids = rows.flat_map { |row| Array(row[:assigned_farmer_ids]) }.map(&:to_s).reject(&:blank?).uniq
    completed_ids = unique_training_farmer_ids(rows.flat_map { |row| Array(row[:completed_farmer_ids]) })
    weekly_ids = (0..3).map do |index|
      unique_training_farmer_ids(rows.flat_map { |row| Array(row[:weekly_completed_farmer_ids])[index] || [] })
    end
    target_quantity = assigned_ids.any? ? assigned_ids.size.to_f : rows.map { |row| row[:target_quantity].to_f }.max.to_f
    completed_quantity = assigned_ids.any? ? completed_ids.size.to_f : rows.map { |row| row[:completed_quantity].to_f }.max.to_f
    completed_quantity = [completed_quantity, target_quantity].min
    pending_quantity = [target_quantity - completed_quantity, 0].max
    progress_percent = target_quantity.positive? ? ((completed_quantity / target_quantity) * 100).round : 0
    status_class = training_target_status_for_percent(progress_percent)

    first.merge(
      target_mapping_ids: rows.map { |row| row[:target_mapping_id] }.compact_blank.uniq,
      main_activity: main_activities.join("\n"),
      sub_activity: sub_activities.join("\n"),
      assigned_farmer_ids: assigned_ids,
      completed_farmer_ids: completed_ids,
      weekly_completed_farmer_ids: weekly_ids,
      weekly_targets: (0..3).map { |index| rows.map { |row| Array(row[:weekly_targets])[index].to_f }.max.to_f },
      weekly_achievements: weekly_ids.map(&:size),
      target_quantity: target_quantity,
      completed_quantity: completed_quantity,
      pending_quantity: pending_quantity,
      progress_percent: progress_percent,
      status_class: status_class,
      status_label: training_target_status_label(status_class),
      training_register_urls: rows.flat_map { |row| Array(row[:training_register_urls]) }.uniq,
      training_photo_urls: rows.flat_map { |row| Array(row[:training_photo_urls]) }.uniq,
      completed_farmers: training_farmers_for_ids(completed_ids).map { |farmer| farmer.merge(status_label: "Completed", status_class: "green") },
      pending_farmers: training_farmers_for_ids(assigned_ids - completed_ids).map { |farmer| farmer.merge(status_label: "Pending", status_class: "red") }
    )
  end

  def training_target_status_counts(targets)
    rows = training_target_status_rows(targets)

    {
      green: rows.count { |row| row[:status_class] == "green" },
      yellow: rows.count { |row| row[:status_class] == "yellow" },
      red: rows.count { |row| row[:status_class] == "red" },
      total: rows.size
    }
  end

  def training_target_status_label(status)
    {
      "green" => "1 Training",
      "yellow" => "2+ Trainings",
      "red" => "No Training"
    }[status.to_s] || "Target"
  end

  def training_target_status_caption(status)
    {
      "green" => "Target 100% completed by Completion Date.",
      "yellow" => "Target progress is 75% to 99%.",
      "red" => "Target progress is below 75% or no training done."
    }[status.to_s] || "Target completion status."
  end

  def normalize_training_target_status(status)
    value = status.to_s.strip.downcase
    %w[green yellow red].include?(value) ? value : nil
  end

  def training_target_status_for_percent(percent)
    value = percent.to_f
    return "green" if value >= 100
    return "yellow" if value >= 75

    "red"
  end

  def training_participation_summary(targets, month_name: nil)
    targets = Array(targets)
    attendance_counts = training_attendance_counts_for_targets(targets, month_name: month_name)
    ics_memberships = Hash.new { |hash, key| hash[key] = { label: "", farmer_ids: [] } }
    village_memberships = Hash.new { |hash, key| hash[key] = { ics: "", village: "", farmer_ids: [] } }

    targets.each do |target|
      farmer_ids = Array(target.respond_to?(:afl_ids) ? target.afl_ids : []).map(&:to_s).reject(&:blank?).uniq
      next if farmer_ids.blank?

      ics = target_ics_label(target)
      village = target_village_label(target)
      ics_key = normalize_dashboard_text(ics)
      village_key = [ics_key, normalize_dashboard_text(village)].join("|")

      ics_memberships[ics_key][:label] = ics
      ics_memberships[ics_key][:farmer_ids].concat(farmer_ids)
      village_memberships[village_key][:ics] = ics
      village_memberships[village_key][:village] = village
      village_memberships[village_key][:farmer_ids].concat(farmer_ids)
    end

    ics_rows = ics_memberships.values.map do |row|
      counts = training_status_counts(row[:farmer_ids].uniq, attendance_counts)
      row.merge(counts)
    end.sort_by { |row| row[:label].to_s }

    village_rows = village_memberships.values.map do |row|
      counts = training_status_counts(row[:farmer_ids].uniq, attendance_counts)
      row.merge(counts)
    end.sort_by { |row| [row[:ics].to_s, row[:village].to_s] }

    {
      totals: training_status_counts(ics_memberships.values.flat_map { |row| row[:farmer_ids] }.uniq, attendance_counts).merge(
        cumulative_participants: attendance_counts.values.sum,
        monthly_unique: attendance_counts.keys.size
      ),
      ics_rows: ics_rows,
      village_rows: village_rows
    }
  end

  def ics_farmer_report_options(records, targets = [])
    record_options = Array(records).map do |record|
      summary = training_summary(record)
      summary[:ics].presence || record.data["ics_block"].presence || record.data["ics"].presence
    end

    target_options = Array(targets).map { |target| target_ics_label(target) }

    (record_options + target_options)
      .map { |value| value.to_s.strip }
      .reject(&:blank?)
      .reject { |value| value == "-" }
      .uniq
      .sort
  end

  def ics_farmer_report_rows(targets, records, selected_ics: nil)
    targets = Array(targets)
    records = Array(records)
    return [] if targets.blank?

    selected_ics_key = normalize_dashboard_text(selected_ics)
    targets = targets.select do |target|
      selected_ics_key.blank? || normalize_dashboard_text(target_ics_label(target)) == selected_ics_key
    end
    return [] if targets.blank?

    farmer_ids = targets.flat_map { |target| target_farmer_ids(target) }.uniq
    farmers_by_id = training_farmers_by_id(farmer_ids)
    farmer_profiles_by_id = dashboard_farmer_profiles_by_id(farmer_ids)

    rows = targets.flat_map do |target|
      target_farmer_ids(target).map do |farmer_id|
        farmer = farmers_by_id[farmer_id.to_s]
        farmer_profile = farmer_profiles_by_id[farmer_id.to_s] || {}
        matching_records = records.select do |record|
          training_record_matches_dashboard_target?(record, target, [farmer_id.to_s])
        end
        summary_rows = matching_records.map { |record| training_summary(record) }
        training_dates = matching_records.map do |record|
          summary = training_summary(record)
          bill_display_date(summary[:training_date]).presence || bill_display_date(record.created_at)
        end.compact_blank.uniq

        {
          farmer_id: farmer_id.to_s,
          farmer_name: dashboard_text_value(farmer_profile[:farmer_name]).presence || dashboard_text_value(farmer&.farmer_name).presence || "Farmer ##{farmer_id}",
          father_name: dashboard_text_value(farmer_profile[:father_name]).presence || dashboard_text_value(farmer&.father_name),
          mobile_no: dashboard_text_value(farmer_profile[:mobile_no]).presence || dashboard_text_value(farmer&.mobile_no),
          tracenet_no: dashboard_text_value(farmer_profile[:tracenet_no]).presence || dashboard_text_value(farmer&.tracenet_no),
          month: target.month_name.presence || "-",
          village: dashboard_text_value(farmer&.village_name).presence || target_village_label(target),
          ics: dashboard_text_value(farmer&.ics_name).presence || dashboard_text_value(farmer&.ics_id).presence || target_ics_label(target),
          vrp_name: target.vrp&.name.presence || "VRP ##{target.vrp_id}",
          main_activity: target.main_activity_name.presence || "-",
          sub_activity: target.activity_name.presence || "-",
          training_date: training_dates.last.presence || "-",
          training_dates: training_dates.join(", ").presence || "-",
          training_register_urls: matching_records.flat_map { |record| module_upload_public_urls(record.data["training_register_upload"]) }.compact_blank.uniq,
          training_photo_urls: matching_records.flat_map { |record| module_upload_public_urls(record.data["training_photo_upload_with_geo_tag"]) }.compact_blank.uniq,
          trained: matching_records.any?,
          participation_count: summary_rows.size
        }
      end
    end

    rows
      .group_by do |row|
        [
          row[:farmer_id],
          row[:ics],
          row[:village],
          row[:vrp_name],
          row[:main_activity],
          row[:sub_activity]
        ]
      end
      .values
      .map do |grouped|
        first = grouped.first
        first.merge(
          training_dates: grouped.map { |row| row[:training_date] }.compact_blank.uniq.join(", ").presence || "-",
          training_register_urls: grouped.flat_map { |row| Array(row[:training_register_urls]) }.compact_blank.uniq,
          training_photo_urls: grouped.flat_map { |row| Array(row[:training_photo_urls]) }.compact_blank.uniq,
          participation_count: grouped.sum { |row| row[:participation_count].to_i }
        )
      end
      .sort_by { |row| [row[:ics].to_s.downcase, row[:farmer_name].to_s.downcase, row[:main_activity].to_s.downcase, row[:sub_activity].to_s.downcase] }
  end

  def ics_farmer_report_summary(rows, selected_ics: nil)
    rows = Array(rows)
    afl_summary = ics_afl_mapping_summary(selected_ics)
    distinct_farmers = rows.map { |row| row[:farmer_id].to_s }.reject(&:blank?).uniq.size

    {
      farmers: afl_summary[:farmers],
      villages: afl_summary[:villages],
      main_activities: rows.map { |row| row[:main_activity].to_s.strip }.reject(&:blank?).reject { |value| value == "-" }.uniq.size,
      sub_activities: rows.map { |row| row[:sub_activity].to_s.strip }.reject(&:blank?).reject { |value| value == "-" }.uniq.size,
      achievement: distinct_farmers,
      trained_farmers: distinct_farmers
    }
  end

  def ics_farmer_report_export_headers
    ["ICS", "Farmer Name", "Father Name", "Mobile No.", "Tracenet No.", "Village", "Jeevika Jankar", "Month", "Main Activity", "Sub Activity", "Training Date", "Register", "Photo"]
  end

  def ics_farmer_report_export_rows(rows)
    Array(rows).map do |row|
      [
        row[:ics].presence || "-",
        row[:farmer_name].presence || "-",
        row[:father_name].presence || "-",
        row[:mobile_no].presence || "-",
        row[:tracenet_no].presence || "-",
        row[:village].presence || "-",
        row[:vrp_name].presence || "-",
        row[:month].presence || "-",
        row[:main_activity].presence || "-",
        row[:sub_activity].presence || "-",
        row[:training_dates].presence || "-",
        Array(row[:training_register_urls]).join(", "),
        Array(row[:training_photo_urls]).join(", ")
      ]
    end
  end

  def ics_afl_mapping_summary(selected_ics)
    return { farmers: 0, villages: 0 } unless model_ready?(:Afl) && selected_ics.present?

    normalized_ics = normalize_dashboard_text(selected_ics)
    afl_rows = Afl
      .where(
        "LOWER(BTRIM(COALESCE(ics_name, ''))) = :ics OR LOWER(BTRIM(COALESCE(ics_id::text, ''))) = :ics",
        ics: normalized_ics
      )
      .pluck(:id, :village_id, :village_name)

    village_keys = afl_rows.filter_map do |_farmer_id, village_id, village_name|
      normalized_id = normalize_dashboard_text(village_id)
      normalized_name = normalize_dashboard_text(village_name)
      normalized_id.present? ? "id:#{normalized_id}" : ("name:#{normalized_name}" if normalized_name.present?)
    end.uniq

    {
      farmers: afl_rows.map(&:first).uniq.size,
      villages: village_keys.size
    }
  end

  def training_attendance_counts_for_targets(targets, month_name: nil)
    return {} unless model_ready?(:ModuleEntry)

    target_sets = Array(targets).filter_map do |target|
      farmer_ids = target_farmer_ids(target)
      farmer_ids.blank? ? nil : [target, farmer_ids]
    end
    return {} if target_sets.blank?

    ModuleMirror.read_scope("training-form")
      .order(created_at: :desc)
      .select { |record| active_module_record?(record) }
      .select { |record| month_name.blank? || normalize_dashboard_text(training_record_month_name(record)) == normalize_dashboard_text(month_name) }
      .each_with_object(Hash.new(0)) do |record, counts|
        matching_farmer_ids = target_sets.each_with_object([]) do |(target, farmer_ids), ids|
          next unless training_record_matches_dashboard_target?(record, target, farmer_ids)

          ids.concat(training_record_selected_farmer_ids(record) & farmer_ids)
        end.uniq

        matching_farmer_ids.each { |farmer_id| counts[farmer_id] += 1 }
      end
  end

  def training_status_counts(farmer_ids, attendance_counts)
    counts = { green: 0, yellow: 0, red: 0, total: farmer_ids.size }

    farmer_ids.each do |farmer_id|
      attended = attendance_counts[farmer_id].to_i
      if attended >= 3
        counts[:green] += 1
      elsif attended.positive?
        counts[:yellow] += 1
      else
        counts[:red] += 1
      end
    end

    counts
  end

  def farmer_training_dashboard_rows(targets, month_name: nil)
    targets = Array(targets)
    return [] if targets.blank? || !model_ready?(:ModuleEntry)

    training_records = ModuleMirror.read_scope("training-form")
      .order(created_at: :desc)
      .select { |record| active_module_record?(record) }
      .select { |record| month_name.blank? || normalize_dashboard_text(training_record_month_name(record)) == normalize_dashboard_text(month_name) }

    grouped_targets = targets.each_with_object({}) do |target, groups|
      farmer_ids = target_farmer_ids(target)
      next if farmer_ids.blank?

      key = dashboard_target_assignment_key(target)
      groups[key] ||= {
        month: target.month_name.presence || "-",
        ics: target_ics_label(target),
        village: target_village_label(target),
        activity: [],
        sub_activity: [],
        farmer_ids: [],
        target_quantity: 0.0,
        targets: []
      }
      groups[key][:activity] |= [target.main_activity_name.presence || "Farmer Training"]
      groups[key][:sub_activity] |= [target.activity_name.presence || "-"]
      groups[key][:farmer_ids] |= farmer_ids
      groups[key][:target_quantity] = [groups[key][:target_quantity], farmer_ids.size.to_f, target.target_quantity.to_f].max
      groups[key][:targets] << target
    end

    grouped_targets.values.map do |group|
      farmer_ids = group[:farmer_ids].uniq
      matching_records = training_records.select do |record|
        group[:targets].any? { |target| training_record_matches_dashboard_target?(record, target, farmer_ids) }
      end.uniq(&:id)
      session_participants = matching_records.flat_map { |record| training_record_selected_farmer_ids(record) & farmer_ids }
      unique_participants = session_participants.uniq
      target_quantity = group[:target_quantity].to_f
      target_detail_rows = [combined_training_target_detail_row(group[:targets])]
      status_counts = training_target_status_counts_for_rows(target_detail_rows)
      farmer_rows = farmer_rows_for_training_group(group[:targets])

      group.merge(
        activity: group[:activity].join("\n"),
        sub_activity: group[:sub_activity].join("\n"),
        sessions: matching_records.size,
        training_photo_count: matching_records.count { |record| module_upload_present?(record.data["training_photo_upload_with_geo_tag"]) },
        register_count: matching_records.count { |record| module_upload_present?(record.data["training_register_upload"]) },
        male_count: matching_records.sum { |record| dashboard_numeric(record.data["male_count"]) },
        female_count: matching_records.sum { |record| dashboard_numeric(record.data["female_count"]) },
        cumulative_participants: session_participants.size,
        unique_monthly: unique_participants.size,
        target_quantity: target_quantity,
        achievement_percent: farmer_rows[:progress_percent],
        training_dates: matching_records.filter_map { |record| bill_display_date(record.data["training_date"]) if record.data["training_date"].present? }.uniq,
        green: status_counts[:green],
        yellow: status_counts[:yellow],
        red: status_counts[:red],
        total: status_counts[:total],
        target_rows: target_detail_rows,
        completed_farmers: farmer_rows[:completed_farmers],
        pending_farmers: farmer_rows[:pending_farmers],
        completed_quantity: farmer_rows[:completed_quantity],
        pending_quantity: farmer_rows[:pending_quantity],
        progress_percent: farmer_rows[:progress_percent]
      )
    end.sort_by do |row|
      [dashboard_month_index(row[:month]), row[:ics].to_s, row[:village].to_s, row[:activity].to_s, row[:sub_activity].to_s]
    end
  end

  def training_target_detail_row(target)
    farmer_ids = target_farmer_ids(target)
    matching_training_records = training_records_matching_dashboard_target(target, farmer_ids)
    completed_farmer_ids = completed_training_farmer_ids_for(target, farmer_ids)
    pending_farmer_ids = farmer_ids - completed_farmer_ids
    target_quantity = target.target_quantity.to_f
    completed_quantity = completed_farmer_ids.size.to_f
    pending_quantity = [target_quantity - completed_quantity, 0].max
    progress_percent = target_quantity.positive? ? ((completed_quantity / target_quantity) * 100).round : 0
    status_class = training_target_status_for_percent(progress_percent)
    weekly_targets = target.respond_to?(:weekly_target_values) ? target.weekly_target_values.map(&:to_f) : [0, 0, 0, 0]
    weekly_completed_farmer_ids = training_weekly_achievement_farmer_ids(target, farmer_ids)
    weekly_achievements = weekly_completed_farmer_ids.map(&:size)

    {
      target_mapping_id: target.id.to_s,
      assigned_farmer_ids: farmer_ids,
      completed_farmer_ids: completed_farmer_ids,
      weekly_completed_farmer_ids: weekly_completed_farmer_ids,
      month: target.month_name.presence || "-",
      vrp: target.vrp&.name.presence || "VRP ##{target.vrp_id}",
      fco: target.vrp&.fcoc.presence || "-",
      cluster_incharge: target.vrp&.cluster_incharge.presence || "-",
      post: target.vrp&.role.presence || "-",
      ics: target.ics_name.presence || target.ics_id.presence || "-",
      village: target.village_name.presence || target.village_id.presence || "-",
      main_activity: target.main_activity_name.presence || "Farmer Training",
      sub_activity: target.activity_name.presence || "-",
      completion_date: target.completion_date&.strftime("%d-%m-%Y") || "-",
      completion_date_sort: target.completion_date,
      target_quantity: target_quantity,
      weekly_targets: weekly_targets,
      weekly_achievements: weekly_achievements,
      completed_quantity: completed_quantity,
      pending_quantity: pending_quantity,
      progress_percent: progress_percent,
      status_label: training_target_status_label(status_class),
      status_class: status_class,
      training_register_urls: matching_training_records.flat_map { |record| module_upload_public_urls(record.data["training_register_upload"]) }.uniq,
      training_photo_urls: matching_training_records.flat_map { |record| module_upload_public_urls(record.data["training_photo_upload_with_geo_tag"]) }.uniq,
      completed_farmers: training_farmers_for_ids(completed_farmer_ids).map { |farmer| farmer.merge(status_label: "Completed", status_class: "green") },
      pending_farmers: training_farmers_for_ids(pending_farmer_ids).map { |farmer| farmer.merge(status_label: "Pending", status_class: "red") }
    }
  end

  def training_weekly_achievement_values(target, farmer_ids)
    training_weekly_achievement_farmer_ids(target, farmer_ids).map(&:size)
  end

  def training_weekly_achievement_farmer_ids(target, farmer_ids)
    farmer_ids = Array(farmer_ids).map(&:to_s).reject(&:blank?).uniq
    return Array.new(4) { [] } if farmer_ids.blank? || !model_ready?(:ModuleEntry)

    weekly_farmer_ids = Array.new(4) { [] }
    matching_training_records_for_target(target, farmer_ids).each do |record|
      training_date = parse_module_date(training_summary(record)[:training_date]) || record.created_at&.to_date
      next unless training_date

      week_index = [((training_date.day - 1) / 7), 3].min
      weekly_farmer_ids[week_index] |= training_record_selected_farmer_ids(record) & farmer_ids
    end

    weekly_farmer_ids
  end

  def training_record_week_number(record)
    training_date = parse_module_date(training_summary(record)[:training_date]) || record.created_at&.to_date
    return unless training_date

    [((training_date.day - 1) / 7) + 1, 4].min
  end

  def training_target_status_counts_for_rows(rows)
    rows = Array(rows)

    {
      green: rows.count { |row| row[:status_class] == "green" },
      yellow: rows.count { |row| row[:status_class] == "yellow" },
      red: rows.count { |row| row[:status_class] == "red" },
      total: rows.size
    }
  end

  def farmer_rows_for_training_group(targets)
    target_rows = Array(targets)
    return {
      completed_farmers: [],
      pending_farmers: [],
      completed_quantity: 0,
      pending_quantity: 0,
      progress_percent: 0
    } if target_rows.blank?

    completed_farmer_ids = unique_training_farmer_ids(target_rows.flat_map do |target|
      completed_training_farmer_ids_for(target, target_farmer_ids(target))
    end)
    target_farmer_ids = target_rows.flat_map { |target| target_farmer_ids(target) }.uniq
    pending_farmer_ids = target_farmer_ids - completed_farmer_ids
    completed_quantity = completed_farmer_ids.size
    pending_quantity = pending_farmer_ids.size
    total_quantity = target_farmer_ids.size
    progress_percent = total_quantity.positive? ? ((completed_quantity.to_f / total_quantity) * 100).round : 0

    {
      completed_farmers: training_farmers_for_ids(completed_farmer_ids).map { |farmer| farmer.merge(status_label: "Completed", status_class: "green") },
      pending_farmers: training_farmers_for_ids(pending_farmer_ids).map { |farmer| farmer.merge(status_label: "Pending", status_class: "red") },
      completed_quantity: completed_quantity,
      pending_quantity: pending_quantity,
      progress_percent: progress_percent
    }
  end

  def target_farmer_ids(target)
    return [] unless target.respond_to?(:afl_ids)

    @target_farmer_ids_cache ||= {}
    cache_key = target.respond_to?(:id) && target.id.present? ? target.id : target.object_id
    @target_farmer_ids_cache[cache_key] ||= Array(target.afl_ids).map(&:to_s).reject(&:blank?).uniq
  end

  # Village ids a target covers, whichever shape they were saved in.
  def target_village_ids(target)
    return [] unless target.respond_to?(:village_id)

    raw = target.village_id
    values = raw.is_a?(String) && raw.strip.start_with?("[") ? (JSON.parse(raw) rescue []) : Array(raw)
    values.flatten
      .flat_map { |value| value.to_s.split(",") }
      .map { |value| value.to_s.split("||").first.to_s.strip }
      .reject(&:blank?)
      .uniq
  end

  # Everyone currently registered in the target's villages, not just the farmers
  # picked when the target was mapped. The mapped number stays the target; the
  # Jeevika Jankar still chooses who they actually worked with, including
  # farmers registered after the mapping was saved.
  def target_live_farmer_ids(target)
    @target_live_farmer_ids_cache ||= {}
    key = target.respond_to?(:id) && target.id.present? ? target.id : target.object_id
    return @target_live_farmer_ids_cache[key] if @target_live_farmer_ids_cache.key?(key)

    village_ids = target_village_ids(target)
    ids = target_farmer_ids(target)

    if village_ids.any?
      if model_ready?(:Afl)
        @target_live_local_village_ids ||= {}
        @target_live_local_village_ids[village_ids] ||= Afl.where(village_id: village_ids).pluck(:id).map(&:to_s)
        ids += @target_live_local_village_ids[village_ids]
      end
      ids += village_external_farmer_ids(village_ids)
    end

    @target_live_farmer_ids_cache[key] = ids.map(&:to_s).reject(&:blank?).uniq
  end

  # Load all local and external village farmers once before building target
  # rows. Previously each target performed its own AFL/cache reads.
  def preload_live_target_farmers!(targets)
    village_ids = Array(targets).flat_map { |target| target_village_ids(target) }.uniq
    return if village_ids.blank?

    @target_live_local_village_ids ||= {}
    @training_farmers_by_id_cache ||= {}
    if model_ready?(:Afl)
      farmers = Afl
        .where(village_id: village_ids)
        .select(:id, :farmer_name, :father_name, :mobile_no, :tracenet_no, :khasara_no, :ics_name, :ics_id, :village_name, :village_id)
        .to_a
      farmers.each { |farmer| @training_farmers_by_id_cache[farmer.id.to_s] = farmer }
      farmers_by_village = farmers.group_by { |farmer| farmer.village_id.to_s }
      Array(targets).each do |target|
        target_villages = target_village_ids(target)
        @target_live_local_village_ids[target_villages] = target_villages.flat_map do |village_id|
          Array(farmers_by_village[village_id.to_s]).map { |farmer| farmer.id.to_s }
        end
      end
    end

    preload_village_external_farmer_details!(village_ids)
  end

  # Cached per village so repeated targets in one request, and repeated requests
  # within a few minutes, do not re-hit the farmer API.
  def village_external_farmer_ids(village_ids)
    @village_external_farmer_ids_cache ||= {}

    village_ids.flat_map do |village_id|
      @village_external_farmer_ids_cache[village_id] ||= village_external_farmer_details([village_id]).keys
    end
  end

  def training_participation_target_farmer_ids(target)
    valid_ids = training_participation_existing_farmer_id_set([target])
    target_farmer_ids(target).select { |farmer_id| valid_ids.include?(farmer_id.to_s) }
  end

  def training_participation_valid_farmer_ids_for_targets(targets)
    targets = Array(targets)
    valid_ids = training_participation_existing_farmer_id_set(targets)
    targets.flat_map { |target| target_farmer_ids(target) }
      .map(&:to_s)
      .select { |farmer_id| valid_ids.include?(farmer_id) }
      .uniq
  end

  def training_participation_valid_farmer_keys_for_targets(targets)
    farmer_ids = training_participation_valid_farmer_ids_for_targets(targets)
    training_farmers_by_id(farmer_ids)
    farmer_ids
      .map { |farmer_id| training_participation_target_farmer_key(farmer_id) }
      .uniq
  end

  def training_participation_existing_farmer_id_set(targets)
    ids = Array(targets).flat_map { |target| target_farmer_ids(target) }.map(&:to_s).reject(&:blank?).uniq
    return Set.new if ids.blank? || !model_ready?(:Afl)

    @training_participation_existing_farmer_ids_cache ||= {}
    missing_ids = ids.reject { |id| @training_participation_existing_farmer_ids_cache.key?(id) }
    if missing_ids.any?
      existing_ids = Afl.where(id: missing_ids).pluck(:id).map(&:to_s).to_set
      missing_ids.each { |id| @training_participation_existing_farmer_ids_cache[id] = existing_ids.include?(id) }
    end

    Set.new(ids.select { |id| @training_participation_existing_farmer_ids_cache[id] })
  end

  # Target Mapping treats every assigned AFL ID as one unique farmer. Dashboard
  # achievement must use those exact IDs and only remove repeated attendance.
  def unique_training_farmer_ids(farmer_ids)
    Array(farmer_ids).map(&:to_s).reject(&:blank?).uniq
  end

  def new_farmer_target_mapping?(target)
    target_farmer_ids(target).blank? && target.target_quantity.to_f.positive?
  end

  def add_farmer_form_mappings
    return @add_farmer_form_mappings if defined?(@add_farmer_form_mappings)
    return [] unless model_ready?(:TargetMapping)

    scope = TargetMapping.includes(:vrp).order(:village_name, :village_id, :id)
      .select { |target| new_farmer_target_mapping?(target) }
    if vrp_login_user?
      vrp = current_vrp_record
      return [] unless vrp

      scope = scope.select { |target| target.vrp_id.to_s == vrp.id.to_s }
    elsif !admin_dashboard_user?
      visible_vrp_ids = add_farmer_visible_vrp_ids
      return [] if visible_vrp_ids.blank?

      scope = scope.select { |target| visible_vrp_ids.include?(target.vrp_id.to_s) }
    end

    @add_farmer_form_mappings = scope.map { |target| add_farmer_mapping_payload(target) }
  end

  def add_farmer_visible_vrp_ids
    ids = module_cluster_visible_vrp_ids.map(&:to_s)
    current_ids = dashboard_current_app_user_ids
    if current_ids.any? && model_ready?(:Vrp)
      scope = Vrp.where(created_by_id: current_ids)
      scope = scope.or(Vrp.where(user_id: current_ids)) if Vrp.column_names.include?("user_id")
      ids.concat(scope.pluck(:id).map(&:to_s))
    end

    ids.reject(&:blank?).uniq
  end

  def add_farmer_mapping_payload(target)
    village_label = target.village_name.presence || target.village_id.to_s
    vrp = target.vrp

    {
      id: target.id.to_s,
      vrp_id: target.vrp_id.to_s,
      jeevika_jankar_name: vrp&.name.presence || vrp&.user_name.presence || "Jeevika Jankar ##{target.vrp_id}",
      contact_number: vrp&.mobile_no.to_s.gsub(/\D/, "").last(10),
      fco_id: target.fco_id.to_s,
      fco_name: target.fco_name.to_s,
      ics_id: target.ics_id.to_s,
      ics_name: target.ics_name.to_s,
      village_id: target.village_id.to_s,
      village_name: target.village_name.to_s,
      label: village_label,
      target_quantity: target.target_quantity.to_i.to_s
    }
  end

  def dashboard_selected_training_month_name
    params[:training_month].presence || params[:dashboard_month].presence
  end

  def default_vrp_dashboard_month(month_options, targets = nil)
    target_months = Array(targets)
      .filter_map { |target| target.respond_to?(:month_name) ? target.month_name.to_s.strip.presence : nil }
      .uniq
    preferred_options = target_months.presence || Array(month_options)
    current_month = Date.current.strftime("%B")
    preferred_options.find { |month| normalize_dashboard_text(month) == normalize_dashboard_text(current_month) } || preferred_options.last
  end

  def dashboard_selected_training_sub_activity_name
    params[:training_sub_activity].presence
  end

  def dashboard_targets_for_filters(targets, month_name, sub_activity_name)
    return [] if month_name.blank? || sub_activity_name.blank?

    month_targets = dashboard_targets_for_month(targets, month_name)
    month_targets.select { |target| normalize_dashboard_text(target.activity_name) == normalize_dashboard_text(sub_activity_name) }
  end

  def dashboard_targets_for_month(targets, month_name)
    targets = Array(targets)
    return targets if month_name.blank?

    targets.select { |target| normalize_dashboard_text(target.month_name) == normalize_dashboard_text(month_name) }
  end

  def dashboard_sub_activity_options_for_targets(targets, month_name)
    return [] if month_name.blank?

    Array(targets)
      .map { |target| target.activity_name.to_s.strip }
      .reject(&:blank?)
      .uniq
      .sort_by { |sub_activity| sub_activity.downcase }
  end

  def dashboard_month_options_for_targets(targets)
    target_months = Array(targets).map { |target| target.month_name.to_s.strip }
    master_months = month_master_month_options

    (target_months + master_months)
      .reject(&:blank?)
      .uniq
      .sort_by { |month| [dashboard_month_index(month), month] }
  end

  def training_record_selected_farmer_ids(record)
    @training_record_farmer_ids_cache ||= {}
    @training_record_farmer_ids_cache[record.id] ||= Array(record.data["selected_farmer_ids"])
      .map(&:to_s).reject(&:blank?).uniq
  end

  def training_record_matches_dashboard_target?(record, target, target_farmer_ids)
    @training_record_target_match_cache ||= {}
    cache_key = [record.id, target.id]
    return @training_record_target_match_cache[cache_key] if @training_record_target_match_cache.key?(cache_key)

    selected_farmer_ids = training_record_selected_farmer_ids(record)
    return @training_record_target_match_cache[cache_key] = false if selected_farmer_ids.blank?
    return @training_record_target_match_cache[cache_key] = false unless training_record_matches_month?(record, target.month_name)
    return @training_record_target_match_cache[cache_key] = false unless training_record_vrp_scope_matches?(record, target.vrp)
    return @training_record_target_match_cache[cache_key] = false unless training_record_target_location_matches?(record, target)
    # These are the same AND predicates. Reject cheap scope mismatches before
    # resolving referenced assignments/signatures across the target catalogue.
    return @training_record_target_match_cache[cache_key] = false unless training_record_target_assignment_matches?(record, target)

    summary = training_summary(record)
    topics = training_activity_values(record.data["main_activities"].presence || summary[:training_topic])
    subjects = training_activity_values(record.data["sub_activities"].presence || summary[:training_subject])
    target_topic = normalize_dashboard_text(target.main_activity_name)
    target_subject = normalize_dashboard_text(target.activity_name)

    topic_matches = topics.any? { |topic| dashboard_training_activity_text_matches?(topic, target_topic) }
    subject_matches = subjects.any? { |subject| dashboard_training_activity_text_matches?(subject, target_subject) }
    @training_record_target_match_cache[cache_key] = topic_matches && subject_matches
  end

  def training_record_target_assignment_matches?(record, target)
    mapping_ids = Array(record.data["target_mapping_ids"].presence || record.data["target_mapping_id"])
      .map(&:to_s).reject(&:blank?).uniq
    return true if mapping_ids.blank?
    return true if mapping_ids.include?(target.id.to_s)

    mapped_targets = mapping_ids.filter_map { |mapping_id| training_target_mapping_for_dashboard(mapping_id) }
    return true if mapped_targets.blank?

    target_key = dashboard_target_assignment_key(target)
    target_signature = dashboard_target_assignment_signature(target)
    mapped_targets.any? do |mapped_target|
      dashboard_target_assignment_key(mapped_target) == target_key ||
        dashboard_target_assignment_signature(mapped_target) == target_signature
    end || training_record_target_fields_match?(record, target)
  end

  def training_record_target_fields_match?(record, target)
    data = record.data || {}
    record_month = normalize_dashboard_text(data["month"].presence || data["training_month"])
    record_ics = normalize_dashboard_text(data["ics_block"].presence || data["ics"])
    record_village = normalize_dashboard_text(data["gram_name"].presence || data["village"])

    return false if record_month.present? && record_month != normalize_dashboard_text(target.month_name)

    target_ics_values = [target.ics_id, target.ics_name].map { |value| normalize_dashboard_text(value) }.reject(&:blank?)
    target_village_values = [target.village_id, target.village_name].map { |value| normalize_dashboard_text(value) }.reject(&:blank?)
    return false if record_ics.present? && target_ics_values.present? && !target_ics_values.include?(record_ics)
    return false if record_village.present? && target_village_values.present? && !target_village_values.include?(record_village)

    record_topics = training_activity_values(data["main_activities"].presence || data["main_activity"].presence || data["training_topic"])
    record_subjects = training_activity_values(data["sub_activities"].presence || data["sub_activity"].presence || data["training_subject"])
    target_topic = normalize_dashboard_text(target.main_activity_name)
    target_subject = normalize_dashboard_text(target.activity_name)
    topic_matches = record_topics.blank? || record_topics.any? { |topic| dashboard_training_activity_text_matches?(topic, target_topic) }
    subject_matches = record_subjects.blank? || record_subjects.any? { |subject| dashboard_training_activity_text_matches?(subject, target_subject) }
    topic_matches && subject_matches
  end

  # Training forms can reference many target mapping IDs. Looking up each ID
  # individually turned a single dashboard load into hundreds of SQL queries.
  # Dashboard targets are already loaded with their VRP association, so use
  # that request-local index first and only query IDs outside the visible scope.
  def training_target_mapping_for_dashboard(mapping_id)
    mapping_id = mapping_id.to_s
    return nil if mapping_id.blank?

    @training_record_target_mapping_cache ||= {}
    return @training_record_target_mapping_cache[mapping_id] if @training_record_target_mapping_cache.key?(mapping_id)

    # Reuse the dashboard's rows only when that screen has already loaded them.
    # Bill totals/selected-target lookups must not load every mapping and owner.
    @dashboard_target_mapping_index ||= Array(@dashboard_target_mappings).index_by { |target| target.id.to_s }
    return @training_record_target_mapping_cache[mapping_id] = @dashboard_target_mapping_index[mapping_id] if @dashboard_target_mapping_index.key?(mapping_id)

    @training_record_target_mapping_cache[mapping_id] = TargetMapping.includes(:vrp).find_by(id: mapping_id)
  end

  # Training forms may reference thousands of target mapping IDs. Resolve all
  # of them once per request instead of falling back to one SELECT per ID.
  def preload_training_target_mappings_for_records!(records)
    return unless model_ready?(:TargetMapping)

    mapping_ids = Array(records).flat_map do |record|
      Array(record.data["target_mapping_ids"].presence || record.data["target_mapping_id"])
    end.map(&:to_s).reject(&:blank?).uniq
    return if mapping_ids.blank?

    @training_record_target_mapping_cache ||= {}
    # Reuse the dashboard's rows only when that screen has already loaded them.
    # Bill totals/selected-target lookups must not load every mapping and owner.
    @dashboard_target_mapping_index ||= Array(@dashboard_target_mappings).index_by { |target| target.id.to_s }

    mapping_ids.each do |mapping_id|
      if @dashboard_target_mapping_index.key?(mapping_id)
        @training_record_target_mapping_cache[mapping_id] = @dashboard_target_mapping_index[mapping_id]
      end
    end

    missing_ids = mapping_ids.reject { |mapping_id| @training_record_target_mapping_cache.key?(mapping_id) }
    return if missing_ids.blank?

    missing_ids.each { |mapping_id| @training_record_target_mapping_cache[mapping_id] = nil }
    # find_in_batches keeps the batch size and primary key order find_each used,
    # so the cache is filled in the same sequence. The only change is that the
    # Jeevika Jankar arrives via preload_target_vrps! instead of includes(:vrp),
    # which leaves out agreement_signature_data - nothing reached from this
    # cache reads the signature, and a form referencing thousands of mappings
    # pays for one image per mapping otherwise.
    TargetMapping.where(id: missing_ids).find_in_batches do |batch|
      preload_target_vrps!(batch)
      batch.each { |target| @training_record_target_mapping_cache[target.id.to_s] = target }
    end
  end

  def training_record_target_location_matches?(record, target)
    record_ics = normalize_dashboard_text(record.data["ics_block"].presence || record.data["ics"])
    record_village = normalize_dashboard_text(record.data["gram_name"].presence || record.data["village"])
    target_ics_values = [target.ics_id, target.ics_name].map { |value| normalize_dashboard_text(value) }.reject(&:blank?)
    target_village_values = [target.village_id, target.village_name].map { |value| normalize_dashboard_text(value) }.reject(&:blank?)

    ics_matches = record_ics.blank? || target_ics_values.blank? || target_ics_values.include?(record_ics)
    village_matches = record_village.blank? || target_village_values.blank? || target_village_values.include?(record_village)
    ics_matches && village_matches
  end

  # A target mapping can contain several configured training modules in one
  # activity label, while each training form saves only the module delivered in
  # that session. Treat the individual module as belonging to that combined
  # target without allowing an unrelated activity to complete it.
  def dashboard_training_activity_text_matches?(record_value, target_value)
    @training_activity_label_matches ||= {}
    key = [record_value.to_s, target_value.to_s]
    return @training_activity_label_matches[key] if @training_activity_label_matches.key?(key)

    record_label = normalize_training_activity_label(record_value)
    target_label = normalize_training_activity_label(target_value)
    result = record_label.blank? || target_label.blank? || record_label == target_label ||
      target_label.include?(record_label) || record_label.include?(target_label)

    # Cache only this pure text comparison, not target visibility/completion.
    # Snapshot inputs so String#replace cannot change an existing cache key.
    @training_activity_label_matches.clear if @training_activity_label_matches.size >= 4096
    @training_activity_label_matches[key.map { |value| value.dup.freeze }.freeze] = result
  end

  def normalize_training_activity_label(value)
    normalize_dashboard_text(value)
      .sub(/\A\d+[\.)]\s*/, "")
      .gsub(/([,\n;])\s*\d+[\.)]\s*/, "\\1 ")
      .squeeze(" ")
      .strip
  end

  TRAINING_RECORD_OWNER_KEYS = %w[
    jeevika_jankar_id vrp_id select_vrp vrp_name jeevika_jankar_name trainer_contact trainer_name
  ].map(&:freeze).freeze

  def training_record_owner_values(record)
    @training_record_owner_values_cache ||= {}.compare_by_identity
    inputs = TRAINING_RECORD_OWNER_KEYS.map { |key| record.data[key].to_s }
    cached_training_owner_values(@training_record_owner_values_cache, record, inputs) do
      inputs.map { |value| normalize_dashboard_text(value) }.reject(&:blank?)
    end
  end

  def training_vrp_owner_values(vrp)
    @training_vrp_owner_values_cache ||= {}.compare_by_identity
    inputs = [vrp.id, vrp.name, vrp.user_name, vrp.mobile_no].map(&:to_s)
    cached_training_owner_values(@training_vrp_owner_values_cache, vrp, inputs) do
      [*inputs, [vrp.name, vrp.mobile_no.presence].compact_blank.join(" - ")]
        .map { |value| normalize_dashboard_text(value) }.reject(&:blank?)
    end
  end

  # Bill progress compares the same training/JJ identities across many target
  # rows. Cache only the normalization, never the ownership decision. Snapshot
  # the inputs so edits (including String#replace) invalidate immediately, and
  # return independent strings/arrays just as the uncached helpers did.
  def cached_training_owner_values(cache, object, inputs)
    cached = cache[object]
    return cached.last.map(&:dup) if cached && cached.first == inputs

    values = yield
    cache[object] = [inputs.map(&:dup), values.map(&:dup)]
    values
  end

  def training_record_vrp_scope_matches?(record, vrp)
    return true unless vrp

    record_values = training_record_owner_values(record)
    return true if record_values.blank?

    (record_values & training_vrp_owner_values(vrp)).any?
  end

  def module_upload_present?(value)
    case value
    when Array then value.any? { |item| module_upload_present?(item) }
    when Hash then value.values.any? { |item| module_upload_present?(item) }
    else value.to_s.strip.present?
    end
  end

  def module_upload_public_url(value)
    module_upload_public_urls(value).first.to_s
  end

  def module_upload_public_urls(value)
    paths = case value
            when Array then value.flat_map { |item| module_upload_paths(item) }
            when Hash then value.values.flat_map { |item| module_upload_paths(item) }
            else module_upload_paths(value)
            end

    paths.compact_blank.reject { |path| path == "-" }.uniq.map do |path|
      next path if path.match?(/\Ahttps?:\/\//i)

      path = "/#{path}" unless path.start_with?("/")
      # A normal web request keeps the public absolute URL. The helper is also
      # used by invoice/export code outside a request context, where the saved
      # relative upload path is already the correct public value.
      base_url = request&.base_url.to_s
      base_url.present? ? "#{base_url}#{path}" : path
    end
  end

  def module_upload_paths(value)
    case value
    when Array then value.flat_map { |item| module_upload_paths(item) }
    when Hash then value.values.flat_map { |item| module_upload_paths(item) }
    else [value.to_s.strip]
    end
  end

  def dashboard_filter_export_rows
    rows = []
    rows << ["Dashboard Filter Export"]
    rows << ["Generated At", @dashboard_generated_at&.strftime("%d-%m-%Y %I:%M %p")]
    rows << []
    rows << ["Active Filters"]
    rows << ["Search", params[:search].presence || "All"]
    rows << ["Activity", params[:activity].presence || "All"]
    rows << ["FCO", params[:fcoc].presence || "All"]
    rows << ["Cluster Incharge", params[:cluster_incharge].presence || "All"]
    rows << ["Month", params[:month].presence || "All"]
    rows << ["Post", params[:post].presence || "All"]
    rows << ["VRP", params[:vrp_id].presence || "All"]
    rows << []

    rows << ["Dashboard Cards"]
    rows << ["Title", "Value", "Caption"]
    Array(@dashboard_summary_cards).each do |card|
      rows << [card[:title], card[:value], card[:caption]]
    end
    Array(@dashboard_cards).each do |card|
      title = card.is_a?(Hash) ? card[:title] : card[0]
      value = card.is_a?(Hash) ? card[:value] : card[1]
      caption = card.is_a?(Hash) ? card[:caption] : card[2]
      rows << [title, value, caption]
    end
    rows << []

    Array(@dashboard_reports).each do |report|
      next if report[:clock]
      next if Array(report[:headers]).blank?

      rows << [report[:title].to_s]
      rows << Array(report[:headers])
      Array(report[:rows]).each do |row|
        rows << Array(row).map { |cell| dashboard_detail_cell_text(cell) }
      end
      rows << []
    end

    if Array(@farmer_training_dashboard_rows).any?
      rows << ["Farmer Training Targets"]
      rows << ["Month", "ICS", "Village", "Main Activity", "Sub Activity", "Target", "Completed", "Pending", "Progress %"]
      Array(@farmer_training_dashboard_rows).each do |row|
        rows << [
          row[:month] || "-",
          row[:ics] || "-",
          row[:village] || "-",
          row[:activity] || "-",
          row[:sub_activity] || "-",
          row[:target_quantity] || "-",
          row[:completed_quantity] || "-",
          row[:pending_quantity] || "-",
          row[:progress_percent] || "-"
        ]
      end
      rows << []
    end

    rows
  end

  def dashboard_month_index(month_name)
    Date::MONTHNAMES.index(month_name.to_s.strip.capitalize) || 13
  end

  def training_participation_month_open?(month_name)
    month_index = dashboard_month_index(month_name)
    return false if month_index > 12

    today = Time.zone.today
    month_end = Date.civil(today.year, month_index, -1)
    today <= month_end
  end

  def target_ics_label(target)
    target.ics_name.presence || module_record_label_for_dashboard("ics-master", target.ics_id, "ics_name").presence || target.ics_id.presence || "-"
  end

  def target_village_label(target)
    target.village_name.presence || module_record_label_for_dashboard("village-master", target.village_id, "village_name").presence || target.village_id.presence || "-"
  end

  def user_hierarchy_dashboard_report(summary)
    {
      title: "User Hierarchy",
      dom_id: "user_hierarchy_report",
      headers: ["Name", "Reports To", "Level"],
      rows: summary[:rows].presence || [["No mapped user", "-", "-"]]
    }
  end

  def user_hierarchy_dashboard_summary
    @user_hierarchy_dashboard_summary ||= begin
      rows = user_hierarchy_dashboard_rows
      level_2_rows = rows.select { |row| row[2].to_s == "Level 2" }
      level_3_rows = rows.select { |row| row[2].to_s == "Level 3" }
      {
        level_2_total: level_2_rows.size,
        level_3_total: level_3_rows.size,
        total: rows.size,
        rows: rows
      }
    end
  end

  def user_hierarchy_dashboard_rows
    return [] unless model_ready?(:ModuleEntry)

    current_labels = current_dashboard_user_labels
    return [] if current_labels.blank? && !admin_dashboard_user?

    rows = []
    ModuleMirror.relation_for("user-hierarchy-mapping")
      .order(updated_at: :desc)
      .select { |record| active_module_record?(record) }
      .each do |record|
        level_1_user = record.data["level_1_user"].to_s.strip
        hierarchy_mappings_for_dashboard(record).each do |mapping|
          level_2_user = mapping["level_2_user"].to_s.strip
          level_3_users = collapsed_hierarchy_users(mapping["level_3_users"])

          if admin_dashboard_user? || dashboard_user_label_matches?(level_1_user, current_labels)
            rows << [level_2_user, level_1_user, "Level 2"] if level_2_user.present?
            level_3_users.each do |level_3_user|
              rows << [level_3_user, level_2_user.presence || level_1_user, "Level 3"]
            end
          elsif dashboard_user_label_matches?(level_2_user, current_labels)
            level_3_users.each do |level_3_user|
              rows << [level_3_user, level_2_user, "Level 3"]
            end
          end
        end
      end

    rows.reject { |row| row[0].blank? }.uniq
  end

  def hierarchy_mappings_for_dashboard(record)
    raw_mappings = record.data["level_2_mappings"]
    raw_mappings = raw_mappings.values if raw_mappings.is_a?(Hash)
    mappings = Array(raw_mappings).filter_map do |mapping|
      mapping = mapping.to_h if mapping.respond_to?(:to_h)
      next unless mapping.is_a?(Hash)

      level_2_users = collapsed_hierarchy_users(mapping["level_2_user"])
      level_3_users = collapsed_hierarchy_users(mapping["level_3_users"])
      level_2_users.map { |level_2_user| { "level_2_user" => level_2_user, "level_3_users" => level_3_users } }
    end
    mappings.flatten!

    return mappings if mappings.any?

    level_3_users = collapsed_hierarchy_users(record.data["level_3_users"].presence || record.data["level_3_user"])
    collapsed_hierarchy_users(record.data["level_2_users"].presence || record.data["level_2_user"]).map do |level_2_user|
      {
        "level_2_user" => level_2_user,
        "level_3_users" => level_3_users
      }
    end
  end

  def current_dashboard_user_labels
    name = current_app_user&.dig("name").to_s.strip
    username = current_app_user&.dig("username").to_s.strip
    role = current_app_user&.dig("role").presence || current_app_user&.dig("role_name")

    [
      name,
      username,
      role.present? && name.present? ? "#{name} (#{role})" : nil,
      role.present? && username.present? ? "#{username} (#{role})" : nil
    ].compact_blank.uniq
  end

  def dashboard_user_label_matches?(stored_label, current_labels)
    stored_values = dashboard_user_label_match_values(stored_label)
    return false if stored_values.blank?

    current_labels.any? do |label|
      (stored_values & dashboard_user_label_match_values(label)).any?
    end
  end

  def dashboard_user_label_match_values(label)
    normalized = normalize_dashboard_user_label(label)
    base = normalize_dashboard_user_label(label.to_s.sub(/\s*\([^)]*\)\s*\z/, ""))

    [normalized, base].compact_blank.reject { |value| value.length < 3 }.uniq
  end

  def normalize_dashboard_user_label(label)
    cached_normalized_person_label(label) { label.to_s.downcase.gsub(/[^a-z0-9]+/, " ").squish }
  end

  # Saved labels often carry the role in brackets ("Akash Mandal (FCO-C Turekela)").
  # Match the same way VrpAccess does so a transfer saved on one screen is
  # recognised on another.
  def normalize_approver_label(label)
    label.to_s.sub(/\s*\([^)]*\)\s*\z/, "").strip.downcase
  end

  def vrp_declaration_acceptance_report
    rows = if model_ready?(:Vrp) && Vrp.column_names.include?("agreement_accepted_at")
      Vrp.where.not(agreement_accepted_at: nil)
        .order(agreement_accepted_at: :desc)
        .map do |vrp|
          [
            vrp.name.presence || "-",
            vrp.user_name.presence || "-",
            vrp.mobile_no.presence || "-",
            vrp.email.presence || "-",
            vrp.agreement_accepted_at&.strftime("%d-%m-%Y %I:%M %p")
          ]
        end
    else
      []
    end

    {
      title: "VRP Declaration Accepted",
      headers: ["VRP", "Username", "Mobile", "Email", "Accepted At"],
      rows: rows.presence || [["No accepted declaration", "-", "-", "-", "-"]]
    }
  end

  def vrp_assigned_target_report
    rows = if model_ready?(:TargetMapping)
      targets = TargetMapping.includes(:vrp)
        .order(updated_at: :desc)
        .limit(100)
        .to_a
      dashboard_target_assignment_groups(targets).map do |group|
          target = group.first
          farmer_count = group.flat_map { |row| target_farmer_ids(row) }.uniq.size
          [
            target.vrp&.name.presence || "VRP ##{target.vrp_id}",
            target.month_name.presence || "-",
            target.village_name.presence || target.village_id.presence || "-",
            group.map(&:main_activity_name).compact_blank.uniq.join("\n").presence || "-",
            group.map(&:activity_name).compact_blank.uniq.join("\n").presence || "-",
            farmer_count.positive? ? farmer_count : group.map(&:farmer_count).max,
            dashboard_quantity(farmer_count.positive? ? farmer_count : group.map { |row| row.target_quantity.to_f }.max)
          ]
        end
    else
      []
    end

    {
      title: "VRP Target Assigned",
      headers: ["VRP", "Month", "Village", "Main Activity", "Sub Activity", "Farmers", "Target"],
      rows: rows.presence || [["No target assigned", "-", "-", "-", "-", "-", "-"]]
    }
  end

  def admin_dashboard_user?
    current_app_user&.dig("user_type").to_s.strip.casecmp("admin").zero?
  end

  def dashboard_global_view_user?
    return true if admin_dashboard_user?

    [
      current_app_user&.dig("role"),
      current_app_user&.dig("role_name"),
      current_app_user&.dig("stakeholder_role"),
      current_app_user&.dig("user_management_role"),
      current_app_user&.dig("person_type")
    ].compact_blank.any? do |value|
      normalized = normalize_dashboard_user_label(value)
      normalized == "cfo" || normalized.include?("chief financial officer")
    end
  end

  def dashboard_current_user_title
    current_app_user&.dig("name").presence ||
      current_app_user&.dig("username").presence ||
      current_app_user&.dig("user_name").presence ||
      "Dashboard"
  end

  # The office labels on the signed-in user's own profile, best spelling first.
  def dashboard_current_user_office_names
    [
      current_app_user&.dig("fcoc_name"),
      current_app_user&.dig("fcoc"),
      current_app_user&.dig("office_name"),
      current_app_user&.dig("office"),
      current_app_user&.dig("parent_office")
    ].compact_blank.map { |value| value.to_s.strip }
      .uniq { |value| AgreementVrpScope.office_key(value) }
      .reject { |value| AgreementVrpScope.office_key(value).blank? }
  end

  # Every spelling of the signed-in user's own office, as shared office keys.
  def dashboard_current_user_office_keys
    @dashboard_current_user_office_keys ||= [
      current_app_user&.dig("fcoc"),
      current_app_user&.dig("fcoc_name"),
      current_app_user&.dig("office_name"),
      current_app_user&.dig("office"),
      current_app_user&.dig("parent_office")
    ].compact_blank.filter_map { |value| AgreementVrpScope.office_key(value).presence }.uniq
  end

  def dashboard_default_visible_fcoc(options)
    return nil if dashboard_global_view_user?

    values = Array(options).map(&:to_s).map(&:strip).reject(&:blank?).uniq
    values.one? ? values.first : nil
  end

  def dashboard_filter_param(*keys)
    @dashboard_filter_param_cache ||= {}
    cache_key = keys.map(&:to_s)
    return @dashboard_filter_param_cache[cache_key] if @dashboard_filter_param_cache.key?(cache_key)

    keys.each do |key|
      value = params[key].to_s.strip
      next if dashboard_all_filter_value?(value)

      return @dashboard_filter_param_cache[cache_key] = value if value.present?
    end
    @dashboard_filter_param_cache[cache_key] = nil
  end

  def dashboard_all_filter_value?(value)
    normalized = value.to_s.strip.downcase
    normalized.blank? || normalized == "all" || normalized.start_with?("all ")
  end

  def dashboard_vrps
    return @dashboard_vrps if defined?(@dashboard_vrps)
    return @dashboard_vrps = [] unless model_ready?(:Vrp)
    # Dashboard cards never display the agreement signature. Loading it for
    # every JJ inflates memory and GC time under the global dashboard scope.
    return @dashboard_vrps = Vrp.select(Vrp.column_names - ["agreement_signature_data"]).to_a if current_app_user.blank? || dashboard_global_view_user?

    mapped_vrps = module_cluster_visible_vrps
    return @dashboard_vrps = mapped_vrps if module_mapped_vrp_scope_active?

    hierarchy_vrps = dashboard_hierarchy_vrps
    if dashboard_hierarchy_cluster_scope?
      return @dashboard_vrps = (dashboard_own_vrps_list + hierarchy_vrps).uniq
    end

    @dashboard_vrps = (dashboard_own_vrps_list + hierarchy_vrps + dashboard_office_visible_vrps + dashboard_approval_related_vrps).uniq
  end

  # Both helpers walk every record and ask who registered it, and that question
  # is answered by looking the creator up by id, by email and by mobile number.
  # Done per record it is three queries each - a dashboard of ninety Jeevika
  # Jankars issued around 280 - so the same lookups are batched up front.
  #
  # Only the records that will actually be asked are batched. A record already
  # at 55 answers from its status alone, and one below 25 was never sent, so
  # batching those would add lookups to a page that previously needed none.
  def dashboard_approved_vrps(vrps)
    vrps = Array(vrps)
    preload_dashboard_vrp_identity_records!(vrps.reject { |vrp| vrp.status.to_i == 55 })
    vrps.select { |vrp| vrp.status.to_i == 55 || vrp_approval_complete?(vrp) }
  end

  def dashboard_pending_approval_vrps(vrps)
    vrps = Array(vrps)
    preload_dashboard_vrp_identity_records!(vrps.select { |vrp| dashboard_approval_identity_candidate?(vrp) })
    vrps.select do |vrp|
      next false unless vrp_approval_pending?(vrp)
      next true if admin_dashboard_user?
      next true if dashboard_current_user_current_approver?(vrp)

      dashboard_user_owns_vrp?(vrp)
    end
  end

  # Mirrors the two status guards vrp_approval_pending? applies before it
  # consults the approval steps. Anything these reject never reaches a creator
  # lookup, so it does not belong in the batch.
  def dashboard_approval_identity_candidate?(vrp)
    status = vrp.status.to_i
    return false if [55, 99].include?(status)

    status >= 25
  end

  def dashboard_user_owns_vrp?(vrp)
    dashboard_own_vrps_list.any? { |own_vrp| own_vrp.id == vrp.id }
  end

  def dashboard_own_vrps_list
    @dashboard_own_vrps_list ||= dashboard_own_vrps.to_a
  end

  def dashboard_visible_vrp_ids
    @dashboard_visible_vrp_ids ||= dashboard_vrps.map(&:id)
  end

  def dashboard_visible_target_scope
    TargetMapping.where(id: dashboard_target_mappings.map(&:id))
  end

  def dashboard_visible_farmer_scope
    return Afl.all if dashboard_global_view_user?

    target_sql = dashboard_visible_target_scope.select(:afl_ids).to_sql
    Afl.where("afls.id::text IN (SELECT jsonb_array_elements_text(CASE WHEN jsonb_typeof(visible_targets.afl_ids::jsonb) = 'array' THEN visible_targets.afl_ids::jsonb ELSE '[]'::jsonb END) FROM (#{target_sql}) visible_targets)")
  end

  def dashboard_scoped_training_sql(sql)
    return sql if dashboard_global_view_user?

    sql.gsub("public.target_mappings", "(#{dashboard_visible_target_scope.to_sql})")
      .gsub("public.afls", "(#{dashboard_visible_farmer_scope.to_sql})")
  end

  # includes(:vrp) brings every column of every Jeevika Jankar along, and one of
  # them - agreement_signature_data - holds the signature image captured when
  # the agreement was accepted. Nothing on these screens reads it, but on an
  # unbounded load it is the bulk of what comes back. This attaches the same
  # associations without that column, which is already how cached_vrps_by_id and
  # the dashboard report build their Jeevika Jankar lists.
  def preload_target_vrps!(targets)
    targets = Array(targets)
    return targets unless model_ready?(:Vrp)

    # Some callers build the form from lightweight stand-ins rather than
    # records. Those already carry the Jeevika Jankar they need and have no
    # association to attach one to, so they are left exactly as they arrived.
    attachable = targets.select { |target| target.respond_to?(:association) }
    vrp_ids = attachable.filter_map(&:vrp_id).uniq
    return targets if vrp_ids.empty?

    vrps = Vrp.select(Vrp.column_names - ["agreement_signature_data"])
      .where(id: vrp_ids).index_by(&:id)
    attachable.each { |target| target.association(:vrp).target = vrps[target.vrp_id] }
    targets
  end

  def dashboard_target_mappings
    return @dashboard_target_mappings if defined?(@dashboard_target_mappings)
    return @dashboard_target_mappings = [] unless model_ready?(:TargetMapping)

    scope = TargetMapping.order(updated_at: :desc)
    return @dashboard_target_mappings = preload_target_vrps!(scope.to_a) if dashboard_global_view_user?

    visible_vrp_ids = dashboard_vrps.map(&:id)
    current_ids = dashboard_current_app_user_ids
    visible_scope = TargetMapping.none
    visible_scope = visible_scope.or(scope.where(vrp_id: visible_vrp_ids)) if visible_vrp_ids.any?
    visible_scope = visible_scope.or(scope.where(created_by_id: current_ids)) if current_ids.any? && TargetMapping.column_names.include?("created_by_id")

    @dashboard_target_mappings = preload_target_vrps!(visible_scope.to_a)
  end

  def dashboard_target_summary_rows(targets)
    grouped = dashboard_target_assignment_groups(targets).group_by { |rows| rows.first.month_name.presence || "Not Set" }

    grouped.map do |month, assignments|
      [
        month,
        assignments.size,
        dashboard_quantity(assignments.sum { |rows| rows.map { |target| target_farmer_ids(target).size.nonzero? || target.target_quantity.to_f }.max.to_f })
      ]
    end.presence || [["No data", 0, 0]]
  end

  def dashboard_own_vrps
    ids = dashboard_current_app_user_ids
    emails = dashboard_current_app_user_emails
    return Vrp.none if ids.blank? && emails.blank?

    scope = Vrp.none
    if ids.any?
      scope = scope.or(Vrp.where(created_by_id: ids))
      scope = scope.or(Vrp.where(user_id: ids)) if Vrp.column_names.include?("user_id")
    end

    if emails.any?
      unassigned_scope = Vrp.where(created_by_id: nil).where("LOWER(email) IN (?)", emails)
      unassigned_scope = unassigned_scope.where(user_id: nil) if Vrp.column_names.include?("user_id")
      scope = scope.or(unassigned_scope)
    end

    scope
  end

  def dashboard_hierarchy_vrps
    return [] unless model_ready?(:Vrp)

    labels = dashboard_under_user_labels
    return [] if labels.blank?

    ids = dashboard_user_ids_for_labels(labels)
    legacy_ids = dashboard_legacy_user_ids_for_labels(labels)
    emails = dashboard_user_emails_for_labels(labels)
    scope = Vrp.none

    creator_ids = (ids + legacy_ids).compact_blank.uniq
    if creator_ids.any?
      scope = scope.or(Vrp.where(created_by_id: creator_ids))
      scope = scope.or(Vrp.where(user_id: ids)) if ids.any? && Vrp.column_names.include?("user_id")
    end

    if emails.any?
      email_scope = Vrp.where("LOWER(email) IN (?)", emails)
      scope = scope.or(email_scope)
    end

    matched_cluster_labels = module_matching_cluster_labels(labels)
    cluster_vrps = matched_cluster_labels.any? ? Vrp.where(cluster_incharge: matched_cluster_labels).order(:id).to_a : []

    (scope.to_a + cluster_vrps).uniq
  end

  def dashboard_office_visible_vrps
    return [] unless model_ready?(:Vrp)

    return @dashboard_office_visible_vrps if defined?(@dashboard_office_visible_vrps)

    current_office_values = normalized_visibility_values(
      current_app_user&.dig("fcoc"), current_app_user&.dig("fcoc_name"), current_app_user&.dig("office_category"),
      current_app_user&.dig("parent_office"), current_app_user&.dig("to"), current_app_user&.dig("to_name"),
      current_app_user&.dig("sub_office_name"), current_app_user&.dig("office"), current_app_user&.dig("office_name")
    )
    return @dashboard_office_visible_vrps = [] if current_office_values.blank?

    fcoc_values = Vrp.distinct.pluck(:fcoc).select do |fcoc|
      (normalized_visibility_values(fcoc) & current_office_values).any?
    end
    to_values = Vrp.distinct.pluck(:to_name).select do |to_name|
      (normalized_visibility_values(to_name) & current_office_values).any?
    end
    scope = Vrp.none
    scope = scope.or(Vrp.where(fcoc: fcoc_values)) if fcoc_values.any?
    scope = scope.or(Vrp.where(to_name: to_values)) if to_values.any?
    @dashboard_office_visible_vrps = scope.order(:id).to_a
  end

  def dashboard_under_user_labels
    @dashboard_under_user_labels ||= user_hierarchy_dashboard_rows.map { |row| row[0] }.compact_blank.uniq
  end

  def dashboard_hierarchy_cluster_scope?
    return false if dashboard_global_view_user?

    dashboard_under_user_labels.any? do |label|
      cluster_incharge_user_label?(label) || user_record_cluster_incharge_label?(label)
    end
  end

  def dashboard_user_ids_for_labels(labels)
    return [] unless model_ready?(:User)

    normalized_labels = Array(labels).map { |label| normalize_dashboard_user_label(label) }.reject(&:blank?).uniq
    return [] if normalized_labels.blank?

    dashboard_user_label_index.values_at(*normalized_labels).compact.flatten.uniq
  end

  def dashboard_legacy_user_ids_for_labels(labels)
    return [] unless model_ready?(:ModuleEntry)

    normalized_labels = Array(labels).map { |label| normalize_dashboard_user_label(label) }.reject(&:blank?).uniq
    return [] if normalized_labels.blank?

    dashboard_legacy_user_label_index.values_at(*normalized_labels).compact.flatten.uniq
  end

  def dashboard_user_emails_for_labels(labels)
    emails = []
    normalized_labels = Array(labels).map { |label| normalize_dashboard_user_label(label) }.reject(&:blank?).uniq
    return emails if normalized_labels.blank?

    if model_ready?(:User)
      emails.concat(dashboard_user_email_label_index.values_at(*normalized_labels).compact.flatten)
    end

    if model_ready?(:ModuleEntry)
      emails.concat(dashboard_legacy_user_email_label_index.values_at(*normalized_labels).compact.flatten)
    end

    emails.compact_blank.map { |email| email.to_s.strip.downcase }.uniq
  end

  def dashboard_user_label_index
    @dashboard_user_label_index ||= begin
      index = Hash.new { |hash, key| hash[key] = [] }
      User.find_each do |user|
        dashboard_labels_for_user(user).each { |label| index[label] << user.id }
      end
      index
    end
  end

  def dashboard_user_email_label_index
    @dashboard_user_email_label_index ||= begin
      index = Hash.new { |hash, key| hash[key] = [] }
      User.find_each do |user|
        next unless user.respond_to?(:email) && user.email.present?

        dashboard_labels_for_user(user).each { |label| index[label] << user.email }
      end
      index
    end
  end

  def dashboard_legacy_user_label_index
    @dashboard_legacy_user_label_index ||= begin
      index = Hash.new { |hash, key| hash[key] = [] }
      active_module_records_scope("new-user").find_each do |record|
        dashboard_labels_for_legacy_user(record).each { |label| index[label] << record.id }
      end
      index
    end
  end

  def dashboard_legacy_user_email_label_index
    @dashboard_legacy_user_email_label_index ||= begin
      index = Hash.new { |hash, key| hash[key] = [] }
      active_module_records_scope("new-user").find_each do |record|
        email = record.data["email"].to_s.strip
        next if email.blank?

        dashboard_labels_for_legacy_user(record).each { |label| index[label] << email }
      end
      index
    end
  end

  def dashboard_labels_for_user(user)
    [
      user.respond_to?(:first_name) || user.respond_to?(:last_name) ? [user.try(:first_name), user.try(:last_name)].compact_blank.join(" ") : nil,
      user.respond_to?(:user_name) ? user.user_name : nil,
      user.respond_to?(:name) ? user.name : nil
    ].compact_blank.map { |label| normalize_dashboard_user_label(label) }.uniq
  end

  def dashboard_labels_for_legacy_user(record)
    full_name = [record.data["first_name"], record.data["last_name"]].compact_blank.join(" ")
    [full_name, record.data["user_name"], record.data["name"]].compact_blank.map { |label| normalize_dashboard_user_label(label) }.uniq
  end

  def dashboard_approval_related_vrps
    return [] unless model_ready?(:Vrp)

    @dashboard_approval_related_vrps ||= begin
      history_by_vrp_id = ModuleMirror.read_scope("vrp-approval-history")
        .order(created_at: :asc)
        .to_a
        .group_by { |record| record.data["vrp_id"].to_s }
      @dashboard_approval_history_by_vrp_id = history_by_vrp_id
      history_vrp_ids = history_by_vrp_id.keys.select { |id| id.match?(/\A\d+\z/) }
      vrps = Vrp.where(id: history_vrp_ids).order(:id).to_a
      preload_dashboard_vrp_identity_records!(vrps)
      vrps.select do |vrp|
        vrp_approval_sent?(vrp) && dashboard_current_user_in_approval_channel?(vrp)
      end
    end
  end

  def dashboard_current_user_in_approval_channel?(vrp)
    current_labels = current_dashboard_user_labels
    return false if current_labels.blank?

    dashboard_approval_steps_for_visibility(vrp).any? do |step|
      dashboard_user_label_matches?(step.data["approver_approved_by"], current_labels)
    end ||
      vrp_approval_history_for(vrp).any? do |record|
        dashboard_user_label_matches?(record.data["approver"], current_labels) ||
          dashboard_user_label_matches?(record.data["action_by"], current_labels)
      end
  end

  def dashboard_current_user_current_approver?(vrp)
    current_labels = current_dashboard_user_labels
    return false if current_labels.blank?

    step = dashboard_current_approval_step_for_visibility(vrp)
    return false unless step

    dashboard_user_label_matches?(step.data["approver_approved_by"], current_labels)
  end

  def dashboard_approval_steps_for_visibility(vrp)
    return [] unless model_ready?(:ModuleEntry)

    @dashboard_approval_steps_for_visibility_cache ||= {}
    cache_key = vrp.id
    return @dashboard_approval_steps_for_visibility_cache[cache_key] if @dashboard_approval_steps_for_visibility_cache.key?(cache_key)

    identities = vrp_creator_identities_for_dashboard(vrp)
    return @dashboard_approval_steps_for_visibility_cache[cache_key] = [] if identities.blank?

    @dashboard_approval_visibility_steps ||= ModuleMirror.read_scope("approval-master").order(created_at: :asc).to_a
    @dashboard_approval_steps_for_visibility_cache[cache_key] = @dashboard_approval_visibility_steps
      .select do |record|
        record.data["status"].to_s != "Inactive" &&
          approval_registration_module?(record.data["module_name"]) &&
          dashboard_vrp_name_matches?(record.data["vrp_name"], vrp) &&
          identities.any? do |identity|
            dashboard_value_matches?(record.data["stakeholder_name"], identity[:stakeholder]) &&
              approval_identity_filters_match?(record, identity)
          end
      end
      .group_by { |record| vrp_approval_sequence(record) }
      .values
      .map { |records| records.max_by { |record| approval_record_priority(record) } }
      .sort_by { |record| vrp_approval_sequence(record) }
  end

  def dashboard_current_approval_step_for_visibility(vrp)
    dashboard_approval_steps_for_visibility(vrp).find do |step|
      !vrp_approval_step_closed?(vrp, step)
    end
  end

  def dashboard_current_app_user_ids
    @dashboard_current_app_user_ids ||= ([current_app_user&.dig("id")] + dashboard_legacy_current_app_user_ids).compact.uniq
  end

  def dashboard_legacy_current_app_user_ids
    return [] unless model_ready?(:ModuleEntry)

    @dashboard_legacy_current_app_user_ids ||= begin
      username = current_app_user&.dig("username").to_s
      emails = dashboard_current_app_user_emails
      if username.blank? && emails.blank?
        []
      else
        new_user_module_records.select do |record|
          record.data["user_name"].to_s == username ||
            emails.include?(record.data["email"].to_s.strip.downcase)
        end.map(&:id)
      end
    end
  end

  def dashboard_current_app_user_emails
    @dashboard_current_app_user_emails ||= begin
      emails = [current_app_user&.dig("email")]

      if model_ready?(:User)
        user = cached_user_find_by(user_name: current_app_user&.dig("username")) ||
          cached_user_find_by(id: current_app_user&.dig("id"))
        emails << user&.email
      end

      emails.compact_blank.map { |email| email.to_s.strip.downcase }.uniq
    end
  end

  def module_records_for_dashboard(slug)
    return [] unless model_ready?(:ModuleEntry)

    @module_records_for_dashboard_cache ||= {}
    @module_records_for_dashboard_cache[slug.to_s] ||= ModuleMirror.read_scope(slug).order(created_at: :desc).to_a
  end

  def grouped_rows(records, group_key, amount_key, default_key: "Not Set")
    grouped = records.group_by { |record| record.data[group_key].presence || default_key }

    grouped.map do |key, rows|
      amount = rows.sum { |record| dashboard_amount(record, amount_key) }
      [key, rows.size, amount.positive? ? format("%.2f", amount) : "-"]
    end.presence || [["No data", 0, "-"]]
  end

  def grouped_count_rows(records, group_key, count_key, count_value)
    grouped = records.group_by { |record| record.data[group_key].presence || "Not Set" }

    grouped.map do |key, rows|
      [key, rows.size, rows.count { |record| record.data[count_key] == count_value }]
    end.presence || [["No data", 0, 0]]
  end

  def dashboard_amount(record, preferred_key)
    value = record.data[preferred_key].presence || record.data["grand_total"].presence || record.data["bill_amount"]
    value.to_s.gsub(",", "").to_f
  end

  def bill_payment_status(record)
    record.data["payment_status"].to_s.strip.presence || "Pending"
  end

  def bill_approved?(record)
    record.data["status"].to_s.casecmp("Approved").zero? || bill_payment_status(record).casecmp("Paid").zero?
  end

  def vrp_approval_pending?(vrp)
    return false if [55, 99].include?(vrp.status.to_i)
    return false if vrp.status.to_i < 25
    return false if vrp.status.to_i == 25 && !vrp_approval_sent?(vrp)

    !vrp_approval_rejected?(vrp) && !vrp_approval_complete?(vrp)
  end

  def vrp_approval_sent?(vrp)
    vrp_approval_history_for(vrp).any? do |record|
      ["Sent for Approval", "Approved", "Rejected"].include?(record.data["action"].to_s)
    end
  end

  def vrp_approval_rejected?(vrp)
    vrp_approval_history_for(vrp).any? { |record| record.data["action"].to_s == "Rejected" }
  end

  def vrp_approval_complete?(vrp)
    steps = vrp_approval_steps_for(vrp)
    return false if steps.blank?

    steps.all? { |step| vrp_approval_step_closed?(vrp, step) }
  end

  def vrp_approval_step_closed?(vrp, step)
    step_sequence = vrp_approval_sequence(step)
    step_approver = normalize_approval_label(step.data["approver_approved_by"].presence || "Approver")

    vrp_approval_history_for(vrp).any? do |record|
      ["Approved", "Rejected"].include?(record.data["action"].to_s) &&
        (
          approval_sequence_from_level(record.data["approval_level"]) == step_sequence ||
            normalize_approval_label(record.data["approver"]) == step_approver
        )
    end
  end

  def vrp_approval_history_for(vrp)
    return [] unless model_ready?(:ModuleEntry)

    @dashboard_approval_history_by_vrp_id ||= ModuleMirror.read_scope("vrp-approval-history")
      .order(created_at: :asc)
      .to_a
      .group_by { |record| record.data["vrp_id"].to_s }
    @dashboard_approval_history_by_vrp_id[vrp.id.to_s] || []
  end

  def vrp_approval_steps_for(vrp)
    return [] unless model_ready?(:ModuleEntry)

    @vrp_approval_steps_for_cache ||= {}
    cache_key = vrp.id
    return @vrp_approval_steps_for_cache[cache_key] if @vrp_approval_steps_for_cache.key?(cache_key)

    identities = vrp_creator_identities_for_dashboard(vrp)
    return @vrp_approval_steps_for_cache[cache_key] = [] if identities.blank?

    @dashboard_approval_steps ||= ModuleMirror.read_scope("approval-master").order(created_at: :asc).to_a
    @vrp_approval_steps_for_cache[cache_key] = @dashboard_approval_steps
      .select do |record|
        record.data["status"].to_s != "Inactive" &&
          approval_registration_module?(record.data["module_name"]) &&
          identities.any? do |identity|
            record_role = record.data["role"].presence || record.data["role_name"]
            record_role_name = record.data["role"].present? ? record.data["role_name"] : nil
            dashboard_value_matches?(record_role, identity[:role]) &&
              dashboard_value_matches?(record_role_name, identity[:role_name]) &&
              dashboard_value_matches?(record.data["stakeholder_name"], identity[:stakeholder]) &&
              dashboard_value_matches?(record.data["stakeholder_role"], identity[:stakeholder_role]) &&
              dashboard_value_matches?(record.data["user_management_role"], identity[:user_management_role]) &&
              dashboard_value_matches?(record.data["person_type"], identity[:person_type]) &&
              dashboard_vrp_name_matches?(record.data["vrp_name"], vrp) &&
              approval_identity_filters_match?(record, identity)
          end
      end
      .group_by { |record| vrp_approval_sequence(record) }
      .values
      .map { |records| records.max_by { |record| approval_record_priority(record) } }
      .sort_by { |record| vrp_approval_sequence(record) }
  end

  def vrp_creator_identities_for_dashboard(vrp)
    return [] unless vrp

    @vrp_creator_identities_for_dashboard_cache ||= {}
    cache_key = vrp.id
    return @vrp_creator_identities_for_dashboard_cache[cache_key] if @vrp_creator_identities_for_dashboard_cache.key?(cache_key)

    identities = []

    if vrp.created_by_id.present? && model_ready?(:User)
      user = cached_user_find_by(id: vrp.created_by_id)
      identities << user_dashboard_identity(user) if user
    end

    if model_ready?(:User)
      matched_users = []
      matched_users << cached_user_find_by(email: vrp.email) if vrp.email.present?
      matched_users << cached_user_find_by(mobile_no: vrp.mobile_no) if vrp.mobile_no.present?
      matched_users.compact.uniq.each do |user|
        identities << user_dashboard_identity(user)
      end
    end

    if vrp.created_by_id.present? && model_ready?(:ModuleEntry)
      record = cached_module_record_find_by_id(vrp.created_by_id)
      identities << record_dashboard_identity(record) if record
    end

    if model_ready?(:ModuleEntry)
      matched_records = []
      matched_records.concat(Array(new_user_module_records_by_email[vrp.email.to_s.strip.downcase])) if vrp.email.present?
      matched_records.concat(Array(new_user_module_records_by_mobile[vrp.mobile_no.to_s.strip])) if vrp.mobile_no.present?
      matched_records.uniq!(&:id)
      matched_records.each do |record|
        identities << record_dashboard_identity(record)
      end
    end

    identities << {
      role: current_app_user&.dig("role"),
      role_name: current_app_user&.dig("role_name"),
      stakeholder: current_app_user&.dig("stakeholder"),
      stakeholder_role: current_app_user&.dig("stakeholder_role"),
      user_management_role: current_app_user&.dig("user_management_role"),
      person_type: current_app_user&.dig("person_type"),
      office: current_app_user&.dig("sub_office_name").presence || current_app_user&.dig("office"),
      office_category: current_app_user&.dig("office_category").presence || current_app_user&.dig("office_name"),
      user_name: current_app_user&.dig("username").presence || current_app_user&.dig("user_name"),
      user_names: [current_app_user&.dig("username"), current_app_user&.dig("user_name"), current_app_user&.dig("name")]
    } if vrp.created_by_id.blank?

    @vrp_creator_identities_for_dashboard_cache[cache_key] = identities
      .select { |identity| identity[:stakeholder].present? && (identity[:role].present? || identity_user_name_values(identity).present?) }
      .uniq
  end

  def new_user_module_records
    return [] unless model_ready?(:ModuleEntry)

    @new_user_module_records ||= ModuleMirror.read_scope("new-user").to_a
  end

  def new_user_module_records_by_email
    @new_user_module_records_by_email ||= new_user_module_records
      .select { |record| record.data["email"].present? }
      .group_by { |record| record.data["email"].to_s.strip.downcase }
  end

  def new_user_module_records_by_mobile
    @new_user_module_records_by_mobile ||= new_user_module_records
      .select { |record| record.data["mobile_no"].present? }
      .group_by { |record| record.data["mobile_no"].to_s.strip }
  end

  def cached_module_record_find_by_id(id)
    return if id.blank? || !model_ready?(:ModuleEntry)

    @cached_module_record_find_by_id ||= {}
    key = id.to_s
    return @cached_module_record_find_by_id[key] if @cached_module_record_find_by_id.key?(key)

    @cached_module_record_find_by_id[key] = ModuleMirror.find_by_id(id)
  end

  def preload_dashboard_vrp_identity_records!(vrps)
    vrps = Array(vrps)
    return if vrps.blank?

    # Callers reach this from several directions for overlapping sets, so the
    # records already batched are skipped. Without this, adding the preload to
    # the approval helpers below would re-run the same three lookups for every
    # caller instead of replacing the per-record queries.
    @dashboard_identity_preloaded_vrp_ids ||= Set.new
    vrps = vrps.reject { |vrp| @dashboard_identity_preloaded_vrp_ids.include?(vrp.id) }
    return if vrps.blank?

    @dashboard_identity_preloaded_vrp_ids.merge(vrps.map(&:id))

    creator_ids = vrps.filter_map { |vrp| vrp.created_by_id.to_s.presence }.uniq

    if model_ready?(:User)
      @cached_user_find_by ||= {}
      creator_ids.each { |id| @cached_user_find_by["id=#{id}"] = nil }

      emails = vrps.filter_map { |vrp| vrp.email.to_s.strip.presence }.uniq
      emails.each { |email| @cached_user_find_by["email=#{email}"] = nil }

      mobile_numbers = vrps.filter_map { |vrp| vrp.mobile_no.to_s.strip.presence }.uniq
      mobile_numbers.each { |mobile_no| @cached_user_find_by["mobile_no=#{mobile_no}"] = nil }
      # Each of these is an alternate identity for the same small JJ batch.
      # One OR query has the exact same candidate set as the former three
      # queries, but avoids serial database waits while a bill list renders.
      user_scope = User.none
      user_scope = user_scope.or(User.where(id: creator_ids)) if creator_ids.any?
      user_scope = user_scope.or(User.where(email: emails)) if emails.any? && User.column_names.include?("email")
      if mobile_numbers.any? && User.column_names.include?("mobile_no")
        user_scope = user_scope.or(User.where(mobile_no: mobile_numbers))
      end
      users = user_scope.to_a

      # users.email and users.mobile_no carry no unique index, so two accounts
      # can share either value. The per-record lookup this batch stands in for
      # was User.find_by, which answers with the lowest id, and the identity
      # taken from it decides which approval steps a record matches. So the
      # lowest id has to win here and a later duplicate must not replace it.
      users.uniq(&:id).sort_by(&:id).each do |user|
        @cached_user_find_by["id=#{user.id}"] = user
        if user.respond_to?(:email) && user.email.present?
          email_key = "email=#{user.email}"
          @cached_user_find_by[email_key] = user if @cached_user_find_by[email_key].nil?
        end
        if user.respond_to?(:mobile_no) && user.mobile_no.present?
          mobile_key = "mobile_no=#{user.mobile_no}"
          @cached_user_find_by[mobile_key] = user if @cached_user_find_by[mobile_key].nil?
        end
      end
    end

    return unless creator_ids.any? && model_ready?(:ModuleEntry)

    @cached_module_record_find_by_id ||= {}
    creator_ids.each { |id| @cached_module_record_find_by_id[id] = nil }
    ModuleMirror.records_by_id(creator_ids).each do |record|
      @cached_module_record_find_by_id[record.id.to_s] = record
    end
  end

  def cached_user_find_by(**attrs)
    return unless model_ready?(:User)

    @cached_user_find_by ||= {}
    cache_key = attrs.map { |key, value| "#{key}=#{value}" }.join("&")
    return @cached_user_find_by[cache_key] if @cached_user_find_by.key?(cache_key)

    @cached_user_find_by[cache_key] = User.find_by(attrs)
  end

  def cached_vrps_by_id
    return {} unless model_ready?(:Vrp)

    @cached_vrps_by_id ||= Vrp.select(Vrp.column_names - ["agreement_signature_data"])
      .includes(:vrp_bank_master).index_by { |vrp| vrp.id.to_s }
  end

  def module_cluster_visible_vrp_id_strings
    @module_cluster_visible_vrp_id_strings ||= module_cluster_visible_vrp_ids.map(&:to_s)
  end

  def module_cluster_visible_vrp_id?(id)
    # Preserve the existing exact string IDs, but avoid scanning the entire
    # cluster population for every training/target/bill visibility check.
    @module_cluster_visible_vrp_id_set ||= module_cluster_visible_vrp_id_strings.to_set
    @module_cluster_visible_vrp_id_set.include?(id)
  end

  def cached_vrp_lookup(vrp_id)
    return if vrp_id.blank? || !model_ready?(:Vrp)

    key = vrp_id.to_s
    @cached_vrp_lookup ||= {}
    return @cached_vrp_lookup[key] if @cached_vrp_lookup.key?(key)

    vrp = cached_vrps_by_id[key]
    unless vrp
      normalized_vrp = normalize_dashboard_text(vrp_id)
      exact, names = cached_vrp_label_indexes
      matches = [exact[key], names[normalized_vrp.downcase]].compact
      vrp = matches.min_by(&:first)&.last
    end

    @cached_vrp_lookup[key] = vrp
  end

  def cached_vrp_label_indexes
    @cached_vrp_label_indexes ||= begin
      exact = {}
      names = {}
      cached_vrps_by_id.each_value.with_index do |vrp, position|
        entry = [position, vrp]
        [vrp.name, vrp.user_name, vrp.mobile_no].each { |label| exact[label.to_s] ||= entry }
        names[vrp.name.to_s.downcase] ||= entry
      end
      [exact, names]
    end
  end

  def user_dashboard_identity(user)
    {
      role: user.role,
      stakeholder: user.stakeholder,
      stakeholder_role: user.stakeholder_role,
      user_management_role: user.user_management_role,
      person_type: user.respond_to?(:person_type) ? user.person_type : nil,
      office: user.respond_to?(:sub_office_name) ? user.sub_office_name.presence || user.office : user.office,
      office_category: (user.respond_to?(:office_category) ? user.office_category : nil).presence || (user.respond_to?(:office_name) ? user.office_name : nil),
      user_name: user.user_name,
      user_names: [user.user_name, user.full_name]
    }
  end

  def record_dashboard_identity(record)
    full_name = [record.data["first_name"], record.data["last_name"]].compact_blank.join(" ")

    {
      role: record.data["role"],
      stakeholder: record.data["stakeholder"],
      stakeholder_role: record.data["stakeholder_role"],
      user_management_role: record.data["user_management_role"],
      person_type: record.data["person_type"],
      office: record.data["sub_office_name"].presence || record.data["office"],
      office_category: record.data["office_category"].presence || record.data["office_name"],
      user_name: record.data["user_name"],
      user_names: [record.data["user_name"], full_name, record.data["name"]]
    }
  end

  def vrp_approval_sequence(record)
    approval_sequence_from_level(record.data["approval_level"])
  end

  def approval_sequence_from_level(level)
    approval_level_sequence_from_text(level).presence || 1
  end

  def approval_level_sequence_from_text(value)
    normalized = value.to_s.downcase.gsub(/\s+/, " ").strip
    return if normalized.blank?

    approval_ordinals.each do |label, sequence|
      return sequence if normalized.include?(label)
    end

    normalized[/\b(?:approval|level|lvl|l)\s*[-#:]?\s*(\d+)\b/, 1]&.to_i.presence ||
      normalized[/\A\s*(\d+)(?:st|nd|rd|th)?\s*(?:approval)?\s*\z/, 1]&.to_i.presence ||
      normalized[/\b(\d+)(?:st|nd|rd|th)?\s+approval\b/, 1]&.to_i.presence
  end

  def approval_ordinals
    {
      "first" => 1,
      "1st" => 1,
      "frist" => 1,
      "second" => 2,
      "2nd" => 2,
      "secound" => 2,
      "seconed" => 2,
      "third" => 3,
      "3rd" => 3,
      "thrid" => 3,
      "fourth" => 4,
      "4th" => 4,
      "forth" => 4,
      "fifth" => 5,
      "5th" => 5,
      "sixth" => 6,
      "6th" => 6,
      "seventh" => 7,
      "7th" => 7,
      "eighth" => 8,
      "8th" => 8,
      "ninth" => 9,
      "9th" => 9,
      "tenth" => 10,
      "10th" => 10
    }
  end

  def normalize_approval_label(label)
    label.to_s.sub(/\s*\([^)]*\)\s*\z/, "").strip.downcase
  end

  def dashboard_value_matches?(expected, actual)
    return true if expected.blank?

    expected.to_s.strip.casecmp(actual.to_s.strip).zero?
  end

  def approval_registration_module?(module_name)
    module_name.blank? || APPROVAL_REGISTRATION_MODULES.any? { |name| dashboard_value_matches?(module_name, name) }
  end

  def approval_identity_filters_match?(record, identity)
    approval_value_matches?(approval_record_office(record), identity[:office]) &&
      approval_value_matches?(record.data["office_category"], identity[:office_category]) &&
      approval_user_name_matches?(record.data["user_name"], identity_user_name_values(identity))
  end

  def approval_value_matches?(expected, actual)
    expected.blank? || actual.blank? || dashboard_value_matches?(expected, actual)
  end

  def approval_user_name_matches?(expected, actual)
    return true if expected.blank?

    Array(actual).compact_blank.any? do |value|
      dashboard_value_matches?(expected, value) ||
        dashboard_user_label_matches?(expected, [value])
    end
  end

  def identity_user_name_values(identity)
    (Array(identity[:user_names]) + [identity[:user_name]]).compact_blank.uniq
  end

  def approval_record_office(record)
    record.data["sub_office_name"].presence || record.data["office"]
  end

  def percentage(value, total)
    return "0%" if total.to_i.zero?

    "#{((value.to_f / total) * 100).round}%"
  end

  def authorize_farmer_target_access
    return if admin_dashboard_user?
    slug = current_slug.to_s
    source = RECORD_SOURCE_SLUGS.fetch(slug, slug)
    return unless %w[training-form other-target seed-distribution-target papl360-target add-farmer-form].include?(source)
    return head :forbidden if %w[destroy toggle_status set_status import].include?(action_name)
    keys = view_context.allowed_sidebar_keys || []
    requested = slug
    requested = "#{source}-list" if %w[edit update selected_farmers training_target_farmers].include?(action_name)
    head :forbidden unless keys.include?(requested)
  end

  def training_edit_revision_for(record, skip_auto_assign: false)
    return unless record&.module_slug == "training-form"

    # Building the targeted SQL quotes every candidate ID. Do it once with
    # the cached result, rather than rebuilding that SQL for every sort key
    # and action button after the result has already been loaded.
    @training_edit_revisions_by_record ||= begin
      ModuleRecordReadQuery.latest_training_revision_summaries(
        record_ids: @training_edit_revision_record_ids
      ).order(id: :desc).to_a.each_with_object({}) do |revision, index|
        index[revision.data["record_id"].to_s] ||= revision
      end
    end
    revision = @training_edit_revisions_by_record[record.id.to_s]
    @training_edit_auto_assigned_ids ||= Set.new
    if !skip_auto_assign && revision && revision.data["status"] == "Pending" && revision.data["approval_role"] != "agronomist" &&
        !@training_edit_auto_assigned_ids.include?(revision.id)
      @training_edit_staff_catalogue ||= TrainingStaffScope.staff_catalogue
      TrainingEditApproval.refresh_summary_routing!(revision, staff_catalogue: @training_edit_staff_catalogue)
      @training_edit_auto_assigned_ids << revision.id
    end
    revision
  end

  def preserve_training_uploads(previous_data, next_data)
    TrainingEditApproval::IMAGE_KEYS.each do |key|
      next if next_data[key].blank?
      next_data[key] = (Array(previous_data[key]) + Array(next_data[key])).compact_blank.uniq
    end
    next_data
  end

  def load_module!
    @slug = current_slug
    @module = MODULES[@slug]
    redirect_to dashboard_path, alert: "Module not found." and return unless @module
  end

  def current_slug
    params[:slug] || params[:module_slug]
  end

  def preload_bill_list_identities!(records)
    lookup_values = records.flat_map do |record|
      data = record.data || {}
      [data["select_vrp"], data["vrp_id"], data["select_vrp_name"], data["jeevika_jankar_name"]] +
        jeevika_bill_detail_rows(record).flat_map { |item| [item["vrp_id"], item["vrp_name"], item["jeevika_jankar_id"], item["jeevika_jankar_name"]] }
    end.compact_blank.map(&:to_s).uniq
    # Bill and payment lists previously called cached_vrps_by_id here. That
    # materializes every Jeevika Jankar (and its bank association) for each
    # request although this page only needs the people named by its bills.
    # Populate the same request-local ID/name lookup with just those people;
    # cached_vrp_lookup keeps its original ID, username, mobile and case
    # insensitive name precedence.
    vrps = preload_vrp_lookup_values!(lookup_values)
    preload_dashboard_vrp_identity_records!(vrps)
    @cached_user_find_by ||= {}
    creator_values = { id: [], user_name: [], email: [] }
    { id: "created_by_id", user_name: "created_by_username", email: "created_by_email" }.each do |column, field|
      creator_values[column] = records.filter_map { |record| record.data[field].presence }.map(&:to_s).uniq
      creator_values[column].each { |value| @cached_user_find_by["#{column}=#{value}"] = nil }
    end

    # All three fields identify the same small set of bill creators. Querying
    # them one by one multiplied DB waits for every bill/payment page. Preserve
    # find_by's lowest-ID result for duplicate legacy emails/usernames.
    user_scope = User.none
    creator_values.each do |column, values|
      user_scope = user_scope.or(User.where(column => values)) if values.any?
    end
    user_scope.to_a.uniq(&:id).sort_by(&:id).each do |user|
      creator_values.each_key do |column|
        value = user.public_send(column).to_s
        cache_key = "#{column}=#{value}"
        @cached_user_find_by[cache_key] = user if creator_values[column].include?(value) && @cached_user_find_by[cache_key].nil?
      end
    end
  end

  def preload_vrp_lookup_values!(values)
    return [] unless model_ready?(:Vrp)

    values = Array(values).map { |value| value.to_s.strip }.reject(&:blank?).uniq
    return [] if values.empty?

    # Do not replace an existing complete lookup: other screens deliberately
    # ask for every JJ to support broad fuzzy matching. On bill screens this
    # method runs first and avoids creating that much larger cache at all.
    return cached_vrps_by_id.values if defined?(@cached_vrps_by_id)

    numeric_ids = values.grep(/\A\d+\z/)
    scope = Vrp.none
    scope = scope.or(Vrp.where(id: numeric_ids)) if numeric_ids.any?
    scope = scope.or(Vrp.where(name: values)) if Vrp.column_names.include?("name")
    scope = scope.or(Vrp.where(user_name: values)) if Vrp.column_names.include?("user_name")
    scope = scope.or(Vrp.where(mobile_no: values)) if Vrp.column_names.include?("mobile_no")

    # The legacy lookup accepts a name with different case. Preserve that
    # fallback without selecting the signature image or every unrelated JJ.
    if Vrp.column_names.include?("name")
      scope = scope.or(Vrp.where("LOWER(name) IN (?)", values.map(&:downcase)))
    end

    vrps = scope.select(Vrp.column_names - ["agreement_signature_data"])
      .includes(:vrp_bank_master).to_a
    @cached_vrps_by_id = vrps.index_by { |vrp| vrp.id.to_s }
    vrps
  end

  def module_records
    return [] unless ModuleEntry.table_exists?

    records_scope = ModuleMirror.read_scope(record_source_slug)
    cached_bill_summary = bill_summary_list_cacheable?
    if @slug == "jeevika-jankar-bill-list" && @record.blank? && request&.format&.html? && params[:view_id].blank? && !cached_bill_summary
      records_scope = bill_summary_scope(records_scope)
    elsif ["jeevika-jankar-payment-list", "jeevika-jankar-payment-list-detail"].include?(@slug) &&
        @record.blank? && request&.format&.html? && jeevika_jankar_payment_module_access?(@slug) && !cached_bill_summary
      # These screens use only approved bills, and their row summaries never
      # read nested farmer details. Filter before loading records and discard
      # that unused payload while preserving the existing Ruby visibility check.
      records_scope = bill_summary_scope(jeevika_bill_final_approved_scope(records_scope))
    end
    # The newest-first cap is applied *after* the visibility filter below. Capping
    # in SQL discarded rows before we knew who owned them, so a user whose records
    # fell outside the newest N overall saw only the few that happened to land in it.
    limit_training_list = @slug == "training-form-list" && request.format.html? && params[:all].blank?
    # Training List month filter runs before the newest-100 cap so a chosen
    # month shows its own records, not only those among the newest 100.
    training_list_month = @slug == "training-form-list" && request.format.html? ? params[:month].to_s.strip : ""
    if training_list_month.present? && !training_list_month.casecmp("all").zero?
      records_scope = records_scope.where("LOWER(TRIM(data::jsonb ->> 'month')) = ?", training_list_month.downcase)
    end
    # A prior helper read may already have captured this request's approval
    # snapshot. Preserve it through the original path instead of overwriting it.
    if limit_training_list && admin_dashboard_user? && !defined?(@training_edit_revisions_by_record)
      selected_rows = ModuleRecordReadQuery.admin_training_list_rows(records_scope, cache: true)
      ids = selected_rows.map(&:first)
      @training_edit_revisions_by_record = selected_rows.each_with_object({}) do |(id, attributes), revisions|
        revisions[id.to_s] = ModuleEntry.instantiate(attributes).tap(&:readonly!) if attributes
      end
      @training_edit_revision_record_ids = ids.map(&:to_s)
      by_id = records_scope.where(id: ids).index_by(&:id)
      visible_records = ids.filter_map { |id| by_id[id] }
      preload_training_record_trainer_identities!(visible_records)
      return visible_records
    end
    if limit_training_list
      # Visibility and pending-first ordering do not need upload payloads or
      # participant arrays. Hydrate only the final visible page below.
      records_scope = ModuleRecordReadQuery.training_list_candidates(records_scope)
    end
    if location_master_list_cacheable?(records_scope) && server_paginated_master_list? && params[:q].to_s.strip.blank?
      return cached_location_master_page_records(record_source_slug)
    end
    records = ReadStageTrace.measure("module_entries.load") do
      if cached_bill_summary
        cached_jeevika_bill_summary_records
      elsif location_master_list_cacheable?(records_scope)
        cached_location_master_records(record_source_slug)
      else
        ordered_module_list_scope(records_scope).to_a
      end
    end
    if record_source_slug == "jeevika-jankar-bill-process"
      payment_summary = ["jeevika-jankar-payment-list", "jeevika-jankar-payment-list-detail"].include?(@slug) &&
        jeevika_jankar_payment_module_access?(@slug)
      if payment_summary
        # Payment screens show final-approved bills only. Resolve the JJ and
        # creator identities after that exact existing filter, rather than
        # expanding nested bill details for every cached bill first.
        records = records.select { |record| jeevika_bill_final_approved?(record) }
        preload_bill_list_identities!(records)
        # A Jeevika Jankar given a payment menu sees only their own bills.
        records = records.select { |record| jeevika_jankar_bill_record_visible?(record) } if vrp_login_user?
      else
        # The Bill List visibility predicate deliberately uses JJ identity,
        # therefore it must retain the preload-before-filter ordering.
        preload_bill_list_identities!(records)
        records = records.select { |record| jeevika_jankar_bill_record_visible?(record) }
      end
      @jeevika_bill_visible_record_ids = records.map { |record| record.id.to_s }
    end
    if target_record_source? && !admin_dashboard_user?
      records = ReadStageTrace.measure("module_entries.visibility") do
        preload_target_visibility_vrps!(records)
        records.select { |record| target_record_visible?(record) }
      end
    end
    preload_other_target_contact_numbers!(records) if other_target_record_source?
    if @slug == "training-form-list"
      @training_edit_revision_record_ids = records.map { |record| record.id.to_s }
      sort_key = lambda do |record|
        revision = training_edit_revision_for(record, skip_auto_assign: true)
        pending = revision && revision.data["status"] == "Pending" ? 0 : 1
        [pending, -(record.created_at || Time.at(0)).to_i, -record.id.to_i]
      end
      # Keep the same order while selecting only the best 100 candidates.
      visible_records = limit_training_list ? records.min_by(100, &sort_key) : records.sort_by(&sort_key)
      visible_records = ModuleRecordReadQuery.hydrate(visible_records) if limit_training_list
      preload_training_record_trainer_identities!(visible_records)
      return visible_records
    end
    return records.sort_by { |record| jeevika_bill_list_sort_value(record) } if @slug == "jeevika-jankar-bill-list"

    sorted_records = records.sort_by { |record| module_record_sort_value(record) }
    return paginated_master_records(sorted_records) if server_paginated_master_list?

    sorted_records
  end

  # These catalogues used client-side pagination but still rendered every row,
  # action and CSRF form into the response. Village Master alone has thousands
  # of rows, making the HTML/GC cost dominate an otherwise cached read. Keep
  # the same ordering, search result set and actions, while rendering only
  # the requested page on the server.
  def server_paginated_master_list?
    %w[state-master district-master block-master gram-panchayat-master village-master].include?(@slug) &&
      request&.format&.html?
  end

  def ordered_module_list_scope(scope)
    scope.order_values.empty? ? scope.order(storage_order: :asc) : scope
  end

  def master_saved_records_frame_request?
    server_paginated_master_list? && request.headers["Turbo-Frame"] == "module_saved_records_page"
  end

  def paginated_master_records(records)
    query = params[:q].to_s.strip.downcase
    matching_records = if query.blank?
      records
    else
      records.select { |record| module_record_list_search_text(record).include?(query) }
    end

    per_page = 15 # Matches the existing client-side page size.
    @module_records_total_count = matching_records.length
    @module_records_page_count = [(@module_records_total_count.to_f / per_page).ceil, 1].max
    @module_records_page = params[:page].to_i
    @module_records_page = 1 if @module_records_page < 1
    @module_records_page = [@module_records_page, @module_records_page_count].min

    matching_records.slice((@module_records_page - 1) * per_page, per_page) || []
  end

  def module_record_list_search_text(record)
    visible_fields = (@module&.dig(:fields) || []).reject { |field| field == "Status" }
    values = visible_fields.map { |field| module_record_field_value(record, field) }
    values << record.created_at&.strftime("%d-%m-%Y %I:%M %p")
    values << record.data["status"].presence || "Active"
    # The former client-side search matched the full rendered row, including
    # action labels. Keep those matches available after moving pagination to
    # the server so searching for an action has the same result set.
    values.concat(["Edit", record.data["status"] == "Inactive" ? "Activate" : "Deactivate", "Delete"])
    values.compact.join(" ").downcase
  end

  # Bill List and the two payment screens consume the same bill summary while
  # applying their own visibility and approval filters below.  Under concurrent
  # navigation each screen used to repeat the expensive JSON projection at
  # bill_summary_scope, making otherwise independent page visits block each
  # other.  The transaction revision includes xmin, so imports/direct updates
  # invalidate the shared read immediately; fresh instances prevent a view from
  # mutating cached data for another request.
  def bill_summary_list_cacheable?
    record_source_slug == "jeevika-jankar-bill-process" &&
      @record.blank? && request&.format&.html? &&
      ((@slug == "jeevika-jankar-bill-list" && params[:view_id].blank?) ||
        (["jeevika-jankar-payment-list", "jeevika-jankar-payment-list-detail"].include?(@slug) &&
          jeevika_jankar_payment_module_access?(@slug)))
  end

  def cached_jeevika_bill_summary_records
    key = ["jj-bill-summary-records-v1", jeevika_jankar_bill_process_revision]
    attribute_rows = CatalogueReadCache.fetch(dashboard_read_cache, key,
      version: jeevika_jankar_bill_process_revision, current_version: -> { read_jeevika_jankar_bill_process_revision },
      shared: shared_form_catalogue_cache) do
      bill_summary_scope(ModuleMirror.read_scope("jeevika-jankar-bill-process"))
        .order(created_at: :desc)
        .map { |record| record.attributes.merge("data" => record.data.to_json) }
    end
    attribute_rows.map { |attributes| ModuleEntry.instantiate(attributes) }
  end

  def screen_limited_module_records?
    request.format.html? &&
      params[:all].blank? &&
      @record.blank? &&
      @slug == "training-form-list"
  end

  # Location-master forms render the complete saved-record table so the browser
  # search/export controls continue to see every row. Re-reading and JSON
  # decoding that same table for every visit was the expensive part, not the
  # table itself. Cache attributes under the same transaction-version revision
  # used by location dropdowns, then instantiate fresh read-only model objects
  # for each request so view code cannot mutate the cached copy.
  def location_master_list_cacheable?(scope)
    scope && LOCATION_MODULE_SLUGS.include?(record_source_slug) &&
      (@record.blank? || server_paginated_master_list?) && request&.format&.html?
  end

  def cached_location_master_records(module_slug)
    key = ["jj-location-master-records-v1", module_slug, location_catalogue_revision]
    attribute_rows = DashboardCacheFill.synchronize(key) do
      location_catalogue_cache.fetch(key, expires_in: 1.hour) do
        ModuleMirror.read_scope(module_slug).order(created_at: :desc).map do |record|
          # instantiate receives database-form attributes. `attributes` exposes
          # the already-deserialized Hash for this serialized column, which
          # would otherwise be parsed a second time on a cache hit.
          record.attributes.merge("data" => record.data.to_json)
        end
      end
    end
    attribute_rows.map { |attributes| ModuleEntry.instantiate(attributes) }
  end

  def cached_location_master_page_records(module_slug)
    # Warm unfiltered pages need only 15 records, not a new model and decoded
    # JSON Hash for every master row. Retain the original Ruby sort (including
    # legacy aliases and equal-key order) in the revision-keyed attribute cache.
    attribute_rows = cached_location_master_page_attributes(module_slug)
    paginated_master_records(attribute_rows).map { |attributes| ModuleEntry.instantiate(attributes) }
  end

  def cached_location_master_page_attributes(module_slug)
    key = ["jj-location-sorted-page-v1", module_slug, @module&.dig(:fields), location_catalogue_revision]
    CatalogueReadCache.fetch(location_catalogue_cache, key,
      version: location_catalogue_revision, current_version: -> { read_location_catalogue_revision },
      shared: shared_form_catalogue_cache) do
      # A cold page used to encode every row into the unsorted cache, instantiate
      # and decode it again, then re-encode it into this sorted cache.
      ModuleMirror.read_scope(module_slug).order(created_at: :desc).to_a
        .sort_by { |record| module_record_sort_value(record) }
        .map { |record| record.attributes.merge("data" => record.data.to_json) }
    end
  end

  # jsonb_each refuses anything that is not a JSON object - it raises
  # "cannot call jsonb_each on a non-object" - and the filters that run before
  # it use ->>, which tolerates a scalar and so lets such a row through. One
  # malformed module_entries.data value therefore took down every screen that
  # projects JSON keys this way, the location masters included. The set
  # returning JSON calls elsewhere in the app are already guarded with
  # jsonb_typeof; this is the same guard, and a well formed object is untouched.
  def jsonb_object_or_empty(column)
    "CASE WHEN jsonb_typeof(#{column}::jsonb) = 'object' THEN #{column}::jsonb ELSE '{}'::jsonb END"
  end

  # Ported from VRP's list projection. Detail/download actions still fetch the
  # complete bill, while list calculations never use nested farmer metadata.
  def bill_summary_scope(base)
    base.select(<<~SQL.squish)
      module_entries.id, module_entries.module_slug,
      module_entries.created_at, module_entries.updated_at,
      (SELECT COALESCE(jsonb_object_agg(field.key,
        CASE WHEN field.key = 'bill_items' AND jsonb_typeof(field.value) = 'array'
          THEN COALESCE((
            SELECT jsonb_agg(CASE WHEN jsonb_typeof(elem) = 'object'
              THEN elem - 'farmer_details' ELSE elem END ORDER BY ord)
            FROM jsonb_array_elements(field.value) WITH ORDINALITY AS t(elem, ord)
          ), '[]'::jsonb)
          ELSE field.value
        END), '{}'::jsonb)
       FROM jsonb_each(#{jsonb_object_or_empty("module_entries.data")}) AS field(key, value))::text AS data
    SQL
  end

  def module_records_required_for_show?
    # These branches of show render only the selected/entry form. Their saved
    # records live on separate list screens; loading every sibling here does
    # not contribute any HTML, including on validation-error rerenders.
    return false if OTHER_TARGET_MODULE_SLUGS.include?(@slug) ||
      %w[approval-master access-control vrp-bill-add jeevika-jankar-bill-process jeevika-jankar-transfer].include?(@slug)
    # These lists render their own API/projected rows, never @records. Loading
    # and sorting full ModuleRecords first duplicates the cold catalogue work.
    return false if @record.blank? && %w[lg-directory-list office-list].include?(@slug)
    return false if @slug == "jeevika-jankar-observation-list" && @record.blank?
    return false if @slug == "jeevika-jankar-bill-list" && params[:view_id].present?
    # The training entry/edit form does not render a saved-record table. The
    # dedicated training-form-list handles those rows and their visibility.
    return false if @slug == "training-form"
    return true if @record.present?
    return true if @slug.to_s.end_with?("-list")
    # These entry screens include a Saved Records table. Loading the visible
    # records here makes a just-saved entry appear immediately after redirect.
    return true if @slug == "add-farmer-form"
    return true if %w[state-master district-master block-master gram-panchayat-master village-master month-master project-master].include?(@slug)
    return true if %w[stakeholder-master stakeholder-role role-name parent-office-add office-category-add office-mapping-add].include?(@slug)
    return true if %w[add-activity-group add-vrp-activity task-completion-indicator].include?(@slug)
    # These entries render their own Saved Records tables, so include their
    # slugs here even though they do not end in "-list".
    return true if %w[add-vrp-type training-topic-mapping].include?(@slug)
    return true if %w[crop-season-master crop-type-master crop-master seed-crop-master seed-variety-master seed-product-master unit-master].include?(@slug)
    # This entry screen renders its own Saved Records table, so it needs the
    # records even though its slug does not end in "-list".
    return true if @slug == "user-hierarchy-mapping"
    return true if @slug == "lg-directory-list"
    return true if @slug == "jeevika-jankar-payment-list-detail"
    return true if @slug == "jeevika-jankar-completed-payment-list"

    false
  end

  def active_module_records_scope(module_slug)
    ModuleMirror.read_scope(module_slug)
      .where(record_active: true)
  end

  def active_module_records_scope_for_all_modules
    ModuleMirror.projection_scope(active_only: true)
  end

  def other_target_record_source?
    OTHER_TARGET_MODULE_SLUGS.include?(record_source_slug)
  end

  def preload_other_target_contact_numbers!(records)
    target_mapping_ids_by_record = records.to_h do |record|
      [record.id, record.data["target_mapping_id"].to_s.gsub(/\D/, "")]
    end
    target_mapping_ids = target_mapping_ids_by_record.values.reject(&:blank?).uniq
    vrp_ids_by_target_mapping = target_mapping_vrp_ids_for(target_mapping_ids)

    vrp_ids_by_record = records.to_h do |record|
      target_mapping_id = target_mapping_ids_by_record[record.id]
      vrp_id = vrp_ids_by_target_mapping[target_mapping_id] if target_mapping_id.present?
      vrp_id ||= record.data["jeevika_jankar_id"].presence || record.data["vrp_id"].presence
      [record.id, vrp_id]
    end
    vrp_ids = vrp_ids_by_record.values.reject(&:blank?).uniq
    mobile_numbers_by_vrp = if vrp_ids.empty?
      {}
    else
      Vrp.where(id: vrp_ids).pluck(:id, :mobile_no).to_h.transform_keys(&:to_s)
    end

    @other_target_contact_numbers = records.to_h do |record|
      vrp_id = vrp_ids_by_record[record.id]
      mobile_number = mobile_numbers_by_vrp[vrp_id.to_s] if vrp_id.present?
      [record.id, mobile_number.nil? && !mobile_numbers_by_vrp.key?(vrp_id.to_s) ? nil : mobile_number.to_s.gsub(/\D/, "").last(10)]
    end
  end

  # Target screens check a record's JJ during the permission filter. Previously
  # that path could materialize every JJ when every displayed record already had
  # an explicit JJ or target-mapping reference. Resolve the small referenced set
  # first. If even one legacy row cannot be resolved, leave the old full lookup
  # fallback available so its fuzzy visibility behaviour is unchanged.
  def preload_target_visibility_vrps!(records)
    return unless model_ready?(:Vrp)

    direct_values_by_record = records.to_h do |record|
      data = record.data || {}
      values = [data["jeevika_jankar_id"], data["vrp_id"], data["select_vrp"]].compact_blank.map(&:to_s)
      values << data["created_by_id"].to_s if values.empty? && data["created_by_record_type"] == "Vrp"
      [record.id, values]
    end
    mapping_ids = records.filter_map do |record|
      next if direct_values_by_record.fetch(record.id).any?

      record.data["target_mapping_id"].to_s.gsub(/\D/, "").presence
    end.uniq
    mapped_vrp_ids = target_mapping_vrp_ids_for(mapping_ids)

    resolved_values = direct_values_by_record.values.flatten
    unresolved_record = records.any? do |record|
      direct_values_by_record.fetch(record.id).blank? &&
        mapped_vrp_ids[record.data["target_mapping_id"].to_s.gsub(/\D/, "")].blank?
    end
    resolved_values.concat(mapped_vrp_ids.values.compact.map(&:to_s))

    # A partial lookup must never replace the complete legacy fallback used for
    # records with no usable identifier.
    preload_vrp_lookup_values!(resolved_values) unless unresolved_record
  end

  def target_mapping_vrp_ids_for(target_mapping_ids)
    target_mapping_ids = Array(target_mapping_ids).map(&:to_s).reject(&:blank?).uniq
    return {} if target_mapping_ids.empty? || !model_ready?(:TargetMapping)

    @target_mapping_vrp_ids ||= {}
    missing_ids = target_mapping_ids.reject { |id| @target_mapping_vrp_ids.key?(id) }
    return @target_mapping_vrp_ids.slice(*target_mapping_ids) if missing_ids.empty?

    missing_ids.each { |id| @target_mapping_vrp_ids[id] = nil }
    TargetMapping.where(id: missing_ids).pluck(:id, :vrp_id).each do |id, vrp_id|
      @target_mapping_vrp_ids[id.to_s] = vrp_id
    end
    @target_mapping_vrp_ids.slice(*target_mapping_ids)
  end

  def target_record_source?
    TARGET_RECORD_MODULE_SLUGS.include?(record_source_slug)
  end

  def target_record_visible?(record)
    return true if admin_dashboard_user?

    if vrp_login_user?
      # A form record created by the currently logged-in JJ must remain
      # visible even when an old/incomplete VRP label cannot be matched.
      return true if target_record_created_by_current_user?(record)
      return false unless current_vrp_record.present?

      return target_record_matches_vrp?(record, current_vrp_record)
    end

    # 1. Created by current user
    return true if target_record_created_by_current_user?(record)

    # 2. Record CC / staff labels match current user (CC login)
    return true if target_record_matches_cc_labels?(record)

    # 3. FCO user sees records where fco_name / trainee_department matches their office
    return true if target_record_matches_fco_labels?(record)

    # 4. Agronomist sees records where agronomist_name matches
    return true if target_record_matches_agronomist_labels?(record)

    # 5. Check VRP association
    vrp = target_record_vrp_for_visibility(record)
    if vrp
      return true if module_cluster_vrp_visible?(vrp)
      return true if jeevika_bill_vrp_registered_by_current_user?(vrp)
      # Office-based visibility only applies to bill/invoice records, not training forms
      if %w[jeevika-jankar-bill-process jeevika-jankar-bill-list].include?(record.module_slug)
        return true if jeevika_bill_vrp_office_visible?(vrp)
      end
      return true if module_cluster_visible_vrp_id?(vrp.id.to_s)
      return true if training_supervised_vrp_ids.include?(vrp.id.to_s)
    end

    # 6. Visible VRPs in cluster match record (CC login fallback)
    return true if target_record_matching_vrp(record, module_cluster_visible_vrps)

    false
  end

  def target_record_matches_cc_labels?(record)
    labels = current_cluster_incharge_labels.compact_blank.uniq
    return false if labels.blank?

    # CC matches when the JJ's cluster_incharge (or a known CC label) maps to this user
    vrp = target_record_vrp_for_visibility(record)
    return true if vrp && module_cluster_vrp_visible?(vrp)

    # Also match directly on any explicit CC/cluster fields stored in the record
    data_values = [
      record.data["cluster_coordinator_name"],
      record.data["cc_name"],
      record.data["cluster_incharge"]
    ].compact_blank.uniq

    return false if data_values.blank?

    labels.any? do |label|
      data_values.any? { |val| cluster_label_matches?(label, val) }
    end
  end

  def target_record_matches_fco_labels?(record)
    return false unless current_user_is_fco?

    user_office = [
      current_app_user&.dig("office_name"),
      current_app_user&.dig("fcoc"),
      current_app_user&.dig("fcoc_name"),
      current_app_user&.dig("parent_office")
    ].compact_blank
    return false if user_office.blank?

    record_fco_vals = [
      record.data["fco_name"],
      record.data["trainee_department"]
    ].compact_blank
    return false if record_fco_vals.blank?

    user_office.any? do |office|
      record_fco_vals.any? { |val| normalize_dashboard_user_label(office) == normalize_dashboard_user_label(val) }
    end
  end

  def target_record_matches_agronomist_labels?(record)
    labels = [
      current_app_user&.dig("name"),
      current_app_user&.dig("username"),
      current_app_user&.dig("user_name")
    ].compact_blank.uniq
    return false if labels.blank?

    agronomist = record.data["agronomist_name"].to_s.strip
    return false if agronomist.blank?

    labels.any? { |label| cluster_label_matches?(label, agronomist) }
  end

  def current_user_is_fco?
    return false if admin_dashboard_user? || vrp_login_user? || module_cluster_incharge_login?

    role_vals = [
      current_app_user&.dig("role"),
      current_app_user&.dig("stakeholder_role"),
      current_app_user&.dig("role_name"),
      current_app_user&.dig("office_category")
    ].compact_blank.join(" ").downcase

    role_vals.include?("fco") || role_vals.include?("field coordinator") ||
      role_vals.match?(/agri.*specialist|specialist/i) ||
      current_app_user&.dig("office_name").to_s.upcase.include?("FCO")
  end

  def training_approver_record_ids
    @training_approver_record_ids ||= begin
      aliases = TrainingEditApproval.actor_usernames(current_app_user || {})
      TrainingEditApproval.summary_scope.filter_map do |revision|
        approvers = Array(revision.data["approvers"]).map { |label| TrainingEditApproval.username(label) }
        revision.data["record_id"].to_s if (aliases & approvers).any?
      end.to_set
    end
  end

  def training_supervised_vrp_ids
    return @training_supervised_vrp_ids if defined?(@training_supervised_vrp_ids)
    return @training_supervised_vrp_ids = Set.new unless model_ready?(:Vrp)

    labels = current_dashboard_user_labels
    return @training_supervised_vrp_ids = Set.new if labels.blank?

    supervised_cc_names = ModuleMirror.read_scope("approval-master").filter_map { |step|
      next unless step.data["status"] == "Active"
      approver = step.data["approver_approved_by"].to_s
      next unless dashboard_user_label_matches?(approver, labels)
      step.data["user_name"].to_s.strip
    }.compact_blank.uniq

    return @training_supervised_vrp_ids = Set.new if supervised_cc_names.blank?

    matched_cluster_labels = module_matching_cluster_labels(supervised_cc_names)
    @training_supervised_vrp_ids = matched_cluster_labels.any? ?
      Vrp.where(cluster_incharge: matched_cluster_labels).pluck(:id).map(&:to_s).to_set : Set.new
  end

  def target_record_vrp_for_visibility(record)
    return unless model_ready?(:Vrp)

    vrp_id = record.data["jeevika_jankar_id"].presence || record.data["vrp_id"].presence || record.data["select_vrp"].presence
    vrp_id ||= record.data["created_by_id"] if record.data["created_by_record_type"] == "Vrp"
    return cached_vrp_lookup(vrp_id) if vrp_id.present?

    target_record_matching_vrp(record, cached_vrps_by_id)
  end

  def target_record_matching_vrp(record, population)
    # Legacy name/contact-only records used to scan every JJ repeatedly during
    # visibility checks. Index the same normalized labels once per population;
    # source position preserves the first-match rule for ambiguous legacy names.
    @target_visibility_label_indexes ||= {}.compare_by_identity
    index = @target_visibility_label_indexes[population] ||= begin
      entries = {}
      rows = population.is_a?(Hash) ? population.each_value : population.each
      rows.with_index do |vrp, position|
        training_vrp_owner_values(vrp).each { |value| entries[value] ||= [position, vrp] }
      end
      entries
    end
    values = %w[jeevika_jankar_id vrp_id jeevika_jankar_name vrp_name select_vrp trainer_contact trainer_name contact_number jeevika_jankar_contact]
      .map { |key| normalize_dashboard_text(record.data[key]) }.reject(&:blank?)
    values.filter_map { |value| index[value] }.min_by(&:first)&.last
  end

  def target_record_matches_vrp?(record, vrp)
    values = [
      record.data["jeevika_jankar_id"],
      record.data["vrp_id"],
      record.data["jeevika_jankar_name"],
      record.data["vrp_name"],
      record.data["select_vrp"],
      record.data["trainer_contact"],
      record.data["trainer_name"],
      record.data["contact_number"],
      record.data["jeevika_jankar_contact"]
    ].map { |value| normalize_dashboard_text(value) }.reject(&:blank?)
    return false if values.blank?

    labels = [
      vrp.id,
      vrp.name,
      vrp.user_name,
      vrp.mobile_no,
      [vrp.name, vrp.mobile_no.presence].compact_blank.join(" - ")
    ].map { |value| normalize_dashboard_text(value) }.reject(&:blank?)

    (values & labels).any?
  end

  def target_record_created_by_current_user?(record)
    data = record.data
    return true if target_record_creator_id_matches?(data)

    current_inputs = [
      current_app_user&.dig("username"),
      current_app_user&.dig("user_name"),
      current_app_user&.dig("name"),
      current_app_user&.dig("email"),
      current_app_user&.dig("mobile_no")
    ]
    # The same logged-in identity is compared with every training row. Cache
    # its normalization only for this request; a snapshot also detects edits
    # to the identity strings before a subsequent visibility check.
    unless defined?(@target_creator_visibility_inputs) && @target_creator_visibility_inputs == current_inputs
      @target_creator_visibility_inputs = current_inputs.deep_dup
      @target_creator_visibility_values = normalized_visibility_values(*current_inputs)
    end
    current_values = @target_creator_visibility_values
    record_values = normalized_visibility_values(
      data["created_by_username"],
      data["created_by_name"],
      data["created_by_email"],
      data["trainer_name"],
      data["trainer_contact"]
    )

    (current_values & record_values).any?
  end

  # A login is a User, a Vrp or a new-user ModuleRecord, and those three tables
  # have separate id sequences - User 9 and Vrp 9 are different people. Matching
  # the stored creator id on its own therefore handed one person another's
  # records: a cluster incharge whose id collided with a Jeevika Jankar's saw
  # that Jeevika Jankar's training forms, from a different office entirely.
  #
  # Records already record which table the creator came from, so the id is only
  # trusted together with that type. The bill screens guard this the same way.
  def target_record_creator_id_matches?(data)
    creator_id = data["created_by_id"].to_s
    return false if creator_id.blank?

    creator_type = data["created_by_record_type"].to_s
    # Rows written before the type was stored keep the original comparison, so
    # the fix cannot take an older record away from whoever owns it today.
    return dashboard_current_app_user_ids.map(&:to_s).include?(creator_id) if creator_type.blank?

    candidate_ids = []
    candidate_ids << current_app_user&.dig("id") if creator_type.casecmp(current_app_user&.dig("record_type").to_s).zero?
    # A User or Vrp login also answers for the new-user row standing for the
    # same person. That link is established by user name/email rather than by
    # id, which is what dashboard_legacy_current_app_user_ids resolves.
    candidate_ids.concat(dashboard_legacy_current_app_user_ids) if creator_type.casecmp("ModuleRecord").zero?

    candidate_ids.compact.map(&:to_s).include?(creator_id)
  end

  def prepare_office_list_data
    api_items = ReadStageTrace.measure("external.office_list") { office_list_api_items }

    @office_list_rows = api_items.map do |item|
      zones = Array(item["territory_zones"])
      names_for = lambda do |items|
        Array(items).filter_map do |entry|
          name = entry["name"]
          name.is_a?(Hash) ? name["en"].presence || name["hn"].presence : name.to_s.strip.presence
        end.uniq.join(", ")
      end

      {
        id: item["id"], name: item["name"]&.strip, desc: item["desc"]&.strip,
        parent: item.dig("parent", "name")&.strip,
        office_name: item.dig("office_name", "name")&.strip,
        office_level: item.dig("office_name", "office_level")&.strip,
        states: zones.map { |zone| names_for.call(zone["state"]) }.reject(&:blank?).uniq.join(", "),
        districts: zones.map { |zone| names_for.call(zone["district"]) }.reject(&:blank?).uniq.join(", "),
        blocks: zones.map { |zone| names_for.call(zone["block"]) }.reject(&:blank?).uniq.join(", "),
        gps: zones.map { |zone| names_for.call(zone["gram_panchayat"]) }.reject(&:blank?).uniq.join(", "),
        villages: zones.map { |zone| names_for.call(zone["village"]) }.reject(&:blank?).uniq.join(", ")
      }
    end
  rescue StandardError => error
    Rails.logger.error("Failed to fetch Office List: #{error.message}")
    @office_list_rows = []
  end

  # Office List must use the shared cached directory snapshot.  Calling the
  # remote API directly from the Turbo frame made every navigation wait for a
  # network round trip (and sometimes both source timeouts), even when another
  # page had already fetched the exact same office data.
  def office_list_api_items
    OfficeTerritoryDirectory.items
  end

  def office_list_csv(rows)
    CSV.generate do |csv|
      csv << ["ID", "Office Name", "Description", "Parent Office", "Office Category", "Office Level", "State", "District", "Block", "Gram Panchayat", "Village"]
      Array(rows).each { |row| csv << [row[:id], row[:name], row[:desc], row[:parent], row[:office_name], row[:office_level], row[:states], row[:districts], row[:blocks], row[:gps], row[:villages]] }
    end
  end

  def prepare_farmer_list_data
    @farmer_list_type = params[:type].presence_in(%w[village block fco to]) || "village"
    @farmer_list_location_id = params[:location_id].presence || "10"
    @farmer_list_rows = farmer_list_api_rows(@farmer_list_type, @farmer_list_location_id)
  rescue StandardError => error
    Rails.logger.error("Failed to fetch Farmer List: #{error.message}")
    @farmer_list_rows = []
  end

  def farmer_list_api_rows(type, location_id)
    return [] if location_id.blank?

    uri = URI("https://asa.ploughmanagro.com/api/farmers/get_farmers.json")
    uri.query = URI.encode_www_form(data_type: "detail", type: type, "#{type}_id" => location_id)
    response = Net::HTTP.start(uri.hostname, uri.port, use_ssl: true, open_timeout: 4, read_timeout: 15) { |http| http.get(uri.request_uri) }
    return [] unless response.is_a?(Net::HTTPSuccess)

    payload = JSON.parse(response.body)
    Array(payload["data"]).filter_map.with_index do |row, index|
      farmer = row["farmer"].is_a?(Hash) ? row["farmer"] : row
      address = row["address"].is_a?(Hash) ? row["address"] : {}
      grouping = row["grouping"].is_a?(Hash) ? row["grouping"] : {}
      farmer_id = farmer["farmer_unique_id"].presence || farmer["id"].presence || "#{type}-#{location_id}-#{index + 1}"
      farmer_name = farmer["farmer_name"].to_s.strip
      next if farmer_name.blank?

      {
        farmer_id: farmer_id,
        farmer_name: farmer_name,
        father_name: farmer["father_husband_name"].presence || farmer["father_name"].presence || "-",
        gender: farmer["gender"].presence || "-",
        mobile_no: farmer["mobile_no"].presence || "-",
        fco: farmer["fco_name"].presence || "-",
        team_office: farmer["team_office_name"].presence || "-",
        ics: farmer["ics_team_name"].presence || "-",
        state: address["state"].presence || "-",
        district: address["district"].presence || "-",
        block: address["block"].presence || "-",
        gram_panchayat: address["gram_panchayat"].presence || "-",
        village: address["village"].presence || grouping["village"].presence || "-",
        khasra_no: Array(row["lands"]).filter_map { |land| land["khasra_no"].presence || land["plot_no"].presence }.join(", ").presence || "-",
        status: row["status"].presence || farmer["status"].presence || "-"
      }
    end
  rescue StandardError => error
    Rails.logger.warn("Unable to load ASA farmer list for #{type} #{location_id}: #{error.class} - #{error.message}")
    []
  end

  def farmer_list_csv(rows)
    CSV.generate do |csv|
      csv << ["Farmer ID", "Farmer Name", "Father/Husband Name", "Gender", "Mobile No", "FCO", "TO", "ICS", "State", "District", "Block", "Gram Panchayat", "Village", "Khasra No", "Status"]
      Array(rows).each do |row|
        csv << [row[:farmer_id], row[:farmer_name], row[:father_name], row[:gender], row[:mobile_no], row[:fco], row[:team_office], row[:ics], row[:state], row[:district], row[:block], row[:gram_panchayat], row[:village], row[:khasra_no], row[:status]]
      end
    end
  end

  def prepare_lg_directory_data
    @lg_directory_filter = params[:table].presence_in(lg_directory_filter_fields) || "State Name"
    @lg_directory_query = params[:q].to_s.strip
    @lg_directory_rows = filtered_lg_directory_rows(lg_directory_rows)
  end

  def filtered_lg_directory_rows(rows)
    return rows if @lg_directory_query.blank?

    key = lg_directory_filter_key(@lg_directory_filter)
    rows.select { |row| row[key].to_s.downcase.include?(@lg_directory_query.downcase) }
  end

  def lg_directory_rows
    return [] unless model_ready?(:ModuleEntry)

    key = ["jj-lg-directory-v1", location_catalogue_revision]
    # The directory can contain thousands of hashes.  A deep_dup on every warm
    # request was therefore allocating the whole catalogue again merely to
    # render/read it, which showed up as long GC pauses on master pages.  Rows
    # are made immutable as they enter the shared cache; callers receive a new
    # outer Array for request-local filtering without duplicating every row.
    rows = CatalogueReadCache.fetch(LG_DIRECTORY_MEMORY_CACHE, key,
      version: location_catalogue_revision, current_version: -> { read_location_catalogue_revision },
      shared: shared_form_catalogue_cache) do
      ReadStageTrace.measure("location.directory_build") { build_lg_directory_rows }.map(&:freeze).freeze
    end
    rows.dup
  end

  def build_lg_directory_rows
    preload_lg_directory_records!
    rows = []
    rows.concat(lg_rows_from_records("village-master", village: "village_name"))
    rows.concat(lg_rows_from_records("gram-panchayat-master", gram_panchayat: "gram_panchayat_name"))
    rows.concat(lg_rows_from_records("block-master", block: "block_name"))
    rows.concat(lg_rows_from_records("district-master", district: "district_name"))
    rows.concat(lg_rows_from_records("state-master", state: "state_name"))
    rows.concat(lg_rows_from_records("lg-directory-list",
      state: "state_name",
      district: "district_name",
      sub_district: "sub_district_name",
      block: "cd_block_name",
      block_code: "cd_block_code",
      village: "village_name"))
    state_codes = lg_directory_code_lookup(rows, :state, :state_code)
    district_codes = lg_directory_code_lookup(rows, :district, :district_code)
    block_codes = lg_directory_code_lookup(rows, :block, :block_code)
    gp_codes = lg_directory_code_lookup(rows, :gram_panchayat, :gp_code)

    compact_lg_directory_rows(rows)
      .map do |row|
        row.merge(
          state_code: row[:state_code].presence || state_codes[row[:state].to_s.strip.downcase],
          district_code: row[:district_code].presence || district_codes[row[:district].to_s.strip.downcase],
          block_code: row[:block_code].presence || block_codes[row[:block].to_s.strip.downcase],
          gp_code: row[:gp_code].presence || gp_codes[row[:gram_panchayat].to_s.strip.downcase]
        )
      end
      .uniq { |row| lg_directory_row_key(row) }
      .sort_by { |row| [row[:state], row[:district], row[:sub_district], row[:block], row[:gram_panchayat], row[:village]].map(&:to_s) }
  end

  def lg_rows_from_records(module_slug, aliases)
    preload_lg_directory_records!
    @lg_directory_records_by_slug.fetch(module_slug, [])
      .map { |record| lg_directory_row_from_record(record, aliases, source_slug: module_slug) }
  end

  def preload_lg_directory_records!
    return if defined?(@lg_directory_records_by_slug)

    slugs = LOCATION_MODULE_SLUGS
    @lg_directory_records_by_slug = slugs.index_with { [] }
    # LG only reads the location keys.  Some historical master rows contain
    # uploads/import payloads, so materializing full JSON here made a cold
    # directory cache build allocate far more than the rendered directory uses.
    # This deliberately does not apply the active-record filter: LG has always
    # displayed saved inactive/legacy source rows and their status.
    cached_lg_directory_projection_rows(slugs).each do |slug, id, data|
      @lg_directory_records_by_slug[slug] << LocationRecord.new(id, data)
    end
  end

  def lg_directory_row_from_record(record, aliases = {}, source_slug: nil)
    normalize_lg_gram_fields(
      record_id: record.id,
      source_slug: source_slug || record.module_slug,
      state: record.data["state"].presence || record.data[aliases[:state].to_s].presence,
      state_code: record.data["state_code"].presence || record.data[aliases[:state_code].to_s].presence,
      district: record.data["district"].presence || record.data[aliases[:district].to_s].presence,
      district_code: record.data["district_code"].presence || record.data[aliases[:district_code].to_s].presence,
      sub_district: record.data["sub_district"].presence || record.data[aliases[:sub_district].to_s].presence,
      sub_district_code: record.data["sub_district_code"].presence || record.data[aliases[:sub_district_code].to_s].presence,
      block: record.data["block"].presence || record.data[aliases[:block].to_s].presence,
      block_code: record.data["block_code"].presence || record.data[aliases[:block_code].to_s].presence,
      gram_panchayat: record.data["gram_panchayat"].presence || record.data[aliases[:gram_panchayat].to_s].presence,
      gp_code: record.data["gp_code"].presence || record.data[aliases[:gp_code].to_s].presence,
      village: record.data["village"].presence || record.data[aliases[:village].to_s].presence,
      village_code: record.data["village_code"].presence || record.data[aliases[:village_code].to_s].presence,
      status: record.data["status"].presence || "Active"
    )
  end

  def normalize_lg_gram_fields(row)
    gram_name = row[:gram_panchayat].to_s.strip
    gram_code = row[:gp_code].to_s.strip
    if code_like_location_value?(gram_name) && gram_code.present? && !code_like_location_value?(gram_code)
      row.merge(gram_panchayat: gram_code, gp_code: gram_name)
    else
      row
    end
  end

  def lg_directory_aliases_for_slug(module_slug)
    {
      "lg-directory-list" => {
        state: "state_name",
        district: "district_name",
        sub_district: "sub_district_name",
        block: "cd_block_name",
        block_code: "cd_block_code",
        village: "village_name"
      },
      "village-master" => { village: "village_name" },
      "gram-panchayat-master" => { gram_panchayat: "gram_panchayat_name" },
      "block-master" => { block: "block_name" },
      "district-master" => { district: "district_name" },
      "state-master" => { state: "state_name" }
    }.fetch(module_slug, {})
  end

  def lg_directory_matching_records(records)
    return [] if records.empty?

    row_keys = records.map do |record|
      lg_directory_row_key(lg_directory_row_from_record(record, lg_directory_aliases_for_slug(record.module_slug)))
    end.to_set

    ModuleMirror.read_scope(lg_directory_allowed_slugs)
      .select do |record|
        row_keys.include?(lg_directory_row_key(lg_directory_row_from_record(record, lg_directory_aliases_for_slug(record.module_slug))))
      end
  end

  def lg_directory_edit_record(record)
    records = lg_directory_matching_records([record])
    preferred_slugs = ["village-master", "gram-panchayat-master", "block-master", "district-master", "state-master"]

    records
      .select { |candidate| preferred_slugs.include?(candidate.module_slug) }
      .min_by { |candidate| preferred_slugs.index(candidate.module_slug) }
  end

  def lg_directory_code_lookup(rows, name_key, code_key)
    rows.each_with_object({}) do |row, codes|
      next if row[name_key].blank? || row[code_key].blank?

      codes[row[name_key].to_s.strip.downcase] ||= row[code_key]
    end
  end

  def compact_lg_directory_rows(rows)
    levels = [:state, :district, :sub_district, :block, :gram_panchayat, :village]
    covered_prefixes = Set.new
    normalized_rows = rows.map do |row|
      last_present_index = levels.rindex { |key| row[key].present? }
      # String#casecmp folds ASCII case, not Unicode case.
      values = levels.map { |key| row[key].to_s.strip.downcase(:ascii) }
      last_present_index.to_i.times { |index| covered_prefixes.add(values.first(index + 1)) }
      [row, last_present_index, values]
    end

    normalized_rows.filter_map do |row, last_present_index, values|
      row unless last_present_index && covered_prefixes.include?(values.first(last_present_index + 1))
    end
  end

  def lg_directory_prefix_covered?(row, rows)
    levels = [:state, :district, :sub_district, :block, :gram_panchayat, :village]
    last_present_index = levels.rindex { |key| row[key].present? }
    return false unless last_present_index
    return false if last_present_index == levels.size - 1

    prefix = levels.first(last_present_index + 1)
    rows.any? do |candidate|
      next false if candidate.equal?(row)

      prefix.all? { |key| candidate[key].to_s.strip.casecmp(row[key].to_s.strip).zero? } &&
        levels[(last_present_index + 1)..].any? { |key| candidate[key].present? }
    end
  end

  def lg_directory_row_key(row)
    [:state_code, :state, :district_code, :district, :sub_district_code, :sub_district, :block_code, :block, :gp_code, :gram_panchayat, :village_code, :village]
      .map { |key| row[key].to_s.strip.downcase }
      .join("|")
  end

  def lg_directory_filter_fields
    ["State Name", "State Code", "District Name", "District Code", "Block Name", "Block Code", "Gram Name", "Gram Code", "Village Name", "Village Code"]
  end

  def lg_directory_filter_key(field)
    {
      "State Name" => :state,
      "State Code" => :state_code,
      "District Name" => :district,
      "District Code" => :district_code,
      "Block Name" => :block,
      "Block Code" => :block_code,
      "Gram Name" => :gram_panchayat,
      "Gram Code" => :gp_code,
      "Village Name" => :village,
      "Village Code" => :village_code
    }.fetch(field, :state)
  end

  def lg_directory_import_notice_counts(counts)
    {
      "lg-directory-list" => "All List",
      "state-master" => "State",
      "district-master" => "District",
      "block-master" => "Block",
      "gram-panchayat-master" => "GP",
      "village-master" => "Village"
    }.filter_map do |slug, label|
      count = counts[slug].to_i
      "#{label}: #{count}" if count.positive?
    end.join(", ")
  end

  def lg_directory_selected_records
    ModuleRecordReadQuery.selected_location_records(params[:row_tokens], allowed_slugs: lg_directory_allowed_slugs)
  end

  def lg_directory_allowed_slugs
    [
      "lg-directory-list",
      "state-master",
      "district-master",
      "block-master",
      "gram-panchayat-master",
      "village-master"
    ]
  end

  def lg_directory_csv(rows)
    CSV.generate(headers: true) do |csv|
      csv << ["State Name", "State Code", "District Name", "District Code", "Block Name", "Block Code", "Gram Name", "Gram Code", "Village Name", "Village Code"]
      rows.each do |row|
        csv << [
          row[:state],
          row[:state_code],
          row[:district],
          row[:district_code],
          row[:block],
          row[:block_code],
          row[:gram_panchayat],
          row[:gp_code],
          row[:village],
          row[:village_code]
        ]
      end
    end
  end

  def module_records_csv(records)
    fields = @module[:fields]
    field_keys = fields.map { |field| field.parameterize(separator: "_") }

    CSV.generate(headers: true) do |csv|
      csv << fields
      records.each do |record|
        csv << fields.zip(field_keys).map do |field, key|
          value = record.data[key].to_s
          if field == "Training Register Upload" || field == "Training Photo Upload with Geo Tag" || field.downcase.include?("upload") || field.downcase.include?("file")
            module_upload_public_url(value)
          else
            value
          end
        end
      end
    end
  end

  def module_records_attachments_zip(records)
    attachment_files_zip(Array(records).flat_map { |record| module_record_attachment_files(record) })
  end

  # Same file can appear twice, so a repeat gets a numbered name instead of
  # silently overwriting the first one.
  def attachment_files_zip(files)
    used_names = Hash.new(0)
    Zip::OutputStream.write_buffer do |zip|
      files.each do |file|
        base_name = file[:name].presence || "attachment"
        used_names[base_name] += 1
        entry_name = if used_names[base_name] > 1
          extension = File.extname(base_name)
          stem = File.basename(base_name, extension)
          "#{stem}-#{used_names[base_name]}#{extension}"
        else
          base_name
        end

        zip.put_next_entry(entry_name)
        zip.write(file[:content])
      end
    end.string
  end

  def module_record_attachment_files(record)
    fields = %w[training_register_upload training_photo_upload_with_geo_tag]

    fields.flat_map do |field|
      module_upload_public_urls(record.data[field]).filter_map do |url|
        module_upload_attachment_file(url)
      end
    end
  end

  def selected_farmer_rows_for(record)
    selected_ids = Array(record.data["selected_farmer_ids"]).map(&:to_s).reject(&:blank?).uniq
    return [] if selected_ids.blank?

    farmers_by_id = if model_ready?(:Afl)
      Afl.where(id: selected_ids).index_by { |farmer| farmer.id.to_s }
    else
      {}
    end
    names_by_id = Array(record.data["selected_farmer_names"]).map(&:to_s)

    missing_external = selected_ids.select { |id| !farmers_by_id.key?(id) && id !~ /\A\d+\z/ }
    external_lookup = {}
    if missing_external.any?
      target_id = record.data["target_mapping_id"]
      target = TargetMapping.find_by(id: target_id) if target_id.present?
      if target
        raw_vid = target.village_id
        village_ids = raw_vid.is_a?(String) && raw_vid.start_with?("[") ? (JSON.parse(raw_vid) rescue []) : Array(raw_vid)
        village_ids = village_ids.flatten.map(&:to_s).reject(&:blank?)
        if village_ids.any?
          needed = Set.new(missing_external)
          external_lookup = fetch_training_external_farmer_names(village_ids, needed)
        end
      end
    end

    selected_ids.map.with_index do |id, index|
      farmer = farmers_by_id[id]
      ext = external_lookup[id]
      {
        id: id,
        farmer_name: farmer&.farmer_name.presence || ext&.[](:farmer_name).presence || names_by_id[index].presence || "Farmer ##{id}",
        village_name: farmer&.village_name.presence || ext&.[](:village_name).presence || "-",
        father_name: farmer&.father_name.presence || ext&.[](:father_name).presence || "-",
        tracenet_no: farmer&.tracenet_no.presence || ext&.[](:tracenet_no).presence || "-",
        mobile_no: farmer&.mobile_no.presence || ext&.[](:mobile_no).presence || "-",
        khasara_no: farmer&.khasara_no.presence || ext&.[](:khasara_no).presence || "-"
      }
    end
  end

  def import_module_records(file)
    raise ArgumentError, "Please choose an Excel or CSV file." unless file.present?
    raise ArgumentError, "Import is not available for this module." unless @module.present?

    rows = LgDirectoryImporter.rows_from_upload(file).map { |row| Array(row).map { |cell| cell.to_s.strip } }
    rows.reject! { |row| row.all?(&:blank?) }
    raise ArgumentError, "No rows found in uploaded file." if rows.blank?

    headers = rows.shift
    header_keys = headers.map { |header| module_import_header_key(header) }
    raise ArgumentError, "No matching headers found. Use: #{@module[:fields].join(", ")}." if header_keys.compact.blank?

    imported = 0
    skipped_jj_types = []
    rows.each do |row|
      data = {}
      header_keys.each_with_index do |key, index|
        next if key.blank?

        data[key] = row[index].to_s.strip
      end
      data.compact_blank!
      next if data.blank?

      data["status"] = "Active" if @module[:fields].include?("Status") && data["status"].blank?
      # One active access record per Jeevika Jankar Type (see jeevika_jankar_type_access_record).
      if record_source_slug == "access-control" && jeevika_jankar_type_access_record(data)
        skipped_jj_types << data["jeevika_jankar_type"]
        next
      end
      ModuleEntry.create!(module_slug: @slug, data: data)
      imported += 1
    end

    if skipped_jj_types.any? && imported.zero?
      raise ArgumentError, "Access control already exists for Jeevika Jankar Type #{skipped_jj_types.uniq.to_sentence}. Edit that record instead."
    end
    raise ArgumentError, "No valid records found in uploaded file." if imported.zero?

    { imported: imported, skipped_jj_types: skipped_jj_types.uniq }
  end

  def module_import_header_key(header)
    normalized_header = normalized_import_header(header)
    field = @module[:fields].find do |candidate|
      normalized_import_header(candidate) == normalized_header ||
        normalized_import_header(helpers.resource_person_label(candidate)) == normalized_header
    end
    # Other Target lists show their Department column as "FCO Name".
    field ||= "Department" if normalized_header == "fconame" && @module[:fields].include?("Department") && !@module[:fields].include?("FCO Name")
    field&.parameterize(separator: "_")
  end

  def normalized_import_header(value)
    value.to_s.downcase.gsub(/[^a-z0-9]+/, "")
  end

  def prepare_vrp_bill_data
    @approved_vrp_options = approved_vrp_options
    month_master_rows = active_month_master_rows
    @bill_financial_year_options = month_master_financial_year_options(month_master_rows)
    @bill_month_options = month_master_month_options(month_master_rows)
    @bill_project_options = module_record_values("ics-master", "ics_name", "name", "ics", "select_ics") +
      module_record_values("add-vrp-activity", "ics", "select_ics", "ics_name")
    @bill_project_options = @bill_project_options.compact_blank.uniq

    @bill_activity_group_options = module_record_values("add-activity-group", "main_activity_name", "activity_group_name", "activity_group", "group_name", "name") +
      module_record_values("add-vrp-activity", "activity_group", "activity_group_name", "group_name")
    @bill_activity_group_options = @bill_activity_group_options.compact_blank.uniq
    @bill_village_options = module_field_options("Village")
    @bill_activity_map = bill_activity_map
    @bill_tci_map = bill_tci_map
  end

  def prepare_jeevika_jankar_bill_data
    month_master_rows = active_month_master_rows
    @jeevika_jankar_vrp_options = approved_vrp_id_options
    @jeevika_jankar_month_options = month_master_month_options(month_master_rows)
    # A new bill is made only for the month that is open now (see
    # jeevika_bill_open_month). A saved bill being edited keeps the full list.
    # Plus any extra months an admin has opened for now on the Bill Process
    # Deadline page.
    @jeevika_jankar_month_options = jeevika_bill_allowed_months.map { |month| Date::MONTHNAMES[month.month] }.uniq if @record.blank?
    @jeevika_jankar_financial_year_options = month_master_financial_year_options(month_master_rows)
    @jeevika_jankar_invoice_no = @record&.data&.[]("invoice_no").presence || generated_jeevika_jankar_invoice_no
    @jeevika_jankar_invoice_date = @record&.data&.[]("invoice_date").presence || Date.current.to_s
    @jeevika_jankar_bill_rows = if @record.present?
      jeevika_jankar_bill_rows(
        vrp_id: @record.data["select_vrp"].presence,
        month_name: @record.data["bill_month"].presence
      )
    else
      []
    end
    @jeevika_jankar_achievement_summary = jeevika_jankar_achievement_summary(@jeevika_jankar_bill_rows)
    @jeevika_jankar_target_summary ||= jeevika_jankar_target_summary_from_rows(@jeevika_jankar_bill_rows)
    @jeevika_jankar_saved_items = jeevika_jankar_saved_items
    @jeevika_jankar_existing_bills = jeevika_jankar_existing_bill_keys
    # Target rows are already loaded on demand by the form.  Defer only the
    # all-JJ eligibility index for a new record; it has no effect on a saved
    # bill being edited and leaving it inline there preserves that workflow.
    @jeevika_jankar_achievement_keys_loaded = @record.present?
    @jeevika_jankar_achievement_keys = @record.present? ? jeevika_jankar_achievement_keys : []
  end

  def prepare_jeevika_jankar_bill_list
    return if params[:view_id].blank?

    record = ModuleMirror.find_by_id(params[:view_id])
    # Both visibility/approval helpers and the detail template ask about this
    # one bill. Scope their history before either can initialize the index.
    @jeevika_bill_history_record_ids = record ? [record.id.to_s] : []
    if record.present? && jeevika_jankar_bill_record_visible?(record)
      @bill_detail_record = record
    else
      flash.now[:alert] = "You are not allowed to view this bill."
    end
  end

  def module_record_soft_deleted?(record)
    truthy_module_flag?(record.data["deleted"]) ||
      truthy_module_flag?(record.data["is_deleted"]) ||
      truthy_module_flag?(record.data["discarded"])
  end

  # Observation sheet saved on each bill, flattened into one row per bill so a
  # reviewer can scan what every Jeevika Jankar scored.
  def prepare_jeevika_jankar_observation_list
    @observation_master_months = month_master_month_options
    # Open on the current month; an explicit blank param still means All Months.
    selected_month = if params.key?(:bill_month)
      params[:bill_month].to_s.strip
    else
      current_month = Date.current.strftime("%B")
      Array(@observation_master_months).any? { |month| month.to_s.casecmp(current_month).zero? } ? current_month : ""
    end

    # Bills carry a workflow status ("Submitted...", "Final Approved"), never
    # "Active", so active_module_record? would reject every real bill. Match the
    # Bill List instead: visibility only, minus explicitly deleted rows.
    records_scope = ModuleMirror.read_scope("jeevika-jankar-bill-process")
    # The displayed rows are month-scoped below. Apply the same exact stored
    # value predicate in SQL first so old bills from other months do not need
    # JSON projection or identity preloading for this page.
    records_scope = records_scope.where("data::jsonb ->> 'bill_month' = ?", selected_month) if selected_month.present?
    records_scope = records_scope.where("jsonb_typeof(data::jsonb -> 'observations') = 'object'")
      .where("data::jsonb -> 'observations' <> '{}'::jsonb")
    records = bill_summary_scope(records_scope)
      .order(created_at: :desc)
      .to_a
      .reject { |record| module_record_soft_deleted?(record) }

    preload_bill_list_identities!(records)
    records = records.select { |record| jeevika_jankar_bill_record_visible?(record) }

    option_labels = JEEVIKA_JANKAR_OBSERVATION_OPTIONS.to_h { |option| [option[:key], option[:label]] }

    @observation_rows = records.filter_map do |record|
      data = record.data || {}
      observations = data["observations"]
      next unless observations.is_a?(Hash) && observations.values.any?(&:present?)

      bill_month = data["bill_month"].to_s
      next if selected_month.present? && bill_month != selected_month

      # TO and FCO come from the helper the Bill List already reads, so the two
      # screens cannot disagree about which office a bill belongs to.
      summary = jeevika_bill_summary(record)

      {
        id: record.id,
        jeevika_jankar_name: (data["select_vrp_name"].presence || data["jeevika_jankar_name"].presence ||
          jeevika_bill_vrp(record)&.name).to_s,
        to_name: summary[:to].presence || "-",
        fco_name: summary[:fco].presence || "-",
        bill_month: bill_month,
        ratings: JEEVIKA_JANKAR_OBSERVATION_PARAMETERS.map do |parameter|
          option_key = observations[parameter[:key]].to_s
          { key: option_key, label: option_labels[option_key] }
        end
      }.then { |row| row.merge(jeevika_jankar_observation_score(row[:ratings])) }
    end

    @observation_selected_month = selected_month
  end

  # Overall red / yellow / green marker: Good scores 2, Needs Improvement 1,
  # No Progress (or unrated) 0, expressed as a percentage of the maximum.
  OBSERVATION_SCORE_POINTS = { "good" => 2, "needs_improvement" => 1, "no_progress" => 0 }.freeze

  def jeevika_jankar_observation_score(ratings)
    maximum = ratings.size * OBSERVATION_SCORE_POINTS.values.max
    earned = ratings.sum { |rating| OBSERVATION_SCORE_POINTS.fetch(rating[:key], 0) }
    percentage = maximum.positive? ? (earned * 100.0 / maximum).round : 0
    grade = if percentage >= 80 then { key: "green", label: "Good" }
    elsif percentage >= 50 then { key: "yellow", label: "Average" }
    else { key: "red", label: "Poor" }
    end

    { score_earned: earned, score_maximum: maximum, score_percentage: percentage, grade: grade }
  end

  # The observation ratings are saved inside each bill's own data. Build the same
  # row the Jeevika Jankar Observation List renders, but for this single bill, so
  # the bill detail (eye-icon) view can show it below. Returns nil when the bill
  # has no observation ratings.
  def jeevika_bill_observation_row(record)
    data = record&.data || {}
    observations = data["observations"].is_a?(Hash) ? data["observations"] : {}
    return nil unless observations.values.any?(&:present?)

    option_labels = JEEVIKA_JANKAR_OBSERVATION_OPTIONS.to_h { |option| [option[:key], option[:label]] }
    row = {
      jeevika_jankar_name: (data["select_vrp_name"].presence || data["jeevika_jankar_name"].presence ||
        jeevika_bill_vrp(record)&.name).to_s,
      bill_month: data["bill_month"].to_s,
      ratings: JEEVIKA_JANKAR_OBSERVATION_PARAMETERS.map do |parameter|
        option_key = observations[parameter[:key]].to_s
        { key: option_key, label: option_labels[option_key] }
      end
    }
    row.merge(jeevika_jankar_observation_score(row[:ratings]))
  end

  def jeevika_jankar_observation_export_rows
    headers = ["Jeevika Jankar Name", "TO Name", "FCO Name", "Bill Month"] +
      JEEVIKA_JANKAR_OBSERVATION_PARAMETERS.each_with_index.map { |parameter, index| "#{index + 1}. #{parameter[:short_label]}" } +
      ["Score", "Score %", "Overall"]
    rows = Array(@observation_rows).map do |row|
      [row[:jeevika_jankar_name].presence || "-", row[:to_name].presence || "-",
       row[:fco_name].presence || "-", row[:bill_month].presence || "-"] +
        row[:ratings].map { |rating| rating[:label].presence || "Not Rated" } +
        ["#{row[:score_earned]}/#{row[:score_maximum]}", "#{row[:score_percentage]}%", row[:grade][:label]]
    end
    [headers, rows]
  end

  # Apply the same rendered filters before expensive live totals. Status must
  # use the calculated workflow label, including terminal approval history.
  def jeevika_bill_list_candidates(records, month:, record_state:, status: nil)
    filter_status = %w[pending final-approved].include?(status)
    Array(records).select do |record|
      data = record.data
      next false unless (month.blank? || (data["bill_month"].presence || "-").to_s.casecmp(month).zero?) &&
        (record_state.blank? || (data["record_state"].presence || "Active").to_s.casecmp(record_state).zero?)
      next true unless filter_status

      finally_approved = jeevika_bill_status_label(record).to_s.downcase.include?("final approved")
      status == "final-approved" ? finally_approved : !finally_approved
    end
  end

  def jeevika_bill_rows(records)
    ReadStageTrace.measure("bill.rows") { build_jeevika_bill_rows(records) }
  end

  def build_jeevika_bill_rows(records)
    preload_jeevika_bill_process_totals(records)
    other_target_entries = jeevika_bill_list_other_target_entries(records)
    Array(records).map do |record|
      data = record.data
      summary = jeevika_bill_summary(record)
      approval_history = jeevika_bill_approval_history(record)
      # The status label resolves approval history and the active approval
      # channel. Reusing it for the CSS class avoids executing that same
      # per-bill matching work a second time while rendering long bill lists.
      status = jeevika_bill_status_label(record)
      status_class = if status.downcase.include?("final approved")
        "approved"
      elsif status.downcase.include?("returned")
        "returned"
      elsif status.downcase.include?("rejected")
        "rejected"
      elsif status.downcase.include?("pending")
        "pending"
      else
        "submitted"
      end
      {
        id: record.id,
        edit_path: edit_module_record_path("jeevika-jankar-bill-process", record),
        view_path: module_path("jeevika-jankar-bill-list", view_id: record.id),
        download_path: download_bill_module_record_path("jeevika-jankar-bill-list", record),
        send_path: send_for_approval_module_record_path("jeevika-jankar-bill-list", record),
        approve_path: approve_bill_module_record_path("jeevika-jankar-bill-list", record),
        reject_path: reject_bill_module_record_path("jeevika-jankar-bill-list", record),
        active_path: set_bill_state_module_record_path("jeevika-jankar-bill-list", record, state: "Active"),
        inactive_path: set_bill_state_module_record_path("jeevika-jankar-bill-list", record, state: "Inactive"),
        delete_path: module_record_path("jeevika-jankar-bill-list", record),
        status: status,
        status_class: status_class,
        current_approver: jeevika_bill_current_approver?(record),
        approval_lock: (jeevika_bill_approval_lock_message(record) if jeevika_bill_current_approver?(record)),
        created_by_current_user: jeevika_bill_created_by_current_user?(record),
        approver_visible: jeevika_bill_approver_visible?(record),
        approval_remarks: bill_approval_remarks_text(approval_history),
        remarks: data["remarks"].presence || "-",
        record_state: data["record_state"].presence || "Active",
        bill_id: record.id,
        vrp_id: data["select_vrp"],
        name: jeevika_jankar_display_name(data["select_vrp_name"].presence || jeevika_jankar_vrp_label(data["select_vrp"])),
        prepared_by: jeevika_bill_prepared_by(record)[:name].presence || "-",
        fcoc_name: jeevika_bill_fcoc_name(record),
        # Same TO the bill detail and the printed invoice already show, so the
        # list cannot disagree with them.
        to_name: summary[:to].presence || "-",
        financial_year: data["financial_year"].presence || "-",
        bill_month: data["bill_month"].presence || "-",
        activity_groups: summary[:activity_groups].presence || "-",
        activity_names: summary[:activity_names].presence || "-",
        working_period: jeevika_bill_list_working_period(record, other_target_entries),
        target: jeevika_jankar_bill_total_target(record),
        achievement: jeevika_jankar_bill_total_achievement(record),
        amount: jeevika_jankar_bill_total_payment(record)
      }
    end
  end

  def jeevika_bill_payment_month_options(records)
    record_months = Array(records)
      .select { |record| jeevika_bill_final_approved?(record) }
      .filter_map { |record| record.data["bill_month"].to_s.strip.presence }

    (month_master_month_options + record_months)
      .uniq { |month| normalize_dashboard_text(month) }
      .sort_by { |month| [Date::MONTHNAMES.find_index { |name| name.to_s.casecmp(month).zero? }.presence || 99, month] }
  end

  def jeevika_bill_payment_rows(records, selected_month)
    filtered_records = Array(records).select do |record|
      jeevika_bill_final_approved?(record) &&
        (selected_month.blank? || record.data["bill_month"].to_s.strip.casecmp(selected_month.to_s.strip).zero?)
    end

    # Payment List renders one selected month. Status rendering needs approval
    # history, but loading the history for every visible bill (including other
    # months) makes this screen's JSONB lookup grow with the whole archive.
    # The per-bill history is complete for every row rendered below, so labels
    # and approval behaviour remain identical.
    preload_jeevika_payment_bill_histories!(filtered_records)
    preload_jeevika_payment_passbooks!(filtered_records)
    preload_jeevika_bill_process_totals(filtered_records)
    filtered_records.map do |record|
      data = record.data
      vrp = jeevika_bill_vrp(record)
      bank_row = jeevika_bill_bank_rows(record).first || {}
      # Every row here passed the final-approval predicate above. Keep the
      # payment status aligned with that filter if legacy history is incomplete.
      status = jeevika_bill_final_approved?(record) ? "Final Approved" : jeevika_bill_status_label(record)
      normalized_status = status.downcase
      status_class = if normalized_status.include?("final approved") then "approved"
      elsif normalized_status.include?("returned") then "returned"
      elsif normalized_status.include?("rejected") then "rejected"
      elsif normalized_status.include?("pending") then "pending"
      else "submitted"
      end
      summary = jeevika_bill_summary(record)

      {
        id: record.id,
        download_path: download_bill_module_record_path("jeevika-jankar-bill-list", record),
        status: status,
        status_class: status_class,
        vrp_id: data["select_vrp"],
        name: jeevika_jankar_display_name(data["select_vrp_name"].presence || jeevika_jankar_vrp_label(data["select_vrp"])),
        # Same FCOC and TO as the Bill List shows for this bill.
        fcoc_name: jeevika_bill_fcoc_name(record),
        to_name: summary[:to].presence || "-",
        financial_year: data["financial_year"].presence || "-",
        bill_month: data["bill_month"].presence || "-",
        activity_groups: summary[:activity_groups].presence || "-",
        amount: jeevika_jankar_bill_total_payment(record),
        activity_names: summary[:activity_names].presence || "-",
        target: jeevika_jankar_bill_total_target(record),
        achievement: jeevika_jankar_bill_total_achievement(record),
        bank_name: bank_row[:bank_name].presence || "-",
        ifsc_code: bank_row[:ifsc_code].presence || "-",
        account_number: bank_row[:account_number].presence || "-",
        passbook_attachment: vrp&.bank_passbook_upload
      }
    end
  end

  # TO name for a list row, from its Jeevika Jankar (or else its FCO).
  def jeevika_jankar_to_name_for(vrp_id, fco = nil)
    (@jeevika_jankar_to_names ||= JeevikaJankarToName.new).for(vrp_id: vrp_id, fco: fco)
  end

  # FCO and TO of an Approval List user, from that user's own office
  # (office name = FCO, sub office = TO). Users are read once per page.
  def approval_user_office_for(user_name)
    @approval_user_offices ||= User.pluck(:first_name, :last_name, :user_name, :office_name, :sub_office_name)
      .each_with_object({}) do |(first_name, last_name, login, fco, to), offices|
        office = { fco: fco.to_s.strip.presence, to: to.to_s.strip.presence }
        [[first_name, last_name].compact.join(" "), login].each do |name|
          key = name.to_s.squish.downcase
          offices[key] ||= office if key.present?
        end
      end
    office = @approval_user_offices[user_name.to_s.squish.downcase] || {}
    fco = office[:fco] || "-"
    to = office[:to] || (fco == "-" ? "-" : jeevika_jankar_to_name_for(nil, fco))
    { fco: fco, to: to }
  end

  def preload_jeevika_payment_passbooks!(records)
    vrps = Array(records).filter_map { |record| jeevika_bill_vrp(record) }.uniq(&:id)
    vrps.reject! do |vrp|
      attachment = vrp.association(:bank_passbook_upload_attachment)
      attachment.loaded? && (attachment.target.nil? || attachment.target.association(:blob).loaded?)
    end
    return if vrps.empty?

    ActiveRecord::Associations::Preloader.new(
      records: vrps, associations: { bank_passbook_upload_attachment: :blob }
    ).call
  end

  def jeevika_payment_transaction_types
    JEEVIKA_PAYMENT_TRANSACTION_TYPES
  end

  def preload_jeevika_payment_bill_histories!(records)
    @jeevika_payment_history_by_bill_id ||= {}
    ids = Array(records).map { |record| record.id.to_s }.uniq
      .reject { |id| @jeevika_payment_history_by_bill_id.key?(id) }
    return if ids.empty? || !model_ready?(:ModuleEntry)

    ids.each { |id| @jeevika_payment_history_by_bill_id[id] = [] }
    if defined?(@jeevika_bill_visible_record_ids)
      ids &= Array(@jeevika_bill_visible_record_ids).map(&:to_s).reject(&:blank?)
      return if ids.empty?
    end
    ModuleMirror.read_scope("jeevika-jankar-bill-approval-history")
      .where("data::jsonb ->> 'bill_id' IN (?)", ids).order(created_at: :asc, id: :asc).each do |history|
        @jeevika_payment_history_by_bill_id[history.data["bill_id"].to_s] << history
      end
  end

  def jeevika_payment_bill_date_options(records)
    eligible = Array(records).select { |record| jeevika_bill_final_approved?(record) }
      .reject { |record| jeevika_paid_bill_ids.include?(record.id.to_s) }
    preload_jeevika_payment_bill_histories!(eligible)
    eligible.filter_map { |record| jeevika_bill_final_approval_date(record).presence }
      .uniq
      .sort
      .reverse
  end

  def jeevika_payment_selectable_rows(records)
    paid_ids = jeevika_paid_bill_ids
    eligible = Array(records).select { |record| jeevika_bill_final_approved?(record) }
      .reject { |record| paid_ids.include?(record.id.to_s) }
    preload_jeevika_payment_bill_histories!(eligible)
    eligible.map do |record|
      vrp = jeevika_bill_vrp(record)
      {
        id: record.id,
        approval_date: jeevika_bill_final_approval_date(record),
        approval_date_label: bill_display_date(jeevika_bill_final_approval_date(record)),
        vrp_id: record.data["select_vrp"].presence || "-",
        name: jeevika_jankar_display_name(record.data["select_vrp_name"].presence || jeevika_jankar_vrp_label(record.data["select_vrp"])).presence || "-",
        mobile_no: vrp&.mobile_no.presence || "-",
        email: vrp&.email.to_s.strip.presence || "-",
        bill_month: record.data["bill_month"].presence || "-",
        financial_year: record.data["financial_year"].presence || "-",
        amount: format("%.2f", jeevika_jankar_bill_total_payment(record).to_f)
      }
    end
  end

  def jeevika_payment_detail_rows
    jeevika_payment_detail_records.map do |record|
      items = Array(record.data["payment_items"])
      {
        id: record.id,
        approval_date: record.data["approval_date"].presence || record.data["payment_bill_date"].presence || "-",
        transaction_date: record.data["transaction_date"].presence || "-",
        transaction_type: record.data["transaction_type"].presence || "-",
        transaction_id: record.data["transaction_id"].presence || "-",
        selected_count: record.data["selected_count"].presence || items.size,
        amount: record.data["jeevika_jankar_payment_amount"].presence || "0.00",
        transaction_file: record.data["transaction_file"].presence,
        excel_file: record.data["excel_file"].presence
      }
    end
  end

  def jeevika_completed_payment_rows
    jeevika_payment_detail_records.flat_map do |record|
      Array(record.data["payment_items"]).map do |item|
        next unless item.respond_to?(:[])
        next unless jeevika_completed_payment_item_visible?(item)

        vrp = cached_vrp_lookup(item["jeevika_jankar_id"]) if item["jeevika_jankar_id"].present?
        {
          jeevika_jankar_id: item["jeevika_jankar_id"].presence || "-",
          name: item["jeevika_jankar_name"].presence || vrp&.name.presence || "-",
          fcoc_name: vrp&.fcoc.to_s.strip.presence || "-",
          to_name: jeevika_jankar_to_name_for(item["jeevika_jankar_id"], vrp&.fcoc),
          mobile_no: vrp&.mobile_no.presence || "-",
          financial_year: item["financial_year"].presence || "-",
          bill_month: item["bill_month"].presence || "-",
          approval_date: item["approval_date"].presence || record.data["approval_date"].presence || "-",
          amount: item["amount"].presence || format("%.2f", JEEVIKA_JANKAR_BILL_FIXED_TOTAL),
          transaction_id: record.data["transaction_id"].presence || "-",
          transaction_type: record.data["transaction_type"].presence || "-",
          transaction_date: record.data["transaction_date"].presence || "-",
          transaction_file: record.data["transaction_file"].presence,
          excel_file: record.data["excel_file"].presence
        }
      end.compact
    end
  end

  def jeevika_completed_payment_month_options(rows = nil)
    row_months = Array(rows || jeevika_completed_payment_rows)
      .filter_map { |row| row[:bill_month].to_s.strip.presence }
      .reject { |month| month == "-" }

    (month_master_month_options + row_months)
      .uniq { |month| normalize_dashboard_text(month) }
      .sort_by { |month| [Date::MONTHNAMES.find_index { |name| name.to_s.casecmp(month).zero? }.presence || 99, month] }
  end

  def jeevika_completed_payment_date_options(rows = nil, selected_month = nil)
    filtered_rows = Array(rows || jeevika_completed_payment_rows)
    if selected_month.present?
      filtered_rows = filtered_rows.select do |row|
        row[:bill_month].to_s.strip.casecmp(selected_month.to_s.strip).zero?
      end
    end

    filtered_rows
      .filter_map { |row| row[:approval_date].to_s.strip.presence }
      .reject { |date| date == "-" }
      .uniq
      .sort
      .reverse
  end

  def jeevika_completed_payment_item_visible?(item)
    return true if admin_dashboard_user?

    bill_record = jeevika_payment_bill_record_for_item(item)
    return jeevika_jankar_bill_record_visible?(bill_record) if bill_record.present?

    vrp = cached_vrp_lookup(item["jeevika_jankar_id"]) if item["jeevika_jankar_id"].present?
    return false unless vrp

    return vrp.id.to_s == current_vrp_record&.id.to_s if vrp_login_user?
    return true if jeevika_bill_vrp_registered_by_current_user?(vrp)
    return true if jeevika_bill_vrp_office_visible?(vrp)
    return true if module_cluster_visible_vrp_id?(vrp.id.to_s)

    false
  end

  def jeevika_payment_bill_record_for_item(item)
    bill_id = item["bill_id"].to_s.strip
    return nil if bill_id.blank?

    jeevika_payment_bill_record_cache[bill_id]
  end

  def jeevika_payment_bill_record_cache
    @jeevika_payment_bill_record_cache ||= begin
      bill_ids = jeevika_payment_detail_records.flat_map do |record|
        Array(record.data["selected_bill_ids"]) +
          Array(record.data["payment_items"]).filter_map { |item| item["bill_id"] if item.respond_to?(:[]) }
      end.map(&:to_s).reject(&:blank?).uniq

      ModuleMirror.read_scope("jeevika-jankar-bill-process").where(id: bill_ids)
        .index_by { |record| record.id.to_s }
    end
  end

  def jeevika_paid_bill_ids
    @jeevika_paid_bill_ids ||= jeevika_payment_details_by_bill_id.keys
  end

  def jeevika_payment_details_by_bill_id
    @jeevika_payment_details_by_bill_id ||= begin
      rows = {}
      jeevika_payment_detail_records.each do |record|
        Array(record.data["selected_bill_ids"]).each { |bill_id| rows[bill_id.to_s] ||= record }
        Array(record.data["payment_items"]).each do |item|
          rows[item["bill_id"].to_s] ||= record if item.respond_to?(:[])
        end
      end
      rows
    end
  end

  def jeevika_payment_detail_records
    return [] unless model_ready?(:ModuleEntry)

    @jeevika_payment_detail_records ||= if @slug == "jeevika-jankar-completed-payment-list" && @record.blank? && @records
      Array(@records).sort_by { |record| [record.created_at, record.id] }.reverse
    else
      ModuleMirror.read_scope(JEEVIKA_JANKAR_PAYMENT_DETAIL_SLUG)
        .order(created_at: :desc, id: :desc).to_a
    end
  end

  def jeevika_bill_final_approved?(record)
    record.data["status"].to_s.strip.downcase.include?("final approved") ||
      jeevika_bill_final_approval_recorded?(record)
  end

  def jeevika_bill_final_approved_scope(scope)
    scope.where("LOWER(COALESCE(data::jsonb ->> 'status', '')) LIKE ?", "%final approved%")
  end

  def jeevika_bill_detail_rows(record)
    raw_items = record&.data&.[]("bill_items")
    raw_items = raw_items.values if raw_items.is_a?(Hash)
    Array(raw_items).select { |item| item.respond_to?(:[]) }
  end

  def jeevika_bill_display_items(record)
    items = jeevika_bill_detail_rows(record).map(&:deep_dup)
    items.each do |item|
      next unless training_main_activity_type?(item["main_activity_type"].presence || "Training")

      targets = bill_item_targets(item)
      next if targets.empty?

      records_by_date = jeevika_bill_training_records_for_invoice(
        targets, record.data["bill_month"], record.data["financial_year"]
      )
      next if records_by_date.empty?

      item_dates = item["timesheet_dates"].to_s.split(",").filter_map { |value| parse_module_date(value.strip) }.to_set
      matching_records = records_by_date.select { |date, _records| item_dates.empty? || item_dates.include?(date) }
      next if matching_records.empty?

      achievement = matching_records.values.flatten.uniq(&:id).sum { |training| training_form_achievement_count(training) }
      item["achievement_count"] = dashboard_quantity(achievement).to_s
      item["pending_count"] = dashboard_quantity([item["assigned_count"].to_f - achievement, 0].max).to_s
      item["live_training_achievement"] = true
    end
    farmers = items.flat_map do |item|
      details = item["farmer_details"]
      Array(details.is_a?(Hash) ? details.values : details).select { |farmer| farmer.is_a?(Hash) }
    end
    ids = farmers.map { |farmer| farmer["id"].to_s }.compact_blank.uniq
    local = training_farmers_by_id(ids.select { |id| id.match?(/\A\d+\z/) })
    unresolved = farmers.select do |farmer|
      !local.key?(farmer["id"].to_s) && (farmer["name"].blank? || farmer["name"].to_s.match?(/\A(?:Mapped )?Farmer #/i))
    end.map { |farmer| farmer["id"].to_s }.compact_blank.uniq
    external = {}
    if unresolved.any?
      target_ids = items.flat_map { |item| Array(item["target_mapping_ids"]) + [item["target_mapping_id"]] }.compact_blank.uniq
      village_ids = TargetMapping.where(id: target_ids).pluck(:village_id).compact_blank.uniq
      external = fetch_training_external_farmer_names(village_ids, unresolved)
    end
    farmers.each do |farmer|
      profile = local[farmer["id"].to_s]
      details = external[farmer["id"].to_s] || {}
      farmer["name"] = profile&.farmer_name.presence || details[:farmer_name].presence || farmer["farmer_name"].presence || farmer["name"].presence || "Name unavailable"
      %w[village_name father_name tracenet_no].each do |key|
        farmer[key] = profile&.public_send(key).presence || details[key.to_sym].presence || farmer[key]
      end
    end
    items
  end

  def jeevika_bill_summary(record)
    data = record&.data || {}
    items = jeevika_bill_detail_rows(record)
    amount = jeevika_jankar_bill_total_payment(record)
    deduction = data["deduction_amount"].presence || data["deduction"].presence
    payable = amount.to_f - deduction.to_f
    vrp = jeevika_bill_vrp(record)

    {
      to: first_present_data(data, "to", "to_name", "to_office").presence ||
            first_present_from_items(items, "to", "to_name", "to_office").presence ||
            vrp&.to_name.presence,
      fco: first_present_data(data, "fco", "fco_name").presence ||
             first_present_from_items(items, "fco", "fco_name").presence ||
             vrp&.fcoc.presence,
      projects: first_present_data(data, "projects", "project", "select_project").presence || first_present_from_items(items, "project", "projects"),
      activity_groups: items.filter_map { |item| item["main_activity"].presence }.uniq.join(", "),
      activity_names: items.filter_map { |item| item["activity"].presence }.uniq.join(", "),
      total_amount: amount,
      deduction_amount: deduction,
      total_payable: payable
    }
  end

  def jeevika_bill_block_name(record)
    vrp = jeevika_bill_vrp(record)
    return "-" unless vrp

    block_id = vrp.vrp_profile&.block_id
    if block_id.present?
      name = module_record_label_for_dashboard("block-master", block_id, "block_name")
      return name if name.present?
    end

    # Fallback: resolve from village-based location records
    village_ids = Array(vrp.village_ids).reject(&:blank?)
    village_records = active_records_for_location("village-master").select do |rec|
      village_ids.any? { |vid| rec.data["id"].to_s == vid.to_s || rec.data["village_id"].to_s == vid.to_s }
    end
    block_name = village_records.filter_map do |rec|
      rec.data["block_name"].presence || rec.data["cd_block_name"].presence
    end.first
    return block_name if block_name.present?

    # Fallback: check ICS master records for block info
    ics_ids = Array(vrp.ics_master_ids).reject(&:blank?)
    if ics_ids.any?
      ics_name = module_record_labels_for_dashboard("ics-master", ics_ids, "block_name").presence ||
        module_record_labels_for_dashboard("ics-master", ics_ids, "cd_block_name").presence
      return ics_name if ics_name.present?
    end

    # Fallback: check cluster_incharge user's block field
    cc_name = vrp.cluster_incharge.to_s.strip
    if cc_name.present?
      cc_user = User.all.find { |u| cluster_label_matches?(u.full_name, cc_name) || cluster_label_matches?(u.user_name, cc_name) }
      return cc_user.block.presence if cc_user&.respond_to?(:block) && cc_user.block.present?
    end

    "-"
  end

  def jeevika_jankar_bill_total_payment(record = nil)
    return format("%.2f", JEEVIKA_JANKAR_BILL_FIXED_TOTAL) if record.blank?

    record.data["grand_total"].presence || "0.00"
  end

  def bill_training_targets(ids)
    key = Array(ids).compact_blank.map(&:to_s).uniq.sort
    @bill_training_targets ||= {}
    @bill_training_targets[key] ||= TargetMapping.includes(:vrp).where(id: key).to_a
  end

  def jeevika_bill_training_uploads(item)
    ids = (Array(item["target_mapping_ids"]) + [item["target_mapping_id"]]).compact_blank.uniq
    return [] if ids.empty?

    dates = item["timesheet_dates"].to_s.split(",").filter_map { |date| parse_module_date(date.strip) }
    trainings = bill_training_targets(ids).flat_map do |target|
      matching_training_records_for_target(target, target_farmer_ids(target)).select do |training|
        date = parse_module_date(training_summary(training)[:training_date])
        dates.empty? || dates.include?(date)
      end
    end
    # The matched trainings come from the progress query, which leaves the
    # photo and register uploads out; read just those for these records.
    uploads_by_id = bill_training_upload_data(trainings.map(&:id))
    trainings.flat_map do |training|
      upload_data = uploads_by_id[training.id] || training.data
      BILL_TRAINING_UPLOAD_KEYS.flat_map { |key| module_upload_public_urls(upload_data[key]) }
    end.uniq
  end

  BILL_TRAINING_UPLOAD_KEYS = %w[training_register_upload training_photo_upload_with_geo_tag photo_front_view photo_back_view photo_close_up_view photo_long_shot].freeze

  # Upload fields of these training records, { id => data }, one query per
  # set of records not read yet in this request.
  def bill_training_upload_data(ids)
    @bill_training_upload_data ||= {}
    missing = ids.compact.uniq - @bill_training_upload_data.keys
    if missing.any?
      ModuleRecordReadQuery.projected_data_rows(ModuleMirror.read_scope("training-form").where(id: missing), BILL_TRAINING_UPLOAD_KEYS)
        .each { |id, data| @bill_training_upload_data[id] = data.is_a?(Hash) ? data : (JSON.parse(data.to_s) rescue {}) }
      missing.each { |id| @bill_training_upload_data[id] ||= nil }
    end
    @bill_training_upload_data.slice(*ids)
  end

  def jeevika_bill_other_activity_uploads(item)
    ids = (Array(item["target_mapping_ids"]) + [item["target_mapping_id"]]).compact_blank.map(&:to_s).uniq
    return [] if ids.empty?

    targets = TargetMapping.includes(:vrp).where(id: ids)
    @bill_other_activity_records ||= ModuleMirror.read_scope(OTHER_TARGET_MODULE_SLUGS).to_a
    @bill_other_activity_records.select do |record|
      next false if module_record_soft_deleted?(record) || record.data["record_state"].to_s.casecmp("Inactive").zero?

      data = record.data
      ids.include?(data["target_mapping_id"].to_s) || targets.any? do |target|
        values = [
          data["jeevika_jankar_id"].presence || data["jeevika_jankar_name"].presence || data["select_vrp"],
          data["month"], data["ics"], data["village"],
          data["training_topic"].presence || data["main_activity"],
          data["training_subject"].presence || data["sub_activity"]
        ].map { |value| normalize_dashboard_text(value) }
        values.none?(&:blank?) && other_target_record_matches_target?(target, *values)
      end
    # Attachment Upload holds the PDF/Excel paperwork and Field Photo the
    # photos; the bill shows the photos under Attachment and the rest as Files.
    end.flat_map { |record| module_upload_public_urls(record.data["attachment_upload"]) + module_upload_public_urls(record.data["field_photo"]) }.uniq
  end

  def jeevika_bill_attachment_rows(record)
    vrp = jeevika_bill_vrp(record)
    [
      ["VRP Photo", vrp&.photo],
      ["VRP Aadhaar Card", vrp&.aadhar_upload],
      ["VRP Bank Passbook", vrp&.bank_passbook_upload]
    ]
  end

  # The worksheet lists the work the JJ actually did, so every training session
  # submitted for the billed month gets its own line. The bill items it is
  # derived from are grouped per target, which collapsed a JJ's three sessions
  # into a single row whenever they shared the same farmers.
  def jeevika_bill_time_slot_rows(record)
    items = jeevika_bill_detail_rows(record)
    rows = items.flat_map { |item| jeevika_bill_item_worksheet_rows(record, item) }
    # Bill items that share a target each return that target's full set of daily
    # trainings, so the same day was printed once per item -- eight trainings
    # became sixty-four invoice lines. Identical lines are the same day's work.
    rows = rows.uniq

    # Nothing was achieved on that line, so it is not worth an invoice row.
    rows.reject { |row| jeevika_bill_worksheet_row_empty?(row) }
  end

  # The invoice worksheet lines one bill item contributes.
  def jeevika_bill_item_worksheet_rows(record, item)
    # Work the Jeevika Jankar saved on Other Target: one line per day worked
    # in the bill month (its Completion Date) with that day's achievement.
    daily = jeevika_bill_other_target_daily_rows(record, item)
    return daily if daily.any?

    if record.data["bill_month"].blank?
      jeevika_bill_time_slot_rows_for_item(item)
    elsif training_main_activity_type?(item["main_activity_type"].presence || "Training")
      jeevika_bill_saved_worksheet_rows(record, item)
    else
      jeevika_bill_time_slot_rows_for_item(item)
    end
  end

  # Every day worked on the bill, as the invoice worksheet lists them, for the
  # Working Period box of the bill details.
  def jeevika_bill_working_period(record)
    jeevika_bill_working_dates_text(jeevika_bill_time_slot_rows(record).map { |row| row[:working_date] })
  rescue StandardError => e
    Rails.logger.warn("Bill working period failed for #{record&.id}: #{e.class}: #{e.message}")
    "-"
  end

  # The day(s) this one bill line's work was done, for the Working Period
  # column. A training line is one session, so it shows that session's own
  # date; Other Target work shows the days its Completion Date was saved.
  def jeevika_bill_item_working_period(record, item)
    dates = jeevika_bill_item_training_dates(record, item)
    if dates.compact_blank.empty?
      dates = jeevika_bill_item_worksheet_rows(record, item)
        .reject { |row| jeevika_bill_worksheet_row_empty?(row) }
        .map { |row| row[:working_date] }
    end
    jeevika_bill_working_dates_text(dates)
  rescue StandardError => e
    Rails.logger.warn("Bill working period failed for #{record&.id}: #{e.class}: #{e.message}")
    "-"
  end

  # A training line's own session date(s): its saved dates, else the training
  # dates of its trained farmers. Empty for other work.
  def jeevika_bill_item_training_dates(record, item)
    return [] unless training_main_activity_type?(item["main_activity_type"].presence || "Training")

    dates = item["timesheet_dates"].to_s.split(",").map(&:strip)
    if dates.compact_blank.empty?
      farmers = item["farmer_details"]
      farmers = farmers.values if farmers.is_a?(Hash)
      dates = Array(farmers).select { |farmer| farmer.is_a?(Hash) && !farmer["status"].to_s.match?(/pending|rejected|returned/i) }
        .map { |farmer| farmer["training_date"] }
    end
    jeevika_bill_dates_in_month(record, dates)
  end

  # Working Period of a bill on the bill list, from the bill lines' own dates
  # and the Other Target entries preloaded for the whole list, so a long list
  # does not run the invoice worksheet for every bill.
  def jeevika_bill_list_working_period(record, other_target_entries_by_target)
    dates = jeevika_bill_detail_rows(record).flat_map do |item|
      own = jeevika_bill_item_training_dates(record, item)
      next own if own.compact_blank.any?

      ids = (Array(item["target_mapping_ids"]) + [item["target_mapping_id"]]).map { |id| id.to_s.strip }.compact_blank.uniq
      entries = ids.flat_map { |id| other_target_entries_by_target.fetch(id, []) }.uniq
      worked = jeevika_bill_other_target_entries_in_month(record, entries)
        .group_by { |entry| other_target_work_date(entry) }
        .select { |_date, day| day.sum { |entry| decimal_value(entry.data["achievement"]).to_f } != 0 }
        .keys
      next worked if worked.any?

      jeevika_bill_dates_in_month(record, item["timesheet_dates"].to_s.split(",").map(&:strip))
    end
    jeevika_bill_working_dates_text(dates)
  rescue StandardError => e
    Rails.logger.warn("Bill list working period failed for #{record&.id}: #{e.class}: #{e.message}")
    "-"
  end

  # Approved Other Target entries for every target the listed bills were made
  # for, read in one query and grouped by target.
  def jeevika_bill_list_other_target_entries(records)
    ids = Array(records).flat_map do |record|
      jeevika_bill_detail_rows(record).flat_map { |item| Array(item["target_mapping_ids"]) + [item["target_mapping_id"]] }
    end
    approved_other_target_records_for_targets(ids).group_by { |entry| entry.data["target_mapping_id"].to_s.strip }
  rescue StandardError => e
    Rails.logger.warn("Bill list Other Target preload failed: #{e.class}: #{e.message}")
    {}
  end

  # Keeps the dates inside the bill month, unless that would leave none.
  def jeevika_bill_dates_in_month(record, dates)
    month = month_number_value(record.data["bill_month"])
    return dates unless month

    in_month = dates.select { |date| parse_module_date(date.to_s.strip)&.month == month }
    in_month.presence || dates
  end

  # Unique display dates in date order, joined; "-" when there is none.
  def jeevika_bill_working_dates_text(dates)
    dates = dates.flat_map { |date| date.to_s.split(",") }.map(&:strip).reject { |date| date.blank? || date == "-" }
    dates = dates.map { |date| bill_display_date(date) }.uniq
    dates = dates.sort_by { |date| parse_module_date(date) || Date.new(1900, 1, 1) }
    dates.presence&.join(", ") || "-"
  end

  # The approved Other Target entries saved against this bill line's targets,
  # one row per Completion Date in the bill month, achievements of the same
  # day added together. Empty when the work was not saved on Other Target.
  def jeevika_bill_other_target_daily_rows(record, item)
    ids = Array(item["target_mapping_ids"]) + [item["target_mapping_id"]]
    entries = approved_other_target_records_for_targets(ids)
    return [] if entries.empty?

    base = { village: item["village"].presence || "-", activity: item["activity"].presence || "-", tci: item["main_activity"].presence || "-" }
    in_month = jeevika_bill_other_target_entries_in_month(record, entries)

    in_month.each_with_object(Hash.new(0.0)) do |entry, by_date|
      by_date[other_target_work_date(entry)] += decimal_value(entry.data["achievement"]).to_f
    end.sort.map do |date, achievement|
      base.merge(working_date: bill_display_date(date), number: dashboard_quantity(achievement))
    end
  end

  # The Other Target entries worked in the bill month, from one source list.
  def jeevika_bill_other_target_entries_in_month(record, entries)
    month = month_number_value(record.data["bill_month"])
    start_year = record.data["financial_year"].to_s[/\b\d{4}\b/]&.to_i
    year = start_year && month ? start_year + (month < 4 ? 1 : 0) : nil

    in_month = entries.select do |entry|
      date = other_target_work_date(entry)
      (!month || date.month == month) && (!year || date.year == year)
    end
    # The same work is sometimes saved on both Other Target and Other Target
    # with Farmer. Use one list per line so a day is not counted twice:
    # Other Target first, else Other Target with Farmer, else the others.
    source = OTHER_TARGET_DAILY_SOURCE_ORDER.find { |slug| in_month.any? { |entry| entry.module_slug == slug } }
    source ? in_month.select { |entry| entry.module_slug == source } : in_month
  end

  # Only drops a genuinely numeric zero; a dash or blank is left alone so a row
  # that simply has no count recorded still appears.
  def jeevika_bill_worksheet_row_empty?(row)
    value = row[:number].to_s.strip
    value.match?(/\A-?\d+(?:\.\d+)?\z/) && value.to_f.zero?
  end

  def jeevika_bill_saved_worksheet_rows(record, item)
    daily_records = jeevika_bill_training_records_for_invoice(
      bill_item_targets(item), record.data["bill_month"], record.data["financial_year"]
    )
    if daily_records.any?
      return daily_records.sort_by(&:first).map do |date, training_records|
        count = training_records.sum { |training| training_form_achievement_count(training) }
        {
          working_date: bill_display_date(date),
          village: item["village"].presence || "-",
          activity: item["activity"].presence || "-",
          tci: item["main_activity"].presence || "-",
          number: dashboard_quantity(count)
        }
      end
    end

    details = item["farmer_details"]
    details = details.values if details.is_a?(Hash)
    completed = Array(details).select { |farmer| farmer.is_a?(Hash) && !farmer["status"].to_s.match?(/\Apending\z/i) }
      .uniq { |farmer| farmer["id"].presence || farmer }
    achievement = completed.any? ? completed.size : dashboard_numeric(item["achievement_count"])
    base = { village: item["village"].presence || "-", activity: item["activity"].presence || "-", tci: item["main_activity"].presence || "-" }
    month = month_number_value(record.data["bill_month"])
    start_year = record.data["financial_year"].to_s[/\b\d{4}\b/]&.to_i
    year = start_year && month ? start_year + (month < 4 ? 1 : 0) : nil
    date_in_period = ->(date) { date && (!month || date.month == month) && (!year || date.year == year) }
    dated = completed.filter_map do |farmer|
      date = parse_module_date(farmer["training_date"])
      [date, farmer] if date_in_period.call(date)
    end.group_by(&:first)
    rows = dated.sort_by(&:first).map { |date, farmers| base.merge(working_date: bill_display_date(date), number: farmers.size) }
    remaining = achievement - rows.sum { |row| row[:number] }
    if remaining.positive? || rows.empty?
      dates = item["timesheet_dates"].to_s.split(",").filter_map { |value| parse_module_date(value.strip) }.select(&date_in_period).uniq
      attendance_dates = jeevika_bill_training_attendance_by_date(item).keys
        .filter_map { |value| parse_module_date(value) }
        .select(&date_in_period)
      # One date: the day this work was completed in the bill month, not a
      # list of every day it touched.
      completed_on = (dates + attendance_dates).max
      rows << base.merge(working_date: completed_on ? bill_display_date(completed_on) : "-", number: dashboard_quantity(remaining))
    end
    rows
  end

  def jeevika_bill_training_session_rows(record)
    jeevika_bill_month_training_records(record).map do |training|
      summary = training_summary(training)
      data = training.data
      farmer_count = training_record_selected_farmer_ids(training).size
      farmer_count = dashboard_numeric(data["farmer_count"]).to_i if farmer_count.zero?

      {
        working_date: bill_display_date(summary[:training_date]),
        village: (data["gram_name"].presence || data["village_name"].presence || data["training_location"].presence || "-"),
        activity: summary[:training_subject].presence || "-",
        tci: summary[:training_topic].presence || "-",
        number: farmer_count.to_s
      }
    end
  end

  # Training forms the billed JJ submitted inside the invoice month.
  def jeevika_bill_month_training_records(record)
    return [] unless model_ready?(:ModuleEntry)

    vrp = jeevika_bill_vrp(record)
    return [] unless vrp

    month_number = month_number_value(
      record.data["bill_month"].presence ||
        record.data["invoice_month"].presence ||
        record.data["select_bill_month"]
    )

    ModuleMirror.read_scope("training-form")
      .select { |training| active_module_record?(training) && training_record_vrp_scope_matches?(training, vrp) }
      .filter_map do |training|
        summary = training_summary(training)
        date = parse_module_date(summary[:training_date])
        next unless date

        # Trust the month the JJ picked on the form; fall back to the date it
        # happened on, which is what `summary[:month]` already derives.
        if month_number.present?
          next if (month_number_value(summary[:month]) || date.month) != month_number
        end

        [date, training]
      end
      .sort_by { |date, training| [date, training.id] }
      .map(&:last)
  end

  def bill_item_targets(item)
    target_ids = (Array(item["target_mapping_ids"]) + [item["target_mapping_id"]]).map(&:to_s).reject(&:blank?).uniq
    return [] if target_ids.blank? || !model_ready?(:TargetMapping)

    TargetMapping.includes(:vrp).where(id: target_ids).to_a
  end

  def training_form_achievement_count(training)
    training_record_selected_farmer_ids(training).size.to_f
  end

  def jeevika_bill_training_records_by_date(targets, month_name, use_selected_month: false)
    targets = Array(targets).compact
    return {} if targets.blank?

    month_number = month_number_value(month_name)
    dashboard_training_form_records_for_month(month_name).each_with_object({}) do |training, grouped|
      next unless targets.any? { |target| training_record_matches_dashboard_target?(training, target, []) }

      date = parse_module_date(training_summary(training)[:training_date])
      # Bill Process follows the selected form month, just like the dashboard.
      # Invoice date/year filtering remains separate from achievement counting.
      next unless use_selected_month || (date && (!month_number || date.month == month_number))

      (grouped[date] ||= []) << training
    end
  end

  def jeevika_bill_training_records_for_invoice(targets, month_name, financial_year)
    records_by_date = jeevika_bill_training_records_by_date(targets, month_name)
    month_number = month_number_value(month_name)
    start_year = financial_year.to_s[/\b\d{4}\b/]&.to_i
    year = start_year && month_number ? start_year + (month_number < 4 ? 1 : 0) : nil
    records_by_date.select do |date, _records|
      (!month_number || date.month == month_number) && (!year || date.year == year)
    end
  end

  def jeevika_bill_time_slot_rows_for_item(item)
    achievement = dashboard_numeric(item["achievement_count"])
    farmers = Array(item["farmer_details"]).select do |farmer|
      farmer["training_date"].present? && !farmer["status"].to_s.match?(/pending|rejected|returned/i)
    end.uniq { |farmer| farmer["id"].presence || farmer }
    dates = item["timesheet_dates"].to_s.split(",").map(&:strip).reject(&:blank?)
    dates = farmers.map { |farmer| farmer["training_date"] }.uniq if dates.empty?
    dates = dates.map { |date| bill_display_date(date) }.uniq
    base = {
      village: item["village"].presence || "-",
      activity: item["activity"].presence || "-",
      tci: item["main_activity"].presence || "-"
    }
    attendance = jeevika_bill_training_attendance_by_date(item)
    if attendance.any?
      return attendance.sort_by { |date, _ids| date }.map do |date, ids|
        base.merge(working_date: bill_display_date(date), number: ids.size)
      end
    end
    # One row per training date, counting the farmers actually trained that day.
    # This used to also require farmers.size == achievement, so a JJ who ran
    # three sessions had all three collapsed onto a single invoice line.
    if farmers.any?
      return farmers
        .group_by { |farmer| farmer["training_date"] }
        .sort_by { |date, _attendees| parse_module_date(date) || Date.new(1900, 1, 1) }
        .map { |date, attendees| base.merge(working_date: bill_display_date(date), number: attendees.size) }
    end

    # Other Target work is one line: the achievement the bill was made for and
    # the day the work was completed -- the last Completion Date the Jeevika
    # Jankar saved for it. Bills made before this kept the approval date in
    # timesheet_dates, so the date is read from the source records.
    unless training_main_activity_type?(item["main_activity_type"].presence || "Training")
      records = approved_other_target_records_for_targets(Array(item["target_mapping_ids"]) + [item["target_mapping_id"]])
      completed_on = records.map { |record| other_target_work_date(record) }.max
      return [base.merge(working_date: bill_display_date(completed_on), number: dashboard_quantity(achievement))] if completed_on
    end

    # Legacy items store no per-farmer dates, so there is nothing to split on.
    [base.merge(working_date: dates.presence&.join(", ") || "-", number: dashboard_quantity(achievement))]
  end

  def jeevika_bill_training_attendance_by_date(item)
    return {} unless training_main_activity_type?(item["main_activity_type"].presence || "Training")

    ids = Array(item["target_mapping_ids"]) + [item["target_mapping_id"]]
    targets = TargetMapping.includes(:vrp).where(id: ids.compact_blank.uniq)
    saved_dates = item["timesheet_dates"].to_s.split(",").filter_map { |date| parse_module_date(date.strip) }
    saved_farmer_ids = Array(item["farmer_details"]).filter_map { |farmer| farmer["id"].presence&.to_s }.uniq
    attendance = Hash.new { |hash, date| hash[date] = [] }
    targets.each do |target|
      farmer_ids = saved_farmer_ids.presence || target_farmer_ids(target)
      matching_training_records_for_target(target, farmer_ids).each do |training|
        date = parse_module_date(training_summary(training)[:training_date])
        next unless date && (saved_dates.empty? || saved_dates.include?(date))

        selected = training_record_selected_farmer_ids(training) & farmer_ids
        attendance[date.to_s] |= selected if selected.any?
      end
    end
    attendance
  end

  def jeevika_bill_description_rows(record)
    jeevika_bill_detail_rows(record)
      .group_by { |item| item["main_activity"].presence || item["activity"].presence || "Activity" }
      .map.with_index do |(description, rows), index|
        {
          index: index + 1,
          description: description,
          rate: rows.find { |item| item["rate"].present? }&.[]("rate").presence || "0.00",
          number: dashboard_quantity(rows.sum { |item| item["achievement_count"].to_f }),
          total: rows.sum { |item| item["amount"].to_f }
        }
      end
  end

  def jeevika_bill_bank_rows(record)
    vrp = jeevika_bill_vrp(record)
    return [] unless vrp

    [
      {
        bank_name: vrp.bank_name.presence || (vrp.vrp_bank_master&.name).presence || "-",
        account_number: vrp.account_no.presence || "-",
        ifsc_code: vrp.ifsc_code.presence || "-",
        address: vrp.address.presence || vrp.branch.presence || "-"
      }
    ]
  end

  def jeevika_bill_prepared_by(record)
    all_history = jeevika_bill_approval_history(record)
    sent_history = all_history.find { |h| h.data["action"].to_s == "Sent for Approval" }
    first_history = all_history.first
    prepared_at = first_history&.data&.[]("action_at").presence ||
      sent_history&.data&.[]("action_at").presence || record.created_at
    # These two labels precede every identity fallback below. Resolve them
    # first so a populated CC/creator name does not load unused user records.
    cc_name = jeevika_bill_cc_name(record)
    primary_name = [cc_name, record.data["created_by_name"]]
      .map { |value| value.to_s.strip }
      .find { |value| value.present? && !value.match?(/\A(?:-|null|nil)\z/i) }
    return { name: primary_name, at: bill_display_datetime(prepared_at) } if primary_name

    vrp_name = jeevika_jankar_display_name(record.data["select_vrp_name"].presence || jeevika_jankar_vrp_label(record.data["select_vrp"])).presence
    vrp_record_name = jeevika_bill_vrp(record)&.name.presence
    creator = bill_creator_user(record.data) unless record.data["created_by_record_type"] == "ModuleRecord"
    creator_record = bill_creator_module_record(record.data) unless creator
    # Once a Jeevika Jankar is mapped to a cluster incharge, that cluster
    # incharge owns the bill and sends it for approval, so the invoice carries
    # their name. It reads live from the Jeevika Jankar, so remapping takes
    # effect at once. Whoever keyed the bill in stays as the fallback.
    prepared_name = [cc_name,
      record.data["created_by_name"], creator&.full_name,
      creator_record&.data&.[]("name"), creator_record&.data&.[]("full_name"),
      vrp_record_name, vrp_name, sent_history&.data&.[]("action_by"),
      record.data["created_by_username"], creator&.user_name, creator_record&.data&.[]("user_name")
    ].map { |value| value.to_s.strip }.reject { |value| value.blank? || value.match?(/\A(?:-|null|nil)\z/i) }.first || "-"
    {
      name: prepared_name,
      at: bill_display_datetime(prepared_at)
    }
  end

  def jeevika_bill_approved_by_rows(record)
    approved_history = jeevika_bill_approval_history(record)
      .select { |history| history.data["action"].to_s == "Approved" }
    approved_history.map do |history|
      raw_label = history.data["approval_level"].presence || "Approval"
      approval_label = if raw_label.to_s.downcase.match?(/fourth|4th|financial/)
        "Financial Approver"
      else
        raw_label
      end
      [
        approval_label,
        history.data["approver"].presence || history.data["action_by"].presence || "-",
        bill_display_datetime(history.data["action_at"]),
        history.data["action_by"].presence
      ]
    end
  end

  def jeevika_bill_status_label(record)
    status = record.data["status"].presence || "Submitted (Not sent for approval)"
    status = status.sub(/\APending at\s+(.+)\z/i) { "Pending at #{approval_user_display_label(Regexp.last_match(1))}" }
    return "Final Approved" if jeevika_bill_final_approval_recorded?(record)
    return status if status.to_s.downcase.match?(/rejected|returned/)

    history_actions = jeevika_bill_current_approval_history(record).map { |history| history.data["action"].to_s }
    approval_started = status.to_s.downcase.include?("pending") ||
      history_actions.any? { |action| ["Sent for Approval", "Approved"].include?(action) }

    if approval_started && history_actions.exclude?("Rejected")
      steps = jeevika_bill_approval_steps(record)
      return status if steps.blank?

      step = jeevika_bill_current_approval_step(record)
      return "Pending at #{approval_user_display_label(step.data["approver_approved_by"])}" if step
      return "Final Approved"
    end

    status
  end

  def jeevika_bill_status_class(record)
    status = jeevika_bill_status_label(record).downcase
    return "approved" if status.include?("final approved")
    return "returned" if status.include?("returned")
    return "rejected" if status.include?("rejected")
    return "pending" if status.include?("pending")

    "submitted"
  end

  def bill_approval_remarks_text(history)
    Array(history)
      .reject { |record| record.data["remarks"].to_s.strip.blank? }
      .map do |record|
        [
          record.data["approval_level"].presence || "Approval",
          record.data["action"].presence,
          record.data["action_by"].presence || record.data["approver"].presence,
          record.data["remarks"].presence
        ].compact.join(" - ")
      end
      .join(" | ")
      .presence || "-"
  end

  def jeevika_bill_approval_steps(record)
    return [] unless model_ready?(:ModuleEntry)

    @jeevika_bill_approval_steps_cache ||= {}
    cache_key = record.id
    return @jeevika_bill_approval_steps_cache[cache_key] if @jeevika_bill_approval_steps_cache.key?(cache_key)

    steps = jeevika_bill_approval_master_steps

    # A bill list is mostly bills sharing a cluster incharge or a creator, so
    # the same identity set was being scanned against every channel once per
    # bill - O(bills x channels) on a screen that renders hundreds of rows.
    # The scan depends only on those identities, so the answer is kept against
    # them. Two bills with equal identities cannot disagree about which
    # channels match, and the per-bill cache above still answers first.
    identities = jeevika_bill_approval_identities(record)
    @jeevika_bill_matching_channel_keys_cache ||= {}
    matching_channel_keys = @jeevika_bill_matching_channel_keys_cache[identities] ||= steps
      .select { |step| jeevika_bill_approval_step_matches_identities?(step, identities) }
      .map { |step| approval_channel_key(step) }
      .uniq

    @jeevika_bill_ordered_channels ||= steps.group_by { |step| approval_channel_key(step) }
      .transform_values { |records| ordered_approval_channel_steps(records) }
    # Visit only matched channels rather than scanning the whole catalogue for
    # each bill. Keep original catalogue order, including when a later step was
    # the first matching step: max_by retains the first channel on a tie.
    @jeevika_bill_channel_order ||= @jeevika_bill_ordered_channels.keys.each_with_index.to_h
    matching_channels = matching_channel_keys
      .sort_by { |key| @jeevika_bill_channel_order.fetch(key) }
      .map { |key| @jeevika_bill_ordered_channels.fetch(key) }.reject(&:blank?)

    @jeevika_bill_approval_steps_cache[cache_key] = matching_channels.max_by { |records| approval_channel_priority(records) } || []
  end

  def jeevika_bill_approval_master_steps
    @jeevika_bill_approval_master_steps ||= ModuleMirror.read_scope("approval-master")
      .order(created_at: :asc)
      .select { |step| active_module_record?(step) }
      .select { |step| ["Jeevika Jankar Bill", "VRP Bill"].any? { |name| dashboard_value_matches?(step.data["module_name"], name) } }
      .sort_by { |step| [approval_sequence_from_level(step.data["approval_level"]), step.created_at&.to_i || 0, step.id || 0] }
  end

  def ordered_approval_channel_steps(records)
    records
      .group_by { |step| approval_sequence_from_level(step.data["approval_level"]) }
      .values
      .map { |grouped_records| grouped_records.max_by { |step| approval_record_priority(step) } }
      .sort_by { |step| approval_sequence_from_level(step.data["approval_level"]) }
  end

  def approval_channel_key(step)
    [
      step.data["module_name"],
      step.data["stakeholder_name"],
      step.data["user_name"]
    ].map { |value| normalize_dashboard_text(value) }
  end

  def approval_channel_priority(records)
    first_record = records.first
    [
      approval_channel_specificity(first_record),
      records.size,
      records.filter_map(&:updated_at).map(&:to_i).max || 0,
      records.filter_map(&:id).max || 0
    ]
  end

  def approval_channel_specificity(record)
    [
      record&.data&.[]("user_name"),
      approval_record_office(record),
      record&.data&.[]("office_category")
    ].count(&:present?)
  end

  def jeevika_bill_approval_step_matches_bill?(step, record)
    jeevika_bill_approval_step_matches_identities?(step, jeevika_bill_approval_identities(record))
  end

  # Whether a channel claims a bill is decided by the bill's approval
  # identities and nothing else about it. That used to be true only by
  # inspection, which made it unsafe to reuse an answer between two bills.
  # Taking the identities as the argument states the rule in the signature, so
  # the shared lookup in jeevika_bill_approval_steps is reusing a result keyed
  # on everything the decision actually depends on.
  def jeevika_bill_approval_step_matches_identities?(step, identities)
    return false if identities.blank?

    identities.any? do |identity|
      dashboard_value_matches?(step.data["stakeholder_name"], identity[:stakeholder]) &&
        approval_identity_filters_match?(step, identity)
    end
  end

  def jeevika_bill_approval_identities(record)
    @jeevika_bill_approval_identities_cache ||= {}
    cache_key = record.id
    return @jeevika_bill_approval_identities_cache[cache_key] if @jeevika_bill_approval_identities_cache.key?(cache_key)

    # Bills belong to the current mapped cluster incharge, who may differ
    # from both the registration creator and the person who entered the bill.
    identities = jeevika_bill_cluster_incharge_identities(record)
    if identities.blank?
      vrp = jeevika_bill_vrp(record)
      identities.concat(vrp_creator_identities_for_dashboard(vrp)) if vrp
      identities << current_bill_creator_identity(record)
    end
    @jeevika_bill_approval_identities_cache[cache_key] = identities.compact.uniq
  end

  def jeevika_bill_cluster_incharge_identities(record)
    label = jeevika_bill_cc_name(record)
    return [] if label == "-"

    @jeevika_bill_cluster_identities ||= {}
    @jeevika_bill_cluster_identities[label] ||= begin
      labels = [label, label.sub(/\s*\([^)]*\)\s*\z/, "").strip]
      users = dashboard_user_ids_for_labels(labels).filter_map { |id| cached_user_find_by(id: id) }
      legacy_records = dashboard_legacy_user_ids_for_labels(labels).filter_map { |id| cached_module_record_find_by_id(id) }
      (users.map { |user| user_dashboard_identity(user) } +
        legacy_records.map { |user| record_dashboard_identity(user) }).uniq
    end
  end

  def current_bill_creator_identity(record)
    data = record.data
    return if data["created_by_id"].blank? && data["created_by_username"].blank? && data["created_by_name"].blank?

    user = bill_creator_user(data)
    return user_dashboard_identity(user) if user

    legacy_record = bill_creator_module_record(data)
    return record_dashboard_identity(legacy_record) if legacy_record

    {
      role: nil,
      stakeholder: nil,
      stakeholder_role: nil,
      user_management_role: nil,
      person_type: nil,
      office: nil,
      office_category: nil,
      user_name: data["created_by_username"],
      user_names: [data["created_by_username"], data["created_by_name"]]
    }
  end

  def bill_creator_user(data)
    return unless model_ready?(:User)

    cached_user_find_by(id: data["created_by_id"]) ||
      cached_user_find_by(user_name: data["created_by_username"]) ||
      cached_user_find_by(email: data["created_by_email"])
  end

  def bill_creator_module_record(data)
    return unless model_ready?(:ModuleEntry)

    (data["created_by_id"].present? && new_user_module_records.find { |record| record.id.to_s == data["created_by_id"].to_s }) ||
      new_user_module_records.detect do |record|
        (data["created_by_username"].present? && record.data["user_name"].to_s == data["created_by_username"].to_s) ||
          (data["created_by_email"].present? && record.data["email"].to_s.casecmp(data["created_by_email"].to_s).zero?)
      end
  end

  def jeevika_bill_approval_history(record)
    return [] unless model_ready?(:ModuleEntry)

    if @jeevika_payment_history_by_bill_id&.key?(record.id.to_s)
      return @jeevika_payment_history_by_bill_id[record.id.to_s]
    end
    jeevika_bill_approval_history_by_bill_id[record.id.to_s] || []
  end

  def jeevika_bill_approval_history_by_bill_id
    @jeevika_bill_approval_history_by_bill_id ||= begin
      scope = ModuleMirror.read_scope("jeevika-jankar-bill-approval-history")
      .order(created_at: :asc, id: :asc)
      if defined?(@jeevika_bill_visible_record_ids)
        bill_ids = Array(@jeevika_bill_visible_record_ids).map(&:to_s).reject(&:blank?)
        scope = bill_ids.empty? ? scope.none : scope.where("data::jsonb ->> 'bill_id' IN (?)", bill_ids)
      elsif defined?(@jeevika_bill_history_record_ids)
        # List screens narrow this to the rows they are about to render. The
        # member actions work on exactly one bill and say so the same way, so
        # approving a single bill no longer reads the whole history table to
        # answer about one row. What survives is identical either way: this
        # hash is only ever read back as [record.id.to_s], and the record being
        # asked about is always inside the scope that was announced.
        bill_ids = Array(@jeevika_bill_history_record_ids).map(&:to_s).reject(&:blank?)
        scope = bill_ids.empty? ? scope.none : scope.where("data::jsonb ->> 'bill_id' IN (?)", bill_ids)
      end
      scope.group_by { |history| history.data["bill_id"].to_s }
    end
  end

  def jeevika_bill_current_approval_history(record)
    history = jeevika_bill_approval_history(record)
    # A successful edit after a submission explicitly returns the bill to the
    # draft state. Use that event as a hard boundary so actions from the old
    # approval run cannot make the new run appear partially approved.
    boundary_index = history.rindex do |entry|
      ["Sent for Approval", "Bill Edited"].include?(entry.data["action"].to_s)
    end
    boundary_index ? history.drop(boundary_index + 1) : history
  end

  def jeevika_bill_step_history(record, step)
    sequence = approval_sequence_from_level(step.data["approval_level"])
    approver = step.data["approver_approved_by"]
    jeevika_bill_current_approval_history(record).reverse.find do |history|
      next false unless ["Approved", "Rejected", "Returned"].include?(history.data["action"].to_s)

      (history.data["approval_level"].present? && approval_sequence_from_level(history.data["approval_level"]) == sequence) ||
        dashboard_user_label_matches?(history.data["approver"], [approver])
    end
  end

  # The final approver's approval is the terminal event for a bill. Older
  # records can have gaps in earlier approver history (for example after an
  # approval-channel edit); do not let those gaps reopen a completed bill.
  def jeevika_bill_final_approval_recorded?(record)
    return true if record.data["status"].to_s.strip.casecmp("Final Approved").zero?

    final_step = jeevika_bill_approval_steps(record).last
    return false unless final_step

    jeevika_bill_step_history(record, final_step)&.data&.[]("action").to_s == "Approved"
  end

  def reset_jeevika_bill_approval_for_edit(record, next_data)
    # Approved bills are closed business records. Editing their descriptive or
    # accounting data must not reopen the approval workflow.
    if jeevika_bill_status_label(record).to_s.strip.casecmp("Final Approved").zero?
      return next_data.merge("status" => "Final Approved", "approval_current_sequence" => "")
    end

    history = jeevika_bill_approval_history(record)
    approval_started = history.any? { |entry| ["Sent for Approval", "Approved", "Rejected", "Returned"].include?(entry.data["action"].to_s) } ||
      record.data["status"].to_s.match?(/\Apending at\b/i)
    return next_data unless approval_started

    ModuleEntry.create!(
      module_slug: "jeevika-jankar-bill-approval-history",
      data: {
        "bill_id" => record.id.to_s,
        "action" => "Bill Edited",
        "approval_level" => "",
        "approver" => "",
        "remarks" => "Bill edited; previous approval run closed.",
        "action_by" => current_app_user&.dig("name").presence || current_app_user&.dig("username").to_s,
        "action_at" => Time.current.iso8601
      }
    )

    next_data.merge(
      "status" => "Submitted (Not sent for approval)",
      "approval_current_sequence" => ""
    )
  end

  def jeevika_bill_current_approval_step(record)
    @jeevika_bill_current_approval_step_cache ||= {}
    cache_key = record.id
    return @jeevika_bill_current_approval_step_cache[cache_key] if @jeevika_bill_current_approval_step_cache.key?(cache_key)

    steps = jeevika_bill_approval_steps(record)
    @jeevika_bill_current_approval_step_cache[cache_key] = steps.find do |step|
      !jeevika_bill_approval_step_closed?(record, step)
    end
  end

  def jeevika_bill_approval_step_closed?(record, step)
    step_sequence = approval_sequence_from_level(step.data["approval_level"])
    step_approver = step.data["approver_approved_by"]

    jeevika_bill_current_approval_history(record).any? do |history|
      next false unless ["Approved", "Rejected", "Returned"].include?(history.data["action"].to_s)

      (history.data["approval_level"].present? && approval_sequence_from_level(history.data["approval_level"]) == step_sequence) ||
        dashboard_user_label_matches?(history.data["approver"], [step_approver])
    end
  end

  def jeevika_bill_approved_sequences(record)
    jeevika_bill_current_approval_history(record)
      .select { |history| history.data["action"].to_s == "Approved" }
      .map { |history| approval_sequence_from_level(history.data["approval_level"]) }
      .uniq
  end

  def jeevika_bill_current_approver?(record)
    step = jeevika_bill_current_approval_step(record)
    return false unless step

    current_labels = [
      current_app_user&.dig("username"),
      current_app_user&.dig("user_name"),
      current_app_user&.dig("name")
    ].compact_blank
    dashboard_user_label_matches?(step.data["approver_approved_by"], current_labels)
  end

  def update_bill_approval(action)
    load_module!
    record = ModuleEntry.find(params[:id])
    # Everything below reads approval history for this one bill and nothing
    # else, so the history load is told that up front. Without it the lookup
    # falls back to reading every approval-history row ever written.
    @jeevika_bill_history_record_ids = [record.id.to_s]
    redirect_to module_path("jeevika-jankar-bill-list"), alert: "You are not allowed to update this bill." and return unless jeevika_jankar_bill_record_visible?(record)
    step = jeevika_bill_current_approval_step(record)
    redirect_to module_path("jeevika-jankar-bill-list", view_id: record.id), alert: "Approval channel not found." and return unless step
    redirect_to module_path("jeevika-jankar-bill-list", view_id: record.id), alert: "This bill is not pending for your approval." and return unless jeevika_bill_current_approver?(record)
    redirect_to module_path("jeevika-jankar-bill-list", view_id: record.id), alert: "Please enter remarks." and return if params[:remarks].to_s.strip.blank?
    if action == "Approved" && (lock_message = jeevika_bill_approval_lock_message(record, step))
      respond_to do |format|
        format.html { redirect_to module_path("jeevika-jankar-bill-list", view_id: record.id), alert: lock_message }
        format.json { render json: { ok: false, message: lock_message } }
      end
      return
    end

    if ["Rejected", "Returned"].include?(action)
      create_bill_approval_history(record, action, step)
      update_bill_status!(record, action, current_sequence: approval_sequence_from_level(step.data["approval_level"]))
      respond_bill_approval_success(record, "Bill #{action.downcase}.")
      return
    end

    create_bill_approval_history(record, action, step)
    next_step = jeevika_bill_approval_steps(record).find { |candidate| approval_sequence_from_level(candidate.data["approval_level"]) > approval_sequence_from_level(step.data["approval_level"]) }

    if next_step
      update_bill_status!(record, "Pending at #{next_step.data["approver_approved_by"]}", current_sequence: approval_sequence_from_level(next_step.data["approval_level"]))
    else
      update_bill_status!(record, "Final Approved", current_sequence: approval_sequence_from_level(step.data["approval_level"]))
    end

    respond_bill_approval_success(record, "Bill approved.")
  end

  def respond_bill_approval_success(record, message)
    respond_to do |format|
      format.html { redirect_to module_path("jeevika-jankar-bill-list", view_id: record.id), notice: message }
      format.json do
        render json: {
          ok: true,
          message: message,
          status: jeevika_bill_status_label(record),
          status_class: jeevika_bill_status_class(record)
        }
      end
    end
  end

  def update_bill_status!(record, status, current_sequence:)
    record.update!(data: record.data.merge("status" => status, "approval_current_sequence" => current_sequence.to_s))
  end

  def create_bill_approval_history(record, action, step)
    ModuleEntry.create!(
      module_slug: "jeevika-jankar-bill-approval-history",
      data: {
        "bill_id" => record.id.to_s,
        "action" => action,
        "approval_level" => step.data["approval_level"],
        "approver" => step.data["approver_approved_by"],
        "remarks" => params[:remarks].to_s,
        "action_by" => current_app_user&.dig("name").presence || current_app_user&.dig("username").to_s,
        "action_at" => Time.current.iso8601
      }
    )
    @jeevika_bill_approval_history_by_bill_id = nil
    @jeevika_payment_history_by_bill_id = nil
    @jeevika_bill_current_approval_step_cache&.delete(record.id)
  end

  def approved_vrp_id_options
    return [] unless model_ready?(:Vrp)

    scope = Vrp.where(status: 55)
    scope = scope.where(id: current_vrp_record.id) if vrp_login_user? && current_vrp_record.present?

    if module_mapped_vrp_scope_active?
      visible_ids = module_cluster_visible_vrp_ids
      scope = scope.where(id: visible_ids) if visible_ids.any?
    end

    vrps = scope.select(:id, :name, :user_name).order(:name).to_a

    vrps.map do |vrp|
      label = vrp.name.presence || vrp.user_name.presence
      [label.presence || "VRP ##{vrp.id}", vrp.id.to_s]
    end
  end

  # "vrp_id|month" keys for every JJ that has achieved something against a
  # target that month -- even one farmer out of a hundred counts. A JJ whose
  # targets are all still fully pending has nothing to bill, so the bill form's
  # JJ dropdown leaves them out for that month.
  #
  # Built from the bill's own totals so the dropdown and the bill it opens can
  # never disagree about whether there is anything to bill.
  def jeevika_jankar_achievement_keys
    return [] unless model_ready?(:TargetMapping)

    # Walking every target is expensive enough to dominate the bill page, so the
    # answer is cached per viewer -- the rows it is built from are already scoped
    # to who is looking. The newest target/activity timestamp is part of the key,
    # so a freshly submitted activity shows up on the next load rather than
    # waiting for a TTL to lapse.
    stamp = [
      TargetMapping.maximum(:updated_at),
      (ModuleMirror.read_scope(TARGET_RECORD_MODULE_SLUGS).maximum(:updated_at) if model_ready?(:ModuleEntry))
    ].compact.max

    cache_key = ["jj-achievement-keys", current_app_user&.dig("record_type"), current_app_user&.dig("id"), stamp.to_i]
    DashboardCacheFill.synchronize(cache_key) do
      # This key includes the latest target/activity write. A local hit is
      # therefore safe and avoids one more Solid Cache database request on the
      # bill form's JJ dropdown.
      dashboard_read_cache.fetch(cache_key, expires_in: 1.hour) do
        jeevika_jankar_bill_rows(totals_only: true).filter_map do |row|
          next unless dashboard_numeric(row[:achievement_count]).positive?

          vrp_id = row[:vrp_id].to_s.strip
          month = row[:month_name].to_s.strip.downcase
          next if vrp_id.blank? || month.blank?

          "#{vrp_id}|#{month}"
        end.uniq
      end
    end
  end

  def module_cluster_incharge_login?
    return false if admin_dashboard_user? || vrp_login_user?

    current_role = [
      current_app_user&.dig("role"),
      current_app_user&.dig("role_name")
    ].compact_blank.join(" ")
    return true if current_role.downcase.include?("cluster")

    hierarchy_cluster_incharge_labels.any? do |mapped_label|
      current_cluster_incharge_labels.any? { |current_label| cluster_label_matches?(mapped_label, current_label) }
    end
  end

  def module_cluster_vrp_visible?(vrp)
    labels = current_cluster_incharge_labels.compact_blank.uniq
    return false if labels.blank?

    labels.any? { |label| cluster_label_matches?(label, vrp.cluster_incharge) }
  end

  def module_mapped_vrp_scope_active?
    return false if vrp_login_user?

    module_cluster_incharge_login? || module_cluster_visible_vrps.any?
  end

  def module_cluster_visible_vrp_ids
    module_cluster_visible_vrps.map(&:id)
  end

  def module_cluster_visible_vrps
    return [] unless model_ready?(:Vrp)
    return @module_cluster_visible_vrps if defined?(@module_cluster_visible_vrps)

    transferred_vrps = jeevika_jankar_transferred_vrps
    if current_cluster_incharge_labels.blank?
      return @module_cluster_visible_vrps = transferred_vrps
    end

    # Preserve the existing fuzzy, typo-tolerant label matcher while avoiding
    # loading every full VRP row just to inspect cluster_incharge. In practice
    # the distinct label catalogue is far smaller than the JJ table.
    matched_cluster_labels = module_matching_cluster_labels
    directly_mapped_vrps = matched_cluster_labels.any? ?
      Vrp.where(cluster_incharge: matched_cluster_labels).order(:name, :id).to_a : []

    hierarchy_mapped_vrps = module_cluster_incharge_login? ? dashboard_hierarchy_vrps : []

    # An empty cluster mapping stays empty. Falling back to "every VRP that has
    # a target mapping" showed one cluster incharge the whole organisation.
    # Transferred Jeevika Jankars are added on top -- a transfer only ever grants
    # access, it never takes any away.
    visible_vrps = directly_mapped_vrps + hierarchy_mapped_vrps + transferred_vrps

    @module_cluster_visible_vrps = visible_vrps.compact.uniq(&:id).sort_by do |vrp|
      [vrp.name.to_s, vrp.id]
    end
  end

  def module_matching_cluster_labels(labels = current_cluster_incharge_labels)
    labels = Array(labels).compact_blank.uniq
    return [] if labels.blank?

    @module_matching_cluster_labels_by_input ||= {}
    cache_key = labels.map { |label| normalize_dashboard_user_label(label) }.sort
    return @module_matching_cluster_labels_by_input[cache_key] if @module_matching_cluster_labels_by_input.key?(cache_key)

    @module_matching_cluster_labels_by_input[cache_key] = Vrp.where.not(cluster_incharge: [nil, ""])
      .distinct
      .pluck(:cluster_incharge)
      .select { |cluster_label| labels.any? { |label| cluster_label_matches?(label, cluster_label) } }
  end

  def module_directly_mapped_cluster_vrp_ids
    labels = module_matching_cluster_labels
    labels.any? ? Vrp.where(cluster_incharge: labels).pluck(:id) : []
  end

  # Jeevika Jankars handed to the signed-in user through the transfer form, for
  # the screen they are currently on.
  def jeevika_jankar_transferred_vrps
    return @jeevika_jankar_transferred_vrps if defined?(@jeevika_jankar_transferred_vrps)
    return @jeevika_jankar_transferred_vrps = [] unless model_ready?(:ModuleEntry) && model_ready?(:Vrp)
    return @jeevika_jankar_transferred_vrps = [] if vrp_login_user?

    labels = current_cluster_incharge_labels.map { |label| normalize_approver_label(label) }.compact_blank
    return @jeevika_jankar_transferred_vrps = [] if labels.blank?

    menu = current_sidebar_menu_title
    ids = ModuleMirror.relation_for("jeevika-jankar-transfer")
      .select { |record| active_module_record?(record) }
      .select { |record| labels.include?(normalize_approver_label(record.data["user_name"])) }
      .select { |record| menu.blank? || record.data["sidebar_menu"].to_s.strip.casecmp(menu).zero? }
      .flat_map { |record| Array(record.data["jeevika_jankar_names"]) }
      .filter_map { |label| label.to_s[/-\s*(\d+)\s*\z/, 1] }
      .uniq

    @jeevika_jankar_transferred_vrps = ids.any? ? Vrp.where(id: ids).order(:name, :id).to_a : []
  end

  # The sidebar label of the screen being rendered, so a transfer made for one
  # menu does not leak access into another.
  def current_sidebar_menu_title
    slug = (@slug || current_slug).to_s
    return "" if slug.blank?

    ApplicationHelper::SIDEBAR_SECTIONS
      .flat_map { |section| Array(section[:links]) }
      .find { |_label, kind, link_slug| kind == :module && link_slug.to_s == slug }
      &.first.to_s
  end

  def current_cluster_incharge_labels
    labels = [
      current_app_user&.dig("name"),
      current_app_user&.dig("username"),
      current_app_user&.dig("user_name")
    ]

    labels.concat(user_model_cluster_labels)
    labels.concat(legacy_user_cluster_labels)
    labels.compact_blank.uniq
  end

  def user_model_cluster_labels
    return [] unless model_ready?(:User)

    user = cached_user_find_by(user_name: current_app_user&.dig("username")) ||
      cached_user_find_by(id: current_app_user&.dig("id"))
    return [] unless user

    full_name = user.respond_to?(:full_name) ? user.full_name : nil
    user_name = user.respond_to?(:user_name) ? user.user_name : nil
    [full_name, user_name]
  end

  def legacy_user_cluster_labels
    return [] unless model_ready?(:ModuleEntry)

    username = current_app_user&.dig("username").to_s
    return [] if username.blank?

    record = legacy_user_record_by_username(username)
    return [] unless record

    full_name = [record.data["first_name"], record.data["last_name"]].compact_blank.join(" ").presence
    [full_name, record.data["user_name"], record.data["name"]]
  end

  def cluster_label_matches?(expected, actual)
    cached_person_label_match(expected, actual) { uncached_cluster_label_matches?(expected, actual) }
  end

  def uncached_cluster_label_matches?(expected, actual)
    expected_values = cluster_label_match_values(expected)
    actual_values = cluster_label_match_values(actual)
    return false if expected_values.blank? || actual_values.blank?
    return true if (expected_values & actual_values).any?

    expected_values.any? do |expected_value|
      actual_values.any? { |actual_value| similar_person_label?(expected_value, actual_value) }
    end
  end

  def cluster_label_match_values(label)
    base = label.to_s.sub(/\s*\([^)]*\)\s*\z/, "")
    [label, base].map { |value| normalize_dashboard_user_label(value) }.reject { |value| value.blank? || value.length < 3 }.uniq
  end

  def similar_person_label?(left, right)
    left_words = left.split
    right_words = right.split
    return false unless left_words.size == right_words.size
    return false if left_words.size < 2
    return false unless left_words.last == right_words.last

    left_words.zip(right_words).all? { |left_word, right_word| left_word == right_word || one_edit_apart?(left_word, right_word) }
  end

  def one_edit_apart?(left, right)
    return false if left.blank? || right.blank?
    return false if (left.length - right.length).abs > 1

    longer, shorter = [left, right].sort_by(&:length).reverse
    edits = 0
    longer_index = 0
    shorter_index = 0

    while longer_index < longer.length && shorter_index < shorter.length
      if longer[longer_index] == shorter[shorter_index]
        longer_index += 1
        shorter_index += 1
      else
        edits += 1
        return false if edits > 1

        longer_index += 1
        shorter_index += 1 if longer.length == shorter.length
      end
    end

    edits + (longer.length - longer_index) <= 1
  end

  def generated_jeevika_jankar_invoice_no
    "JJB-#{Time.current.strftime("%Y%m%d%H%M")}"
  end

  def jeevika_jankar_achievement_summary(rows)
    Array(rows).each_with_object({}) do |row, summary|
      vrp_id = row[:vrp_id].to_s
      month_key = normalize_dashboard_text(row[:month_name])
      next if vrp_id.blank?

      summary[vrp_id] ||= {}
      summary[vrp_id]["__all"] = summary[vrp_id].fetch("__all", 0) + row[:achievement_count].to_i
      summary[vrp_id][month_key] = summary[vrp_id].fetch(month_key, 0) + row[:achievement_count].to_i if month_key.present?
    end
  end

  def jeevika_jankar_dashboard_target_summary
    return {} unless model_ready?(:TargetMapping)

    targets = TargetMapping.all
    targets = targets.where(vrp_id: current_vrp_record.id) if vrp_login_user? && current_vrp_record.present?
    targets = targets.where(vrp_id: module_cluster_visible_vrp_ids) if module_mapped_vrp_scope_active?
    rows = vrp_dashboard_target_progress_rows(preload_target_vrps!(targets.to_a), [])

    rows.each_with_object({}) do |row, summary|
      vrp_id = row[:target_record]&.vrp_id.to_s
      month_key = normalize_dashboard_text(row[:month])
      next if vrp_id.blank? || month_key.blank?

      summary[vrp_id] ||= {}
      summary[vrp_id][month_key] ||= { target: 0.0, achievement: 0.0, pending: 0.0 }
      summary[vrp_id][month_key][:target] += row[:target].to_f
      summary[vrp_id][month_key][:achievement] += row[:completed].to_f
      summary[vrp_id][month_key][:pending] += row[:pending].to_f
    end.transform_values do |months|
      months.transform_values do |totals|
        assigned = totals[:target].to_f
        achieved = [totals[:achievement].to_f, assigned].min
        {
          target: dashboard_quantity(assigned),
          achievement: dashboard_quantity(achieved),
          pending: dashboard_quantity([assigned - achieved, 0].max)
        }
      end
    end
  end

  def jeevika_jankar_target_summary_from_rows(rows)
    grouped_rows = Array(rows).group_by { |row| row[:target_mapping_id].to_s.presence || row[:training_session_key].to_s }

    grouped_rows.values.each_with_object({}) do |target_rows, summary|
      row = target_rows.first
      vrp_id = row[:vrp_id].to_s
      month_key = normalize_dashboard_text(row[:month_name])
      next if vrp_id.blank? || month_key.blank?

      target = target_rows.map { |item| bill_row_target_total(item) }.max.to_f
      achievement = target_rows.sum { |item| item[:achievement_count].to_f }
      summary[vrp_id] ||= {}
      summary[vrp_id][month_key] ||= { target: 0.0, achievement: 0.0 }
      summary[vrp_id][month_key][:target] += target
      summary[vrp_id][month_key][:achievement] += achievement
    end.transform_values do |months|
      months.transform_values do |totals|
        assigned = totals[:target].to_f
        achieved = totals[:achievement].to_f
        {
          target: dashboard_quantity(assigned),
          achievement: dashboard_quantity(achieved),
          pending: dashboard_quantity([assigned - achieved, 0].max)
        }
      end
    end
  end

  def bill_row_target_total(row)
    if normalize_dashboard_text(row[:main_activity_type]) == "other"
      row[:target_quantity].to_f
    else
      assigned = row[:assigned_count].to_f
      assigned.positive? ? assigned : row[:target_quantity].to_f
    end
  end

  def jeevika_jankar_saved_items
    raw_items = @record&.data&.[]("bill_items")
    raw_items = raw_items.values if raw_items.is_a?(Hash)
    Array(raw_items).select { |item| item.respond_to?(:[]) }
  end

  def jeevika_jankar_existing_bill_keys
    return [] unless model_ready?(:ModuleEntry)

    # This is requested by every new/edit bill form only to disable an already
    # billable JJ/month combination.  It must never deserialize `bill_items`
    # (which can contain a large farmer list), and the small projected result
    # is identical for every viewer except that an edit may include its own id.
    # PostgreSQL xmin changes on all persisted updates, including imports that
    # bypass updated_at, while COUNT also detects deletes.  Keeping that live
    # revision in the key retains the immediate duplicate-check behaviour.
    cache_key = ["jj-existing-bill-keys-v1", jeevika_jankar_bill_process_revision, params[:id].to_s]
    DashboardCacheFill.synchronize(cache_key) do
      dashboard_read_cache.fetch(cache_key, expires_in: 1.hour) do
        build_jeevika_jankar_existing_bill_keys
      end
    end.deep_dup
  end

  def jeevika_jankar_bill_process_revision
    return @jeevika_jankar_bill_process_revision if defined?(@jeevika_jankar_bill_process_revision)

    @jeevika_jankar_bill_process_revision = read_jeevika_jankar_bill_process_revision
  end

  def read_jeevika_jankar_bill_process_revision
    if (version = ModuleRecordReadVersion.read(slugs: ["jeevika-jankar-bill-process"]))
      return version
    end

    version = ModuleMirror.read_scope("jeevika-jankar-bill-process").pick(
      Arel.sql("COUNT(*)"),
      Arel.sql("COALESCE(SUM((xmin::text)::bigint), 0)"),
      Arel.sql("COALESCE(MAX((xmin::text)::bigint), 0)")
    )
    version.join(":")
  end

  def build_jeevika_jankar_existing_bill_keys
    ModuleMirror.read_scope("jeevika-jankar-bill-process")
      .select("id", <<~SQL.squish)
        (SELECT COALESCE(jsonb_object_agg(field.key, field.value), '{}'::jsonb)
         FROM jsonb_each(#{jsonb_object_or_empty("data")}) AS field(key, value)
         WHERE field.key IN ('select_vrp', 'bill_month', 'deleted', 'is_deleted',
                            'discarded', 'record_state', 'status'))::text AS data
      SQL
      .order(created_at: :desc)
      .select { |record| jeevika_jankar_bill_holds_month?(record) }
      .map do |record|
        {
          id: record.id.to_s,
          vrp_id: record.data["select_vrp"].to_s,
          month: record.data["bill_month"].to_s
        }
      end
      .reject { |item| item[:vrp_id].blank? || item[:month].blank? }
  end

  def jeevika_jankar_bill_blocks_duplicate?(record)
    return false if record.id.to_s == params[:id].to_s
    return false if truthy_module_flag?(record.data["deleted"]) ||
      truthy_module_flag?(record.data["is_deleted"]) ||
      truthy_module_flag?(record.data["discarded"])
    return false if record.data["record_state"].to_s.casecmp("Inactive").zero?

    # A rejected or returned bill is finished, so that month has to be billable
    # again. jeevika_bill_status_label keeps these words in the stored status,
    # which avoids an approval-history lookup per bill here.
    !record.data["status"].to_s.downcase.match?(/reject|return/)
  end

  # Whether a bill still owns its month, which is a narrower question than the
  # one above: the dashboards use that to decide which bills to count, this
  # decides whether a second bill may be raised.
  #
  # A rejected bill is finished - the month starts again as a new bill under a
  # new invoice number. A returned bill is not finished: it goes back to be
  # corrected and re-sent under its own invoice number, so it keeps its month.
  # Counting "returned" as finished is what let a second November bill be
  # raised while the first was waiting to be corrected; the first was then
  # re-sent and approved, and four Jeevika Jankars ended up with two bills.
  def jeevika_jankar_bill_holds_month?(record)
    return false if record.id.to_s == params[:id].to_s
    return false if truthy_module_flag?(record.data["deleted"]) ||
      truthy_module_flag?(record.data["is_deleted"]) ||
      truthy_module_flag?(record.data["discarded"])
    return false if record.data["record_state"].to_s.casecmp("Inactive").zero?

    !record.data["status"].to_s.downcase.match?(/reject/)
  end

  def other_target_records_for_calculation(order)
    months = other_target_candidate_targets.map { |target| normalize_dashboard_text(target.month_name) }.reject(&:blank?).uniq
    build = lambda do
      scope = other_target_progress_records_scope
      scope = scope.where("LOWER(BTRIM(data::jsonb ->> 'month')) IN (?)", months) if months.present?
      scope.order(order).to_a
    end
    return build.call unless @jeevika_bill_calculation_reads

    key = [months.sort, order]
    @jeevika_bill_calculation_reads[key] ||= build.call
  end

  # The day the Jeevika Jankar did the work: the Completion Date entered on
  # Other Target (saved as completion_date and date). updated_at is only the
  # last edit or approval, which put the bill's own date on the worksheet.
  def other_target_work_date(record)
    data = record.data || {}
    parse_module_date(data["achievement_date"]) || parse_module_date(data["completion_date"]) ||
      parse_module_date(data["date"]) || record.updated_at.to_date
  end

  # Approved Other Target work saved against these targets, oldest first.
  def approved_other_target_records_for_targets(target_mapping_ids)
    ids = Array(target_mapping_ids).map { |id| id.to_s.strip }.compact_blank.uniq
    return [] if ids.empty? || !model_ready?(:ModuleEntry)

    other_target_progress_records_scope
      .where("#{jsonb_object_or_empty("module_entries.data")} ->> 'target_mapping_id' IN (?)", ids)
      .to_a
      .select { |record| approved_other_target_record?(record) }
      .sort_by { |record| [other_target_work_date(record), record.id.to_i] }
  end

  def approved_other_target_achievement_index
    return {} unless model_ready?(:ModuleEntry)

    # The candidate set changes when a bill list moves to the next JJ/month.
    # Reuse the index only for that exact set, including an empty result.
    candidate_key = other_target_candidate_targets.map { |target| target.id.to_s }.sort
    @approved_other_target_achievement_indexes ||= {}
    return @approved_other_target_achievement_indexes[candidate_key] if @approved_other_target_achievement_indexes.key?(candidate_key)

    records = other_target_calculation_candidates(other_target_records_for_calculation(updated_at: :desc))

    @approved_other_target_achievement_indexes[candidate_key] = records
      .select { |record| approved_other_target_record?(record) }
      .each_with_object({}) do |record, index|
        target_mapping_ids = other_target_record_target_mapping_ids(record)
        next if target_mapping_ids.blank?

        achievement = decimal_value(record.data["achievement"])
        next if achievement.nil?

        target_mapping_ids.each do |target_mapping_id|
          entry = index[target_mapping_id] ||= {
            achievement: 0.0,
            source_modules: [],
            source_record_ids: [],
            achieved_dates: []
          }
          entry[:achievement] += achievement.to_f
          entry[:source_modules] |= [record.module_slug]
          entry[:source_record_ids] |= [record.id.to_s]
          entry[:achieved_dates] |= [other_target_work_date(record).to_s]
        end
      end.transform_values do |entry|
        {
          achievement: entry[:achievement],
          source_module: entry[:source_modules].join(", "),
          source_record_id: entry[:source_record_ids].join(", "),
          achieved_at: entry[:achieved_dates].join(", ")
        }
      end
  end

  # A scoped Bill List calculates each owner's totals separately. The monthly
  # rows are shared, but scanning all of them again for each owner is quadratic.
  # Index only necessary matching conditions; the complete legacy matcher still
  # decides the result, including saved IDs with incomplete owner metadata.
  def other_target_calculation_candidates(records)
    return records if records.empty?

    targets = other_target_candidate_targets
    return records if targets.blank?

    @other_target_calculation_record_indexes ||= {}.compare_by_identity
    index = @other_target_calculation_record_indexes[records] ||= begin
      by_id = Hash.new { |hash, key| hash[key] = [] }
      by_owner_month = Hash.new { |hash, key| hash[key] = [] }
      records.each_with_index do |record, position|
        data = record.data || {}
        saved_id = data["target_mapping_id"].to_s.strip
        by_id[saved_id] << position if saved_id.present?
        owner = normalize_dashboard_text(data["jeevika_jankar_id"].presence || data["jeevika_jankar_name"].presence || data["select_vrp"])
        month = normalize_dashboard_text(data["month"])
        by_owner_month[[owner, month]] << position if owner.present? && month.present?
      end
      [by_id, by_owner_month]
    end
    positions = targets.flat_map do |target|
      direct_positions = index[0].fetch(target.id.to_s, [])
      next direct_positions if index[1].empty?

      month = normalize_dashboard_text(target.month_name)
      owners = [target.vrp_id, target.vrp&.name, target.vrp&.user_name]
        .map { |value| normalize_dashboard_text(value) }.reject(&:blank?).uniq
      direct_positions + owners.flat_map { |owner| index[1].fetch([owner, month], []) }
    end
    # Preserve SQL order and duplicate source rows by indexing positions.
    positions.uniq.sort.map { |position| records[position] }
  end

  def other_target_record_target_mapping_ids(record)
    saved_id = record.data["target_mapping_id"].to_s.strip
    target_by_id = other_target_candidate_targets_by_id
    direct_ids = saved_id.present? && (target_by_id.blank? || target_by_id.key?(saved_id)) ? [saved_id] : []
    return direct_ids if direct_ids.present? && !model_ready?(:TargetMapping)
    return [] unless model_ready?(:TargetMapping)

    data = record.data || {}
    selected_vrp = normalize_dashboard_text(data["jeevika_jankar_id"].presence || data["jeevika_jankar_name"].presence || data["select_vrp"])
    selected_month = normalize_dashboard_text(data["month"])
    selected_ics = normalize_dashboard_text(data["ics"])
    selected_village = normalize_dashboard_text(data["village"])
    selected_topic = normalize_dashboard_text(data["training_topic"].presence || data["main_activity"])
    selected_subject = normalize_dashboard_text(data["training_subject"].presence || data["sub_activity"])
    return direct_ids if [selected_vrp, selected_month, selected_ics, selected_village, selected_topic, selected_subject].any?(&:blank?)

    matched_ids = other_target_candidates_for(selected_vrp, selected_month).select do |target|
      other_target_record_matches_target?(target, selected_vrp, selected_month, selected_ics, selected_village, selected_topic, selected_subject)
    end.map { |target| target.id.to_s }

    (direct_ids + matched_ids).uniq
  end

  def other_target_candidates_for(selected_vrp, selected_month)
    targets = other_target_candidate_targets
    unless @other_target_lookup_targets.equal?(targets)
      @other_target_lookup_targets = targets
      @other_target_candidates_by_owner_month = Hash.new { |hash, key| hash[key] = [] }
      targets.each do |target|
        month = normalize_dashboard_text(target.month_name)
        owners = [target.vrp_id, target.vrp&.name, target.vrp&.user_name]
          .map { |value| normalize_dashboard_text(value) }.reject(&:blank?).uniq
        owners.each { |owner| @other_target_candidates_by_owner_month[[owner, month]] << target }
      end
    end
    # All remaining matching rules still run below, including legacy activity
    # aliases. Rebuild the lookup whenever bill calculation changes its scope.
    @other_target_candidates_by_owner_month.fetch([selected_vrp, selected_month], [])
  end

  def other_target_candidate_targets
    @other_target_candidate_targets ||= begin
      targets = if defined?(@filtered_targets) && @filtered_targets.present?
        @filtered_targets
      elsif defined?(@vrp_target_rows) && @vrp_target_rows.present?
        @vrp_target_rows.filter_map { |row| row[:target_record] }
      elsif defined?(@jeevika_jankar_bill_rows) && @jeevika_jankar_bill_rows.present?
        ids = @jeevika_jankar_bill_rows.flat_map { |row| Array(row[:target_mapping_ids].presence || row[:target_mapping_id]) }.map(&:to_s).reject(&:blank?).uniq
        ids.present? && model_ready?(:TargetMapping) ? preload_target_vrps!(TargetMapping.where(id: ids).to_a) : []
      elsif model_ready?(:TargetMapping)
        preload_target_vrps!(TargetMapping.all.to_a)
      else
        []
      end

      Array(targets).compact.uniq { |target| target.id.to_s }
    end
  end

  def other_target_candidate_targets_by_id
    @other_target_candidate_targets_by_id ||= other_target_candidate_targets.index_by { |target| target.id.to_s }
  end

  def other_target_record_matches_target?(target, selected_vrp, selected_month, selected_ics, selected_village, selected_topic, selected_subject)
    @other_target_match_values ||= {}.compare_by_identity
    inputs = [target.vrp_id, target.vrp&.name, target.vrp&.user_name, target.month_name,
      target.ics_id, target.ics_name, target.village_id, target.village_name].map(&:to_s)
    cached = @other_target_match_values[target]
    unless cached && cached.first == inputs
      normalized = inputs.map { |value| normalize_dashboard_text(value) }
      values = [normalized.first(3).reject(&:blank?), normalized[3],
        normalized[4, 2].reject(&:blank?), normalized[6, 2].reject(&:blank?)]
      cached = @other_target_match_values[target] = [inputs.map(&:dup), values]
    end
    owners, month, ics_values, village_values = cached.last

    owners.include?(selected_vrp) && month == selected_month &&
      ics_values.include?(selected_ics) && village_values.include?(selected_village) &&
      dashboard_training_activity_text_matches?(selected_topic, target.main_activity_name) &&
      dashboard_training_activity_text_matches?(selected_subject, target.activity_name)
  end

  def approved_other_target_record?(record)
    return false if truthy_module_flag?(record.data["deleted"]) ||
      truthy_module_flag?(record.data["is_deleted"]) ||
      truthy_module_flag?(record.data["discarded"])

    status = record.data["approval_status"].presence || record.data["approval_state"].presence || record.data["status"].presence
    return true if status.blank?

    normalized_status = normalize_dashboard_text(status)
    return false if normalized_status.include?("reject") ||
      normalized_status.include?("return") ||
      normalized_status.include?("pending") ||
      normalized_status == "inactive"

    normalized_status == "active" || normalized_status.include?("approved")
  end

  def jeevika_jankar_bill_target_records(selected_vrp_ids:, vrp_id:, month_name:)
    batch = @jeevika_bill_target_read_batch
    if batch&.covers?(selected_vrp_ids, month_name)
      scoped_ids = nil
      scoped_ids = [current_vrp_record.id] if vrp_login_user? && current_vrp_record.present?
      if module_mapped_vrp_scope_active?
        mapped = module_cluster_visible_vrp_ids.map(&:to_i)
        scoped_ids = scoped_ids ? scoped_ids & mapped : mapped
      end
      return batch.records_for(owner_ids: selected_vrp_ids, month: month_name, scoped_owner_ids: scoped_ids)
    end
    targets = TargetMapping.all
    targets = targets.where(vrp_id: current_vrp_record.id) if vrp_login_user? && current_vrp_record.present?
    targets = targets.where(vrp_id: module_cluster_visible_vrp_ids) if module_mapped_vrp_scope_active?
    targets = targets.where(vrp_id: selected_vrp_ids) if selected_vrp_ids.present?
    targets = targets.none if vrp_id.present? && selected_vrp_ids.blank?
    targets = targets.where("LOWER(BTRIM(month_name)) = ?", month_name.to_s.strip.downcase) if month_name.present?
    targets = targets.order(:month_name, :vrp_id, :village_name, :main_activity_name, :activity_name, :id).load
    if vrp_id.present? && targets.none?
      targets = TargetMapping.all
      targets = selected_vrp_ids.present? ? targets.where(vrp_id: selected_vrp_ids) : targets.none
      targets = targets.where("LOWER(BTRIM(month_name)) = ?", month_name.to_s.strip.downcase) if month_name.present?
      targets = targets.order(:month_name, :vrp_id, :village_name, :main_activity_name, :activity_name, :id).load
    end
    if month_name.present? && targets.none? && selected_vrp_ids.present?
      month_numbers = month_number_candidates(month_name)
      targets = TargetMapping.where(vrp_id: selected_vrp_ids)
      if month_numbers.any?
        target_ids = targets.select { |target| month_numbers.include?(month_number_value(target.month_name)) }.map(&:id)
        targets = TargetMapping.where(id: target_ids)
      end
    end
    targets = targets.loaded? ? targets.to_a : targets.order(:month_name, :vrp_id, :village_name, :main_activity_name, :activity_name, :id).to_a
    targets
  end

  def jeevika_jankar_bill_rows(vrp_id: nil, month_name: nil, totals_only: false)
    return [] unless model_ready?(:TargetMapping)

    selected_vrp_ids = jeevika_jankar_bill_selected_vrp_ids(vrp_id)
    return [] if vrp_id.present? && selected_vrp_ids.blank?
    targets = jeevika_jankar_bill_target_records(selected_vrp_ids: selected_vrp_ids, vrp_id: vrp_id, month_name: month_name)
    preload_target_vrps!(targets) unless @jeevika_bill_target_read_batch&.covers?(selected_vrp_ids, month_name)
    # Totals already loaded these targets and owners. Training references can
    # reuse them instead of fetching the same IDs again while matching sessions.
    @training_record_target_mapping_cache ||= {}
    targets.each do |target|
      key = target.id.to_s
      @training_record_target_mapping_cache[key] = target unless @training_record_target_mapping_cache.key?(key)
    end
    @other_target_candidate_targets = targets
    @other_target_candidate_targets_by_id = targets.index_by { |target| target.id.to_s }
    farmers_by_id = totals_only ? {} : jeevika_jankar_farmers_by_id(targets)
    training_index = if totals_only
      {}
    elsif @bill_list_batch_totals
      targets.group_by(&:vrp_id).each_value.each_with_object({}) do |vrp_targets, index|
        index.merge!(jeevika_jankar_training_index(vrp_targets))
      end
    else
      jeevika_jankar_training_index(targets)
    end
    activity_settings = jeevika_jankar_main_activity_settings
    sub_activity_settings = jeevika_jankar_sub_activity_settings(activity_settings)
    other_target_achievement_index = approved_other_target_achievement_index

    # Use the dashboard's assignment grouping and completion calculation for both
    # the bill totals and its detail rows. Training sessions are evidence, not targets.
    previous_totals_mode = @jeevika_bill_totals_progress_only
    begin
      @jeevika_bill_totals_progress_only = totals_only
      progress_rows = vrp_dashboard_target_progress_rows(targets, [])
    ensure
      @jeevika_bill_totals_progress_only = previous_totals_mode
    end
    @jeevika_bill_progress_date_rows = !totals_only
    rows = progress_rows.map do |progress|
      target = progress[:target_record]
      if totals_only
        activity_setting = jeevika_jankar_activity_setting_for(target, activity_settings, sub_activity_settings)
        # Grouped dashboard progress already includes every sub activity.
        # Re-reading only the representative target drops the other activities.
        achievement_count = progress[:completed]
        next {
          target_mapping_id: progress[:target_mapping_id],
          vrp_id: target.vrp_id.to_s,
          month_name: progress[:month],
          target_quantity: progress[:target],
          assigned_count: progress[:target],
          achievement_count: achievement_count,
          main_activity_type: activity_setting&.dig(:main_activity_type).presence || "Training"
        }
      end
      activity_setting = jeevika_jankar_activity_setting_for(target, activity_settings, sub_activity_settings)
      main_activity_type = activity_setting&.dig(:main_activity_type).presence || "Training"
      completed_ids = Array(progress[:completed_farmer_ids]).map(&:to_s).to_set
      # Bill achievement is based on farmers selected in the JJ's training
      # forms, even if those IDs are no longer present on the mapped target roll.
      # Keep the full selection set for billing; assigned IDs remain the target
      # farmer list and determine the Total Farmer Count.
      if training_main_activity_type?(main_activity_type)
        grouped_targets = Array(progress[:target_mapping_ids]).filter_map do |id|
          @other_target_candidate_targets_by_id[id.to_s]
        end.presence || [target]
        training_records = grouped_targets.flat_map do |grouped_target|
          dashboard_training_candidates_for_target(grouped_target).select do |record|
            training_record_vrp_scope_matches?(record, grouped_target.vrp) &&
              training_record_matches_dashboard_target?(record, grouped_target, [])
          end
        end.uniq(&:id)
        completed_ids.merge(training_records.flat_map { |record| training_record_selected_farmer_ids(record) })
      end
      # A target mapped without a farmer roll still has farmers behind its
      # achievement -- the ones actually trained. Listing them here keeps the
      # bill from showing a number with "No target farmer list" under it. Only
      # the display falls back; assigned_farmer_ids still drives the target.
      farmer_row_ids = Array(progress[:assigned_farmer_ids]).presence ||
        Array(progress[:completed_farmer_ids])
      farmer_row_ids = (farmer_row_ids + completed_ids.to_a).uniq if training_main_activity_type?(main_activity_type)
      farmer_rows = farmer_row_ids.map do |farmer_id|
        farmer = farmers_by_id[farmer_id.to_s]
        training = training_records&.filter_map do |record|
          next unless training_record_selected_farmer_ids(record).include?(farmer_id.to_s)
          summary = training_summary(record)
          {
            department: record.data["department"], training_topic: summary[:training_topic],
            training_subject: summary[:training_subject], training_date: summary[:training_date]
          }
        end&.max_by { |item| item[:training_date].to_s }
        {
          id: farmer_id.to_s,
          name: farmer&.farmer_name.presence || "Farmer ##{farmer_id}",
          village_name: farmer&.village_name,
          father_name: farmer&.father_name,
          mobile_no: farmer&.mobile_no,
          tracenet_no: farmer&.tracenet_no,
          department: training&.dig(:department),
          training_topic: training&.dig(:training_topic),
          training_subject: training&.dig(:training_subject),
          training_date: training&.dig(:training_date),
          status: completed_ids.include?(farmer_id.to_s) ? "Completed in Target" : "Pending"
        }
      end
      other_achievement = other_target_achievement_index[target.id.to_s]
      {
        target_mapping_id: progress[:target_mapping_id],
        target_mapping_ids: progress[:target_mapping_ids],
        vrp_id: target.vrp_id.to_s,
        vrp_name: target.vrp&.name.presence || "VRP ##{target.vrp_id}",
        month_name: progress[:month],
        fco: progress[:fco],
        ics: progress[:ics],
        village: progress[:village],
        main_activity: progress[:main_activity],
        main_activity_type: main_activity_type,
        activity: progress[:activity],
        target_quantity: progress[:target],
        assigned_count: progress[:target],
        achievement_count: training_main_activity_type?(main_activity_type) ? completed_ids.size : progress[:completed],
        achievement_entry_mode: "Auto Fill",
        same_activity_count: completed_ids.size,
        other_activity_count: progress[:completed],
        pending_count: [progress[:target].to_f - completed_ids.size, 0].max,
        timesheet_dates: other_achievement&.dig(:achieved_at).presence || farmer_rows.filter_map { |row| row[:training_date].presence if row[:status] != "Pending" }.uniq.join(", "),
        farmer_details: farmer_rows
      }
    end

    unless totals_only
      rows = rows.flat_map do |row|
        next [row] unless training_main_activity_type?(row[:main_activity_type])

        target = @other_target_candidate_targets_by_id[row[:target_mapping_id].to_s]
        next [row] unless target

        grouped_targets = Array(row[:target_mapping_ids]).filter_map do |id|
          @other_target_candidate_targets_by_id[id.to_s]
        end
        records_by_date = jeevika_bill_training_records_by_date(grouped_targets.presence || [target], row[:month_name], use_selected_month: true)
        next [row] if records_by_date.empty?

        records_by_date.sort_by { |date, _records| date.to_s }.map do |date, records|
          count = records.sum { |training| training_form_achievement_count(training) }
          selected_ids = records.flat_map { |training| training_record_selected_farmer_ids(training) }.uniq
          farmers = Array(row[:farmer_details]).select { |farmer| selected_ids.include?(farmer[:id].to_s) }.map do |farmer|
            farmer.merge(training_date: date.to_s, status: "Completed in Target")
          end
          row.merge(
            target_quantity: row[:target_quantity], assigned_count: row[:assigned_count],
            achievement_count: count, same_activity_count: count, other_activity_count: 0,
            pending_count: [row[:target_quantity].to_f - count, 0].max,
            timesheet_dates: date.to_s, farmer_details: farmers,
            training_session_key: "#{row[:target_mapping_id]}|#{date&.iso8601 || 'undated'}"
          )
        end
      end
    end

    @jeevika_jankar_target_summary = jeevika_jankar_target_summary_from_rows(rows)
    rows
  ensure
    @jeevika_bill_progress_date_rows = false
  end

  def jeevika_jankar_bill_selected_vrp_ids(value)
    raw_value = value.to_s.strip
    return [] if raw_value.blank?

    direct_ids = raw_value.split(",").map(&:strip).select { |item| item.match?(/\A\d+\z/) }
    return direct_ids.uniq if direct_ids.any?
    return [] unless model_ready?(:Vrp)

    normalized_value = normalize_dashboard_text(raw_value)
    Vrp.unscoped
      .where(
        "LOWER(BTRIM(name)) = :value OR LOWER(BTRIM(user_name)) = :value",
        value: normalized_value
      )
      .pluck(:id)
      .map(&:to_s)
      .uniq
  end

  def month_number_candidates(value)
    month_number = month_number_value(value)
    month_number ? [month_number] : []
  end

  def month_number_value(value)
    text = value.to_s.strip
    return nil if text.blank?

    @month_number_values ||= {}
    return @month_number_values[text] if @month_number_values.key?(text)
    @month_number_values.clear if @month_number_values.size >= 4096

    normalized_text = normalize_dashboard_text(text)
    @month_number_values[text] = Date::MONTHNAMES.each_with_index.find do |name, index|
      next if index.zero?

      [normalize_dashboard_text(name), normalize_dashboard_text(name[0, 3]),
        index.to_s, format("%02d", index)].include?(normalized_text)
    end&.last
  end

  def group_jeevika_jankar_training_bill_rows(rows)
    Array(rows).group_by do |row|
      farmer_ids = Array(row[:farmer_details]).map { |farmer| farmer[:id].to_s }.reject(&:blank?).uniq.sort
      if farmer_ids.any?
        [
          "farmers",
          row[:vrp_id].to_s,
          normalize_dashboard_text(row[:month_name]),
          normalize_dashboard_text(row[:ics]),
          normalize_dashboard_text(row[:village]),
          farmer_ids
        ]
      else
        ["target", row[:target_mapping_id].to_s]
      end
    end.values.flat_map do |group|
      if group.one?
        sessions = jeevika_jankar_bill_training_sessions(group, group.first)
        next sessions.presence || [group.first]
      end

      primary = group.first
      main_activities = group.map { |row| row[:main_activity].to_s.strip }.reject(&:blank?).uniq
      activities = group.map { |row| row[:activity].to_s.strip }.reject(&:blank?).uniq
      farmer_groups = group.flat_map { |row| Array(row[:farmer_details]) }.group_by { |farmer| farmer[:id].to_s }
      farmers = farmer_groups.values.map do |entries|
        entries.min_by do |farmer|
          { "Trained in Same Activity" => 0, "Completed in Target" => 1, "Trained in Other Activity" => 2, "Pending" => 3 }.fetch(farmer[:status], 4)
        end
      end
      trained = farmers.reject { |farmer| farmer[:status] == "Pending" }
      same_count = farmers.count { |farmer| farmer[:status] == "Trained in Same Activity" }
      other_count = farmers.count { |farmer| farmer[:status] == "Trained in Other Activity" || farmer[:status] == "Completed in Target" }
      assigned_count = farmers.size
      achievement_count = [group.map { |row| row[:achievement_count].to_f }.max.to_f, trained.size.to_f].max
      achievement_count = [achievement_count, assigned_count].min if assigned_count.positive?

      combined = primary.merge(
        target_mapping_ids: group.map { |row| row[:target_mapping_id].to_s }.reject(&:blank?).uniq,
        main_activity: main_activities.join(" • "),
        main_activity_type: group.any? { |row| training_main_activity_type?(row[:main_activity_type]) } ? "Training" : primary[:main_activity_type],
        achievement_entry_mode: group.any? { |row| training_main_activity_type?(row[:main_activity_type]) } ? "Auto Fill" : primary[:achievement_entry_mode],
        activity: activities.join(" • "),
        target_quantity: assigned_count.positive? ? assigned_count : group.map { |row| row[:target_quantity].to_f }.max,
        assigned_count: assigned_count,
        achievement_count: achievement_count,
        same_activity_count: same_count,
        other_activity_count: other_count,
        pending_count: [assigned_count - achievement_count, 0].max,
        timesheet_dates: group.flat_map { |row| row[:timesheet_dates].to_s.split(",") }.map(&:strip).reject(&:blank?).uniq.join(", "),
        farmer_details: farmers
      )

      sessions = jeevika_jankar_bill_training_sessions(group, combined)
      sessions.presence || [combined]
    end
  end

  def jeevika_jankar_bill_training_sessions(group, combined_row)
    farmer_ids = Array(combined_row[:farmer_details]).map { |farmer| farmer[:id].to_s }.reject(&:blank?).uniq
    return [] if farmer_ids.blank?

    vrp_id = combined_row[:vrp_id].presence || group.first[:vrp_id]
    vrp = cached_vrp_lookup(vrp_id)
    return [] if vrp.blank?

    records = dashboard_training_completion_records.select do |record|
      training_record_matches_month?(record, combined_row[:month_name]) &&
        training_record_matches_vrp?(record, vrp) &&
        (training_record_selected_farmer_ids(record) & farmer_ids).any?
    end
    return [] if records.blank?

    records.group_by do |record|
      data = record.data
      selected_ids = training_record_selected_farmer_ids(record).sort
      [
        training_summary(record)[:training_date].to_s,
        normalize_dashboard_text(data["training_location"]),
        normalize_dashboard_text(data["training_method"]),
        selected_ids
      ]
    end.values.map do |session_records|
      session_ids = session_records.flat_map { |record| training_record_selected_farmer_ids(record) }.uniq & farmer_ids
      session_main_activities = session_records.flat_map do |record|
        Array(record.data["main_activities"].presence || record.data["main_activity"].presence || record.data["training_topic"])
      end.map(&:to_s).map(&:strip).reject(&:blank?).uniq
      session_sub_activities = session_records.flat_map do |record|
        raw = record.data["sub_activities"].presence || record.data["sub_activity"].presence || record.data["training_subject"]
        raw.is_a?(Array) ? raw : raw.to_s.split(/,\s*(?=\d+\.\s*)/)
      end.map(&:to_s).map(&:strip).reject(&:blank?).uniq
      primary_record = session_records.max_by { |record| [record.created_at || Time.at(0), record.id.to_i] }
      summary = training_summary(primary_record)
      session_key = [
        vrp_id,
        normalize_dashboard_text(combined_row[:month_name]),
        summary[:training_date].to_s,
        normalize_dashboard_text(primary_record.data["training_location"]),
        normalize_dashboard_text(primary_record.data["training_method"]),
        session_ids.sort.join("-")
      ].join("|")
      farmers = Array(combined_row[:farmer_details]).select { |farmer| session_ids.include?(farmer[:id].to_s) }.map do |farmer|
        farmer.merge(
          training_topic: session_main_activities.join(", "),
          training_subject: session_sub_activities.join(", "),
          training_date: summary[:training_date],
          status: "Trained in Same Activity"
        )
      end

      combined_row.merge(
        main_activity: session_main_activities.presence&.join(" • ") || combined_row[:main_activity],
        activity: session_sub_activities.presence&.join(" • ") || combined_row[:activity],
        target_quantity: session_ids.size,
        assigned_count: session_ids.size,
        achievement_count: session_ids.size,
        same_activity_count: session_ids.size,
        other_activity_count: 0,
        pending_count: 0,
        timesheet_dates: summary[:training_date].to_s,
        farmer_details: farmers,
        training_session_key: session_key
      )
    end
  end

  def jeevika_jankar_main_activity_settings
    return @jeevika_jankar_main_activity_settings if defined?(@jeevika_jankar_main_activity_settings)
    return @jeevika_jankar_main_activity_settings = {} unless model_ready?(:ModuleEntry)

    @jeevika_jankar_main_activity_settings = active_module_records_scope("add-activity-group")
      .order(created_at: :desc)
      .each_with_object({}) do |record, settings|
        name = normalize_dashboard_text(record.data["main_activity_name"].presence || record.data["activity_group_name"])
        next if name.blank? || settings.key?(name)

        settings[name] = {
          main_activity_name: record.data["main_activity_name"].presence || record.data["activity_group_name"],
          main_activity_type: record.data["main_activity_type"].presence || "Training",
          achievement_entry_mode: record.data["achievement_fill"].presence || record.data["achievement_entry_mode"].presence || "Auto Fill"
        }
      end
  end

  def training_setup_sub_activities_by_main
    return @training_setup_sub_activities_by_main if defined?(@training_setup_sub_activities_by_main)
    return @training_setup_sub_activities_by_main = {} unless model_ready?(:ModuleEntry)

    @training_setup_sub_activities_by_main = training_vrp_activity_setup_records
      .each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |record, result|
        main_activity = first_present_data(record, "main_activity", "activity_group", "activity_group_name", "group_name").to_s.strip
        sub_activity = first_present_data(record, "sub_activity_name", "activity_name", "vrp_activity_name", "activity").to_s.strip
        next if main_activity.blank? || sub_activity.blank?

        result[normalize_dashboard_text(main_activity)] |= [sub_activity]
      end
  end

  def jeevika_jankar_sub_activity_settings(activity_settings)
    return @jeevika_jankar_sub_activity_settings if defined?(@jeevika_jankar_sub_activity_settings)
    return @jeevika_jankar_sub_activity_settings = {} unless model_ready?(:ModuleEntry)

    @jeevika_jankar_sub_activity_settings = training_vrp_activity_setup_records
      .each_with_object({}) do |record, settings|
        main_activity_key = normalize_dashboard_text(first_present_data(record, "main_activity", "activity_group", "activity_group_name", "group_name"))
        sub_activity_key = normalize_dashboard_text(first_present_data(record, "sub_activity_name", "activity_name", "vrp_activity_name", "activity"))
        next if main_activity_key.blank? || sub_activity_key.blank? || settings.key?(sub_activity_key)

        main_setting = activity_settings[main_activity_key]
        settings[sub_activity_key] = main_setting if main_setting.present?
      end
  end

  def training_vrp_activity_setup_records
    @training_vrp_activity_setup_records ||= active_module_records_scope("add-vrp-activity")
      .order(created_at: :desc)
      .to_a
  end

  def jeevika_jankar_activity_setting_for(target, activity_settings, sub_activity_settings)
    main_key = normalize_dashboard_text(target.main_activity_name)
    sub_key = normalize_dashboard_text(target.activity_name)

    activity_settings[main_key] ||
      activity_settings[sub_key] ||
      sub_activity_settings[sub_key] ||
      sub_activity_settings[main_key]
  end

  def jeevika_jankar_farmers_by_id(targets)
    return {} unless model_ready?(:Afl)

    farmer_ids = targets.flat_map { |target| Array(target.afl_ids).map(&:to_s) }.reject(&:blank?).uniq
    return {} if farmer_ids.blank?

    Afl.where(id: farmer_ids).index_by { |farmer| farmer.id.to_s }
  end

  def jeevika_jankar_training_index(targets)
    return {} unless model_ready?(:ModuleEntry)
    return Hash.new { |hash, key| hash[key] = [] } if targets.empty?

    vrps = targets.map(&:vrp).compact.uniq(&:id)
    target_farmer_ids = targets.flat_map { |target| Array(target.afl_ids).map(&:to_s) }.reject(&:blank?).uniq
    return Hash.new { |hash, key| hash[key] = [] } if target_farmer_ids.empty?
    target_farmer_ids_by_vrp = targets.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |target, result|
      result[target.vrp_id.to_s] |= Array(target.afl_ids).map(&:to_s).reject(&:blank?)
    end
    target_months = targets.map { |target| target.month_name.to_s }.reject(&:blank?).uniq
    # Batch bill rendering invokes this once per JJ. Reuse the same monthly
    # candidates while keeping each JJ's matching/farmer fallback independent.
    normalized_months = target_months.map { |month| normalize_dashboard_text(month) }.uniq.sort
    @bill_training_candidates_by_months ||= {}
    records = @bill_training_candidates_by_months[normalized_months] ||= begin
      scope = active_module_records_scope("training-form").order(created_at: :desc)
      if normalized_months.present?
        scope = scope.where("LOWER(BTRIM(data::jsonb ->> 'month')) IN (?)", normalized_months)
      end
      @bill_training_blocked_ids ||= TrainingEditApproval.unapproved_record_ids.to_set
      ModuleRecordReadQuery.training_progress_records(
        ModuleRecordReadQuery.without_unapproved_training_records(scope, @bill_training_blocked_ids)
      ).to_a
    end
    records.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |record, index|
      farmer_ids = Array(record.data["selected_farmer_ids"]).map(&:to_s).reject(&:blank?) & target_farmer_ids
      next if farmer_ids.blank?

      matching_vrps = vrps.select { |vrp| training_record_matches_vrp?(record, vrp) }
      if matching_vrps.blank?
        matching_vrps = vrps.select { |vrp| (target_farmer_ids_by_vrp[vrp.id.to_s] & farmer_ids).any? }
      end
      next if matching_vrps.blank?

      target_months.each do |month_name|
        matching_vrps.each do |vrp|
          vrp_farmer_ids = farmer_ids & target_farmer_ids_by_vrp[vrp.id.to_s]
          vrp_farmer_ids.each do |farmer_id|
            index[[vrp.id.to_s, month_name.to_s, farmer_id]] << training_summary(record)
          end
        end
      end
    end
  end

  def training_record_matches_vrp?(record, vrp)
    # The existing input-aware caches retain exact matching and notice in-place
    # name/contact edits. Both readers compare the same seven record identifiers.
    (training_record_owner_values(record) & training_vrp_owner_values(vrp)).any?
  end

  def training_vrp_owner_value_set(vrps)
    Array(vrps).each_with_object(Set.new) do |vrp, values|
      values.merge(training_vrp_owner_values(vrp))
    end
  end

  def training_record_matches_owner_values?(record, owner_values)
    return false if owner_values.blank?

    training_record_owner_values(record).any? { |value| owner_values.include?(value) }
  end

  def training_record_matches_month?(record, month_name)
    return true if month_name.blank?

    record_month = record.data["month"].presence
    return normalize_dashboard_text(record_month) == normalize_dashboard_text(month_name) if record_month.present?

    training_date = parse_module_date(record.data["training_date"])
    return true if training_date.blank?

    normalize_dashboard_text(training_date.strftime("%B")) == normalize_dashboard_text(month_name)
  end

  def parse_module_date(value)
    Date.parse(value.to_s)
  rescue ArgumentError
    nil
  end

  def training_summary(record)
    @training_summary_cache ||= {}
    @training_summary_cache[record.id] ||= {
      department: record.data["department"].presence || record.data["trainee_department"],
      month: record.data["month"].presence || parse_module_date(record.data["training_date"])&.strftime("%B"),
      training_topics: Array(record.data["main_activities"].presence || record.data["main_activity"].presence || record.data["training_topic"]).map(&:to_s).map(&:strip).reject(&:blank?),
      training_topic: Array(record.data["main_activities"].presence || record.data["main_activity"].presence || record.data["training_topic"]).map(&:to_s).map(&:strip).reject(&:blank?).join(", "),
      training_subject: training_activity_values(record.data["sub_activities"].presence || record.data["sub_activity"].presence || record.data["training_subject"], normalize: false).join(", "),
      training_date: record.data["training_date"]
    }
  end

  def training_record_month_name(record)
    training_summary(record)[:month]
  end

  # Matching training records to targets asks this for the same handful of
  # activity strings over and over - 178,720 times while rendering 271 targets.
  # The answer depends only on the value and the flag, so it is kept for the
  # request instead of being split and normalised again each time.
  def training_activity_values(value, normalize: true)
    @training_activity_values_cache ||= {}
    cache_key = [value, normalize]
    return @training_activity_values_cache[cache_key] if @training_activity_values_cache.key?(cache_key)

    values = if value.is_a?(Array)
      value
    else
      value.to_s.split(/,\s*(?=\d+\.\s*)|(?<=\))\s+(?=\d+\.\s*)/)
    end
    values = values.map(&:to_s).map(&:strip).reject(&:blank?).uniq
    @training_activity_values_cache[cache_key] =
      normalize ? values.map { |item| normalize_dashboard_text(item) } : values
  end

  def best_training_for_target(target, training_rows)
    Array(training_rows).find { |row| training_matches_target_activity?(target, row) } || Array(training_rows).first
  end

  def training_matches_target_activity?(target, training_row)
    return false if training_row.blank?

    topic_matches = Array(training_row[:training_topics].presence || training_row[:training_topic])
      .map { |topic| normalize_dashboard_text(topic) }
      .any? { |topic| dashboard_training_activity_text_matches?(topic, normalize_dashboard_text(target.main_activity_name)) }
    subject_matches = dashboard_training_activity_text_matches?(training_row[:training_subject], normalize_dashboard_text(target.activity_name))
    topic_matches && subject_matches
  end

  def approved_vrp_options
    return [] unless model_ready?(:Vrp)

    scope = Vrp.where(status: 55)
    scope = scope.where(is_active: true) if Vrp.column_names.include?("is_active")

    scope.order(:name).map do |vrp|
      label = [vrp.name, vrp.mobile_no.presence].compact_blank.join(" - ")
      [label.presence || "VRP ##{vrp.id}", label.presence || vrp.id.to_s]
    end
  end

  def active_month_master_rows
    return @active_month_master_rows if defined?(@active_month_master_rows)
    return @active_month_master_rows = [] unless model_ready?(:ModuleEntry)

    @active_month_master_rows = ModuleMirror.read_scope("month-master")
      .where(record_active: true)
      .order(created_at: :desc)
      .to_a
  end

  def month_master_month_options(records = active_month_master_rows)
    Array(records)
      .filter_map { |record| first_present_data(record, "month_name", "month", "name", "select_bill_month") }
      .map(&:to_s)
      .map(&:strip)
      .reject(&:blank?)
      .uniq
      .sort_by { |month| [dashboard_month_index(month), month] }
  end

  def month_master_financial_year_options(records = active_month_master_rows)
    Array(records)
      .filter_map { |record| first_present_data(record, "financial_year", "year", "fy") }
      .map(&:to_s)
      .map(&:strip)
      .reject(&:blank?)
      .uniq
      .sort
  end

  def bill_activity_map
    return {} unless model_ready?(:ModuleEntry)

    ModuleMirror.relation_for("add-vrp-activity")
      .select { |record| active_module_record?(record) }
      .group_by { |record| first_present_data(record, "main_activity", "activity_group", "activity_group_name", "group_name").to_s }
      .transform_values do |records|
        records.map do |record|
          {
            activity: first_present_data(record, "sub_activity_name", "activity_name", "vrp_activity_name", "activity").to_s,
            unit: record.data["unit"].to_s
          }
        end.reject { |row| row[:activity].blank? }
      end
  end

  def bill_tci_map
    return {} unless model_ready?(:ModuleEntry)

    grouped = ModuleMirror.read_scope("task-completion-indicator")
      .select { |record| active_module_record?(record) }
      .group_by { |record| first_present_data(record, "select_activity", "activity", "activity_name").to_s }
      .transform_values do |records|
        records.map do |record|
          {
            indicator: first_present_data(record, "tci_name", "task_completion_indicator", "indicator").to_s,
            mandatory: first_present_data(record, "select_mandatory", "mandatory").presence || "No"
          }
        end.reject { |row| row[:indicator].blank? }
      end

    grouped.merge("__all" => grouped.values.flatten.uniq { |row| row[:indicator] })
  end

  def module_record_values(module_slug, *keys)
    return [] unless model_ready?(:ModuleEntry)

    @module_record_values_cache ||= {}
    cache_key = [module_slug.to_s, keys.map(&:to_s)]
    return @module_record_values_cache[cache_key] if @module_record_values_cache.key?(cache_key)

    @module_record_values_cache[cache_key] = active_module_records_scope(module_slug)
      .then { |scope| ModuleRecordReadQuery.field_value_rows(scope.order(created_at: :desc), keys) }
      .flat_map { |values| values.filter_map(&:presence) }
      .flat_map { |value| value.is_a?(Array) ? value : value.to_s.split(",") }
      .map(&:to_s)
      .map(&:strip)
      .reject(&:blank?)
  end

  def first_present_data(record, *keys)
    data = record.respond_to?(:data) ? record.data : record
    data ||= {}
    keys.each do |key|
      value = data[key]
      return value if value.present?
    end
    nil
  end

  def record_source_slug
    slug = @slug || current_slug
    RECORD_SOURCE_SLUGS.fetch(slug, slug)
  end

  def module_redirect_slug
    {
      "training-form" => "training-form-list",
      "vrp-bill-add" => "vrp-bill-list",
      "jeevika-jankar-bill-process" => "jeevika-jankar-bill-list",
      "seed-distribution-target" => "seed-distribution-target-list",
      "papl360-target" => "papl360-target-list",
      "other-target" => "other-target-list"
    }.fetch(record_source_slug, @slug)
  end

  def module_record_sort_value(record)
    visible_fields = @module&.dig(:fields) || []
    # A cold master list sorts thousands of rows by the same field. Repeating
    # parameterize for each village allocates/transliterates the label again.
    @module_record_sort_keys ||= {}
    sort_field, sort_key = @module_record_sort_keys[visible_fields] ||= begin
      field = visible_fields.find { |candidate| candidate != "Status" }
      [field, field&.parameterize(separator: "_")]
    end

    module_record_field_value(record, sort_field).presence ||
      record.data[sort_key].presence ||
      record.data.values.find(&:present?).to_s
  end

  def jeevika_bill_list_sort_value(record)
    status = record.data["status"].to_s.downcase
    status_priority = if status.include?("pending") || status.include?("submitted (not sent for approval)")
      0
    elsif status.include?("final approved")
      2
    else
      1
    end

    bill_date = jeevika_bill_month_date(record)
    current_month = Date.current.beginning_of_month
    month_priority = if bill_date == current_month
      [0, 0]
    elsif bill_date && bill_date < current_month
      [1, -bill_date.jd]
    elsif bill_date
      [2, bill_date.jd]
    else
      [3, 0]
    end

    [status_priority, *month_priority, -(record.id || 0)]
  end

  def jeevika_bill_month_date(record)
    month_number = Date::MONTHNAMES.index do |month_name|
      month_name.to_s.casecmp(record.data["bill_month"].to_s.strip).zero?
    end
    financial_year_start = record.data["financial_year"].to_s[/\b(\d{4})\b/, 1]&.to_i
    return if month_number.blank? || financial_year_start.blank?

    year = month_number >= 4 ? financial_year_start : financial_year_start + 1
    Date.new(year, month_number, 1)
  rescue Date::Error
    nil
  end

  def module_record_field_value(record, field)
    return nil if field.blank?
    return village_master_gram_panchayat_name(record) if record.module_slug == "village-master" && field == "Gram Panchayat"
    if record.module_slug == "training-form" && ["Trainer Name", "Trainer Contact"].include?(field)
      identity = training_record_trainer_identity(record)
      return field == "Trainer Name" ? identity[:name] : identity[:contact]
    end
    if field == "Contact Number" && other_target_record_source?
      if defined?(@other_target_contact_numbers) && @other_target_contact_numbers.key?(record.id)
        contact_number = @other_target_contact_numbers[record.id]
        return contact_number unless contact_number.nil?
      else
        target_mapping_id = record.data["target_mapping_id"].to_s.gsub(/\D/, "")
        vrp_id = if target_mapping_id.present?
          TargetMapping.where(id: target_mapping_id).pick(:vrp_id)
        end
        vrp_id ||= record.data["jeevika_jankar_id"].presence || record.data["vrp_id"].presence
        vrp = Vrp.find_by(id: vrp_id) if vrp_id.present?
        return vrp.mobile_no.to_s.gsub(/\D/, "").last(10) if vrp
      end
    end

    @module_record_field_keys ||= {}
    keys = @module_record_field_keys[field] ||= [
      field.parameterize(separator: "_"),
      *module_field_aliases(field)
    ].compact.uniq
    value = first_present_data(record, *keys)
    return approval_level_display_label(value) if field == "Approval Level"
    return approval_user_display_label(value) if field == "Approver (Approved By)" && value.present?

    # Saved transfers carry a trailing record id for lookup; read it as names.
    if record.module_slug == "jeevika-jankar-transfer" && field == "Jeevika Jankar Names"
      names = value.is_a?(Array) ? value : value.to_s.split(",")
      return names.filter_map { |label| helpers.jeevika_jankar_transfer_display(label).presence }.join(", ")
    end

    value
  end

  def village_master_gram_panchayat_name(record)
    direct_name = first_non_code_data(record, "gram_panchayat_name", "gp_name", "gram_name", "gram_panchayat")
    return direct_name if direct_name.present? && !code_like_location_value?(direct_name)

    code = first_present_data(record, "gp_code", "gram_code", "gram_panchayat_code", "gram_panchayat_id", "gram_panchayat", "gram_panchayat_name", "gp_name", "gram_name")
    return direct_name.presence || code if code.blank?

    gram_panchayat_name_lookup[code.to_s.strip.downcase].presence ||
      gram_panchayat_name_by_location(record, code).presence ||
      (direct_name.present? && !code_like_location_value?(direct_name) ? direct_name : nil) ||
      (code_like_location_value?(code) ? "-" : code)
  end

  def gram_panchayat_name_lookup
    @gram_panchayat_name_lookup ||= CatalogueReadCache.fetch(location_catalogue_cache,
      ["jj-gram-name-lookup-v1", location_catalogue_revision],
      version: location_catalogue_revision, current_version: -> { read_location_catalogue_revision },
      shared: shared_form_catalogue_cache) { build_gram_panchayat_name_lookup }
  end

  def build_gram_panchayat_name_lookup
    ModuleRecordReadQuery.projected_data_rows(
      ModuleMirror.read_scope(["gram-panchayat-master", "lg-directory-list", "village-master"]), LOCATION_DATA_KEYS)
      .map { |id, data| LocationRecord.new(id, data) }
      .select { |record| active_module_record?(record) }
      .each_with_object({}) do |record, lookup|
        label = gram_panchayat_name_from_record(record)
        next if label.blank? || code_like_location_value?(label)

        %w[gp_code gram_code gram_panchayat_code gram_panchayat_id gram_panchayat gram_panchayat_name gp_name gram_name name].each do |key|
          value = record.data[key].to_s.strip
          lookup[value.downcase] = label if value.present? && code_like_location_value?(value)
        end
      end
  end

  def gram_panchayat_name_by_location(record, code)
    normalized_code = normalize_dashboard_text(code)
    return "" if normalized_code.blank?

    state = normalize_dashboard_text(first_present_data(record, "state", "state_name"))
    district = normalize_dashboard_text(first_present_data(record, "district", "district_name"))
    block = normalize_dashboard_text(first_present_data(record, "block", "block_name", "cd_block_name"))
    return "" if state.blank? || district.blank? || block.blank?

    @gram_panchayat_names_by_location ||= gram_panchayat_location_records.each_with_object({}) do |candidate, lookup|
      label = gram_panchayat_name_from_record(candidate)
      next if code_like_location_value?(label)

      location = [
        normalize_dashboard_text(first_present_data(candidate, "state", "state_name")),
        normalize_dashboard_text(first_present_data(candidate, "district", "district_name")),
        normalize_dashboard_text(first_present_data(candidate, "block", "block_name", "cd_block_name"))
      ]
      %w[gp_code gram_code gram_panchayat_code gram_panchayat_id gram_panchayat gram_panchayat_name gp_name gram_name name].each do |key|
        lookup_key = [*location, normalize_dashboard_text(candidate.data[key])]
        lookup[lookup_key] = label unless lookup.key?(lookup_key)
      end
    end
    @gram_panchayat_names_by_location[[state, district, block, normalized_code]]
  end

  def module_field_aliases(field)
    @module_field_aliases ||= {
      "GP Code" => ["gp_code", "gram_code"],
      "Gram Code" => ["gp_code", "gram_code"],
      "Gram Panchayat Name" => ["gram_panchayat_name", "gram_panchayat", "gram_name"],
      "Gram Panchayat" => ["gram_panchayat", "gram_panchayat_name", "gram_name"],
      "Completion Date" => ["completion_date", "date"],
      "Date" => ["completion_date", "date"],
      "Village Name" => ["village_name", "village", "name"],
      "Village Code" => ["village_code"],
      "Block Name" => ["block_name", "block", "cd_block_name"],
      "Block Code" => ["block_code", "cd_block_code"],
      "District Name" => ["district_name", "district"],
      "District Code" => ["district_code"],
      "Jeevika Jankar Type" => ["jeevika_jankar_type", "vrp_type", "select_vrp_type"],
      "Jeevika Jankar Type Name" => ["jeevika_jankar_type_name", "vrp_type_name", "position_type_name"],
      "FCO Name" => ["fco_name", "trainee_department", "department", "fcoc_name"],
      "Cluster Coordinator Name" => ["cluster_coordinator_name", "internal_trainer_name_1"],
      "Agronomist Name" => ["agronomist_name", "internal_trainer_name_2"],
      "Main Activity" => ["main_activity", "training_topic", "activity_group", "activity_group_name"],
      "Sub Activity" => ["sub_activity", "training_subject", "activity_name", "vrp_activity_name"],
      "State Name" => ["state_name", "state"],
      "State Code" => ["state_code"],
      "Evidence/Documentation Pdf" => ["training_register_upload", "evidence_documentation_pdf"],
      "Opening/Introduction Photo" => ["photo_front_view", "opening_introduction_photo"],
      "Training Major Work Indicator Photo" => ["photo_back_view", "training_major_work_indicator_photo"],
      "Farmer Interaction Photo" => ["photo_close_up_view", "farmer_interaction_photo"],
      "Wide Group Photo" => ["photo_long_shot", "wide_group_photo"]
    }
    @module_field_aliases.fetch(field.to_s, [])
  end

  def module_record_params
    params.require(:module_record).permit!
  end

  def normalized_module_data
    data = module_record_params.to_h.transform_values { |value| normalize_module_param_value(value) }

    if record_source_slug == "jeevika-jankar-transfer"
      actor = current_app_user || {}
      data["transfer_by_name"] = actor["name"].presence || actor["username"].presence || actor["user_name"].to_s
      data["transfer_by_id"] = actor["id"].to_s
      data["transfer_by_record_type"] = actor["record_type"].to_s
    end

    if record_source_slug == "training-form"
      photos = TrainingEditApproval::PHOTO_VIEW_FIELDS.keys.flat_map { |key| Array(data[key]) }.compact_blank
      if photos.any?
        data["training_photo_upload_with_geo_tag"] = (Array(data["training_photo_upload_with_geo_tag"]) + photos).compact_blank.uniq
      end
    end

    if record_source_slug == "access-control"
      data["module_names"] ||= []
      data["sub_module_names"] ||= []
      data["stakeholder"] = data["stakeholder_name"] if data["stakeholder_name"].present?
      data["vrp_type"] = data["jeevika_jankar_type"] if data["jeevika_jankar_type"].present?
      data["jeevika_jankar_type"] = data["vrp_type"].presence || data["select_vrp_type"] if data["jeevika_jankar_type"].blank?
    end

    if record_source_slug == "user-hierarchy-mapping"
      level_1_ref = resolve_user_hierarchy_ref(data.delete("level_1_user_ref").presence || data["level_1_user"])
      if level_1_ref
        data["level_1_user"] = level_1_ref[:label]
        data["level_1_user_id"] = level_1_ref[:id]
        data["level_1_user_record_type"] = level_1_ref[:record_type]
      else
        data["level_1_user"] = ""
        data["level_1_user_id"] = nil
        data["level_1_user_record_type"] = nil
      end
      level_2_mappings = normalize_user_hierarchy_mappings(data)
      level_2_users = level_2_mappings.filter_map { |mapping| mapping["level_2_user"].presence }.uniq

      data["level_2_mappings"] = level_2_mappings
      data["level_2_users"] = level_2_users
      data["level_2_user"] = level_2_users.join(", ")
      data["level_2_user_ids"] = level_2_mappings.filter_map { |mapping| mapping["level_2_user_id"] }.uniq
      data["level_2_user_record_types"] = level_2_mappings.filter_map { |mapping| mapping["level_2_user_record_type"] }.uniq
      data["level_2_user_id"] = data["level_2_user_ids"].first
      data["level_3_user_ids"] = level_2_mappings.flat_map { |mapping| Array(mapping["level_3_user_ids"]) }.uniq
      data["level_3_user_record_types"] = level_2_mappings.flat_map { |mapping| Array(mapping["level_3_user_record_types"]) }.uniq
      data["level_3_user_id"] = data["level_3_user_ids"].first
      data["level_3_users"] = []
      data["level_3_user"] = ""
      data["status"] = data["status"].presence || "Active"
    end

    if record_source_slug == "parent-office-add"
      data["parent_office_type"] = data["parent_office_type"].presence || (data["parent_office"].present? ? "Sub Parent Office" : "Parent Office")
      data["parent_office"] = "" if data["parent_office_type"] == "Parent Office"
    end

    data = normalize_training_form_data(data) if record_source_slug == "training-form"
    data = normalize_add_farmer_form_data(data) if record_source_slug == "add-farmer-form"
    data = normalize_seed_distribution_target_data(data) if other_target_record_source?
    data = normalize_jeevika_jankar_bill_data(data) if record_source_slug == "jeevika-jankar-bill-process"
    data = normalize_seed_product_data(data) if record_source_slug == "seed-product-master"
    normalize_field_source_references!(data)
    normalize_jeevika_jankar_transfer_reference_ids!(data)

    data
  end

  def reject_invalid_training_view_uploads
    return false unless record_source_slug == "training-form"

    errors = TrainingEditApproval::PHOTO_VIEW_FIELDS.flat_map do |key, label|
      uploads = Array(module_record_params[key]).flatten.filter_map { |upload| upload if upload.respond_to?(:original_filename) }
      field_errors = []
      if uploads.size > 5
        field_errors << "#{label}: maximum 5 photos are allowed."
      end
      uploads.each do |upload|
        ext = File.extname(upload.original_filename.to_s).downcase
        is_image_type = FarmerTargetApi::TRAINING_PHOTO_CONTENT_TYPES.include?(upload.content_type.to_s.downcase) ||
                        %w[.jpg .jpeg .png .webp .heic .heif].include?(ext)
        if upload.size > 5.megabytes
          field_errors << "#{label}: maximum file size is 5 MB."
        elsif !is_image_type
          field_errors << "#{label}: select an image (JPEG, PNG, WebP, HEIC or HEIF)."
        end
      end
      field_errors
    end
    errors += training_register_upload_errors
    return false if errors.empty?

    @records = module_records_required_for_show? ? module_records : []
    flash.now[:alert] = errors.to_sentence
    render :show, status: :unprocessable_entity
    true
  end

  OTHER_TARGET_UPLOAD_FIELDS = {
    "attachment_upload" => "Attachment Upload",
    "field_photo" => "Field Photo"
  }.freeze
  OTHER_TARGET_UPLOAD_LIMIT = 5
  # Attachment Upload carries paperwork, not pictures.
  OTHER_TARGET_ATTACHMENT_EXTENSIONS = %w[.pdf .xlsx .xls .csv].freeze

  # Both Other Target upload fields take up to 5 files of 5 MB each.  The form
  # limits this as well, so this guards direct posts.  Scoped to Other Target
  # alone: Seed Distribution and PAPL360 keep their unrestricted single upload.
  def reject_invalid_other_target_uploads
    return false unless record_source_slug == "other-target"

    errors = OTHER_TARGET_UPLOAD_FIELDS.flat_map do |key, label|
      uploads = Array(module_record_params[key]).flatten.filter_map do |upload|
        upload if upload.respond_to?(:original_filename)
      end
      field_errors = []
      field_errors << "#{label}: maximum #{OTHER_TARGET_UPLOAD_LIMIT} files are allowed." if uploads.size > OTHER_TARGET_UPLOAD_LIMIT
      field_errors << "#{label}: maximum file size is 5 MB." if uploads.any? { |upload| upload.size > 5.megabytes }
      if key == "attachment_upload" && uploads.any? { |upload| OTHER_TARGET_ATTACHMENT_EXTENSIONS.exclude?(File.extname(upload.original_filename).downcase) }
        field_errors << "#{label}: only PDF or Excel files are allowed."
      end
      field_errors
    end
    return false if errors.empty?

    @records = module_records_required_for_show? ? module_records : []
    flash.now[:alert] = errors.to_sentence
    render :show, status: :unprocessable_entity
    true
  end

  TRAINING_REGISTER_CONTENT_TYPES = %w[application/pdf application/x-pdf application/octet-stream binary/octet-stream].freeze

  # Evidence/Documentation accepts a PDF only; the file picker is limited to
  # PDFs too, so this guards direct posts and browsers that ignore `accept`.
  def training_register_upload_errors
    Array(module_record_params["training_register_upload"]).filter_map do |upload|
      next unless upload.respond_to?(:original_filename)

      ext = File.extname(upload.original_filename.to_s).downcase
      is_pdf = ext == ".pdf" && (TRAINING_REGISTER_CONTENT_TYPES.include?(upload.content_type.to_s.downcase) || upload.content_type.blank?)

      if upload.size > 5.megabytes
        "Evidence/Documentation PDF: maximum file size is 5 MB."
      elsif !is_pdf
        "Evidence/Documentation PDF: only PDF files are allowed."
      end
    end
  end

  def normalize_module_param_value(value)
    case value
    when Array
      value.map { |item| normalize_module_param_value(item) }.compact_blank
    when Hash, ActionController::Parameters
      value.to_h.transform_values { |item| normalize_module_param_value(item) }
    else
      value.respond_to?(:original_filename) ? store_uploaded_module_file(value) : value
    end
  end

  def normalize_jeevika_jankar_bill_data(data)
    stamp_jeevika_jankar_bill_creator!(data)

    bill_items = data["bill_items"]
    bill_items = bill_items.values if bill_items.is_a?(Hash)
    bill_items = Array(bill_items).filter_map do |item|
      next unless item.respond_to?(:to_h)

      item = item.to_h
      item["farmer_details"] = parse_bill_farmer_details(item["farmer_details"])
      item["achievement_count"] = numeric_string(item["achievement_count"])
      item["target_quantity"] = numeric_string(item["target_quantity"])
      item["assigned_count"] = numeric_string(item["assigned_count"])
      item["same_activity_count"] = numeric_string(item["same_activity_count"])
      item["other_activity_count"] = numeric_string(item["other_activity_count"])
      item["main_activity_type"] = item["main_activity_type"].presence || data["main_activity_type"].presence || "Training"
      item["achievement_entry_mode"] = item["achievement_entry_mode"].presence || data["achievement_entry_mode"].presence || "Auto Fill"
      item["pending_count"] = dashboard_quantity([item["assigned_count"].to_f - item["achievement_count"].to_f, 0].max)
      item["rate"] = decimal_string(item["rate"])
      item["amount"] = decimal_string(item["achievement_count"].to_f * item["rate"].to_f)
      item
    end

    bill_totals = jeevika_jankar_bill_item_totals(bill_items)

    data["invoice_no"] = data["invoice_no"].presence || generated_jeevika_jankar_invoice_no
    data["invoice_date"] = data["invoice_date"].presence || Date.current.to_s
    data["select_vrp_name"] = jeevika_jankar_vrp_label(data["select_vrp"])
    data["main_activity_type"] = data["main_activity_type"].presence || "Training"
    data["achievement_entry_mode"] = data["achievement_entry_mode"].presence || "Auto Fill"
    data["bill_items"] = bill_items
    data["total_target"] = dashboard_quantity(bill_totals[:target])
    data["total_achievement"] = dashboard_quantity(bill_totals[:achievement])
    payment = decimal_value(data["grand_total"])
    data["grand_total"] = payment ? format("%.2f", payment) : data["grand_total"].to_s
    data["status"] = data["status"].presence || "Submitted (Not sent for approval)"
    data["record_state"] = data["record_state"].presence || "Active"
    data
  end

  def jeevika_jankar_bill_total_target(record)
    summary = jeevika_jankar_bill_process_totals(record)
    return summary[:target] if summary

    totals = jeevika_jankar_bill_item_totals(record.data["bill_items"])
    return dashboard_quantity(totals[:target]) if totals[:has_items]

    record.data["total_target"].presence || "0"
  end

  def jeevika_jankar_bill_total_achievement(record)
    summary = jeevika_jankar_bill_process_totals(record)
    return summary[:achievement] if summary

    live_training_total = jeevika_jankar_live_training_achievement(record)
    return dashboard_quantity(live_training_total) unless live_training_total.nil?

    totals = jeevika_jankar_bill_item_totals(record.data["bill_items"])
    return dashboard_quantity(totals[:achievement]) if totals[:has_items]

    record.data["total_achievement"].presence || "0"
  end

  def jeevika_jankar_live_training_achievement(record)
    vrp_id = record.data["select_vrp"].to_s
    month = record.data["bill_month"].to_s
    vrp = cached_vrp_lookup(vrp_id)
    return nil if vrp_id.blank? || month.blank? || vrp.blank?

    targets = jeevika_jankar_bill_target_records(selected_vrp_ids: [vrp.id.to_s], vrp_id: vrp.id.to_s, month_name: month)
    return nil if targets.blank?

    activity_settings = jeevika_jankar_main_activity_settings
    sub_activity_settings = jeevika_jankar_sub_activity_settings(activity_settings)
    training_targets = targets.select do |target|
      setting = jeevika_jankar_activity_setting_for(target, activity_settings, sub_activity_settings)
      setting.blank? || training_main_activity_type?(setting[:main_activity_type])
    end
    return nil if training_targets.blank?

    candidates = training_targets.flat_map { |target| dashboard_training_candidates_for_target(target) }.to_set
    training_records = dashboard_training_form_records_for_month(month).select do |training|
      next false unless candidates.include?(training)

      training_targets.any? do |target|
        training_record_matches_dashboard_target?(training, target, [])
      end
    end.uniq(&:id)

    training_records.sum { |training| training_form_achievement_count(training) }
  end

  def jeevika_jankar_bill_item_totals(items)
    rows = items.is_a?(Hash) ? items.values : Array(items)
    rows = rows.select { |item| item.respond_to?(:to_h) }.map(&:to_h)
    grouped_totals = {}

    totals = rows.each_with_object({ target: 0.0, achievement: 0.0, has_items: rows.any? }) do |item, result|
      target_quantity = dashboard_numeric(item["target_quantity"])
      assigned_count = dashboard_numeric(item["assigned_count"])
      target = if normalize_dashboard_text(item["main_activity_type"]) == "other"
        target_quantity
      else
        assigned_count.positive? ? assigned_count : target_quantity
      end
      achievement = dashboard_numeric(item["achievement_count"])
      target_key = item["target_mapping_id"].to_s.presence

      if target_key.present?
        grouped_totals[target_key] ||= { target: 0.0, achievement: 0.0 }
        grouped_totals[target_key][:target] = [grouped_totals[target_key][:target], target].max
        grouped_totals[target_key][:achievement] += achievement
      else
        result[:target] += target
        result[:achievement] += achievement
      end
    end

    grouped_totals.each_value do |grouped_total|
      totals[:target] += grouped_total[:target]
      totals[:achievement] += grouped_total[:achievement]
    end

    totals
  end

  def jeevika_payment_detail_error_messages(raw_data, selected_bill_ids, selected_records)
    month_mode = raw_data["approval_date"].blank? && raw_data.key?("payment_month")
    period_field = month_mode ? { "payment_month" => "Bill Month" } : { "approval_date" => "Approval Date" }
    errors = missing_required_data_errors(
      raw_data,
      period_field.merge(
        "transaction_id" => "Transaction ID",
        "transaction_type" => "Transaction Type",
        "transaction_date" => "Transaction Date"
      )
    )

    errors << "Kam se kam ek Jeevika Jankar select karein." if selected_bill_ids.blank?
    errors << "Selected Jeevika Jankar final approved ya unpaid nahi hai." if selected_bill_ids.any? && selected_records.blank?
    if selected_records.any? && selected_records.size != selected_bill_ids.size
      errors << "Kuch selected Jeevika Jankar final approved ya unpaid nahi hain."
    end

    transaction_type = raw_data["transaction_type"].to_s.strip.upcase
    if raw_data["transaction_type"].present? && !JEEVIKA_PAYMENT_TRANSACTION_TYPES.include?(transaction_type)
      errors << "Transaction Type NEFT, RTGS ya IMPS me se select karein."
    end

    selected_dates = selected_records.map { |record| jeevika_bill_final_approval_date(record) }.uniq
    if raw_data["approval_date"].present? && selected_dates.any? && selected_dates != [raw_data["approval_date"].to_s]
      errors << "Selected Jeevika Jankar chosen approval date ke hone chahiye."
    end

    month_key = raw_data["payment_month"].to_s
    if month_mode && month_key.present? &&
        selected_records.any? { |record| jeevika_payment_month_key(record.data["bill_month"], record.data["financial_year"]) != month_key }
      errors << "Selected Jeevika Jankar chosen bill month ke hone chahiye."
    end

    errors
  end

  # Month-wise payment: the bills of one payment can carry several approval
  # dates, so the record keeps every date (each payment item still keeps its
  # own) plus the bill month / financial year it was paid for.
  def apply_jeevika_payment_month_data!(raw_data, selected_records)
    month_key = raw_data.delete("payment_month").to_s
    return raw_data if raw_data["approval_date"].present? && month_key.blank?

    raw_data["approval_date"] = selected_records.map { |record| jeevika_bill_final_approval_date(record) }
      .compact_blank.uniq.sort.reverse.join(", ")
    months = selected_records.map { |record| record.data["bill_month"].to_s.strip }.compact_blank.uniq
    years = selected_records.map { |record| record.data["financial_year"].to_s.strip }.compact_blank.uniq
    raw_data["bill_month"] = months.join(", ") if months.any?
    raw_data["financial_year"] = years.join(", ") if years.any?
    raw_data
  end

  # One bill month is identified by month name plus financial year, so
  # "October 2025-2026" and "October 2026-2027" stay separate.
  def jeevika_payment_month_key(bill_month, financial_year)
    month = bill_month.to_s.strip
    month = "" if month == "-"
    year = financial_year.to_s.strip
    year = "" if year == "-"
    return "" if month.blank?

    [month.downcase.capitalize, year].join("|")
  end

  def jeevika_payment_month_label(month_key)
    month, year = month_key.to_s.split("|", 2)
    [month, year.presence].compact.join(" ")
  end

  # Newest financial year first, then the latest month of that year (April is
  # the first month of a financial year).
  def jeevika_payment_month_options(rows)
    keys = Array(rows).map { |row| jeevika_payment_month_key(row[:bill_month], row[:financial_year]) }.compact_blank.uniq
    keys.sort_by do |key|
      month, year = key.split("|", 2)
      month_number = Date::MONTHNAMES.index(month) || 0
      fiscal_position = month_number.zero? ? -1 : (month_number - 4) % 12
      [-year.to_s[/\d{4}/].to_i, -fiscal_position, key]
    end
  end

  # One mail per paid bill, with every payment detail. Recipients follow
  # JeevikaPaymentMailer.recipient_for (test address / real JJ / nobody).
  # Goes through krai (JeevikaPaymentMailRelay) once JJ_PAYMENT_MAIL_RELAY_URL
  # is set, otherwise through SMTP.
  # A mail failure never blocks the payment, which is already saved.
  def send_jeevika_payment_emails(raw_data, selected_records)
    return "" unless JeevikaPaymentMailer.enabled?

    sent = 0
    failed = 0
    skipped = 0
    selected_records.each do |record|
      details = jeevika_payment_mail_details(record, raw_data)
      recipient = JeevikaPaymentMailer.recipient_for(details[:jj_email])
      if recipient.blank?
        skipped += 1
        next
      end

      if JeevikaPaymentMailRelay.enabled?
        JeevikaPaymentMailRelay.deliver!(recipient, details)
      else
        JeevikaPaymentMailer.payment_updated(recipient, details).deliver_now
      end
      sent += 1
    rescue StandardError => e
      failed += 1
      Rails.logger.warn("[Payment Mail] Failed for bill ##{record.id}: #{e.class} - #{e.message}")
    end

    parts = []
    parts << "Mail sent: #{sent}." if sent.positive?
    parts << "Mail failed: #{failed}." if failed.positive?
    parts << "Mail skipped (no email): #{skipped}." if skipped.positive?
    parts.join(" ")
  end

  def jeevika_payment_mail_details(record, raw_data)
    vrp = jeevika_bill_vrp(record)
    name = jeevika_jankar_display_name(
      record.data["select_vrp_name"].presence || jeevika_jankar_vrp_label(record.data["select_vrp"]) || vrp&.name
    ).presence || vrp&.name.to_s
    user = current_app_user || {}
    {
      bill_id: record.id.to_s,
      jj_id: record.data["select_vrp"].to_s,
      jj_email: vrp&.email.to_s.strip,
      name: name,
      mobile_no: vrp&.mobile_no.to_s,
      financial_year: record.data["financial_year"].to_s,
      bill_month: record.data["bill_month"].to_s,
      approval_date_label: bill_display_date(jeevika_bill_final_approval_date(record)),
      amount: format("%.2f", jeevika_jankar_bill_total_payment(record).to_f),
      transaction_id: raw_data["transaction_id"].to_s.strip,
      transaction_type: raw_data["transaction_type"].to_s.strip.upcase,
      transaction_date_label: bill_display_date(raw_data["transaction_date"]),
      updated_at_label: Time.current.in_time_zone(Time.zone).strftime("%d/%m/%Y %I:%M %p"),
      updated_by: user["name"].presence || user["username"].to_s
    }
  end

  def jeevika_payment_mail_total(summaries)
    totals = Hash.new(0)
    Array(summaries).each do |summary|
      summary.to_s.scan(/Mail (sent|failed|skipped \(no email\)): (\d+)\./) { |kind, count| totals[kind] += count.to_i }
    end
    totals.filter_map { |kind, count| "Mail #{kind}: #{count}." if count.positive? }.join(" ")
  end

  def jeevika_payment_sms_total(summaries)
    totals = Hash.new(0)
    Array(summaries).each do |summary|
      summary.to_s.scan(/SMS (sent|failed|skipped): (\d+)\./) { |kind, count| totals[kind] += count.to_i }
    end
    totals.filter_map { |kind, count| "SMS #{kind}: #{count}." if count.positive? }.join(" ")
  end

  def normalized_jeevika_payment_detail_data(raw_data, selected_records)
    stamp_jeevika_jankar_bill_creator!(raw_data)

    payment_items = selected_records.map do |record|
      {
        "bill_id" => record.id.to_s,
        "jeevika_jankar_id" => record.data["select_vrp"].to_s,
        "jeevika_jankar_name" => jeevika_jankar_display_name(record.data["select_vrp_name"].presence || jeevika_jankar_vrp_label(record.data["select_vrp"])),
        "financial_year" => record.data["financial_year"].to_s,
        "bill_month" => record.data["bill_month"].to_s,
        "approval_date" => jeevika_bill_final_approval_date(record),
        "amount" => format("%.2f", jeevika_jankar_bill_total_payment(record).to_f)
      }
    end

    data = raw_data.except("selected_bill_ids", "transaction_file", "excel_file")
    data["selected_bill_ids"] = selected_records.map { |record| record.id.to_s }
    data["payment_items"] = payment_items
    data["selected_count"] = selected_records.size.to_s
    data["transaction_type"] = raw_data["transaction_type"].to_s.strip.upcase
    total_payment = selected_records.sum { |record| jeevika_jankar_bill_total_payment(record).to_f }
    data["jeevika_jankar_payment_amount"] = format("%.2f", total_payment)
    data["status"] = "Paid"
    data["transaction_file"] = store_uploaded_module_file(raw_data["transaction_file"]) if raw_data["transaction_file"].respond_to?(:original_filename)
    data["excel_file"] = store_uploaded_module_file(raw_data["excel_file"]) if raw_data["excel_file"].respond_to?(:original_filename)
    data
  end

  def send_jeevika_payment_advice_sms(raw_data, selected_records)
    reference_number = raw_data["transaction_id"].to_s.strip
    transaction_date = raw_data["transaction_date"]
    sent = 0
    failed = 0
    skipped = 0

    selected_records.each do |record|
      vrp = jeevika_bill_vrp(record)
      mobile = vrp&.mobile_no.to_s.strip
      beneficiary_name = jeevika_jankar_display_name(
        record.data["select_vrp_name"].presence || jeevika_jankar_vrp_label(record.data["select_vrp"]) || vrp&.name
      ).presence || vrp&.name.to_s

      if mobile.blank? || beneficiary_name.blank?
        skipped += 1
        Rails.logger.warn("[Payment SMS] Skipped bill ##{record.id}: missing mobile or beneficiary name.")
        next
      end

      result = PaymentAdviceSmsSender.new(
        mobile,
        reference_number: reference_number,
        amount: jeevika_jankar_bill_total_payment(record).to_f,
        beneficiary_name: beneficiary_name,
        transaction_date: transaction_date
      ).deliver

      if result.success?
        sent += 1
      else
        failed += 1
        Rails.logger.warn("[Payment SMS] Failed for #{mobile}: #{result.message}")
      end
    end

    parts = []
    parts << "SMS sent: #{sent}." if sent.positive?
    parts << "SMS failed: #{failed}." if failed.positive?
    parts << "SMS skipped: #{skipped}." if skipped.positive?
    parts.join(" ")
  end

  def jeevika_bill_final_approval_date(record)
    approval_history = jeevika_bill_approval_history(record)
      .select { |history| history.data["action"].to_s == "Approved" }
      .sort_by { |history| parse_bill_datetime(history.data["action_at"]) || history.created_at }

    value = approval_history.last&.data&.[]("action_at").presence || record&.data&.[]("final_approved_at").presence || record&.updated_at&.to_date || record&.created_at&.to_date
    parse_bill_datetime(value)&.to_date&.to_s || parse_module_date(value)&.to_s || value.to_s
  rescue ArgumentError, TypeError
    record&.updated_at&.to_date&.to_s || record&.created_at&.to_date&.to_s
  end

  def stamp_jeevika_jankar_bill_creator!(data)
    user = current_app_user || {}
    data["created_by_record_type"] = data["created_by_record_type"].presence || user["record_type"].to_s
    data["created_by_id"] = data["created_by_id"].presence || user["id"].to_s
    data["created_by_username"] = data["created_by_username"].presence || user["username"].presence || user["user_name"].to_s
    data["created_by_name"] = data["created_by_name"].presence || user["name"].to_s
    data["created_by_email"] = data["created_by_email"].presence || user["email"].to_s
  end

  def jeevika_jankar_vrp_label(vrp_id)
    return "" if vrp_id.blank? || !model_ready?(:Vrp)

    vrp = cached_vrp_lookup(vrp_id)
    return "" unless vrp

    vrp&.name.presence || vrp&.user_name.presence || "Jeevika Jankar ##{vrp.id}"
  end

  def jeevika_jankar_display_name(value)
    value.to_s.strip.sub(/\s*-\s*\d{6,}\z/, "")
  end

  def bill_display_date(value)
    parse_module_date(value)&.strftime("%d/%m/%Y") || value.to_s.presence || "-"
  end

  def bill_display_datetime(value)
    parse_bill_datetime(value)&.in_time_zone(Time.zone)&.strftime("%d-%b-%Y %I:%M %p") || "-"
  rescue ArgumentError, TypeError
    "-"
  end

  def parse_bill_datetime(value)
    case value
    when ActiveSupport::TimeWithZone, Time, DateTime
      value
    else
      Time.zone.parse(value.to_s)
    end
  end

  def jeevika_bill_vrp(record)
    return nil unless model_ready?(:Vrp)

    data = record&.data || {}
    [data["select_vrp"], data["vrp_id"], data["select_vrp_name"]].each do |value|
      vrp = cached_vrp_lookup(value)
      return vrp if vrp
    end
    jeevika_bill_detail_rows(record).each do |item|
      [item["vrp_id"], item["vrp_name"]].each do |value|
        vrp = cached_vrp_lookup(value)
        return vrp if vrp
      end
    end
    nil
  end

  def jeevika_bill_cc_name(record)
    [jeevika_bill_vrp(record)&.cluster_incharge, record.data["cluster_incharge"], record.data["cc_name"]].each do |value|
      label = value.to_s.strip
      return label unless label.blank? || label.match?(/\A(?:-|null|nil)\z/i)
    end
    jeevika_bill_detail_rows(record).each do |item|
      [item["cluster_incharge"], item["cc_name"]].each do |value|
        label = value.to_s.strip
        return label unless label.blank? || label.match?(/\A(?:-|null|nil)\z/i)
      end
    end
    "-"
  end

  def first_present_from_items(items, *keys)
    items.each do |item|
      keys.each do |key|
        value = item[key].presence
        return value if value.present?
      end
    end

    nil
  end

  def jeevika_bill_staff_scope
    return nil if admin_dashboard_user? || vrp_login_user? || dashboard_global_view_user?

    return @jeevika_bill_staff_scope if defined?(@jeevika_bill_staff_scope)

    @jeevika_bill_staff_scope = begin
      roles = %w[role role_name stakeholder_role user_management_role person_type designation]
        .filter_map { |key| current_app_user&.dig(key).presence }
        .map { |role| AgreementVrpScope.normalize_text(role) }
      if roles.any? { |role| role.match?(/\A(?:cc|cluster)(?:\s|\z)/) }
        :cluster
      elsif dashboard_agronomics_login? || dashboard_source_fcoc_login?
        :office
      elsif module_cluster_incharge_login?
        :cluster
      end
    end
  end

  def jeevika_bill_staff_vrp_ids
    @jeevika_bill_staff_vrp_ids ||= if jeevika_bill_staff_scope == :cluster
      module_cluster_visible_vrp_ids.map(&:to_s).to_set
    else
      offices = AgreementVrpScope.user_office_keys(current_app_user)
      Vrp.select(:id, :fcoc).filter_map do |vrp|
        key = AgreementVrpScope.office_key(vrp.fcoc)
        vrp.id.to_s if key.present? && offices.include?(key)
      end.to_set
    end
  end

  def jeevika_bill_fcoc_name(record)
    jeevika_bill_vrp_for_visibility(record)&.fcoc.to_s.strip.presence ||
      first_present_data(record, "fcoc", "fcoc_name", "fco_name", "trainee_department").presence || "-"
  end

  def jeevika_jankar_bill_record_visible?(record)
    return true if admin_dashboard_user?
    return false unless record&.data.present?
    # A Jeevika Jankar login sees only their own bills, whatever menus Access
    # Control gives them. The creator and registration checks below compare
    # User ids, which can equal a Jeevika Jankar's id.
    if vrp_login_user?
      vrp = jeevika_bill_vrp_for_visibility(record)
      return vrp.present? && vrp.id.to_s == current_vrp_record&.id.to_s
    end
    if jeevika_bill_staff_scope.present?
      vrp = jeevika_bill_vrp_for_visibility(record)
      return false unless vrp
      return true if jeevika_bill_staff_vrp_ids.include?(vrp.id.to_s)

      # A cluster incharge still sees the bills of the Jeevika Jankars mapped
      # under them. This branch returned before that was ever checked, which
      # left their Bill List empty.
      return module_cluster_incharge_login? && module_cluster_visible_vrp_id?(vrp.id.to_s)
    end
    return true if jeevika_bill_created_by_current_user?(record)
    return true if jeevika_bill_approver_visible?(record)

    vrp = jeevika_bill_vrp_for_visibility(record)
    return false unless vrp
    return true if vrp_login_user? && vrp.id.to_s == current_vrp_record&.id.to_s
    return true if jeevika_bill_vrp_registered_by_current_user?(vrp)
    return true if jeevika_bill_vrp_office_visible?(vrp)
    return true if module_cluster_visible_vrp_id?(vrp.id.to_s)

    false
  end

  def jeevika_jankar_payment_module_access?(slug)
    return true if admin_dashboard_user?

    keys = helpers.allowed_sidebar_keys
    return false if keys.blank?

    keys.include?(slug.to_s)
  end

  def jeevika_jankar_payment_list_user?
    jeevika_jankar_payment_module_access?("jeevika-jankar-payment-list")
  end

  def jeevika_jankar_bill_downloadable?(record)
    return true if jeevika_jankar_bill_record_visible?(record)
    return true if jeevika_bill_final_approved?(record) && jeevika_jankar_payment_list_user? && !vrp_login_user?

    false
  end

  def module_record_visible_for_current_context?(record)
    return jeevika_jankar_bill_record_visible?(record) if record&.module_slug == "jeevika-jankar-bill-process" || record_source_slug == "jeevika-jankar-bill-process"
    return target_record_visible?(record) if TARGET_RECORD_MODULE_SLUGS.include?(record&.module_slug) || target_record_source?

    true
  end

  def jeevika_bill_vrp_for_visibility(record)
    vrp_id = record.data["select_vrp"].presence || record.data["vrp_id"].presence || record.data["jeevika_jankar_id"].presence
    return if vrp_id.blank? || !model_ready?(:Vrp)

    cached_vrp_lookup(vrp_id)
  end

  def jeevika_bill_created_by_current_user?(record)
    data = record.data
    current_user_values = normalized_visibility_values(
      current_app_user&.dig("username"),
      current_app_user&.dig("user_name"),
      current_app_user&.dig("name"),
      current_app_user&.dig("email")
    )
    creator_values = normalized_visibility_values(
      data["created_by_username"],
      data["created_by_name"],
      data["created_by_email"]
    )
    return (current_user_values & creator_values).any? if creator_values.any?

    creator_record_type = data["created_by_record_type"].to_s
    current_record_type = current_app_user&.dig("record_type").to_s
    return false if creator_record_type.blank? || current_record_type.blank?
    return false unless creator_record_type.casecmp(current_record_type).zero?

    data["created_by_id"].present? && data["created_by_id"].to_s == current_app_user&.dig("id").to_s
  end

  def jeevika_bill_pending_for_current_approver?(record)
    status = jeevika_bill_status_label(record).to_s
    return false unless status.downcase.include?("pending")

    jeevika_bill_current_approver?(record) ||
      dashboard_user_label_matches?(status.sub(/\Apending\s+at\s+/i, ""), current_dashboard_user_labels)
  end

  # An approver must retain access after acting on a bill so that both pending
  # and previously approved/rejected bills remain available in their list.
  def jeevika_bill_approver_visible?(record)
    return true if jeevika_bill_pending_for_current_approver?(record)

    labels = current_dashboard_user_labels
    return false if labels.blank?

    jeevika_bill_approval_history(record).any? do |history|
      dashboard_user_label_matches?(history.data["approver"], labels) ||
        dashboard_user_label_matches?(history.data["action_by"], labels)
    end
  end

  def jeevika_bill_vrp_registered_by_current_user?(vrp)
    current_ids = dashboard_current_app_user_ids.map(&:to_s)
    return true if vrp.created_by_id.present? && current_ids.include?(vrp.created_by_id.to_s)
    return true if vrp.respond_to?(:user_id) && vrp.user_id.present? && current_ids.include?(vrp.user_id.to_s)

    false
  end

  def jeevika_bill_vrp_office_visible?(vrp)
    vrp_fcoc_values = normalized_visibility_values(vrp.fcoc)
    vrp_to_values = normalized_visibility_values(vrp.to_name)
    current_fcoc_values = normalized_visibility_values(
      current_app_user&.dig("fcoc"),
      current_app_user&.dig("fcoc_name"),
      current_app_user&.dig("office_category"),
      current_app_user&.dig("parent_office")
    )
    current_to_values = normalized_visibility_values(
      current_app_user&.dig("to"),
      current_app_user&.dig("to_name"),
      current_app_user&.dig("sub_office_name"),
      current_app_user&.dig("office"),
      current_app_user&.dig("office_name")
    )

    current_office_values = (current_fcoc_values + current_to_values).uniq
    fcoc_matches = vrp_fcoc_values.any? && (vrp_fcoc_values & current_office_values).any?
    to_matches = vrp_to_values.any? && (vrp_to_values & current_office_values).any?

    return fcoc_matches || to_matches if vrp_fcoc_values.any? && vrp_to_values.any?
    return fcoc_matches if vrp_fcoc_values.any?
    return to_matches if vrp_to_values.any?

    false
  end

  def normalized_visibility_values(*values)
    Array(values)
      .flatten
      .compact_blank
      .map { |value| normalize_dashboard_user_label(value) }
      .reject(&:blank?)
      .uniq
  end

  def parse_bill_farmer_details(value)
    return value if value.is_a?(Array)

    JSON.parse(value.to_s)
  rescue JSON::ParserError
    []
  end

  def numeric_string(value)
    number = value.to_s.gsub(",", "").to_f
    number == number.to_i ? number.to_i.to_s : number.to_s
  end

  def decimal_string(value)
    format("%.2f", value.to_s.gsub(",", "").to_f)
  end

  def normalize_training_form_data(data)
    stamp_target_record_creator!(data) unless @record&.persisted?
    trainer_name, trainer_contact = @record&.persisted? ? [nil, nil] : training_trainer_defaults
    data["trainer_name"] = trainer_name if trainer_name.present?
    data["trainer_contact"] = trainer_contact if trainer_contact.present?
    data["fco_name"] = data["fco_name"].presence || data["trainee_department"].presence || training_trainee_department_default
    data["trainee_department"] = data["fco_name"] if data["trainee_department"].blank?
    data["cluster_coordinator_name"] = data["cluster_coordinator_name"].presence || data["internal_trainer_name_1"].presence
    data["agronomist_name"] = data["agronomist_name"].presence || data["internal_trainer_name_2"].presence
    data["main_activity_type"] = data["main_activity_type"].presence || "Training"
    main_activity_options = module_field_reference_options("Main Activity")
    main_activity_ids = Array(data["main_activity_ids"].presence || data["main_activity_id"]).map(&:to_s).reject(&:blank?)
    raw_main_activities = data["main_activity"].presence || data["training_topic"].presence
    raw_main_values = Array(raw_main_activities).map(&:to_s).map(&:strip).reject(&:blank?)
    main_activity_ids = raw_main_values if main_activity_ids.empty? && raw_main_values.any? { |value| main_activity_options.any? { |option| option[:id].to_s == value } }
    main_activities = if main_activity_ids.any?
      main_activity_options.filter_map { |option| option[:label] if main_activity_ids.include?(option[:id].to_s) }
    else
      raw_main_values
    end.uniq
    data["main_activity_ids"] = main_activity_ids.filter_map do |id|
      option = main_activity_options.find { |candidate| candidate[:id].to_s == id }
      option[:id].to_s.match?(/\A\d+\z/) ? option[:id].to_i : option[:id] if option
    end.uniq
    data["main_activities"] = main_activities
    data["main_activity"] = main_activities.one? ? main_activities.first : main_activities
    sub_activity_options = module_field_reference_options("Sub Activity")
    sub_activity_ids = Array(data["sub_activity_ids"].presence || data["sub_activity_id"]).map(&:to_s).reject(&:blank?)
    raw_sub_activities = data["sub_activity"].presence || data["training_subject"].presence
    sub_activities = if raw_sub_activities.is_a?(Array)
      raw_sub_activities
    else
      raw_sub_activities.to_s.split(/,\s*(?=\d+\.\s*)/)
    end
    raw_sub_values = sub_activities.map(&:to_s).map(&:strip).reject(&:blank?)
    sub_activity_ids = raw_sub_values if sub_activity_ids.empty? && raw_sub_values.any? { |value| sub_activity_options.any? { |option| option[:id].to_s == value } }
    sub_activities = if sub_activity_ids.any?
      sub_activity_options.filter_map { |option| option[:label] if sub_activity_ids.include?(option[:id].to_s) }
    else
      raw_sub_values
    end.uniq
    data["sub_activity_ids"] = sub_activity_ids.filter_map do |id|
      option = sub_activity_options.find { |candidate| candidate[:id].to_s == id }
      option[:id].to_s.match?(/\A\d+\z/) ? option[:id].to_i : option[:id] if option
    end.uniq
    data["sub_activities"] = sub_activities
    data["sub_activity"] = sub_activities.one? ? sub_activities.first : sub_activities
    data["training_topic"] = main_activities.join(", ") if main_activities.present?
    data["training_subject"] = sub_activities.join(", ") if sub_activities.present?

    matching_mappings = training_target_matches(data)
    if (mapping = matching_mappings.first)
      data["target_mapping_id"] = mapping[:target_mapping_id]
      data["target_mapping_ids"] = matching_mappings.map { |row| row[:target_mapping_id].to_s }.reject(&:blank?).uniq
      data["jeevika_jankar_id"] = mapping[:vrp_id]
      data["jeevika_jankar_name"] = mapping[:jeevika_jankar_name]
      data["jeevika_jankar_contact"] = mapping[:contact_number]
      data["trainer_name"] = mapping[:jeevika_jankar_name] if mapping[:jeevika_jankar_name].present?
      data["trainer_contact"] = mapping[:contact_number] if mapping[:contact_number].present?
    end

    selected_farmer_ids = Array(data["selected_farmer_ids"]).map(&:to_s).reject(&:blank?).uniq
    data["selected_farmer_ids"] = selected_farmer_ids
    data["selected_farmer_names"] = training_farmer_names(selected_farmer_ids)
    data["farmer_count"] = selected_farmer_ids.size.to_s
    data["total_farmer_count"] = selected_farmer_ids.size.to_s
    data.delete("status")
    data
  end

  def normalize_seed_distribution_target_data(data)
    stamp_target_record_creator!(data)
    data["main_activity_type"] = record_source_slug == "other-target-with-farmer" ? "Other with Farmer" : "Other"
    data["training_topic"] = data["training_topic"].presence || data["main_activity"].presence
    data["training_subject"] = data["training_subject"].presence || data["sub_activity"].presence
    data["completion_date"] = data["completion_date"].presence || data["date"].presence || Date.current.to_s
    data["date"] = data["completion_date"]

    if (mapping = seed_distribution_target_match(data))
      data["target_mapping_id"] = mapping[:target_mapping_id]
      data["jeevika_jankar_id"] = mapping[:vrp_id]
      data["jeevika_jankar_name"] = mapping[:jeevika_jankar_name]
      data["contact_number"] = mapping[:contact_number]
      data["jeevika_jankar_contact"] = mapping[:contact_number]
      data["department"] = mapping[:department]
      data["fcoc_name"] = mapping[:department]
      data["target"] = mapping[:target].to_s if data["target"].blank?
      data["main_activity"] = mapping[:training_topic]
      data["sub_activity"] = mapping[:training_subject]
    end

    selected_farmer_ids = Array(data["selected_farmer_ids"]).map(&:to_s).reject(&:blank?).uniq
    if record_source_slug != "other-target" && data["target_mapping_id"].present?
      pending_farmer_ids = pending_other_target_farmer_ids_for(data["target_mapping_id"])
      selected_farmer_ids &= pending_farmer_ids unless pending_farmer_ids.nil?
    end
    data["selected_farmer_ids"] = selected_farmer_ids
    data["selected_farmer_names"] = training_farmer_names(selected_farmer_ids)
    data["farmer_count"] = selected_farmer_ids.size.to_s if selected_farmer_ids.any?

    data["achievement"] = numeric_string(data["achievement"]) if data["achievement"].present?
    data["target"] = numeric_string(data["target"]) if data["target"].present?
    data.delete("status")
    data
  end

  def stamp_target_record_creator!(data)
    user = current_app_user || {}
    data["created_by_record_type"] = data["created_by_record_type"].presence || user["record_type"].to_s
    data["created_by_id"] = data["created_by_id"].presence || user["id"].to_s
    data["created_by_username"] = data["created_by_username"].presence || user["username"].presence || user["user_name"].to_s
    data["created_by_name"] = data["created_by_name"].presence || user["name"].to_s
    data["created_by_email"] = data["created_by_email"].presence || user["email"].to_s
  end

  def normalize_add_farmer_form_data(data)
    stamp_target_record_creator!(data)

    mapping = add_farmer_form_mapping_for(data["target_mapping_id"])
    if mapping
      data["vrp_id"] = mapping[:vrp_id]
      data["jeevika_jankar_id"] = mapping[:vrp_id]
      data["jeevika_jankar_name"] = mapping[:jeevika_jankar_name]
      data["contact_number"] = mapping[:contact_number]
      data["fco_id"] = mapping[:fco_id]
      data["fco_name"] = mapping[:fco_name]
      data["ics_id"] = mapping[:ics_id]
      data["ics_name"] = mapping[:ics_name]
      data["village_id"] = mapping[:village_id]
      data["village_name"] = mapping[:village_name]
      data["mapped_village"] = mapping[:label]
      data["new_farmer_target"] = mapping[:target_quantity]
    end

    data.delete("selected_farmer_ids")
    data["no_farmer"] = whole_number_value(data["no_farmer"]).to_s if whole_number_value(data["no_farmer"])
    data
  end

  def add_farmer_form_mapping_for(mapping_id)
    add_farmer_form_mappings.find { |mapping| mapping[:id].to_s == mapping_id.to_s }
  end

  def add_farmer_form_error_messages(data)
    errors = []
    mapping = add_farmer_form_mapping_for(data["target_mapping_id"])

    errors << "Mapped Village required hai." if mapping.blank?
    errors << "New Farmer Target required hai." if mapping.present? && data["new_farmer_target"].to_i != mapping[:target_quantity].to_i
    errors << "No. Farmer required hai." if data["no_farmer"].blank?
    errors << "No. Farmer valid whole number hona chahiye." if data["no_farmer"].present? && whole_number_value(data["no_farmer"]).nil?
    errors << "No. Farmer 0 se jyada hona chahiye." if whole_number_value(data["no_farmer"]) && whole_number_value(data["no_farmer"]).to_i <= 0
    errors
  end

  def training_target_match(data)
    training_target_matches(data).first
  end

  def training_target_matches(data)
    selected_month = normalize_dashboard_text(data["month"])
    selected_ics = normalize_dashboard_text(data["ics_block"].presence || data["ics"])
    selected_village = normalize_dashboard_text(data["gram_name"].presence || data["village"])
    selected_main_activities = training_activity_values(data["main_activities"].presence || data["main_activity"].presence || data["training_topic"])
    selected_sub_activities = training_activity_values(data["sub_activities"].presence || data["sub_activity"].presence || data["training_subject"])

    training_target_mappings.select do |mapping|
      normalize_dashboard_text(mapping[:month]) == selected_month &&
        normalize_dashboard_text(mapping[:ics]) == selected_ics &&
        normalize_dashboard_text(mapping[:village]) == selected_village &&
        selected_main_activities.any? { |main_activity| dashboard_training_activity_text_matches?(main_activity, normalize_dashboard_text(mapping[:main_activity])) } &&
        selected_sub_activities.any? { |sub_activity| dashboard_training_activity_text_matches?(sub_activity, normalize_dashboard_text(mapping[:sub_activity])) }
    end
  end

  def seed_distribution_target_match(data)
    selected_vrp = normalize_dashboard_text(data["jeevika_jankar_id"].presence || data["jeevika_jankar_name"])
    selected_month = normalize_dashboard_text(data["month"])
    selected_ics = normalize_dashboard_text(data["ics"])
    selected_village = normalize_dashboard_text(data["village"])
    selected_topic = normalize_dashboard_text(data["training_topic"])
    selected_subject = normalize_dashboard_text(data["training_subject"])

    seed_distribution_target_mappings.find do |mapping|
      seed_distribution_vrp_matches?(mapping, selected_vrp) &&
        normalize_dashboard_text(mapping[:month]) == selected_month &&
        normalize_dashboard_text(mapping[:ics]) == selected_ics &&
        normalize_dashboard_text(mapping[:village]) == selected_village &&
        normalize_dashboard_text(mapping[:training_topic]) == selected_topic &&
        normalize_dashboard_text(mapping[:training_subject]) == selected_subject
    end
  end

  def seed_distribution_vrp_matches?(mapping, selected_vrp)
    return false if selected_vrp.blank?

    [
      mapping[:vrp_id],
      mapping[:jeevika_jankar_name]
    ].any? { |value| normalize_dashboard_text(value) == selected_vrp }
  end

  def pending_other_target_farmer_ids_for(target_mapping_id)
    return nil unless model_ready?(:TargetMapping)

    target = TargetMapping.find_by(id: target_mapping_id)
    return [] unless target

    # Other Target with Farmer lets the whole village be picked, so the pending
    # set has to be the live village list -- otherwise a farmer registered after
    # the mapping was saved would be silently dropped from the submission.
    available = record_source_slug == "other-target-with-farmer" ? target_live_farmer_ids(target) : target_farmer_ids(target)
    available - other_target_completed_farmer_ids_for(target.id)
  end

  def training_form_activity_scope_present?(data)
    data["month"].present? && data["gram_name"].present? && data["main_activity"].present? && data["sub_activity"].present?
  end

  def pending_training_farmer_ids_for(data)
    return nil unless model_ready?(:TargetMapping)

    selected_month = normalize_dashboard_text(data["month"])
    selected_ics = normalize_dashboard_text(data["ics_block"])
    selected_village = normalize_dashboard_text(data["gram_name"])
    selected_main_activity_type = normalize_dashboard_text(data["main_activity_type"])
    selected_main_activities = training_activity_values(data["main_activities"].presence || data["main_activity"])
    selected_sub_activities = training_activity_values(data["sub_activities"].presence || data["sub_activity"])
    activity_settings = jeevika_jankar_main_activity_settings

    training_target_scope.each_with_object([]) do |target, ids|
      activity_setting = activity_settings[normalize_dashboard_text(target.main_activity_name)]
      next if activity_setting.blank? || !training_main_activity_type?(activity_setting[:main_activity_type])

      target_main_activity_type = normalize_dashboard_text(activity_setting[:main_activity_type].presence || "Training")
      next if normalize_dashboard_text(target.month_name) != selected_month
      next if selected_ics.present? && normalize_dashboard_text(target.ics_name.presence || target.ics_id) != selected_ics
      next if normalize_dashboard_text(target.village_name.presence || target.village_id) != selected_village
      next if selected_main_activity_type.present? && target_main_activity_type != selected_main_activity_type
      next unless selected_main_activities.include?(normalize_dashboard_text(target.main_activity_name))
      next unless selected_sub_activities.include?(normalize_dashboard_text(target.activity_name))

      farmer_ids = Array(target.afl_ids).map(&:to_s).reject(&:blank?).uniq
      ids.concat(farmer_ids - completed_training_farmer_ids_for(target, farmer_ids))
    end.uniq
  end

  def training_trainer_defaults
    if vrp_login_user? && current_vrp_record.present?
      return [current_vrp_record.name, current_vrp_record.mobile_no]
    end

    [current_app_user&.dig("name"), current_app_user&.dig("mobile_no")]
  end

  # Old training rows could contain the operator name (often "Admin") because
  # the form used the current session as the trainer.  Trainer identity belongs
  # to the Jeevika Jankar on the saved target, so edits and list reads should
  # resolve it from that target/JJ rather than repeat the stale value.
  def training_record_trainer_identity(record)
    return {} unless record

    @training_record_trainer_identities ||= {}
    @training_record_trainer_identities[record.id] ||= begin
      data = record.data
      target_ids = Array(data["target_mapping_ids"].presence || data["target_mapping_id"])
        .flat_map { |value| value.to_s.split(",") }.map(&:strip).compact_blank
      if model_ready?(:TargetMapping) && target_ids.any?
        # This lookup only needs the target owner. Avoid decoding the target's
        # farmer payload or a JJ agreement just to display trainer identity.
        target = TargetMapping.select(:id, :vrp_id).where(id: target_ids).first
        preload_target_vrps!([target]) if target
      end
      vrp_id = target&.vrp_id.presence || data["jeevika_jankar_id"].presence || data["vrp_id"].presence
      vrp = target&.vrp
      vrp ||= Vrp.without_agreement_signature.find_by(id: vrp_id) if vrp_id.present? && model_ready?(:Vrp)
      vrp ||= current_vrp_record if vrp_login_user?

      {
        name: vrp&.name.presence || vrp&.user_name.presence || data["jeevika_jankar_name"].presence || data["trainer_name"],
        contact: vrp&.mobile_no.presence || data["jeevika_jankar_contact"].presence || data["trainer_contact"]
      }
    end
  end

  def preload_training_record_trainer_identities!(records)
    records = Array(records)
    return if records.empty? || !model_ready?(:TargetMapping)

    @training_record_trainer_identities ||= {}
    missing_records = records.reject { |record| @training_record_trainer_identities.key?(record.id) }
    return if missing_records.empty?

    target_ids_by_record = missing_records.to_h do |record|
      ids = Array(record.data["target_mapping_ids"].presence || record.data["target_mapping_id"])
        .flat_map { |value| value.to_s.split(",") }.map(&:strip).compact_blank
      [record.id, ids]
    end
    target_ids = target_ids_by_record.values.flatten.uniq
    targets = TargetMapping.select(:id, :vrp_id).where(id: target_ids).to_a
    targets_by_id = preload_target_vrps!(targets).index_by { |target| target.id.to_s }

    selected_targets = missing_records.to_h do |record|
      # ActiveRecord's previous `where(id: ids).first` selects the lowest primary
      # key when several saved IDs exist. Preserve that result without N queries.
      target = target_ids_by_record.fetch(record.id).filter_map { |id| targets_by_id[id] }.min_by(&:id)
      [record.id, target]
    end
    fallback_vrp_ids = missing_records.filter_map do |record|
      target = selected_targets[record.id]
      next if target&.vrp.present?

      target&.vrp_id.presence || record.data["jeevika_jankar_id"].presence || record.data["vrp_id"].presence
    end.map(&:to_s).uniq
    fallback_vrps = if model_ready?(:Vrp)
      Vrp.without_agreement_signature.where(id: fallback_vrp_ids).index_by { |vrp| vrp.id.to_s }
    else
      {}
    end

    missing_records.each do |record|
      data = record.data
      target = selected_targets[record.id]
      vrp_id = target&.vrp_id.presence || data["jeevika_jankar_id"].presence || data["vrp_id"].presence
      vrp = target&.vrp || fallback_vrps[vrp_id.to_s]
      vrp ||= current_vrp_record if vrp_login_user?
      @training_record_trainer_identities[record.id] = {
        name: vrp&.name.presence || vrp&.user_name.presence || data["jeevika_jankar_name"].presence || data["trainer_name"],
        contact: vrp&.mobile_no.presence || data["jeevika_jankar_contact"].presence || data["trainer_contact"]
      }
    end
  end

  def training_saved_farmers(record)
    return [] unless record&.module_slug == "training-form"

    training_farmers_for_ids(training_record_selected_farmer_ids(record))
  end

  def training_trainee_department_default
    [
      registered_vrp_fcoc(current_vrp_record),
      current_app_user&.dig("fcoc"),
      current_app_user&.dig("fcoc_name")
    ].compact_blank.first.to_s
  end

  def registered_vrp_fcoc(vrp)
    vrp&.fcoc.to_s.strip
  end

  def training_farmer_names(farmer_ids)
    return [] if farmer_ids.blank? || !model_ready?(:Afl)

    Afl.where(id: farmer_ids)
      .order(:farmer_name, :id)
      .map { |farmer| farmer.farmer_name.presence || "Farmer ##{farmer.id}" }
  end

  def training_total_farmer_count(data)
    male_count = whole_number_value(data["male_count"])
    female_count = whole_number_value(data["female_count"])
    return nil unless male_count && female_count

    male_count + female_count
  end

  def normalize_user_hierarchy_mappings(data)
    raw_mappings = data["level_2_mappings"]
    raw_mappings = raw_mappings.values if raw_mappings.is_a?(Hash)
    raw_mappings = Array(raw_mappings)

    mappings = raw_mappings.filter_map do |mapping|
      mapping = mapping.to_h if mapping.respond_to?(:to_h)
      next unless mapping.is_a?(Hash)

      raw_ref = mapping.delete("level_2_user_ref").presence || mapping["level_2_user"]
      ref = resolve_user_hierarchy_ref(raw_ref)
      next unless ref

      [{
        "level_2_user" => ref[:label],
        "level_2_user_id" => ref[:id],
        "level_2_user_record_type" => ref[:record_type],
        "level_3_users" => [],
        "level_3_user_ids" => [],
        "level_3_user_record_types" => []
      }]
    end
    mappings.flatten!

    return mappings if mappings.any?

    collapsed_hierarchy_users(data["level_2_users"], data["level_3_users"]).filter_map do |level_2_user|
      ref = resolve_user_hierarchy_ref(level_2_user)
      next unless ref

      {
        "level_2_user" => ref[:label],
        "level_2_user_id" => ref[:id],
        "level_2_user_record_type" => ref[:record_type],
        "level_3_users" => [],
        "level_3_user_ids" => [],
        "level_3_user_record_types" => []
      }
    end
  end

  def user_hierarchy_user_options
    @user_hierarchy_user_options ||= begin
      options = []
      if model_ready?(:User)
        options = User.select(:id, :first_name, :last_name, :user_name, :role)
          .order(created_at: :desc).filter_map do |user|
          name = user.full_name.presence || user.user_name.presence
          next if name.blank?

          label = user.role.present? ? "#{name} (#{user.role})" : name
          { value: "User:#{user.id}", label: label, id: user.id, record_type: "User" }
        end
      end
      if options.empty? && model_ready?(:ModuleEntry)
        options = active_module_records_scope("new-user").order(created_at: :desc).filter_map do |record|
          data = record.data
          name = [data["first_name"], data["last_name"]].compact_blank.join(" ").presence || data["user_name"].presence
          next if name.blank?

          label = data["role"].present? ? "#{name} (#{data['role']})" : name
          { value: "ModuleRecord:#{record.id}", label: label, id: record.id, record_type: "ModuleRecord" }
        end
      end
      options.uniq { |option| [option[:record_type], option[:id]] }
    end
  end

  def resolve_user_hierarchy_ref(value)
    token = value.to_s
    options = user_hierarchy_user_options
    options.find { |option| option[:value] == token } ||
      options.find { |option| normalized_user_hierarchy_label(option[:label]) == normalized_user_hierarchy_label(token) }
  end

  def normalized_user_hierarchy_label(value)
    value.to_s.sub(/\s*\([^)]*\)\s*\z/, "").squish.downcase
  end

  def duplicate_access_control_record?(data, except_id: nil, previous_data: nil)
    return false unless record_source_slug == "access-control"
    return false unless model_ready?(:ModuleEntry)
    return true if jeevika_jankar_type_access_record(data, except_id: except_id, previous_data: previous_data)

    stakeholder = normalized_access_value(data["stakeholder_name"].presence || data["stakeholder"])
    stakeholder_role = normalized_access_value(data["stakeholder_role"].presence || data["stakeholder_person_type"])
    role = normalized_access_value(data["role"].presence || data["role_name"])
    role_name = normalized_access_value(data["role"].present? ? data["role_name"] : nil)
    user_management_role = normalized_access_value(data["user_management_role"].presence || data["user_management_person_type"])
    person_type = normalized_access_value(data["person_type"])
    vrp_type = normalized_access_value(data["jeevika_jankar_type"].presence || data["vrp_type"].presence || data["select_vrp_type"])
    return false if stakeholder.blank?

    ModuleMirror.relation_for("access-control")
      .where.not(id: except_id)
      .any? do |record|
        normalized_access_value(record.data["stakeholder_name"].presence || record.data["stakeholder"]) == stakeholder &&
          normalized_access_value(record.data["stakeholder_role"].presence || record.data["stakeholder_person_type"]) == stakeholder_role &&
          normalized_access_value(record.data["role"].presence || record.data["role_name"]) == role &&
          normalized_access_value(record.data["role"].present? ? record.data["role_name"] : nil) == role_name &&
          normalized_access_value(record.data["user_management_role"].presence || record.data["user_management_person_type"]) == user_management_role &&
          normalized_access_value(record.data["person_type"]) == person_type &&
          normalized_access_value(record.data["jeevika_jankar_type"].presence || record.data["vrp_type"].presence || record.data["select_vrp_type"]) == vrp_type &&
          normalized_access_value(record.data["status"].presence || "Active") == "active"
      end
  end

  # A Jeevika Jankar login gets the menus of every active access record with
  # its Jeevika Jankar Type, whatever the Stakeholder or Role. So each type
  # may have only one active record: a second one silently adds its menus.
  # An edit that keeps the record's type and active status (e.g. changing its
  # ticks) is always allowed, so records saved before this rule can be fixed.
  def jeevika_jankar_type_access_record(data, except_id: nil, previous_data: nil)
    vrp_type = normalized_access_value(data["jeevika_jankar_type"].presence || data["vrp_type"].presence || data["select_vrp_type"])
    return if vrp_type.blank? || normalized_access_value(data["status"].presence || "Active") != "active"
    if previous_data
      previous_type = normalized_access_value(previous_data["jeevika_jankar_type"].presence || previous_data["vrp_type"].presence || previous_data["select_vrp_type"])
      return if previous_type == vrp_type && normalized_access_value(previous_data["status"].presence || "Active") == "active"
    end

    ModuleMirror.relation_for("access-control").where.not(id: except_id).find do |record|
      record_data = record.data || {}
      normalized_access_value(record_data["jeevika_jankar_type"].presence || record_data["vrp_type"].presence || record_data["select_vrp_type"]) == vrp_type &&
        normalized_access_value(record_data["status"].presence || "Active") == "active" &&
        %w[deleted is_deleted discarded].none? { |key| %w[1 true yes deleted].include?(normalized_access_value(record_data[key])) }
    end
  end

  def access_control_duplicate_message(data, except_id: nil, previous_data: nil)
    existing = jeevika_jankar_type_access_record(data, except_id: except_id, previous_data: previous_data)
    return "Access control for this stakeholder and role already exists." unless existing

    vrp_type = existing.data["jeevika_jankar_type"].presence || existing.data["vrp_type"].presence || existing.data["select_vrp_type"]
    "Access control for Jeevika Jankar Type \"#{vrp_type}\" already exists. Edit that record in Access Control List instead of adding another."
  end

  def gram_panchayat_location_records
    @gram_panchayat_location_records ||= ModuleRecordReadQuery.projected_data_rows(
      ModuleMirror.read_scope(["gram-panchayat-master", "lg-directory-list"]), LOCATION_DATA_KEYS)
      .map { |id, data| LocationRecord.new(id, data) }
      .select { |candidate| active_module_record?(candidate) }
  end

  def normalized_access_value(value)
    value.to_s.strip.downcase
  end

  def sync_stakeholder_name_change(previous_data, next_data)
    return unless record_source_slug == "stakeholder-master"

    previous_names = stakeholder_record_names(previous_data)
    next_name = (next_data["stakeholder_name_in_english"].presence || next_data["stakeholder_name"].presence).to_s.strip
    return if previous_names.blank? || next_name.blank?

    previous_names.each do |previous_name|
      next if previous_name == next_name

      User.where(stakeholder: previous_name).update_all(stakeholder: next_name, updated_at: Time.current) if model_ready?(:User)
      sync_legacy_user_stakeholder_name(previous_name, next_name)
    end
  end

  def stakeholder_record_names(data)
    [
      data["stakeholder_name_in_english"],
      data["stakeholder_name_in_hindi"],
      data["stakeholder_name"]
    ].compact_blank.map(&:to_s).map(&:strip).uniq
  end

  def sync_legacy_user_stakeholder_name(previous_name, next_name)
    return unless model_ready?(:ModuleEntry)

    ModuleMirror.read_scope("new-user").find_each do |user_record|
      next unless user_record.data["stakeholder"].to_s.strip == previous_name

      user_record.update(data: user_record.data.merge("stakeholder" => next_name))
    end
  end

  def approval_channel_params?
    module_record_params[:approval_steps].present?
  end

  def create_approval_channel
    data = normalized_module_data
    steps = approval_channel_step_rows(data.delete("approval_steps"))
    saved_count = 0

    steps.each do |step|
      level = step["approval_level"]
      approver = step["approver_approved_by"]
      next if approver.blank?

      ModuleEntry.create!(
        module_slug: "approval-master",
        data: data.merge(
          "approval_level" => level,
          "approver_approved_by" => approver,
          "status" => data["status"].presence || "Active"
        )
      )
      saved_count += 1
    end

    if saved_count.positive?
      redirect_to module_path("approval-list"), notice: "Approval channel saved successfully."
    else
      @records = module_records
      flash.now[:alert] = "Please select at least one approval user."
      render :show, status: :unprocessable_entity
    end
  end

  def update_approval_channel(record)
    data = normalized_module_data
    steps = approval_channel_step_rows(data.delete("approval_steps"))
    channel_records = approval_channel_records_for(record)
    records_by_id = channel_records.index_by(&:id)
    records_by_sequence = channel_records.group_by { |approval_record| approval_sequence_from_level(approval_record.data["approval_level"]) }
    saved_records = []

    steps.each do |step|
      level = step["approval_level"]
      approver = step["approver_approved_by"]
      next if approver.blank?

      sequence = approval_sequence_from_level(level)
      approval_record = records_by_id[step["record_id"].to_i] if step["record_id"].present?
      records_by_sequence.each_value { |records| records.delete(approval_record) } if approval_record
      approval_record ||= records_by_sequence[sequence]&.shift || ModuleEntry.new(module_slug: "approval-master")
      approval_record.data = data.merge(
        "approval_level" => level,
        "approver_approved_by" => approver,
        "status" => data["status"].presence || "Active"
      )
      approval_record.save!
      saved_records << approval_record
    end

    if saved_records.blank?
      @record = record
      @records = module_records
      prepare_approval_channel_form(record)
      flash.now[:alert] = "Please select at least one approval user."
      render :show, status: :unprocessable_entity
      return
    end

    stale_records = (channel_records - saved_records)
    stale_records.each(&:destroy)

    redirect_to module_path("approval-list"), notice: "Approval channel updated successfully."
  rescue ActiveRecord::RecordInvalid => e
    @record = record
    @records = module_records
    prepare_approval_channel_form(record)
    flash.now[:alert] = e.record.errors.full_messages.to_sentence
    render :show, status: :unprocessable_entity
  end

  def approval_channel_step_rows(raw_steps)
    steps = raw_steps.respond_to?(:to_h) ? raw_steps.to_h : {}

    steps.filter_map do |level_or_key, value|
      if value.respond_to?(:to_h)
        step_data = value.to_h
        {
          "record_id" => step_data["record_id"].to_s,
          "approval_level" => step_data["approval_level"].presence || level_or_key.to_s,
          "approver_approved_by" => step_data["approver_approved_by"].presence || step_data["approver"].to_s
        }
      else
        {
          "record_id" => "",
          "approval_level" => level_or_key.to_s,
          "approver_approved_by" => value.to_s
        }
      end
    end
  end

  def prepare_approval_channel_form(record)
    @approval_channel_records = approval_channel_records_for(record)
  end

  def approval_channel_records_for(record)
    return [] unless record

    data = record.data
    @approval_channel_records ||= ModuleMirror.read_scope("approval-master")
      .order(created_at: :asc)
      .to_a
    @approval_channel_records.select { |approval_record| same_approval_channel?(approval_record.data, data) }
  end

  def same_approval_channel?(left_data, right_data)
    ["module_name", "stakeholder_name", "user_name"].all? do |key|
      left_data[key].to_s.strip.casecmp(right_data[key].to_s.strip).zero?
    end
  end

  def user_hierarchy_list_rows(records)
    records.flat_map do |record|
      base = {
        id: record.id,
        edit_path: edit_module_record_path("user-hierarchy-mapping", record),
        stakeholder: record.data["stakeholder_category"].presence || "-",
        level_1_user: record.data["level_1_user"].presence || "-",
        status: record.data["status"].presence || "Active"
      }

      # Every mapped subordinate is listed, not only Cluster Incharges, so a
      # saved mapping is always visible on the screen that lists them.
      mappings = normalized_user_hierarchy_list_mappings(record)
      if mappings.blank?
        users = collapsed_hierarchy_users(record.data["level_2_users"].presence || record.data["level_2_user"], record.data["level_3_users"].presence || record.data["level_3_user"])
        users.map { |level_2_user| base.merge(level_2_user: level_2_user) }
      else
        mappings.map { |mapping| base.merge(level_2_user: mapping["level_2_user"].presence || "-") }
      end
    end
  end

  def normalized_user_hierarchy_list_mappings(record)
    mappings = record.data["level_2_mappings"]
    mappings = mappings.values if mappings.is_a?(Hash)

    Array(mappings).filter_map do |mapping|
      next unless mapping.respond_to?(:[])

      collapsed_hierarchy_users(mapping["level_2_user"], mapping["level_3_users"]).map do |level_2_user|
        { "level_2_user" => level_2_user, "level_3_users" => [] }
      end
    end
      .flatten
  end

  def collapsed_hierarchy_users(*values)
    values.flatten.flat_map do |value|
      value.to_s.split(";").flat_map do |segment|
        user_segment = segment.include?("->") ? segment.split("->", 2).last : segment
        user_segment.to_s.split(",")
      end
    end.map(&:strip).compact_blank.uniq
  end

  def cluster_incharge_user_label?(label)
    role_text = label.to_s[/\(([^)]*)\)\s*\z/, 1].to_s
    role_text.downcase.include?("cluster")
  end


  # Hierarchy labels do not always contain the role in parentheses. In that
  # case resolve the matching registered User and inspect its saved role.
  def user_record_cluster_incharge_label?(label)
    return false unless model_ready?(:User)

    normalized_label = normalize_dashboard_user_label(label.to_s.sub(/\s*\([^)]*\)\s*\z/, ""))
    return false if normalized_label.blank?

    @dashboard_cluster_role_label_index ||= begin
      @dashboard_cluster_role_users ||= User.order(:first_name, :last_name, :user_name).to_a
      @dashboard_cluster_role_users.each_with_object({}) do |user, index|
        role = (user.respond_to?(:role_name) ? user.role_name : nil).presence ||
          (user.respond_to?(:role) ? user.role : nil)
        next unless role.to_s.downcase.include?("cluster")

        [
          user.respond_to?(:full_name) ? user.full_name : nil,
          user.respond_to?(:user_name) ? user.user_name : nil,
          user.respond_to?(:name) ? user.name : nil
        ].compact_blank.each { |value| index[normalize_dashboard_user_label(value)] = true }
      end
    end
    @dashboard_cluster_role_label_index.key?(normalized_label)
  end

  def hierarchy_cluster_incharge_labels
    return @hierarchy_cluster_incharge_labels if defined?(@hierarchy_cluster_incharge_labels)
    return @hierarchy_cluster_incharge_labels = [] unless model_ready?(:ModuleEntry)

    @hierarchy_cluster_incharge_labels = active_module_records_scope("user-hierarchy-mapping")
      .order(created_at: :desc)
      .flat_map { |record| user_hierarchy_list_rows([record]).map { |row| row[:level_2_user] } }
      .select { |label| cluster_incharge_user_label?(label) }
      .compact_blank
      .uniq
  end

  def jeevika_jankar_cluster_rows
    return [] unless model_ready?(:Vrp)

    mapped_cluster_labels = hierarchy_cluster_incharge_labels.compact_blank.uniq

    Vrp.where.not(cluster_incharge: [nil, ""])
      .select(:id, :name, :user_name, :mobile_no, :fcoc, :to_name, :cluster_incharge, :status, :is_active)
      .order(updated_at: :desc, id: :desc).filter_map do |vrp|
      next if mapped_cluster_labels.any? && !mapped_cluster_labels.any? { |label| cluster_label_matches?(label, vrp.cluster_incharge) }

      {
        id: vrp.id,
        name: vrp.name.presence || vrp.user_name.presence || "Jeevika Jankar ##{vrp.id}",
        user_name: vrp.user_name.presence || "-",
        mobile_no: vrp.mobile_no.presence || "-",
        office_name: vrp.fcoc.presence || vrp.to_name.presence || "-",
        cluster_incharge: vrp.cluster_incharge.presence || "-",
        status: vrp_status_for_hierarchy_list(vrp)
      }
    end
  end

  def vrp_status_for_hierarchy_list(vrp)
    return "Inactive" if vrp.respond_to?(:is_active) && vrp.is_active == false
    return "Final Approved" if vrp.status.to_i == 55
    return "Pending Approval" if vrp.status.to_i >= 25

    "Active"
  end

  def valid_module_data?(data)
    module_data_error_messages(data).blank?
  end

  def module_data_error_messages(data)
    case record_source_slug
    when "new-user"
      data["password"].to_s == data["confirmed_password"].to_s ? [] : ["Password and Confirmed Password must match."]
    when "jeevika-jankar-transfer"
      jeevika_jankar_transfer_error_messages(data)
    when "training-form"
      training_form_error_messages(data)
    when "add-farmer-form"
      add_farmer_form_error_messages(data)
    when "jeevika-jankar-bill-process"
      # Only a new bill is held to the deadline; a saved bill can still be
      # edited and sent again after it is returned.
      deadline_errors = @record.present? ? [] : jeevika_bill_deadline_error_messages(data)
      deadline_errors.presence || jeevika_jankar_bill_error_messages(data)
    when BILL_PROCESS_DEADLINE_SLUG
      bill_process_deadline_error_messages(data)
    when *OTHER_TARGET_MODULE_SLUGS
      seed_distribution_target_error_messages(data)
    when *CROP_MASTER_KEYS.keys
      crop_master_error_messages(data)
    when "seed-product-master"
      seed_product_error_messages(data)
    else
      []
    end
  end

  # Data keys that make a crop master row unique, in hierarchy order.
  CROP_MASTER_KEYS = {
    "crop-season-master" => { "crop_season_name" => "Crop Season Name" },
    "crop-type-master" => { "crop_season" => "Crop Season", "crop_type_name" => "Crop Type Name" },
    # A crop is saved once per grade (Wheat A and Wheat B are two rows).
    "crop-master" => { "crop_season" => "Crop Season", "crop_type" => "Crop Type", "crop_name" => "Crop Name", "grade" => "Grade" },
    "seed-crop-master" => { "seed_crop_name" => "Seed Crop Name" },
    "seed-variety-master" => { "seed_crop" => "Seed Crop", "seed_variety_name" => "Seed Variety Name" },
    "unit-master" => { "unit_name" => "Unit Name" }
  }.freeze

  def crop_master_error_messages(data)
    fields = CROP_MASTER_KEYS.fetch(record_source_slug)
    errors = missing_required_data_errors(data, fields)
    return errors if errors.any?
    if record_source_slug == "crop-master" && crop_grades(data).size > 1
      return ["Ek record mein ek hi Grade likhein (kai Grade ek saath sirf naye Crop par)."]
    end

    normalize = ->(value) { value.to_s.strip.downcase }
    wanted = fields.keys.map { |key| normalize.(data[key]) }
    duplicate = active_module_records_scope(record_source_slug)
      .where.not(id: @record&.id)
      .any? { |row| fields.keys.map { |key| normalize.(row.data[key]) } == wanted }
    label = record_source_slug == "crop-master" ? "#{data['crop_name'].to_s.squish} (Grade #{data['grade'].to_s.squish})" : data[fields.keys.last]
    duplicate ? ["#{@module[:title]} \"#{label}\" pehle se saved hai."] : []
  end

  CROP_GRADE_SEPARATOR = /[,;\n]/

  def crop_grades(data)
    data["grade"].to_s.split(CROP_GRADE_SEPARATOR).map(&:squish).reject(&:blank?).uniq(&:downcase)
  end

  # New crop with several grades: one row per grade; a grade already saved for
  # this crop is skipped and named in the message.
  def create_crop_grades(data)
    saved = []
    skipped = []
    first_error = nil
    ModuleRecord.transaction do
      crop_grades(data).each do |grade|
        grade_data = data.merge("grade" => grade)
        errors = crop_master_error_messages(grade_data)
        if errors.any? { |message| message.include?("pehle se saved hai") }
          skipped << grade
        elsif errors.any?
          first_error = errors.to_sentence
          raise ActiveRecord::Rollback
        else
          ModuleRecord.create!(module_slug: record_source_slug, data: grade_data)
          saved << grade
        end
      end
    end

    if first_error || saved.empty?
      @records = module_records_required_for_show? ? module_records : []
      flash.now[:alert] = first_error || "#{data['crop_name'].to_s.squish}: Grade #{skipped.join(', ')} pehle se saved hai."
      render :show, status: :unprocessable_entity
      return
    end

    notice = "#{@module[:title]} saved for Grade #{saved.join(', ')}."
    notice += " Grade #{skipped.join(', ')} pehle se saved tha, chhod diya." if skipped.any?
    redirect_to module_path(module_redirect_slug), notice: notice
  end

  def seed_product_fpo_field?(field)
    record_source_slug == "seed-product-master" && field == "FPO"
  end

  # FPOs are the ones the AFL upload carries (FPO Name column).
  def seed_product_fpo_options
    return [] unless model_ready?(:Afl)

    Afl.where.not(fpo_name: [nil, ""]).distinct.pluck(:fpo_name).map(&:squish).uniq(&:downcase).sort_by(&:downcase)
  end

  # Seed crop -> its varieties, used by the Seed Product form to filter Seed Variety.
  def seed_variety_crop_mappings
    return [] unless model_ready?(:ModuleRecord)

    active_module_records_scope("seed-variety-master").order(created_at: :desc).filter_map do |record|
      crop = record.data["seed_crop"].to_s.strip
      variety = record.data["seed_variety_name"].to_s.strip
      { crop: crop, variety: variety } if crop.present? && variety.present?
    end.uniq
  end

  def normalize_seed_product_data(data)
    data["fpo"] = Array(data["fpo"]).map { |value| value.to_s.squish }.compact_blank.uniq
    %w[amount subsidy].each { |key| data[key] = data[key].to_s.strip }
    # The tick box sends Inactive (hidden) and, when ticked, Active.
    # Unticked by default: a value is shown to farmers only when ticked.
    %w[amount_status subsidy_status].each do |key|
      data[key] = Array(data[key]).include?("Active") ? "Active" : "Inactive"
    end
    data["status"] = data["status"].presence || "Active"
    data
  end

  def seed_product_error_messages(data)
    errors = missing_required_data_errors(data, {
      "seed_crop" => "Seed Crop", "seed_variety" => "Seed Variety", "seed_brand_name" => "Seed Brand Name",
      "supplier_company_name" => "Supplier/Company Name"
    })
    errors << "FPO required hai (kam se kam ek)." if Array(data["fpo"]).compact_blank.empty?
    { "amount" => "Amount", "subsidy" => "Subsidy" }.each do |key, label|
      value = data[key].to_s.strip
      errors << "#{label} sahi number hona chahiye." if value.present? && !value.match?(/\A\d+(\.\d{1,2})?\z/)
    end
    return errors if errors.any?

    wanted = %w[seed_crop seed_variety seed_brand_name supplier_company_name].map { |key| data[key].to_s.squish.downcase }
    duplicate = active_module_records_scope("seed-product-master").where.not(id: @record&.id).any? do |row|
      %w[seed_crop seed_variety seed_brand_name supplier_company_name].map { |key| row.data[key].to_s.squish.downcase } == wanted
    end
    duplicate ? ["Ye seed product (same crop, variety, brand aur supplier) pehle se saved hai."] : []
  end

  # Season -> crop types, used by the Crop form to filter the Crop Type dropdown.
  def crop_type_season_mappings
    return [] unless model_ready?(:ModuleRecord)

    active_module_records_scope("crop-type-master").order(created_at: :desc).filter_map do |record|
      season = record.data["crop_season"].to_s.strip
      type = record.data["crop_type_name"].to_s.strip
      { season: season, type: type } if season.present? && type.present?
    end.uniq
  end

  def training_form_error_messages(data)
    required_fields = {
      "month" => "Month",
      "ics_block" => "ICS Name",
      "gram_name" => "Village Name",
      "fco_name" => "FCO Name",
      "trainer_name" => "Trainer Name",
      "trainer_contact" => "Trainer Contact",
      "training_date" => "Training Date",
      "training_location" => "Training Location",
      "main_activity" => "Main Activity",
      "sub_activity" => "Sub Activity",
      "training_method" => "Training Method",
      "training_description" => "Training Description",
      "male_count" => "Male Count",
      "female_count" => "Female Count",
      "next_farmer_training_date" => "Next Farmer Training Date",
      "training_register_upload" => "Training Register Upload"
    }

    errors = missing_required_data_errors(data, required_fields)

    TrainingEditApproval::PHOTO_VIEW_FIELDS.each do |key, label|
      errors << "#{label} mein kam se kam 1 photo upload karein." if Array(data[key]).compact_blank.empty?
    end

    selected_farmer_ids = Array(data["selected_farmer_ids"]).map(&:to_s).reject(&:blank?).uniq

    farmer_count = whole_number_value(data["farmer_count"].presence || "0")
    male_count = whole_number_value(data["male_count"])
    female_count = whole_number_value(data["female_count"])
    total_farmer_count = Array(data["selected_farmer_ids"]).map(&:to_s).reject(&:blank?).uniq.size

    errors << "Target Farmers select karein." if selected_farmer_ids.blank?
    errors << "Farmer Count valid whole number hona chahiye." if farmer_count.nil?
    errors << "Male Count valid whole number hona chahiye." if male_count.nil?
    errors << "Female Count valid whole number hona chahiye." if female_count.nil?
    errors << "Total Farmer Count valid whole number hona chahiye." if total_farmer_count.nil?

    if farmer_count && selected_farmer_ids.any? && farmer_count != selected_farmer_ids.size
      errors << "Farmer Count selected farmers ke count ke equal hona chahiye."
    end

    errors
  end

  # The day of the next month until which a month's bill can be made: the
  # day saved on the Bill Process Deadline page, else 3.
  def bill_process_deadline_day
    return @bill_process_deadline_day if defined?(@bill_process_deadline_day)

    day = AppSetting.value_for(BILL_PROCESS_DEADLINE_SETTING).to_s.strip
    @bill_process_deadline_day = day.match?(/\A\d+\z/) && day.to_i.between?(1, 28) ? day.to_i : DEFAULT_BILL_PROCESS_DEADLINE_DAY
  rescue StandardError => e
    Rails.logger.warn("Bill process deadline read failed: #{e.class}: #{e.message}")
    @bill_process_deadline_day = DEFAULT_BILL_PROCESS_DEADLINE_DAY
  end

  # Saves the Bill Process Deadline day. It is kept in app_settings rather
  # than module storage, which needs every new module registered in the
  # database first.
  def save_bill_process_deadline
    updated_by = [current_app_user&.dig("name"), current_app_user&.dig("username")].map { |value| value.to_s.strip }.find(&:present?)
    return if save_month_deadline_action(bill_process_month_list, BILL_PROCESS_DEADLINE_SLUG, "bills can now be made", updated_by)

    errors = bill_process_deadline_error_messages(normalized_module_data)
    if errors.any?
      flash.now[:alert] = errors.to_sentence
      render :show, status: :unprocessable_entity
      return
    end

    AppSetting.store!(BILL_PROCESS_DEADLINE_SETTING, normalized_module_data["deadline_day"].to_s.strip.to_i, updated_by: updated_by)
    redirect_to module_path(BILL_PROCESS_DEADLINE_SLUG), notice: "Bill Process Deadline saved successfully."
  end

  # Saves the Target Mapping Deadline day in app_settings, like the Bill
  # Process Deadline.
  def save_target_mapping_deadline
    data = normalized_module_data
    updated_by = [current_app_user&.dig("name"), current_app_user&.dig("username")].map { |value| value.to_s.strip }.find(&:present?)
    return if save_month_deadline_action(TargetMappingDeadline.month_list, TargetMappingDeadline::SLUG, "targets can now be given", updated_by)

    errors = bill_process_deadline_error_messages(data)
    if errors.any?
      flash.now[:alert] = errors.to_sentence
      render :show, status: :unprocessable_entity
      return
    end

    AppSetting.store!(TargetMappingDeadline::SETTING, data["deadline_day"].to_s.strip.to_i, updated_by: updated_by)
    redirect_to module_path(TargetMappingDeadline::SLUG), notice: "Target Mapping Deadline saved successfully."
  end

  # Month-wise Deadline form on a deadline page: saves one month's own last
  # date (Financial Year + Month), e.g. to reopen a past month, or removes it.
  # Returns false for the page's other forms.
  def save_month_deadline_action(list, slug, opened_text, updated_by)
    data = normalized_module_data
    case data["deadline_action"].to_s
    when "month_date"
      save_month_deadline(list, slug, opened_text, data, updated_by)
    when "remove_month_date"
      list.remove!(data["month_key"].to_s, updated_by: updated_by)
      redirect_to module_path(slug), notice: "Month deadline removed."
    else
      return false
    end
    true
  end

  def save_month_deadline(list, slug, opened_text, data, updated_by)
    month_key = MonthDeadlineList.month_key(data["financial_year"], data["month"])
    last_date = Date.iso8601(data["last_date"].to_s) rescue nil
    error = if month_key.nil?
      "Please select Financial Year and Month."
    elsif last_date.nil?
      "Please select a valid Last Date."
    end
    if error
      flash.now[:alert] = error
      render :show, status: :unprocessable_entity
      return
    end

    list.store!(month_key, last_date, updated_by: updated_by)
    redirect_to module_path(slug),
      notice: "#{MonthDeadlineList.label(month_key)} #{opened_text} until #{last_date.strftime('%d %B %Y')}."
  end

  # Why this bill can no longer be approved at its current step (Bill Approval
  # Deadline page), or nil. Reject and Return stay available.
  def jeevika_bill_approval_lock_message(record, step = jeevika_bill_current_approval_step(record))
    return unless record && step

    BillApprovalDeadline.lock_message(record.data["bill_month"], record.data["financial_year"], step.data["approver_approved_by"])
  end
  helper_method :jeevika_bill_approval_lock_message

  # Positions in the Jeevika Jankar Bill approval channels, e.g. "PD-Finance".
  def bill_approval_position_options
    ModuleMirror.read_scope("approval-master").to_a
      .select { |record| record.data["module_name"].to_s.match?(/bill/i) }
      .map { |record| BillApprovalDeadline.position_of(record.data["approver_approved_by"]) }
      .compact_blank.uniq(&:downcase).sort_by(&:downcase)
  rescue StandardError => e
    Rails.logger.warn("Bill approval positions read failed: #{e.class}: #{e.message}")
    []
  end
  helper_method :bill_approval_position_options

  # Saves the Bill Approval Deadline page: the day (blank = no lock), a
  # month's own last date, or the always-open positions.
  def save_bill_approval_deadline
    data = normalized_module_data
    updated_by = [current_app_user&.dig("name"), current_app_user&.dig("username")].map { |value| value.to_s.strip }.find(&:present?)
    return if save_month_deadline_action(BillApprovalDeadline.month_list, BillApprovalDeadline::SLUG, "bills can be approved", updated_by)

    case data["deadline_action"].to_s
    when "add_position"
      position = data["position"].to_s.strip
      if position.blank?
        redirect_to module_path(BillApprovalDeadline::SLUG), alert: "Please select a Position."
      else
        BillApprovalDeadline.store_open_positions!(BillApprovalDeadline.open_positions + [position], updated_by: updated_by)
        redirect_to module_path(BillApprovalDeadline::SLUG), notice: "#{position} can now approve bills at any time."
      end
      return
    when "remove_position"
      position = data["position"].to_s.strip
      BillApprovalDeadline.store_open_positions!(BillApprovalDeadline.open_positions.reject { |value| value.casecmp?(position) }, updated_by: updated_by)
      redirect_to module_path(BillApprovalDeadline::SLUG), notice: "#{position} now follows the approval deadline."
      return
    end

    day = data["deadline_day"].to_s.strip
    if day.present? && !(day.match?(/\A\d+\z/) && day.to_i.between?(1, 28))
      flash.now[:alert] = "Deadline Day must be between 1 and 28."
      render :show, status: :unprocessable_entity
      return
    end

    AppSetting.store!(BillApprovalDeadline::DAY_SETTING, day, updated_by: updated_by)
    notice = day.present? ? "Bill Approval Deadline saved successfully." : "Bill Approval Deadline removed. Bills can be approved at any time."
    redirect_to module_path(BillApprovalDeadline::SLUG), notice: notice
  end

  # The saved deadline setting row, for the page's last-changed line.
  def bill_process_deadline_setting
    AppSetting.ready? ? AppSetting.find_by(key: BILL_PROCESS_DEADLINE_SETTING) : nil
  end

  # Last date a bill for this month can be made: the deadline day of the
  # following month. December 2026 -> 3 January 2027.
  def jeevika_bill_deadline_date(month_name, financial_year)
    month = month_number_value(month_name)
    return unless month

    start_year = financial_year.to_s[/\b\d{4}\b/]&.to_i
    year = if start_year
      start_year + (month < 4 ? 1 : 0)
    else
      # No year chosen: the month's latest occurrence up to today.
      month <= Date.current.month ? Date.current.year : Date.current.year - 1
    end
    Date.new(year, month, 1).next_month.change(day: bill_process_deadline_day)
  end

  # The month a new bill is made for today: last month until the Bill Process
  # Deadline day, then this month. Deadline 5 -> on 1-5 January, December;
  # from 6 January, January.
  def jeevika_bill_open_month(today = Date.current)
    today.day <= bill_process_deadline_day ? today.prev_month.beginning_of_month : today.beginning_of_month
  end
  helper_method :jeevika_bill_open_month
  helper_method :month_master_month_options

  # Extra months (first day of each) opened for now, so their bills can be
  # made after their deadline: the fixed list plus every month given its own
  # last date on the Bill Process Deadline page, until that date passes.
  def bill_process_extra_months
    @bill_process_extra_months ||= begin
      fixed = TEMPORARY_EXTRA_BILL_MONTHS.filter_map { |value| Date.strptime("#{value}-01", "%Y-%m-%d") rescue nil }
      month_wise = bill_process_month_list.dates.filter_map do |month_key, last_date|
        Date.strptime("#{month_key}-01", "%Y-%m-%d") if Date.current <= Date.iso8601(last_date)
      rescue ArgumentError
        nil
      end
      (fixed + month_wise).uniq.sort
    end
  end
  helper_method :bill_process_extra_months

  def bill_process_month_list
    MonthDeadlineList.new(BILL_PROCESS_MONTH_DATES_SETTING)
  end
  helper_method :bill_process_month_list

  # The months a new bill can be made for: the open month and the extras.
  def jeevika_bill_allowed_months
    ([jeevika_bill_open_month] + bill_process_extra_months).uniq.sort
  end

  def jeevika_bill_deadline_error_messages(data)
    deadline = jeevika_bill_deadline_date(data["bill_month"], data["financial_year"])
    return [] if deadline.nil?

    open_month = jeevika_bill_open_month
    bill_month = deadline.prev_month.beginning_of_month
    return [] if bill_process_extra_months.include?(bill_month)
    if bill_month > open_month && !jeevika_bill_previously_made?(data)
      return ["Abhi #{bill_month.strftime("%B %Y")} ka bill nahi ban sakta. Abhi #{open_month.strftime("%B %Y")} ka bill banayein."]
    end
    return [] if Date.current <= deadline
    # A returned or rejected bill is billed again as a new bill. That re-bill
    # is not held to the deadline, or a bill sent back after it could never
    # be made again.
    return [] if jeevika_bill_previously_made?(data)

    month_label = Date.new(deadline.prev_month.year, deadline.prev_month.month, 1).strftime("%B %Y")
    # A month-wise last date that has passed is the one to name.
    own_date = bill_process_month_list.dates[bill_month.strftime("%Y-%m")]
    deadline = [deadline, Date.iso8601(own_date)].max if own_date
    ["#{month_label} ka bill #{deadline.strftime("%d/%m/%Y")} tak hi ban sakta tha. Ab ye bill nahi ban sakta."]
  end

  # "Month|Financial Year" of returned or rejected bills, so the Bill Process
  # form still offers those months for the re-bill after their deadline.
  def jeevika_bill_rebill_months
    return [] unless model_ready?(:ModuleEntry)

    payload = jsonb_object_or_empty("module_entries.data")
    ModuleMirror.read_scope("jeevika-jankar-bill-process")
      .where("#{payload} ->> 'status' ~* ?", "returned|rejected")
      .pluck(Arel.sql("#{payload} ->> 'bill_month'"), Arel.sql("#{payload} ->> 'financial_year'"))
      .map { |month, year| "#{month.to_s.strip.downcase}|#{year.to_s.strip}" }
      .uniq
  rescue StandardError => e
    Rails.logger.warn("Bill re-bill months read failed: #{e.class}: #{e.message}")
    []
  end

  # Whether this Jeevika Jankar already had a bill for this month and year.
  def jeevika_bill_previously_made?(data)
    vrp_id = data["select_vrp"].to_s.strip
    month = data["bill_month"].to_s.strip
    return false if vrp_id.blank? || month.blank? || !model_ready?(:ModuleEntry)

    payload = jsonb_object_or_empty("module_entries.data")
    ModuleMirror.read_scope("jeevika-jankar-bill-process")
      .where("BTRIM(#{payload} ->> 'select_vrp') = ?", vrp_id)
      .where("LOWER(BTRIM(#{payload} ->> 'bill_month')) = ?", month.downcase)
      .to_a
      .any? do |record|
        year = record.data["financial_year"].to_s.strip
        data["financial_year"].blank? || year.blank? || year == data["financial_year"].to_s.strip
      end
  end

  def bill_process_deadline_error_messages(data)
    day = data["deadline_day"].to_s.strip
    return ["Deadline Day required hai."] if day.blank?
    return ["Deadline Day 1 se 28 ke beech hona chahiye."] unless day.match?(/\A\d+\z/) && day.to_i.between?(1, 28)

    []
  end

  def jeevika_jankar_bill_error_messages(data)
    errors = missing_required_data_errors(
      data,
      "bill_month" => "Bill Month",
      "select_vrp" => "Jeevika Jankar Name"
    )
    return errors if errors.any?

    rows = jeevika_jankar_bill_rows(vrp_id: data["select_vrp"], month_name: data["bill_month"])
    unless rows.any? { |row| dashboard_numeric(row[:achievement_count]).positive? }
      errors << "Selected month mein kam se kam 1 farmer ya activity ki achievement hone par hi bill ban sakta hai."
    end

    total_payment = decimal_value(data["grand_total"])
    errors << "Total Payment valid amount hona chahiye." if total_payment.nil?
    errors << "Total Payment zero se jyada hona chahiye." if total_payment && total_payment <= 0
    payment_differs_from_standard = total_payment && (total_payment - JEEVIKA_JANKAR_BILL_FIXED_TOTAL).abs > 0.005
    if payment_differs_from_standard && data["remarks"].to_s.strip.blank?
      errors << "Total Payment ₹#{JEEVIKA_JANKAR_BILL_FIXED_TOTAL.to_i} se kam ya jyada hone par Remarks required hai."
    end

    observations = data["observations"].is_a?(Hash) ? data["observations"] : {}
    valid_option_keys = JEEVIKA_JANKAR_OBSERVATION_OPTIONS.map { |option| option[:key] }
    missing_observations = JEEVIKA_JANKAR_OBSERVATION_PARAMETERS.each_with_index.filter_map do |parameter, index|
      index + 1 unless valid_option_keys.include?(observations[parameter[:key]].to_s)
    end
    if missing_observations.any?
      errors << "Observation Parameter #{missing_observations.join(", ")} ke liye rating select karein."
    end

    duplicate = ModuleMirror.read_scope("jeevika-jankar-bill-process")
      .detect do |record|
        jeevika_jankar_bill_holds_month?(record) &&
          normalize_dashboard_text(record.data["select_vrp"]) == normalize_dashboard_text(data["select_vrp"]) &&
          normalize_dashboard_text(record.data["bill_month"]) == normalize_dashboard_text(data["bill_month"])
      end

    if duplicate
      name = jeevika_jankar_display_name(data["select_vrp_name"].presence || jeevika_jankar_vrp_label(data["select_vrp"])).presence || "Selected Jeevika Jankar"
      errors << "#{name} ka #{data["bill_month"]} month ka bill already bana hua hai."
    end

    errors
  end

  def seed_distribution_target_error_messages(data)
    errors = missing_required_data_errors(
      data,
      "jeevika_jankar_name" => "Jeevika Jankar Name",
      "contact_number" => "Contact Number",
      "month" => "Month",
      "ics" => "ICS",
      "village" => "Village",
      "training_topic" => "Main Activity",
      "training_subject" => "Sub Activity",
      "completion_date" => "Completion Date",
      "target" => "Target",
      "achievement" => "Achievement"
    )

    if record_source_slug == "other-target"
      OTHER_TARGET_UPLOAD_FIELDS.each do |key, label|
        errors << "#{label} required hai." if Array(data[key]).compact_blank.empty?
      end
    end

    target = decimal_value(data["target"])
    achievement = decimal_value(data["achievement"])
    errors << "Target valid number hona chahiye." if target.nil?
    errors << "Achievement valid number hona chahiye." if achievement.nil?
    errors << "Target zero se kam nahi ho sakta." if target && target.negative?
    errors << "Achievement zero se kam nahi ho sakta." if achievement && achievement.negative?
    # Other with Farmer is the one screen where more work than planned is a
    # real outcome, not a mistake, so its achievement is allowed past the
    # target. The other target forms keep the cap.
    allow_over_target = record_source_slug == "other-target-with-farmer"
    errors << "Achievement Target se jyada nahi ho sakta." if !allow_over_target && target && achievement && achievement > target

    target_mapping = seed_distribution_target_match(data)
    new_farmer_target = target_mapping&.dig(:new_farmer_target)
    farmer_count = whole_number_value(data["farmer_count"])
    selected_farmer_ids = Array(data["selected_farmer_ids"]).map(&:to_s).reject(&:blank?).uniq
    unless new_farmer_target || record_source_slug == "other-target"
      errors << "Farmer Count required hai." if data["farmer_count"].blank?
      errors << "Mapped Farmers select karein." if selected_farmer_ids.blank?
      errors << "Farmer Count valid whole number hona chahiye." if farmer_count.nil?
      errors << "Farmer Count selected farmers ke count ke equal hona chahiye." if farmer_count && selected_farmer_ids.any? && farmer_count != selected_farmer_ids.size
      errors << "Farmer Count Target se jyada nahi ho sakta." if !allow_over_target && target && farmer_count && farmer_count > target
    end

    errors << "Mapped Other activity target select karein." if target_mapping.blank?
    errors << "Contact Number valid 10 digit hona chahiye." if data["contact_number"].present? && data["contact_number"].to_s.gsub(/\D/, "").length != 10
    errors
  end

  def missing_required_data_errors(data, fields)
    fields.filter_map do |key, label|
      "#{label} required hai." if data[key].blank?
    end
  end

  def whole_number_value(value)
    string = value.to_s.strip
    return nil if string.blank? || !string.match?(/\A\d+\z/)

    string.to_i
  end

  def decimal_value(value)
    string = value.to_s.strip
    return nil if string.blank?

    BigDecimal(string)
  rescue ArgumentError
    nil
  end

  def store_uploaded_module_file(upload)
    upload_dir = Rails.root.join("public", "uploads", "module_records")
    FileUtils.mkdir_p(upload_dir)

    extension = File.extname(upload.original_filename)
    basename = File.basename(upload.original_filename, extension).parameterize
    filename = "#{Time.current.to_i}-#{SecureRandom.hex(4)}-#{basename}#{extension.downcase}"
    path = upload_dir.join(filename)

    if upload.respond_to?(:tempfile) && upload.tempfile
      upload.tempfile.rewind
      IO.copy_stream(upload.tempfile, path)
    else
      File.binwrite(path, upload.read)
    end
    "/uploads/module_records/#{filename}"
  end

  def jeevika_jankar_transfer_error_messages(data)
    errors = missing_required_data_errors(data, "fcoc" => "FCOC", "user_name" => "User Name", "sidebar_menu" => "Sidebar Menu")
    names = Array(data["jeevika_jankar_names"]).compact_blank
    errors << "Jeevika Jankar Names select karein." if names.empty?
    office = transfer_user_office_keys[data["user_name"]]
    errors << "Selected user ka FCOC posting required hai." if office.blank?
    errors << "Selected user selected FCOC se related nahi hai." if office.present? && AgreementVrpScope.office_key(data["fcoc"]) != office
    if names.any? { |name| office.blank? || transfer_jeevika_jankar_office_keys[name] != office }
      errors << "Selected user ke FCOC ke Jeevika Jankar hi select karein."
    end
    errors
  end

  def jeevika_jankar_transfer_field?(field)
    record_source_slug == "jeevika-jankar-transfer" &&
      ["Sidebar Menu", "FCOC", "User Name", "Jeevika Jankar Names"].include?(field)
  end

  def jeevika_jankar_transfer_field_options(field)
    case field
    when "Sidebar Menu" then transferable_sidebar_menu_options
    when "FCOC" then transfer_user_office_keys.values.compact_blank.uniq.sort.map { |key| "FCOC #{key.titleize}" }
    when "User Name" then approver_options
    when "Jeevika Jankar Names" then transferable_jeevika_jankar_options
    else []
    end
  end

  # Only the screens where a transferred Jeevika Jankar is actually worked on.
  # Matched by sidebar label because these sit behind both module and route
  # links -- Target Mapping Master, the main case, is a route.
  TRANSFERABLE_MENU_LABELS = [
    "Target Mapping Master",
    "Training Form",
    "Training Form List",
    "Other Target",
    "Other Target List",
    "Bill Process",
    "Bill List"
  ].freeze

  def transferable_sidebar_menu_options
    labels = ApplicationHelper::SIDEBAR_SECTIONS
      .flat_map { |section| Array(section[:links]) }
      .map { |label, _kind, _target| label.to_s }
    TRANSFERABLE_MENU_LABELS.select { |label| labels.include?(label) }
  end

  # The Jeevika Jankars the signed-in user can hand over: the ones they can
  # already see, which is exactly what "Registered By" shows them in the list.
  def transferable_jeevika_jankar_options
    return [] unless model_ready?(:Vrp)

    transferable_jeevika_jankar_vrps.filter_map { |vrp| jeevika_jankar_transfer_label(vrp) }.uniq
  end

  def transferable_jeevika_jankar_vrps
    return @transferable_jeevika_jankar_vrps if defined?(@transferable_jeevika_jankar_vrps)
    return @transferable_jeevika_jankar_vrps = [] unless model_ready?(:Vrp)

    scope = Vrp.select(:id, :name, :user_name, :mobile_no, :fcoc)
      .order(:name).where(is_active: [true, nil], is_deleted: [false, nil])
    @transferable_jeevika_jankar_vrps = scope.to_a
  end

  # The picker narrows Jeevika Jankars to the chosen user's FCO, so both
  # dropdowns publish the same office key for the browser to compare.
  def jeevika_jankar_transfer_office_keys(field)
    case field
    when "User Name" then transfer_user_office_keys
    when "Jeevika Jankar Names" then transfer_jeevika_jankar_office_keys
    else {}
    end
  end

  def transfer_user_office_keys
    return @transfer_user_office_keys if defined?(@transfer_user_office_keys)
    return @transfer_user_office_keys = {} unless model_ready?(:User)

    @transfer_user_office_keys = User.order(created_at: :desc).each_with_object({}) do |user, map|
      full_name = user.full_name.presence || user.user_name.presence
      next if full_name.blank?

      label = user.role.present? ? "#{full_name} (#{user.role})" : full_name
      legacy = transfer_legacy_user_data[user.user_name.to_s] || {}
      candidates = [legacy["fcoc"], legacy["fcoc_name"], user.office_name, legacy["office_name"], legacy["office"], user.role, legacy["role"]].compact_blank
      posting = candidates.find { |value| value.to_s.match?(/\bfco(?:c)?\b/i) } || candidates.first
      key = AgreementVrpScope.office_key(posting)
      map[label] ||= key if key.present?
    end
  end

  def transfer_legacy_user_data
    @transfer_legacy_user_data ||= if model_ready?(:ModuleEntry)
      ModuleMirror.read_scope("new-user").order(updated_at: :desc).each_with_object({}) do |record, result|
        result[record.data["user_name"].to_s] ||= record.data if active_module_record?(record)
      end
    else
      {}
    end
  end

  def transfer_jeevika_jankar_office_keys
    @transfer_jeevika_jankar_office_keys ||= transferable_jeevika_jankar_vrps.each_with_object({}) do |vrp, map|
      label = jeevika_jankar_transfer_label(vrp)
      key = AgreementVrpScope.office_key(vrp.fcoc)
      map[label] = key if label.present? && key.present?
    end
  end

  # jeevika_jankar_transferred_vrps reads the trailing id back out of the saved
  # value, so it stays here. The mobile number sits in front of it to tell two
  # Jeevika Jankars with the same name apart; the form hides the id itself.
  def jeevika_jankar_transfer_label(vrp)
    name = vrp.name.presence || vrp.user_name.presence
    return nil if name.blank?

    [name, vrp.mobile_no.presence, vrp.id].compact.join(" - ")
  end

  def module_select_field?(field)
    return true if jeevika_jankar_transfer_field?(field)
    return false if current_slug == "training-topic-mapping" && ["Department", "Training Topic", "Training Subject"].include?(field)
    return false if record_source_slug == "training-form" && ["Trainee Department", "FCO Name", "External Input", "PAPL Staff Name"].include?(field)
    return false if other_target_record_source? && field == "Department"
    return true if current_slug == "parent-office-add" && field == "Parent Office"
    return true if training_target_field?(field)
    return true if training_people_field?(field)
    return true if training_activity_field?(field)
    return true if seed_distribution_target_field?(field)
    return true if seed_product_fpo_field?(field)

    source = field_sources[field]
    (source.present? && source[:module] != (@slug || current_slug)) || static_field_options(field).any?
  end

  def module_field_options(field)
    return jeevika_jankar_transfer_field_options(field) if jeevika_jankar_transfer_field?(field)
    return parent_office_parent_options if current_slug == "parent-office-add" && field == "Parent Office"
    return training_target_field_options(field) if training_target_field?(field)
    return training_people_field_options(field) if training_people_field?(field)
    return training_activity_field_options(field) if training_activity_field?(field)
    return seed_distribution_target_field_options(field) if seed_distribution_target_field?(field)
    return seed_product_fpo_options if seed_product_fpo_field?(field)

    source = field_sources[field]
    return [] unless ModuleEntry.table_exists?

    if source
      return [] if source[:module] == (@slug || current_slug)

      return values_from_module(source[:module], source[:field])
    end

    generic_field_options(field)
  end

  def module_field_reference_options(field)
    @module_field_reference_options ||= {}
    return @module_field_reference_options[field.to_s] if @module_field_reference_options.key?(field.to_s)

    if jeevika_jankar_transfer_field?(field)
      options = case field
      when "User Name"
        user_hierarchy_user_options
      when "Jeevika Jankar Names"
        transferable_jeevika_jankar_vrps.filter_map do |vrp|
          label = jeevika_jankar_transfer_label(vrp)
          { id: vrp.id.to_s, label: label, record_type: "Vrp" } if label.present?
        end
      else
        []
      end
      return @module_field_reference_options[field.to_s] = options
    end

    source = field_sources[field]
    return @module_field_reference_options[field.to_s] = [] unless source
    return @module_field_reference_options[field.to_s] = [] if source[:module] == (@slug || current_slug)
    if source[:module] == "new-user" && source[:field] == "approver_name_with_role"
      return @module_field_reference_options[field.to_s] = user_hierarchy_user_options.map do |option|
        { id: option[:id].to_s, label: option[:label], record_type: option[:record_type] }
      end
    end

    candidates = module_reference_source_keys(source[:module], source[:field])
    scope = ModuleMirror.read_scope(source[:module])
    @module_field_reference_options[field.to_s] = ModuleFieldOptionsCache.fetch(scope,
      ["reference-options-v1", *candidates], version: module_field_options_revision(scope)) do
      ModuleRecordReadQuery.projected_data_rows(scope.order(created_at: :desc, id: :desc), candidates)
        .filter_map do |id, data|
          label = candidates.filter_map { |key| data[key].presence }.first
          next if label.blank?

          { id: id.to_s, label: label.to_s, record_type: "ModuleRecord" }
        end.uniq { |option| option[:id] }
    end
  end

  def module_reference_source_keys(module_slug, field_key)
    keys = [field_key]
    keys << "role_name" if module_slug == "role-management" && field_key == "role"
    keys << "activity_group_name" if module_slug == "add-activity-group" && field_key == "main_activity_name"
    keys << "vrp_activity_name" if module_slug == "add-vrp-activity" && field_key == "activity_name"
    keys.concat(%w[activity_name vrp_activity_name]) if module_slug == "add-vrp-activity" && field_key == "sub_activity_name"
    keys << "category_name" if module_slug == "office-category-add" && field_key == "office_name"
    keys << "vrp_type_name" if module_slug == "add-vrp-type" && field_key == "jeevika_jankar_type_name"
    keys << "jeevika_jankar_type_name" if module_slug == "add-vrp-type" && field_key == "vrp_type_name"
    keys.uniq
  end

  def module_field_reference_id(field, label)
    normalized = normalize_dashboard_text(label)
    module_field_reference_options(field).find do |option|
      normalize_dashboard_text(option[:label]) == normalized
    end&.dig(:id)
  end

  def normalize_field_source_references!(data)
    field_sources.each do |field, source|
      next if source[:module] == (@slug || current_slug)

      key = field.parameterize(separator: "_")
      raw_id = data["#{key}_id"]
      raw_ids = data["#{key}_ids"]
      raw_value = data[key]
      values = raw_value.is_a?(Array) ? raw_value : [raw_value]
      ids = raw_ids.present? ? Array(raw_ids) : Array(raw_id)
      options = module_field_reference_options(field)
      selected = if ids.any?(&:present?)
        ids.filter_map { |id| options.find { |option| option[:id].to_s == id.to_s } }
      else
        values.compact_blank.filter_map do |value|
          options.find { |option| normalize_dashboard_text(option[:label]) == normalize_dashboard_text(value) }
        end
      end
      if selected.empty?
        if data.key?("#{key}_id") || data.key?("#{key}_ids")
          if raw_value.is_a?(Array) || raw_ids.present?
            data["#{key}_ids"] = []
            data["#{key}_id"] = nil
          else
            data["#{key}_id"] = nil
          end
        end
        next
      end

      selected_ids = selected.map { |option| option[:id].to_s.match?(/\A\d+\z/) ? option[:id].to_i : option[:id].to_s }
      if raw_value.is_a?(Array) || raw_ids.present?
        data["#{key}_ids"] = selected_ids
        data["#{key}_id"] = selected_ids.first
      else
        data["#{key}_id"] = selected_ids.first
      end
      record_types = selected.map { |option| option[:record_type] }.compact.uniq
      data["#{key}_record_type"] = raw_value.is_a?(Array) || raw_ids.present? ? selected.map { |option| option[:record_type] } : record_types.first if record_types.any?
      data[key] = raw_value.is_a?(Array) ? selected.map { |option| option[:label] } : selected.first[:label]
    end
  end

  def normalize_jeevika_jankar_transfer_reference_ids!(data)
    return unless record_source_slug == "jeevika-jankar-transfer"

    user_option = module_field_reference_options("User Name").find do |option|
      option[:id].to_s == data["user_name_id"].to_s ||
        normalize_dashboard_text(option[:label]) == normalize_dashboard_text(data["user_name"])
    end
    data["user_name_id"] = user_option ? user_option[:id].to_i : nil

    selected_ids = Array(data["jeevika_jankar_names_ids"]).filter_map do |id|
      module_field_reference_options("Jeevika Jankar Names").find { |option| option[:id].to_s == id.to_s }&.dig(:id)
    end
    if selected_ids.empty?
      selected_ids = Array(data["jeevika_jankar_names"]).filter_map do |label|
        module_field_reference_options("Jeevika Jankar Names").find do |option|
          normalize_dashboard_text(option[:label]) == normalize_dashboard_text(label)
        end&.dig(:id)
      end
    end
    data["jeevika_jankar_names_ids"] = selected_ids.map(&:to_i).uniq
  end

  def training_target_field?(field)
    record_source_slug == "training-form" && ["Month", "ICS / Block", "Gram Name"].include?(field)
  end

  def training_activity_field?(field)
    record_source_slug == "training-form" && ["Main Activity", "Sub Activity"].include?(field)
  end

  def training_people_field?(field)
    record_source_slug == "training-form" && ["Cluster Coordinator Name", "Agronomist Name", "PAPL Staff Name"].include?(field)
  end

  def training_people_field_options(field)
    case field
    when "Cluster Coordinator Name"
      cluster_coordinator_options
    when "Agronomist Name"
      agronomist_options
    when "PAPL Staff Name"
      papl_staff_options
    else
      []
    end
  end

  def cluster_coordinator_options
    return training_people_options_for_current_vrp(:cluster_coordinator) if vrp_login_user?

    (
      registered_user_options_matching(/cluster/i) +
      registered_vrp_cluster_names
    ).compact_blank.uniq.unshift("N/A").uniq
  end

  def agronomist_options
    selected_cc = @record&.data&.[]("cluster_coordinator_name").presence || @record&.data&.[]("internal_trainer_name_1").presence
    selected_cc ||= current_vrp_record&.cluster_incharge if vrp_login_user?

    mapped_head = user_hierarchy_head_for_cc(selected_cc) if selected_cc.present?
    options = []
    options << mapped_head if mapped_head.present?
    if vrp_login_user?
      options += training_people_options_for_current_vrp(:agronomist)
    else
      options += registered_user_options_matching(/agronomist|specialist/i)
    end
    options.compact_blank.uniq.unshift("N/A").uniq
  end

  def normalize_cc_name_for_lookup(name)
    name.to_s.sub(/\s*\([^)]*\)\s*\z/, "").gsub(/[^a-z0-9]+/i, " ").squish.downcase
  end

  def training_user_hierarchy_records
    @training_user_hierarchy_records ||= active_module_records_scope("user-hierarchy-mapping")
      .order(created_at: :desc).to_a
  end

  def training_user_hierarchy_by_member
    @training_user_hierarchy_by_member ||= training_user_hierarchy_records.each_with_object({}) do |record, index|
      collapsed_hierarchy_users(
        record.data["level_2_users"].presence || record.data["level_2_user"],
        record.data["level_3_users"].presence || record.data["level_3_user"]
      ).each do |member|
        key = normalize_cc_name_for_lookup(member)
        index[key] ||= record
      end
    end
  end

  def user_hierarchy_head_for_cc(cc_name)
    return nil if cc_name.blank?

    norm_cc = normalize_cc_name_for_lookup(cc_name)
    return nil if norm_cc.blank?
    return nil unless model_ready?(:ModuleEntry)

    index = training_user_hierarchy_by_member
    visited = Set.new
    current_target = norm_cc

    loop do
      break if visited.include?(current_target)
      visited.add(current_target)
      match = index[current_target]
      break unless match

      head = match.data["level_1_user"].to_s.strip
      return head if head.downcase.include?("agricultural specialist") || head.downcase.include?("agronomist")

      current_target = normalize_cc_name_for_lookup(head)
    end

    index[norm_cc]&.data&.[]("level_1_user")&.to_s&.strip
  end

  def user_hierarchy_cc_to_head_map
    return {} unless model_ready?(:ModuleEntry)

    @user_hierarchy_cc_to_head_map ||= training_user_hierarchy_by_member.keys.each_with_object({}) do |key, mapping|
      next if key.blank?

      mapping[key] = user_hierarchy_head_for_cc(key)
    end
  end

  def papl_staff_options
    (
      registered_app_user_names +
      registered_module_user_names
    ).compact_blank
      .select { |name| papl_staff_option_allowed?(name) }
      .uniq { |name| normalize_dashboard_text(name) }
      .unshift("N/A")
      .uniq
  end

  def training_people_options_for_current_vrp(kind)
    values = ["N/A"]
    vrp = current_vrp_record

    case kind
    when :cluster_coordinator
      values << vrp&.cluster_incharge
    when :agronomist
      mapped = user_hierarchy_head_for_cc(vrp&.cluster_incharge)
      values << (mapped.presence || current_vrp_creator_name(vrp))
    when :papl_staff
      values << current_app_user&.dig("name").presence || current_app_user&.dig("username")
    end

    values.map(&:to_s).map(&:strip).reject(&:blank?).uniq { |name| normalize_dashboard_text(name) }
  end

  def current_vrp_creator_name(vrp)
    return if vrp.blank? || vrp.created_by_id.blank?

    if model_ready?(:User)
      user = cached_user_find_by(id: vrp.created_by_id)
      label = user&.full_name.presence || user&.user_name.presence
      return label if label.present?
    end

    if model_ready?(:ModuleEntry)
      record = cached_module_record_find_by_id(vrp.created_by_id)
      label = [
        [record&.data&.[]("first_name"), record&.data&.[]("last_name")].compact_blank.join(" "),
        record&.data&.[]("user_name"),
        record&.data&.[]("name")
      ].compact_blank.first
      return label if label.present?
    end

    nil
  end

  def seed_distribution_target_field?(field)
    other_target_record_source? && ["Jeevika Jankar Name", "Month", "ICS", "Village", "Main Activity", "Sub Activity"].include?(field)
  end

  def seed_distribution_target_field_options(field)
    case field
    when "Jeevika Jankar Name"
      (
        seed_distribution_target_mappings.filter_map { |mapping| mapping[:jeevika_jankar_name].presence } +
        [current_seed_target_vrp_option&.dig(:label)]
      ).compact_blank.uniq
    when "Month"
      seed_distribution_target_month_options
    when "ICS"
      (
        seed_distribution_target_mappings.filter_map { |mapping| mapping[:ics].presence } +
        [@record&.data&.[]("ics"), @record&.data&.[]("ics_name")]
      ).compact_blank.uniq
    when "Village"
      seed_distribution_target_mappings.filter_map { |mapping| mapping[:village].presence }.uniq
    when "Main Activity"
      seed_distribution_target_mappings.filter_map { |mapping| mapping[:training_topic].presence }.uniq
    when "Sub Activity"
      seed_distribution_target_mappings.filter_map { |mapping| mapping[:training_subject].presence }.uniq
    else
      []
    end
  end

  def training_target_field_options(field)
    case field
    when "Month"
      training_target_month_options
    when "ICS / Block"
      training_target_mappings.filter_map { |mapping| mapping[:ics].presence }.uniq
    when "Gram Name"
      training_target_mappings.filter_map { |mapping| mapping[:village].presence }.uniq
    else
      []
    end
  end

  def training_activity_field_options(field)
    case field
    when "Main Activity"
      training_target_mappings.filter_map { |mapping| mapping[:main_activity].presence }.uniq
    when "Sub Activity"
      training_target_mappings.filter_map { |mapping| mapping[:sub_activity].presence }.uniq
    else
      []
    end
  end

  def training_activity_mappings
    return [] unless model_ready?(:ModuleEntry)

    ModuleMirror.read_scope("training-topic-mapping")
      .order(created_at: :desc)
      .select { |record| active_module_record?(record) }
      .map do |record|
        {
          department: first_present_data(record, "department", "trainee_department").to_s.strip,
          training_topic: first_present_data(record, "training_topic", "topic").to_s.strip,
          training_subject: first_present_data(record, "training_subject", "subject").to_s.strip
        }
      end
      .reject { |mapping| mapping.values.all?(&:blank?) }
      .uniq
  end

  def training_activity_setup_mappings
    activity_settings = jeevika_jankar_main_activity_settings
    sub_activities_by_main = training_setup_sub_activities_by_main

    activity_settings.filter_map do |normalized_name, setting|
      next unless training_main_activity_type?(setting[:main_activity_type])

      main_activity = setting[:main_activity_name].presence || normalized_name
      {
        main_activity: main_activity,
        main_activity_type: "Training",
        sub_activities: sub_activities_by_main[normalized_name] || []
      }
    end
  end

  def training_target_mappings
    @training_target_mappings ||= build_training_target_mappings
  end

  def training_target_browser_payload
    # The initial/edit form loads farmer details only after a target is chosen.
    # Keep just the fields used to filter target rows in the initial HTML; the
    # farmer IDs and trainer/contact metadata are fetched by the existing
    # target-farmers endpoint. This shrinks the escaped JSON embedded in the
    # form without changing the selected-target response or save payload.
    if training_form_initial_render? || training_edit_deferred_farmer_render?
      return {
        mappings: training_target_mappings.map do |mapping|
          mapping.slice(:target_mapping_id, :main_activity_type, :month, :ics, :village, :main_activity, :sub_activity)
        end,
        farmers: []
      }
    end

    farmers = []
    farmer_indexes = {}
    mappings = training_target_mappings.map do |mapping|
      indexes = Array(mapping[:farmers]).map do |farmer|
        farmer_indexes.fetch(farmer) do
          index = farmers.size
          farmers << farmer
          farmer_indexes[farmer] = index
        end
      end
      mapping.except(:farmers).merge(farmer_indexes: indexes)
    end
    { mappings: mappings, farmers: farmers }
  end

  def build_training_target_mappings
    return [] unless model_ready?(:TargetMapping)

    activity_settings = jeevika_jankar_main_activity_settings
    sub_activity_settings = jeevika_jankar_sub_activity_settings(activity_settings)

    saved_target_ids = @record&.module_slug == "training-form" ? Array(@record.data["target_mapping_ids"].presence || @record.data["target_mapping_id"]).map(&:to_s) : []
    scope = training_target_scope.or(TargetMapping.where(id: saved_target_ids))
    scope = TargetFormReadQuery.filter(scope) do |target|
      activity_setting = jeevika_jankar_activity_setting_for(target, activity_settings, sub_activity_settings)
      saved_target_ids.include?(target.id.to_s) || (activity_setting.present? && training_main_activity_type?(activity_setting[:main_activity_type]))
    end
    targets = scope.order(:ics_name, :ics_id, :village_name, :village_id, :id).to_a
      .select do |target|
        activity_setting = jeevika_jankar_activity_setting_for(target, activity_settings, sub_activity_settings)
        saved_target_ids.include?(target.id.to_s) || (activity_setting.present? && training_main_activity_type?(activity_setting[:main_activity_type]))
      end
    preload_target_vrps!(targets)
    include_completed_state = @record.present?

    saved_farmer_ids = @record&.module_slug == "training-form" ? training_record_selected_farmer_ids(@record) : []
    # New forms load farmers from the existing target-farmers endpoint when a
    # target is selected. Looking up every mapped farmer while building the
    # initial form payload duplicates that request and can make large forms slow.
    # HTML edit forms use that same endpoint (with record_id) and separately
    # render saved selections. Do not resolve every unrelated target's remote
    # farmer names before the edit page can be sent to the browser.
    deferred_farmer_lookup = training_form_initial_render? || training_edit_deferred_farmer_render?
    farmers_lookup = if deferred_farmer_lookup
      {}
    else
      all_farmer_ids = (targets.flat_map { |target| Array(target.afl_ids).map(&:to_s) } + saved_farmer_ids).reject(&:blank?).uniq
      training_farmers_for_ids(all_farmer_ids).index_by { |farmer| farmer[:id].to_s }
    end

    missing_external_ids = farmers_lookup.select { |fid, f| f[:record_missing] && fid !~ /\A\d+\z/ }.keys
    if missing_external_ids.any?
      missing_ids_set = Set.new(missing_external_ids)
      village_ids = targets.flat_map do |target|
        target_ids = Array(target.afl_ids).map(&:to_s)
        next [] unless target_ids.any? { |fid| missing_ids_set.include?(fid) }
        raw_vid = target.village_id
        vids = raw_vid.is_a?(String) && raw_vid.start_with?("[") ? (JSON.parse(raw_vid) rescue []) : Array(raw_vid)
        vids.flatten.map(&:to_s).reject(&:blank?)
      end.uniq
      if village_ids.any?
        fetch_training_external_farmer_names(village_ids, missing_ids_set).each do |fid, ext|
          farmers_lookup[fid] = farmers_lookup[fid].merge(ext).merge(record_missing: false)
        end
      end
    end

    targets
      .map do |target|
        farmer_ids = if deferred_farmer_lookup
          []
        else
          ids = Array(target.afl_ids).map(&:to_s).reject(&:blank?).uniq
          ids |= saved_farmer_ids if saved_target_ids.include?(target.id.to_s)
          ids
        end
        {
          target_mapping_id: target.id.to_s,
          vrp_id: target.vrp_id.to_s,
          jeevika_jankar_name: target.vrp&.name.presence || target.vrp&.user_name.presence || "Jeevika Jankar ##{target.vrp_id}",
          contact_number: target.vrp&.mobile_no.to_s.gsub(/\D/, "").last(10),
          month: target.month_name.to_s.strip,
          ics: target.ics_name.presence || target.ics_id,
          village: target.village_name.presence || target.village_id,
          main_activity_type: "Training",
          main_activity: target.main_activity_name.to_s.strip,
          sub_activity: target.activity_name.to_s.strip,
          new_farmer_target: new_farmer_target_mapping?(target),
          farmer_ids: farmer_ids,
          completed_farmer_ids: include_completed_state ? completed_training_farmer_ids_for(target, farmer_ids) : [],
          farmers: farmer_ids.filter_map { |fid| farmers_lookup[fid] }
        }
      end
      .reject { |mapping| mapping[:ics].blank? && mapping[:village].blank? }
      .uniq
  end

  def seed_distribution_target_mappings
    @seed_distribution_target_mappings ||= build_seed_distribution_target_mappings
  end

  # The farmer form can contain the same farmer in several target rows. Keep
  # one copy of each farmer in the HTML payload and let the browser rebuild the
  # unchanged per-target arrays.
  def seed_distribution_target_browser_payload
    if %w[other-target other-target-with-farmer].include?(record_source_slug)
      fields = %i[
        target_mapping_id vrp_id jeevika_jankar_name contact_number department month ics village
        training_topic training_subject target new_farmer_target
      ]
      fields << :mapped_farmer_ids if record_source_slug == "other-target-with-farmer"
      return {
        mappings: seed_distribution_target_mappings.map { |mapping| mapping.slice(*fields) },
        farmers: []
      }
    end

    # The Other with Farmer form can have thousands of live village farmers.
    # Its existing JavaScript fetches a selected target's farmers on demand, so
    # omit those repeated rows from the initial page while preserving the
    # selected target's exact response and save-time validation.
    if record_source_slug == "other-target-with-farmer"
      return {
        mappings: seed_distribution_target_mappings.map { |mapping| mapping.except(:farmers) },
        farmers: []
      }
    end

    farmers = []
    farmer_indexes = {}
    mappings = seed_distribution_target_mappings.map do |mapping|
      indexes = Array(mapping[:farmers]).map do |farmer|
        farmer_indexes.fetch(farmer) do
          index = farmers.size
          farmers << farmer
          farmer_indexes[farmer] = index
        end
      end
      mapping.except(:farmers).merge(farmer_indexes: indexes)
    end

    { mappings: mappings, farmers: farmers }
  end

  def build_seed_distribution_target_mappings
    return [] unless model_ready?(:TargetMapping)

    activity_settings = jeevika_jankar_main_activity_settings
    sub_activity_settings = jeevika_jankar_sub_activity_settings(activity_settings)
    other_with_farmer = record_source_slug == "other-target-with-farmer"
    scope = TargetFormReadQuery.filter(training_target_scope) do |target|
      setting = jeevika_jankar_activity_setting_for(target, activity_settings, sub_activity_settings)
      setting.present? && !training_main_activity_type?(setting[:main_activity_type]) &&
        (other_with_farmer ? other_with_farmer_activity_type?(setting[:main_activity_type]) : !other_with_farmer_activity_type?(setting[:main_activity_type]))
    end

    targets = preload_target_vrps!(
      scope
        .order(:ics_name, :ics_id, :village_name, :village_id, :id)
        .to_a
    )
    # Other with Farmer uses the existing selected-target request for its live
    # village list. Building every village's rows before rendering the form
    # created hundreds of queries and large temporary objects, even though the
    # browser intentionally excludes those rows from the initial payload.
    # Keep the same target and completion state here; load the unchanged farmer
    # list only when the user selects a target.
    include_farmer_payload = !other_with_farmer && @record.present? && record_source_slug != "other-target"
    include_completed_farmer_state = other_with_farmer || include_farmer_payload
    preload_other_target_completed_farmer_ids!(targets) if include_completed_farmer_state
    preload_training_farmers_for_targets!(targets) if include_farmer_payload

    targets
      .filter_map do |target|
        activity_setting = jeevika_jankar_activity_setting_for(target, activity_settings, sub_activity_settings)
        next unless activity_setting.present? && !training_main_activity_type?(activity_setting[:main_activity_type])
        # Only indicators set up as "Other with Farmer" belong on this form; the
        # plain Other Target screens keep every non-training indicator.
        if other_with_farmer
          next unless other_with_farmer_activity_type?(activity_setting[:main_activity_type])
          # The target closes once every farmer it was mapped against is done,
          # even though the village may still hold farmers outside that mapping.
          next if other_with_farmer_target_exhausted?(target)
        elsif other_with_farmer_activity_type?(activity_setting[:main_activity_type])
          next
        end

        farmer_ids = case record_source_slug
        when "other-target" then []
        # The live village list is loaded by seed_target_farmers after this
        # target is selected. That endpoint retains the historic list and
        # validation, including farmers registered after mapping.
        when "other-target-with-farmer" then []
        else target_farmer_ids(target)
        end
        {
          target_mapping_id: target.id.to_s,
          vrp_id: target.vrp_id.to_s,
          jeevika_jankar_name: target.vrp&.name.presence || target.vrp&.user_name.presence || "Jeevika Jankar ##{target.vrp_id}",
          contact_number: target.vrp&.mobile_no.to_s.gsub(/\D/, "").last(10),
          department: registered_vrp_fcoc(target.vrp),
          month: target.month_name.to_s.strip,
          ics: target.ics_name.presence || target.ics_id,
          village: target.village_name.presence || target.village_id,
          main_activity_type: "Other",
          training_topic: target.main_activity_name.to_s.strip,
          training_subject: target.activity_name.to_s.strip,
          target: target.target_quantity.to_s,
          new_farmer_target: new_farmer_target_mapping?(target),
          completed_farmer_ids: include_completed_farmer_state ? other_target_completed_farmer_ids_for(target.id) : [],
          # Which of the listed farmers the target was actually mapped against,
          # so the form can tell them apart from the rest of the village.
          mapped_farmer_ids: other_with_farmer ? target_farmer_ids(target) : [],
          farmers: include_farmer_payload ? resolve_target_farmer_details(target, farmer_ids) : []
        }
      end
      .reject { |mapping| mapping[:ics].blank? && mapping[:village].blank? }
      .uniq
  end

  def training_main_activity_type?(value)
    normalize_dashboard_text(value.presence || "Training") == normalize_dashboard_text("Training")
  end

  def other_with_farmer_activity_type?(value)
    normalize_dashboard_text(value) == normalize_dashboard_text("Other with Farmer")
  end

  # Done when the farmers the target was actually mapped against are all
  # covered. Extra village farmers do not keep a finished target open.
  def other_with_farmer_target_exhausted?(target)
    mapped = target_farmer_ids(target)
    return false if mapped.blank?

    (mapped - other_target_completed_farmer_ids_for(target.id)).empty?
  end

  # Farmers that only exist in the external register have no AFL row, so they
  # come back as "Mapped Farmer #<id>" with blank village/father/tracenet. Fill
  # those in from the village feed the ids came from.
  def resolve_target_farmer_details(target, farmer_ids)
    rows = training_farmers_for_ids(farmer_ids)
    missing = rows.select { |row| row[:record_missing] }
    return rows if missing.blank?

    village_ids = target_village_ids(target)
    return rows if village_ids.blank?

    lookup = village_external_farmer_details(village_ids)
    return rows if lookup.blank?

    rows.map do |row|
      details = row[:record_missing] && lookup[row[:id].to_s]
      details ? row.merge(details).merge(record_missing: false) : row
    end
  end

  def village_external_farmer_details(village_ids)
    @village_external_farmer_details_cache ||= {}

    preload_village_external_farmer_details!(village_ids)

    village_ids.each_with_object({}) do |village_id, memo|
      memo.merge!(@village_external_farmer_details_cache[village_id] || {})
    end
  end

  def preload_village_external_farmer_details!(village_ids)
    @village_external_farmer_details_cache ||= {}
    village_ids = Array(village_ids).map(&:to_s).reject(&:blank?).uniq
    missing_ids = village_ids.reject { |village_id| @village_external_farmer_details_cache.key?(village_id) }
    return @village_external_farmer_details_cache if missing_ids.blank?

    keys_by_village = missing_ids.index_with { |village_id| ["training-village-farmer-details-v2", village_id] }
    cached = Rails.cache.read_multi(*keys_by_village.values)
    unresolved = []
    keys_by_village.each do |village_id, cache_key|
      if cached.key?(cache_key)
        @village_external_farmer_details_cache[village_id] = cached[cache_key] || {}
      else
        unresolved << village_id
      end
    end

    if unresolved.any?
      fetched_by_village = fetch_training_external_farmer_names(unresolved, nil, group_by_village: true)
      unresolved.each do |village_id|
        @village_external_farmer_details_cache[village_id] = fetched_by_village.fetch(village_id.to_s, {})
      end
      Rails.cache.write_multi(
        unresolved.select { |village_id| fetched_by_village.key?(village_id.to_s) }
          .to_h { |village_id| [keys_by_village[village_id], @village_external_farmer_details_cache[village_id]] },
        expires_in: 5.minutes
      )
    end

    @village_external_farmer_details_cache
  end

  def other_target_completed_farmer_ids_for(target_mapping_id)
    return [] unless model_ready?(:ModuleEntry)

    if defined?(@other_target_completed_farmer_ids_by_target) && @other_target_completed_farmer_ids_by_target.key?(target_mapping_id.to_s)
      return Array(@other_target_completed_farmer_ids_by_target[target_mapping_id.to_s])
    end

    targets = model_ready?(:TargetMapping) ? TargetMapping.where(id: target_mapping_id).to_a : []
    preload_other_target_completed_farmer_ids!(targets)
    Array(@other_target_completed_farmer_ids_by_target[target_mapping_id.to_s])
  end

  def preload_other_target_completed_farmer_ids!(targets)
    targets_by_id = Array(targets).index_by { |target| target.id.to_s }
    @other_target_completed_farmer_ids_by_target ||= {}
    return @other_target_completed_farmer_ids_by_target if targets_by_id.blank?

    missing_targets_by_id = targets_by_id.reject { |id, _target| @other_target_completed_farmer_ids_by_target.key?(id) }
    return @other_target_completed_farmer_ids_by_target if missing_targets_by_id.blank?

    records = ModuleMirror.read_scope(record_source_slug)
      .order(created_at: :asc)
      .reject { |record| record.id.to_s == params[:id].to_s }
      .select { |record| blocking_other_target_record?(record) }

    records_by_target = index_other_target_records_by_target(records, Hash.new { |hash, key| hash[key] = [] }, target_ids: missing_targets_by_id.keys)

    @other_target_completed_farmer_ids_by_target.merge!(missing_targets_by_id.transform_values do |target|
      mapped_farmer_ids = target_farmer_ids(target)
      completed_ids = Array(records_by_target[target.id.to_s]).map(&:to_s).reject(&:blank?).uniq
      mapped_farmer_ids.present? ? (completed_ids & mapped_farmer_ids) : completed_ids
    end)
  end

  def blocking_other_target_record?(record)
    return false if truthy_module_flag?(record.data["deleted"]) ||
      truthy_module_flag?(record.data["is_deleted"]) ||
      truthy_module_flag?(record.data["discarded"])

    status = record.data["approval_status"].presence || record.data["approval_state"].presence || record.data["status"].presence
    return true if status.blank?

    normalized_status = normalize_dashboard_text(status)
    return false if normalized_status.include?("reject") ||
      normalized_status.include?("return") ||
      normalized_status == "inactive"

    true
  end

  def training_target_month_options
    @training_target_month_options ||= build_training_target_month_options
  end

  def build_training_target_month_options
    target_months = if model_ready?(:TargetMapping)
      training_target_scope
        .where.not(month_name: [nil, ""])
        .distinct
        .pluck(:month_name)
    else
      []
    end

    master_months = active_month_master_rows.filter_map { |record| record.data["month_name"].presence }

    (master_months + target_months)
      .map(&:to_s)
      .map(&:strip)
      .reject(&:blank?)
      .uniq
      .sort_by { |month| [dashboard_month_index(month), month] }
  end

  def seed_distribution_target_month_options
    @seed_distribution_target_month_options ||= build_seed_distribution_target_month_options
  end

  def build_seed_distribution_target_month_options
    target_months = if model_ready?(:TargetMapping)
      training_target_scope
        .where.not(month_name: [nil, ""])
        .distinct
        .pluck(:month_name)
    else
      []
    end
    master_months = active_month_master_rows.filter_map { |record| record.data["month_name"].presence }

    (master_months + target_months)
      .map(&:to_s)
      .map(&:strip)
      .reject(&:blank?)
      .uniq
      .sort_by { |month| [dashboard_month_index(month), month] }
  end

  def current_seed_target_vrp_option
    return nil unless vrp_login_user? && current_vrp_record.present?

    {
      value: current_vrp_record.id.to_s,
      label: current_vrp_record.name.presence || current_vrp_record.user_name.presence || "Jeevika Jankar ##{current_vrp_record.id}",
      contact_number: current_vrp_record.mobile_no.to_s.gsub(/\D/, "").last(10),
      department: registered_vrp_fcoc(current_vrp_record)
    }
  end

  def training_target_scope
    scope = TargetMapping.all
    if %w[training-form training-form-list].include?(current_slug.to_s) && !admin_dashboard_user? && !vrp_login_user?
      ids = module_directly_mapped_cluster_vrp_ids
      return scope.where(vrp_id: ids) if ids.any?
      return scope
    end
    is_vrp_login = vrp_login_user?
    scope = scope.where(vrp_id: current_vrp_record.id) if is_vrp_login && current_vrp_record.present?
    if !is_vrp_login && !admin_dashboard_user? && module_mapped_vrp_scope_active?
      visible_vrp_ids = module_cluster_visible_vrp_ids
      scope = scope.where(vrp_id: visible_vrp_ids) if visible_vrp_ids.any?
    end
    scope
  end

  def completed_training_farmer_ids_for(target, farmer_ids)
    farmer_ids = Array(farmer_ids).map(&:to_s).reject(&:blank?).uniq
    return [] unless model_ready?(:ModuleEntry)

    # Target progress is calculated repeatedly while rendering a dashboard.
    # Restrict the candidate records to this target's month and VRP instead of
    # scanning every training form in the system once for every target row.
    records = training_records_matching_dashboard_target(target, farmer_ids)

    # A target mapped without a farmer list still gets credit for the work: the
    # farmers the Jeevika Jankar actually trained are counted directly. Keeping
    # the old empty-list shortcut left such targets stuck at zero achievement
    # even though matching trainings had been submitted.
    return records.flat_map { |record| training_record_selected_farmer_ids(record) }.uniq if farmer_ids.blank?

    records
      .flat_map { |record| training_record_selected_farmer_ids(record) & farmer_ids }
      .uniq
  end

  def dashboard_training_completion_records
    return @dashboard_training_completion_records if defined?(@dashboard_training_completion_records)

    @dashboard_training_completion_records = ModuleMirror.read_scope("training-form")
      .order(created_at: :desc)
      .select { |record| active_module_record?(record) }
      .select { |record| training_record_countable?(record) }
  end

  def training_record_countable?(record)
    @unapproved_training_record_ids ||= TrainingEditApproval.unapproved_record_ids.to_set
    return false if @unapproved_training_record_ids.include?(record.id.to_s)

    training_record_status_countable?(record)
  end

  def training_record_status_countable?(record)
    statuses = [
      record.data["status"],
      record.data["approval_status"],
      record.data["approval_state"]
    ].map { |value| normalize_dashboard_text(value) }.reject(&:blank?)

    statuses.none? do |status|
      status.include?("reject") || status.include?("return") || status == "inactive"
    end
  end

  def completed_training_farmer_ids_for_target_deadline(target, farmer_ids)
    farmer_ids = Array(farmer_ids).map(&:to_s).reject(&:blank?).uniq
    return [] if farmer_ids.blank?
    return completed_training_farmer_ids_for(target, farmer_ids) if target.completion_date.blank?
    return [] unless model_ready?(:ModuleEntry)

    matching_training_records_for_target(target, farmer_ids)
      .flat_map { |record| training_record_selected_farmer_ids(record) & farmer_ids }
      .uniq
  end

  def matching_training_records_for_target(target, farmer_ids)
    @matching_training_records_for_target_cache ||= {}
    cache_key = [target.id, target.completion_date.to_s]
    return @matching_training_records_for_target_cache[cache_key] if @matching_training_records_for_target_cache.key?(cache_key)

    @matching_training_records_for_target_cache[cache_key] = training_records_matching_dashboard_target(target, farmer_ids)
      .select { |record| training_record_within_completion_date?(record, target.completion_date) }
  end

  # Reuse the target's already month/VRP-scoped records. The former path
  # scanned every training form for every target row, which was the dominant
  # CPU cost on large dashboard requests.
  def training_records_matching_dashboard_target(target, farmer_ids)
    @training_records_matching_dashboard_target_cache ||= {}
    cache_key = target.id.to_s
    return @training_records_matching_dashboard_target_cache[cache_key] if @training_records_matching_dashboard_target_cache.key?(cache_key)

    @training_records_matching_dashboard_target_cache[cache_key] = dashboard_training_form_records([target], farmer_ids)
      .select { |record| training_record_matches_dashboard_target?(record, target, farmer_ids) }
  end

  def training_record_within_completion_date?(record, completion_date)
    @training_record_deadline_cache ||= {}
    cache_key = [record.id, completion_date.to_s]
    return @training_record_deadline_cache[cache_key] if @training_record_deadline_cache.key?(cache_key)

    deadline = parse_module_date(completion_date)
    return @training_record_deadline_cache[cache_key] = true if deadline.blank?

    record_date = parse_module_date(training_summary(record)[:training_date]) ||
      (record.created_at.to_date if record.respond_to?(:created_at) && record.created_at.present?)
    return @training_record_deadline_cache[cache_key] = false if record_date.blank?

    @training_record_deadline_cache[cache_key] = record_date <= deadline
  end

  def training_completion_index
    return @training_completion_index if defined?(@training_completion_index)

    @training_completion_index = Hash.new { |hash, key| hash[key] = [] }
    return @training_completion_index unless model_ready?(:ModuleEntry)

    records = dashboard_training_completion_records

    records.each do |record|
      next if @record&.id.present? && record.id == @record.id

      summary = training_summary(record)
      key = training_activity_key(summary[:month], summary[:training_topic], summary[:training_subject])
      next if key.all?(&:blank?)

      @training_completion_index[key] |= training_record_selected_farmer_ids(record)
    end

    @training_completion_index
  end

  def training_activity_key(month, main_activity, sub_activity = nil)
    [
      normalize_dashboard_text(month),
      normalize_dashboard_text(main_activity),
      normalize_dashboard_text(sub_activity)
    ]
  end

  def training_farmers_for_ids(farmer_ids)
    return [] unless model_ready?(:Afl)

    farmer_ids = Array(farmer_ids).map(&:to_s).reject(&:blank?).uniq
    return [] if farmer_ids.blank?

    farmers_by_id = training_farmers_by_id(farmer_ids)
    resolved_farmers = farmers_by_id
      .values
      .map do |farmer|
        {
          id: farmer.id.to_s,
          farmer_name: dashboard_text_value(farmer.farmer_name).presence || "Farmer ##{farmer.id}",
          village_name: dashboard_text_value(farmer.village_name),
          father_name: dashboard_text_value(farmer.father_name),
          tracenet_no: dashboard_text_value(farmer.tracenet_no),
          mobile_no: dashboard_text_value(farmer.mobile_no),
          khasara_no: dashboard_text_value(farmer.khasara_no)
        }
      end

    # Older target mappings can retain valid target IDs after AFL master data is
    # re-imported with new database IDs. Keep those original mapped IDs visible
    # and selectable so training completion continues against the saved target.
    missing_farmers = farmer_ids.reject { |farmer_id| farmers_by_id.key?(farmer_id) }.map do |farmer_id|
      {
        id: farmer_id,
        farmer_name: "Mapped Farmer ##{farmer_id}",
        village_name: nil,
        father_name: nil,
        tracenet_no: nil,
        mobile_no: nil,
        khasara_no: nil,
        record_missing: true
      }
    end

    (resolved_farmers + missing_farmers).sort_by do |farmer|
      [farmer[:record_missing] ? 1 : 0, farmer[:farmer_name].to_s.downcase, farmer[:id].to_i]
    end
  end

  # needed_ids nil means "every farmer the village has", which is what the
  # training form needs so a Jeevika Jankar can pick beyond the mapped target.
  def fetch_training_external_farmer_names(village_ids, needed_ids = nil, group_by_village: false)
    result = {}
    result_by_village = Hash.new { |hash, key| hash[key] = {} }
    village_ids.each_slice(6) do |batch|
      threads = batch.to_h do |vid|
        [vid, Thread.new do
          Rails.application.executor.wrap do
            uri = URI("https://asa.ploughmanagro.com/api/farmers/get_farmers.json")
            rows = []
            page = 1
            loop do
              uri.query = URI.encode_www_form(data_type: "detail", type: "village", village_id: vid, page: page, per_page: 500)
              resp = AsaApiClient.get(uri, open_timeout: 4, read_timeout: 12)
              raise "ASA farmer detail request failed (HTTP #{resp.code})" unless resp.is_a?(Net::HTTPSuccess)
              payload = JSON.parse(resp.body)
              raise "ASA farmer detail request was rejected" if payload["success"] == false
              page_rows = Array(payload["data"])
              rows.concat(page_rows)
              break if page_rows.empty? || rows.size >= Integer(payload["count"])
              page += 1
            end
            rows
          rescue StandardError => e
            Rails.logger.warn("Training external farmer fetch for village #{vid}: #{e.message}")
            nil
          end
        end]
      end
      ActiveSupport::Dependencies.interlock.permit_concurrent_loads do
        threads.each do |vid, thread|
          rows = thread.value
          next if rows.nil?

          result_by_village[vid.to_s] ||= {}
          Array(rows).each do |row|
            farmer = row["farmer"].is_a?(Hash) ? row["farmer"] : row
            fid = (farmer["farmer_unique_id"].presence || farmer["id"].presence).to_s
            next if fid.blank?
            next if needed_ids && !needed_ids.include?(fid)
            details = {
              village_name: farmer["village_name"].presence || row.dig("address", "village").presence || row.dig("grouping", "village"),
              farmer_name: farmer["farmer_name"].to_s.strip.presence || "Farmer ##{fid}",
              father_name: farmer["father_husband_name"].presence || farmer["father_name"].presence,
              tracenet_no: farmer["tracenet_id"].presence || farmer["tracenet_no"].presence,
              mobile_no: farmer["mobile_no"].presence,
              khasara_no: Array(row["lands"]).filter_map { |l| l["khasra_no"].presence || l["plot_no"].presence }.join(", ").presence
            }
            result[fid] ||= details
            result_by_village[vid.to_s][fid] ||= details
          end
        end
      end
    end
    group_by_village ? result_by_village : result
  end

  def role_management_mappings
    return [] unless model_ready?(:ModuleEntry)

    stakeholder_role_mappings = ModuleMirror.relation_for("stakeholder-role")
      .order(created_at: :desc)
      .select { |record| active_module_record?(record) }
      .flat_map do |record|
        stakeholder_role = first_present_data(record, "stakeholder_role").to_s.strip
        parent_office = first_present_data(record, "parent_office", "parent_category", "office_name", "office").to_s.strip
        office_name = first_present_data(record, "office_name", "office").to_s.strip
        mapping_labels_for_option(stakeholder_role, :stakeholder_role).map do |stakeholder_role_label|
          {
            stakeholder: first_present_data(record, "stakeholder_category", "stakeholder_name", "stakeholder").to_s.strip,
            stakeholder_role: stakeholder_role,
            stakeholder_role_label: stakeholder_role_label,
            parent_office: parent_office,
            office_category: parent_office,
            office_name: office_name,
            office: office_name,
            role: "",
            role_label: "",
            role_name: "",
            role_name_label: "",
            user_management_role: "",
            user_management_role_label: "",
            person_type: "",
            person_type_label: ""
          }
        end
      end

    role_mappings = ModuleMirror.relation_for("role-name")
      .order(created_at: :desc)
      .select { |record| active_module_record?(record) }
      .flat_map do |record|
        role = first_present_data(record, "role_name").to_s.strip
        mapping_labels_for_option(role, :role).map do |role_label|
          {
            stakeholder: first_present_data(record, "stakeholder_category", "stakeholder_name", "stakeholder").to_s.strip,
            stakeholder_role: first_present_data(record, "stakeholder_role").to_s.strip,
            role: role,
            role_label: role_label,
            role_name: "",
            role_name_label: "",
            user_management_role: "",
            user_management_role_label: "",
            person_type: ""
          }
        end
      end

    user_management_role_mappings = ModuleMirror.read_scope("user-management-role")
      .order(created_at: :desc)
      .select { |record| active_module_record?(record) }
      .flat_map do |record|
        user_management_role = first_present_data(record, "user_management_role").to_s.strip
        mapping_labels_for_option(user_management_role, :user_management_role).map do |user_management_role_label|
          {
            stakeholder: first_present_data(record, "stakeholder_category", "stakeholder_name", "stakeholder").to_s.strip,
            stakeholder_role: first_present_data(record, "stakeholder_role").to_s.strip,
            role: first_present_data(record, "role", "role_name").to_s.strip,
            role_name: "",
            role_name_label: "",
            user_management_role: user_management_role,
            user_management_role_label: user_management_role_label,
            person_type: ""
          }
        end
      end

    person_type_mappings = ModuleMirror.read_scope("person-type")
      .order(created_at: :desc)
      .select { |record| active_module_record?(record) }
      .flat_map do |record|
        role = first_present_data(record, "role", "role_name").to_s.strip
        user_management_role = first_present_data(record, "user_management_role").to_s.strip
        person_type = first_present_data(record, "person_type").to_s.strip
        joined_type_labels(role, user_management_role, person_type).map do |person_type_label|
          {
            stakeholder: first_present_data(record, "stakeholder_category", "stakeholder_name", "stakeholder").to_s.strip,
            stakeholder_role: first_present_data(record, "stakeholder_role").to_s.strip,
            role: role,
            role_name: "",
            role_name_label: "",
            user_management_role: user_management_role,
            person_type: person_type,
            person_type_label: person_type_label
          }
        end
      end

    (stakeholder_role_mappings + role_mappings + user_management_role_mappings + person_type_mappings)
      .reject { |mapping| mapping[:stakeholder_role].blank? && mapping[:role].blank? && mapping[:role_name].blank? && mapping[:user_management_role].blank? && mapping[:person_type].blank? }
      .uniq
  end

  def label_with_registered_name(value, attribute)
    mapping_labels_for_option(value, attribute).first.to_s
  end

  def access_control_field_options(field, selected_value = nil)
    key = case field
    when "Stakeholder"
      :stakeholder
    when "Stakeholder Role"
      :stakeholder_role
    when "Role Name", "Role"
      :role
    when "Jeevika Jankar Type"
      return (module_field_options("Jeevika Jankar Type") + [selected_value]).compact_blank.uniq
    end
    return [] unless key

    options = access_control_role_mappings.filter_map { |mapping| mapping[key].presence }
    options << selected_value if selected_value.present?
    options.compact_blank.uniq
  end

  def access_control_role_mappings
    registered_access_users
      .filter_map do |data|
        stakeholder = data["stakeholder"].to_s.strip
        stakeholder_role = data["stakeholder_role"].to_s.strip
        role = (data["role"].presence || data["role_name"]).to_s.strip
        next if stakeholder.blank? || stakeholder_role.blank? || role.blank?

        {
          stakeholder: stakeholder,
          stakeholder_role: stakeholder_role,
          stakeholder_role_label: stakeholder_role,
          role: role,
          role_label: role,
          role_name: "",
          role_name_label: "",
          user_management_role: data["user_management_role"].to_s.strip,
          user_management_role_label: data["user_management_role"].to_s.strip,
          person_type: data["person_type"].to_s.strip,
          person_type_label: data["person_type"].to_s.strip
        }
      end
      .uniq
  end

  def registered_access_users
    registered_access_user_model_rows + registered_access_module_rows
  end

  def registered_access_user_model_rows
    return [] unless model_ready?(:User)

    User.order(updated_at: :desc).filter_map do |user|
      status = user.respond_to?(:status) ? user.status.to_s : "Active"
      next if status.casecmp("Inactive").zero?

      {
        "stakeholder" => user.stakeholder,
        "stakeholder_role" => user.stakeholder_role,
        "role" => user.role,
        "role_name" => user.respond_to?(:role_name) ? user.role_name : nil,
        "user_management_role" => user.respond_to?(:user_management_role) ? user.user_management_role : nil,
        "person_type" => user.respond_to?(:person_type) ? user.person_type : nil
      }
    end
  end

  def registered_access_module_rows
    return [] unless model_ready?(:ModuleEntry)

    active_module_records_scope("new-user")
      .order(updated_at: :desc)
      .map(&:data)
  end

  def mapping_labels_for_option(value, attribute)
    return [] if value.blank?

    [value]
  end

  def joined_type_labels(role, user_management_role, person_type)
    base = [role, user_management_role, person_type].compact_blank.join("-")
    return [] if base.blank?
    [base]
  end

  def registered_names_for_option(attribute, value)
    return [] if value.blank?

    (
      registered_vrp_names_for_option(attribute, value) +
      registered_user_names_for_option(attribute, value) +
      registered_module_user_names_for_option(attribute, value)
    ).compact_blank.uniq
  end

  def registered_user_options_matching(pattern)
    (
      registered_app_user_rows_matching(pattern) +
      registered_module_user_rows_matching(pattern)
    ).compact_blank.uniq
  end

  def training_staff_option_users
    @training_staff_option_users ||= User.order(updated_at: :desc)
      .select(:id, :first_name, :last_name, :user_name, :role, :role_name,
        :stakeholder_role, :user_management_role, :person_type).to_a
  end

  def registered_app_user_rows_matching(pattern)
    return [] unless model_ready?(:User)

    training_staff_option_users.filter_map do |user|
      values = [
        user.try(:role),
        user.try(:role_name),
        user.try(:stakeholder_role),
        user.try(:user_management_role),
        user.try(:person_type)
      ].map(&:to_s)
      next unless values.any? { |value| value.match?(pattern) }

      user.full_name.presence || user.user_name.presence
    end
  end

  def training_staff_option_module_users
    @training_staff_option_module_users ||= begin
      keys = %w[role role_name stakeholder_role user_management_role person_type first_name last_name user_name]
      projection = keys.map { |key| "'#{key}', data::json -> '#{key}'" }.join(", ")
      active_module_records_scope("new-user").order(updated_at: :desc)
        .select(:id, :module_slug, :created_at, :updated_at)
        .select("json_build_object(#{projection})::text AS data").to_a
    end
  end

  def registered_module_user_rows_matching(pattern)
    return [] unless model_ready?(:ModuleEntry)

    training_staff_option_module_users.filter_map do |record|
      values = [
        record.data["role"],
        record.data["role_name"],
        record.data["stakeholder_role"],
        record.data["user_management_role"],
        record.data["person_type"]
      ].map(&:to_s)
      next unless values.any? { |value| value.match?(pattern) }

      [record.data["first_name"], record.data["last_name"]].compact_blank.join(" ").presence || record.data["user_name"].presence
    end
  end

  def training_form_initial_render?
    @record.blank? && record_source_slug == "training-form" && action_name == "show"
  end

  def training_edit_deferred_farmer_render?
    @record&.module_slug == "training-form" && record_source_slug == "training-form" &&
      action_name == "edit" && request&.format&.html?
  end

  def registered_vrp_cluster_names
    return [] unless model_ready?(:Vrp)
    return [] unless Vrp.column_names.include?("cluster_incharge")

    Vrp.order(updated_at: :desc).pluck(:cluster_incharge).compact_blank.uniq
  end

  def registered_app_user_names
    return [] unless model_ready?(:User)

    User.order(updated_at: :desc).pluck(:first_name, :last_name, :user_name).filter_map do |first_name, last_name, user_name|
      [first_name, last_name].compact_blank.join(" ").presence || user_name.presence
    end
  end

  def registered_module_user_names
    return [] unless model_ready?(:ModuleEntry)

    active_module_records_scope("new-user")
      .order(updated_at: :desc)
      .filter_map { |record| [record.data["first_name"], record.data["last_name"]].compact_blank.join(" ").presence || record.data["user_name"].presence }
  end

  def papl_staff_option_allowed?(name)
    normalized_name = normalize_dashboard_text(name)
    normalized_name.present? && normalized_name != "admin"
  end

  def registered_vrp_names_for_option(attribute, value)
    return [] unless model_ready?(:Vrp)
    return [] unless Vrp.column_names.include?(attribute.to_s)

    Vrp.where(attribute => value).order(updated_at: :desc).filter_map { |vrp| vrp.name.presence }
  end

  def registered_user_names_for_option(attribute, value)
    return [] unless model_ready?(:User)
    return [] unless User.column_names.include?(attribute.to_s)

    User.where(attribute => value).order(updated_at: :desc).filter_map { |user| user.full_name.presence || user.user_name.presence }
  end

  def registered_module_user_names_for_option(attribute, value)
    return [] unless model_ready?(:ModuleEntry)

    key = attribute.to_s
    return [] unless key.match?(/\A[a-zA-Z0-9_]+\z/)

    active_module_records_scope("new-user")
      .where("LOWER(BTRIM(data::jsonb ->> '#{key}')) = ?", value.to_s.strip.downcase)
      .order(updated_at: :desc)
      .filter_map { |record| [record.data["first_name"], record.data["last_name"]].compact_blank.join(" ").presence || record.data["user_name"].presence }
  end

  def location_hierarchy_mappings
    return @location_hierarchy_mappings if defined?(@location_hierarchy_mappings)
    return [] unless model_ready?(:ModuleEntry)

    # Location masters are shared by every viewer. Check their revision on each
    # request, but do not rebuild the entire directory for every form/tab.
    # Counts detect creates/deletes. PostgreSQL's per-row transaction version
    # (xmin) changes for every persisted update, including imports that bypass
    # Rails timestamps, so an edit to an older row cannot leave a stale
    # dropdown merely because another row has the newest updated_at value.
    key = ["jj-location-hierarchy-v1", location_catalogue_revision]
    @location_hierarchy_mappings = CatalogueReadCache.fetch(location_catalogue_cache, key,
      version: location_catalogue_revision, current_version: -> { read_location_catalogue_revision },
      shared: shared_form_catalogue_cache) { build_location_hierarchy_mappings }.deep_dup
  end

  def location_hierarchy_browser_json
    return @location_hierarchy_browser_json if defined?(@location_hierarchy_browser_json)

    key = ["jj-location-browser-json-v1", location_catalogue_revision]
    @location_hierarchy_browser_json = DashboardCacheFill.synchronize(key) do
      location_catalogue_cache.fetch(key, expires_in: 1.hour) do
        location_hierarchy_mappings.to_json
      end
    end
  end

  # The form embeds the catalogue above in a data attribute, which meant every
  # location page re-ran json_escape and then ERB's html_escape over the whole
  # payload. The JSON was cached but its escaped form was not, so each request
  # built two fresh copies of it - and the larger copy on its own is bigger than
  # Ruby's default 16MB malloc limit, which forces a stop-the-world major GC
  # that stalls the other Puma thread as well.
  #
  # The escaped text only changes when the catalogue revision does, so it is
  # cached under the same revision key. The value returned is exactly what
  # `<%= json_escape(location_hierarchy_browser_json) %>` produced, marked
  # html_safe so ERB writes it straight out instead of escaping a second time.
  def location_hierarchy_browser_attribute
    return @location_hierarchy_browser_attribute if defined?(@location_hierarchy_browser_attribute)

    key = ["jj-location-browser-attribute-v1", location_catalogue_revision]
    escaped = CatalogueReadCache.fetch(location_catalogue_cache, key,
      version: location_catalogue_revision, current_version: -> { read_location_catalogue_revision },
      shared: shared_form_catalogue_cache) do
      # html_escape hands back a SafeBuffer, and SafeBuffer#to_s returns
      # itself, so store an explicit plain String. What is cached is then
      # unambiguous text rather than something whose html_safe? flag has to
      # survive the store, and the line below is the single place that
      # decides this value is safe to write out as-is.
      String.new(ERB::Util.html_escape(ERB::Util.json_escape(location_hierarchy_browser_json)))
    end
    @location_hierarchy_browser_attribute = escaped.html_safe
  end

  def location_catalogue_revision
    return @location_catalogue_revision if defined?(@location_catalogue_revision)

    @location_catalogue_revision = read_location_catalogue_revision
  end

  def read_location_catalogue_revision
    version = ModuleRecordReadVersion.read(slugs: LOCATION_MODULE_SLUGS)
    return version if version

    version_rows = ModuleMirror.read_scope(LOCATION_MODULE_SLUGS)
      .group(:module_slug).order(:module_slug)
      .pluck(
        :module_slug,
        Arel.sql("COUNT(*)"),
        Arel.sql("COALESCE(SUM((xmin::text)::bigint), 0)"),
        Arel.sql("COALESCE(MAX((xmin::text)::bigint), 0)")
      )
    Digest::SHA256.hexdigest(version_rows.to_json)
  end

  def location_catalogue_cache
    # Tests use their isolated store so cache lifecycle and invalidation remain
    # directly verifiable. Production uses the fast local copy described above.
    Rails.env.test? ? Rails.cache : LOCATION_CATALOGUE_MEMORY_CACHE
  end

  # Forms such as VRP, target and JJ screens need the same compact location
  # payload as the hierarchy builder.  Previously every controller instance
  # ran jsonb_each/jsonb_object_agg again, even when the source catalogue had
  # not changed.  Keep the projected rows by catalogue revision, then create
  # fresh LocationRecord/data objects per request below.  That preserves the
  # existing ordering and prevents a caller from mutating cached option data.
  def cached_location_projection_rows(slugs)
    normalized_slugs = slugs.map(&:to_s).sort.freeze
    key = ["jj-location-projection-v1", normalized_slugs, location_catalogue_revision]

    CatalogueReadCache.fetch(location_catalogue_cache, key,
      version: location_catalogue_revision, current_version: -> { read_location_catalogue_revision },
      shared: shared_form_catalogue_cache) do
      quoted_keys = LOCATION_DATA_KEYS.map { |key| ActiveRecord::Base.connection.quote(key) }.join(", ")
      data_projection = Arel.sql(
        "(SELECT COALESCE(jsonb_object_agg(key, value), '{}'::jsonb) " \
        "FROM jsonb_each(#{jsonb_object_or_empty('data')}) WHERE key IN (#{quoted_keys}))"
      )

      ModuleMirror.read_scope(normalized_slugs)
        .where(catalogue_active: true)
        .order(created_at: :desc)
        .pluck(:module_slug, :id, data_projection)
        .map { |slug, id, data| [slug, id, data].freeze }
        .freeze
    end
  end

  # This is the unfiltered counterpart used only by the LG directory.  It has
  # the same revision key/invalidation model as form projections, while
  # retaining the directory's legacy inclusion of inactive records.
  def cached_lg_directory_projection_rows(slugs)
    normalized_slugs = slugs.map(&:to_s).sort.freeze
    key = ["jj-lg-directory-projection-v1", normalized_slugs, location_catalogue_revision]

    CatalogueReadCache.fetch(location_catalogue_cache, key,
      version: location_catalogue_revision, current_version: -> { read_location_catalogue_revision },
      shared: shared_form_catalogue_cache) do
      quoted_keys = LOCATION_DATA_KEYS.map { |field| ActiveRecord::Base.connection.quote(field) }.join(", ")
      data_projection = Arel.sql(
        "(SELECT COALESCE(jsonb_object_agg(key, value), '{}'::jsonb) " \
        "FROM jsonb_each(#{jsonb_object_or_empty('data')}) WHERE key IN (#{quoted_keys}))"
      )

      ModuleMirror.read_scope(normalized_slugs)
        .order(created_at: :desc)
        .pluck(:module_slug, :id, data_projection)
        .map { |slug, id, data| [slug, id, data].freeze }
        .freeze
    end
  end

  def build_location_hierarchy_mappings
    preload_location_records!(LOCATION_MODULE_SLUGS)
    states = active_records_for_location("state-master").map do |record|
      location_row(record, state: first_present_data(record, "state_name"))
    end

    districts = active_records_for_location("district-master").map do |record|
      location_row(record,
        state: first_present_data(record, "state_name", "state", "state_code"),
        district: first_present_data(record, "district_name"))
    end

    blocks = active_records_for_location("block-master").map do |record|
      location_row(record,
        state: first_present_data(record, "state_name", "state", "state_code"),
        district: first_present_data(record, "district_name", "district", "district_code"),
        block: first_present_data(record, "block_name"))
    end

    gram_panchayats = active_records_for_location("gram-panchayat-master").map do |record|
      location_row(record,
        state: first_present_data(record, "state_name", "state", "state_code"),
        district: first_present_data(record, "district_name", "district", "district_code"),
        block: first_present_data(record, "block_name", "cd_block_name", "block", "block_code"),
        gram_panchayat: gram_panchayat_name_from_record(record))
    end

    villages = active_records_for_location("village-master").map do |record|
      location_row(record,
        state: first_present_data(record, "state_name", "state", "state_code"),
        district: first_present_data(record, "district_name", "district", "district_code"),
        block: first_present_data(record, "block_name", "cd_block_name", "block", "block_code"),
        gram_panchayat: gram_panchayat_name_from_record(record),
        village: first_present_data(record, "village_name", "village", "name"))
    end

    lg_directory_rows = active_records_for_location("lg-directory-list").map do |record|
      location_row(record,
        state: first_present_data(record, "state", "state_name"),
        district: first_present_data(record, "district", "district_name"),
        block: first_present_data(record, "block", "cd_block_name"),
        gram_panchayat: gram_panchayat_name_from_record(record),
        village: first_present_data(record, "village", "village_name"))
    end

    states + districts + blocks + gram_panchayats + villages + lg_directory_rows
  end

  # Batch the same ordered datasets; keep Ruby filtering so legacy whitespace,
  # flags and JSON types retain the existing behavior.
  def preload_location_records!(slugs)
    @active_records_for_location ||= {}
    missing = slugs.reject { |slug| @active_records_for_location.key?(slug) }
    return if missing.empty?

    missing.each { |slug| @active_records_for_location[slug] = [] }
    cached_location_projection_rows(missing).each do |slug, id, data|
      record = LocationRecord.new(id, data.deep_dup)
      @active_records_for_location[slug] << record
    end
  end

  def active_records_for_location(module_slug)
    @active_records_for_location ||= {}
    @active_records_for_location[module_slug] ||= ModuleMirror.read_scope(module_slug)
      .where(catalogue_active: true)
      .order(created_at: :desc)
      .pluck(:id, :data)
      .map { |id, data| LocationRecord.new(id, data) }
      .select { |record| active_module_record?(record) }
  end

  def location_row(record, values)
    row = { id: record.id.to_s }
    data = record.data
    # Keep imported names and codes available when a parent select stores either.
    LOCATION_ALIAS_KEYS.each do |key, attribute|
      value = data[key]
      row[attribute] = value.to_s.strip if value.present?
    end
    values.each { |key, value| row[key] = value.to_s.strip if value.present? }
    row
  end

  def gram_panchayat_name_from_record(record)
    first_non_code_data(record, *GRAM_PANCHAYAT_NAME_KEYS)
  end

  def first_non_code_data(record, *keys)
    data = record.data
    first_value = nil
    keys.each do |key|
      value = data[key].to_s.strip
      next if value.blank?

      first_value ||= value
      return value unless code_like_location_value?(value)
    end
    first_value
  end

  def code_like_location_value?(value)
    value.to_s.strip.match?(/\A[\d\s.\/-]+\z/)
  end

  def static_field_options(field)
    return vrp_name_options if field == "VRP Name"
    return sidebar_submodule_names if field == "Sub Module Name"
    return Date::MONTHNAMES.compact if field == "Month Name"
    return financial_year_options if field == "Financial Year"

    STATIC_FIELD_OPTIONS.fetch(field, []).map(&:dup)
  end

  # Building every dropdown (including eight financial years) for each field
  # repeatedly allocated the entire table while rendering ordinary inputs.
  # Copy only the selected options so callers still receive mutable values.
  STATIC_FIELD_OPTIONS = {
      "Approval Level" => ["First Approval", "Second Approval", "Third Approval"],
      "Priority" => ["High", "Medium", "Low"],
      "Payment Status" => ["Pending", "Paid", "Rejected"],
      "Completion Status" => ["Pending", "Completed", "Overdue"],
      "Gender" => ["Male", "Female", "Other"],
      "User Type" => ["Admin", "User"],
      "Can View" => ["Yes", "No"],
      "Can Create" => ["Yes", "No"],
      "Can Edit" => ["Yes", "No"],
      "Can Delete" => ["Yes", "No"],
      "Select Mandatory" => ["Yes", "No"],
      "Main Activity Type" => ["Training", "Other", "Other with Farmer"],
      "Training Method" => ["General Training/Meeting", "Input Demo INM", "Input Demo PM", "FFS"],
      "Achievement Fill" => ["Auto Fill", "Self"],
      "Office Level" => ["State", "District", "Block", "Gram Panchayat", "Village"],
      "Parent Office Type" => ["Parent Office", "Sub Parent Office"],
      "Module Name" => ["Jeevika Jankar Registration", "Jeevika Jankar Bill", "Training Form Edit"],
    }.transform_values { |options| options.map(&:freeze).freeze }.freeze

  def financial_year_options
    current_year = Date.current.year

    ((current_year - 2)..(current_year + 5)).map do |year|
      "#{year}-#{year + 1}"
    end
  end

  def field_sources
    @field_sources ||= {
      "State" => { module: "state-master", field: "state_name" },
      "District" => { module: "district-master", field: "district_name" },
      "Block" => { module: "block-master", field: "block_name" },
      "ICS / Block" => { module: "block-master", field: "block_name" },
      "Gram Panchayat" => { module: "gram-panchayat-master", field: "gram_panchayat_name" },
      "Gram Name" => { module: "gram-panchayat-master", field: "gram_panchayat_name" },
      "Village" => { module: "village-master", field: "village_name" },
      "VRP Type" => { module: "add-vrp-type", field: "vrp_type_name" },
      "Select VRP Type" => { module: "add-vrp-type", field: "vrp_type_name" },
      "Jeevika Jankar Type" => { module: "add-vrp-type", field: "jeevika_jankar_type_name" },
      "Jeevika Jankar Type Name" => { module: "add-vrp-type", field: "jeevika_jankar_type_name" },
      "Activity Group" => { module: "add-activity-group", field: "activity_group_name" },
      "Main Activity" => { module: "add-activity-group", field: "main_activity_name" },
      "Select Main Activity" => { module: "add-activity-group", field: "main_activity_name" },
      "VRP Activity" => { module: "add-vrp-activity", field: "activity_name" },
      "Sub Activity" => { module: "add-vrp-activity", field: "sub_activity_name" },
      "Stakeholder" => { module: "stakeholder-master", field: "stakeholder_name_in_english" },
      "Stakeholder Name" => { module: "stakeholder-master", field: "stakeholder_name_in_english" },
      "Stakeholder Category" => { module: "stakeholder-master", field: "stakeholder_name_in_english" },
      "Stakeholder Role" => { module: "stakeholder-role", field: "stakeholder_role" },
      "Parent Office" => { module: "parent-office-add", field: "parent_office_name" },
      "Parent Category" => { module: "parent-office-add", field: "parent_office_name" },
      "Office Category" => { module: "office-category-add", field: "office_name" },
      "Office Name" => { module: "office-category-add", field: "office_name" },
      "Office" => { module: "office-category-add", field: "office_name" },
      "Sub Office Name" => { module: "office-mapping-add", field: "sub_office_name" },
      "Approver (Approved By)" => { module: "new-user", field: "approver_name_with_role" },
      "Level 1 User" => { module: "new-user", field: "approver_name_with_role" },
      "Level 2 User" => { module: "new-user", field: "approver_name_with_role" },
      "Level 3 User" => { module: "new-user", field: "approver_name_with_role" },
      "Select Financial Year" => { module: "month-master", field: "financial_year" },
      "Select Bill Month" => { module: "month-master", field: "month_name" },
      "Month" => { module: "month-master", field: "month_name" },
      "ICS" => { module: "ics-master", field: "ics_name" },
      "Select ICS" => { module: "ics-master", field: "ics_name" },
      "Activity" => { module: "add-vrp-activity", field: "activity_name" },
      "Select Activity" => { module: "add-vrp-activity", field: "activity_name" },
      "Sub Activity Name" => { module: "add-vrp-activity", field: "sub_activity_name" },
      "Trainee Department" => { module: "office-category-add", field: "office_name" },
      "Department" => { module: "office-category-add", field: "office_name" },
      "Training Topic" => { module: "add-activity-group", field: "main_activity_name" },
      "Training Subject" => { module: "add-vrp-activity", field: "sub_activity_name" },
      "Task Indicator" => { module: "task-indicator-master", field: "task_indicator_name" },
      "Select Task Indicator" => { module: "task-indicator-master", field: "task_indicator_name" },
      "Bank Name" => { module: "bank-master", field: "bank_name" },
      "Role" => { module: "role-name", field: "role_name" },
      "Role Name" => { module: "role-name", field: "role_name" },
      "User Management Role" => { module: "user-management-role", field: "user_management_role" },
      "Person Type" => { module: "person-type", field: "person_type" },
      "Project Name" => { module: "project-master", field: "project_name" },
      "Crop Season" => { module: "crop-season-master", field: "crop_season_name" },
      "Crop Type" => { module: "crop-type-master", field: "crop_type_name" },
      "Seed Crop" => { module: "seed-crop-master", field: "seed_crop_name" },
      "Seed Variety" => { module: "seed-variety-master", field: "seed_variety_name" }
    }
  end

  def office_category_mappings
    @office_category_mappings_read ||= build_office_category_mappings
    @office_category_mappings_read.deep_dup
  end

  def build_office_category_mappings
    return [] unless model_ready?(:ModuleEntry)

    active_module_records_scope_for_all_modules
      .where(module_slug: ["office-category-add", "office-mapping-add"])
      .order(created_at: :desc)
      .map do |record|
        office_category = first_present_data(record, "office_category", "category_name")
        office_name = first_present_data(record, "office_name", "office")
        if record.module_slug == "office-category-add"
          office_category = office_name if office_category.blank?
          office_name = ""
        elsif record.module_slug == "office-mapping-add"
          office_category = office_name if office_category.blank?
          office_name = first_present_data(record, "sub_office_name", "office_mapping", "office").to_s.strip
        end

        {
          stakeholder: first_present_data(record, "stakeholder_category", "stakeholder_name", "stakeholder").to_s.strip,
          parent_office: first_present_data(record, "parent_category", "parent_office", "parent_office_name").to_s.strip,
          office_category: office_category.to_s.strip,
          office_name: office_name.to_s.strip,
          office: office_name.presence || office_category.to_s.strip,
          office_level: first_present_data(record, "office_level").to_s.strip
        }
      end
      .reject { |mapping| mapping[:office_category].blank? && mapping[:office_name].blank? }
      .uniq
  end

  def parent_office_mappings
    @parent_office_mappings_read ||= build_parent_office_mappings
    @parent_office_mappings_read.deep_dup
  end

  def build_parent_office_mappings
    return [] unless model_ready?(:ModuleEntry)

    active_module_records_scope("parent-office-add")
      .order(created_at: :desc)
      .filter_map do |record|
        name = first_present_data(record, "parent_office_name", "parent_category").to_s.strip
        next if name.blank?

        parent_office = first_present_data(record, "parent_office").to_s.strip
        parent_office_type = first_present_data(record, "parent_office_type").to_s.strip
        parent_office_type = parent_office.present? ? "Sub Parent Office" : "Parent Office" if parent_office_type.blank?

        {
          stakeholder: first_present_data(record, "stakeholder_category", "stakeholder_name", "stakeholder").to_s.strip,
          parent_office_name: name,
          parent_office_type: parent_office_type,
          parent_office: parent_office,
          office_level: first_present_data(record, "office_level").to_s.strip
        }
      end
      .uniq
  end

  def parent_office_parent_options
    parent_office_mappings
      .filter_map { |mapping| mapping[:parent_office_name].presence }
      .uniq
  end

  def vrp_name_options
    return [] unless model_ready?(:Vrp)

    @vrp_name_options ||= Vrp.order(:name, :id).pluck(:name, :mobile_no)
      .filter_map { |name, mobile| [name.presence, mobile.presence].compact.join(" - ").presence }.uniq
  end

  def vrp_approval_label(vrp)
    [vrp.name.presence, vrp.mobile_no.presence].compact.join(" - ").presence
  end

  def dashboard_vrp_name_matches?(expected, vrp)
    return true if expected.blank?

    [vrp_approval_label(vrp), vrp.name].compact.any? { |label| dashboard_value_matches?(expected, label) }
  end

  def approval_record_priority(record)
    [(record.data["user_name"].present? || record.data["vrp_name"].present?) ? 1 : 0, record.id]
  end

  def approval_user_options
    approval_user_mappings.map { |mapping| mapping.slice(:value, :label) }.uniq
  end

  def approval_user_mappings
    @approval_user_mappings ||= begin
      mappings = []

      if model_ready?(:ModuleEntry)
        mappings.concat(
          active_module_records_scope("new-user")
            .order(created_at: :desc)
            .filter_map { |record| approval_user_mapping_from_data(record.data) }
        )
      end

      if model_ready?(:User)
        mappings.concat(
          User.order(:user_name, :id).filter_map { |user| approval_user_mapping_from_user(user) }
        )
      end

      mappings.uniq { |mapping| [mapping[:value], mapping[:label], mapping[:office_category], mapping[:office_name]] }
    end
  end

  def approval_user_mapping_from_data(data)
    username = data["user_name"].to_s.strip
    return if username.blank?

    role = data["role"].presence || data["role_name"].presence
    {
      value: username,
      label: approval_user_label(username, role),
      stakeholder: data["stakeholder"].presence || data["stakeholder_name"].presence || data["stakeholder_category"].to_s.strip,
      office_category: data["office_category"].presence || data["office_name"].to_s.strip,
      office_name: data["sub_office_name"].presence || data["office"].to_s.strip,
      office: data["sub_office_name"].presence || data["office"].to_s.strip
    }
  end

  def approval_user_mapping_from_user(user)
    username = user.user_name.to_s.strip
    return if username.blank?

    role = (user.respond_to?(:role) ? user.role : nil).presence ||
      (user.respond_to?(:role_name) ? user.role_name : nil).presence
    office_category = (user.respond_to?(:office_category) ? user.office_category : nil).presence ||
      (user.respond_to?(:office_name) ? user.office_name.to_s.strip : "")
    office_name = user.respond_to?(:sub_office_name) ? user.sub_office_name.presence : nil
    office_name ||= user.respond_to?(:office) ? user.office.to_s.strip : ""
    {
      value: username,
      label: approval_user_label(username, role),
      stakeholder: user.respond_to?(:stakeholder) ? user.stakeholder.to_s.strip : "",
      office_category: office_category,
      office_name: office_name,
      office: office_name
    }
  end

  def approval_user_label(username, role)
    role.present? ? "#{username}(#{role})" : username
  end

  def approval_user_display_label(value)
    @approval_user_display_directory ||= ApprovalUserDisplayDirectory.new
    @approval_user_display_directory.label(value)
  end

  def approval_level_display_label(value)
    text = value.to_s.strip
    return text if text.blank?

    sequence = approval_level_sequence_from_text(text)
    sequence ? approval_level_label_for_sequence(sequence) : text
  end

  def approval_level_label_for_sequence(sequence)
    ordinal = {
      1 => "First",
      2 => "Second",
      3 => "Third",
      4 => "Fourth",
      5 => "Fifth",
      6 => "Sixth",
      7 => "Seventh",
      8 => "Eighth",
      9 => "Ninth",
      10 => "Tenth"
    }[sequence.to_i]

    ordinal ? "#{ordinal} Approval" : "Approval #{sequence.to_i}"
  end

  def sidebar_module_names
    ApplicationHelper::SIDEBAR_SECTIONS.map { |section| section[:title] }
  end

  def sidebar_submodule_names
    ApplicationHelper::SIDEBAR_SECTIONS.flat_map { |section| section[:links].map(&:first) }
  end

  def generic_field_options(field)
    @generic_field_options_cache ||= {}
    cache_key = [(@slug || current_slug).to_s, field.to_s]
    return @generic_field_options_cache[cache_key] if @generic_field_options_cache.key?(cache_key)

    key = field.parameterize(separator: "_")
    candidate_keys = [
      key,
      "#{key}_name",
      "#{key}_title",
      "#{key}_code",
      key.delete_prefix("select_"),
      "#{key.delete_prefix('select_')}_name"
    ].uniq

    scope = ModuleMirror.projection_scope(active_only: true)
      .where.not(module_slug: @slug || current_slug)
    @generic_field_options_cache[cache_key] = projected_module_field_values(scope, candidate_keys)
  end

  def values_from_module(module_slug, field_key)
    return approver_options if module_slug == "new-user" && field_key == "approver_name_with_role"

    @values_from_module_cache ||= {}
    cache_key = [module_slug.to_s, field_key.to_s]
    return @values_from_module_cache[cache_key] if @values_from_module_cache.key?(cache_key)

    if module_slug == "gram-panchayat-master" && field_key == "gram_panchayat_name"
      scope = active_module_records_scope(module_slug)
      return @values_from_module_cache[cache_key] = ModuleFieldOptionsCache.fetch(scope, ["gram-label-v1", *GRAM_PANCHAYAT_NAME_KEYS], version: module_field_options_revision(scope)) do
        keys = GRAM_PANCHAYAT_NAME_KEYS.map { |key| ModuleEntry.connection.quote(key) }
        scope.order(created_at: :desc)
          .pluck(Arel.sql("json_build_array(#{keys.map { |key| "data::jsonb -> #{key}" }.join(', ')})"))
          .filter_map do |values|
            gram_panchayat_name_from_record(LocationRecord.new(nil, GRAM_PANCHAYAT_NAME_KEYS.zip(values).to_h))
          end.uniq
      end
    end

    field_keys = [field_key]
    field_keys << "role_name" if module_slug == "role-management" && field_key == "role"
    field_keys << "activity_group_name" if module_slug == "add-activity-group" && field_key == "main_activity_name"
    field_keys << "vrp_activity_name" if module_slug == "add-vrp-activity" && field_key == "activity_name"
    field_keys.concat(["activity_name", "vrp_activity_name"]) if module_slug == "add-vrp-activity" && field_key == "sub_activity_name"
    field_keys << "category_name" if module_slug == "office-category-add" && field_key == "office_name"
    field_keys << "vrp_type_name" if module_slug == "add-vrp-type" && field_key == "jeevika_jankar_type_name"
    field_keys << "jeevika_jankar_type_name" if module_slug == "add-vrp-type" && field_key == "vrp_type_name"

    @values_from_module_cache[cache_key] = projected_module_field_values(active_module_records_scope(module_slug), field_keys)
  end

  def projected_module_field_values(scope, field_keys)
    connection = ModuleEntry.connection
    quoted_keys = field_keys.map { |key| connection.quote(key.to_s) }
    # Keep JSON types, record order, key order and Ruby presence/uniq semantics.
    # Do not instantiate records (including their unrelated uploads/large arrays)
    # merely to read a handful of dropdown values.
    ModuleFieldOptionsCache.fetch(scope, field_keys, version: module_field_options_revision(scope)) do
      scope.where("data::jsonb ?| ARRAY[#{quoted_keys.join(', ')}]::text[]")
        .order(created_at: :desc)
        .pluck(Arel.sql("json_build_array(#{quoted_keys.map { |key| "data::jsonb -> #{key}" }.join(', ')})"))
        .flat_map { |values| values.filter_map(&:presence) }
        .uniq
    end
  end

  def module_field_options_revision(scope)
    @module_field_options_revisions ||= {}
    key = ModuleFieldOptionsCache.revision_scope(scope).to_sql
    @module_field_options_revisions[key] ||= ModuleFieldOptionsCache.revision(scope)
  end

  def approver_options
    @approver_options ||= build_approver_options
  end

  def build_approver_options
    user_options = []
    if model_ready?(:User)
      # Dropdown labels use only these four fields.  Do not materialize user
      # uploads or profile columns on forms that merely need an approver label.
      user_options = User.select(:first_name, :last_name, :user_name, :role)
        .order(created_at: :desc).filter_map do |user|
        full_name = user.full_name.presence || user.user_name.presence
        next if full_name.blank?

        user.role.present? ? "#{full_name} (#{user.role})" : full_name
      end
    end

    return user_options.uniq if user_options.any?
    return [] unless model_ready?(:ModuleEntry)

    active_module_records_scope("new-user")
      .order(created_at: :desc)
      .filter_map do |record|
        full_name = [record.data["first_name"], record.data["last_name"]].compact_blank.join(" ").presence ||
          record.data["user_name"].presence
        role = record.data["role"].presence
        next if full_name.blank?

        role.present? ? "#{full_name} (#{role})" : full_name
      end
      .uniq
  end

  def active_module_record?(record)
    data = record.data
    return false if truthy_module_flag?(data["deleted"]) ||
      truthy_module_flag?(data["is_deleted"]) ||
      truthy_module_flag?(data["discarded"])

    status = data["status"].to_s.strip
    return true if status.blank?

    status.casecmp("Active").zero?
  end

  def truthy_module_flag?(value)
    return false if value.nil? || value == false

    case value.to_s.strip.downcase
    when "1", "true", "yes", "deleted" then true
    else false
    end
  end

  def sync_vrp_master_record(record)
    case record.module_slug
    when "bank-master"
      sync_bank_master(record)
    when "add-vrp-type"
      sync_vrp_type(record)
    end
  end

  def sync_asa360_master(record)
    return unless record.module_slug == "office-category-add"
    return unless Asa360Master.table_exists?

    o_type = record.data["parent_category"].to_s.strip
    o_name = record.data["office_name"].to_s.strip
    return if o_type.blank? || o_name.blank?

    entry = Asa360Master.find_or_initialize_by(o_id: record.id)
    entry.o_type = o_type
    entry.o_name = o_name
    entry.save!
  rescue ActiveRecord::ActiveRecordError
    nil
  end

  def sync_bank_master(record)
    klass = "VrpBankMaster".safe_constantize
    return unless klass&.table_exists?

    name = record.data["bank_name"].to_s.strip
    return if name.blank?

    bank = klass.find_or_initialize_by(name: name)
    bank.is_active = record.data["status"].to_s != "Inactive" if bank.respond_to?(:is_active=)
    bank.is_deleted = false if bank.respond_to?(:is_deleted=)
    bank.save(validate: false)
  end

  def sync_vrp_type(record)
    klass = "VrpType".safe_constantize
    return unless klass&.table_exists?

    type_name = (record.data["position_type_name"].presence || record.data["jeevika_jankar_type_name"].presence || record.data["vrp_type_name"]).to_s.strip
    return if type_name.blank?

    vrp_type = klass.find_or_initialize_by(type_name: type_name)
    vrp_type.is_active = record.data["status"].to_s != "Inactive" if vrp_type.respond_to?(:is_active=)
    vrp_type.is_deleted = false if vrp_type.respond_to?(:is_deleted=)
    vrp_type.save(validate: false)
  end

  def model_ready?(name)
    @model_ready_cache ||= {}
    key = name.to_s
    return @model_ready_cache[key] if @model_ready_cache.key?(key)

    klass = name.to_s.safe_constantize
    @model_ready_cache[key] = klass.present? && (!klass.respond_to?(:table_exists?) || klass.table_exists?)
  end

  def dashboard_vrp_previous_status(vrp)
    history = vrp_approval_history_for(vrp).sort_by(&:created_at)
    return "-" if history.blank?

    if history.size >= 2
      history[-2].data["status"].presence || "-"
    else
      "Submitted"
    end
  end

  def dashboard_vrp_status_label(vrp)
    return "Rejected" if vrp.status.to_i == 99 || vrp_approval_rejected?(vrp)
    return "Final Approved" if vrp.status.to_i == 55 || vrp_approval_complete?(vrp)

    if vrp_approval_sent?(vrp)
      step = dashboard_current_approval_step_for_visibility(vrp)
      approver = approval_user_display_label(step&.data&.[]("approver_approved_by").presence || "Approver")
      "Pending at #{approver}"
    else
      "Submitted"
    end
  end
  def preload_scoped_jeevika_bill_totals(records)
    @jeevika_bill_process_totals ||= {}
    candidates = Array(records).select do |record|
      id = record.data["select_vrp"].to_s
      month = record.data["bill_month"]
      id.match?(/\A\d+\z/) && month.present? && !@jeevika_bill_process_totals.key?([id, normalize_dashboard_text(month)])
    end
    return if candidates.empty? || !model_ready?(:TargetMapping)

    previous_batch = @jeevika_bill_target_read_batch
    previous_reads = @jeevika_bill_calculation_reads
    begin
      @jeevika_bill_calculation_reads = {}
      @jeevika_bill_target_read_batch = BillTargetReadBatch.new(
        owner_ids: candidates.map { |record| record.data["select_vrp"] },
        months: candidates.map { |record| record.data["bill_month"] }, month_number: method(:month_number_value))
      preload_target_vrps!(@jeevika_bill_target_read_batch.records)
      @training_record_target_mapping_cache ||= {}
      @jeevika_bill_target_read_batch.records.each do |target|
        key = target.id.to_s
        @training_record_target_mapping_cache[key] = target unless @training_record_target_mapping_cache.key?(key)
      end
      candidates.each { |record| jeevika_jankar_bill_process_totals(record) }
    ensure
      @jeevika_bill_target_read_batch = previous_batch
      @jeevika_bill_calculation_reads = previous_reads
    end
  end

  BILL_LIST_TOTALS_CACHE = ActiveSupport::Cache::MemoryStore.new(size: 32.megabytes)
  BILL_TOTAL_DEPENDENCIES = %w[afls target_mappings vrps users].freeze

  def preload_jeevika_bill_process_totals(records)
    # Preserve the existing per-viewer calculator. Only a real, unrestricted
    # admin list can reuse a prior snapshot; scoped logins retain their path.
    unless records.present? && request && admin_dashboard_user? && !vrp_login_user? && !module_mapped_vrp_scope_active?
      return populate_jeevika_bill_process_totals(records)
    end
    version = ModuleRecordReadVersion.read(dependencies: BILL_TOTAL_DEPENDENCIES)
    return populate_jeevika_bill_process_totals(records) unless version

    pairs = Array(records).filter_map do |record|
      owner = record.data["select_vrp"].to_s
      month = record.data["bill_month"]
      [owner, normalize_dashboard_text(month)] if owner.match?(/\A\d+\z/) && month.present?
    end.uniq.sort
    context = [current_app_user, params.to_unsafe_h, Date.current.to_s, pairs]
    key = ["dedicated-bill-totals-v1", ModuleEntry.connection_pool.db_config.database,
      Digest::SHA256.hexdigest(context.to_json), version]
    totals = CatalogueReadCache.fetch(BILL_LIST_TOTALS_CACHE, key, version: version,
      expires_in: 2.minutes,
      current_version: -> { ModuleRecordReadVersion.read(dependencies: BILL_TOTAL_DEPENDENCIES) }) do
      populate_jeevika_bill_process_totals(records)
      pairs.to_h { |pair| [pair, @jeevika_bill_process_totals&.[](pair)] }.deep_dup
    end
    @jeevika_bill_process_totals ||= {}
    @jeevika_bill_process_totals.merge!(totals.deep_dup)
  end

  def populate_jeevika_bill_process_totals(records)
    return if records.blank?
    # Retain each scoped viewer's original per-owner calculation and fallbacks,
    # while reading the required target rows/owners once for this batch.
    return preload_scoped_jeevika_bill_totals(records) if vrp_login_user? || module_mapped_vrp_scope_active?

    @jeevika_bill_process_totals ||= {}
    numeric_bills = Array(records).select do |bill|
      bill.data["select_vrp"].to_s.match?(/\A\d+\z/) && bill.data["bill_month"].present?
    end
    numeric_bills.group_by { |bill| normalize_dashboard_text(bill.data["bill_month"]) }.each do |month_key, bills|
      bills = bills.reject { |bill| @jeevika_bill_process_totals.key?([bill.data["select_vrp"].to_s, month_key]) }
      next if bills.empty?

      previous_summary = @jeevika_jankar_target_summary
      begin
        remove_instance_variable(:@approved_other_target_completed_farmer_ids_by_target) if instance_variable_defined?(:@approved_other_target_completed_farmer_ids_by_target)
        ids = bills.map { |bill| bill.data["select_vrp"].to_s }.uniq
        jeevika_jankar_bill_rows(vrp_id: ids.join(","), month_name: bills.first.data["bill_month"], totals_only: true)
        canonical_summaries = @jeevika_jankar_target_summary || {}
        missing_bills = bills.reject { |bill| canonical_summaries.dig(bill.data["select_vrp"].to_s, month_key) }
        fallback_summaries = {}
        # If every owner is missing, the first calculator call already ran
        # its month-alias fallback for that entire set.
        if missing_bills.any? && missing_bills.size < bills.size
          missing_ids = missing_bills.map { |bill| bill.data["select_vrp"].to_s }.uniq
          # These owners have no canonical-month targets. Keep the original
          # numeric/abbreviated-month fallback, once for the missing owner set.
          jeevika_jankar_bill_rows(vrp_id: missing_ids.join(","), month_name: bills.first.data["bill_month"], totals_only: true)
          fallback_summaries = @jeevika_jankar_target_summary || {}
        end
        bills.each do |bill|
          id = bill.data["select_vrp"].to_s
          summary = canonical_summaries.dig(id, month_key) || fallback_summaries.dig(id, month_key)
          # Numeric month aliases retain their own summary keys in the original
          # calculator. Cache nil as well: the displayed saved-item fallback is
          # still applied by total_target/achievement without another DB scan.
          @jeevika_bill_process_totals[[id, month_key]] = summary
        end
      ensure
        @jeevika_jankar_target_summary = previous_summary
        remove_instance_variable(:@approved_other_target_completed_farmer_ids_by_target) if instance_variable_defined?(:@approved_other_target_completed_farmer_ids_by_target)
      end
    end
  end

  def jeevika_jankar_bill_process_totals(record)
    vrp_id = record.data["select_vrp"].to_s
    month = record.data["bill_month"].to_s
    return if vrp_id.blank? || month.blank?

    @jeevika_bill_process_totals ||= {}
    key = [vrp_id, normalize_dashboard_text(month)]
    return @jeevika_bill_process_totals[key] if @jeevika_bill_process_totals.key?(key)

    previous_summary = @jeevika_jankar_target_summary
    begin
      jeevika_jankar_bill_rows(vrp_id: vrp_id, month_name: month, totals_only: true)
      ids = jeevika_jankar_bill_selected_vrp_ids(vrp_id)
      @jeevika_bill_process_totals[key] = @jeevika_jankar_target_summary&.dig(ids.first, key.last)
    ensure
      @jeevika_jankar_target_summary = previous_summary
    end
  end


end
