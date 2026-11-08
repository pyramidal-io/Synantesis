defmodule Tymeslot.Brands.VerificationQueries do
  @moduledoc """
  Reads and writes of `brand_verifications` (`Tymeslot.Brands.VerificationSchema`),
  for `Tymeslot.Brands.Verifications`. A row is keyed by its brand, kind
  and subject, the exact hostname or address checked.
  """

  import Ecto.Query

  alias Tymeslot.Brands.VerificationSchema
  alias Tymeslot.Repo

  @type kind :: VerificationSchema.kind()

  @doc "The row for `brand_key`'s `kind` check of `subject`, or nil."
  @spec get(String.t(), kind(), String.t()) :: VerificationSchema.t() | nil
  def get(brand_key, kind, subject), do: brand_key |> keyed(kind, subject) |> Repo.one()

  @doc "When `brand_key`'s `kind` check of `subject` passed, or nil."
  @spec verified_at(String.t(), kind(), String.t()) :: DateTime.t() | nil
  def verified_at(brand_key, kind, subject) do
    brand_key
    |> keyed(kind, subject)
    |> select([v], v.verified_at)
    |> Repo.one()
  end

  @doc "Whether `brand_key`'s `kind` check of `subject` passed."
  @spec verified?(String.t(), kind(), String.t()) :: boolean()
  def verified?(brand_key, kind, subject) do
    brand_key
    |> keyed(kind, subject)
    |> where([v], not is_nil(v.verified_at))
    |> Repo.exists?()
  end

  @doc """
  Stores a pending check's code hash and expiry, keeping any earlier
  verification of the same subject until the code is confirmed.
  """
  @spec put_challenge(String.t(), kind(), String.t(), binary(), DateTime.t()) ::
          VerificationSchema.t()
  def put_challenge(brand_key, kind, subject, challenge_hash, expires_at) do
    now = DateTime.utc_now(:second)

    Repo.insert!(
      %VerificationSchema{
        brand_key: brand_key,
        kind: kind,
        subject: subject,
        challenge_hash: challenge_hash,
        challenge_expires_at: expires_at
      },
      on_conflict: [
        set: [challenge_hash: challenge_hash, challenge_expires_at: expires_at, updated_at: now]
      ],
      conflict_target: [:brand_key, :kind, :subject]
    )
  end

  @doc "Records `brand_key`'s `kind` check of `subject` passed now, ending any pending code."
  @spec mark_verified(String.t(), kind(), String.t()) :: VerificationSchema.t()
  def mark_verified(brand_key, kind, subject) do
    now = DateTime.utc_now(:second)

    Repo.insert!(
      %VerificationSchema{brand_key: brand_key, kind: kind, subject: subject, verified_at: now},
      on_conflict: [
        set: [verified_at: now, challenge_hash: nil, challenge_expires_at: nil, updated_at: now]
      ],
      conflict_target: [:brand_key, :kind, :subject]
    )
  end

  @doc "Deletes every `kind` row of `brand_key`, whatever its subject; returns how many."
  @spec delete_all(String.t(), kind()) :: non_neg_integer()
  def delete_all(brand_key, kind) do
    {count, _rows} =
      Repo.delete_all(
        from(v in VerificationSchema, where: v.brand_key == ^brand_key and v.kind == ^kind)
      )

    count
  end

  defp keyed(brand_key, kind, subject) do
    from(v in VerificationSchema,
      where: v.brand_key == ^brand_key and v.kind == ^kind and v.subject == ^subject
    )
  end
end
