# Farmer Comments API (YouTube-style comment section)

A comment section for the farmer app: a general wall, or the comments under
one video, news item or FAQ. Comments can be text, a voice note, or both, and
take one level of replies (like YouTube).

**Privacy rule:** every comment or reply a farmer posts is **private** — only
that farmer and the moderators see it — until a moderator makes it public on
the web (**Farmer 360 → Farmer Comments**). Moderator replies follow their
comment: private to that farmer, public once the comment is public.
Moderators can block a farmer; a blocked farmer can still read but cannot
post.

The existing support chat (`/api/v1/farmer/chatrooms`) is unchanged.

All requests need the farmer token:

```
Authorization: Bearer <farmer_token>
```

## List comments

```
GET /api/v1/farmer/comments
GET /api/v1/farmer/comments?video_id=3
GET /api/v1/farmer/comments?news_id=5
GET /api/v1/farmer/comments?faq_id=2
GET /api/v1/farmer/comments?before_id=120     (next page)
```

No id = the general wall. Newest comments first, 30 per page; each comment
has its replies, oldest first. Shows public comments plus the farmer's own
private ones.

```json
{
  "success": true,
  "blocked": false,
  "context_type": "video",
  "context_id": 3,
  "comments": [
    {
      "id": 41,
      "parent_id": null,
      "author_type": "farmer",
      "author_name": "Ram Kumar",
      "body": "Gehun mein keeda lag gaya, kya karein?",
      "voice_url": null,
      "visibility": "private",
      "status": "Private (pending review)",
      "mine": true,
      "context_type": "video",
      "context_id": 3,
      "context_title": "Organic farming",
      "created_at": "2026-12-24T10:15:00.000+05:30",
      "replies": [
        { "id": 42, "parent_id": 41, "author_type": "staff", "author_name": "Moderator",
          "body": "Neem ka spray karein.", "voice_url": null, "visibility": "private", "mine": false }
      ]
    }
  ],
  "next_before_id": null
}
```

Show a "Pending review" label on the farmer's own private comments
(`mine: true`, `visibility: "private"`). If `blocked` is true, hide the post box.

## Post a comment or reply

```
POST /api/v1/farmer/comments
```

Text (JSON or form):

```json
{ "body": "Gehun mein keeda lag gaya", "video_id": 3 }
```

Reply to a comment: add `"parent_id": 41` (replies go under a top-level
comment only). Use `video_id` / `news_id` / `faq_id` for a new comment under
that content; leave them out for the general wall.

Voice note: send `multipart/form-data` with the audio file in `voice` (also
accepted: `voice_note`, `audio`), with or without `body`:

```bash
curl -X POST "$BASE_URL/api/v1/farmer/comments" \
  -H "Authorization: Bearer $FARMER_TOKEN" \
  -F 'video_id=3' \
  -F 'voice=@note.m4a;type=audio/mp4'
```

Audio: MP3, M4A/MP4, AAC, Ogg, WAV, WebM, AMR, 3GP; up to 10 MB.

Success (201): `{ "success": true, "message": "...", "comment": { ... } }` —
the new comment is `private`.

## Play a voice note

```
GET /api/v1/farmer/comments/:id/voice
```

Needs the farmer token, so download it with the header and play the local
file if the player cannot send headers. 404 if the farmer cannot see that
comment.

## Errors

| HTTP | When |
|------|------|
| 401 | No or expired token |
| 403 | `error: "blocked"` — the farmer is blocked from posting |
| 404 | Comment, video, news or FAQ not found or not visible |
| 422 | Empty comment, reply to a reply, or a voice file that is not audio / too big |

## Moderation (web)

**Farmer 360 → Farmer Comments** (admin, or users given that menu in Access
Control): Private/Public lists, Make Public / Make Private, reply with text or
a recorded voice note, Delete, Block / Unblock user.
