# One viewing of a farmer video in the app, updated as the app reports
# progress.
class FarmerVideoView < ApplicationRecord
  # Time watched can grow only as fast as real time passes between reports
  # (plus a little slack), so a wrong or replayed report cannot inflate it.
  SLACK_SECONDS = 60
  MAX_SESSION_SECONDS = 4.hours.to_i

  belongs_to :farmer_app_login
  belongs_to :farmer_video

  validates :session_id, presence: true, length: { maximum: 100 }

  def watched_minutes
    (watched_seconds / 60.0).round(1)
  end

  # How much of the video was watched, by the furthest point reached.
  def percent_watched
    return nil unless duration_seconds.to_i.positive?

    [(max_position_seconds * 100.0 / duration_seconds).round, 100].min
  end

  # Applies a progress report: totals only ever grow, and by a bounded step.
  def record_progress(watched:, position:, duration:, completed:, at: Time.current)
    allowed = if new_record? || last_seen_at.nil?
      MAX_SESSION_SECONDS
    else
      watched_seconds + (at - last_seen_at).to_i + SLACK_SECONDS
    end
    self.watched_seconds = [[watched.to_i, watched_seconds].max, allowed].min
    self.max_position_seconds = [max_position_seconds, position.to_i].max
    self.duration_seconds = duration.to_i if duration.to_i.positive?
    self.completed ||= completed || (duration_seconds.to_i.positive? && max_position_seconds >= duration_seconds * 0.9)
    self.last_seen_at = at
  end
end
