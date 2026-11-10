defmodule Tymeslot.Brands.Verifications do
  @moduledoc """
  Whether a brand's hostname and sender work for this instance, checked by
  the operator (`Tymeslot.Release.Brands`) and recorded for the exact value
  checked (`Tymeslot.Brands.VerificationSchema`).

  ## Hostname

  `check_host/1` fetches `https://<host>/.well-known/synantesis-brand/<nonce>`
  with certificate verification and without following redirects. This
  instance answers that path on a configured brand's host with an HMAC of
  the host and the nonce under its `secret_key_base` (`host_proof/2`, served
  by `TymeslotWeb.Plugs.BrandHost`), so a matching answer shows that DNS,
  TLS and the proxy in front deliver that hostname, under a valid
  certificate, to this instance and no other.

  ## Sender

  `start_sender_check/1` stores a one-time code, and the operator sends it
  under the brand's identity to a mailbox they read
  (`Tymeslot.Release.Brands.send_sender_check/2`). Mail goes out only through
  the instance's one mail provider, which refuses a sender it has not
  verified (Postmark: a sender signature or domain). `confirm_sender/2`
  takes the code back from the received message, which shows that the
  provider accepted the address and delivered mail from it.
  """

  alias Plug.Crypto
  alias Tymeslot.Brands.Brand
  alias Tymeslot.Brands.VerificationQueries
  alias Tymeslot.Brands.VerificationSchema
  alias Tymeslot.Infrastructure.HTTPClient
  alias TymeslotWeb.Endpoint

  @proof_prefix ["", ".well-known", "synantesis-brand"]
  @nonce_format ~r/\A[A-Za-z0-9_-]{16,64}\z/
  @challenge_ttl_seconds 3600
  @host_check_timeout_ms 10_000

  @type kind :: VerificationSchema.kind()

  @doc "Whether `brand`'s current hostname or sender (`kind`) is verified."
  @spec verified?(Brand.t(), kind()) :: boolean()
  def verified?(%Brand{} = brand, kind) when kind in [:host, :sender],
    do: VerificationQueries.verified?(brand.key, kind, subject(brand, kind))

  @doc "When `brand`'s current hostname and sender were verified, nil for either one not."
  @spec status(Brand.t()) :: %{host: DateTime.t() | nil, sender: DateTime.t() | nil}
  def status(%Brand{} = brand) do
    Map.new([:host, :sender], fn kind ->
      {kind, VerificationQueries.verified_at(brand.key, kind, subject(brand, kind))}
    end)
  end

  @doc "The value of `brand` a verification of `kind` is for."
  @spec subject(Brand.t(), kind()) :: String.t()
  def subject(%Brand{host: host}, :host), do: host
  def subject(%Brand{from_email: email}, :sender), do: email

  @doc "Removes every `kind` verification of the brand `brand_key`."
  @spec revoke(String.t(), kind()) :: non_neg_integer()
  def revoke(brand_key, kind) when is_binary(brand_key) and kind in [:host, :sender],
    do: VerificationQueries.delete_all(brand_key, kind)

  ## Hostname

  @doc """
  The nonce in `path_info` when it is the hostname check's path, else nil.
  """
  @spec proof_nonce([String.t()]) :: String.t() | nil
  def proof_nonce([".well-known", "synantesis-brand", nonce]) do
    if Regex.match?(@nonce_format, nonce), do: nonce, else: nil
  end

  def proof_nonce(_path_info), do: nil

  @doc "The answer this instance gives to the hostname check for `nonce` on `host`."
  @spec host_proof(String.t(), String.t()) :: String.t()
  def host_proof(host, nonce) when is_binary(host) and is_binary(nonce) do
    secret = Endpoint.config(:secret_key_base)

    :hmac
    |> :crypto.mac(:sha256, secret, "synantesis-brand-host\n" <> host <> "\n" <> nonce)
    |> Base.url_encode64(padding: false)
  end

  @doc """
  Checks that `https://<host>` reaches this instance (see the moduledoc),
  and records the hostname verified when it does.
  """
  @spec check_host(Brand.t()) ::
          :ok
          | {:error,
             {:unreachable, String.t()}
             | {:unexpected_status, integer()}
             | :wrong_instance}
  def check_host(%Brand{} = brand) do
    nonce = 24 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
    url = Brand.origin(brand) <> Enum.join(@proof_prefix ++ [nonce], "/")

    case HTTPClient.get(url, [], redirect: false, timeout: @host_check_timeout_ms) do
      {:ok, %{status: 200, body: body}} when is_binary(body) ->
        if Crypto.secure_compare(String.trim(body), host_proof(brand.host, nonce)),
          do: record_verified(brand, :host),
          else: {:error, :wrong_instance}

      {:ok, %{status: status}} ->
        {:error, {:unexpected_status, status}}

      {:error, exception} ->
        {:error, {:unreachable, Exception.message(exception)}}
    end
  end

  ## Sender

  @doc """
  Starts a check of `brand`'s sender: stores a fresh code, valid for an
  hour, and returns it to be sent under the brand's identity. A sender
  already verified stays verified until the code is confirmed or revoked.
  """
  @spec start_sender_check(Brand.t()) :: {:ok, String.t()}
  def start_sender_check(%Brand{} = brand) do
    code = 5 |> :crypto.strong_rand_bytes() |> Base.encode32(padding: false)
    expires_at = DateTime.add(DateTime.utc_now(:second), @challenge_ttl_seconds)

    _row =
      VerificationQueries.put_challenge(
        brand.key,
        :sender,
        subject(brand, :sender),
        hash(code),
        expires_at
      )

    {:ok, code}
  end

  @doc """
  Confirms `brand`'s sender with the code its check sent, and records the
  sender verified. Refused for a wrong or expired code, or for a check
  started for another address than the brand's current one.
  """
  @spec confirm_sender(Brand.t(), String.t()) :: :ok | {:error, :invalid_code | :expired}
  def confirm_sender(%Brand{} = brand, code) when is_binary(code) do
    entered = code |> String.trim() |> String.upcase()

    case VerificationQueries.get(brand.key, :sender, subject(brand, :sender)) do
      %VerificationSchema{challenge_hash: stored, challenge_expires_at: expires}
      when is_binary(stored) ->
        cond do
          not Crypto.secure_compare(hash(entered), stored) -> {:error, :invalid_code}
          DateTime.compare(DateTime.utc_now(:second), expires) == :gt -> {:error, :expired}
          true -> record_verified(brand, :sender)
        end

      _no_check ->
        {:error, :invalid_code}
    end
  end

  defp record_verified(brand, kind) do
    _row = VerificationQueries.mark_verified(brand.key, kind, subject(brand, kind))
    :ok
  end

  defp hash(code), do: :crypto.hash(:sha256, code)
end
