require "test_helper"

# Published News, Videos and FAQ could only be published, toggled or deleted -
# a typo meant deleting the post and publishing it again, which lost its
# publish date and its author. All three share FarmerBroadcastAdmin, so Edit
# lands on all three at once.
#
# The sharp edge is the file fields: leaving one empty means "keep the file
# that is already published", never "remove it".
class FarmerFeedEditTest < ActionDispatch::IntegrationTest
  setup do
    @admin = User.create!(user_name: "feed_admin", password: "secret",
      first_name: "Feed", last_name: "Admin", user_type: "admin", status: "Active")
    post login_path, params: { login: "feed_admin", password: "secret" }
  end

  # --- Videos ---------------------------------------------------------------

  def video(**overrides)
    FarmerVideo.create!({
      title: "Soil health", description: "How to test soil",
      status: "Active", published_at: 2.days.ago, created_by: "Anamika",
      video_path: "/uploads/farmer_feed/old-video.mp4",
      thumbnail_path: "/uploads/farmer_feed/old-thumb.jpg",
      duration_label: "4:30"
    }.merge(overrides))
  end

  test "the video edit form opens with the saved video in it" do
    saved = video

    get edit_farmer_video_path(saved)

    assert_response :success
    assert_includes response.body, "Edit Video"
    assert_includes response.body, "Soil health"
  end

  test "editing a video title keeps everything else" do
    saved = video

    patch farmer_video_path(saved), params: {
      farmer_video: { title: "Soil health - corrected", description: "How to test soil",
                      duration_label: "4:30" }
    }

    assert_redirected_to farmer_videos_path
    saved.reload
    assert_equal "Soil health - corrected", saved.title
    assert_equal "/uploads/farmer_feed/old-video.mp4", saved.video_path,
      "the published video file was wiped by an edit that did not touch it"
    assert_equal "/uploads/farmer_feed/old-thumb.jpg", saved.thumbnail_path,
      "the thumbnail was wiped by an edit that did not touch it"
  end

  test "an edit does not reactivate a deactivated video" do
    saved = video(status: "Inactive")

    patch farmer_video_path(saved), params: { farmer_video: { title: "Still off" } }

    assert_equal "Inactive", saved.reload.status,
      "editing a post must not quietly put it back in front of farmers"
  end

  test "an edit does not take authorship from whoever published it" do
    saved = video(created_by: "Anamika")

    patch farmer_video_path(saved), params: { farmer_video: { title: "Edited" } }

    assert_equal "Anamika", saved.reload.created_by
  end

  test "an edit keeps the original publish date when the field is left alone" do
    saved = video(published_at: Time.zone.parse("2026-11-03 10:00"))

    patch farmer_video_path(saved), params: { farmer_video: { title: "Edited" } }

    assert_equal Time.zone.parse("2026-11-03 10:00").to_i, saved.reload.published_at.to_i,
      "the publish date must not jump to today because the form sent it back blank"
  end

  test "the list offers an Edit link" do
    saved = video

    get farmer_videos_path

    assert_includes response.body, edit_farmer_video_path(saved)
  end

  # --- News -----------------------------------------------------------------

  def news(**overrides)
    FarmerNewsItem.create!({
      title: "Scheme update", body: "New subsidy", status: "Active",
      published_at: 2.days.ago, created_by: "Anamika",
      image_path: "/uploads/farmer_feed/old-news.jpg"
    }.merge(overrides))
  end

  test "editing a news item keeps its image" do
    saved = news

    patch farmer_news_path(saved), params: {
      farmer_news_item: { title: "Scheme update - corrected", body: "New subsidy" }
    }

    assert_redirected_to farmer_news_index_path
    saved.reload
    assert_equal "Scheme update - corrected", saved.title
    assert_equal "/uploads/farmer_feed/old-news.jpg", saved.image_path,
      "the news image was wiped by an edit that did not touch it"
  end

  test "the news edit form opens" do
    saved = news

    get edit_farmer_news_path(saved)

    assert_response :success
    assert_includes response.body, "Edit News"
  end

  # --- FAQ ------------------------------------------------------------------

  def faq(**overrides)
    FarmerFaq.create!({
      title: "When to sow?", answer: "After the first rain", status: "Active",
      published_at: 2.days.ago, created_by: "Anamika"
    }.merge(overrides))
  end

  test "editing a FAQ answer saves it" do
    saved = faq

    patch farmer_faq_path(saved), params: {
      farmer_faq: { title: "When to sow?", answer: "After two good rains" }
    }

    assert_redirected_to farmer_faqs_path
    assert_equal "After two good rains", saved.reload.answer
  end

  test "the FAQ edit form opens" do
    saved = faq

    get edit_farmer_faq_path(saved)

    assert_response :success
    assert_includes response.body, "Edit FAQ"
  end

  # --- publishing still works ------------------------------------------------

  test "publishing a new video still works" do
    assert_difference "FarmerVideo.count", 1 do
      post farmer_videos_path, params: {
        farmer_video: { title: "Brand new", video_url: "youtu.be/abc" }
      }
    end

    assert_equal "Active", FarmerVideo.newest_first.first.status
  end

  test "the publish form is the one shown when nothing is being edited" do
    get farmer_videos_path

    assert_includes response.body, "Publish Video"
    assert_not_includes response.body, "Edit Video"
  end
end
