defmodule Tymeslot.BookingApi.ManageUrl do
  @moduledoc """
  An agent's manage URL: where the booker of a booking made through the
  REST booking API is sent to cancel or move it (`Tymeslot.BookingApi.BookerLinks`).

  A brand names its own (`manage_url` in the brands file,
  `Tymeslot.Brands.Config`); `SYNANTESIS_BOOKING_API_MANAGE_URL` names the
  one for unbranded bookings. Both are checked here, and an invalid one
  stops the boot.

  A manage URL is an absolute `https` URL with a host, without user info or
  a fragment, at most 1024 bytes, that mail may link to
  (`Tymeslot.Security.UrlValidation.validate_http_url/1`, which also caps
  the whole link at 2000 characters: the capability adds a few hundred). It
  may carry a query of its own, but not the names the booker's link adds
  (`capability`, `intent`).
  """

  alias Tymeslot.Security.UrlValidation

  @max_bytes 1024
  @reserved ~w(capability intent)

  @doc "The query names the booker's link adds to a manage URL."
  @spec reserved_params() :: [String.t()]
  def reserved_params, do: @reserved

  @doc """
  `value` as a manage URL, or `{:error, message}` naming `field`. nil is no
  manage URL.
  """
  @spec parse(term(), String.t()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def parse(nil, _field), do: {:ok, nil}

  def parse(value, field) when is_binary(value) do
    value = String.trim(value)

    with :ok <- printable(value, field),
         {:ok, uri} <- absolute_https(value, field),
         :ok <- query(uri, field),
         :ok <- linkable(value, field) do
      {:ok, value}
    end
  end

  def parse(_value, field), do: {:error, field <> " must be a string"}

  @doc "As `parse/2`, raising `ArgumentError` with the message."
  @spec parse!(term(), String.t()) :: String.t() | nil
  def parse!(value, field) do
    case parse(value, field) do
      {:ok, url} -> url
      {:error, message} -> raise ArgumentError, message
    end
  end

  defp printable(value, field) do
    cond do
      value == "" -> {:error, field <> " must not be blank"}
      byte_size(value) > @max_bytes -> {:error, field <> " is too long"}
      String.match?(value, ~r/[\s\x00-\x1f\x7f]/u) -> {:error, field <> " contains spaces"}
      true -> :ok
    end
  end

  defp absolute_https(value, field) do
    case URI.new(value) do
      {:ok, %URI{scheme: "https", host: host, userinfo: nil, fragment: nil} = uri}
      when is_binary(host) and host != "" ->
        {:ok, uri}

      _other ->
        {:error,
         field <> " must be an absolute https URL with a host, without user info or fragment"}
    end
  end

  defp linkable(value, field) do
    case UrlValidation.validate_http_url(value) do
      :ok -> :ok
      {:error, _message} -> {:error, field <> " is not a URL mail may link to"}
    end
  end

  defp query(%URI{query: nil}, _field), do: :ok

  defp query(%URI{query: query}, field) do
    case :uri_string.dissect_query(query) do
      pairs when is_list(pairs) ->
        names = Enum.map(pairs, &elem(&1, 0))

        case Enum.filter(@reserved, &(&1 in names)) do
          [] -> :ok
          taken -> {:error, field <> " must not use the query names " <> Enum.join(taken, ", ")}
        end

      {:error, _reason, _at} ->
        {:error, field <> " has a malformed query"}
    end
  end
end
