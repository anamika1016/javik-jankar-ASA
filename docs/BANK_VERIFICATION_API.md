# Bank Account Verification API (Zoop)

Verifies a bank account and returns the name the bank holds for it. The
server calls Zoop; the app never sees the Zoop keys.

## Request

```
POST https://jj.asaindia.org/api/v1/farmer/bank/verify
Authorization: Bearer <token>
Content-Type: application/json
```

`/api/v1/bank/verify` is the same endpoint. The token can be a farmer token
(from `/api/v1/farmer/login/otp/verify`) or a Jeevika Jankar / staff token.

```json
{
  "account_number": "123456789012",
  "ifsc": "SBIN0001234",
  "consent": true
}
```

- `account_number`: 9-18 digits
- `ifsc`: 11 characters, e.g. `SBIN0001234` (lower case is accepted)
- `consent`: `true`, `"Y"` or `"yes"` once the account holder ticks consent

Optional, saved with the check and shown on the web's Bank Verifications
page (not sent to Zoop):

- `farmer_unique_id`: the farmer's ASA 360 unique id (the "Unique ID" in
  Family details, `detail.family_details.registration_number` in
  `/api/v1/farmer/me`). With a farmer token the server reads it from the
  ASA register if not sent; send it when a Jeevika Jankar verifies for a
  farmer. `asa360_id` is accepted as the same field.
- `bank_name`: the bank picked in the app. If not sent, well-known banks
  are filled from the IFSC.
- `relation`: account holder's relation to the farmer
- `farmer_name`, `mobile_no`: defaults to the logged-in farmer's

## Responses

Verified (HTTP 200):

```json
{
  "success": true,
  "verified": true,
  "account_holder_name": "RAM KUMAR",
  "verification_status": "VERIFIED",
  "bank_ref_no": "065XXXXXXXXX",
  "account_number": "123456789012",
  "ifsc": "SBIN0001234",
  "message": "Bank account verified.",
  "task_id": "f26eb21e-...",
  "asa360_id": "MPU-0042",
  "verification_id": 17
}
```

Not verified by the bank (HTTP 200): `"verified": false`,
`account_holder_name` is null and `message` gives the bank's reason.

Errors (`success: false`, `error` code, `message` to show):

| HTTP | error | When |
|------|-------|------|
| 401 | `missing_token` / `invalid_token` | No or expired login |
| 422 | `consent_required` | Consent not given |
| 422 | `invalid_account_number` / `invalid_ifsc` | Bad format; Zoop is not called |
| 429 | `daily_limit_reached` | 10 verifications per login per day used up |
| 502 | `verification_failed` | Zoop could not be reached or refused the server |
| 503 | `not_configured` | Zoop keys not set on the server |

Each call to Zoop is billed, so verify once when the user taps
**Verify bank account**, not on every keystroke.

## Where it is saved

Every check Zoop answers (verified or not) is saved in the
`bank_verifications` table and listed on the web under
**Farmer 360 → Bank Verifications** (admin, or users given that menu in
Access Control), with Excel export. Checks refused before Zoop (no login,
no consent, bad format, daily limit) are not saved.

## Server setup

Set in `.env.production` and restart: `ZOOP_APP_ID`, `ZOOP_API_KEY`
(optional `ZOOP_BAV_URL`, default `https://live.zoop.one/api/v1/in/financial/bav/lite`).
