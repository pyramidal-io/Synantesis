defmodule TymeslotWeb.BookingApiTestHelpers do
  @moduledoc """
  The REST booking API (`Tymeslot.BookingApi`) through the endpoint: a host
  with a booking page that lists one free meeting type, a credential for the
  page, and requests made with it.

  `setup_booking_api/1` is a `setup` callback for a `TymeslotWeb.ConnCase`
  module. Brands and the API switch are application configuration, so such
  a module must be `async: false`.
  """

  import Ecto.Query, only: [from: 2]
  import ExUnit.Assertions, only: [assert: 1]
  import Phoenix.ConnTest
  import Plug.Conn
  import Tymeslot.AvailabilityTestHelpers, only: [open_schedule_for: 1]
  import Tymeslot.Factory

  alias Ecto.UUID
  alias Tymeslot.BookingApi
  alias Tymeslot.BookingApi.BookingRequest
  alias Tymeslot.BookingApi.RequestSchema
  alias Tymeslot.BookingPages
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimit
  alias Tymeslot.TestMocks

  @endpoint TymeslotWeb.Endpoint
  @zone "America/New_York"

  @doc "The booker's timezone the helpers use."
  @spec zone() :: String.t()
  def zone, do: @zone

  @doc """
  A host `riley` open around the clock, a booking page listing one free
  30-minute type, and a credential with every operation for the page.
  """
  @spec setup_booking_api(map()) :: map()
  def setup_booking_api(_context) do
    # Every test's refused tokens come from the same test address.
    RateLimit.clear("booking_api_auth_failure:127.0.0.1")

    TestMocks.setup_email_mocks()
    TestMocks.setup_calendar_mocks()

    Mox.stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
      {:ok, []}
    end)

    user = insert(:user)
    profile = insert(:profile, user: user, username: "riley", timezone: @zone)
    open_schedule_for(profile)
    page = insert(:booking_page, profile: profile, slug: "api-page")
    type = listed_type(page, user, name: "Intro call")

    {:ok, credential, token} = BookingApi.issue(page.id, "Test integration")

    %{
      user: user,
      profile: profile,
      page: page,
      type: type,
      credential: credential,
      token: token,
      date: Date.add(Date.utc_today(), 3)
    }
  end

  @doc "A free one-to-one type of `user`, listed on `page`."
  @spec listed_type(map(), map(), keyword()) :: map()
  def listed_type(page, user, attrs) do
    type =
      insert(
        :meeting_type,
        [user: user, duration_minutes: 30, is_active: true, is_private: true] ++ attrs
      )

    :ok = BookingPages.set_meeting_type(page, type.id, true)
    type
  end

  @doc "`conn` with `token` as its bearer credential."
  @spec api(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def api(conn, token), do: put_req_header(conn, "authorization", "Bearer " <> token)

  @doc "Posts `body` as a booking of the context's page, under `key` (a new one by default)."
  @spec post_booking(Plug.Conn.t(), map(), term(), String.t() | nil) :: Plug.Conn.t()
  def post_booking(conn, ctx, body, key \\ nil) do
    conn
    |> api(ctx.token)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("idempotency-key", key || UUID.generate())
    |> post("/api/v1/pages/#{ctx.page.id}/bookings", Jason.encode!(body))
  end

  @doc "Asks for the free times of the type `type_id` on the context's page."
  @spec availability(map(), term(), map()) :: Plug.Conn.t()
  def availability(ctx, type_id, query) do
    ctx.conn
    |> api(ctx.token)
    |> get("/api/v1/pages/#{ctx.page.id}/meeting-types/#{type_id}/availability", query)
  end

  @doc "`time` on `date` in `zone`, as the UTC timestamp the API writes."
  @spec start_at(Date.t(), Time.t(), String.t()) :: String.t()
  def start_at(date, time, zone \\ @zone) do
    date
    |> DateTime.new!(time, zone)
    |> DateTime.shift_zone!("Etc/UTC")
    |> DateTime.to_iso8601()
  end

  @doc "A valid booking body for the context's type at 14:00, with `overrides`."
  @spec booking_body(map(), map()) :: map()
  def booking_body(ctx, overrides \\ %{}) do
    Map.merge(
      %{
        "meeting_type_id" => ctx.type.id,
        "start" => start_at(ctx.date, ~T[14:00:00]),
        "timezone" => @zone,
        "attendee" => %{
          "name" => "Ada Booker",
          "email" => "ada#{System.unique_integer([:positive])}@example.com"
        }
      },
      overrides
    )
  end

  @doc "How many meetings `user_id` hosts."
  @spec meetings_of(integer()) :: non_neg_integer()
  def meetings_of(user_id) do
    Repo.aggregate(from(m in MeetingSchema, where: m.organizer_user_id == ^user_id), :count)
  end

  @doc "How many Oban jobs are queued."
  @spec job_count() :: non_neg_integer()
  def job_count, do: Repo.aggregate(Oban.Job, :count)

  @doc "The error code of a response with `status`."
  @spec error_code(Plug.Conn.t(), pos_integer()) :: String.t()
  def error_code(conn, status), do: json_response(conn, status)["error"]["code"]

  @doc "The emails delivered to this process so far."
  @spec collect_emails([Swoosh.Email.t()]) :: [Swoosh.Email.t()]
  def collect_emails(acc \\ []) do
    receive do
      {:email, email} -> collect_emails([email | acc])
    after
      0 -> acc
    end
  end

  @doc """
  The next date, within the coming year, on which `time` in New York falls
  in a clock change of `kind` (`:gap` in spring, `:ambiguous` in autumn),
  with the two instants `DateTime.new/3` gives for it.
  """
  @spec next_transition(:gap | :ambiguous, Time.t()) :: {Date.t(), DateTime.t(), DateTime.t()}
  def next_transition(kind, time) do
    result =
      Enum.find_value(1..366, fn offset ->
        date = Date.add(Date.utc_today(), offset)

        case DateTime.new(date, time, @zone) do
          {^kind, first, second} -> {date, first, second}
          _other -> nil
        end
      end)

    assert result
    result
  end

  @doc """
  A pending claim on `key` for `body`, as a request that crashed, or is still
  running, leaves it: what `Idempotency.claim/4` writes, held until
  `locked_until`.
  """
  @spec hold_key(map(), String.t(), map(), DateTime.t()) :: RequestSchema.t()
  def hold_key(ctx, key, body, locked_until) do
    {:ok, request} = BookingRequest.parse(body)

    Repo.insert!(%RequestSchema{
      id: UUID.generate(),
      credential_id: ctx.credential.id,
      booking_page_id: ctx.page.id,
      operation: "bookings:create",
      idempotency_key: key,
      request_hash: BookingRequest.fingerprint(request),
      state: :pending,
      claim_token: :crypto.strong_rand_bytes(16),
      locked_until: locked_until
    })
  end
end
