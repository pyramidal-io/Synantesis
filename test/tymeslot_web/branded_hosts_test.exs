defmodule TymeslotWeb.BrandedHostsTest do
  @moduledoc """
  Which host serves what once branded booking domains are configured
  (`Tymeslot.Brands`), through the whole endpoint: the host plug, the route
  scope, the LiveView hook and the booking flow's page check.
  """

  # Brands are application configuration.
  use TymeslotWeb.LiveCase, async: false

  @moduletag :bookings

  import Mox
  import Tymeslot.BrandTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.BookingPages
  alias Tymeslot.Brands.Verifications
  alias Tymeslot.Infrastructure.AvailabilityCache
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BrandScope
  alias TymeslotWeb.Live.Scheduling.PreviewToken

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    AvailabilityCache.clear_all()
    TestMocks.setup_all_mocks()

    user = insert(:user)
    profile = insert(:profile, user: user, username: "riley", booking_theme: "1")
    insert(:availability_schedule, profile: profile, is_default: true)
    insert(:calendar_integration, user: user, is_active: true)
    type = insert(:meeting_type, user: user, name: "Intro call", duration_minutes: 30)

    pages =
      Map.new(~w(acme beta gamma), fn key ->
        page = insert(:booking_page, profile: profile, slug: "#{key}-page", name: "#{key} page")
        :ok = BookingPages.set_meeting_type(page, type.id, true)
        {key, page}
      end)

    acme = "acme" |> brand(pages["acme"].id) |> verify()
    beta = "beta" |> brand(pages["beta"].id) |> verify()
    gamma = brand("gamma", pages["gamma"].id)

    %{user: user, pages: pages, acme: acme, beta: beta, gamma: gamma}
  end

  defp on_host(conn, host), do: %{conn | host: host}

  # A booking of the organiser under `brand_key`, `days` ahead so that no two
  # of a test's bookings share a slot.
  defp booking(user, brand_key, days) do
    start = DateTime.utc_now() |> DateTime.add(days, :day) |> DateTime.truncate(:second)

    insert(:meeting,
      organizer_user_id: user.id,
      brand_key: brand_key,
      start_time: start,
      end_time: DateTime.add(start, 30, :minute)
    )
  end

  # The connected mount sees the transport's URI as given here, whatever host
  # the page itself was rendered on: a socket opened on another host.
  defp socket_reached(conn, url),
    do: put_private(conn, :live_view_connect_info, %{uri: URI.parse(url)})

  describe "without brands" do
    test "any host serves the booking pages, as before", %{conn: conn} do
      conn = conn |> on_host("whatever.example") |> get(~p"/riley/acme-page")
      assert html_response(conn, 200) =~ "acme page"
    end
  end

  describe "hosts" do
    setup ctx do
      configure_brands([ctx.acme, ctx.beta, ctx.gamma])
      :ok
    end

    test "a host no brand has is refused, its health check aside", %{conn: conn} do
      assert conn |> on_host("evil.example") |> get(~p"/riley/acme-page") |> response(421)
      refute (conn |> on_host("evil.example") |> get(~p"/healthcheck")).status == 421
    end

    test "a forwarded host header is never taken for the request's host", %{conn: conn} do
      forged =
        conn
        |> on_host("evil.example")
        |> put_req_header("x-forwarded-host", canonical_host())
        |> get(~p"/riley/acme-page")

      assert response(forged, 421)

      # On a brand's host, another brand's forwarded host changes nothing.
      assert_error_sent 404, fn ->
        conn
        |> on_host("acme.brand.test")
        |> put_req_header("x-forwarded-host", "beta.brand.test")
        |> get(~p"/riley/beta-page")
      end
    end

    test "an unverified brand's host answers only its hostname check", %{conn: conn} do
      assert conn |> on_host("gamma.brand.test") |> get(~p"/riley/gamma-page") |> response(421)

      nonce = "test-nonce-0123456789"

      checked =
        conn |> on_host("gamma.brand.test") |> get("/.well-known/synantesis-brand/#{nonce}")

      assert response(checked, 200) == Verifications.host_proof("gamma.brand.test", nonce)
    end
  end

  describe "a brand's host" do
    setup ctx do
      configure_brands([ctx.acme, ctx.beta, ctx.gamma])
      %{conn: on_host(ctx.conn, "acme.brand.test")}
    end

    test "opens the brand's page at / and at the owner's own address", %{conn: conn} do
      assert redirected_to(get(conn, "/")) == "/riley/acme-page"
      assert redirected_to(get(conn, ~p"/riley")) == "/riley/acme-page"
    end

    test "serves the brand's page and its meeting types", %{conn: conn} do
      assert html_response(get(conn, ~p"/riley/acme-page"), 200) =~ "acme page"
      assert html_response(get(conn, ~p"/riley/acme-page/intro-call"), 200)
    end

    test "serves no other page, and no other organiser", %{conn: conn} do
      other = insert(:profile, username: "sam")
      insert(:availability_schedule, profile: other, is_default: true)

      assert_error_sent 404, fn -> get(conn, ~p"/riley/beta-page") end
      assert_error_sent 404, fn -> get(conn, ~p"/sam") end

      # A type under the owner's own address leads to the same type on the
      # brand's page, not to the owner's unbranded one.
      assert redirected_to(get(conn, ~p"/riley/intro-call")) == "/riley/acme-page/intro-call"
    end

    test "sends the dashboard, sign-in and OAuth to the canonical host", %{conn: conn} do
      assert redirected_to(get(conn, "/dashboard")) == BrandScope.canonical_url("/dashboard")

      assert redirected_to(get(conn, "/auth/login?next=1")) ==
               BrandScope.canonical_url("/auth/login?next=1")

      assert redirected_to(get(conn, "/auth/google/callback?code=x")) ==
               BrandScope.canonical_url("/auth/google/callback?code=x")

      assert conn |> post("/auth/session", %{}) |> response(421)
    end

    test "opens the links of the brand's bookings, and not another brand's", %{
      conn: conn,
      user: user
    } do
      own = booking(user, "acme", 1)
      others = booking(user, "beta", 2)
      unbranded = booking(user, nil, 3)

      assert html_response(get(conn, "/riley/meeting/#{own.uid}/cancel"), 200)
      assert conn |> get("/riley/meeting/#{others.uid}/cancel") |> response(404)
      assert conn |> get("/riley/meeting/#{unbranded.uid}/reschedule") |> response(404)
      assert conn |> get("/riley/meeting/#{others.uid}/calendar.ics") |> response(404)
    end

    test "moves the brand's own bookings on its page, keeping the booking to move", %{
      conn: conn,
      user: user
    } do
      own = booking(user, "acme", 1)

      # A reschedule's own link is the owner's address with the booking in
      # its query; the brand's page takes it over, query and all.
      assert redirected_to(get(conn, "/riley?reschedule_meeting_uid=#{own.uid}")) ==
               "/riley/acme-page?reschedule_meeting_uid=#{own.uid}"

      assert redirected_to(get(conn, "/riley/intro-call?reschedule_seat_token=abc")) ==
               "/riley/acme-page/intro-call?reschedule_seat_token=abc"
    end

    @tag :capture_log
    test "cannot be used to move another brand's booking", %{conn: conn, user: user} do
      others = booking(user, "beta", 2)
      unbranded = booking(user, nil, 3)

      for uid <- [others.uid, unbranded.uid] do
        assert conn
               |> get("/riley/acme-page?reschedule_meeting_uid=#{uid}")
               |> response(404)
      end

      # Nor by a patch that adds it to the open page's query: the view stops,
      # and the browser's reload meets the 404 above.
      {:ok, view, _html} = live(conn, ~p"/riley/acme-page")
      Process.flag(:trap_exit, true)

      assert {{%TymeslotWeb.NotFoundError{}, _stacktrace}, _call} =
               catch_exit(
                 render_patch(view, "/riley/acme-page?reschedule_meeting_uid=#{others.uid}")
               )
    end
  end

  describe "the canonical host" do
    setup ctx do
      configure_brands([ctx.acme, ctx.beta, ctx.gamma])
      %{conn: on_host(ctx.conn, canonical_host())}
    end

    test "moves a verified brand's page to the brand's host, at the same step", %{conn: conn} do
      assert redirected_to(get(conn, ~p"/riley/acme-page")) ==
               "https://acme.brand.test/riley/acme-page"

      assert redirected_to(get(conn, ~p"/riley/acme-page/intro-call")) ==
               "https://acme.brand.test/riley/acme-page/intro-call"
    end

    test "goes on serving a brand's page until its hostname is verified", %{conn: conn} do
      assert html_response(get(conn, ~p"/riley/gamma-page"), 200) =~ "gamma page"
    end

    test "keeps an owner's verified preview, and nothing claiming to be one", %{
      conn: conn,
      user: user
    } do
      token = PreviewToken.sign(user.id)
      assert html_response(get(conn, "/riley/acme-page?preview_token=#{token}"), 200)

      assert redirected_to(get(conn, "/riley/acme-page?preview_token=junk")) ==
               "https://acme.brand.test/riley/acme-page?preview_token=junk"
    end

    test "keeps a reschedule where its link opened it", %{conn: conn, user: user} do
      legacy = booking(user, nil, 1)

      assert html_response(
               get(conn, "/riley/acme-page?reschedule_meeting_uid=#{legacy.uid}"),
               200
             )
    end

    test "serves unbranded pages, and every booking's links", %{conn: conn, user: user} do
      assert html_response(get(conn, ~p"/riley"), 200)

      branded = booking(user, "beta", 1)
      assert html_response(get(conn, "/riley/meeting/#{branded.uid}/cancel"), 200)
    end
  end

  describe "a LiveView socket" do
    setup ctx do
      configure_brands([ctx.acme, ctx.beta, ctx.gamma])
      %{conn: on_host(ctx.conn, "acme.brand.test")}
    end

    test "on the brand's host mounts the brand's page", %{conn: conn} do
      assert {:ok, view, _html} = live(conn, ~p"/riley/acme-page")
      assert render(view) =~ "Intro call"
    end

    test "that reached a host no brand has is refused, whatever page it asks for", %{conn: conn} do
      conn = socket_reached(conn, "https://evil.example/live/websocket")

      assert {:error, {:redirect, %{to: to}}} = live(conn, ~p"/riley/acme-page")
      assert to == BrandScope.canonical_url("/")
    end

    test "that reached another brand's host cannot show this brand's page", %{conn: conn} do
      conn = socket_reached(conn, "https://beta.brand.test/live/websocket")

      assert {%{status: 404}, _call} = catch_exit(live(conn, ~p"/riley/acme-page"))
    end

    test "patched to another page is sent to mount it, and navigating there is refused", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/riley/acme-page")

      # A patch keeps the view; one that leaves the mounted page is turned
      # into a navigation, whose mount checks the page.
      assert {:error, {:live_redirect, %{to: "/riley/beta-page"}}} =
               render_patch(view, ~p"/riley/beta-page")

      # Navigating over the open socket, with no HTTP request for the host
      # plug to see, the mount still refuses another brand's page.
      {:ok, view, _html} = live(conn, ~p"/riley/acme-page")
      assert {%{status: 404}, _call} = catch_exit(live_redirect(view, to: ~p"/riley/beta-page"))
    end
  end
end
