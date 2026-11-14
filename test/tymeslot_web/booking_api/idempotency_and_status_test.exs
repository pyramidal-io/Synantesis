defmodule TymeslotWeb.BookingApi.IdempotencyAndStatusTest do
  @moduledoc """
  After a booking is created through the REST booking API
  (docs/BOOKING_API.md): idempotent retries, which replay it and book and
  queue nothing more; reading its status, which only the page's own
  credentials can; and a branded page's booking, which carries the brand's
  links and sender as a booking on the brand's host does.

  Synchronous: brands and the API's on/off switch are application
  configuration.
  """
  use TymeslotWeb.ConnCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings

  import Ecto.Query, only: [from: 2]
  import Mox
  import Tymeslot.BrandTestHelpers
  import Tymeslot.Factory
  import TymeslotWeb.BookingApiTestHelpers

  alias Ecto.Changeset
  alias Ecto.UUID
  alias Tymeslot.BookingApi
  alias Tymeslot.BookingApi.RequestSchema
  alias Tymeslot.Emails.EmailService
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.MeetingTypes.LocationOption
  alias Tymeslot.Repo
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!
  setup :setup_booking_api

  describe "idempotency keys" do
    test "a retry with the same key returns the first booking and books nothing more", ctx do
      body = booking_body(ctx)
      key = UUID.generate()

      first = post_booking(ctx.conn, ctx, body, key)
      created = json_response(first, 201)
      jobs_after_first = job_count()

      # The same request, with its time written in another offset: the
      # same booking.
      {:ok, start, 0} = DateTime.from_iso8601(body["start"])

      restated =
        Map.put(body, "start", start |> DateTime.shift_zone!(zone()) |> DateTime.to_iso8601())

      replay = post_booking(build_conn(), ctx, restated, key)

      assert json_response(replay, 201) == created
      assert get_resp_header(replay, "idempotent-replayed") == ["true"]
      assert meetings_of(ctx.user.id) == 1
      assert job_count() == jobs_after_first
    end

    test "a key reused with another request is refused", ctx do
      key = UUID.generate()
      body = booking_body(ctx)

      assert json_response(post_booking(ctx.conn, ctx, body, key), 201)

      changed = put_in(body, ["attendee", "name"], "Someone Else")
      conn = post_booking(build_conn(), ctx, changed, key)

      assert error_code(conn, 422) == "idempotency_key_reused"
      assert meetings_of(ctx.user.id) == 1
    end

    test "a key is scoped to the credential", ctx do
      {:ok, _second, other_token} = BookingApi.issue(ctx.page.id, "Second")
      key = UUID.generate()

      assert json_response(post_booking(ctx.conn, ctx, booking_body(ctx), key), 201)

      later = booking_body(ctx, %{"start" => start_at(ctx.date, ~T[15:00:00])})
      conn = post_booking(build_conn(), %{ctx | token: other_token}, later, key)

      assert get_resp_header(conn, "idempotent-replayed") == ["false"]
      assert json_response(conn, 201)
      assert meetings_of(ctx.user.id) == 2
    end

    test "a key held by a request still running is a 409 with Retry-After", ctx do
      body = booking_body(ctx)
      key = UUID.generate()
      hold_key(ctx, key, body, DateTime.add(DateTime.utc_now(), 90))

      conn = post_booking(ctx.conn, ctx, body, key)

      assert error_code(conn, 409) == "idempotency_key_in_use"
      assert [seconds] = get_resp_header(conn, "retry-after")
      assert String.to_integer(seconds) in 1..90
      assert meetings_of(ctx.user.id) == 0
    end

    test "a key left by a request that died is taken over once its lease is past", ctx do
      body = booking_body(ctx)
      key = UUID.generate()
      held = hold_key(ctx, key, body, DateTime.add(DateTime.utc_now(), -1))

      conn = post_booking(ctx.conn, ctx, body, key)

      assert %{"data" => %{"id" => id}} = json_response(conn, 201)
      assert id == held.id

      assert %RequestSchema{state: :completed, meeting_id: meeting_id} =
               Repo.get!(RequestSchema, id)

      assert Repo.get!(MeetingSchema, meeting_id).organizer_user_id == ctx.user.id
      assert meetings_of(ctx.user.id) == 1
    end
  end

  describe "booking status" do
    test "returns the booking as it is now", ctx do
      created = ctx.conn |> post_booking(ctx, booking_body(ctx)) |> json_response(201)
      id = created["data"]["id"]

      shown =
        build_conn()
        |> api(ctx.token)
        |> get("/api/v1/pages/#{ctx.page.id}/bookings/#{id}")
        |> json_response(200)

      assert shown == created

      meeting = Repo.get!(MeetingSchema, Repo.get!(RequestSchema, id).meeting_id)
      meeting |> Changeset.change(status: :cancelled) |> Repo.update!()

      assert %{"data" => %{"status" => "cancelled"}} =
               build_conn()
               |> api(ctx.token)
               |> get("/api/v1/pages/#{ctx.page.id}/bookings/#{id}")
               |> json_response(200)
    end

    test "a replacement credential for the page reads the bookings of a revoked one", ctx do
      %{"data" => %{"id" => id}} =
        ctx.conn |> post_booking(ctx, booking_body(ctx)) |> json_response(201)

      {:ok, _revoked} = BookingApi.revoke(ctx.credential.id)
      {:ok, _new, token} = BookingApi.issue(ctx.page.id, "Rotated", operations: ["bookings:read"])

      conn = build_conn() |> api(token) |> get("/api/v1/pages/#{ctx.page.id}/bookings/#{id}")
      assert %{"data" => %{"id" => ^id, "status" => "confirmed"}} = json_response(conn, 200)
    end

    test "only the credential that made a booking gets its links and location text", ctx do
      phone = %LocationOption{id: "call", kind: :phone, label: "Call", collect_from_guest: true}
      type = listed_type(ctx.page, ctx.user, locations: [phone])

      body =
        booking_body(ctx, %{
          "meeting_type_id" => type.id,
          "location" => %{"phone" => "+1 212 555 0100"}
        })

      %{"data" => %{"id" => id, "links" => links, "location" => location}} =
        ctx.conn |> post_booking(ctx, body) |> json_response(201)

      assert links["cancel"] =~ "/cancel"
      assert location["display"] =~ "212 555 0100"

      {:ok, _reader, token} =
        BookingApi.issue(ctx.page.id, "Status reader", operations: ["bookings:read"])

      conn = build_conn() |> api(token) |> get("/api/v1/pages/#{ctx.page.id}/bookings/#{id}")

      assert %{"data" => %{"links" => nil, "location" => %{"kind" => "phone", "display" => nil}}} =
               json_response(conn, 200)

      conn = build_conn() |> api(ctx.token) |> get("/api/v1/pages/#{ctx.page.id}/bookings/#{id}")
      assert %{"data" => %{"links" => ^links, "location" => ^location}} = json_response(conn, 200)
    end

    test "a booking of another page, a meeting uid or a malformed id is not found", ctx do
      other_page = insert(:booking_page, profile: ctx.profile, slug: "second-page")
      _other_type = listed_type(other_page, ctx.user, [])
      {:ok, _other, other_token} = BookingApi.issue(other_page.id, "Other page")

      %{"data" => %{"id" => id}} =
        ctx.conn |> post_booking(ctx, booking_body(ctx)) |> json_response(201)

      # The other page's credential, on its own page, with this page's booking id.
      conn =
        build_conn() |> api(other_token) |> get("/api/v1/pages/#{other_page.id}/bookings/#{id}")

      assert error_code(conn, 404) == "not_found"

      meeting_uid = Repo.one!(from(m in MeetingSchema, select: m.uid, limit: 1))

      for missing <- [UUID.generate(), meeting_uid, "not-a-uuid"] do
        conn =
          build_conn()
          |> api(ctx.token)
          |> get("/api/v1/pages/#{ctx.page.id}/bookings/#{missing}")

        assert error_code(conn, 404) == "not_found"
      end
    end
  end

  describe "a page a brand serves" do
    setup ctx do
      brand = brand("acme", ctx.page.id, manage_url: "https://agent.acme.example/manage")
      configure_brands([brand])
      verify(brand)
      %{brand: brand, conn: %{ctx.conn | host: canonical_host()}}
    end

    test "is booked under the brand, with the brand's links", ctx do
      conn = post_booking(ctx.conn, ctx, booking_body(ctx))
      assert %{"data" => data} = json_response(conn, 201)

      meeting = Repo.one!(from(m in MeetingSchema, where: m.organizer_user_id == ^ctx.user.id))
      assert meeting.brand_key == "acme"

      assert data["links"]["cancel"] ==
               "https://acme.brand.test/riley/meeting/#{meeting.uid}/cancel"

      assert data["links"]["calendar"] ==
               "https://acme.brand.test/riley/meeting/#{meeting.uid}/calendar.ics"

      body =
        build_conn()
        |> Map.put(:host, canonical_host())
        |> api(ctx.token)
        |> get("/api/v1/credential")
        |> json_response(200)

      assert body["data"]["page"]["brand"] == %{
               "key" => "acme",
               "name" => "Brand ACME",
               "host" => "acme.brand.test"
             }
    end

    test "its confirmation goes out from the brand's sender with the brand's agent links", ctx do
      Application.put_env(:tymeslot, :email_service_module, EmailService)
      Application.put_env(:swoosh, :shared_test_process, self())

      on_exit(fn ->
        Application.put_env(:tymeslot, :email_service_module, Tymeslot.EmailServiceMock)
        Application.delete_env(:swoosh, :shared_test_process)
      end)

      body = booking_body(ctx, %{"attendee" => %{"name" => "Ada", "email" => "ada@example.com"}})

      assert %{"data" => %{"id" => id}} =
               ctx.conn |> post_booking(ctx, body) |> json_response(201)

      meeting_id = Repo.get!(RequestSchema, id).meeting_id
      meeting = Repo.get!(MeetingSchema, meeting_id)

      args = %{"action" => "send_confirmation_emails", "meeting_id" => meeting_id}
      assert_enqueued(worker: EmailWorker, args: args)
      assert :ok = perform_job(EmailWorker, args)

      attendee_email =
        Enum.find(collect_emails(), fn email ->
          Enum.any?(email.to, &(elem(&1, 1) == "ada@example.com"))
        end)

      assert attendee_email.from == {"Brand ACME Bookings", "bookings@acme.brand.test"}

      # The booker's change links go to the brand's agent, not the brand's host.
      assert attendee_email.html_body =~ "https://agent.acme.example/manage?capability="
      refute attendee_email.html_body =~ meeting.uid
    end

    test "is not reachable on the brand's own host", ctx do
      conn =
        build_conn()
        |> Map.put(:host, "acme.brand.test")
        |> api(ctx.token)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("idempotency-key", "k")
        |> post("/api/v1/pages/#{ctx.page.id}/bookings", Jason.encode!(booking_body(ctx)))

      assert conn.status == 421
      assert meetings_of(ctx.user.id) == 0
    end
  end
end
