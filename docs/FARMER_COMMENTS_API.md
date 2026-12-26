# Farmer Public Section API (YouTube-style comments)

Farmers ask questions in the existing support chat
(`/api/v1/farmer/chatrooms`, see FARMER_SUPPORT_API.md) or through the
comment box (`POST /api/v1/farmer/comments`, below), which posts into the
same chat. That chat stays **private**. A moderator can make a farmer's message — and the support
answer to it — **public** from the web **Farmer Chatroom**; it then appears
in every farmer's public section, like YouTube comments. The moderator can
make it private again at any time.

A moderator can also **block** a farmer: a blocked farmer can still read
their chat and the public section, but sending a chat message returns
`403` with `"error": "blocked"`.

All requests need the farmer token: `Authorization: Bearer <farmer_token>`.

## Public section

```
GET /api/v1/farmer/comments                 all public posts
GET /api/v1/farmer/comments?video_id=3      only posts about that video
GET /api/v1/farmer/comments?news_id=5
GET /api/v1/farmer/comments?faq_id=2
GET /api/v1/farmer/comments?before_id=120   next page
```

Newest posts first, 30 per page; each post has its public replies (the
support answers), oldest first. A question asked through
`/api/v1/farmer/videos/:video_id/questions` shows under that video.

```json
{
  "success": true,
  "blocked": false,
  "comments": [
    {
      "id": 41,
      "parent_id": null,
      "author_type": "farmer",
      "author_name": "Ram Kumar",
      "body": "Gehun mein keeda lag gaya, kya karein?",
      "voice_url": null,
      "photo_urls": ["https://jj.asaindia.org/api/v1/farmer/comments/41/photos/7"],
      "mine": false,
      "context_type": "video",
      "context_id": 3,
      "context_title": "Organic farming",
      "created_at": "2026-12-24T10:15:00.000+05:30",
      "replies": [
        { "id": 42, "parent_id": 41, "author_type": "staff", "author_name": "ASA Support",
          "body": "Neem ka spray karein.", "voice_url": null, "photo_urls": [] }
      ]
    }
  ],
  "next_before_id": null
}
```

`mine: true` marks the signed-in farmer's own question.

`voice_url` and `photo_urls` need the farmer token too: download with the
header, then play/show the local file.

## Post a comment or question (text, voice, photo)

```
POST /api/v1/farmer/comments
```

Send `multipart/form-data` (or JSON for text only):

- `body`: the text (optional when a voice/photo is sent)
- `voice`: the voice note file (also accepted: `voice_note`, `audio`, `audio_file`)
- `image`: a photo (also accepted: `image_file`, `attachments[]`)
- `video_id` / `faq_id` / `news_id`: what the comment is about (omit for a general question)
- `parent_id`: optional, the public post being replied to

The comment goes into the farmer's support chat as a private message, with
the video/FAQ it is about. A moderator answers and can make it public from
the web Farmer Chatroom; then it shows in this public section. Success
(201) returns `comment` with `visibility: "private"`,
`status: "Private (pending review)"`, `mine: true` and `voice_url` /
`photo_urls` (download with the farmer token). Blocked farmer: `403`,
`"error": "blocked"`. Empty comment: `422`.

Voice: M4A/AAC is preferred (plays everywhere); MP3, Ogg, WAV, WebM, AMR,
3GP are also accepted. Up to 10 MB.

## Delete comments

Delete one of the signed-in farmer's own comments (including a comment that
was already made public):

```
DELETE /api/v1/farmer/comments/:id
```

Delete all of the signed-in farmer's comments:

```
DELETE /api/v1/farmer/comments
```

Both endpoints return `success: true`; the all-comments response also returns
`deleted_count`. Another farmer's comment returns `404`.

## Playing voice notes

All `voice_url` / attachment URLs need `Authorization: Bearer <farmer_token>`.
Download the file with the header to app storage, then play the local file.
A player given the URL directly (without the header) gets 401 and plays
nothing. Voice recorded on the web is M4A (or WebM in some browsers); use a
player that supports both (e.g. ExoPlayer / expo-av on Android).

## Blocked flag in the chat

`GET /api/v1/farmer/chat` and `GET /api/v1/farmer/chatrooms/:id` now also
return `"blocked": true|false`. When true, hide the message box. Sending a
message while blocked returns `403`:

```json
{ "success": false, "error": "blocked", "message": "Aapko message bhejne se rok diya gaya hai." }
```

## Web (moderators)

- **Farmer 360 → Farmer Chatroom**: under each message, **🌐 Make Public** /
  **🔒 Make Private**; at the top of the chat, **⛔ Block User** / **Unblock**.
  Make the farmer's question public first, then the answer.
- **Farmer 360 → Public Posts**: everything currently public, with Make
  private, Delete, Open chat, and the list of blocked farmers with Unblock.

Moderators are admins and users given the **Public Posts** menu in Access
Control.
