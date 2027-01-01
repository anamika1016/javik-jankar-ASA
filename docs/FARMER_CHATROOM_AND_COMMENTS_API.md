# Farmer Chatroom and Comments API

Farmer Chatroom and Farmer Comments are separate systems. A Chatroom request
creates only a `FarmerChatMessage`; a Comment request creates only a
`FarmerComment`. Neither API mirrors records into the other system.

## 1. Farmer Chatroom API

All endpoints require the farmer login token:

`Authorization: Bearer <farmer_token>`

| Method | Endpoint | Purpose |
|---|---|---|
| `POST` | `/api/v1/farmer/chatrooms` | Open/reuse the farmer's private chatroom and optionally send a message |
| `GET` | `/api/v1/farmer/chatrooms` | Get the farmer's chatroom |
| `GET` | `/api/v1/farmer/chatrooms/:id` | Get the private chat timeline |
| `GET` | `/api/v1/farmer/chatrooms/:id/messages` | Get the private chat timeline |
| `POST` | `/api/v1/farmer/chatrooms/:id/messages` | Send a private text/photo/voice message |
| `PATCH` | `/api/v1/farmer/chatrooms/:id/messages/:message_id` | Edit an allowed message |
| `DELETE` | `/api/v1/farmer/chatrooms/:id/messages/:message_id` | Delete a message for everyone |

Chatroom messages are never returned by the Comments API.

## 2. Farmer Comments API

| Method | Endpoint | Purpose |
|---|---|---|
| `GET` | `/api/v1/farmer/comments` | Get public comments |
| `GET` | `/api/v1/farmer/comments?video_id=4` | Get comments for one video |
| `GET` | `/api/v1/farmer/comments?news_id=4` | Get comments for one news item |
| `GET` | `/api/v1/farmer/comments?faq_id=4` | Get comments for one FAQ |
| `POST` | `/api/v1/farmer/comments` | Create a private comment pending admin approval |
| `POST` | `/api/v1/farmer/videos/:video_id/comments` | Create a private video comment |
| `PATCH` | `/api/v1/farmer/comments/:id` | Edit the farmer's own comment |
| `DELETE` | `/api/v1/farmer/comments/:id` | Delete the farmer's own comment |
| `DELETE` | `/api/v1/farmer/comments` | Delete all of the farmer's comments |

Create example:

```http
POST /api/v1/farmer/videos/4/comments
Authorization: Bearer <farmer_token>
Content-Type: application/json

{"body":"Is video ke baare mein mera sawaal hai"}
```

The response has `comment.visibility: "private"` and
`comment.status: "Private (pending review)"`. It has no chat message ID.
The comment becomes visible to other farmers only after an admin publishes it.

Admin moderation is performed in the web Public Posts screen:

- Make Public: publishes one comment
- Make Private: hides one published comment
- Make all public: publishes all pending comments
- Edit/Delete: changes or removes one comment
- Block Farmer: prevents that farmer from creating comments

