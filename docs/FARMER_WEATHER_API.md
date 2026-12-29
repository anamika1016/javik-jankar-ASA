# Farmer Weather API

## Farmer app

`GET /api/v1/farmer/weather`

Send the farmer session token returned by OTP verification:

```http
Authorization: Bearer <farmer_token>
```

The API uses the logged-in farmer's saved `state_name` and `district_name`, so the app does not need to send a location. It returns the current condition plus a three-day forecast:

```json
{
  "success": true,
  "weather": {
    "location": { "district": "Patna", "state": "Bihar" },
    "current": { "temperature_2m": 24.1, "relative_humidity_2m": 61, "weather_code": 2 },
    "daily": { "time": ["2026-12-29"], "temperature_2m_max": [26.0] },
    "fetched_at": "2026-12-29T12:00:00+05:30"
  }
}
```

## Web

Open `/farmer-weather`, enter State and District, and select **Get weather**. Results are cached for 30 minutes and district geocoding is cached for 7 days. The provider is Open-Meteo and no API key is required.
