require "test_helper"

class BillProcessDeadlinePageTest < ActionDispatch::IntegrationTest
  def sign_in(user_type)
    user = User.create!(user_name: "deadline_#{user_type}", password: "secret", first_name: "Deadline", user_type: user_type, status: "Active")
    post login_path, params: { login: user.user_name, password: "secret" }
  end

  test "an admin sees the current day and saves a new one" do
    sign_in("admin")
    get module_path("bill-process-deadline")
    assert_response :ok
    assert_select "input[name='module_record[deadline_day]'][value='3']"

    post records_module_path("bill-process-deadline"), params: { module_record: { deadline_day: "5" } }
    assert_redirected_to module_path("bill-process-deadline")
    assert_equal "5", AppSetting.value_for("bill_process_deadline_day")

    post records_module_path("bill-process-deadline"), params: { module_record: { deadline_day: "31" } }
    assert_response :unprocessable_entity
    assert_equal "5", AppSetting.value_for("bill_process_deadline_day")
  end

  test "a user without the menu cannot open or change it" do
    sign_in("user")
    get module_path("bill-process-deadline")
    assert_redirected_to dashboard_path
    post records_module_path("bill-process-deadline"), params: { module_record: { deadline_day: "9" } }
    assert_redirected_to dashboard_path
    assert_nil AppSetting.value_for("bill_process_deadline_day")
  end
end
