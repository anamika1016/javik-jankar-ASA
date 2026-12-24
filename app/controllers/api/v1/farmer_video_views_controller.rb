module Api
  module V1
    # The app reports how a farmer is watching a video: on play, every 15-30
    # seconds while playing, and on pause/close. One viewing is one session_id
    # (a new id each time the video is opened); its reports update one row.
    class FarmerVideoViewsController < FarmerFeedController
      def create
        return unless (login = authenticate_farmer!)

        video = FarmerVideo.active.for_state(login.state_id).find_by(id: params[:video_id])
        return render json: { success: false, message: "Video not found." }, status: :not_found unless video

        session_id = params[:session_id].to_s.strip
        if session_id.blank? || session_id.length > 100
          return render json: { success: false, error: "missing_session_id",
            message: "Send a session_id: a new id each time the video is opened." }, status: :unprocessable_entity
        end

        view = save_progress(login, video, session_id)
        render json: { success: true, view_id: view.id, watched_seconds: view.watched_seconds,
          max_position_seconds: view.max_position_seconds, completed: view.completed }, status: :ok
      end

      private

      def save_progress(login, video, session_id)
        now = Time.current
        attempts = 0
        begin
          FarmerVideoView.transaction do
            view = FarmerVideoView.lock.find_or_initialize_by(farmer_app_login_id: login.id, session_id: session_id)
            if view.new_record?
              view.assign_attributes(farmer_video: video, started_at: now,
                device: params[:device].to_s.first(200).presence || request.user_agent.to_s.first(200),
                app_version: params[:app_version].to_s.first(50).presence || request.headers["X-App-Version"].to_s.first(50).presence,
                ip: request.remote_ip)
            end
            view.record_progress(watched: params[:watched_seconds], position: params[:position_seconds],
              duration: params[:duration_seconds], completed: ActiveModel::Type::Boolean.new.cast(params[:completed]), at: now)
            view.save!
            view
          end
        rescue ActiveRecord::RecordNotUnique
          # Two first reports for the same session arrived together.
          retry if (attempts += 1) < 2
          raise
        end
      end
    end
  end
end
