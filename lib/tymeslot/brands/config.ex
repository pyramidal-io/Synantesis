defmodule Tymeslot.Brands.Config do
  @moduledoc """
  Reads the operator's branded booking domains from JSON, for
  `config/runtime.exs` (`SYNANTESIS_BRANDS_FILE` names the file):

      {
        "brands": [
          {
            "key": "acme",
            "name": "Acme Coaching",
            "host": "book.acme.example",
            "booking_page_id": 12,
            "from_name": "Acme Coaching",
            "from_email": "bookings@acme.example",
            "logo": "/etc/synantesis/acme-logo.png",
            "accent": "#7c3aed",
            "manage_url": "https://acme.example/bookings/manage"
          }
        ]
      }

  Every field but `logo`, `accent` and `manage_url` is required, and no
  other is accepted,
  so a misspelt field stops the boot instead of being ignored. `logo` is the
  absolute path of a PNG file that exists and is readable now, at most
  512 KiB; `accent` is a `#rrggbb` colour. Both default to nil, and the
  instance's email logo and accent apply then. `manage_url` is the agent
  that books for the brand through the REST booking API, where the booker
  of a booking it made is sent to cancel or move it; it is checked by
  `Tymeslot.BookingApi.ManageUrl.parse/2` and defaults to nil, which leaves
  those bookers the booking page's links. Keys, hostnames and pages are
  each unique across brands: a page reached through two brands could not
  say whose booking it took. No hostname may be the canonical host
  (`PHX_HOST`), which keeps the dashboard, sign-in and OAuth callbacks.

  Hostnames and addresses are stored lowercase. A key is never reused for
  another brand: bookings store it (`meetings.brand_key`), and their mail
  goes out under whatever brand has that key.
  """

  alias Tymeslot.BookingApi.ManageUrl
  alias Tymeslot.Brands.Brand
  alias Tymeslot.Utils.Colour

  @required ~w(key name host booking_page_id from_name from_email)
  @optional ~w(logo accent manage_url)
  @png_signature <<137, 80, 78, 71, 13, 10, 26, 10>>
  @max_logo_bytes 512 * 1024
  @key_format ~r/\A[a-z0-9](?:[a-z0-9-]{0,38}[a-z0-9])?\z/
  @label_format ~r/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/
  @email_format ~r/\A[^\s@<>",;]+@[^\s@<>",;]+\.[^\s@<>",;]+\z/
  @max_text_length 100

  @doc """
  The brands in `json`, or raises naming what is wrong. nil or blank is no
  brands at all, the legacy single-host instance.

  `canonical_host` is the instance's own host, which no brand may take.
  """
  @spec load!(String.t() | nil, String.t()) :: [Brand.t()]
  def load!(json, canonical_host) do
    case parse(json, canonical_host) do
      {:ok, brands} ->
        brands

      {:error, message} ->
        raise ArgumentError, "invalid branded domain configuration: " <> message
    end
  end

  @doc "As `load!/2`, returning `{:error, message}` instead of raising."
  @spec parse(String.t() | nil, String.t()) :: {:ok, [Brand.t()]} | {:error, String.t()}
  def parse(json, canonical_host) when is_nil(json) or json == "",
    do: check_canonical([], canonical_host)

  def parse(json, canonical_host) when is_binary(json) do
    if String.trim(json) == "" do
      {:ok, []}
    else
      with {:ok, decoded} <- decode(json),
           {:ok, entries} <- entries(decoded),
           {:ok, brands} <- build_all(entries),
           :ok <- unique(brands, :key),
           :ok <- unique(brands, :host),
           :ok <- unique(brands, :booking_page_id) do
        check_canonical(brands, canonical_host)
      end
    end
  end

  defp decode(json) do
    case Jason.decode(json) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, %Jason.DecodeError{} = error} -> {:error, "not JSON: " <> Exception.message(error)}
    end
  end

  defp entries(%{"brands" => entries} = decoded) when is_list(entries) do
    case Map.keys(decoded) -- ["brands"] do
      [] -> {:ok, entries}
      extra -> {:error, "unknown top-level fields " <> Enum.join(Enum.sort(extra), ", ")}
    end
  end

  defp entries(_decoded), do: {:error, ~s(expected an object with a "brands" list)}

  defp build_all(entries) do
    built =
      entries
      |> Enum.with_index(1)
      |> Enum.reduce_while({:ok, []}, fn {entry, position}, {:ok, acc} ->
        case build(entry) do
          {:ok, brand} -> {:cont, {:ok, [brand | acc]}}
          {:error, message} -> {:halt, {:error, "brand #{position}: " <> message}}
        end
      end)

    with {:ok, brands} <- built, do: {:ok, Enum.reverse(brands)}
  end

  defp build(entry) when is_map(entry) do
    with :ok <- known_fields(entry),
         {:ok, key} <- key(entry["key"]),
         {:ok, name} <- text(entry["name"], "name"),
         {:ok, host} <- host(entry["host"]),
         {:ok, page_id} <- page_id(entry["booking_page_id"]),
         {:ok, from_name} <- text(entry["from_name"], "from_name"),
         {:ok, from_email} <- email(entry["from_email"]),
         {:ok, optional} <- optional(entry) do
      {:ok,
       %Brand{
         key: key,
         name: name,
         host: host,
         booking_page_id: page_id,
         from_name: from_name,
         from_email: from_email,
         logo: optional.logo,
         accent: optional.accent,
         manage_url: optional.manage_url
       }}
    end
  end

  defp build(_entry), do: {:error, "expected an object"}

  # A brand's optional fields: its email look and its agent's manage URL.
  defp optional(entry) do
    with {:ok, logo} <- logo(entry["logo"]),
         {:ok, accent} <- accent(entry["accent"]),
         {:ok, manage_url} <- ManageUrl.parse(entry["manage_url"], "manage_url") do
      {:ok, %{logo: logo, accent: accent, manage_url: manage_url}}
    end
  end

  defp known_fields(entry) do
    case {Map.keys(entry) -- (@required ++ @optional), @required -- Map.keys(entry)} do
      {[], []} -> :ok
      {[], missing} -> {:error, "missing " <> Enum.join(missing, ", ")}
      {unknown, _missing} -> {:error, "unknown fields " <> Enum.join(Enum.sort(unknown), ", ")}
    end
  end

  defp key(key) when is_binary(key) do
    if Regex.match?(@key_format, key),
      do: {:ok, key},
      else: {:error, "key must be 1 to 40 lowercase letters, digits or inner hyphens"}
  end

  defp key(_key), do: {:error, "key must be a string"}

  defp text(value, field) when is_binary(value) do
    value = String.trim(value)

    cond do
      value == "" ->
        {:error, field <> " must not be blank"}

      String.length(value) > @max_text_length ->
        {:error, field <> " is too long"}

      String.match?(value, ~r/[\x00-\x1f\x7f]/) ->
        {:error, field <> " contains control characters"}

      true ->
        {:ok, value}
    end
  end

  defp text(_value, field), do: {:error, field <> " must be a string"}

  @doc """
  `host` in the form brands are matched by: trimmed, lowercase and without
  a trailing dot. nil for anything that is no hostname.
  """
  @spec normalize_host(term()) :: String.t() | nil
  def normalize_host(host) when is_binary(host) do
    host = host |> String.trim() |> String.downcase() |> String.trim_trailing(".")
    if valid_host?(host), do: host, else: nil
  end

  def normalize_host(_host), do: nil

  defp host(host) when is_binary(host) do
    case normalize_host(host) do
      nil -> {:error, "host must be a fully qualified hostname, without scheme, port or path"}
      normalized -> {:ok, normalized}
    end
  end

  defp host(_host), do: {:error, "host must be a string"}

  defp valid_host?(host) do
    labels = String.split(host, ".")

    byte_size(host) <= 253 and length(labels) >= 2 and
      Enum.all?(labels, &Regex.match?(@label_format, &1)) and
      not Regex.match?(~r/\A[0-9.]+\z/, host)
  end

  defp page_id(id) when is_integer(id) and id > 0, do: {:ok, id}
  defp page_id(_id), do: {:error, "booking_page_id must be a positive integer"}

  defp email(email) when is_binary(email) do
    email = email |> String.trim() |> String.downcase()

    if Regex.match?(@email_format, email) and byte_size(email) <= 254,
      do: {:ok, email},
      else: {:error, "from_email must be an email address"}
  end

  defp email(_email), do: {:error, "from_email must be a string"}

  defp logo(nil), do: {:ok, nil}

  defp logo(path) when is_binary(path) do
    with :ok <- absolute(path),
         {:ok, %File.Stat{type: :regular, size: size}} <- File.stat(path),
         true <- size <= @max_logo_bytes,
         {:ok, @png_signature <> _rest} <- File.read(path) do
      {:ok, path}
    else
      _invalid ->
        {:error, "logo must be an absolute path to a readable PNG file of at most 512 KiB"}
    end
  end

  defp logo(_path), do: {:error, "logo must be a string"}

  defp absolute(path), do: if(Path.type(path) == :absolute, do: :ok, else: :error)

  defp accent(nil), do: {:ok, nil}

  defp accent(hex) when is_binary(hex) do
    case Colour.cast_hex(hex) do
      {:ok, normalised} -> {:ok, normalised}
      :error -> {:error, "accent must be a #rrggbb colour"}
    end
  end

  defp accent(_hex), do: {:error, "accent must be a string"}

  defp unique(brands, field) do
    case brands
         |> Enum.frequencies_by(&Map.fetch!(&1, field))
         |> Enum.find(fn {_v, n} -> n > 1 end) do
      nil -> :ok
      {value, _count} -> {:error, "#{field} #{inspect(value)} is used by more than one brand"}
    end
  end

  defp check_canonical(brands, canonical_host) do
    canonical = canonical_host |> to_string() |> String.downcase()

    case Enum.find(brands, &(&1.host == canonical)) do
      nil -> {:ok, brands}
      brand -> {:error, "brand #{brand.key} uses the canonical host #{canonical}"}
    end
  end
end
