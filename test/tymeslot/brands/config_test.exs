defmodule Tymeslot.Brands.ConfigTest do
  use ExUnit.Case, async: true

  @moduletag :bookings

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Tymeslot.Brands.Brand
  alias Tymeslot.Brands.Config

  @canonical "meet.example.com"

  defp brand(overrides \\ %{}) do
    Map.merge(
      %{
        "key" => "acme",
        "name" => "Acme Coaching",
        "host" => "book.acme.example",
        "booking_page_id" => 12,
        "from_name" => "Acme Coaching",
        "from_email" => "bookings@acme.example"
      },
      overrides
    )
  end

  defp json(brands), do: Jason.encode!(%{"brands" => brands})

  test "no configuration is no brands" do
    assert Config.parse(nil, @canonical) == {:ok, []}
    assert Config.parse("", @canonical) == {:ok, []}
    assert Config.parse("  \n", @canonical) == {:ok, []}
  end

  test "reads brands, with the hostname and address lowercased" do
    assert {:ok, [%Brand{} = brand]} =
             Config.parse(
               json([
                 brand(%{"host" => "Book.ACME.example.", "from_email" => "Bookings@Acme.Example"})
               ]),
               @canonical
             )

    assert brand.key == "acme"
    assert brand.host == "book.acme.example"
    assert brand.booking_page_id == 12
    assert brand.from_email == "bookings@acme.example"
    assert Brand.origin(brand) == "https://book.acme.example"
  end

  test "refuses a missing or unknown field" do
    assert {:error, "brand 1: missing from_email"} =
             Config.parse(json([Map.delete(brand(), "from_email")]), @canonical)

    assert {:error, "brand 1: unknown fields hostname"} =
             Config.parse(json([brand(%{"hostname" => "x.example"})]), @canonical)

    assert {:error, "unknown top-level fields extra"} =
             Config.parse(Jason.encode!(%{"brands" => [], "extra" => 1}), @canonical)
  end

  test "refuses a hostname that is no plain hostname" do
    for host <- [
          "https://book.acme.example",
          "book.acme.example:8443",
          "book.acme.example/path",
          "localhost",
          "10.0.0.1",
          "-bad.example"
        ] do
      assert {:error, "brand 1: host" <> _rest} =
               Config.parse(json([brand(%{"host" => host})]), @canonical),
             "accepted #{inspect(host)}"
    end
  end

  test "refuses bad keys, pages, names and addresses" do
    assert {:error, "brand 1: key" <> _rest} =
             Config.parse(json([brand(%{"key" => "Acme"})]), @canonical)

    assert {:error, "brand 1: key" <> _rest} =
             Config.parse(json([brand(%{"key" => "-acme"})]), @canonical)

    assert {:error, "brand 1: booking_page_id" <> _rest} =
             Config.parse(json([brand(%{"booking_page_id" => "12"})]), @canonical)

    assert {:error, "brand 1: from_name" <> _rest} =
             Config.parse(
               json([brand(%{"from_name" => "Acme\r\nBcc: x@example.com"})]),
               @canonical
             )

    assert {:error, "brand 1: from_email" <> _rest} =
             Config.parse(json([brand(%{"from_email" => "Acme <a@acme.example>"})]), @canonical)
  end

  test "keys, hostnames and pages are each one brand's" do
    other = %{"key" => "beta", "host" => "book.beta.example", "booking_page_id" => 13}

    assert {:ok, [_acme, _beta]} = Config.parse(json([brand(), brand(other)]), @canonical)

    assert {:error, "key \"acme\"" <> _rest} =
             Config.parse(json([brand(), brand(Map.delete(other, "key"))]), @canonical)

    assert {:error, "host \"book.acme.example\"" <> _rest} =
             Config.parse(json([brand(), brand(Map.delete(other, "host"))]), @canonical)

    assert {:error, "booking_page_id 12" <> _rest} =
             Config.parse(
               json([brand(), brand(Map.delete(other, "booking_page_id"))]),
               @canonical
             )
  end

  test "no brand may take the canonical host" do
    assert {:error, "brand acme uses the canonical host meet.example.com"} =
             Config.parse(json([brand(%{"host" => "Meet.Example.com"})]), @canonical)
  end

  test "load!/2 raises on an invalid configuration, naming the problem" do
    assert_raise ArgumentError, ~r/invalid branded domain configuration: not JSON/, fn ->
      Config.load!("{", @canonical)
    end
  end

  describe "logo and accent" do
    @png <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0>>

    defp tmp_file(bytes) do
      path = Path.join(System.tmp_dir!(), "brand-logo-#{System.unique_integer([:positive])}")
      File.write!(path, bytes)
      on_exit(fn -> File.rm(path) end)
      path
    end

    test "are optional, and nil when absent" do
      assert {:ok, [%Brand{logo: nil, accent: nil}]} = Config.parse(json([brand()]), @canonical)
    end

    test "are read, the accent normalised" do
      logo = tmp_file(@png)

      assert {:ok, [%Brand{logo: ^logo, accent: "#7c3aed"}]} =
               Config.parse(json([brand(%{"logo" => logo, "accent" => "#7C3AED"})]), @canonical)
    end

    test "refuse a logo that is no readable absolute PNG path" do
      msg = "brand 1: logo must be an absolute path to a readable PNG file of at most 512 KiB"

      for logo <- ["relative.png", "/no/such/logo.png", tmp_file("GIF89a"), System.tmp_dir!()] do
        assert {:error, ^msg} = Config.parse(json([brand(%{"logo" => logo})]), @canonical)
      end

      big = tmp_file(@png <> :binary.copy(<<0>>, 512 * 1024))
      assert {:error, ^msg} = Config.parse(json([brand(%{"logo" => big})]), @canonical)

      assert {:error, "brand 1: logo must be a string"} =
               Config.parse(json([brand(%{"logo" => 5})]), @canonical)
    end

    test "refuse an accent that is no #rrggbb colour" do
      for accent <- ["purple", "7c3aed", "#7c3aed80", ""] do
        assert {:error, "brand 1: accent must be a #rrggbb colour"} =
                 Config.parse(json([brand(%{"accent" => accent})]), @canonical)
      end

      assert {:error, "brand 1: accent must be a string"} =
               Config.parse(json([brand(%{"accent" => 5})]), @canonical)
    end
  end

  describe "manage_url" do
    test "is optional, and nil when absent" do
      assert {:ok, [%Brand{manage_url: nil}]} = Config.parse(json([brand()]), @canonical)
    end

    test "is read when it is an https URL, its own query kept" do
      url = "https://agent.acme.example/bookings/manage?lang=en"

      assert {:ok, [%Brand{manage_url: ^url}]} =
               Config.parse(json([brand(%{"manage_url" => "  " <> url <> " "})]), @canonical)
    end

    test "refuses what is no https URL a booker's link can be built on" do
      for {value, message} <- [
            {"http://agent.acme.example/manage", "must be an absolute https URL"},
            {"/manage", "must be an absolute https URL"},
            {"https://agent.acme.example/manage#top", "without user info or fragment"},
            {"https://user:pw@agent.acme.example/manage", "without user info or fragment"},
            {"https://agent.acme.example/manage?capability=x", "must not use the query names"},
            {"https://agent.acme.example/m?a=1&intent=cancel", "must not use the query names"},
            {"https://agent.acme.example/ma nage", "contains spaces"},
            {"https://agent.acme.example/" <> String.duplicate("a", 1100), "is too long"},
            {"", "must not be blank"},
            {42, "must be a string"}
          ] do
        assert {:error, "brand 1: manage_url " <> reason} =
                 Config.parse(json([brand(%{"manage_url" => value})]), @canonical),
               "expected #{inspect(value)} to be refused"

        assert reason =~ message
      end
    end
  end
end
