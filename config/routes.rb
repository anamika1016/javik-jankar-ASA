Rails.application.routes.draw do
  get "seed-purchase-requests", to: "farmer_procurement_requests#index", defaults: { kind: "seed_purchase" }, as: :seed_purchase_requests
  get "sell-crop-requests", to: "farmer_procurement_requests#index", defaults: { kind: "crop_sale" }, as: :sell_crop_requests
  get "seed-purchase-requests/:id/edit", to: "farmer_procurement_requests#edit", defaults: { kind: "seed_purchase" }, as: :edit_seed_purchase_request
  patch "seed-purchase-requests/:id", to: "farmer_procurement_requests#update", defaults: { kind: "seed_purchase" }, as: :seed_purchase_request
  delete "seed-purchase-requests/:id", to: "farmer_procurement_requests#destroy", defaults: { kind: "seed_purchase" }
  get "sell-crop-requests/:id/edit", to: "farmer_procurement_requests#edit", defaults: { kind: "crop_sale" }, as: :edit_sell_crop_request
  patch "sell-crop-requests/:id", to: "farmer_procurement_requests#update", defaults: { kind: "crop_sale" }, as: :sell_crop_request
  delete "sell-crop-requests/:id", to: "farmer_procurement_requests#destroy", defaults: { kind: "crop_sale" }
  resources :training_edit_approvals, only: %i[index show update]
  get "farmer360", to: "farmer360#index", as: :farmer360
  get "farmer360/export", to: "farmer360#export", as: :export_farmer360
  get "farmer-weather", to: "farmer_weather#index", as: :farmer_weather
  resources :farmer_village_posts, path: "farmer-village-posts", except: :show
  get "farmer-pest-disease", to: "farmer_village_posts#pest_disease", as: :farmer_pest_disease
  resources :farmer_faqs, path: "farmer-faqs", only: [:index, :create, :edit, :update, :destroy] do
    patch :toggle_status, on: :member
  end
  resources :farmer_chatrooms, path: "farmer-chatrooms", only: [:index, :show, :update] do
    get :inbox, on: :collection
    post :reply, on: :member
    get :messages, on: :member
    get "messages/:message_id/attachments/:attachment_id", on: :member, action: :attachment, as: :attachment
    # Moderation: make a message public/private, block or unblock the farmer.
    post "messages/:message_id/publish", on: :member, action: :publish_message, as: :publish_message
    post "messages/:message_id/delete", on: :member, action: :destroy_message, as: :destroy_message
    patch "messages/:message_id/edit", on: :member, action: :edit_message, as: :edit_message
    post "messages/:message_id/unpublish", on: :member, action: :unpublish_message, as: :unpublish_message
    post :block, on: :member
    post :unblock, on: :member
  end
  get "farmer-app-logins", to: "farmer_app_logins#index", as: :farmer_app_logins
  get "farmer-app-logins/export", to: "farmer_app_logins#export", as: :export_farmer_app_logins
  resources :farmer_comments, path: "public-posts", only: [:index, :destroy, :update] do
    member do
      patch :unpublish
      post :publish
      post :reply
      get :voice
      get "photos/:photo_id", action: :photo, as: :photo
    end
    post :unblock, on: :collection
    post :block, on: :collection
    delete :destroy_all, on: :collection
    post :publish_all, on: :collection
  end
  get "farmer-locations", to: "farmer_locations#index", as: :farmer_locations
  get "news-views", to: "farmer_news_views#index", as: :farmer_news_views
  get "news-views/export", to: "farmer_news_views#export", as: :export_farmer_news_views
  get "video-views", to: "farmer_video_views#index", as: :farmer_video_views
  get "video-views/export", to: "farmer_video_views#export", as: :export_farmer_video_views
  get "bank-verifications", to: "bank_verifications#index", as: :bank_verifications
  get "bank-verifications/export", to: "bank_verifications#export", as: :export_bank_verifications

  # Login Detail by App -- who signed in from the Jeevika Jankar mobile app.
  get "app-login-detail", to: "app_user_logins#index", as: :app_user_logins
  get "app-login-detail/export", to: "app_user_logins#export", as: :export_app_user_logins

  # Farmer feed: published from the web, read by the Android app.
  resources :farmer_news, path: "farmer-news", only: [:index, :create, :edit, :update, :destroy] do
    patch :toggle_status, on: :member
    post :notify, on: :member
    get :export, on: :collection
  end
  resources :farmer_videos, path: "farmer-videos", only: [:index, :create, :edit, :update, :destroy] do
    patch :toggle_status, on: :member
    post :notify, on: :member
    get :export, on: :collection
  end
  # Uploaded training evidence is stored under public/uploads/module_records.
  # Keep an authenticated Rails fallback so links also work when the web server
  # is not configured to serve the uploads directory directly.
  get "uploads/module_records/:filename",
    to: "uploads#module_record",
    as: :module_record_upload,
    constraints: { filename: /[^\/]+/ },
    format: false

  get "up" => "rails/health#show", as: :rails_health_check

  namespace :api do
    namespace :v1 do
      post "login", to: "sessions#create"
      post "jeevika-jankar-login", to: "sessions#create_jeevika_jankar"
      get "jeevika-jankar-agreement", to: "vrp_agreements#show"
      post "jeevika-jankar-agreement", to: "vrp_agreements#accept"
      # Accepted Agreement by Jeevika Jankar list, as on the web page.
      get "accepted-agreements", to: "accepted_agreements#index"
      get "accepted-agreements/:id", to: "accepted_agreements#show"
      get "farmer/seed-purchase-requests/form-options", to: "farmer_procurement_requests#form_options"
      get "farmer/sell-crop-requests/form-options", to: "farmer_procurement_requests#form_options"
      resources :seed_purchase_requests, path: "farmer/seed-purchase-requests", controller: "farmer_procurement_requests", only: [:index, :show, :create, :update, :destroy]
      resources :sell_crop_requests, path: "farmer/sell-crop-requests", controller: "farmer_procurement_requests", only: [:index, :show, :create, :update, :destroy]
      # Crop masters for the app's dropdowns.
      get "crop-seasons", to: "crops#seasons"
      get "crop-types", to: "crops#types"
      get "crops", to: "crops#index"
      get "crop-masters", to: "crops#masters"
      # Seed masters for the app.
      get "seed-crops", to: "seeds#crops"
      get "seed-varieties", to: "seeds#varieties"
      get "seed-products", to: "seeds#products"
      get "seed-products/:id", to: "seeds#product"
      get "seed-masters", to: "seeds#masters"
      # Unit Master for the app.
      get "units", to: "units#index"
      post "login/otp/send", to: "otp_logins#send_otp"
      post "login/otp/verify", to: "otp_logins#verify_otp"

      # Android farmer app -- login by mobile or Aadhaar, OTP to the mobile
      # number held in the ASA register. Separate from the staff/JJ session
      # routes above; farmer tokens are not valid on those endpoints.
      post "farmer/login/otp/send", to: "farmer_sessions#send_otp"
      post "farmer/login/otp/resend", to: "farmer_sessions#resend_otp"
      post "farmer/login/otp/verify", to: "farmer_sessions#verify_otp"
      get "farmer/me", to: "farmer_sessions#profile"
      get "farmer/weather", to: "farmer_weather#show"
      post "farmer/news/:news_id/views", to: "farmer_news_views#create"
      get "farmer/news", to: "farmer_feed#news"
      get "farmer/videos", to: "farmer_feed#videos"
      # Video watching progress (who watched, when, how long, how far).
      post "farmer/videos/:video_id/views", to: "farmer_video_views#create"
      get "farmer/faqs", to: "farmer_support#faqs"
      post "farmer/faqs/:faq_id/questions", to: "farmer_support#create"
      post "farmer/videos/:video_id/questions", to: "farmer_support#create"
      get "farmer/chatrooms", to: "farmer_support#index"
      get "farmer/chat", to: "farmer_support#current"
      post "farmer/chatrooms", to: "farmer_support#create"
      get "farmer/chatrooms/:id", to: "farmer_support#show"
      post "farmer/chatrooms/:id/messages", to: "farmer_support#reply"
      get "farmer/chatrooms/:id/messages", to: "farmer_support#show"
      delete "farmer/chatrooms/:id/messages/:message_id", to: "farmer_support#destroy_message"
      patch "farmer/chatrooms/:id/messages/:message_id", to: "farmer_support#update_message"
      get "farmer/chatrooms/:id/messages/:message_id/attachments/:attachment_id", to: "farmer_support#attachment", as: :farmer_chat_attachment
      # Public section: chat questions and answers a moderator made public.
      get "farmer/comments", to: "farmer_comments#index"
      get "farmer/village-posts", to: "farmer_village_posts#index"
      post "farmer/village-posts", to: "farmer_village_posts#create"
      get "farmer/village-warnings-events", to: "farmer_village_posts#warnings_events"
      get "farmer/pest-disease", to: "farmer_village_posts#pest_disease"
      get "farmer/pest-disease/crop-options", to: "farmer_village_posts#crop_options"
      post "farmer/village-warnings-events", to: "farmer_village_posts#create"
      post "farmer/pest-disease", to: "farmer_village_posts#create"
      post "farmer/comments", to: "farmer_comments#create"
      delete "farmer/comments", to: "farmer_comments#destroy_all"
      delete "farmer/comments/:id", to: "farmer_comments#destroy"
      patch "farmer/comments/:id", to: "farmer_comments#update"
      put "farmer/comments/:id", to: "farmer_comments#update"
      get "farmer/comments/:id", to: "farmer_comments#show"
      get "farmer/comments/:id/voice", to: "farmer_comments#voice", as: :farmer_comment_voice
      get "farmer/comments/:id/photos/:photo_id", to: "farmer_comments#photo", as: :farmer_comment_photo
      # Video-wise comment API aliases for the farmer app.
      get "farmer/videos/:video_id/comments", to: "farmer_comments#index"
      post "farmer/videos/:video_id/comments", to: "farmer_comments#create"
      patch "farmer/videos/:video_id/comments/:id", to: "farmer_comments#update"
      put "farmer/videos/:video_id/comments/:id", to: "farmer_comments#update"
      delete "farmer/videos/:video_id/comments/:id", to: "farmer_comments#destroy"
      # Bank account verification through Zoop (farmer or staff token).
      post "farmer/bank/verify", to: "bank_verifications#create"
      get "farmer/bank/verifications", to: "bank_verifications#index"
      get "bank/verifications", to: "bank_verifications#index"
      post "bank/verify", to: "bank_verifications#create"
      # Push registration for the farmer app.
      post "farmer/devices", to: "farmer_devices#create"
      delete "farmer/devices", to: "farmer_devices#destroy"
      delete "farmer/logout", to: "farmer_sessions#logout"
      post "forgot-password/send-otp", to: "password_resets#send_otp"
      post "forgot-password/reset", to: "password_resets#reset"
      get "me", to: "sessions#show"
      get "user-dashboard", to: "user_dashboard#show"
      get "jeevika-jankar-dashboard", to: "jeevika_jankar_dashboard#show"
      get "jeevika-jankar-bills", to: "jeevika_jankar_payments#bills"
      get "jeevika-jankar-bills/:id/download", to: "jeevika_jankar_payments#download_bill"
      get "jeevika-jankar-bills/:id", to: "jeevika_jankar_payments#bill"
      patch "jeevika-jankar-bills/:id/send-for-approval", to: "jeevika_jankar_payments#send_bill_for_approval"
      patch "jeevika-jankar-bills/:id/approve", to: "jeevika_jankar_payments#approve_bill"
      patch "jeevika-jankar-bills/:id/reject", to: "jeevika_jankar_payments#reject_bill"
      patch "jeevika-jankar-bills/:id/return", to: "jeevika_jankar_payments#return_bill"
      get "jeevika-jankar-payments", to: "jeevika_jankar_payments#payments"
      get "jeevika-jankar-payments/export", to: "jeevika_jankar_payments#export_payments"
      get "jeevika-jankar-payment-details", to: "jeevika_jankar_payments#payment_details"
      get "jeevika-jankar-completed-payments", to: "jeevika_jankar_payments#completed_payments"
      get "sidebar-menus", to: "sidebar_menus#index"
      get "target-mappings/recent", to: "target_mappings#recent"
      delete "logout", to: "sessions#destroy"

      # Jeevika Jankar (VRP) — React Native APIs; web /vrps routes unchanged
      get "jeevika-jankars/form-options", to: "jeevika_jankars#form_options"
      get "jeevika-jankars/approvals", to: "jeevika_jankar_approvals#index"
      patch "jeevika-jankars/:id/approve", to: "jeevika_jankar_approvals#approve"
      patch "jeevika-jankars/:id/return", to: "jeevika_jankar_approvals#return_record"
      patch "jeevika-jankars/:id/reject", to: "jeevika_jankar_approvals#reject"
      resources :jeevika_jankars, path: "jeevika-jankars", only: [ :index, :create, :show, :update ] do
        member do
          patch :send_for_approval
        end
      end

      # Jeevika Jankar master lookups for React clients. These routes are kept
      # separate from the existing /modules/* web screens.
      get "jeevika-jankar-types", to: "jeevika_jankar_masters#types"
      post "jeevika-jankar-types", to: "jeevika_jankar_masters#create_type"
      get "jeevika-jankar-masters/all-list", to: "jeevika_jankar_masters#all_list"
      get "jeevika-jankar-masters/states", to: "jeevika_jankar_masters#states"
      get "jeevika-jankar-masters/districts", to: "jeevika_jankar_masters#districts"
      get "jeevika-jankar-masters/blocks", to: "jeevika_jankar_masters#blocks"
      get "jeevika-jankar-masters/gram-panchayats", to: "jeevika_jankar_masters#gram_panchayats"
      get "jeevika-jankar-masters/villages", to: "jeevika_jankar_masters#villages"
      get "jeevika-jankar-masters/months", to: "jeevika_jankar_masters#months"
      get "jeevika-jankar-masters/parent-offices", to: "jeevika_jankar_masters#parent_offices"
      get "jeevika-jankar-masters/office-categories", to: "jeevika_jankar_masters#office_categories"
      get "jeevika-jankar-masters/sub-offices", to: "jeevika_jankar_masters#sub_offices"
      get "jeevika-jankar-masters/cluster-incharges", to: "jeevika_jankar_masters#cluster_incharges"

      # Farmer Target modules — React Native APIs; web /modules/* unchanged
      get "training-forms/form-options", to: "training_forms#form_options"
      get "training-forms/form-data", to: "training_forms#form_data"
      get "training-forms/months", to: "training_forms#months"
      get "training-forms/farmers", to: "training_forms#farmers"
      get "training-forms/mapped-farmers", to: "training_forms#mapped_farmers"
      get "training-forms/:id/photos", to: "training_forms#photos"
      resources :training_forms, path: "training-forms", only: [ :index, :create, :show ]
      get "training-form-list", to: "training_forms#index"
      get "training-form-list/form-options", to: "training_forms#form_options"
      get "training-form-list/form-data", to: "training_forms#form_data"
      get "training-form-list/months", to: "training_forms#months"
      get "training-form-list/farmers", to: "training_forms#farmers"
      get "training-form-list/mapped-farmers", to: "training_forms#mapped_farmers"
      get "training-form-list/:id/photos", to: "training_forms#photos"
      get "training-form-list/:id", to: "training_forms#show"

      get "farmer-trainings/form-options", to: "farmer_trainings#form_options"
      get "farmer-trainings/form-data", to: "farmer_trainings#form_data"
      get "farmer-trainings/months", to: "farmer_trainings#months"
      get "farmer-trainings/farmers", to: "farmer_trainings#farmers"
      get "farmer-trainings/mapped-farmers", to: "farmer_trainings#mapped_farmers"
      get "farmer-trainings/:id/photos", to: "farmer_trainings#photos"
      resources :farmer_trainings, path: "farmer-trainings", only: [ :index, :create, :show, :update ]

      get "seed-distribution-targets/form-options", to: "seed_distribution_targets#form_options"
      resources :seed_distribution_targets, path: "seed-distribution-targets", only: [ :index, :create, :show ]

      get "papl360-targets/form-options", to: "papl360_targets#form_options"
      resources :papl360_targets, path: "papl360-targets", only: [ :index, :create, :show ]

      get "other-targets/form-options", to: "other_targets#form_options"
      get "other-targets/form-data", to: "other_targets#form_data"
      get "other-targets/months", to: "other_targets#months"
      get "other-targets/:id/photos", to: "other_targets#photos"
      resources :other_targets, path: "other-targets", only: [ :index, :create, :show, :update ]
      get "other-target-list", to: "other_targets#index"
      get "other-target-list/form-options", to: "other_targets#form_options"
      get "other-target-list/form-data", to: "other_targets#form_data"
      get "other-target-list/months", to: "other_targets#months"
      get "other-target-list/:id/photos", to: "other_targets#photos"
      get "other-target-list/:id", to: "other_targets#show"
      get "other-forms/form-options", to: "other_targets#form_options"
      get "other-forms/form-data", to: "other_targets#form_data"
      get "other-forms/months", to: "other_targets#months"
      resources :other_forms, path: "other-forms", controller: "other_targets", only: [ :index, :create, :show ]

      get "other-target-with-farmers/form-options", to: "other_target_with_farmers#form_options"
      get "other-target-with-farmers/form-data", to: "other_target_with_farmers#form_data"
      get "other-target-with-farmers/months", to: "other_target_with_farmers#months"
      get "other-target-with-farmers/farmers", to: "other_target_with_farmers#farmers"
      get "other-target-with-farmers/:id/photos", to: "other_target_with_farmers#photos"
      resources :other_target_with_farmers, path: "other-target-with-farmers",
        only: [ :index, :create, :show, :update ]
      get "other-target-with-farmer-list", to: "other_target_with_farmers#index"
      get "other-target-with-farmer-list/:id", to: "other_target_with_farmers#show"

      get "add-farmer-forms/form-options", to: "add_farmer_forms#form_options"
      resources :add_farmer_forms, path: "add-farmer-forms", only: [ :index, :create, :show ]

      # Jeevika Jankar Mapped Farmers — React Native APIs; web /jj-mapped-farmers unchanged
      get "jj-mapped-farmers/jeevika-jankars", to: "jj_mapped_farmers#jeevika_jankars"
      get "jj-mapped-farmers/filters", to: "jj_mapped_farmers#filters"
      get "jj-mapped-farmers", to: "jj_mapped_farmers#index"
    end
  end


  get    "login",  to: "sessions#new",     as: :login
  post   "login",  to: "sessions#create"
  get    "forgot-password", to: "sessions#forgot_password", as: :forgot_password
  post   "forgot-password/send-otp", to: "sessions#send_forgot_password_otp", as: :send_forgot_password_otp
  post   "forgot-password/reset", to: "sessions#reset_forgot_password", as: :reset_forgot_password
  get    "vrp-agreement", to: "sessions#agreement", as: :vrp_agreement
  post   "vrp-agreement", to: "sessions#complete_agreement"
  get    "vrp-agreements", to: "vrp_agreements#index", as: :vrp_agreements
  get    "vrp-agreements/export", to: "vrp_agreements#export", as: :export_vrp_agreements
  delete "vrp-agreements/:id", to: "vrp_agreements#destroy", as: :reset_vrp_agreement
  get    "vrp-agreements/:id", to: "vrp_agreements#show", as: :vrp_agreement_record
  get    "logout", to: "sessions#destroy", as: nil
  delete "logout", to: "sessions#destroy", as: :logout

  get  "jj-exam/login", to: "jj_exam#login", as: :jj_exam_login
  get  "jj-exam/start/:quiz_token", to: "jj_exam#login", as: :start_jj_exam
  post "jj-exam/login", to: "jj_exam#create_session"
  get  "jj-exam/qr/:token", to: "jj_exam#qr", as: :jj_exam_qr
  get  "jj-exam/take/:token", to: "jj_exam#take", as: :take_jj_exam
  post "jj-exam/take/:token", to: "jj_exam#submit", as: :submit_jj_exam
  get  "jj-exam/result/:token", to: "jj_exam#result", as: :jj_exam_result

  get "asa360-mapping", to: "asa360_master#index", as: :asa360_mapping

  root "sessions#new"
  get "dashboard", to: "dashboard_reports#dashboard", as: :dashboard
  get "dashboard/cc-jj-work-status", to: "dashboard_reports#dashboard", defaults: { work_status_list: "true" }, as: :cc_jj_work_status_list
  get "dashboard/report/:report_type", to: "dashboard_reports#report_list", as: :dashboard_report_list
  get "dashboard/cc-target-status", to: "dashboard_reports#cc_target_status_list", as: :cc_target_status_list
  get "dashboard/demonstration-method/farmers", to: "dashboard_reports#demonstration_method_farmers", as: :demonstration_method_farmers
  get "dashboard/demonstration-method", to: "dashboard_reports#dashboard", defaults: { demonstration_list: "true" }, as: :demonstration_method_list
  get "dashboard/other-indicator", to: "dashboard_reports#dashboard", defaults: { other_indicator_list: "true" }, as: :other_indicator_list
  get "dashboard/vrp-list/:list_type", to: "dashboard_reports#vrp_dashboard_list", as: :vrp_dashboard_list
  delete "dashboard/vrp-mapped-villages/:id", to: "modules#destroy_vrp_mapped_village", as: :destroy_vrp_mapped_village
  get "dashboard/farmer-training-participation", to: "dashboard_reports#farmer_training_participation", as: :farmer_training_participation
  get "dashboard/ics-wise-farmer-report", to: "dashboard_reports#ics_wise_farmer_report", as: :ics_wise_farmer_report

  resources :users, except: [:show] do
    patch :toggle_status, on: :member
    patch :set_status, on: :member
  end

  resources :jj_quizzes, path: "jj-quizzes" do
    get :question_template, on: :collection
    post :import_questions, on: :member
    patch :publish, on: :member
    patch :archive, on: :member
    get :results, on: :member
    get :export_results, on: :member
    get :answers, on: :member
    get :export_answers, on: :member
    delete "attempts/:attempt_id", on: :member, action: :destroy_attempt, as: :delete_attempt
    resources :questions, controller: :jj_quiz_questions, as: :questions, except: %i[index show]
  end

  resources :afls, only: [:index, :destroy] do
    post :import, on: :collection
    delete :bulk_destroy, on: :collection
    get "import_reports/:id", action: :import_report, as: :import_report, on: :collection
  end

  resources :vrp_ics_mappings, only: [:index, :create, :destroy] do
    collection do
      get :ics_options
      get :village_options
      get :farmers
    end
  end

  # The same list without the entry form, so view-only access can be granted.
  get "target_mappings/list", to: "target_mappings#index", defaults: { list_only: "true" }, as: :recent_target_mappings
  get "jj-mapped-farmers", to: "target_mappings#jj_mapped_farmers", as: :jj_mapped_farmers
  resources :target_mappings, only: [:index, :create, :destroy] do
    post :delete, on: :member, action: :destroy
    get :village_farmers, on: :collection
    get :vrp_mappings, on: :collection
    get :saved_farmers, on: :collection
    get :user_blocks, on: :collection
    get :jj_mapped_farmers, on: :collection
    get :jj_user_options, on: :collection
  end

  resources :modules, param: :slug, only: [:show], controller: :modules do
    post :records, action: :create, on: :member
    post :payment_details, action: :create_payment_detail, on: :member
    post :payment_details_upload, action: :upload_payment_details, on: :member
    get :payment_details_format, action: :payment_details_format, on: :member
    post :import, action: :import, on: :member
    get :export, action: :export, on: :member
    patch :bulk_update, action: :bulk_update, on: :member
    get :jeevika_jankar_bill_target_rows, action: :jeevika_jankar_bill_target_rows, on: :member
    get :bill_target_rows, action: :jeevika_jankar_bill_target_rows, on: :member
    get :training_target_farmers, on: :member
    get :seed_target_farmers, on: :member

    resources :records, controller: :modules, only: [:edit, :update, :destroy] do
      get :selected_farmers, on: :member
      get :export_selected_farmers, on: :member
      delete :selected_farmer, on: :member
      patch :toggle, action: :toggle_status, on: :member
      patch :set_status, action: :set_status, on: :member
      patch :send_for_approval, action: :send_bill_for_approval, on: :member
      patch :set_bill_state, action: :set_bill_state, on: :member
      patch :approve_bill, action: :approve_bill, on: :member
      patch :reject_bill, action: :reject_bill, on: :member
      patch :return_bill, action: :return_bill, on: :member
      get :download_bill, action: :download_bill, on: :member
      get :download_bill_attachments, action: :download_bill_attachments, on: :member
    end
  end

  resources :vrps, only: [:index, :new, :create, :edit, :update, :show, :destroy] do
    collection do
      get :approvals
      get :location_options
      patch :bulk_set_active
    end

    member do
      patch :set_active
      patch :send_for_approval
      patch :approve
      patch :reject
    end
  end
end
