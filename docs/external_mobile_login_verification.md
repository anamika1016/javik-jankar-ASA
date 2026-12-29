# External mobile login verification

The web login first validates the existing username and password. If
`EXTERNAL_LOGIN_VERIFICATION_URL` is configured, it then sends the registered
mobile number to that URL. The user is logged in only when the response is a
successful JSON response containing a token.

## Configuration

```bash
EXTERNAL_LOGIN_VERIFICATION_URL=https://other-software.example.com/api/verify-mobile
EXTERNAL_LOGIN_VERIFICATION_API_KEY=shared-secret-if-required
```

The API key is optional. It is sent as:

```text
Authorization: Bearer <EXTERNAL_LOGIN_VERIFICATION_API_KEY>
```

## Request sent by this application

```http
POST /api/verify-mobile
Content-Type: application/json
Accept: application/json

{"mobile_no":"9876543210"}
```

## Successful response

```json
{"success":true,"token":"external-verification-token"}
```

`status: true` or `verified: true` is also accepted. The token may be at the
top level as `token` or under `data.token`.

## Failed response

```json
{"success":false,"message":"Mobile number is not registered"}
```

The message is shown on the login page and the user is not logged in.
