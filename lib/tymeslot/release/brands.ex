defmodule Tymeslot.Release.Brands do
  @moduledoc """
  The operator's commands for branded booking domains (`Tymeslot.Brands`,
  docs/BRANDED_DOMAINS.md), run on the live node:

      bin/tymeslot rpc 'Tymeslot.Release.Brands.list()'
      bin/tymeslot rpc 'Tymeslot.Release.Brands.verify_host("acme")'
      bin/tymeslot rpc 'Tymeslot.Release.Brands.send_sender_check("acme", "ops@example.com")'
      bin/tymeslot rpc 'Tymeslot.Release.Brands.confirm_sender("acme", "ABCD1234")'
      bin/tymeslot rpc 'Tymeslot.Release.Brands.revoke("acme", :sender)'

  Brands themselves are configuration (`SYNANTESIS_BRANDS_FILE`); these
  record whether a brand's hostname and sender work, which a brand needs
  before it routes or sends. Each command prints its outcome, the last line
  starting `PASSED:` or `FAILED:` where it checks something, and returns it.
  """

  alias Swoosh.Email
  alias Tymeslot.Brands
  alias Tymeslot.Brands.Brand
  alias Tymeslot.Brands.Verifications
  alias Tymeslot.Emails.Delivery
  alias Tymeslot.Emails.Sender
  alias Tymeslot.Emails.Shared.MjmlEmail
  alias Tymeslot.Release

  @type brand_status :: %{
          key: String.t(),
          host: String.t(),
          from_email: String.t(),
          booking_page_id: pos_integer(),
          page: String.t() | nil,
          host_verified_at: DateTime.t() | nil,
          sender_verified_at: DateTime.t() | nil,
          routes: boolean(),
          sends: boolean()
        }

  @doc """
  Every configured brand: its page (`username/slug`, nil when the page is
  gone or a draft), when its hostname and sender were verified, and whether
  it routes (hostname verified) and sends (both verified).
  """
  @spec list() :: [brand_status()]
  def list do
    Release.ensure_running!()

    statuses = Enum.map(Brands.list(), &status/1)

    if statuses == [] do
      IO.puts("No brands configured (SYNANTESIS_BRANDS_FILE is unset).")
    else
      Enum.each(statuses, &print_status/1)
    end

    statuses
  end

  defp status(%Brand{} = brand) do
    verified = Verifications.status(brand)

    page =
      case Brands.page(brand) do
        {:ok, page, username} -> username <> "/" <> page.slug
        :error -> nil
      end

    %{
      key: brand.key,
      host: brand.host,
      from_email: brand.from_email,
      booking_page_id: brand.booking_page_id,
      page: page,
      host_verified_at: verified.host,
      sender_verified_at: verified.sender,
      routes: not is_nil(verified.host),
      sends: not is_nil(verified.host) and not is_nil(verified.sender)
    }
  end

  defp print_status(status) do
    IO.puts("""
    #{status.key}: https://#{status.host}
      page:   #{status.page || "MISSING (booking page #{status.booking_page_id} is gone or a draft)"}
      host:   #{verified_text(status.host_verified_at)}
      sender: #{status.from_email}, #{verified_text(status.sender_verified_at)}
      routes: #{status.routes}, sends: #{status.sends}
    """)
  end

  defp verified_text(nil), do: "NOT VERIFIED"
  defp verified_text(at), do: "verified #{DateTime.to_iso8601(at)}"

  @doc """
  Checks that `https://<host>` of the brand `key` reaches this instance
  under a valid certificate (`Verifications.check_host/1`), and records the
  hostname verified when it does.
  """
  @spec verify_host(String.t()) :: :ok | {:error, term()}
  def verify_host(key) when is_binary(key) do
    Release.ensure_running!()

    with {:ok, brand} <- fetch(key) do
      brand
      |> Verifications.check_host()
      |> report("hostname #{brand.host} of brand #{key}")
    end
  end

  @doc """
  Starts a check of the brand `key`'s sender: sends a message with a
  one-time code from the brand's address to `to_address`, a mailbox the
  operator reads. The provider refuses an address it has not verified, which
  fails the check here; otherwise confirm with the code
  (`confirm_sender/2`) once it has arrived.
  """
  @spec send_sender_check(String.t(), String.t()) :: :ok | {:error, term()}
  def send_sender_check(key, to_address) when is_binary(key) and is_binary(to_address) do
    Release.ensure_running!()

    with {:ok, brand} <- fetch(key) do
      {:ok, code} = Verifications.start_sender_check(brand)

      result =
        Sender.with_sender(Sender.for_brand(brand), fn ->
          brand |> sender_check_email(to_address, code) |> Delivery.deliver()
        end)

      case result do
        {:ok, _receipt} ->
          IO.puts(
            "PASSED: sent from #{brand.from_email} to #{to_address}; confirm with the code it carries"
          )

          :ok

        {:error, reason} = error ->
          IO.puts(
            "FAILED: the provider did not send from #{brand.from_email}: #{inspect(reason)}"
          )

          error
      end
    end
  end

  @doc "Confirms the brand `key`'s sender with the code `send_sender_check/2` sent."
  @spec confirm_sender(String.t(), String.t()) :: :ok | {:error, term()}
  def confirm_sender(key, code) when is_binary(key) and is_binary(code) do
    Release.ensure_running!()

    with {:ok, brand} <- fetch(key) do
      brand
      |> Verifications.confirm_sender(code)
      |> report("sender #{brand.from_email} of brand #{key}")
    end
  end

  @doc """
  Withdraws the brand `key`'s hostname (`:host`) or sender (`:sender`)
  verification: the brand stops routing, or sending, until verified again.
  Its bookings' mail is held meanwhile, never sent under another identity.
  """
  @spec revoke(String.t(), :host | :sender) :: non_neg_integer()
  def revoke(key, kind) when is_binary(key) and kind in [:host, :sender] do
    Release.ensure_running!()

    count = Verifications.revoke(key, kind)
    IO.puts("Revoked #{count} #{kind} verification(s) of brand #{key}.")
    count
  end

  defp fetch(key) do
    case Brands.get(key) do
      %Brand{} = brand ->
        {:ok, brand}

      nil ->
        IO.puts("FAILED: no brand #{key} is configured")
        {:error, :unknown_brand}
    end
  end

  defp report(:ok, what) do
    IO.puts("PASSED: #{what} is verified")
    :ok
  end

  defp report({:error, reason} = error, what) do
    IO.puts("FAILED: #{what} is not verified: #{inspect(reason)}")
    error
  end

  # Operator mail, so plain English like the admin alerts. Sent under the
  # brand's sender, which `base_email/0` reads.
  defp sender_check_email(brand, to_address, code) do
    confirm =
      "bin/tymeslot rpc 'Tymeslot.Release.Brands.confirm_sender(\"#{brand.key}\", \"#{code}\")'"

    MjmlEmail.base_email()
    |> Email.to(to_address)
    |> Email.subject("Sender check for #{brand.name}")
    |> Email.text_body("""
    This message checks that #{brand.from_email} can send the booking mail of
    brand #{brand.key} (https://#{brand.host}).

    Your code: #{code}

    Confirm it on the server within an hour:

        #{confirm}
    """)
    |> Email.html_body("""
    <p>This message checks that #{brand.from_email} can send the booking mail of
    brand #{brand.key} (https://#{brand.host}).</p>
    <p>Your code: <strong>#{code}</strong></p>
    <p>Confirm it on the server within an hour:</p>
    <pre>#{confirm}</pre>
    """)
  end
end
