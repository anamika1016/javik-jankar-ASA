# Farmer entry locations and News Views

The location change is limited to entry forms and their lists. Existing top filters, farmer feed visibility, public-post APIs, bank verification APIs, and notification recipient selection keep their previous behavior.

## Entry forms

News, Videos and FAQ forms dynamically load State → District → Block → Gram Panchayat → Village → FCO → TO Name. All choices use the same remote sources as Target Mapping: `OfficeTerritoryDirectory.items` (`get_office_detail_list`) for State, Gram Panchayat, FCO and TO; `district_all?state_id=...` and `block_all?district_id=...` for exact parent-scoped District and Block choices; `vill_all?block_id=...` for Village. Gram Panchayat filtering uses the API's `gram_panchayat_id`. FCO and TO use the API office categories and parent IDs, including office names that do not contain “FCO” or “TO”. No local location-master, Office Setup, or farmer-login fallback is mixed into these choices. The shared Office List service retains its existing fresh/stale API cache behavior.

The existing create/update routes store these fields in the record:

| Form | Parameter scope |
| --- | --- |
| `/farmer-news` | `farmer_news_item` |
| `/farmer-videos` | `farmer_video` |
| `/farmer-faqs` | `farmer_faq` |

Fields: `state_id`, `district_name`, `block_name`, `gram_panchayat_name`, `village_name`, `fco_name`, `to_name`. State uses its existing ASA ID; remaining dropdown values are names. Empty values clear the saved field. Saving location fields does not add feed or push restrictions beyond the existing state behavior.

`GET /farmer-locations` supplies dependent dropdown choices and requires a staff web session. It accepts the preceding location selections and returns `{ "success": true, "options": { "district_name": [["Dhar", "Dhar"]], ... } }`. This lookup is used only by entry forms; it is not a top-of-page filter or farmer administration API.

Entry lists display the saved location details. Read-only Login, Bank Verification, Chatroom, Public Posts and Video Views lists show location data from the associated farmer profile; no artificial entry form was added to these reports.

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

Missing/oversized session ID: `422`; session reused for another news item: `409`; missing/invalid farmer token: `401`; unavailable, future, inactive or inaccessible-state news: `404`. Other location fields do not restrict news access.

Counts begin when the app integrates this call. Historical openings cannot be reconstructed. News readership requires admin access, the Farmer News permission, or the News Views permission.

Deploy and apply migrations `20261224130000` and `20261224150000` before using the new stored fields and News Views table. No compatibility change to Video Views is part of this update.
