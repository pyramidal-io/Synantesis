defmodule Tymeslot.BrandsTest do
  # Brands are application configuration.
  use Tymeslot.DataCase, async: false

  @moduletag :bookings

  import Tymeslot.BrandTestHelpers
  import Tymeslot.Factory

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.BookingPages
  alias Tymeslot.Brands
  alias Tymeslot.Brands.Verifications
  alias Tymeslot.Emails.Sender
  alias Tymeslot.Utils.UrlBuilder

  setup do
    user = insert(:user)
    profile = insert(:profile, user: user, username: "riley")
    page = insert(:booking_page, profile: profile, slug: "acme-coaching")
    type = insert(:meeting_type, user: user, name: "Intro", duration_minutes: 30)
    :ok = BookingPages.set_meeting_type(page, type.id, true)

    %{user: user, profile: profile, page: page, type: type, acme: brand("acme", page.id)}
  end

  describe "without brands" do
    test "every host is the canonical one, and links and mail are the instance's" do
      assert Brands.classify_host("anything.example") == :canonical
      assert Brands.classify_host(nil) == :canonical
      assert Brands.origin_for("acme") == UrlBuilder.base_url()
      assert Brands.delivery_sender(nil) == {:ok, nil}
      # Brands turned off: a branded booking's mail is the instance's again.
      assert Brands.delivery_sender("acme") == {:ok, nil}
      refute Brands.enabled?()
    end
  end

  describe "classify_host/1" do
    test "tells the canonical host, a verified brand, an unverified one and strangers apart",
         %{acme: acme, page: page} do
      beta = brand("beta", page.id + 1_000)
      configure_brands([acme, beta])
      verify(acme, [:host])

      assert Brands.classify_host(canonical_host()) == :canonical
      assert Brands.classify_host("ACME.brand.test.") == {:brand, acme}
      assert Brands.classify_host("beta.brand.test") == {:unverified, beta}
      assert Brands.classify_host("evil.example") == :unknown
      assert Brands.classify_host(nil) == :unknown
    end

    test "a verification holds for the hostname verified, not a later one", %{acme: acme} do
      verify(acme, [:host])
      moved = %{acme | host: "book.acme.test"}
      configure_brands([moved])

      assert Brands.classify_host("book.acme.test") == {:unverified, moved}
    end
  end

  describe "delivery_sender/1" do
    test "a brand sends once its hostname and sender are both verified", %{acme: acme} do
      configure_brands([acme])

      assert Brands.delivery_sender("acme") == {:error, {:host_unverified, "acme"}}
      verify(acme, [:host])
      assert Brands.delivery_sender("acme") == {:error, {:sender_unverified, "acme"}}
      verify(acme, [:sender])

      assert {:ok, %Sender{email: "bookings@acme.brand.test", brand: ^acme}} =
               Brands.delivery_sender("acme")
    end

    test "a key no brand has any more is an error, never the instance sender", %{acme: acme} do
      configure_brands([acme])

      assert Brands.delivery_sender("gone") == {:error, {:unknown_brand, "gone"}}
      assert Brands.delivery_sender(nil) == {:ok, nil}
    end

    test "a changed sender address needs verifying again", %{acme: acme} do
      verify(acme)
      configure_brands([%{acme | from_email: "hello@acme.brand.test"}])

      assert Brands.delivery_sender("acme") == {:error, {:sender_unverified, "acme"}}
    end
  end

  describe "origin_for/1 and booking_url/2" do
    test "a booking's links follow its brand while the brand exists", %{acme: acme, page: page} do
      configure_brands([acme])

      assert Brands.origin_for(%{brand_key: "acme"}) == "https://acme.brand.test"
      assert Brands.origin_for(%{brand_key: nil}) == UrlBuilder.base_url()
      assert Brands.origin_for(%{brand_key: "gone"}) == UrlBuilder.base_url()

      meeting = %{brand_key: "acme", booking_page_id: page.id}

      assert Brands.booking_url(meeting, "riley/acme-coaching") ==
               "https://acme.brand.test/riley/acme-coaching"

      # The page gone, the booker is sent to the owner's own page, which the
      # canonical host serves.
      assert Brands.booking_url(%{meeting | booking_page_id: nil}, "riley") ==
               UrlBuilder.booking_url("riley")
    end
  end

  describe "page/1" do
    test "the brand's page with its owner's username, while it is public", %{
      acme: acme,
      page: page
    } do
      assert {:ok, %{id: id}, "riley"} = Brands.page(acme)
      assert id == page.id

      assert Brands.page(%{acme | booking_page_id: page.id + 1_000}) == :error
    end
  end

  describe "group_type_bookable?/2" do
    test "a group type is bookable under a brand only while the brand's page alone offers it",
         %{user: user, profile: profile, page: page, acme: acme} do
      group = insert(:meeting_type, user: user, max_participants: 5, is_private: true)
      :ok = BookingPages.set_meeting_type(page, group.id, true)

      assert Brands.group_type_bookable?(acme, group)
      assert Brands.group_type_bookable?(nil, group)

      # Also on the profile's own page.
      refute Brands.group_type_bookable?(acme, %{group | is_private: false})

      # Also on another page.
      other = insert(:booking_page, profile: profile, slug: "other-page")
      :ok = BookingPages.set_meeting_type(other, group.id, true)
      refute Brands.group_type_bookable?(acme, group)
    end
  end

  describe "hostname verification" do
    test "records the hostname once it answers with this instance's proof", %{acme: acme} do
      ReqTest.stub(:tymeslot_http, fn conn ->
        [".well-known", "synantesis-brand", nonce] = conn.path_info
        assert conn.host == "acme.brand.test"
        assert conn.scheme == :https
        Conn.send_resp(conn, 200, Verifications.host_proof(conn.host, nonce))
      end)

      assert Verifications.check_host(acme) == :ok
      assert Verifications.verified?(acme, :host)
    end

    test "refuses another instance's answer, an error status or no answer", %{acme: acme} do
      ReqTest.stub(:tymeslot_http, fn conn -> Conn.send_resp(conn, 200, "not the proof") end)
      assert Verifications.check_host(acme) == {:error, :wrong_instance}

      ReqTest.stub(:tymeslot_http, fn conn -> Conn.send_resp(conn, 421, "") end)
      assert Verifications.check_host(acme) == {:error, {:unexpected_status, 421}}

      ReqTest.stub(:tymeslot_http, &ReqTest.transport_error(&1, :econnrefused))
      assert {:error, {:unreachable, _message}} = Verifications.check_host(acme)

      refute Verifications.verified?(acme, :host)
    end

    test "the proof is bound to the host and the nonce" do
      proof = Verifications.host_proof("acme.brand.test", "nonce-0123456789abcdef")

      refute proof == Verifications.host_proof("beta.brand.test", "nonce-0123456789abcdef")
      refute proof == Verifications.host_proof("acme.brand.test", "nonce-0123456789abcdeg")
    end
  end

  describe "sender verification" do
    test "the code sent confirms the sender, once, within its hour", %{acme: acme} do
      {:ok, code} = Verifications.start_sender_check(acme)
      refute Verifications.verified?(acme, :sender)

      assert Verifications.confirm_sender(acme, "WRONG123") == {:error, :invalid_code}
      assert Verifications.confirm_sender(acme, " " <> String.downcase(code)) == :ok
      assert Verifications.verified?(acme, :sender)

      # The code is spent.
      assert Verifications.confirm_sender(acme, code) == {:error, :invalid_code}
    end

    test "a code started for another address confirms nothing", %{acme: acme} do
      {:ok, code} = Verifications.start_sender_check(acme)
      moved = %{acme | from_email: "hello@acme.brand.test"}

      assert Verifications.confirm_sender(moved, code) == {:error, :invalid_code}
    end

    test "revoking withdraws the verification", %{acme: acme} do
      verify(acme)
      assert Verifications.revoke("acme", :sender) == 1
      refute Verifications.verified?(acme, :sender)
      assert Verifications.verified?(acme, :host)
    end
  end
end
