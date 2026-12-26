module Api
  module V1
    class FarmerNewsViewsController < FarmerFeedController
      def create
        return unless (login = authenticate_farmer!)

        news = FarmerNewsItem.active.for_state(login.state_id).where("published_at <= ?", Time.current).find_by(id: params[:news_id])
        return render json: { success: false, message: "News not found." }, status: :not_found unless news

        session_id = params[:session_id].to_s.strip
        if session_id.blank? || session_id.length > 100
          return render json: { success: false, error: "invalid_session_id", message: "Send a session_id of up to 100 characters, new for each news opening." }, status: :unprocessable_entity
        end

        view = FarmerNewsView.create_or_find_by!(farmer_app_login: login, session_id: session_id) do |record|
          record.assign_attributes(farmer_news_item: news, viewed_at: Time.current,
            device: params[:device].to_s.first(200).presence || request.user_agent.to_s.first(200),
            app_version: params[:app_version].to_s.first(50).presence || request.headers["X-App-Version"].to_s.first(50).presence)
        end
        if view.farmer_news_item_id != news.id
          return render json: { success: false, error: "session_conflict", message: "Use a new session_id for a different news item." }, status: :conflict
        end
        render json: { success: true, view_id: view.id, viewed_at: view.viewed_at }
      end
    end
  end
end
