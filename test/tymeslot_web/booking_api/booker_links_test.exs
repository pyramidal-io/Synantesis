defmodule TymeslotWeb.BookingApi.BookerLinksTest do
  @moduledoc """
  The booker's links for a booking made through the REST booking API
  (docs/BOOKING_API.md, "The booker's links"): every lifecycle mail sends
  the booker to the agent that made the booking, with a capability that is
  not the meeting's uid, or no change links when there is no manage URL
  for it; the organiser and a booking made on the booking page keep the
  booking page's links; and the agent resolves the capability
  with its own credential, which no other credential can.

  Synchronous: brands, the API's switch and its manage URL are application
  configuration.
  """
  use TymeslotWeb.ConnCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings

  import ExUnit.CaptureLog
  import Mox
  import Tymeslot.BrandTestHelpers
  import Tymeslot.Factory
  import TymeslotWeb.BookingApiTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.BookingApi
  alias Tymeslot.BookingApi.BookerCapability
  alias Tymeslot.BookingApi.BookerLinks
  alias Tymeslot.BookingApi.RequestSchema
  alias Tymeslot.Bookings.MeetingLinks
  alias Tymeslot.Emails.AppointmentBuilder
  alias Tymeslot.Emails.EmailService
  alias Tymeslot.Emails.Templates.AppointmentReminder
  alias Tymeslot.Emails.Templates.AppointmentRescheduled
  alias Tymeslot.Emails.Templates.BookingRequestReceived
  alias Tymeslot.Emails.Templates.RescheduleRequest
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Workers.EmailWorker

  @default "https://agent.example/manage"
  @brand_agent "https://acme-agent.example/bookings?lang=en"

  setup :verify_on_exit!
  setup :setup_booking_api

  describe "the booker's mail for a booking made through the API" do
    setup do
      default_manage_url(@default)
    end

    test "sends the booker to the agent, with a capability and not the uid", ctx do
      deliver_mail()
      body = booking_body(ctx, %{"attendee" => %{"name" => "Ada", "email" => "ada@example.com"}})
      %{"data" => %{"id" => id}} = ctx.conn |> post_booking(ctx, body) |> json_response(201)
      meeting = meeting_of(id)

      args = %{"action" => "send_confirmation_emails", "meeting_id" => meeting.id}
      assert :ok = perform_job(EmailWorker, args)

      emails = collect_emails()
      attendee = Enum.find(emails, &to?(&1, "ada@example.com"))
      organizer = Enum.find(emails, &to?(&1, meeting.organizer_email))

      capability = capability_in(attendee.text_body, @default, "cancel")
      assert capability == capability_in(attendee.text_body, @default, "reschedule")
      assert attendee.html_body =~ @default <> "?capability=" <> capability

      # Neither the mail nor the capability carries the booker's bearer uid.
      refute attendee.html_body =~ meeting.uid
      refute attendee.text_body =~ meeting.uid
      refute capability =~ meeting.uid
      refute decoded_payload(capability) =~ meeting.uid

      # The calendar file still goes with it.
      assert Enum.any?(attendee.attachments, &String.ends_with?(&1.filename, ".ics"))

      # The organiser keeps the booking page's links.
      assert organizer.html_body =~ "/riley/meeting/#{meeting.uid}/cancel"
      refute organizer.html_body =~ @default

      # And the capability resolves to the booking for the agent.
      assert %{"data" => %{"id" => ^id}} = ctx |> resolve(capability) |> json_response(200)
    end

    test "the reminder, the rescheduled mail and the host's request for a new time do too",
         ctx do
      meeting = ctx |> book() |> meeting_of()

      reminder = AppointmentBuilder.from_meeting(meeting, %{value: 30, unit: "minutes"})
      reminder_email = AppointmentReminder.render(:attendee, meeting.attendee_email, reminder)
      assert_agent_links(reminder_email, meeting.uid)

      moved = AppointmentBuilder.for_reschedule(meeting, meeting)

      moved_email = AppointmentRescheduled.render(:attendee, meeting.attendee_email, moved)
      assert_agent_links(moved_email, meeting.uid)

      requested = %{meeting | reschedule_requested_at: DateTime.utc_now(:second)}
      email = RescheduleRequest.render(requested)
      assert email.html_body =~ @default <> "?capability="
      refute email.html_body =~ meeting.uid
    end

    test "a request held for the host's approval sends its withdraw link to the agent", ctx do
      type = listed_type(ctx.page, ctx.user, requires_approval: true, approval_window_hours: 24)

      %{"data" => %{"id" => id}} =
        ctx.conn
        |> post_booking(ctx, booking_body(ctx, %{"meeting_type_id" => type.id}))
        |> json_response(201)

      meeting = meeting_of(id)
      email = BookingRequestReceived.render(meeting)

      capability = capability_in(email.text_body, @default, "cancel")
      refute email.html_body =~ meeting.uid
      assert %{"data" => %{"id" => ^id}} = ctx |> resolve(capability) |> json_response(200)
    end

    test "the organiser's copy of the payload keeps the booking page's links", ctx do
      meeting = ctx |> book() |> meeting_of()
      details = AppointmentBuilder.from_meeting(meeting)
      web = MeetingLinks.for_meeting(meeting)

      assert details.cancel_url =~ @default <> "?capability="
      assert details.reschedule_url =~ "&intent=reschedule"

      organizer = AppointmentBuilder.organizer_copy(details, meeting)
      assert organizer.cancel_url == web.cancel_url
      assert organizer.reschedule_url == web.reschedule_url
      assert organizer.cancel_url =~ meeting.uid
    end

    test "without a manage URL, fails closed: no change links, and the operator is told",
         ctx do
      meeting = ctx |> book() |> meeting_of()
      default_manage_url(nil)

      log =
        capture_log(fn ->
          details = AppointmentBuilder.from_meeting(meeting)
          assert details.cancel_url == nil
          assert details.reschedule_url == nil

          # The organiser keeps theirs.
          organizer = AppointmentBuilder.organizer_copy(details, meeting)
          assert organizer.cancel_url =~ "/riley/meeting/#{meeting.uid}/cancel"

          reminder = AppointmentBuilder.from_meeting(meeting, %{value: 30, unit: "minutes"})
          email = AppointmentReminder.render(:attendee, meeting.attendee_email, reminder)
          refute email.html_body =~ meeting.uid
          refute email.text_body =~ meeting.uid
          refute email.text_body =~ "/meeting/"

          # The host's "choose a new time" mail still goes, without a link.
          requested = %{meeting | reschedule_requested_at: DateTime.utc_now(:second)}
          request = RescheduleRequest.render(requested)
          refute request.html_body =~ meeting.uid
          refute request.text_body =~ meeting.uid
        end)

      assert log =~ "Booking API booking has no manage URL"
      assert log =~ "Set SYNANTESIS_BOOKING_API_MANAGE_URL"
      assert BookerLinks.missing_manage_url(ctx.page.id) =~ "SYNANTESIS_BOOKING_API_MANAGE_URL"
    end

    test "turning the API off does not send the booker to the booking page", ctx do
      meeting = ctx |> book() |> meeting_of()
      api_switch(false)

      assert MeetingLinks.for_booker(meeting).cancel_url =~ @default <> "?capability="
      assert BookerLinks.missing_manage_url(ctx.page.id) == nil
    end
  end

  describe "a booking made on the booking page" do
    test "keeps the booking page's links, manage URL or not", ctx do
      default_manage_url(@default)

      meeting =
        insert(:meeting,
          organizer_user_id: ctx.user.id,
          booking_page_id: ctx.page.id
        )

      details = AppointmentBuilder.from_meeting(meeting)

      assert details.cancel_url =~ "/riley/meeting/#{meeting.uid}/cancel"
      refute details.cancel_url =~ @default
      assert MeetingLinks.for_booker(meeting) == MeetingLinks.for_meeting(meeting)
    end
  end

  describe "a page a brand serves" do
    setup ctx do
      default_manage_url(@default)
      %{conn: %{ctx.conn | host: canonical_host()}}
    end

    test "sends its bookers to the brand's agent, not the default one", ctx do
      brand = brand("acme", ctx.page.id, manage_url: @brand_agent)
      configure_brands([brand])
      verify(brand)

      meeting = ctx |> book() |> meeting_of()
      assert meeting.brand_key == "acme"

      details = AppointmentBuilder.from_meeting(meeting)

      assert String.starts_with?(details.cancel_url, @brand_agent <> "&capability=")
      assert String.ends_with?(details.cancel_url, "&intent=cancel")
      refute details.cancel_url =~ @default

      # The organiser's stay on the brand's booking page, as before.
      organizer = AppointmentBuilder.organizer_copy(details, meeting)
      assert organizer.cancel_url == "https://acme.brand.test/riley/meeting/#{meeting.uid}/cancel"
    end

    test "a brand without a manage URL fails closed, never using the default", ctx do
      brand = brand("acme", ctx.page.id)
      configure_brands([brand])
      verify(brand)

      meeting = ctx |> book() |> meeting_of()

      log =
        capture_log(fn ->
          details = AppointmentBuilder.from_meeting(meeting)
          assert details.cancel_url == nil
          assert details.reschedule_url == nil
        end)

      assert log =~ ~s(Set manage_url for brand "acme" in SYNANTESIS_BRANDS_FILE)
      assert BookerLinks.missing_manage_url(ctx.page.id) =~ ~s(brand "acme")
    end
  end

  describe "POST /api/v1/pages/:page_id/bookings/resolve" do
    setup do
      default_manage_url(@default)
    end

    test "answers the credential that made the booking with it, which it may then cancel",
         ctx do
      id = book(ctx)
      capability = capability_for(id)

      assert %{"data" => data} = ctx |> resolve(capability) |> json_response(200)
      assert data["id"] == id
      assert data["status"] == "confirmed"
      assert data["links"]["cancel"] =~ "/riley/meeting/"

      cancelled =
        build_conn()
        |> api(ctx.token)
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/pages/#{ctx.page.id}/bookings/#{id}/cancel", "{}")

      assert %{"data" => %{"status" => "cancelled"}} = json_response(cancelled, 200)

      # A cancelled booking still resolves, as it is.
      assert %{"data" => %{"status" => "cancelled"}} =
               ctx |> resolve(capability) |> json_response(200)
    end

    test "no other credential can use the capability", ctx do
      id = book(ctx)
      capability = capability_for(id)

      # Another credential of the same page, which may read the booking.
      {:ok, _other, other_token} =
        BookingApi.issue(ctx.page.id, "Other agent", operations: ["bookings:read"])

      assert error_code(resolve(%{ctx | token: other_token}, capability), 404) == "not_found"

      # A credential of another page of the same host, on its own page.
      page = insert(:booking_page, profile: ctx.profile, slug: "other-page")
      {:ok, _foreign, foreign_token} = BookingApi.issue(page.id, "Foreign agent")
      foreign = %{ctx | token: foreign_token, page: page}
      assert error_code(resolve(foreign, capability), 404) == "not_found"

      # Even when the meeting is over, the other credential learns nothing.
      meeting = meeting_of(id)
      ended = DateTime.add(DateTime.utc_now(:second), -3600, :second)
      update_meeting(meeting, start_time: DateTime.add(ended, -1800, :second), end_time: ended)
      assert error_code(resolve(%{ctx | token: other_token}, capability), 404) == "not_found"
    end

    test "a capability signed for the right booking but another credential is refused", ctx do
      id = book(ctx)
      meeting = meeting_of(id)

      {:ok, other, other_token} =
        BookingApi.issue(ctx.page.id, "Other agent", operations: ["bookings:read"])

      forged = BookerCapability.sign(id, other.id, meeting.end_time)
      assert error_code(resolve(%{ctx | token: other_token}, forged), 404) == "not_found"
      assert error_code(resolve(ctx, forged), 404) == "not_found"
    end

    test "the link ends with the meeting", ctx do
      id = book(ctx)
      meeting = meeting_of(id)
      capability = capability_for(id)

      # Moved to end earlier than the link said, and that end has passed.
      ended = DateTime.add(DateTime.utc_now(:second), -60, :second)
      update_meeting(meeting, start_time: DateTime.add(ended, -1800, :second), end_time: ended)
      assert error_code(resolve(ctx, capability), 410) == "link_expired"

      # A link made for an end that has passed, though the meeting is ahead.
      other = book(ctx, ~T[15:00:00])
      past = DateTime.add(DateTime.utc_now(), -1, :second)
      stale = BookerCapability.sign(other, ctx.credential.id, past)
      assert error_code(resolve(ctx, stale), 410) == "link_expired"
    end

    test "refuses what is no capability of this instance", ctx do
      id = book(ctx)
      meeting = meeting_of(id)
      capability = capability_for(id)

      tampered = String.slice(capability, 0..-3//1) <> "xx"

      for value <- [meeting.uid, id, tampered, "not a token"] do
        assert error_code(resolve(ctx, value), 404) == "not_found"
      end
    end

    test "checks the request", ctx do
      assert %{"details" => %{"capability" => ["is required"]}} = resolve_error(ctx, %{}, 422)

      assert %{"details" => %{"capability" => ["must be a string"]}} =
               resolve_error(ctx, %{"capability" => 12}, 422)

      too_long = String.duplicate("a", BookerCapability.max_length() + 1)

      assert %{"details" => %{"capability" => ["is too long"]}} =
               resolve_error(ctx, %{"capability" => too_long}, 422)

      conn =
        build_conn()
        |> api(ctx.token)
        |> put_req_header("content-type", "text/plain")
        |> post("/api/v1/pages/#{ctx.page.id}/bookings/resolve", "x")

      assert error_code(conn, 415) == "unsupported_media_type"
    end

    test "needs bookings:read", ctx do
      {:ok, _limited, token} =
        BookingApi.issue(ctx.page.id, "Booker only", operations: ["bookings:create"])

      assert error_code(resolve(%{ctx | token: token}, "anything"), 403) ==
               "forbidden_operation"
    end
  end

  # -- Helpers ----------------------------------------------------------------

  defp book(ctx, time \\ ~T[14:00:00]) do
    body = booking_body(ctx, %{"start" => start_at(ctx.date, time)})
    %{"data" => %{"id" => id}} = ctx.conn |> post_booking(ctx, body) |> json_response(201)
    id
  end

  defp meeting_of(id), do: Repo.get!(MeetingSchema, Repo.get!(RequestSchema, id).meeting_id)

  defp update_meeting(meeting, changes),
    do: meeting |> Changeset.change(changes) |> Repo.update!()

  # The capability the booker's mail carries for the API booking `id`.
  defp capability_for(id) do
    %{cancel_url: url} = id |> meeting_of() |> MeetingLinks.for_booker()
    %{"capability" => capability} = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    capability
  end

  defp capability_in(text, manage_url, intent) do
    pattern = ~r/#{Regex.escape(manage_url)}\?capability=([A-Za-z0-9_\-.]+)&intent=#{intent}/
    [_match, capability] = Regex.run(pattern, text)
    capability
  end

  # The signed payload of a `Phoenix.Token`, as anyone holding it can read.
  defp decoded_payload(token) do
    [_protocol, payload, _signature] = String.split(token, ".")
    payload |> Base.url_decode64!(padding: false) |> :erlang.binary_to_term() |> inspect()
  end

  defp assert_agent_links(%Swoosh.Email{} = email, uid) do
    assert email.html_body =~ @default <> "?capability="
    assert email.text_body =~ "&intent=reschedule"
    assert email.text_body =~ "&intent=cancel"
    refute email.html_body =~ uid
    refute email.text_body =~ uid
  end

  defp resolve(ctx, capability) do
    build_conn()
    |> api(ctx.token)
    |> put_req_header("content-type", "application/json")
    |> post(
      "/api/v1/pages/#{ctx.page.id}/bookings/resolve",
      Jason.encode!(%{"capability" => capability})
    )
  end

  defp resolve_error(ctx, body, status) do
    build_conn()
    |> api(ctx.token)
    |> put_req_header("content-type", "application/json")
    |> post("/api/v1/pages/#{ctx.page.id}/bookings/resolve", Jason.encode!(body))
    |> json_response(status)
    |> Map.fetch!("error")
  end

  defp to?(email, address), do: Enum.any?(email.to, &(elem(&1, 1) == address))

  defp deliver_mail do
    Application.put_env(:tymeslot, :email_service_module, EmailService)
    Application.put_env(:swoosh, :shared_test_process, self())

    on_exit(fn ->
      Application.put_env(:tymeslot, :email_service_module, Tymeslot.EmailServiceMock)
      Application.delete_env(:swoosh, :shared_test_process)
    end)
  end

  defp default_manage_url(url), do: put_booking_api(:manage_url, url)

  defp api_switch(enabled), do: put_booking_api(:enabled, enabled)

  defp put_booking_api(key, value) do
    previous = Application.get_env(:tymeslot, :booking_api, [])
    Application.put_env(:tymeslot, :booking_api, Keyword.put(previous, key, value))
    on_exit(fn -> Application.put_env(:tymeslot, :booking_api, previous) end)
    :ok
  end
end
