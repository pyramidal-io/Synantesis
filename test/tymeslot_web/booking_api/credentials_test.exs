defmodule TymeslotWeb.BookingApi.CredentialsTest do
  @moduledoc """
  The REST booking API's credentials through the whole endpoint
  (docs/BOOKING_API.md): a request needs a working bearer credential, which
  reaches its own page and operations only; the API answers 404 throughout
  while it is turned off; refused tokens spend their source's budget.

  Synchronous: the API's on/off switch is application configuration.
  """
  use TymeslotWeb.ConnCase, async: false

  @moduletag :bookings

  import Ecto.Query, only: [from: 2]
  import Mox
  import Tymeslot.Factory
  import TymeslotWeb.BookingApiTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.BookingApi
  alias Tymeslot.BookingApi.CredentialSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo

  setup :verify_on_exit!
  setup :setup_booking_api

  describe "credentials" do
    test "a request without a bearer token is refused", %{conn: conn, page: page} do
      conn = get(conn, "/api/v1/pages/#{page.id}/meeting-types")

      assert error_code(conn, 401) == "unauthorized"
      assert get_resp_header(conn, "www-authenticate") == [~s(Bearer realm="synantesis")]
    end

    test "an unknown token is refused", %{conn: conn, page: page} do
      conn = conn |> api("syn_not-a-real-token") |> get("/api/v1/pages/#{page.id}/meeting-types")
      assert error_code(conn, 401) == "unauthorized"
    end

    test "a revoked credential is refused on the next request", ctx do
      assert ctx.conn |> api(ctx.token) |> get("/api/v1/credential") |> json_response(200)

      {:ok, _revoked} = BookingApi.revoke(ctx.credential.id)

      conn = ctx.conn |> api(ctx.token) |> get("/api/v1/credential")
      assert error_code(conn, 401) == "unauthorized"
    end

    test "an expired credential is refused", ctx do
      ctx.credential
      |> Changeset.change(expires_at: DateTime.add(DateTime.utc_now(:second), -60))
      |> Repo.update!()

      conn = ctx.conn |> api(ctx.token) |> get("/api/v1/credential")
      assert error_code(conn, 401) == "unauthorized"
    end

    test "a credential reaches its own page only", ctx do
      other_page = insert(:booking_page, profile: ctx.profile, slug: "other-page")
      foreign_page = insert(:booking_page)

      for page_id <- [other_page.id, foreign_page.id, 0] do
        conn = ctx.conn |> api(ctx.token) |> get("/api/v1/pages/#{page_id}/meeting-types")
        assert error_code(conn, 404) == "not_found"
      end
    end

    test "a credential calls only the operations it was given", ctx do
      {:ok, _reader, token} =
        BookingApi.issue(ctx.page.id, "Reader", operations: ["meeting_types:read"])

      conn = ctx.conn |> api(token) |> get("/api/v1/pages/#{ctx.page.id}/meeting-types")
      assert json_response(conn, 200)

      conn = post_booking(build_conn(), %{ctx | token: token}, booking_body(ctx))
      assert error_code(conn, 403) == "forbidden_operation"
      assert meetings_of(ctx.user.id) == 0
    end

    test "the credential route names the page and the operations", ctx do
      body = ctx.conn |> api(ctx.token) |> get("/api/v1/credential") |> json_response(200)

      assert body["data"]["page"]["id"] == ctx.page.id
      assert body["data"]["page"]["brand"] == nil
      assert Enum.sort(body["data"]["operations"]) == Enum.sort(BookingApi.operations())
      refute Map.has_key?(body["data"], "token")
    end

    test "a token is stored only as its hash", ctx do
      stored = Repo.get!(CredentialSchema, ctx.credential.id)

      assert stored.token_hash == :crypto.hash(:sha256, ctx.token)
      refute stored.token_prefix == ctx.token
      assert String.starts_with?(ctx.token, stored.token_prefix)
    end
  end

  describe "turned off" do
    setup do
      previous = Application.get_env(:tymeslot, :booking_api)
      Application.put_env(:tymeslot, :booking_api, enabled: false)
      on_exit(fn -> Application.put_env(:tymeslot, :booking_api, previous) end)
    end

    test "every route answers 404, and a booking made earlier stays a booking", ctx do
      Application.put_env(:tymeslot, :booking_api, enabled: true)
      conn = post_booking(ctx.conn, ctx, booking_body(ctx))
      assert %{"data" => %{"id" => id}} = json_response(conn, 201)
      Application.put_env(:tymeslot, :booking_api, enabled: false)

      for path <- [
            "/api/v1/credential",
            "/api/v1/pages/#{ctx.page.id}/meeting-types",
            "/api/v1/pages/#{ctx.page.id}/bookings/#{id}"
          ] do
        conn = build_conn() |> api(ctx.token) |> get(path)
        assert error_code(conn, 404) == "not_found"
      end

      conn = post_booking(build_conn(), ctx, booking_body(ctx))
      assert error_code(conn, 404) == "not_found"

      conn =
        build_conn()
        |> api(ctx.token)
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/pages/#{ctx.page.id}/bookings/#{id}/cancel", "{}")

      assert error_code(conn, 404) == "not_found"

      assert [%MeetingSchema{status: :confirmed}] =
               Repo.all(from(m in MeetingSchema, where: m.organizer_user_id == ^ctx.user.id))
    end
  end

  describe "rate limits" do
    test "a guessed token spends the source's budget, not the credential's", ctx do
      for _attempt <- 1..20 do
        conn = build_conn() |> api("syn_guess") |> get("/api/v1/credential")
        assert conn.status == 401
      end

      conn = build_conn() |> api("syn_guess") |> get("/api/v1/credential")
      assert error_code(conn, 429) == "rate_limited"

      assert build_conn() |> api(ctx.token) |> get("/api/v1/credential") |> json_response(200)
    end
  end
end
