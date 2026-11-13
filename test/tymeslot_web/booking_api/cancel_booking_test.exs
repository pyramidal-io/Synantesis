defmodule TymeslotWeb.BookingApi.CancelBookingTest do
  @moduledoc """
  Cancelling a booking through the REST booking API (docs/BOOKING_API.md):
  on the booker's behalf, with the booker's cancellation emails and the
  `meeting.cancelled` webhook; idempotent, so a cancelled booking answers as
  it is; refused once the meeting has started, is over or has expired; and
  bound, like every route, to the credential's page and operations.

  Synchronous: brands and the API's on/off switch are application
  configuration.
  """
  use TymeslotWeb.ConnCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import TymeslotWeb.BookingApiTestHelpers

  alias Ecto.Changeset
  alias Ecto.UUID
  alias Tymeslot.BookingApi
  alias Tymeslot.BookingApi.CancelRequest
  alias Tymeslot.BookingApi.RequestSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.WebhookWorker

  setup :verify_on_exit!
  setup :setup_booking_api

  setup ctx do
    setup_config(:tymeslot, feature_access_checker: Tymeslot.Features.DefaultAccessChecker)
    webhook = insert(:webhook, user: ctx.user, events: ["meeting.cancelled"], is_active: true)
    %{webhook: webhook}
  end

  describe "cancelling a booking" do
    test "cancels a confirmed booking on the booker's behalf", ctx do
      id = book(ctx)

      conn = cancel(ctx, id, %{"reason" => "  Something came up.  "})

      assert %{"data" => data} = json_response(conn, 200)
      assert get_resp_header(conn, "booking-already-cancelled") == ["false"]
      assert data["id"] == id
      assert data["status"] == "cancelled"
      assert {:ok, _at, 0} = DateTime.from_iso8601(data["cancelled_at"])

      meeting = meeting_of(id)
      assert meeting.status == :cancelled
      assert meeting.cancellation_reason == "Something came up."

      # The booker's cancellation emails and the host's webhook, as the
      # booker's own cancel link sends them.
      assert_enqueued(
        worker: EmailWorker,
        args: %{"action" => "send_cancellation_emails", "meeting_id" => meeting.id}
      )

      assert_enqueued(
        worker: WebhookWorker,
        args: %{
          "webhook_id" => ctx.webhook.id,
          "event_type" => "meeting.cancelled",
          "meeting_id" => meeting.id
        }
      )
    end

    test "a reason is optional, and the body may be empty", ctx do
      id = book(ctx)

      conn =
        build_conn()
        |> api(ctx.token)
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/pages/#{ctx.page.id}/bookings/#{id}/cancel", "")

      assert %{"data" => %{"status" => "cancelled"}} = json_response(conn, 200)
      assert meeting_of(id).cancellation_reason == nil

      id = book(ctx, ~T[15:00:00])
      assert json_response(cancel(ctx, id, %{"reason" => "   "}), 200)
      assert meeting_of(id).cancellation_reason == nil
    end

    test "withdraws a booking held for the host's approval", ctx do
      type = listed_type(ctx.page, ctx.user, requires_approval: true, approval_window_hours: 24)

      %{"data" => %{"id" => id, "status" => "awaiting_approval"}} =
        ctx.conn
        |> post_booking(ctx, booking_body(ctx, %{"meeting_type_id" => type.id}))
        |> json_response(201)

      conn = cancel(ctx, id, %{"reason" => "No longer needed"})

      assert %{"data" => %{"status" => "cancelled"}} = json_response(conn, 200)
      meeting = meeting_of(id)
      assert meeting.status == :cancelled
      assert meeting.cancellation_reason == "No longer needed"
    end

    test "another credential of the page may read the booking but not cancel it", ctx do
      id = book(ctx)

      {:ok, _revoked} = BookingApi.revoke(ctx.credential.id)

      {:ok, _new, token} =
        BookingApi.issue(ctx.page.id, "Rotated", operations: ["bookings:read", "bookings:cancel"])

      conn = cancel(%{ctx | token: token}, id)

      assert error_code(conn, 404) == "not_found"
      assert meeting_of(id).status != :cancelled
      refute_enqueued(worker: EmailWorker, args: %{"action" => "send_cancellation_emails"})

      read =
        build_conn()
        |> api(token)
        |> get("/api/v1/pages/#{ctx.page.id}/bookings/#{id}")

      assert %{"data" => %{"id" => ^id, "links" => nil}} = json_response(read, 200)
    end
  end

  describe "idempotency" do
    test "cancelling again answers with the booking and sends nothing more", ctx do
      id = book(ctx)

      first = ctx |> cancel(id, %{"reason" => "First"}) |> json_response(200)
      jobs_after_first = job_count()

      again = cancel(ctx, id, %{"reason" => "Second"})

      assert json_response(again, 200) == first
      assert get_resp_header(again, "booking-already-cancelled") == ["true"]
      assert job_count() == jobs_after_first
      assert meeting_of(id).cancellation_reason == "First"
    end

    test "a booking the host cancelled answers as cancelled", ctx do
      id = book(ctx)
      id |> meeting_of() |> update_meeting(status: :cancelled)
      jobs_before = job_count()

      conn = cancel(ctx, id)

      assert %{"data" => %{"status" => "cancelled"}} = json_response(conn, 200)
      assert get_resp_header(conn, "booking-already-cancelled") == ["true"]
      assert job_count() == jobs_before
    end
  end

  describe "a booking that cannot be cancelled" do
    test "is a 409 once the meeting has started or is over, and stays as it was", ctx do
      for {start_offset, end_offset, reason} <- [
            {-600, 1200, "started"},
            {-7200, -5400, "past"}
          ] do
        id = book(ctx)
        now = DateTime.utc_now(:second)

        id
        |> meeting_of()
        |> update_meeting(
          start_time: DateTime.add(now, start_offset),
          end_time: DateTime.add(now, end_offset)
        )

        conn = cancel(ctx, id)

        assert error_code(conn, 409) == "not_cancellable"
        assert json_response(conn, 409)["error"]["details"] == %{"reason" => reason}
        assert meeting_of(id).status == :confirmed

        # Free the slot for the next case.
        id |> meeting_of() |> update_meeting(status: :completed)
      end
    end

    test "is a 409 for a held request that expired", ctx do
      id = book(ctx)
      id |> meeting_of() |> update_meeting(status: :expired)

      conn = cancel(ctx, id)

      assert json_response(conn, 409)["error"]["details"] == %{"reason" => "expired"}
      assert meeting_of(id).status == :expired
    end
  end

  describe "scope" do
    test "needs the bookings:cancel operation", ctx do
      id = book(ctx)

      {:ok, _reader, token} =
        BookingApi.issue(ctx.page.id, "Reader", operations: ["bookings:read", "bookings:create"])

      conn = cancel(%{ctx | token: token}, id)

      assert error_code(conn, 403) == "forbidden_operation"
      assert meeting_of(id).status == :confirmed
    end

    test "another page's booking, a meeting uid or a malformed id is not found", ctx do
      id = book(ctx)
      meeting_uid = meeting_of(id).uid

      other_page = insert(:booking_page, profile: ctx.profile, slug: "second-page")
      {:ok, _other, other_token} = BookingApi.issue(other_page.id, "Other page")

      conn =
        build_conn()
        |> api(other_token)
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/pages/#{other_page.id}/bookings/#{id}/cancel", "{}")

      assert error_code(conn, 404) == "not_found"

      for missing <- [UUID.generate(), meeting_uid, "not-a-uuid"] do
        assert error_code(cancel(ctx, missing), 404) == "not_found"
      end

      assert meeting_of(id).status == :confirmed
    end
  end

  describe "the request itself" do
    test "checks the body", ctx do
      id = book(ctx)
      too_long = String.duplicate("a", CancelRequest.max_reason_length() + 1)

      for {body, field} <- [
            {%{"reason" => too_long}, "reason"},
            {%{"reason" => 42}, "reason"},
            {%{"why" => "typo"}, "why"}
          ] do
        conn = cancel(ctx, id, body)

        assert error_code(conn, 422) == "validation_failed"
        assert Map.has_key?(json_response(conn, 422)["error"]["details"], field)
      end

      conn =
        build_conn()
        |> api(ctx.token)
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/pages/#{ctx.page.id}/bookings/#{id}/cancel", "[]")

      assert error_code(conn, 422) == "validation_failed"

      conn =
        build_conn()
        |> api(ctx.token)
        |> post("/api/v1/pages/#{ctx.page.id}/bookings/#{id}/cancel")

      assert error_code(conn, 415) == "unsupported_media_type"
      assert meeting_of(id).status == :confirmed
    end
  end

  defp book(ctx, time \\ ~T[14:00:00]) do
    body = booking_body(ctx, %{"start" => start_at(ctx.date, time)})
    %{"data" => %{"id" => id}} = build_conn() |> post_booking(ctx, body) |> json_response(201)
    id
  end

  defp cancel(ctx, id, body \\ %{}) do
    build_conn()
    |> api(ctx.token)
    |> put_req_header("content-type", "application/json")
    |> post("/api/v1/pages/#{ctx.page.id}/bookings/#{id}/cancel", Jason.encode!(body))
  end

  defp meeting_of(id), do: Repo.get!(MeetingSchema, Repo.get!(RequestSchema, id).meeting_id)

  defp update_meeting(meeting, changes),
    do: meeting |> Changeset.change(changes) |> Repo.update!()
end
