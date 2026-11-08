defmodule TymeslotWeb.BrandOriginsTest do
  # Brands are application configuration.
  use Tymeslot.DataCase, async: false

  @moduletag :security

  import Tymeslot.BrandTestHelpers

  alias TymeslotWeb.BrandOrigins

  @static ["https://meet.example.com", "//other.example", "https://*.wild.example"]

  setup do
    acme = "acme" |> brand(1) |> verify([:host])
    configure_brands([acme, brand("beta", 2)])
    :ok
  end

  defp allowed?(origin), do: BrandOrigins.allowed?(URI.parse(origin), @static)

  test "accepts the origins configured before brands, as Phoenix matches them" do
    assert allowed?("https://meet.example.com")
    refute allowed?("http://meet.example.com")
    assert allowed?("http://other.example")
    assert allowed?("https://a.wild.example")
    assert allowed?("https://wild.example")
  end

  test "a listed origin without a host is refused at boot, and matches nothing" do
    assert_raise ArgumentError, ~r/an origin needs a host/, fn ->
      BrandOrigins.validate!(["https://meet.example.com", ""])
    end

    assert BrandOrigins.validate!(@static) == @static
    refute BrandOrigins.allowed?(URI.parse("https://evil.example"), [""])
  end

  test "accepts a verified brand's HTTPS origin, and no other" do
    assert allowed?("https://acme.brand.test")
    refute allowed?("http://acme.brand.test")
    refute allowed?("https://acme.brand.test:8443")
    refute allowed?("https://beta.brand.test")
    refute allowed?("https://evil.example")
  end
end
