defmodule Tymeslot.BrandTestHelpers do
  @moduledoc """
  Branded booking domains for a test (`Tymeslot.Brands`): configures brands
  for the test's duration and records their verifications.

  Brands are application configuration, so a test using them must be
  `async: false`.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Tymeslot.Brands.Brand
  alias Tymeslot.Brands.VerificationSchema
  alias Tymeslot.Repo
  alias TymeslotWeb.Endpoint

  @doc "A brand for `page_id`, keyed `key`, at `<key>.brand.test`."
  @spec brand(String.t(), integer(), keyword()) :: Brand.t()
  def brand(key, page_id, overrides \\ []) do
    struct!(
      %Brand{
        key: key,
        name: "Brand #{String.upcase(key)}",
        host: "#{key}.brand.test",
        booking_page_id: page_id,
        from_name: "Brand #{String.upcase(key)} Bookings",
        from_email: "bookings@#{key}.brand.test"
      },
      overrides
    )
  end

  @doc "Configures `brands` until the test exits."
  @spec configure_brands([Brand.t()]) :: :ok
  def configure_brands(brands) when is_list(brands) do
    previous = Application.get_env(:tymeslot, :brands, [])
    Application.put_env(:tymeslot, :brands, brands)
    on_exit(fn -> Application.put_env(:tymeslot, :brands, previous) end)
    :ok
  end

  @doc "Records `brand`'s current hostname and sender (or only `kinds`) verified."
  @spec verify(Brand.t(), [:host | :sender]) :: Brand.t()
  def verify(%Brand{} = brand, kinds \\ [:host, :sender]) do
    now = DateTime.utc_now(:second)

    Enum.each(kinds, fn kind ->
      Repo.insert!(%VerificationSchema{
        brand_key: brand.key,
        kind: kind,
        subject: if(kind == :host, do: brand.host, else: brand.from_email),
        verified_at: now
      })
    end)

    brand
  end

  @doc "The canonical host tests run on (`TymeslotWeb.Endpoint`'s URL host)."
  @spec canonical_host() :: String.t()
  def canonical_host, do: URI.parse(Endpoint.url()).host
end
