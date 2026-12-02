# Pin npm packages by running ./bin/importmap

pin "application", preload: false
pin "layout", preload: false
pin "navigation_progress", preload: false
pin "column_filters", preload: false
pin "dashboard_reports", preload: false
pin "dashboard_switcher", preload: false
pin "login", preload: false
pin "password_toggles"
pin "@hotwired/turbo-rails", to: "turbo.min.js"
pin "@hotwired/stimulus", to: "stimulus.min.js", preload: "application"
pin "@hotwired/stimulus-loading", to: "stimulus-loading.js", preload: "application"
pin_all_from "app/javascript/controllers", under: "controllers", preload: "application"
