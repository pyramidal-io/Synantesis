# REST booking API, version 1

The booking API lets an integration book one of a host's booking pages
without a browser. It can:

- list the meeting types the page offers;
- read their free times over a bounded range;
- create a booking;
- read the status of a booking it made;
- cancel a booking it made, on the booker's behalf;
- move a booking it made to a new time;
- find the booking a booker's mail link names, so it can cancel or move it
  for them.

A booking made through the API is an ordinary booking. It goes through the
same checks as the booking page: the schedule, the booking window, booking
limits, a fresh read of the host's calendars and the organiser's booking
lock. It sends the same emails and reminders, writes the same calendar event,
creates the same video room and fires the same webhooks.

The API is off by default. It answers on the canonical host (`PHX_HOST`)
only.

## Scope of version 1

| Supported | Not supported yet |
|---|---|
| Free one-to-one meeting types | Paid meeting types (checkout) |
| Types that hold a booking for the host's approval | Group meeting types (seats) |
| Several lengths, locations, custom questions and guests, as the type offers them | Changing a booking's length, location, answers or guests |
| Cancelling a booking made through the API, on the booker's behalf | |
| Moving a booking to a new time, as its booker | |

Unsupported types are listed with `"bookable": false` and refused with
`unsupported_meeting_type`.

## Turn it on

Set `SYNANTESIS_BOOKING_API=true` and restart. Any other value than `true`,
`false` or empty stops the boot with the reason.

Optionally set `SYNANTESIS_BOOKING_API_MANAGE_URL` to the agent that books
the instance's unbranded pages, so that its bookers are sent back to it to
cancel or reschedule ("The booker's links" below). A brand names its own in
the brands file (`manage_url`, [BRANDED_DOMAINS.md](BRANDED_DOMAINS.md)). An
invalid URL stops the boot with the reason.

## Credentials

The operator issues credentials on the live node. In Docker, prefix each
command with `docker exec -it <container>`. Each command prints a last line
that starts with `PASSED:` or `FAILED:`.

A credential is bound to:

- one booking page, by its id (`Tymeslot.Release.Brands.list()` shows the id
  of a brand's page);
- the owner of that page;
- the operations it may call.

```bash
bin/tymeslot rpc 'Tymeslot.Release.BookingApi.issue(12, "Gatekeeper")'
```

The command prints the token once. Only a SHA-256 hash of the token is
stored. Keep the token in a secret store. If you lose it, revoke the
credential and issue a new one.

To allow only some operations, or to set an expiry:

```bash
bin/tymeslot rpc 'Tymeslot.Release.BookingApi.issue(12, "Status reader", operations: ["bookings:read"], expires_at: ~U[2027-06-01 00:00:00Z])'
```

| Operation | Allows |
|---|---|
| `meeting_types:read` | `GET …/meeting-types` |
| `availability:read` | `GET …/meeting-types/:id/availability` |
| `bookings:create` | `POST …/bookings` |
| `bookings:read` | `GET …/bookings/:id` |
| `bookings:cancel` | `POST …/bookings/:id/cancel` |
| `bookings:reschedule` | `POST …/bookings/:id/reschedule` |

A credential issued without `operations` gets every operation that exists
when it is issued. A credential keeps the operations it was issued with: to
add one, such as `bookings:cancel` or `bookings:reschedule`, issue a new
credential with it and revoke the old one. Bookings the old credential made
stay readable (see below), but only the credential that made a booking can
move or cancel it.

To list credentials (without tokens) and to revoke one:

```bash
bin/tymeslot rpc 'Tymeslot.Release.BookingApi.list()'
bin/tymeslot rpc 'Tymeslot.Release.BookingApi.revoke(3)'
```

A revoked or expired credential is refused on its next request. A booking
made with a revoked credential stays readable by any other credential of the
same page and owner, so you can rotate a credential without losing sight of
its bookings. To move or cancel one of them, use the host's dashboard or the
booker's links.

## Conventions

- **Base URL.** `https://<PHX_HOST>/api/v1`. A brand's host does not serve
  the API: there, a `GET` redirects to the canonical host and a `POST` gets
  `421`.
- **Authentication.** `Authorization: Bearer <token>` on every request.
- **Bodies.** JSON. Send `Accept: application/json` on every request; a
  `POST` also needs `Content-Type: application/json`. Without the `Accept`
  header, a body the server cannot parse is answered with an HTML error page.
- **Page.** Every route under `/pages/:page_id` answers for the
  credential's own page only. Another page id is `404`, even when the page
  exists.
- **Timestamps.** Every timestamp in a response is RFC 3339 in UTC, for
  example `2026-11-12T19:00:00Z`. A request may write `start` with any
  offset.
- **Timezones.** IANA names, such as `America/Barbados`.
- **Unknown fields.** A request field the API does not know is refused, so
  a misspelt field is an error, not ignored.
- **Versioning.** Version 1 may gain new response fields and new error
  codes. It will not remove or rename a field, change a field's type or
  change the meaning of a code. A client must ignore response fields it
  does not know.

## Errors

Every error has the same shape:

```json
{
  "error": {
    "code": "validation_failed",
    "message": "The request is not valid.",
    "details": {"attendee.email": ["Email format is invalid"]}
  }
}
```

Dispatch on `code`. `message` is for a person and may change. `details` is
present only where the table says so.

| Status | `code` | When | `details` |
|---|---|---|---|
| 400 | `idempotency_key_required` | `POST …/bookings` or `POST …/reschedule` without `Idempotency-Key` | |
| 400 | `invalid_idempotency_key` | The key is not 1–255 printable ASCII characters without spaces | |
| 400 | `bad_request` | The body is not valid JSON | |
| 401 | `unauthorized` | The token is missing, unknown, revoked or expired, or the owner is being deleted. One answer for all of them. | |
| 403 | `forbidden_operation` | The credential does not allow the operation | |
| 404 | `not_found` | The API is off; another page; a meeting type the page does not offer; a booking this page's credentials did not make; for a move, a cancel or a resolve, a booking this credential did not make; a capability this instance did not sign | |
| 409 | `not_cancellable` | The booking cannot be cancelled now | `reason`: `started`, `past`, `completed` or `expired` |
| 409 | `slot_unavailable` | The time cannot be booked | `reason`: `taken`, `booking_limit_reached`, `too_soon`, `too_far_ahead`, `in_past` or `not_offered` |
| 409 | `not_reschedulable` | The booking cannot be moved now | `reason`: `cancelled`, `completed`, `expired`, `started`, `past`, `managed_by_host` or `group` |
| 409 | `idempotency_key_in_use` | Another request with this key is still running. Has `Retry-After`. | |
| 410 | `link_expired` | A booker's link for a booking this credential made, after the meeting's end | |
| 415 | `unsupported_media_type` | The `POST` body is not `application/json` | |
| 422 | `validation_failed` | A field is missing or wrong, or the body is not a JSON object | Messages by field path |
| 422 | `unsupported_meeting_type` | The type is paid or a group type | `reason`: `paid`, `group` or `changed` |
| 422 | `idempotency_key_reused` | The key was used with a different request | |
| 429 | `rate_limited` | Too many requests. Has `Retry-After`. | |
| 500 | `booking_failed` | An unexpected failure. Retry with the same key: if the booking was made, the retry returns it. | |
| 500 | `cancel_failed` | An unexpected failure while cancelling. Retry: a cancelled booking answers `200`. | |
| 500 | `reschedule_failed` | An unexpected failure of a move. Retry with the same key: if the booking was moved, the retry returns it. | |
| 503 | `availability_unverifiable` | The host's calendars cannot be read now. Has `Retry-After`. Nothing was booked or moved. | |
| 503 | `host_calendar_disconnected` | A host calendar needs to be reconnected. Nothing was booked or moved. | |

`not_offered` means that no wall-clock time in `timezone` names that instant:
an instant with seconds, or the second pass through an hour that repeats when
the clocks go back (see "Daylight saving time"). `taken` means the host's
schedule does not offer the time now: someone booked it, or it is not on the
schedule's grid. Either way, read the availability again and pick a listed
slot.

## Rate limits

| Limit | Budget |
|---|---|
| Requests per credential | 120 a minute |
| Availability requests per credential | 20 a minute (each one reads the host's calendars afresh) |
| New bookings per credential | 30 in 10 minutes, 300 a day |
| New bookings per attendee email | 5 an hour, 20 a day (the booking page's own limit) |
| Moves per credential | 30 in 10 minutes, 300 a day |
| Refused tokens per client address | 20 in 10 minutes |

A replayed booking or move does not count against the booking or move
limits. The limits are
kept in memory on each node, so a restart clears them.

## Endpoints

### `GET /api/v1/credential`

The credential the request was made with, and its page. A page that a brand
serves from its verified host names the brand.

```json
{
  "data": {
    "id": 3,
    "label": "Gatekeeper",
    "operations": ["meeting_types:read", "availability:read", "bookings:create", "bookings:read"],
    "expires_at": null,
    "page": {
      "id": 12,
      "name": "Acme coaching",
      "slug": "acme",
      "brand": {"key": "acme", "name": "Acme Coaching", "host": "book.acme.example"}
    }
  }
}
```

### `GET /api/v1/pages/:page_id/meeting-types`

The meeting types the page lists, in the page's order: the same types its
public start page shows.

```json
{
  "data": [
    {
      "id": 41,
      "slug": "intro",
      "name": "Intro call",
      "description": "Thirty minutes to get to know each other.",
      "duration_minutes": 30,
      "durations": [30, 60],
      "requires_approval": false,
      "bookable": true,
      "unsupported_reason": null,
      "guests": {"allowed": true, "max": 2},
      "locations": [
        {
          "id": "6a1f…",
          "kind": "video",
          "label": "Video call",
          "asks_for_phone": false,
          "video_providers": [{"id": 5, "name": "Team Zoom", "provider": "zoom"}],
          "venues": []
        },
        {
          "id": "9c0e…",
          "kind": "phone",
          "label": "Phone call",
          "asks_for_phone": true,
          "video_providers": [],
          "venues": []
        }
      ],
      "questions": [
        {"id": "b7d2…", "type": "short_text", "label": "What should we cover?", "required": true}
      ]
    }
  ]
}
```

- `durations` are the lengths a booking may take. The first is the type's
  default.
- `locations` are where the meeting can be held. `kind` is `video`,
  `in_person`, `phone` or `custom`.
- `questions` are the host's custom questions, with their `type` and, by
  type, `options` (`[{"key", "label"}]`), `min`, `max`, `body` and
  `help_text`. `type` is one of `short_text`, `number`, `single_select`,
  `multi_select`, `yes_no`, `phone`, `url`, `date`, `time` and `note`.

### `GET /api/v1/pages/:page_id/meeting-types/:meeting_type_id/availability`

The free times of a bookable type.

| Query | Required | Meaning |
|---|---|---|
| `from` | yes | First date, `YYYY-MM-DD`, in `timezone` |
| `to` | yes | Last date, inclusive. Less than 31 days after `from`. |
| `timezone` | yes | The booker's IANA timezone. The dates and the slot grid are in it. |
| `duration_minutes` | no | One of the type's `durations`. The default is the type's own length. |
| `booking_id` | no | A booking this credential is about to move (see `…/reschedule`), of this type. Its own time is then free in the list, as on the booker's reschedule page. |

```json
{
  "data": {
    "meeting_type_id": 41,
    "timezone": "America/Barbados",
    "duration_minutes": 30,
    "from": "2026-11-12",
    "to": "2026-11-13",
    "slots": [
      {"start": "2026-11-12T13:00:00Z", "end": "2026-11-12T13:30:00Z"},
      {"start": "2026-11-12T13:30:00Z", "end": "2026-11-12T14:00:00Z"}
    ]
  }
}
```

The times are the ones the booking page offers, from the same rules, and they
are sorted. Book a slot by sending its `start`, with the same `timezone` and
`duration_minutes`. A slot can still be taken by someone else before you
book it: the booking then answers `409 slot_unavailable`.

### `POST /api/v1/pages/:page_id/bookings`

Creates a booking. Send an `Idempotency-Key` header (see below).

```http
POST /api/v1/pages/12/bookings
Authorization: Bearer syn_…
Content-Type: application/json
Idempotency-Key: <a new UUID for each booking you intend>
```

```json
{
  "meeting_type_id": 41,
  "start": "2026-11-12T09:00:00-04:00",
  "timezone": "America/Barbados",
  "duration_minutes": 30,
  "attendee": {
    "name": "Ada Lovelace",
    "email": "ada@example.com",
    "message": "Looking forward to it.",
    "locale": "en"
  },
  "location": {"option_id": "9c0e…", "phone": "+1 246 555 0100"},
  "answers": {"b7d2…": "Our onboarding plan"},
  "guests": ["grace@example.com"]
}
```

| Field | Required | Rule |
|---|---|---|
| `meeting_type_id` | yes | A bookable type of the page |
| `start` | yes | RFC 3339 with an offset. A slot's `start`. |
| `timezone` | yes | The booker's IANA timezone. Their emails are written in it. |
| `duration_minutes` | no | One of the type's `durations` |
| `attendee.name`, `attendee.email` | yes | The booking page's own rules |
| `attendee.message` | no | |
| `attendee.locale` | no | A supported locale code. Their emails are written in it. |
| `location.option_id` | when the type has several locations | One of the type's `locations[].id` |
| `location.video_integration_id` | when the chosen video location has several providers | One of its `video_providers[].id` |
| `location.venue_id` | when the chosen in-person location has several venues | One of its `venues[].id` |
| `location.phone` | when the chosen location has `asks_for_phone` | A phone number. Refused for any other location. |
| `answers` | when a question is required | Keyed by question id. Each answer is checked by its question's type, as on the booking page. An unknown id is refused. |
| `guests` | no | Email addresses, at most `guests.max`, not the attendee's. Refused when the type takes no guests. |

A new booking answers `201 Created`, with `Location` set to the booking's
URL and `Idempotent-Replayed: false`. The body is the booking, as below.

### `GET /api/v1/pages/:page_id/bookings/:booking_id`

The booking as it is now.

```json
{
  "data": {
    "id": "d2c7b1e0-5f4a-4f7e-9a1b-3c2d1e0f9a8b",
    "page_id": 12,
    "status": "confirmed",
    "meeting_type": {"id": 41, "name": "Intro call"},
    "start": "2026-11-12T13:00:00Z",
    "end": "2026-11-12T13:30:00Z",
    "duration_minutes": 30,
    "timezone": "America/Barbados",
    "approval": null,
    "reschedule_requested_at": null,
    "location": {"kind": "phone", "display": "Phone call (+1 246 555 0100)"},
    "links": {
      "cancel": "https://book.acme.example/riley/meeting/…/cancel",
      "reschedule": "https://book.acme.example/riley/meeting/…/reschedule",
      "calendar": "https://book.acme.example/riley/meeting/…/calendar.ics"
    },
    "cancelled_at": null,
    "created_at": "2026-11-10T15:04:05Z"
  }
}
```

- `id` is the booking's id in the API. It is not part of any link.
- `links` are the booker's own links on the booking page. Their mail carries
  these too, unless it sends them to the agent instead ("The booker's
  links"). Anyone who has them can cancel or move the booking. Treat them as
  secrets: give them only to the booker.
- `links` and `location.display` are returned only to the credential that
  made the booking. `location.display` can hold the booker's phone number.
  Another credential of the page, such as a read-only status reader or a
  credential that replaced a revoked one, reads both as `null`.
- `cancelled_at` is when the booking was cancelled, declined or expired,
  otherwise `null`.
- `reschedule_requested_at` is set when the host asked the booker to pick
  another time. The host's request releases the slot: the calendar event is
  deleted and the booker is emailed to choose a new time. The booking keeps
  its `status`. Move it (below) to answer the request; the move clears the
  field.
- No other attendee data and no host data is returned.

`status` is one of:

| `status` | Meaning |
|---|---|
| `confirmed` | Booked |
| `awaiting_approval` | Held for the host's answer. `approval.requested_at` and `approval.deadline_at` are set. |
| `cancelled` | Cancelled, or declined by the host |
| `expired` | The host did not answer before the deadline |
| `completed` | The meeting took place |
| `reschedule_requested` | Legacy: an older booking whose host asked the booker to pick another time. A newer request sets `reschedule_requested_at` instead. |

A type that needs the host's approval answers `201` with
`"status": "awaiting_approval"`. Its slot is held. When the host approves,
the status becomes `confirmed`; when they decline, `cancelled`; when nobody
answers in time, `expired`. Poll this route to follow it.

### `POST /api/v1/pages/:page_id/bookings/resolve`

The booking a booker's mail link names, for the credential that made it
(see "The booker's links"). Needs `bookings:read`. It changes nothing, so it
takes no `Idempotency-Key`.

```http
POST /api/v1/pages/12/bookings/resolve
Authorization: Bearer syn_…
Content-Type: application/json

{"capability": "SFMyNTY.g2gD…"}
```

`200` answers with the booking, as `GET` above shows it to the credential
that made it. Use its `id` to cancel or move it. A cancelled booking
resolves too, with `"status": "cancelled"`.

| Status | `code` | When |
|---|---|---|
| 404 | `not_found` | The capability is not one this instance signed, was changed, or names a booking another credential made (another credential of the page included), or the booking is gone. One answer for all of them. |
| 410 | `link_expired` | The capability is for a booking this credential made, but the meeting has ended. |
| 422 | `validation_failed` | `details.capability`: `is required`, `must be a string` or `is too long` (over 1024 characters). |

The other errors are the common ones: `401`, `403` `forbidden_operation`,
`415` and `429`.

### `POST /api/v1/pages/:page_id/bookings/:booking_id/reschedule`

Moves a booking made through the API on this page to a new time. Send an
`Idempotency-Key` header (see below).

The caller acts as the booker. The move goes through the booker's own
reschedule page path, with the same rules:

- The new time must be one the booker could pick: the host's schedule, the
  booking window, minimum notice, booking limits, availability masking and
  a fresh read of the host's calendars. Read the availability of the
  booking's meeting type first, with `booking_id` and the booking's
  `duration_minutes`, and send a listed slot's `start`.
- The booking keeps its `id`, length, location, custom-question answers,
  guests and payment. Its `timezone`, the one its emails are written in,
  does not change.
- On a type that does not need the host's approval, the booker and the host
  get the "rescheduled" emails, the calendar event moves, reminders are set
  for the new time, and the `meeting.rescheduled` webhooks fire.
- On a type that needs the host's approval, a confirmed or held booking goes
  back to `awaiting_approval` with a new deadline, as when the booker moves
  it. It is a new request: the booker and the host get the request emails,
  the calendar event goes back to tentative, reminders are removed until
  the host answers, and the `meeting.requested` webhooks fire, not
  `meeting.rescheduled`.
- A booking whose host asked for another time (`reschedule_requested_at`)
  can be moved, also to its old time. The move answers the host's request.

```json
{
  "start": "2026-11-13T10:00:00-04:00",
  "timezone": "America/Barbados"
}
```

| Field | Required | Rule |
|---|---|---|
| `start` | yes | RFC 3339 with an offset. A slot's `start`. Not the booking's current start, unless the host asked for another time. |
| `timezone` | yes | The IANA timezone the slot was read in |
| `duration_minutes` | no | The booking's own length. A move keeps the length; to change it, book a new meeting. |

A move answers `200 OK` with `Idempotent-Replayed: false`. The body is the
booking as it is after the move, as `GET` returns it. A time that cannot be
booked answers `409 slot_unavailable`, a booking that cannot move
`409 not_reschedulable`. In both cases the booking stays where it
was.

Only the credential that made a booking can move or cancel it, as only that
credential gets the booker's links. Another credential of the page, a
credential that replaced a revoked one included, gets `404`, and so does a
booking made on the booking page itself. To move such a booking, use the
booker's reschedule link.

### `POST /api/v1/pages/:page_id/bookings/:booking_id/cancel`

Cancels a booking made through the API. As with a move, only the
credential that made the booking can cancel it. Another credential of the
page, a credential that replaced a revoked one included, gets `404` and the
booking stays as it is; it can still read the booking with `bookings:read`.
A booking made on the booking page itself is also `404`. To cancel such a
booking, use the host's dashboard or the booker's cancel link.

```http
POST /api/v1/pages/12/bookings/d2c7b1e0-…/cancel
Authorization: Bearer syn_…
Content-Type: application/json
```

```json
{"reason": "The client moved the project review."}
```

| Field | Required | Rule |
|---|---|---|
| `reason` | no | Up to 500 characters. Sanitised as the booking form's text is. Blank is no reason. |

The body may be empty or `{}`. It answers `200` with the booking, as
above, and `Booking-Already-Cancelled: false`.

**The caller acts for the booker.** The API cancels as the booker's own
cancel link does, not as the host's dashboard does. So the booker's rules
apply:

- A booking can be cancelled until its meeting starts. A meeting that has
  started or is over is `409 not_cancellable` with `reason` `started` or
  `past`. Synantesis has no other minimum notice for a cancellation.
- A booking held for the host's approval is withdrawn: the hold is
  released and the request is cancelled.
- A `completed` or `expired` booking is `409 not_cancellable`.
- The attendee and the host get the usual cancellation emails, with the
  cancelled calendar invitation. The host's calendar event and the video
  room are removed, and the reminders are dropped.
- The host's `meeting.cancelled` webhooks fire, and Slack and Telegram are
  told. Those carry the `reason` (the cancellation emails do not).
- Group bookings and bookings only their host may manage cannot be made
  through the API, so they never reach this route. Their host cancels them
  from the dashboard.
- Paid bookings cannot be made through the API either. When they can, the
  booker's refund rules will apply: withdrawing a held paid request refunds
  it, and cancelling a confirmed paid booking refunds nothing by itself.
  The host's cancellation email says what they still hold, and the host
  refunds from the dashboard.

**Idempotent.** No `Idempotency-Key` is needed. Cancelling a booking that is
already `cancelled` (by this route, the booker's link, the host, or a
decline) changes nothing, sends nothing and answers `200` with the booking
and `Booking-Already-Cancelled: true`. The first `reason` stays. So after a
timeout or a `5xx`, retry.

## The booker's links

An agent books on its booker's behalf. Its booker may have no way into the
booking page at all, for example when the instance is behind an access
gateway that only lets agents through. So the booker's mail about a booking
made through the API sends them back to the agent to cancel or reschedule:

```text
<manage_url>?capability=<capability>&intent=reschedule
<manage_url>?capability=<capability>&intent=cancel
```

- **Which mail.** Every mail the booker gets about the booking that offers a
  change: the confirmation, the reminders, the "rescheduled" mail, the
  "request received" mail of a type that needs approval ("Withdraw your
  request") and the host's "choose a new time" mail. The `.ics` file is
  attached as before.
- **Which manage URL.** The brand's `manage_url` for a booking made on a
  brand's page ([BRANDED_DOMAINS.md](BRANDED_DOMAINS.md)), otherwise
  `SYNANTESIS_BOOKING_API_MANAGE_URL`. The URL's own query is kept.
- **No manage URL.** A booking made through the API never sends its booker
  to the booking page. With no manage URL for it, its booker's mail has no
  change links at all, and each such mail logs an error that says what to
  set: the brand's `manage_url`, or `SYNANTESIS_BOOKING_API_MANAGE_URL`.
  Issuing a credential for such a page prints the same note. The booker can
  still reply to the host.
- **Not changed.** Every booking made on the booking page keeps the booking
  page's links. The host's mail, the webhooks, the chat notifications and the
  `links` in this API's answers keep the booking page's links too. Turning
  the API off does not change the booker's links.
- **The capability.** It is opaque: URL-safe characters (`A-Z a-z 0-9 - _
  .`), at most 1024. It is signed by the instance, names one booking and the
  credential that made it, and is not the meeting's uid. It ends when the
  meeting ends; a move sends fresh links in its "rescheduled" mail. Changing
  the instance's `SECRET_KEY_BASE` ends every one in the wild.
- **What the agent does.** It resolves the capability with its own
  credential (`POST …/bookings/resolve`), then cancels or moves the booking
  with the operations above. No other credential can resolve it, so the
  capability alone lets nobody act. `intent` only says which change the
  booker clicked. Mail scanners and link previews open every link, so do
  not act when the page loads: confirm with the booker first.
- **Keep it out of logs.** Treat the capability like the booker's own link.
  Do not log it, and keep the manage page from sending it on in a `Referer`
  (`Referrer-Policy: no-referrer`).

## Idempotency

This section is about creating and moving bookings; cancelling is
idempotent by itself (see above).

Every `POST …/bookings` and `POST …/reschedule` needs an `Idempotency-Key`
header. Use a new random value, such as a UUID, for each booking or move
you intend, and send the same value again only to retry that request.

- The key is scoped to the credential, the page and the operation.
- A move's key is bound to the booking and to the body. A retry of a move
  that was made answers `200` with `Idempotent-Replayed: true` and the
  booking as it is now. It moves nothing and sends nothing.
- A retry with the same key and an equivalent body returns the original
  booking: `201`, the same `id`, `Idempotent-Replayed: true`. It books
  nothing and sends nothing. The body shows the booking as it is now. Key
  order, the offset `start` is written in, and the case and order of
  `guests` do not matter. Leaving out `duration_minutes` and sending the
  type's default length are different bodies.
- The same key with a different body is `422 idempotency_key_reused`.
- While the first request with a key is still running, a retry is
  `409 idempotency_key_in_use` with `Retry-After`. Retry after that time.
- A request that fails without booking (any `4xx` or `5xx` above) gives its
  key back, so a retry with the same key runs again.
- The booking (or the move) and its key are written in one database
  transaction. A
  request that times out on your side, or answers `5xx`, either booked (a
  retry replays it) or did not (a retry books). It never books twice. After
  a timeout or a `5xx`, always retry with the same key.
- A request that died on the server (a crash or a restart) holds its key
  for up to two minutes. After that, a retry takes the key over and runs.

## Daylight saving time

Free times are listed on the booker's wall clock in `timezone`, as the
booking page lists them, and returned as UTC instants.

- **Clocks go forward.** A wall-clock time that does not exist that day is
  not listed.
- **Clocks go back.** A wall-clock time that happens twice is listed once,
  at its first pass. Its second pass is refused as `not_offered`, as on the
  booking page.

To book a listed slot, send its `start` back unchanged with the same
`timezone`.

## Availability masking

A host can turn on availability masking for a meeting type (the meeting type
form, under "Availability masking"). It is off by default. The host sets the
share of open times to hide, from 0 to 70 percent, and a floor: the fewest
times that stay visible on a day that has any, at least 1.

Which times are hidden is fixed by the meeting type, the time itself and a
secret kept on the server. The booking page, every embed and this API list
the same times, on every request and from every device, and a booking that
removes one time does not change which of the others are hidden. Only the
floor can bring a hidden time back, on a day with few times left.

The availability route lists the masked set. A booking or a reschedule for a
hidden time is refused exactly as a time the schedule does not offer is:
`409 slot_unavailable` with reason `taken`, and the same "no longer
available" message on the booking page. Masking never
applies to group types, to types with fixed dates, to polls, or to events the
host creates.

## Brands

A page that a brand serves from its verified host
([BRANDED_DOMAINS.md](BRANDED_DOMAINS.md)) is booked under that brand, as the
brand's host would book it:

- the booking stores the brand's key;
- the booker's links are on the brand's host, or go to the brand's agent
  when the brand has a `manage_url` ("The booker's links");
- the booking's emails go out from the brand's sender.

The credential route names the brand. A page whose brand host is not
verified yet is booked on the canonical host, as the canonical host serves
it.

## Data and logs

- Tokens are never stored or logged. Requests are logged by path; the path
  holds no token and no meeting uid.
- The request parameters `attendee`, `answers`, `guests`, `phone` and
  `capability` are filtered from Phoenix's parameter log.
- The API's own log lines name the credential id and the booking id, never
  the attendee. A request refused by a rate limit is not logged.

## Roll back

Set `SYNANTESIS_BOOKING_API=false` (or unset it) and restart. Every
`/api/v1` route then answers `404`. Bookings already made through the API
are ordinary bookings: their emails and reminders go on working. Their
bookers' mail still links to the agent, which cannot resolve a capability
until the API is on again.

The schema change is additive: the tables `booking_api_credentials` and
`booking_api_requests`. A release from before the API never reads them, so
you can deploy it without rolling the migration back. If you also want the
tables gone, run this with the new release, before you switch back:

```bash
bin/tymeslot eval 'Ecto.Migrator.with_repo(Tymeslot.Repo, &Ecto.Migrator.run(&1, :down, to: 20261110120000))'
```

This deletes every credential and every idempotency record.
