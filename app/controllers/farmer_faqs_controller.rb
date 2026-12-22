class FarmerFaqsController < ApplicationController
  include FarmerBroadcastAdmin

  private

  def broadcast_model = FarmerFaq
  def broadcast_label = "FAQ"
  def broadcast_index_path = farmer_faqs_path
  def record_param_key = :farmer_faq
  def build_attributes
    common_attributes.merge(answer: params.dig(:farmer_faq, :answer).to_s.strip)
  end
end
