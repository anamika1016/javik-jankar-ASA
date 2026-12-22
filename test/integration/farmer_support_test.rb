require "test_helper"

class FarmerSupportTest < ActionDispatch::IntegrationTest
  setup do
    @farmer = FarmerAppLogin.create!(full_name: "Farmer One", state_id: "1", state_name: "MP")
    @other = FarmerAppLogin.create!(full_name: "Farmer Two", state_id: "8", state_name: "Odisha")
    @headers = { "Authorization" => "Bearer #{FarmerApiToken.encode(@farmer)}" }
  end

  test "support requires a farmer login" do
    get "/api/v1/farmer/faqs"
    assert_response :unauthorized
    post "/api/v1/farmer/chatrooms", params: { subject: "Help", body: "Question" }
    assert_response :unauthorized
  end

  test "web support screens require a staff session" do
    get farmer_faqs_path
    assert_redirected_to login_path
    get farmer_chatrooms_path
    assert_redirected_to login_path
  end

  test "staff can publish deactivate and delete FAQs" do
    admin = User.create!(user_name: "faq_admin", password: "secret", first_name: "Support", user_type: "admin", status: "Active")
    post login_path, params: { login: admin.user_name, password: "secret" }
    post farmer_faqs_path, params: { farmer_faq: { title: "How to ask a question?", answer: "Open Chatroom.", state_id: "all" } }
    assert_redirected_to farmer_faqs_path
    faq = FarmerFaq.order(:id).last
    assert_nil faq.state_id
    get farmer_faqs_path
    assert_response :ok
    assert_select "h3", text: "How to ask a question?"
    patch toggle_status_farmer_faq_path(faq)
    assert_equal "Inactive", faq.reload.status
    delete farmer_faq_path(faq)
    assert_not FarmerFaq.exists?(faq.id)
    assert_no_difference "FarmerFaq.count" do
      post farmer_faqs_path, params: { farmer_faq: { title: "No answer", answer: " ", state_id: "all" } }
      assert_response :unprocessable_entity
    end
  end

  test "FAQ includes published active own-state and all-state answers only" do
    FarmerFaq.create!(title: "Own state", answer: "Answer", state_id: "1", state_name: "MP")
    FarmerFaq.create!(title: "All", answer: "Answer")
    FarmerFaq.create!(title: "Other state", answer: "Hidden", state_id: "8", state_name: "Odisha")
    FarmerFaq.create!(title: "Inactive", answer: "Hidden", status: "Inactive")
    FarmerFaq.create!(title: "Future", answer: "Hidden", published_at: 1.day.from_now)
    get "/api/v1/farmer/faqs", params: { state_id: "8" }, headers: @headers
    assert_response :ok
    assert_equal ["All", "Own state"], response.parsed_body["faqs"].map { |faq| faq["question"] }
  end

  test "new query and initial message save together and ignore spoofed identity" do
    post "/api/v1/farmer/chatrooms", params: { subject: "Seed query", body: "When to sow?", state_id: "8", farmer_app_login_id: @other.id }, headers: @headers
    assert_response :created
    room = FarmerChatroom.find(response.parsed_body.dig("chatroom", "id"))
    assert_equal @farmer.id, room.farmer_app_login_id
    assert_equal "1", room.state_id
    assert_equal "farmer", room.messages.first.sender_type
    assert_equal "When to sow?", room.messages.first.body
    assert_no_difference "FarmerChatroom.count" do
      post "/api/v1/farmer/chatrooms", params: { subject: "Empty query", body: " " }, headers: @headers
      assert_response :unprocessable_entity
    end
  end

  test "farmer cannot read or reply to another farmer query" do
    room = FarmerChatroom.create!(farmer_app_login: @other, state_id: "8", subject: "Private")
    get "/api/v1/farmer/chatrooms/#{room.id}", headers: @headers
    assert_response :not_found
    assert_no_difference "FarmerChatMessage.count" do
      post "/api/v1/farmer/chatrooms/#{room.id}/messages", params: { body: "Intrusion" }, headers: @headers
      assert_response :not_found
    end
    get "/api/v1/farmer/chatrooms", headers: @headers
    assert_equal [], response.parsed_body["chatrooms"]
  end

  test "messages can be polled in order and closed threads reject messages" do
    room = FarmerChatroom.create!(farmer_app_login: @farmer, state_id: "1", subject: "Help")
    first = room.messages.create!(sender_type: "farmer", sender_name: "Farmer", body: "Question")
    reply = room.messages.create!(sender_type: "staff", sender_name: "Support", body: "Answer")
    get "/api/v1/farmer/chatrooms/#{room.id}", params: { after_id: first.id }, headers: @headers
    assert_response :ok
    assert_equal [reply.id], response.parsed_body["messages"].map { |message| message["id"] }
    room.update!(status: "Closed")
    assert_no_difference "FarmerChatMessage.count" do
      post "/api/v1/farmer/chatrooms/#{room.id}/messages", params: { body: "More" }, headers: @headers
      assert_response :unprocessable_entity
    end
  end

  test "missing farmer state does not block queries or accept a spoofed state" do
    @farmer.update!(state_id: nil)
    post "/api/v1/farmer/chatrooms", params: { subject: "Help", body: "Question", state_id: "8" }, headers: @headers, as: :json
    assert_response :created
    room = FarmerChatroom.find(response.parsed_body.dig("chatroom", "id"))
    assert_nil room.state_id
    assert_equal "Question", room.messages.first.body
    post "/api/v1/farmer/chatrooms/#{room.id}/messages", params: { body: "Follow up" }, headers: @headers, as: :json
    assert_response :created
    get "/api/v1/farmer/chatrooms/#{room.id}", headers: @headers
    assert_response :ok
    assert_equal ["Question", "Follow up"], response.parsed_body["messages"].map { |message| message["body"] }
  end

  test "staff can find and reply to queries without a farmer state" do
    @farmer.update!(state_id: nil, state_name: nil)
    post "/api/v1/farmer/chatrooms", params: { subject: "Unassigned query", body: "Help" }, headers: @headers, as: :json
    assert_response :created
    room_id = response.parsed_body.dig("chatroom", "id")
    FarmerChatroom.create!(farmer_app_login: @other, state_id: "8", subject: "Assigned query")
    admin = User.create!(user_name: "unassigned_support", password: "secret", user_type: "admin", status: "Active")
    post login_path, params: { login: admin.user_name, password: "secret" }
    get farmer_chatrooms_path, params: { state: "unassigned" }
    assert_response :ok
    assert_select "a", text: "Unassigned query"
    assert_select "a", text: "Assigned query", count: 0
    get farmer_chatroom_path(room_id)
    assert_response :ok
    assert_select "p", text: /State unavailable/
    post reply_farmer_chatroom_path(room_id), params: { body: "We can help" }
    assert_redirected_to farmer_chatroom_path(room_id)
    get "/api/v1/farmer/chatrooms/#{room_id}", headers: @headers
    assert_equal "We can help", response.parsed_body["messages"].last["body"]
  end

  test "staff can filter state queries reply and close a thread" do
    admin = User.create!(user_name: "support_admin", password: "secret", first_name: "Support", user_type: "admin", status: "Active")
    post login_path, params: { login: admin.user_name, password: "secret" }
    room = FarmerChatroom.create!(farmer_app_login: @farmer, state_id: "1", subject: "MP query")
    FarmerChatroom.create!(farmer_app_login: @other, state_id: "8", subject: "Odisha query")
    get farmer_chatrooms_path, params: { state: "1" }
    assert_response :ok
    assert_select "a", text: "MP query"
    assert_select "a", text: "Odisha query", count: 0
    post reply_farmer_chatroom_path(room), params: { body: "Staff answer" }
    assert_redirected_to farmer_chatroom_path(room)
    assert_equal "staff", room.messages.last.sender_type
    get farmer_chatroom_path(room)
    assert_response :ok
    assert_select "p", text: "Staff answer"
    patch farmer_chatroom_path(room), params: { status: "Closed" }
    assert_equal "Closed", room.reload.status
  end

  test "JSON app query staff reply close reopen and farmer followup work end to end" do
    post "/api/v1/farmer/chatrooms", params: { subject: "बीज की जानकारी", body: "बुवाई कब करें?" }, headers: @headers, as: :json
    assert_response :created
    room_id = response.parsed_body.dig("chatroom", "id")
    get "/api/v1/farmer/chatrooms", headers: @headers
    assert_equal [room_id], response.parsed_body["chatrooms"].map { |room| room["id"] }
    get "/api/v1/farmer/chatrooms/#{room_id}", headers: @headers
    assert_response :ok
    assert_equal "बुवाई कब करें?", response.parsed_body["messages"].first["body"]
    cursor = response.parsed_body["next_after_id"]

    admin = User.create!(user_name: "json_support", password: "secret", first_name: "Support", user_type: "admin", status: "Active")
    post login_path, params: { login: admin.user_name, password: "secret" }
    post reply_farmer_chatroom_path(room_id), params: { body: "कृपया फसल का नाम बताएं।" }
    assert_redirected_to farmer_chatroom_path(room_id)
    get "/api/v1/farmer/chatrooms/#{room_id}", params: { after_id: cursor }, headers: @headers
    assert_response :ok
    assert_equal ["staff"], response.parsed_body["messages"].map { |message| message["sender_type"] }
    assert_equal "कृपया फसल का नाम बताएं।", response.parsed_body["messages"].first["body"]
    cursor = response.parsed_body["next_after_id"]

    patch farmer_chatroom_path(room_id), params: { status: "Closed" }
    post "/api/v1/farmer/chatrooms/#{room_id}/messages", params: { body: "गेहूं" }, headers: @headers, as: :json
    assert_response :unprocessable_entity
    patch farmer_chatroom_path(room_id), params: { status: "Open" }
    post "/api/v1/farmer/chatrooms/#{room_id}/messages", params: { body: "गेहूं", sender_type: "staff", sender_name: "Admin" }, headers: @headers, as: :json
    assert_response :created
    assert_equal "farmer", response.parsed_body.dig("message", "sender_type")
    assert_equal @farmer.full_name, response.parsed_body.dig("message", "sender_name")
    get "/api/v1/farmer/chatrooms/#{room_id}", params: { after_id: cursor }, headers: @headers
    assert_equal ["गेहूं"], response.parsed_body["messages"].map { |message| message["body"] }
    get "/api/v1/farmer/chatrooms/#{room_id}", params: { after_id: response.parsed_body["next_after_id"] }, headers: @headers
    assert_equal [], response.parsed_body["messages"]
  end

  test "FAQ published through web is available to the app and deactivation hides it" do
    admin = User.create!(user_name: "faq_api_admin", password: "secret", first_name: "Support", user_type: "admin", status: "Active")
    post login_path, params: { login: admin.user_name, password: "secret" }
    post farmer_faqs_path, params: { farmer_faq: { title: "सवाल कैसे पूछें?", answer: "Chatroom खोलें।", state_id: "all" } }
    assert_redirected_to farmer_faqs_path
    faq = FarmerFaq.order(:id).last
    get "/api/v1/farmer/faqs", headers: @headers
    assert_response :ok
    assert_equal "सवाल कैसे पूछें?", response.parsed_body["faqs"].first["question"]
    assert_equal "Chatroom खोलें।", response.parsed_body["faqs"].first["answer"]
    patch toggle_status_farmer_faq_path(faq)
    get "/api/v1/farmer/faqs", headers: @headers
    assert_equal [], response.parsed_body["faqs"]
  end

  test "FAQ pagination returns remaining records without duplicates" do
    51.times do |index|
      FarmerFaq.create!(title: "FAQ #{index}", answer: "Answer")
    end
    { "/api/v1/farmer/faqs" => "faqs" }.each do |path, key|
      get path, headers: @headers
      assert_response :ok
      first_ids = response.parsed_body[key].map { |item| item["id"] }
      assert_equal 50, first_ids.size
      get path, params: { before_id: response.parsed_body["next_before_id"] }, headers: @headers
      assert_response :ok
      remaining_ids = response.parsed_body[key].map { |item| item["id"] }
      assert_equal 1, remaining_ids.size
      assert_empty first_ids & remaining_ids
    end
  end

  test "message pagination covers threads longer than one hundred messages" do
    room = FarmerChatroom.create!(farmer_app_login: @farmer, state_id: "1", subject: "Long thread")
    101.times { |index| room.messages.create!(sender_type: "farmer", sender_name: "Farmer", body: "Message #{index}") }
    get "/api/v1/farmer/chatrooms/#{room.id}", params: { after_id: 0 }, headers: @headers
    assert_response :ok
    first_ids = response.parsed_body["messages"].map { |message| message["id"] }
    assert_equal 100, first_ids.size
    assert_equal first_ids.sort, first_ids
    get "/api/v1/farmer/chatrooms/#{room.id}", params: { after_id: response.parsed_body["next_after_id"] }, headers: @headers
    assert_equal ["Message 100"], response.parsed_body["messages"].map { |message| message["body"] }
  end

  test "invalid expired and staff tokens cannot access farmer support" do
    admin = User.create!(user_name: "wrong_support_token", password: "secret", user_type: "admin", status: "Active")
    tokens = ["invalid", FarmerApiToken.encode(@farmer, expires_in: -1.minute), ApiAuthToken.encode(admin)]
    tokens.each do |token|
      get "/api/v1/farmer/faqs", headers: { "Authorization" => "Bearer #{token}" }
      assert_response :unauthorized
      get "/api/v1/farmer/chatrooms", headers: { "Authorization" => "Bearer #{token}" }
      assert_response :unauthorized
    end
  end

  test "oversized or blank JSON input never creates messages or queries" do
    [{ subject: " ", body: "Question" }, { subject: "x" * 301, body: "Question" }, { subject: "Help", body: "x" * 5001 }].each do |payload|
      assert_no_difference ["FarmerChatroom.count", "FarmerChatMessage.count"] do
        post "/api/v1/farmer/chatrooms", params: payload, headers: @headers, as: :json
        assert_response :unprocessable_entity
      end
    end
    room = FarmerChatroom.create!(farmer_app_login: @farmer, state_id: "1", subject: "Help")
    [" ", "x" * 5001].each do |body|
      assert_no_difference "FarmerChatMessage.count" do
        post "/api/v1/farmer/chatrooms/#{room.id}/messages", params: { body: body }, headers: @headers, as: :json
        assert_response :unprocessable_entity
      end
    end
  end

  test "farmer without state asks about all-state FAQ and staff replies from inbox" do
    @farmer.update!(state_id: nil, state_name: nil)
    faq = FarmerFaq.create!(title: "How to sow?", answer: "Prepare soil first.")
    get "/api/v1/farmer/faqs", headers: @headers
    assert_response :ok
    assert_equal [faq.id], response.parsed_body["faqs"].map { |item| item["id"] }
    post "/api/v1/farmer/faqs/#{faq.id}/questions", params: { body: "Please explain this FAQ" }, headers: @headers, as: :json
    assert_response :created
    room_id = response.parsed_body.dig("chatroom", "id")
    assert_equal "faq", response.parsed_body.dig("chatroom", "source_type")
    assert_equal faq.id, response.parsed_body.dig("chatroom", "source_id")
    assert_equal true, response.parsed_body.dig("chatroom", "reply_pending")
    assert_nil response.parsed_body.dig("chatroom", "state_id")
    admin = User.create!(user_name: "faq_inbox_admin", password: "secret", first_name: "Support", user_type: "admin", status: "Active")
    post login_path, params: { login: admin.user_name, password: "secret" }
    get farmer_faqs_path
    assert_select "a[href=?]", farmer_chatrooms_path(status: "pending"), text: /Open farmer questions/
    get farmer_chatrooms_path(status: "pending")
    assert_response :ok
    assert_select "a[href=?]", farmer_chatroom_path(room_id), text: /Open & Reply/
    assert_select ".support-badge", text: "1 pending"
    get farmer_chatroom_path(room_id)
    assert_select "textarea[name=body]"
    assert_select "div#farmer-support-messages", count: 1
    assert_select "turbo-frame#farmer-support-messages", count: 0
    post reply_farmer_chatroom_path(room_id), params: { body: "Here is your FAQ answer" }
    assert_redirected_to farmer_chatroom_path(room_id)
    assert_not FarmerChatroom.find(room_id).reply_pending?
    get messages_farmer_chatroom_path(room_id), headers: { "Turbo-Frame" => "farmer-support-messages" }
    assert_response :ok
    assert_select ".support-message.staff p", text: "Here is your FAQ answer"
    get "/api/v1/farmer/chatrooms/#{room_id}", headers: @headers
    assert_equal "Here is your FAQ answer", response.parsed_body["messages"].last["body"]
    post "/api/v1/farmer/chatrooms/#{room_id}/messages", params: { body: "One more question" }, headers: @headers, as: :json
    assert_response :created
    assert FarmerChatroom.find(room_id).reply_pending?
  end

  test "FAQ query rejects inaccessible state-specific or inactive content" do
    faq = FarmerFaq.create!(title: "Other state FAQ", answer: "Hidden", state_id: "8", state_name: "Odisha")
    assert_no_difference "FarmerChatroom.count" do
      post "/api/v1/farmer/faqs/#{faq.id}/questions", params: { body: "Question" }, headers: @headers, as: :json
      assert_response :not_found
    end
    faq.update!(state_id: nil, status: "Inactive")
    post "/api/v1/farmer/faqs/#{faq.id}/questions", params: { body: "Question" }, headers: @headers, as: :json
    assert_response :not_found
  end

  test "video questions preserve lesson context and allow missing state" do
    @farmer.update!(state_id: nil)
    video = FarmerVideo.create!(title: "Lesson", video_url: "https://youtu.be/abc123")
    post "/api/v1/farmer/videos/#{video.id}/questions", params: { body: "Lesson question" }, headers: @headers, as: :json
    assert_response :created
    assert_equal "video", response.parsed_body.dig("chatroom", "source_type")
    assert_equal "Lesson", response.parsed_body.dig("chatroom", "source_title")
  end

  test "production app payload opens video conversation before sending question" do
    @farmer.update!(state_id: nil)
    video = FarmerVideo.create!(title: "Women", video_url: "https://youtu.be/abc123")
    assert_no_difference "FarmerChatMessage.count" do
      post "/api/v1/farmer/chatrooms", params: {
        title: "Women", video_id: video.id.to_s,
        farmer_support: { title: "Women", video_id: video.id.to_s }
      }, headers: @headers, as: :json
      assert_response :created
    end
    room_id = response.parsed_body.dig("chatroom", "id")
    assert_equal "Women", response.parsed_body.dig("chatroom", "subject")
    assert_equal false, response.parsed_body.dig("chatroom", "reply_pending")
    post "/api/v1/farmer/chatrooms/#{room_id}/messages", params: { message: "Hii" }, headers: @headers, as: :json
    assert_response :created
    assert_equal "Hii", response.parsed_body.dig("message", "body")
    assert FarmerChatroom.find(room_id).reply_pending?
  end

  test "FAQ conversation can open without initial message and accept nested question" do
    @farmer.update!(state_id: nil)
    faq = FarmerFaq.create!(title: "FAQ topic", answer: "Answer")
    post "/api/v1/farmer/faqs/#{faq.id}/questions", params: { title: "FAQ topic" }, headers: @headers, as: :json
    assert_response :created
    room_id = response.parsed_body.dig("chatroom", "id")
    assert_equal 0, FarmerChatroom.find(room_id).messages.count
    post "/api/v1/farmer/chatrooms/#{room_id}/messages", params: { farmer_support: { question: "Please help" } }, headers: @headers, as: :json
    assert_response :created
    get "/api/v1/farmer/chatrooms/#{room_id}", headers: @headers
    assert_equal ["Please help"], response.parsed_body["messages"].map { |message| message["body"] }
  end

  test "generic chat accepts title and question aliases in nested or top-level payloads" do
    [{ title: "Help", question: "My question" }, { farmer_support: { title: "Help", message: "My question" } }].each do |payload|
      post "/api/v1/farmer/chatrooms", params: payload, headers: @headers, as: :json
      assert_response :created
      room = FarmerChatroom.find(response.parsed_body.dig("chatroom", "id"))
      assert_equal "Help", room.subject
      assert_equal "My question", room.messages.first.body
    end
  end

  test "explicitly empty question still returns useful validation error without saving" do
    assert_no_difference ["FarmerChatroom.count", "FarmerChatMessage.count"] do
      post "/api/v1/farmer/chatrooms", params: { title: "Help", message: " " }, headers: @headers, as: :json
      assert_response :unprocessable_entity
      assert_includes response.parsed_body["errors"], "Body can't be blank"
      assert_match(/Body can't be blank/, response.parsed_body["message"])
    end
  end

  test "inbox is visible initially and filtered background refresh keeps conversations" do
    room = FarmerChatroom.create!(farmer_app_login: @farmer, subject: "Always visible", state_id: nil)
    room.messages.create!(sender_type: "farmer", sender_name: "Farmer", body: "Please reply")
    other = FarmerChatroom.create!(farmer_app_login: @other, subject: "Other state", state_id: "8")
    other.messages.create!(sender_type: "farmer", sender_name: "Other", body: "Question")
    admin = User.create!(user_name: "stable_inbox_admin", password: "secret", user_type: "admin", status: "Active")
    post login_path, params: { login: admin.user_name, password: "secret" }
    get farmer_chatrooms_path, params: { state: "unassigned", status: "pending" }
    assert_response :ok
    assert_select "#farmer-support-inbox a", text: "Always visible"
    assert_select "#farmer-support-inbox a", text: "Other state", count: 0
    assert_select "turbo-frame#farmer-support-inbox", count: 0
    assert_select "[data-farmer-chat-inbox-url-value]", count: 1
    2.times do
      get inbox_farmer_chatrooms_path, params: { state: "unassigned", status: "pending" }, as: :json
      assert_response :ok
      assert_includes response.parsed_body["html"], "Always visible"
      assert_not_includes response.parsed_body["html"], "Other state"
      assert_includes response.headers["Cache-Control"], "no-store"
    end
    post reply_farmer_chatroom_path(room), params: { body: "Answer" }
    get inbox_farmer_chatrooms_path, params: { state: "unassigned" }, as: :json
    assert_response :ok
    assert_includes response.parsed_body["html"], "Always visible"
    assert_includes response.parsed_body["html"], "Replied"
  end

  test "inbox polling requires staff login" do
    get inbox_farmer_chatrooms_path, as: :json
    assert_redirected_to login_path
  end

  test "messenger workspace shows sidebar selected conversation and fixed reply composer" do
    room = FarmerChatroom.create!(farmer_app_login: @farmer, subject: "Personal question", state_id: "1")
    room.messages.create!(sender_type: "farmer", sender_name: @farmer.full_name, body: "Please help")
    admin = User.create!(user_name: "messenger_admin", password: "secret", user_type: "admin", status: "Active")
    post login_path, params: { login: admin.user_name, password: "secret" }
    get farmer_chatrooms_path
    assert_response :ok
    assert_select ".messenger-sidebar .messenger-chat-card.selected", count: 1
    assert_select ".messenger-main .messenger-recipient h2", text: @farmer.full_name
    assert_select ".messenger-main .support-message.farmer p", text: "Please help"
    assert_select ".messenger-main form.messenger-composer[data-action='submit->farmer-chat#sendReply']", count: 1
    assert_select ".messenger-main textarea[name=body]", count: 1
  end

  test "asynchronous staff reply is saved only in the owning farmer app login" do
    room = FarmerChatroom.create!(farmer_app_login: @farmer, subject: "Owner question")
    admin = User.create!(user_name: "async_reply_admin", password: "secret", user_type: "admin", status: "Active")
    post login_path, params: { login: admin.user_name, password: "secret" }
    post reply_farmer_chatroom_path(room), params: { body: "Personal reply" }, as: :json
    assert_response :ok
    assert_equal true, response.parsed_body["success"]
    assert_equal room.id, response.parsed_body["chatroom_id"]
    assert_includes response.parsed_body["message_html"], "Personal reply"
    message_id = response.parsed_body["message_id"]
    get "/api/v1/farmer/chatrooms/#{room.id}", headers: @headers
    assert_equal [message_id], response.parsed_body["messages"].map { |message| message["id"] }
    assert_equal "Personal reply", response.parsed_body["messages"].first["body"]
    get "/api/v1/farmer/chatrooms/#{room.id}", headers: { "Authorization" => "Bearer #{FarmerApiToken.encode(@other)}" }
    assert_response :not_found
    post reply_farmer_chatroom_path(room), params: { body: " " }, as: :json
    assert_response :unprocessable_entity
    assert_equal false, response.parsed_body["success"]
    room.update!(status: "Closed")
    post reply_farmer_chatroom_path(room), params: { body: "After closure" }, as: :json
    assert_response :unprocessable_entity
    assert_equal 1, room.messages.count
  end
end
