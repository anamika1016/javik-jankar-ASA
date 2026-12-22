# Farmer 360 FAQ and state-wise support chat

Web screens under Farmer 360:
- `/farmer-faqs`: publish question/answer for a state or All States, deactivate and delete.
- `/farmer-chatrooms`: filter farmer queries by state, open a thread, reply, close or reopen.

The chat is a private farmer/support conversation, grouped by the farmer's state. Farmers cannot view or post in another farmer's conversation. State and farmer identity come from the authenticated profile, never the request body. A missing state does not block a query: it is saved with a null state_id and remains visible to support under All States or the State unavailable filter. Existing farmer sessions can submit without logging in again. The web screens require the existing staff session. Sidebar permissions use `farmer-faq` and `farmer-chatroom`.

## App authentication

Use the farmer token returned by `POST /api/v1/farmer/login/otp/verify`:

```http
Authorization: Bearer <farmer_token>
Content-Type: application/json
```

## Endpoints

| Method | Path | Purpose / body |
|---|---|---|
| GET | `/api/v1/farmer/faqs` | Active published FAQs for own state + All States |
| GET | `/api/v1/farmer/chatrooms` | Own queries, newest first |
| POST | `/api/v1/farmer/chatrooms` | Create query: `{"subject":"Seed query","body":"When should I sow?"}` |
| GET | `/api/v1/farmer/chatrooms/:id` | Thread details and messages, oldest first |
| POST | `/api/v1/farmer/chatrooms/:id/messages` | Send message: `{"body":"Please explain further"}` |

FAQ and query lists return up to 50 items. Pass `before_id` using `next_before_id` to load the next page; stop when an empty array is returned. Messages return up to 100 items; pass `after_id` using `next_after_id` to load subsequent messages. Keep the last received cursor when a poll returns no messages. Poll the thread endpoint while the chat screen is open (for example every 5 seconds); WebSocket delivery and push notifications are not part of this feature.

FAQ response:

```json
{"success":true,"state_id":"1","faqs":[{"id":12,"question":"How do I contact support?","answer":"Open Chatroom and submit your query.","state_id":null,"state":"All States","for_all_states":true}],"next_before_id":12}
```

Create-query response (201):

```json
{"success":true,"chatroom":{"id":7,"subject":"Seed query","state_id":"1","state_name":"Madhya Pradesh","status":"Open","created_at":"...","updated_at":"..."}}
```

Thread response (200):

```json
{"success":true,"chatroom":{"id":7,"subject":"Seed query","state_id":"1","state_name":"Madhya Pradesh","status":"Open","created_at":"...","updated_at":"..."},"messages":[{"id":20,"sender_type":"staff","sender_name":"Support","body":"Please share the crop name.","created_at":"..."}],"next_after_id":20}
```

Send-message response (201) includes `success` and `message` with `id`, `sender_type`, `sender_name`, `body`, `created_at`.

Errors: 401 for missing/invalid farmer token; 404 for a missing or inaccessible thread; 422 for blank/oversized content or a closed thread. Limits: question/subject 300 characters, FAQ answer 10,000, message 5,000. An empty initial message never creates a conversation.

## Setup

Run `bin/rails db:migrate` in the target environment before using these screens/endpoints. Run `bin/rails test test/integration/farmer_support_test.rb test/integration/farmer_feed_test.rb` to verify support and existing farmer feeds. This repository change supplies the backend and web support screens; the separate mobile application must integrate the endpoints above.

## FAQ/video questions and the support inbox

Questions about an FAQ or lesson use the same private chatroom and reply APIs:

- `POST /api/v1/farmer/faqs/:faq_id/questions` with `{"body":"Please explain this answer"}`.
- `POST /api/v1/farmer/videos/:video_id/questions` with `{"body":"Question about this lesson"}`.
- Alternatively, `POST /api/v1/farmer/chatrooms` accepts `faq_id` or `video_id` alongside `body`. `subject` is optional when content is supplied; it defaults to the content title.

Only active, published content visible to the signed-in farmer can be referenced. All States FAQ/video questions work even when the farmer has no state. A query without content uses the existing required `subject` and `body`.

The response contains the conversation `id`, `source_type`, `source_id`, `source_title`, `last_sender_type`, `last_message_preview`, and `reply_pending`. Save that conversation id in the app; read answers through `GET /api/v1/farmer/chatrooms/:id` and send follow-ups through `POST /api/v1/farmer/chatrooms/:id/messages`.

Staff workflow: Farmer FAQ → Open farmer questions, or Farmer Chatroom → Reply pending → Open & Reply → type an answer → Send Reply. The farmer reads that reply in the same app conversation. A follow-up marks the thread Reply pending again. Inbox and conversation messages refresh every five seconds in the web UI without replacing the reply form. Published FAQ answers are shared reference content; individual farmer questions and replies are private conversations.

The mobile client must call these backend endpoints; a question saved only on the phone cannot appear in the support inbox. These changes do not add notification delivery for replies.
