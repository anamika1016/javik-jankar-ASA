# Frontend handoff: Seed purchase and Sell crop

The backend is implemented. The app POST saves a request in PostgreSQL, the staff web page reads that same record, and the signed-in farmer can GET their own submitted records. This is a submission flow, not a local draft.

Import `docs/FARMER_PROCUREMENT.postman_collection.json` into Postman for runnable requests. Set `base_url` and `farmer_token` before sending. Examples below use illustrative locations and IDs; use the actual values returned by your backend.

## 1. Base URL and authentication

Development: `http://localhost:3000`. On a physical phone use the reachable backend host; `localhost` on the phone is the phone itself. Production: your deployed Rails backend URL, over HTTPS.

Every endpoint below needs:

```http
Authorization: Bearer <farmer_token>
Accept: application/json
```

For JSON POST also send `Content-Type: application/json`.

Use the farmer token from `POST /api/v1/farmer/login/otp/verify`. Staff/Jeevika Jankar tokens are rejected for procurement. Do not send a farmer ID to select the owner: the backend identifies the farmer from this token.

## 2. Endpoint list

| Purpose | Method | Path |
| --- | --- | --- |
| Seed form defaults and location options | GET | `/api/v1/farmer/seed-purchase-requests/form-options` |
| Submit seed purchase | POST | `/api/v1/farmer/seed-purchase-requests` |
| My seed requests | GET | `/api/v1/farmer/seed-purchase-requests` |
| Seed request detail | GET | `/api/v1/farmer/seed-purchase-requests/:id` |
| Crop form defaults and location options | GET | `/api/v1/farmer/sell-crop-requests/form-options` |
| Submit crop sale | POST | `/api/v1/farmer/sell-crop-requests` |
| My crop requests | GET | `/api/v1/farmer/sell-crop-requests` |
| Crop request detail | GET | `/api/v1/farmer/sell-crop-requests/:id` |
| Seed catalogue tree | GET | `/api/v1/seed-masters` |
| Seed products | GET | `/api/v1/seed-products` |
| Crop catalogue tree | GET | `/api/v1/crop-masters` |
| Flat crop list | GET | `/api/v1/crops` |
| Units | GET | `/api/v1/units` |

Read-only catalogue endpoints accept farmer tokens too. Use `seed_product_id` from `seed-products[].id`, `crop_id` from `crops[].id`, and the selected unit's label for `unit`.

## 3. Open the form: dynamic catalogue + locations + units

Each `form-options` response now includes `catalogue` and `units` alongside the existing `defaults`, `selected`, `state_locked` and location `options`. The location-only example below illustrates those original fields; the actual response includes these additional objects too.

### Sell crop dropdown sequence

1. GET `/api/v1/farmer/sell-crop-requests/form-options`: populate Crop Season from `catalogue.crop_seasons`; Crop Type and Crop start empty.
2. GET the same URL with `?crop_season_id=<selected ID>`: populate `catalogue.crop_types`.
3. GET with `?crop_season_id=<ID>&crop_type_id=<ID>`: populate `catalogue.crops` (each crop carries its grade).
4. Select a crop. Include `crop_season_id`, `crop_type_id`, `crop_id` in the submission.

`catalogue.selected` contains the currently selected three IDs (null until selected). Changing Crop Season must clear Crop Type and Crop; changing Crop Type must clear Crop. These options are read from the active web Crop Season, Crop Type and Crop masters on each call.

### Purchase seed dropdown sequence

1. GET `/api/v1/farmer/seed-purchase-requests/form-options`: populate Seed Crop from `catalogue.seed_crops`; Variety and Product start empty.
2. GET the same URL with `?seed_crop_id=<selected ID>`: populate `catalogue.seed_varieties`.
3. GET with `?seed_crop_id=<ID>&seed_variety_id=<ID>`: populate `catalogue.seed_products`.
4. Select a seed product. Include `seed_crop_id`, `seed_variety_id`, `seed_product_id` in the submission.

`catalogue.selected` contains these three IDs. Changing Seed Crop must clear Variety and Product; changing Variety must clear Product. Product options include brand, supplier, FPO and permitted amount/subsidy information. An optional `fpo` query filters products. Hidden amounts/subsidies are returned as null.

`units` is an array of `{ "id": 123, "name": "Quintal" }` from the active Unit Master; POST the chosen unit's `name` in `unit`.

For both forms, also keep the current location values in the query when refreshing any dropdown. Render location fields from `options` and current values from `selected`. `catalogue.selected` is separate from location `selected`.

### POST examples including selections

Replace the example IDs below with the actual IDs returned by dropdowns:

```json
{
  "crop_season_id": 101,
  "crop_type_id": 102,
  "crop_id": 103,
  "quantity": "10",
  "unit": "Quintal",
  "quality_grade": "Grade A",
  "expected_price": "2500",
  "state_id": "9",
  "district_name": "Lucknow",
  "block_name": "Example Block",
  "gram_panchayat_name": "Example GP",
  "village_name": "Example Village",
  "delivery_location": "Village collection point",
  "additional_note": "Ready for collection"
}
```

For seed purchase, replace the first three crop selection fields with `seed_crop_id`, `seed_variety_id`, `seed_product_id`; use the seed endpoint. Omit crop grade/expected price if not applicable. The server derives the master names from these IDs. Inactive selections, wrong request-kind selections and mismatched parents return 422. Sending parent selections without a final crop/product also returns 422. For compatibility a general enquiry without any catalogue IDs is still accepted; the intended app forms should send their selected final crop/product.

The server stores the entire chosen hierarchy in `request.catalogue_details`. Crop details include `crop_season`, `crop_type`, `name`, `grade` and all three selection IDs; seed details include `seed_crop`, `seed_variety`, brand, supplier, FPO and all three selection IDs. `POST`, app list GET and app detail GET return the same saved object. The web View details shows these names together with the saved farmer inputs and location. Later master edits do not rewrite previous request snapshots.

### Farmer location defaults

Call the corresponding `form-options` endpoint. Example response:

```json
{
  "success": true,
  "defaults": {
    "state_id": "9",
    "state_name": "Uttar Pradesh",
    "district_name": "Lucknow",
    "block_name": "Example Block",
    "gram_panchayat_name": "Example GP",
    "village_name": "Example Village"
  },
  "selected": {
    "state_id": "9",
    "state_name": "Uttar Pradesh",
    "district_name": "Lucknow",
    "block_name": "Example Block",
    "gram_panchayat_name": "Example GP",
    "village_name": "Example Village"
  },
  "state_locked": true,
  "options": {
    "state_id": [["Uttar Pradesh", "9"]],
    "district_name": [["Lucknow", "Lucknow"]],
    "block_name": [["Example Block", "Example Block"]],
    "gram_panchayat_name": [["Example GP", "Example GP"]],
    "village_name": [["Example Village", "Example Village"]]
  }
}
```

- Initialize the form with `selected`; `defaults` is the farmer profile snapshot.
- Each option is `[displayLabel, submittedValue]`. Use the returned state ID, not a hardcoded ID.
- When `state_locked` is true, keep State fixed to the registered farmer state. A different state in POST returns 422.
- When District changes, clear Block, Gram Panchayat and Village. When Block changes, clear Gram Panchayat and Village. When Gram Panchayat changes, clear Village.
- Fetch options again with the current fields as query parameters, including cleared children as empty strings. Example: `?state_id=9&district_name=Lucknow&block_name=&gram_panchayat_name=&village_name=`.
- If the profile has no state, show the available State options. Incomplete profile fields can be blank. No Gram Panchayat options means the user can select Village directly.

OTP verification also returns these location fields in the `farmer` object.

## 4. Submit JSON

Send fields at the root, as below, or inside a `request` object.

### Seed purchase

`POST /api/v1/farmer/seed-purchase-requests`

```json
{
  "quantity": "10",
  "unit": "Quintal",
  "delivery_location": "Collection point near the village office",
  "additional_note": "Please call before delivery",
  "state_id": "9",
  "district_name": "Lucknow",
  "block_name": "Example Block",
  "gram_panchayat_name": "Example GP",
  "village_name": "Example Village"
}
```

If a seed product was selected, add `"seed_product_id": 123`, using the real ID from the catalogue. No selected product is allowed for a general seed enquiry.

### Sell crop

`POST /api/v1/farmer/sell-crop-requests`

```json
{
  "quantity": "10",
  "unit": "Quintal",
  "quality_grade": "Grade A",
  "expected_price": "2500",
  "delivery_location": "Collection point near the village office",
  "additional_note": "Harvest ready for collection",
  "state_id": "9",
  "district_name": "Lucknow",
  "block_name": "Example Block",
  "gram_panchayat_name": "Example GP",
  "village_name": "Example Village"
}
```

If a crop was selected, add `"crop_id": 456`, using the real catalogue ID. General crop enquiries may omit it.

| Field | Required | Contract |
| --- | --- | --- |
| `quantity` | Yes | Positive decimal, below 100,000,000,000; up to 3 decimal places stored |
| `unit` | Yes | Unit label, max 255 characters |
| `delivery_location` | Yes | Delivery address/location, max 255 characters |
| `additional_note` | No | Max 5,000 characters |
| `seed_product_id` | No | Active seed product ID, seed request only |
| `crop_id` | No | Active crop ID, crop request only |
| `crop_season_id`, `crop_type_id` | No | Crop parent selections; must match `crop_id` |
| `seed_crop_id`, `seed_variety_id` | No | Seed parent selections; must match `seed_product_id` |
| `quality_grade` | No | Max 255 characters |
| `expected_price` | No | Price per unit, zero or positive, below 1,000,000,000,000; up to 2 decimal places stored |
| `state_id` | No | Registered farmer State by default; if not registered, choose an available State |
| `district_name`, `block_name`, `gram_panchayat_name`, `village_name` | No | Selected names; max 255 characters each |
| `crop_images[]` | No | Actual multipart files; up to 5 JPG/PNG/WebP images, each 1 byte to 10 MB |

Do not submit `status`, `farmer_app_login_id`, `state_name` or `catalogue_details`: the server supplies these. Omitted unchanged locations default to the farmer profile. Explicit empty children stay empty; changing a parent clears any inherited children not supplied. Product/crop details come from active server masters.

## 5. Upload crop photos

Use multipart/form-data for a crop request containing photos. Repeat `crop_images[]` for multiple images. Do not send base64, image URLs or Active Storage blob IDs.

```bash
curl --request POST "$BASE_URL/api/v1/farmer/sell-crop-requests" \
  --header "Authorization: Bearer $FARMER_TOKEN" \
  --header 'Accept: application/json' \
  --form 'quantity=10' \
  --form 'unit=Quintal' \
  --form 'quality_grade=Grade A' \
  --form 'expected_price=2500' \
  --form 'delivery_location=Village collection point' \
  --form 'additional_note=Ready for collection' \
  --form 'crop_images[]=@/absolute/path/crop.jpg'
```

When using JavaScript `FormData`, let the browser set Content-Type and its multipart boundary.

## 6. Successful submission: HTTP 201

Both POST endpoints return the saved request. Example crop response:

```json
{
  "success": true,
  "message": "Request submitted successfully.",
  "request": {
    "id": 42,
    "request_kind": "crop_sale",
    "quantity": "10.0",
    "unit": "Quintal",
    "delivery_location": "Collection point near the village office",
    "additional_note": "Harvest ready for collection",
    "quality_grade": "Grade A",
    "expected_price": "2500.0",
    "status": "Submitted",
    "catalogue_details": {},
    "state_id": "9",
    "state_name": "Uttar Pradesh",
    "district_name": "Lucknow",
    "block_name": "Example Block",
    "gram_panchayat_name": "Example GP",
    "village_name": "Example Village",
    "created_at": "2026-12-26T06:30:00.000Z",
    "updated_at": "2026-12-26T06:30:00.000Z",
    "crop_images": []
  }
}
```

Seed responses use `request_kind: "seed_purchase"`. Optional values may be null. Decimal values are JSON strings. Timestamps are ISO 8601; display them in the user's time zone. When a catalogue ID is supplied, `catalogue_details` contains the saved catalogue object instead of `{}`. Each uploaded photo returns `{ "id": 7, "url": "https://<backend>/rails/active_storage/...", "filename": "crop.jpg" }`.

After 201: show success, store/use `request.id`, and refresh My Requests with GET. Disable Submit while the request is pending. These endpoints do not have idempotency keys: repeated POST calls create separate requests. After a timeout check My Requests before asking the farmer to submit again.

## 7. Get records in the app

`GET /api/v1/farmer/sell-crop-requests` or `GET /api/v1/farmer/seed-purchase-requests`:

```json
{
  "success": true,
  "requests": [],
  "next_before_id": null
}
```

When records exist, `requests` contains saved objects with the same fields as the POST response. Each list contains only this signed-in farmer's requests of that kind, latest first, at most 50. For more, request `?before_id=<next_before_id>`, append results and stop when fewer than 50 items are returned or the next page is empty. `next_before_id` is the last returned ID, including on a partial page.

`GET /api/v1/farmer/sell-crop-requests/42` returns:

```json
{
  "success": true,
  "request": { "id": 42 }
}
```

The detail example above is abbreviated; the actual `request` has all fields shown in section 6. Use the matching seed URL for seed requests. Another farmer's ID or a wrong request kind returns 404.

## 8. Edit and delete from the app

The farmer can change or remove only their own request. Use the same collection URL and request ID:

```http
PATCH /api/v1/farmer/sell-crop-requests/:id
PUT   /api/v1/farmer/sell-crop-requests/:id
DELETE /api/v1/farmer/sell-crop-requests/:id

PATCH /api/v1/farmer/seed-purchase-requests/:id
PUT   /api/v1/farmer/seed-purchase-requests/:id
DELETE /api/v1/farmer/seed-purchase-requests/:id
```

PATCH and PUT accept the same JSON fields as POST. Send only changed fields; omitted quantity, note, location and catalogue values stay unchanged. To change the selected catalogue, send the complete matching hierarchy again (`crop_season_id`, `crop_type_id`, `crop_id` for crop; `seed_crop_id`, `seed_variety_id`, `seed_product_id` for seed). A parent without a final crop/product returns 422. Sending a changed parent clears its child location fields when those children are omitted. `crop_images[]` in multipart replaces attached crop images; omit it to keep existing images.

Successful edit returns HTTP 200:

```json
{
  "success": true,
  "message": "Request updated successfully.",
  "request": { "id": 42, "quantity": "12.0", "status": "Submitted" }
}
```

Successful delete returns HTTP 200:

```json
{ "success": true, "message": "Request deleted successfully.", "id": 42 }
```

Another farmer's request, a wrong request kind or an already deleted request returns HTTP 404. After delete, remove the item from the app list and refresh from GET if the request was in flight.

### JavaScript integration example

```javascript
async function procurementApi(baseUrl, farmerToken, path, options = {}) {
  const response = await fetch(`${baseUrl}/api/v1${path}`, {
    ...options,
    headers: {
      Accept: "application/json",
      Authorization: `Bearer ${farmerToken}`,
      ...(options.body && !(options.body instanceof FormData)
        ? { "Content-Type": "application/json" } : {}),
      ...options.headers
    }
  });
  const body = await response.json();
  if (!response.ok || !body.success) {
    const error = new Error(body.message || "Request failed");
    error.status = response.status;
    error.errors = body.errors || [];
    throw error;
  }
  return body;
}

// Choose "seed-purchase-requests" or "sell-crop-requests".
const path = "/farmer/seed-purchase-requests";
const form = await procurementApi(baseUrl, farmerToken, `${path}/form-options`);
// Initialize location dropdowns with form.selected and form.options.
// Initialize catalogue dropdowns with form.catalogue and units with form.units.
// Update these values from the farmer's UI selections after cascading GETs:
const selectedLocation = form.selected;
const selectedCatalogue = {
  seed_crop_id: selectedSeedCropId,
  seed_variety_id: selectedSeedVarietyId,
  seed_product_id: selectedSeedProductId
};
const submitted = await procurementApi(baseUrl, farmerToken, path, {
  method: "POST",
  body: JSON.stringify({
    ...selectedLocation,
    ...selectedCatalogue,
    quantity: "10",
    unit: "Quintal",
    delivery_location: "Village collection point",
    additional_note: "Please call before delivery"
  })
});
const myRequests = await procurementApi(baseUrl, farmerToken, path);
const detail = await procurementApi(baseUrl, farmerToken, `${path}/${submitted.request.id}`);
```

## 9. Errors

| HTTP | Meaning | Frontend behavior |
| --- | --- | --- |
| 401 | Missing, expired/invalid or staff token | Use the farmer token; prompt farmer login again when expired |
| 422 | Invalid form, image, unavailable catalogue selection or a different State | Keep entered data and show `message` / `errors` |
| 404 | Request absent, belongs to another farmer, or is the wrong kind | Show request unavailable |

Example validation response:

```json
{
  "success": false,
  "message": "Quantity must be greater than 0",
  "errors": ["Quantity must be greater than 0"]
}
```

Some 422 responses have a message without `errors`. Unauthorized responses include `error` (`missing_token`, `wrong_token_type` or `invalid_token`). A request cannot specify another farmer as owner.

## 10. Web verification and deployment

After a successful app POST, sign into the staff web app:

- Seed → Seed Purchase Requests (`/seed-purchase-requests`)
- Crop → Sell Crop Requests (`/sell-crop-requests`)

The same record appears with the request ID, farmer, quantity, status and submission time. View details shows all saved form fields, location and photos. Web filters use the saved State → District → Block → Gram Panchayat → Village; search matches farmer name, mobile or delivery location. Click Refresh records to load new submissions; this page does not subscribe to live push updates. App GET also reads current database records on each call.

Restricted staff need the matching Seed Purchase Requests / Sell Crop Requests menu permission. This feature currently records status `Submitted`; no staff reply or status-update API is provided.

Run `bin/rails db:migrate` on the deployment database before connecting the app. The migrations also copy existing request locations from their current farmer login profiles. Later profile edits do not rewrite request location snapshots. No demonstration farmer submissions are inserted into the application database. Android/frontend source is maintained outside this Rails repository; connect its handlers to these endpoints.
