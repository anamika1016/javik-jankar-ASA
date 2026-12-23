# One bank account check made through Zoop from an Android app.
class BankVerification < ApplicationRecord
  belongs_to :farmer_app_login, optional: true

  # Bank of an IFSC from its first four letters, for when the app sends no
  # bank name. Only well-known banks; any other IFSC leaves it blank.
  IFSC_BANKS = {
    "SBIN" => "State Bank of India", "PUNB" => "Punjab National Bank", "BARB" => "Bank of Baroda",
    "CNRB" => "Canara Bank", "UBIN" => "Union Bank of India", "BKID" => "Bank of India",
    "IOBA" => "Indian Overseas Bank", "IDIB" => "Indian Bank", "CBIN" => "Central Bank of India",
    "UCBA" => "UCO Bank", "MAHB" => "Bank of Maharashtra", "PSIB" => "Punjab & Sind Bank",
    "HDFC" => "HDFC Bank", "ICIC" => "ICICI Bank", "UTIB" => "Axis Bank", "KKBK" => "Kotak Mahindra Bank",
    "YESB" => "Yes Bank", "IBKL" => "IDBI Bank", "INDB" => "IndusInd Bank", "FDRL" => "Federal Bank",
    "IDFB" => "IDFC First Bank", "AUBL" => "AU Small Finance Bank", "BDBL" => "Bandhan Bank",
    "IPOS" => "India Post Payments Bank", "AIRP" => "Airtel Payments Bank", "FINO" => "Fino Payments Bank",
    "ESFB" => "Equitas Small Finance Bank", "UJVN" => "Ujjivan Small Finance Bank",
    "KARB" => "Karnataka Bank", "SIBL" => "South Indian Bank", "CSBK" => "CSB Bank",
    "KVBL" => "Karur Vysya Bank", "TMBL" => "Tamilnad Mercantile Bank", "JAKA" => "Jammu & Kashmir Bank",
    "RATN" => "RBL Bank", "DCBL" => "DCB Bank", "DLXB" => "Dhanlaxmi Bank", "NKGS" => "NKGSB Co-op Bank"
  }.freeze

  def self.bank_name_for_ifsc(ifsc)
    IFSC_BANKS[ifsc.to_s.strip.upcase.first(4)]
  end

  scope :newest_first, -> { order(created_at: :desc, id: :desc) }

  def self.ready?
    table_exists?
  rescue StandardError
    false
  end

  def status_label
    verified? ? "Verified" : "Not Verified"
  end
end
