# Training Form API — Android / React Native

Web screen: <https://jj.asaindia.org/modules/training-form>
Module slug: `training-form`
Base URL: `https://jj.asaindia.org`

All endpoints are JSON. Every endpoint below needs a login token.

---

## 1. Authentication

### Jeevika Jankar login

```
POST /api/v1/jeevika-jankar-login
Content-Type: application/json

{ "login": "<user_name>", "password": "<password>" }
```

### Staff / Admin login

```
POST /api/v1/login
Content-Type: application/json

{ "login": "<user_name>", "password": "<password>" }
```

Both return the same shape — HTTP `200`:

```json
{
  "success": true,
  "message": "Jeevika Jankar logged in successfully.",
  "token": "<token>",
  "user": { "...": "signed-in user payload" }
}
```

Send the token as a header on every request:

```
Authorization: Bearer <token>
```

A `?token=<token>` query parameter also works if the header is inconvenient.

Wrong credentials, or a missing/expired token → HTTP `401`:

```json
{ "success": false, "message": "Unauthorized. Please login again." }
```

### Jeevika Jankar agreement gate

A JJ who has not accepted the agreement cannot log in — HTTP `403`:

```json
{
  "success": false,
  "error": "agreement_required",
  "message": "Please accept the VRP agreement on the web portal before using the app."
}
```

Check for `error == "agreement_required"` and send the user to the agreement
screen: `GET /api/v1/jeevika-jankar-agreement` to read it,
`POST /api/v1/jeevika-jankar-agreement` to accept. Then log in again.

`GET /api/v1/me` returns the current user payload for an existing token.

---

## 2. Endpoint list

| # | Method | Path | Purpose |
|---|--------|------|---------|
| 1 | GET | `/api/v1/training-forms/form-data` | **One call that builds the whole form** (recommended) |
| 2 | GET | `/api/v1/training-forms/form-options` | Raw dropdown options + target mappings |
| 3 | GET | `/api/v1/training-forms/months` | Month dropdown only |
| 4 | GET | `/api/v1/training-forms/mapped-farmers` | All mapped farmers, with completed/available flag |
| 5 | GET | `/api/v1/training-forms/farmers` | Only the farmers still pending |
| 6 | POST | `/api/v1/training-forms` | Save a new training record |
| 7 | GET | `/api/v1/training-forms` | Saved records list |
| 8 | GET | `/api/v1/training-forms/:id` | One saved record |
| 9 | GET | `/api/v1/training-forms/:id/photos` | Photo URLs of one record |

Alternate paths (same controller, same response):

```
/api/v1/training-form-list
/api/v1/training-form-list/form-data
/api/v1/training-form-list/form-options
/api/v1/training-form-list/months
/api/v1/training-form-list/farmers
/api/v1/training-form-list/mapped-farmers
/api/v1/training-form-list/:id
/api/v1/training-form-list/:id/photos
```

An **edit** uses `/api/v1/farmer-trainings/:id` with `PATCH` (see section 8).

---

## 2a. `GET /training-forms/form-options` — raw options

Takes the same filter params as `form-data`. Everything is wrapped in a single
**`options`** object — note the extra nesting:

```json
{
  "success": true,
  "options": {
    "form_fields":      [ ... ],
    "autofill":         { ... },
    "current_vrp":      { ... },
    "months":           ["September", "October", "November", "December"],
    "target_mappings":  [ ... ],
    "people_options":   { ... },
    "training_methods": [
      "General Training/Meeting",
      "Input Demo INM",
      "Input Demo PM",
      "FFS"
    ]
  }
}
```

### `options.autofill` — the prefilled values

14 keys, always present (a key is an empty string when there is nothing to
fill):

| Key | Filled from |
|-----|-------------|
| `jeevika_jankar_id` | signed-in JJ's id — `null` for a staff/admin login |
| `jeevika_jankar_name` | JJ name, else the signed-in user's name |
| `contact_number` | JJ mobile, last 10 digits |
| `department` | JJ's FCO office |
| `fco_name` | same as `department` |
| `trainee_department` | same as `department` |
| `trainer_name` | JJ name, else signed-in user's name |
| `trainer_contact` | same as `contact_number` |
| `cluster_coordinator_name` | JJ's cluster incharge |
| `internal_trainer_name_1` | same as `cluster_coordinator_name` |
| `agronomist_name` | the JJ's "referred by" name |
| `internal_trainer_name_2` | same as `agronomist_name` |
| `papl_staff_name` | signed-in user's name / username |
| `main_activity_type` | always `"Training"` |

> **`financial_year` is NOT in `autofill`.** If the app needs to show a
> financial year on the form, it has to compute it from the training date
> itself — the API does not send one.

Pairs like `department`/`fco_name`/`trainee_department` are the same value under
the different names the older and newer forms use. Send back whichever one you
like; the server keeps them in step.

**Autofill depends on who is logged in.** For a Jeevika Jankar login the values
come from that JJ's record. For a staff/admin login there is no JJ, so
`jeevika_jankar_id` is `null` and the name/contact fall back to the staff user.

### `options.form_fields`

An array describing each field, so the app can render the form from the server:

```json
{
  "key": "month",
  "label": "Month",
  "type": "select",
  "options_key": "months",
  "required": true,
  "readonly": false,
  "multiple": false
}
```

`options_key` names which list under `options` fills the dropdown — e.g.
`"months"` → `options.months`. `readonly: true` fields are filled by the server
from the target mapping; show them disabled. `accept` appears on file fields.

### `options.people_options`

```json
{
  "cluster_coordinators": ["N/A", "Dolamani  Karuan"],
  "agronomists": ["N/A", "Vedantika Sadangi"],
  "papl_staff": ["N/A", "..."]
}
```

---

## 3. `GET /training-forms/form-data` — build the form

This is the endpoint to use. One call returns the dropdowns, the target
mappings, the autofilled fields and the farmer list. Unlike `form-options`,
the keys are **not** nested under `options` (except the dropdown lists).

### Query parameters (all optional, used as filters)

| Param | Meaning |
|-------|---------|
| `month` | e.g. `December` |
| `target_mapping_id` | once a target is chosen, pass it — see below |
| `fco_id` / `fco_name` | FCO office (`fpo_id` / `fpo_name` also accepted) |
| `ics` | ICS name (`ics_name` also accepted) |
| `village` | village name (`village_name` also accepted) |
| `main_activity` | main activity / training topic |
| `sub_activity` | sub activity / training subject |
| `main_activity_type` | normally `Training` |
| `record_id` | **when editing** — pass the record id being edited |

### Response

```json
{
  "success": true,
  "message": "Farmer Training form data fetched successfully.",
  "filters": { "month": "December", "ics": null, "village": null },
  "form_fields": [ ... ],
  "current_vrp": { "value": "327", "label": "ARUN MAJHI",
                   "contact_number": "7681045610", "department": "FCO-Bhawanipatna" },
  "autofill": { ... },
  "people_options": { ... },
  "options": {
    "months":           ["December"],
    "fcos":             [{ "id": "15", "name": "Bhawanipatna - FCO" }],
    "fpos":             [{ "id": "15", "name": "Bhawanipatna - FCO" }],
    "ics":              ["Lanjigarh"],
    "villages":         ["Durvata, Kothasama, Madibandha"],
    "main_activities":  ["RPLC Extension"],
    "sub_activities":   ["Farmer's Training_Decent work"],
    "training_methods": ["General Training/Meeting", "Input Demo INM",
                         "Input Demo PM", "FFS"]
  },
  "target_mappings": [
    {
      "target_mapping_id": "2434",
      "vrp_id": "327",
      "jeevika_jankar_name": "ARUN MAJHI",
      "contact_number": "7681045610",
      "fco_id": "15",
      "fco_name": "Bhawanipatna - FCO",
      "fpo_id": "15",
      "fpo_name": "Bhawanipatna - FCO",
      "department": "FCO-Bhawanipatna",
      "month": "December",
      "ics": "Lanjigarh",
      "village": "Durvata, Kothasama, Madibandha",
      "main_activity_type": "Training",
      "main_activity": "RPLC Extension",
      "sub_activity": "Farmer's Training_Decent work",
      "new_farmer_target": false,
      "completed_farmer_ids": [],
      "farmers": [ ... ]
    }
  ],
  "farmers":               [ ... ],
  "available_farmers":     [ ... ],
  "target_farmers":        [ ... ],
  "other_village_farmers": [ ... ],
  "farmer_count": 48,
  "available_farmer_count": 37
}
```

When `target_mapping_id` **is** sent, each entry in `target_mappings` also
carries `available_farmers`, `target_farmers` and `other_village_farmers` —
the same lists as at the top level.

### Only Training targets are returned

`target_mappings` holds Training activities only — `main_activity_type` is
always `"Training"`. Targets set up as an Other type (ICS-Doc, ASA 360,
Farmers WhatsApp Groups, and so on) belong to the Other Target screens and are
not offered here, exactly as on the web form. `options.months` follows the same
rule: a month that holds nothing but Other targets is not listed.

The one exception is an edit — pass `record_id=<id>` and the target that record
is already saved against stays on the list even if it is an Other target, so an
older record can still be edited.

### Important: two-step flow

**A Jeevika Jankar can have more than one target assigned for the same month.**
Do not auto-pick the first one.

1. Call `form-data` **without** `target_mapping_id`. Show
   `target_mappings` to the user as a picker (label it with
   month + main activity + sub activity + village).
2. When the user picks one, call `form-data` **again with**
   `target_mapping_id=<chosen id>`.

The second call matters — it changes what you get back:

| | without `target_mapping_id` | with `target_mapping_id` |
|---|---|---|
| `farmers` | mapped farmers of all targets, **no `is_target` field** | live farmers of that one target, **with `is_target`** |
| `target_farmers` | `[]` | farmers of the target's own village |
| `other_village_farmers` | `[]` | farmers from other villages |
| `available_farmers` | mapped minus completed | live minus completed |

When editing an existing record, preselect the picker from the record's saved
`target_mapping_id` — **never** overwrite it with the first item in the list,
or the edit will be moved onto a different target.

### Farmer object fields

> The name field is **`farmer_name`**, not `name`.

| Field | Meaning |
|-------|---------|
| `id` | farmer id (string) — this is what goes into `selected_farmer_ids` |
| `farmer_name` | farmer name; falls back to `"Farmer #<id>"` |
| `village_name` | village |
| `father_name` | father's name |
| `tracenet_no` | Tracenet number |
| `mobile_no` | mobile number |
| `khasara_no` | khasara number |
| `is_target` | `true` = farmer of this target's own village, `false` = other village |
| `in_target` | same as `is_target`, added by `form-data` only |

`is_target` / `in_target` are present only when the list came from a specific
target — i.e. `form-data` **with** `target_mapping_id`, or the
`mapped-farmers` / `farmers` endpoints. The `farmers` array inside
`target_mappings` on a no-filter `form-data` call does **not** have them.

Farmers are returned sorted: target-village farmers first, then by name.

Lists to use:

- `available_farmers` — farmers **not yet** trained this month for this
  activity. **Show these as selectable.**
- `completed_farmer_ids` — already done this month. Must be excluded, or the
  save fails.
- `target_farmers` / `other_village_farmers` — split of `farmers` by
  `is_target`, useful for a grouped UI.

**When editing**, pass `record_id=<id>` so the record's own farmers stay
available and stay checked. Without it they appear as "already completed".

> A target can cover several villages at once — `village` then reads
> `"Durvata, Kothasama, Madibandha"`. Use `form-data?target_mapping_id=...`
> or `mapped-farmers` to list its farmers; those resolve every village in the
> group.

---

## 4. `GET /training-forms/mapped-farmers` — farmer list on its own

Same filter params as `form-data` (`month`, `ics`, `village`,
`main_activity`, `sub_activity`, `fco_id`, `fco_name`, `fpo_id`, `fpo_name`).

```json
{
  "success": true,
  "message": "Mapped Farmer list fetched successfully.",
  "filters": { "...": "echo of what was sent" },
  "target_mapping_ids": ["2434"],
  "mapped_farmers": [
    {
      "id": "50211",
      "farmer_name": "Abhi shabar",
      "village_name": "Kiding",
      "father_name": "Tik shabar",
      "tracenet_no": "404908973814",
      "mobile_no": "0",
      "khasara_no": "",
      "is_target": true,
      "is_completed": false,
      "is_available": true
    }
  ],
  "count": 48,
  "available_count": 37,
  "completed_count": 11,
  "target_farmer_count": 45,
  "other_village_farmer_count": 3
}
```

`GET /training-forms/farmers` is the same data already filtered to available
farmers only, under the key `farmers`.

> **Performance note:** this list is built from an external farmer API, so the
> first call for a village can take several seconds. Cache it on the device for
> the duration of the form and show a loader. Do not call it on every keystroke.

---

## 5. `GET /training-forms/months`

```json
{
  "success": true,
  "message": "Farmer Training months fetched successfully.",
  "months": [{ "id": "December", "name": "December" }],
  "count": 1
}
```

---

## 6. `POST /training-forms` — save

Send either `multipart/form-data` (needed for photos) or `application/json`.

Fields may be sent flat, or wrapped in `training_form` / `farmer_training` /
`module_record`. Flat is simplest.

### Required fields

| Field | Label on the web form |
|-------|----------------------|
| `month` | Month |
| `ics_block` | ICS Name (`ics_name` also accepted) |
| `gram_name` | Village Name (`village_name` also accepted) |
| `fco_name` | FCO Name (`trainee_department` also accepted) |
| `trainer_name` | Trainer Name |
| `trainer_contact` | Trainer Contact |
| `training_date` | Training Date (`YYYY-MM-DD`) |
| `training_location` | Training Location |
| `main_activity` | Main Major Work Indicator (`training_topic` also accepted) |
| `sub_activity` | Sub Major Work Indicator (`training_subject` also accepted) |
| `training_method` | Training Method |
| `training_description` | Training Description |
| `male_count` | Male Count (whole number) |
| `female_count` | Female Count (whole number) |
| `next_farmer_training_date` | Next Farmer Training Date |
| `training_register_upload` | Evidence/Documentation Pdf |
| `selected_farmer_ids` | array of farmer ids — at least one |
| `target_mapping_id` | the target picked in step 3 |

### Other accepted fields

`cluster_coordinator_name` (= `internal_trainer_name_1`),
`agronomist_name` (= `internal_trainer_name_2`),
`papl_staff_name`, `external_input` (Internal Inspector Name),
`other_farmer_count`, `main_activity_type` (defaults to `Training`).

### Photo upload fields

```
training_photo_upload_with_geo_tag   Training Photo Upload with Geo Tag
photo_front_view                     Opening/Introduction Photo - Trainer
photo_back_view                      Training Major Work Indicator Photo
photo_close_up_view                  Farmer Interaction Photo
photo_long_shot                      Wide Group Photo
```

Limits: max **5 MB** per photo; allowed types `image/jpeg`, `image/png`,
`image/webp`, `image/heic`, `image/heif`. All five accept multiple files.
`training_register_upload` accepts `application/pdf` only.

### Fields the server fills in — do not rely on what you send

These are rewritten from the chosen target mapping on every save, which is why
the web form shows them read-only:

- `jeevika_jankar_id`, `jeevika_jankar_name`, `jeevika_jankar_contact`
- `trainer_name`, `trainer_contact` (taken from the Jeevika Jankar of the target)
- `main_activity_type`
- `selected_farmer_names`, `farmer_count`, `total_farmer_count`
  (both counts are derived from `selected_farmer_ids`)
- `created_by_id`, `created_by_type` (from the token — cannot be set by the caller)

### Example

```
POST /api/v1/training-forms
Authorization: Bearer <token>
Content-Type: multipart/form-data

month=December
ics_block=Lanjigarh
gram_name=Durvata, Kothasama, Madibandha
fco_name=FCO-Bhawanipatna
trainer_name=ARUN MAJHI
trainer_contact=7681045610
training_date=2026-12-10
training_location=Gram Panchayat Bhavan
main_activity=RPLC Extension
sub_activity=Farmer's Training_Decent work
training_method=General Training/Meeting
training_description=Decent work training conducted
male_count=18
female_count=13
next_farmer_training_date=2027-01-15
target_mapping_id=2434
selected_farmer_ids[]=50211
selected_farmer_ids[]=50238
training_register_upload=@register.pdf
photo_front_view=@front.jpg
```

### Success — HTTP `201`

```json
{
  "success": true,
  "message": "Training Form saved successfully.",
  "training_form": {
    "id": 4821,
    "module_slug": "training-form",
    "created_at": "2026-12-10T11:02:14.000Z",
    "updated_at": "2026-12-10T11:02:14.000Z",
    "photo_count": 2,
    "data": { "...": "every saved field" }
  }
}
```

On `/api/v1/training-forms` the record key is `training_form`;
on `/api/v1/farmer-trainings` it is `farmer_training`. Read whichever key your
chosen path returns.

### Failure — HTTP `422`

```json
{
  "success": false,
  "message": "Training Form save failed.",
  "errors": [
    "Month required hai.",
    "Target Farmers select karein.",
    "AFL Farmer Count selected farmers ke count ke equal hona chahiye."
  ]
}
```

Show `errors` to the user as-is — they are already in the wording the field
staff know. Missing required fields read `"<Label> required hai."`. Other
messages you may hit:

- `Selected farmer(s) already completed this training for the month. Select pending target farmers.`
  → a farmer in `completed_farmer_ids` was selected. Refresh the farmer list.
- `Male Count valid whole number hona chahiye.`
- `Female Count valid whole number hona chahiye.`

---

## 7. `GET /training-forms` — saved records

```json
{
  "success": true,
  "message": "Training Form list fetched successfully.",
  "training_forms": [
    {
      "id": 4821,
      "module_slug": "training-form",
      "created_at": "2026-12-10T11:02:14.000Z",
      "updated_at": "2026-12-10T11:02:14.000Z",
      "photo_count": 2,
      "data": { "...": "all saved fields" }
    }
  ],
  "count": 99
}
```

Notes:

- Returns the newest **100** rows, then collapses rows that belong to the same
  training session — matching the web Training Form List exactly.
- A Jeevika Jankar sees only their own records. Staff see their office's.
  Admin sees all. This is enforced server-side; no client filtering needed.

`GET /training-forms/:id` returns one record under `training_form`, or:

```json
{ "success": false, "message": "Training Form record not found." }
```
→ HTTP `404` (also returned when the record exists but is not visible to this login)

---

## 8. `PATCH /farmer-trainings/:id` — edit

Edits go through the `farmer-trainings` path:

```
PATCH /api/v1/farmer-trainings/4821
Authorization: Bearer <token>
Content-Type: application/json

{ "male_count": "20", "female_count": "15" }
```

Send **only the fields that changed** — anything left out keeps its saved
value, photos above all.

### Saved directly — HTTP `200`

```json
{
  "success": true,
  "pending_approval": false,
  "message": "Farmer Training Form updated successfully.",
  "ignored_fields": [],
  "farmer_training": { "...": "updated record" }
}
```

If some fields could not be changed (they belong to the Jeevika Jankar or the
mapped target):

```json
{
  "success": true,
  "pending_approval": false,
  "message": "Farmer Training Form updated, but trainer_name could not be changed here - it belongs to the Jeevika Jankar or the mapped target.",
  "ignored_fields": ["trainer_name"],
  "farmer_training": { "...": "updated record" }
}
```

### Sent for approval — HTTP `202`

Some edits need Agronomist approval. The record is **not** changed yet:

```json
{
  "success": true,
  "pending_approval": true,
  "message": "Farmer Training Form changes submitted for approval.",
  "approval_status": "Pending",
  "approval_request_id": 317
}
```

Handle `202` separately from `200` — tell the user the change is waiting for
approval, and keep showing the old values until it is approved.

---

## 9. `GET /training-forms/:id/photos`

```json
{
  "success": true,
  "training_form_id": 4821,
  "photo_count": 2,
  "photos": [
    {
      "id": 1,
      "url": "https://jj.asaindia.org/uploads/module_records/front_abc123.jpg",
      "filename": "front_abc123.jpg"
    }
  ]
}
```

URLs are returned absolute and can be loaded directly.
On `/api/v1/farmer-trainings/:id/photos` the id key is `farmer_training_id`.

---

## 10. Recommended app flow

```
1  POST /api/v1/jeevika-jankar-login            -> token
2  GET  /api/v1/jeevika-jankar-agreement        -> accept if not accepted
3  GET  /api/v1/training-forms/form-data        -> months, FCO, target_mappings
4  user picks month + target
5  GET  /api/v1/training-forms/form-data?target_mapping_id=2434&month=December
                                                -> available_farmers, autofill
6  user fills the form, ticks farmers, attaches photos
7  POST /api/v1/training-forms                  -> 201 saved | 422 errors
8  GET  /api/v1/training-forms                  -> saved records list
```

For an edit, add `record_id=<id>` at step 5 and use
`PATCH /api/v1/farmer-trainings/:id` at step 7.

---

## 11. Error responses — summary

| HTTP | Body | Meaning |
|------|------|---------|
| 401 | `{"success":false,"message":"Unauthorized. Please login again."}` | token missing / expired |
| 403 | `{"success":false,"error":"agreement_required",...}` | JJ has not accepted the agreement |
| 404 | `{"success":false,"message":"Training Form record not found."}` | wrong id, or not visible to this login |
| 422 | `{"success":false,"message":"...save failed.","errors":[...]}` | validation — show `errors` |
| 202 | `{"success":true,"pending_approval":true,...}` | edit waiting for approval |
