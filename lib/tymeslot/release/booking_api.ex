defmodule Tymeslot.Release.BookingApi do
  @moduledoc """
  The operator's commands for REST booking API credentials
  (`Tymeslot.BookingApi`, docs/BOOKING_API.md), run on the live node:

      bin/tymeslot rpc 'Tymeslot.Release.BookingApi.issue(12, "Gatekeeper")'
      bin/tymeslot rpc 'Tymeslot.Release.BookingApi.issue(12, "Status reader", operations: ["bookings:read"])'
      bin/tymeslot rpc 'Tymeslot.Release.BookingApi.list()'
      bin/tymeslot rpc 'Tymeslot.Release.BookingApi.revoke(3)'

  A credential is bound to one booking page (by id) and to the page's owner.
  `issue/3` prints its token once; only a hash is stored, so a lost token is
  revoked and replaced, never recovered. Each command prints its outcome,
  the last line starting `PASSED:` or `FAILED:`, and returns it.
  """

  alias Tymeslot.BookingApi
  alias Tymeslot.BookingApi.BookerLinks
  alias Tymeslot.BookingApi.CredentialSchema
  alias Tymeslot.Clock
  alias Tymeslot.Release

  @doc """
  Issues a credential for the booking page `booking_page_id` and prints its
  token. Options as `Tymeslot.BookingApi.issue/3`: `:operations` (all by
  default) and `:expires_at` (a `DateTime`, never by default).
  """
  @spec issue(integer(), String.t(), keyword()) :: {:ok, integer()} | {:error, term()}
  def issue(booking_page_id, label, opts \\ []) do
    Release.ensure_running!()

    case BookingApi.issue(booking_page_id, label, opts) do
      {:ok, credential, token} ->
        IO.puts("""
        credential #{credential.id} for booking page #{credential.booking_page_id}: #{credential.label}
          operations: #{Enum.join(credential.operations, ", ")}
          expires:    #{expiry(credential.expires_at)}
          token:      #{token}

        Store the token now: it is not shown again.
        """)

        unless BookingApi.enabled?() do
          IO.puts("Note: the API is turned off (SYNANTESIS_BOOKING_API is not \"true\").")
        end

        case BookerLinks.missing_manage_url(credential.booking_page_id) do
          nil ->
            :ok

          fix ->
            IO.puts(
              "Note: no manage URL for this page. The bookers of bookings this " <>
                "credential makes get no change links in their mail. " <> fix
            )
        end

        IO.puts("PASSED: issued credential #{credential.id}")
        {:ok, credential.id}

      {:error, reason} = error ->
        IO.puts("FAILED: #{inspect(reason)}")
        error
    end
  end

  @doc "Every credential, newest first, without tokens."
  @spec list() :: [CredentialSchema.t()]
  def list do
    Release.ensure_running!()

    credentials = BookingApi.list_credentials()

    if credentials == [],
      do: IO.puts("No booking API credentials."),
      else: Enum.each(credentials, &print/1)

    credentials
  end

  @doc "Revokes the credential `id`: it stops working on the next request."
  @spec revoke(integer()) :: :ok | {:error, :not_found}
  def revoke(id) do
    Release.ensure_running!()

    case BookingApi.revoke(id) do
      {:ok, credential} ->
        IO.puts("PASSED: credential #{credential.id} revoked")
        :ok

      {:error, :not_found} = error ->
        IO.puts("FAILED: no credential #{id}")
        error
    end
  end

  defp print(%CredentialSchema{} = credential) do
    IO.puts("""
    #{credential.id}: #{credential.label} (#{credential.token_prefix}…)
      page:       #{credential.booking_page_id}
      operations: #{Enum.join(credential.operations, ", ")}
      state:      #{state(credential)}
      last used:  #{if credential.last_used_at, do: DateTime.to_iso8601(credential.last_used_at), else: "never"}
    """)
  end

  defp state(%CredentialSchema{revoked_at: %DateTime{} = at}),
    do: "revoked #{DateTime.to_iso8601(at)}"

  defp state(%CredentialSchema{} = credential) do
    if BookingApi.active?(credential, Clock.utc_now()),
      do: "active, expires #{expiry(credential.expires_at)}",
      else: "expired #{DateTime.to_iso8601(credential.expires_at)}"
  end

  defp expiry(nil), do: "never"
  defp expiry(%DateTime{} = at), do: DateTime.to_iso8601(at)
end
