# Farmer News API

All endpoints use the `/api/v1` prefix and require a farmer login token:

```http
Authorization: Bearer <token>
```

The token is returned by `POST /api/v1/farmer/login/otp/verify`.

## Get Farmer News

```http
GET /api/v1/farmer/news
```

Optional query parameter:

`content_type` — `warning`, `event`, `update`, or `news`.

Example:

```http
GET /api/v1/farmer/news?content_type=warning
```

Successful response:

```json
{
  "success": true,
  "state": "Madhya Pradesh",
  "state_id": "23",
  "count": 1,
  "news": [
    {
      "id": 101,
      "title": "Heavy rain warning",
      "body": "Avoid harvesting during the storm.",
      "content_type": "warning",
      "link_url": null,
      "image_url": null,
      "state": "Madhya Pradesh",
      "state_id": "23",
      "for_all_states": false,
      "published_by": "Admin",
      "published_at": "2026-12-28T10:30:00.000+05:30"
    }
  ]
}
```

The API returns only active, published news visible to the logged-in farmer's
location. Without `content_type`, all four types are returned.

## Mark news as read

```http
POST /api/v1/farmer/news/:news_id/views
Content-Type: application/json

{
  "session_id": "unique-session-id",
  "device": "Android",
  "app_version": "1.0.0"
}
```

Use a new `session_id` when opening a different news item.
