# Farmer Video Views API (who watched, how long)

The app reports how a farmer watches each video so the web can show who
watched which video, how many times, when and for how many minutes
(**Farmer 360 → Video Views**, admin or users given that menu in Access
Control, with Excel export).

```
POST /api/v1/farmer/videos/:video_id/views
Authorization: Bearer <farmer_token>
Content-Type: application/json
```

```json
{
  "session_id": "2f6c1c8e-6a1f-4f1e-9d6a-0b7d3e1a9c11",
  "watched_seconds": 95,
  "position_seconds": 120,
  "duration_seconds": 600,
  "completed": false
}
```

- `session_id` (required): a **new random id (UUID) each time the farmer
  opens the video**. All reports for that viewing use the same id; the next
  opening uses a new one. That is how "times watched" is counted.
- `watched_seconds`: total seconds actually played in this viewing so far
  (count only while playing; not seeking). Send the running total, not the
  difference.
- `position_seconds`: current playback position.
- `duration_seconds`: video length, when the player knows it.
- `completed`: `true` when the video reaches the end. Reaching 90% of the
  duration also counts as watched fully.

**When to send:** once when playback starts, every 15–30 seconds while
playing, and on pause, close, or app going to background. Optional fields:
`device`, `app_version`.

Response (200):

```json
{ "success": true, "view_id": 12, "watched_seconds": 95, "max_position_seconds": 120, "completed": false }
```

Errors: 401 no/expired token; 404 video not found or not published for the
farmer's matching State, District, Block, Gram Panchayat and Village; 422
`missing_session_id`. A blank targeting level means All at that level.

The server never lets the time watched go down, or grow faster than real
time passes between reports, so a repeated or wrong report cannot inflate it.
