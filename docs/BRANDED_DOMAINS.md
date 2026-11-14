# Branded booking domains

One Synantesis instance can serve several brands from one organiser's
scheduling data. Each brand has:

- its own HTTPS hostname, which shows one booking page;
- its own sender, from which that page's booking mail goes out;
- optionally its own email logo and accent colour.

The canonical host (`PHX_HOST`) keeps the dashboard, sign-in, OAuth callbacks,
webhooks and every page that is not a brand's.

Without brands, nothing changes: the instance answers on any host it reaches,
as before.

## What a brand changes

| Area | Canonical host (`PHX_HOST`) | A brand's host |
|---|---|---|
| Booking pages | Every page that is not a brand's. A brand's page redirects to the brand's host, at the same step, once that hostname is verified. An owner's verified preview and a reschedule stay here. | The brand's page only. `/` and the owner's own addresses open it, keeping the step and the query. Other pages and other organisers are not found. |
| A booking's links (cancel, reschedule, calendar, seat, guest RSVP, payment return) | Every booking, branded or not | Bookings made under this brand only, in the path or the query (`reschedule_meeting_uid`, `reschedule_seat_token`) |
| Dashboard, sign-in, OAuth callbacks, webhooks, admin | Served | A `GET` redirects to the same path on the canonical host. Other methods get `421`. |
| Any other host | `421 Misdirected Request` (except `/healthcheck`) | |

A booking made on a brand's host stores the brand's key (`meetings.brand_key`).
The key decides the booking's identity from then on:

- **Links.** The booker's links (cancel, reschedule, calendar, seat, guest RSVP,
  payment return, "book again") use the brand's origin. The host's own links
  (dashboard, request review) stay on the canonical host. A booking that an
  agent made through the booking API is the exception when the brand has a
  `manage_url`: its booker's cancel and reschedule links go to that agent
  (see `manage_url` below).
- **Mail.** Confirmation, reminder, cancellation, reschedule, end-change,
  booking-request and refund mail goes out from the brand's sender. This
  covers mail to the booker, the guests and the host. The mail names the
  brand, and its logo links to the brand's host.
- **Logo and accent.** The same mail shows the brand's `logo` and uses the
  brand's `accent` for its stage band, buttons and links, when the brand sets
  them. A brand without a `logo` shows the instance's email logo; one without
  an `accent` uses the instance's accent. Mail with no brand is unchanged. The
  footer attribution ("Sent with care by Synantesis") is the same for every
  brand and cannot be configured.
- **Reply-To.** It is unchanged: it is the other party of the booking.
- **Other mail.** Account, poll, integration and operator mail keeps the
  instance sender.
- **Look-up time.** The brand is read when the mail is sent, not when the
  booking was made. A renamed or deleted page changes neither the links nor
  the sender.
- **Older bookings.** Bookings made before brands, or on the canonical host,
  have no brand. They keep the instance sender and the canonical links.

A brand's page is booked on the brand's host only, once its hostname is
verified. The canonical host refuses a new booking of that page.

Two brands of one organiser share the organiser's availability, booking
limits and booking lock. The same slot cannot be booked through both.

A group meeting type is the exception. The participants of a session share
one meeting, and one meeting has one brand. So a group type is bookable under
a brand only while the brand's page is the only place that offers it:

- it is not listed on another page;
- it is hidden from the profile's own page.

A session started under one brand does not take a seat booked under another.

## Configure

Write the brands to a JSON file and point `SYNANTESIS_BRANDS_FILE` at it.
`URL_SCHEME` must be `https`.

```json
{
  "brands": [
    {
      "key": "acme",
      "name": "Acme Coaching",
      "host": "book.acme.example",
      "booking_page_id": 12,
      "from_name": "Acme Coaching",
      "from_email": "bookings@acme.example",
      "logo": "/etc/synantesis/acme-logo.png",
      "accent": "#7c3aed",
      "manage_url": "https://acme.example/bookings/manage"
    }
  ]
}
```

- `key` is stored on bookings. Never give it to another brand.
- `booking_page_id` is the id of the page the host shows. `list()` below
  shows each brand's page as `username/slug`.
- Keys, hosts and pages are each unique across brands. No host may be the
  canonical host.
- `logo`, `accent` and `manage_url` are optional. Every other field is
  required. An unknown field, a bad value or an unreadable file stops the
  boot with the reason.
- `logo` is the absolute path of a PNG file, at most 512 KiB, readable by the
  app at boot. Keep the file on a volume that survives a rebuild. If the file
  disappears later, the brand's mail falls back to the instance's logo and a
  warning is logged. Use a wide logo on a transparent or light background; the
  mail shows it at 150 px wide.
- `accent` is a `#rrggbb` colour (`#rgb` is accepted). It works as the
  instance accent does (admin settings, email branding): the accent itself is
  kept as given, and the darker band, link and text colours are derived from
  it and darkened until they stay readable.
- `manage_url` is the agent that books the brand's page through the booking
  API ([BOOKING_API.md](BOOKING_API.md), "The booker's links"). The booker of
  a booking that agent made is sent there to cancel or reschedule, in every
  mail they get about it. It must be an absolute `https` URL, at most 1024
  bytes, with no user info and no fragment. It may have a query, but not the
  names `capability` or `intent`, which the link adds. When one agent serves
  several brands (or brands and the unbranded pages), give each brand's
  `manage_url` a query naming the brand, such as `?brand=acme`: a capability
  resolves only with the credential that made the booking, so the agent must
  know which brand's credential to use. Without `manage_url`, those
  bookers get no change links at all, never the brand host's, and each such
  mail logs an error naming the brand. The instance's
  `SYNANTESIS_BOOKING_API_MANAGE_URL` is for unbranded bookings only and is
  never used for a brand's.

Keep the file with the deployment's other configuration under version
control. A configured brand routes nothing and sends nothing until it is
verified.

## Proxy and TLS

Route each brand's hostname to the same container as `PHX_HOST`. Terminate
TLS for it with a valid certificate. Keep these rules:

- **Host header.** Pass the original `Host` header through unchanged.
  Synantesis decides the brand from the request's own `Host` header.
  It never reads `X-Forwarded-Host`, so a client cannot claim another host
  through a header. The proxy must not rewrite `Host` to `PHX_HOST`.
- **WebSockets.** Let WebSocket upgrades through on every brand's hostname, as
  on `PHX_HOST`. A booking page's LiveView socket connects to the host that
  served the page. The socket's origin is accepted when it is a verified
  brand's `https://` origin. Leave brand origins out of `WS_ALLOWED_ORIGINS`.
- **Socket host.** Each LiveView mount checks the host the socket itself
  reached, not the URL the browser reports. A socket opened on one brand's
  host cannot show another brand's page.
- **Session cookie.** The cookie is host-only. Nobody signs in on a brand's
  host, because sign-in is on the canonical host.

## Verify

Run each command on the live node. In Docker, prefix it with
`docker exec -it <container>`. Each command prints a last line that starts
with `PASSED:` or `FAILED:`.

1. Check the brands and their pages:

   ```bash
   bin/tymeslot rpc 'Tymeslot.Release.Brands.list()'
   ```

2. Verify the hostname:

   ```bash
   bin/tymeslot rpc 'Tymeslot.Release.Brands.verify_host("acme")'
   ```

   The instance fetches `https://<host>/.well-known/synantesis-brand/<nonce>`.
   It verifies the certificate and does not follow redirects. Only this
   instance at that hostname answers with the expected HMAC, which is keyed
   by `SECRET_KEY_BASE`. Until the hostname is verified, the brand's host
   answers this check and nothing else, and the canonical host goes on
   serving the brand's page unbranded.

3. Verify the sender. First, verify the address or its domain with the mail
   provider. For Postmark, that is a sender signature, or a domain with DKIM
   and Return-Path records. Then send a code from the brand's address to a
   mailbox you read:

   ```bash
   bin/tymeslot rpc 'Tymeslot.Release.Brands.send_sender_check("acme", "ops@example.com")'
   ```

   A provider that refuses the address fails here. When the message arrives,
   confirm the code within an hour:

   ```bash
   bin/tymeslot rpc 'Tymeslot.Release.Brands.confirm_sender("acme", "ABCD1234")'
   ```

4. Check the brand's mail. The checks above prove the hostname and the
   sender, not the look of the mail. Once both are verified, book a test
   slot through the brand's own hostname, with an address you read. Open the
   confirmation mail and check that:

   - the From name and address are the brand's;
   - the header logo is the brand's `logo`, and links to the brand's host;
   - the stage band and links use colours of the brand's `accent`;
   - the footer still reads "Sent with care by Synantesis".

   Compare it with a booking made on the canonical host, which must show the
   instance's logo and accent. A brand without a `logo` or `accent` shows the
   instance's, so a mail that looks like the instance's is correct for such a
   brand. If the brand has a `logo` but the mail shows the instance's, look
   for the log line "Configured email logo is missing": the file is gone or
   unreadable at the path in the brands file. Cancel the test booking
   afterwards.

A verification holds for the exact hostname or address that was checked.
If you change either one in the file, verify it again.

To withdraw a verification, run:

```bash
bin/tymeslot rpc 'Tymeslot.Release.Brands.revoke("acme", :sender)'
```

Use `:host` for the hostname.

## When a brand cannot send

The mail of a branded booking is never sent under another identity. It is
held when any of these is true:

- the brand's key is no longer configured;
- its hostname is not verified;
- its sender is not verified.

The email job then waits and tries again every ten minutes. Each try logs an
error and raises the admin alert `brand_sender_unavailable`. Alerts for one
brand collapse into one. Fix the configuration or verify again, and the held
mail goes out. After a week the job is discarded and recorded as an error.

One notice is not a job: the guest notice sent when a host declines a booking
request, or the request expires. When the brand cannot send, that notice is
not sent. The same error and alert are raised.

## Roll back

The schema change is additive:

- the nullable column `meetings.brand_key`;
- the table `brand_verifications`.

To turn brands off, unset `SYNANTESIS_BRANDS_FILE` and restart. Every host is
then served as before. Branded bookings keep their `brand_key`, but with no
brand configured it is ignored:

- their mail goes out from the instance sender;
- their links go to the canonical host.

This is different from removing one brand while others stay configured.
Then that brand's bookings are held, as in "When a brand cannot send".

To run a release from before branded domains, deploy it as it is. It never
reads the new column or table, so you do not need to roll back the
migration. If you also want the schema gone, run:

```bash
bin/tymeslot eval 'Ecto.Migrator.with_repo(Tymeslot.Repo, &Ecto.Migrator.run(&1, :down, to: 20261108120000))'
```

Run it with the new release, before you switch back to the old one.
