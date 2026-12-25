ASA block-wise target mapping authentication

The farmer list, farmer count and FarmerTargetApi village
farmer lookup use AsaApiClient to send Authorization: Bearer <access_token>.

Configure server environment (never browser JavaScript or source control):

    ASA_API_ACCESS_TOKEN=<valid access token>

Alternatively, to obtain a token through POST /oauth/token:

    ASA_API_USERNAME=<ASA login mobile number>
    ASA_API_OTP_CODE=<valid OTP>

The request includes grant_type=password. Credentials can also be stored under
Rails credentials asa_api.access_token, asa_api.username and asa_api.otp_code.
Environment values take precedence. For the local application, the client also
reads config/asa_api.local.json when neither environment nor Rails credentials
provide a value. This file is excluded from Git, should have mode 0600, and is
not loaded in tests. Its keys are username and otp_code (or access_token).
Do not copy credentials into tracked source files or browser JavaScript. Token responses may contain access_token
and expires_in at the top level or inside result.

An empty OTP returned HTTP 401 with "OTP Code Sent Successfully" during the
live check. The client requires a nonempty OTP to avoid repeatedly requesting
OTP messages. It cannot authenticate using the login mobile number alone.

Issued tokens are cached using expires_in, with a 30-second margin (five minutes
if absent). Use a shared Rails cache in multi-process deployments. On HTTP 401,
the client invalidates the cached token and attempts token acquisition once.
No refresh-token flow is assumed. A consumed/expired OTP cannot renew a session;
configure a valid replacement token or OTP when required. A configured static
access token must be replaced when it expires.

Deploy the code and configure credentials on the running server before checking
the block-wise target mapping screen. No production configuration was changed.

The block village catalogue /api/vill_all remains unauthenticated: live testing
returned HTTP 200 and 21 villages for block 5 without a token.

The supplied nonempty-OTP request was verified to return HTTP 200 and a top-level
access_token. Local authentication is configured through the ignored JSON file;
production still needs the same server-side configuration during deployment.
