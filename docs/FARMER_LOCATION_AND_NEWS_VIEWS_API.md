# Farmer entry locations and News Views

The FCO/TO removal is limited to the requested News, Videos, Video Views, News Views, FAQ, Chatroom and Public Posts screens. Farmer 360 Details, Farmer App Logins and Bank Verifications keep their original FCO/TO display. FCO and TO also remain available in the wider location service.

## Entry forms

News, Videos and FAQ forms dynamically load State → District → Block → Gram Panchayat → Village. FCO and TO are not form fields on these screens. The remaining choices use the same remote location sources and dependent parent matching as before.

The existing create/update routes store these fields in the record:

| Form | Parameter scope |
| --- | --- |
| `/farmer-news` | `farmer_news_item` |
| `/farmer-videos` | `farmer_video` |
| `/farmer-faqs` | `farmer_faq` |

Fields: `state_id`, `district_name`, `block_name`, `gram_panchayat_name`, `village_name`. State uses its existing ASA ID; remaining dropdown values are names. Empty values clear the saved field. Existing FCO/TO columns are left unchanged in storage but are not editable on these forms.

`GET /farmer-locations` supplies dependent dropdown choices and requires a staff web session. It accepts the preceding location selections and returns `{ "success": true, "options": { "district_name": [["Dhar", "Dhar"]], ... } }`. This lookup is used only by entry forms; it is not a top-of-page filter or farmer administration API.

News, Videos and FAQ entry lists display the saved location details without FCO/TO. The requested Chatroom, Public Posts, Video Views and News Views displays likewise stop at Village. Login and Bank Verification displays are unchanged.

## Farmer News and Video visibility

GET /api/v1/farmer/news and GET /api/v1/farmer/videos match every selected level against the logged-in farmer:

- A selected State must match state_id.
- Selected District, Block, Gram Panchayat and Village must match the farmer's saved names.
- A blank level means All at that level.

Therefore an item targeted to a specific State/District/Block/Gram Panchayat/Village is returned only to a farmer at that location. An item published with all location levels blank is returned to all farmers. The same visibility check is used when reporting a News/Video view or opening its related public context.

## News Views (retained as requested)

Staff page: `/news-views`; Excel export: `/news-views/export`. Tabs: `tab=news`, `tab=farmers`, `tab=views`. Existing report controls are `news_id`, `from`, `to`, `q`, and `page`. No new location filters are added.

The farmer app reports an actual news detail opening:

```http
POST /api/v1/farmer/news/:news_id/views
Authorization: Bearer <farmer_token>
Content-Type: application/json
```

```json
{"session_id":"new-uuid-per-opening","device":"Redmi Note 12","app_version":"1.2.0"}
```

Device and app version are optional. Reuse the same session ID for retries and a new ID for another opening. Repeated reports do not increase the count. The server sets the view timestamp.

```json
{"success":true,"view_id":42,"viewed_at":"2026-12-24T10:30:00.000Z"}
```

Missing/oversized session ID: `422`; session reused for another news item: `409`; missing/invalid farmer token: `401`; unavailable, future, inactive or location-mismatched news: `404`.

Counts begin when the app integrates this call. Historical openings cannot be reconstructed. News readership requires admin access, the Farmer News permission, or the News Views permission.

Deploy and apply migrations `20261224130000` and `20261224150000` before using the new stored fields and News Views table. No compatibility change to Video Views is part of this update.
