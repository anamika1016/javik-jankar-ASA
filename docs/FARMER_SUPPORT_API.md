# Farmer support: one continuous chat per farmer

The web support desk is `/farmer-chatrooms`. Each authenticated farmer has one conversation. Reopening chat, asking about a different FAQ/video, or sending another question continues the same history. The inbox contains one row per farmer, the latest message and the number of unanswered farmer messages. A staff reply resets that pending count. Identity comes from the farmer token; matching is never by display name.

## Deployment

Run `RAILS_ENV=production bundle exec rails db:migrate` and restart the web app and job worker after deploying. Migration `20261222150000` consolidates old duplicate conversations, preserves message IDs and attached files, records per-message FAQ/video context and adds a unique farmer index. Old room IDs continue working through aliases, including message and attachment endpoints. This data merge cannot automatically be rolled back into separate conversations. Back up the database using the normal release procedure before deployment. Media remains in Active Storage; retain the existing `storage/` directory across releases.

## Farmer authentication

Every app request requires the farmer token returned by `/api/v1/farmer/login/otp/verify`:

```http
Authorization: Bearer <farmer_token>
```

Staff use their existing web session; the staff reply form includes its CSRF token. Farmer tokens cannot access the staff reply endpoint.

## App endpoints

| Method | Endpoint | Behavior |
|---|---|---|
| GET | `/api/v1/farmer/faqs` | Published active FAQs for the farmer's state and All States |
| POST | `/api/v1/farmer/chatrooms` | Open/reuse the farmer's conversation; optionally send a message |
| GET | `/api/v1/farmer/chatrooms` | List contains at most one room; includes `unread_replies_count` |
| GET | `/api/v1/farmer/chat` | Read the current farmer's conversation without remembering its ID |
| GET | `/api/v1/farmer/chatrooms/:id` | Conversation and text/media messages |
| GET | `/api/v1/farmer/chatrooms/:id/messages` | Same timeline response, for clients using a messages URL |
| POST | `/api/v1/farmer/chatrooms/:id/messages` | Send text, photo, voice, or a combination |
| POST | `/api/v1/farmer/faqs/:faq_id/questions` | Continue the same conversation, with FAQ context |
| POST | `/api/v1/farmer/videos/:video_id/questions` | Continue the same conversation, with lesson context |

Content-specific requests must reference active, published content visible to that farmer. News and video visibility matches the farmer's State, District, Block, Gram Panchayat and Village; a blank targeting level means All. All States questions and generic chats work even when the farmer has no state. A new valid question reopens a closed chat when sent through the open/reuse endpoint. A message posted directly to a closed room returns 422 until it is reopened.

Initial timeline requests return the newest 100 messages in chronological order, including the latest staff reply. Poll with `after_id=<next_after_id>` for new messages. Load older history with `before_id=<next_before_id>`. To traverse from the very beginning, explicitly send `after_id=0`. Continue until an empty messages array is returned. Empty polling responses retain the supplied after cursor. FAQ lists use `before_id` and are limited to 50 records.

Unread reply counts are exposed on the room and room-list responses. Fetching a page containing the latest staff replies clears the corresponding unread count. It is a fetch acknowledgement, not a visual read receipt. All private API responses disable caching.

## Open or continue a conversation

```json
{"title":"Women","video_id":3}
```

This opens/reuses a room without inventing a blank message. To send the question in the same request:

```json
{"title":"Women","video_id":3,"message":"Please explain this lesson"}
```

Use `body`, `text`, `message`, or `question` for text, and `subject` or `title` for a new generic conversation's topic. Fields may be top-level, under `farmer_support`, `chat_message`, or a nested `message` object. A new generic room requires a subject/title. Existing rooms are reused even if the app opens them repeatedly. Text is limited to 5,000 characters, topics to 300.

Success (201):

```json
{"success":true,"chatroom":{"id":7,"subject":"Women","pending_messages_count":1,"unread_replies_count":0,"reply_pending":true},"message":{"id":20,"sender_type":"farmer","body":"Please explain this lesson","attachments":[]}}
```

The room object also includes state, last-message preview, source context and timestamps. Each message retains its own topic and FAQ/video context, even when different topics share a room.

## Photo and voice uploads

Message `body` supports normal UTF-8 text and emoji (for example `🙏🌾✅`).
The same Unicode text is returned unchanged by the farmer chat API, including
when it is sent together with a voice or photo upload as multipart form data.

Use `multipart/form-data` for files. Let the HTTP client generate its boundary; do not force `application/json`. Supported fields:

- Multiple files: `attachments[]`, `files[]`, `images[]`.
- Single photo: `image` or `image_file`.
- Single voice/audio: `audio`, `audio_file`, `voice`, `voice_note`, `voice_file`.
- Generic single file: `attachment` or `file`.

These must contain actual file bytes. A local phone URI, base64 text, public URL or filename is not an upload. Remote `media_url`/`image_url`/`audio_url` strings are rejected rather than silently creating a message without its file. An explicitly declared image/voice message with no attachment returns a clear 422 error.

```bash
curl -X POST "$BASE_URL/api/v1/farmer/chatrooms/7/messages" \
  -H "Authorization: Bearer $FARMER_TOKEN" \
  -F 'message=Please check my crop' \
  -F 'image_file=@crop.jpg;type=image/jpeg' \
  -F 'voice_note=@voice.m4a;type=audio/mp4'
```

Photo-only and voice-only messages are valid. Maximum 5 files per message, 10 MB per file. Allowed images: JPEG, PNG, WebP, GIF. Audio: MP3, M4A/MP4, AAC, Ogg, WAV, WebM, AMR, 3GP. Native browser playback depends on codec; prefer M4A/MP3/WAV/WebM. The reverse proxy must allow the intended total upload size (about 51 MB for five maximum-size files).

Message responses contain `body`, sender, topic/source context and:

```json
{"attachments":[{"id":4,"kind":"image","filename":"crop.jpg","content_type":"image/jpeg","byte_size":12345,"url":"https://your-host/api/v1/farmer/chatrooms/7/messages/20/attachments/4"}],"image_url":"https://your-host/api/v1/farmer/chatrooms/7/messages/20/attachments/4","audio_url":null}
```

`image_url` and `audio_url` provide the first respective attachment as a convenience. All download URLs require the farmer Bearer header. Configure the mobile image loader to send it. For audio, download with authentication to an app-private file and play that local file if the player cannot send headers. Another farmer receives 404 even with the room/message/file IDs. Staff see photos and audio controls directly through their web session.

## Staff reply and mobile receipt

Select a farmer on the left, inspect the full conversation, type text and/or choose photo/audio files, then Send Reply. Staff POST `/farmer-chatrooms/:id/reply` uses multipart data and `Accept: application/json`; success returns `success`, `message_id` and canonical `chatroom_id`. Draft text/files are retained on errors. Reply content is immediately available to the owning farmer through either timeline GET endpoint, including through old aliased room IDs.

The mobile client must fetch the chat while it is open (for example every five seconds), on app resume and after a reply notification. Polling only `/farmer/news` and `/farmer/videos` cannot display chat replies. The backend cannot make a mobile screen refresh if the client never requests its chat.

Committed staff replies queue `FarmerChatReplyPushJob`, targeted only at the conversation owner's currently registered devices. Configure Firebase, run the job worker, and register the device through the existing `/api/v1/farmer/devices` endpoint after login. Handle notification data:

```json
{"type":"chat_reply","id":"7","chatroom_id":"7","message_id":"20","deep_link":"farmer://chatrooms/7"}
```

Notifications contain no private answer text. Delivery attempts are recorded in `farmer_push_messages`. Missing device registration or push failure never removes a saved reply. The web label Saved in farmer's chat confirms storage, not that the phone fetched or read it.

## Errors and verification

401: invalid/missing farmer token. 404: inaccessible room/content/file. 422: invalid/oversized/empty message or unsupported/missing file. Errors include `success:false`, a readable `message`, and validation `errors` where applicable. The supplied production-log excerpt shows successful text submission and one immediate chat GET; it does not show a chat media upload or later chat polling, so it cannot establish successful photo/voice transmission or automatic mobile refresh.

Local automated checks cover duplicate merge with media preservation, old room links, repeated opens, pending counts, initial/latest history, private media downloads, FAQ/video context, staff replies and targeted notifications. Actual phone behavior still depends on the client following this contract.

## Delete for everyone

Like WhatsApp's "Delete for everyone".

- Farmer deletes their own message:

  ```
  DELETE /api/v1/farmer/chatrooms/:id/messages/:message_id
  Authorization: Bearer <farmer_token>
  ```

  200 returns the message as deleted. A farmer can delete only messages they
  sent (`403` for a support message).
- Support staff delete from the web Farmer Chatroom (🗑 Delete for everyone).
  Admins and moderators can delete any message, including a farmer's.

A deleted message stays in the timeline with `"deleted": true`,
`"body": "🚫 Ye message delete kar diya gaya"`, `"deleted_by": "farmer"|"staff"`
and no attachments; its text and files are removed from the server and it
leaves the public section. Every message now has a `deleted` flag.

Timeline responses (`GET /api/v1/farmer/chat`, `/chatrooms/:id`) include
`deleted_message_ids` (latest 200). While a chat is open, replace any shown
message whose id is in that list with the deleted text.

## Reply to a particular message

Like WhatsApp's swipe-to-reply. When sending a message
(`POST /api/v1/farmer/chatrooms/:id/messages`, or the open/reuse endpoint),
add `reply_to_id` with the id of the message being answered (it must be in
the same chat; another chat's message returns `422`).

Every message now has `reply_to`: `null`, or the quoted message:

```json
"reply_to": { "id": 20, "sender_type": "staff", "sender_name": "Support",
              "kind": "text", "preview": "Neem ka spray karein.", "deleted": false }
```

`kind` is `text`, `image`, `audio` or `deleted`; `preview` is a short text
("📷 Photo" / "🎙️ Voice message" for files). Show it as a quote above the
message; tapping it can scroll to the message with that `id`. Support staff
reply to a particular message from the web Farmer Chatroom (↩ Reply).

## Edit a message

Like WhatsApp's edit. A farmer can change the text of their own message:

```
PATCH /api/v1/farmer/chatrooms/:id/messages/:message_id
Authorization: Bearer <farmer_token>
Content-Type: application/json

{ "body": "Gehun mein keeda lag gaya" }
```

200 returns the message with the new `body`, `"edited": true` and
`edited_at`. A support message returns `403`; an empty text or a deleted
message `422`; a blocked farmer `403` (`"error": "blocked"`). Photos and
voice notes cannot be changed, only the text (caption).

Every message now has `"edited": true|false` and `edited_at`. Show
"edited" next to the time when `edited` is true. Moderators can edit
messages from the web Farmer Chatroom (⋮ → Edit).

Timeline responses include `edited_messages` (latest 200 edits):
`[{ "id": 20, "body": "new text", "edited_at": "..." }]`. While a chat is
open, update the text of any shown message in that list and mark it edited.
If a public message is edited, the public section shows the new text too.
