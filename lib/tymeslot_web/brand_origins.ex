defmodule TymeslotWeb.BrandOrigins do
  @moduledoc """
  The endpoint's `check_origin` while branded booking domains are
  configured (`config/runtime.exs`): a LiveView socket may be opened from
  the origins configured before brands existed, or from the HTTPS origin of
  a brand whose hostname is verified (`Tymeslot.Brands`).

  Which page the socket may then show is not decided here, from a header
  the client sends, but from the host the socket itself reached
  (`TymeslotWeb.Hooks.BrandHook`).
  """

  alias Tymeslot.Brands

  @doc """
  Whether a socket opened from `origin` is accepted: one of `static_origins`
  (as `check_origin` lists them: `"https://host"`, `"//host"`,
  `"https://*.host"`), or a verified brand's `https://<host>`.
  """
  @spec allowed?(URI.t(), [String.t()]) :: boolean()
  def allowed?(%URI{} = origin, static_origins) when is_list(static_origins) do
    Enum.any?(static_origins, &matches?(origin, URI.parse(&1))) or brand_origin?(origin)
  end

  @doc """
  `static_origins`, refused as Phoenix refuses a `check_origin` list when an
  entry names no host (an empty item in `WS_ALLOWED_ORIGINS`, say): such an
  entry would otherwise match every origin. Called at boot, where the list
  is wrapped in this module.
  """
  @spec validate!([String.t()]) :: [String.t()]
  def validate!(static_origins) when is_list(static_origins) do
    case Enum.find(static_origins, &is_nil(URI.parse(&1).host)) do
      nil ->
        static_origins

      invalid ->
        raise ArgumentError,
              "invalid :check_origin option: #{inspect(invalid)}: an origin needs a host"
    end
  end

  defp brand_origin?(%URI{scheme: "https", port: port, host: host})
       when port in [nil, 443] and is_binary(host),
       do: match?({:brand, _brand}, Brands.classify_host(host))

  defp brand_origin?(_origin), do: false

  # As Phoenix compares an origin to a listed one: a part the listing leaves
  # out matches anything, and `*.` matches the host and its subdomains.
  defp matches?(origin, allowed) do
    same?(origin.scheme, allowed.scheme) and same?(origin.port, allowed.port) and
      host_matches?(origin.host, allowed.host)
  end

  defp same?(_value, nil), do: true
  defp same?(value, allowed), do: value == allowed

  # A listing without a host matches nothing (`validate!/1` refuses one).
  defp host_matches?(_host, nil), do: false

  defp host_matches?(host, "*." <> parent) when is_binary(host),
    do: host == parent or String.ends_with?(host, "." <> parent)

  defp host_matches?(host, allowed), do: host == allowed
end
