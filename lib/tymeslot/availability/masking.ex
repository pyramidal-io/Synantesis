defmodule Tymeslot.Availability.Masking do
  @moduledoc """
  Opt-in availability masking: hides a share of a meeting type's bookable
  times so a host whose calendar is wide open can look in demand.

  A host turns it on per meeting type with two settings:

    * `availability_mask_percent` - the share of times to hide, `0` (off, the
      default) to `70`.
    * `availability_mask_floor` - the fewest times to keep visible on a day
      that has any, at least `1`, so masking never empties a day.

  `mask/2` is the one place the rule lives. `Tymeslot.Availability.Offer`
  calls it once, on the starts `Calculate.available_starts/6` computed, so
  the booking page, its embeds, the week view and the REST API all list the
  same masked set. The booking submit asks `hidden?/3` about the same list
  (`Tymeslot.Bookings.MaskCheck`), so a hidden time is refused like one that
  is not offered.

  ## Which times are hidden

  Hiding is decided time by time, never by shuffling a day's list. Each
  start gets a score in `[0, 1)` from a keyed hash (HMAC-SHA256) of the
  meeting type's id and the start instant, keyed with the type's own secret
  (`availability_mask_seed`). A time is hidden when its score is below the
  share. The same type, instant and secret always give the same score, so a
  refresh, another device or an embed shows the same times, and a booking
  that removes one time leaves every other time's visibility alone. The
  instant already names the date, and it does not depend on the booker's
  timezone, so one instant is hidden or shown the same way for every booker.

  The floor is then applied to each day. When fewer than the floor are
  visible, hidden times come back, those whose score is nearest the share
  first, until the floor is met or every time is visible.

  Group meeting types are never masked: their times are sessions that exist
  for others to join, not open capacity. Nor are types with fixed dates,
  whose times are ones the host listed by hand (planned sessions and offered
  times). Polls and events the host creates do not pass through `Offer`'s
  open-slot path at all.

  The seed is a server-side secret: it is not cast from input and never
  appears in any output.
  """

  import Ecto.Changeset

  alias Tymeslot.MeetingTypes.MeetingTypeSchema

  @max_percent 70
  @max_floor 24

  # 2^64: scores are the first eight bytes of the MAC read as an integer.
  @score_modulus 18_446_744_073_709_551_616

  @doc "The shares a host may set, in percent. `0` is off."
  @spec percent_range() :: Range.t()
  def percent_range, do: 0..@max_percent

  @doc "The floors a host may set: times kept visible on a day that has any."
  @spec floor_range() :: Range.t()
  def floor_range, do: 1..@max_floor

  @doc """
  Whether `meeting_type` masks its times: a share above zero on a type that
  is neither a group type nor a fixed-dates type. Anything that is not a meeting type with the setting
  (nil, a demo map) does not mask.
  """
  @spec enabled?(term()) :: boolean()
  def enabled?(%{availability_mask_percent: percent} = meeting_type)
      when is_integer(percent) and percent > 0,
      do:
        not MeetingTypeSchema.group?(meeting_type) and Map.get(meeting_type, :fixed_dates) != true

  def enabled?(_meeting_type), do: false

  @doc """
  The starts of one day (the booker's date) that stay visible, in the order
  given. Returns `starts` unchanged when the type does not mask.
  """
  @spec mask([DateTime.t()], term()) :: [DateTime.t()]
  def mask(starts, meeting_type) do
    if enabled?(meeting_type) do
      starts
      |> visible_set(meeting_type)
      |> then(fn kept -> Enum.filter(starts, &(key(&1) in kept)) end)
    else
      starts
    end
  end

  @doc """
  Whether `start` is a time of `day_starts` that masking hides. A time that is
  not in `day_starts` at all is not hidden: it is unavailable, which the
  caller's other checks refuse.
  """
  @spec hidden?([DateTime.t()], DateTime.t(), term()) :: boolean()
  def hidden?(day_starts, %DateTime{} = start, meeting_type) do
    enabled?(meeting_type) and
      Enum.any?(day_starts, &(key(&1) == key(start))) and
      key(start) not in visible_set(day_starts, meeting_type)
  end

  @doc """
  Masking's part of the meeting-type changeset: bounds on the two settings and
  a seed once masking is on.

  The seed is generated here, the first time a save leaves masking on, so a
  type that masks always has one. Turning masking off keeps it, so turning it
  back on hides the same times again.
  """
  @spec validate_changeset(Ecto.Changeset.t()) :: Ecto.Changeset.t()
  def validate_changeset(changeset) do
    changeset
    |> validate_required([:availability_mask_percent, :availability_mask_floor])
    |> validate_number(:availability_mask_percent,
      greater_than_or_equal_to: percent_range().first,
      less_than_or_equal_to: percent_range().last
    )
    |> validate_number(:availability_mask_floor,
      greater_than_or_equal_to: floor_range().first,
      less_than_or_equal_to: floor_range().last
    )
    |> check_constraint(:availability_mask_percent,
      name: :meeting_types_availability_mask_percent_range
    )
    |> check_constraint(:availability_mask_floor,
      name: :meeting_types_availability_mask_floor_range
    )
    |> ensure_seed()
  end

  defp ensure_seed(changeset) do
    percent = get_field(changeset, :availability_mask_percent)
    seed = get_field(changeset, :availability_mask_seed)

    if is_integer(percent) and percent > 0 and blank?(seed),
      do: put_change(changeset, :availability_mask_seed, new_seed()),
      else: changeset
  end

  defp new_seed, do: 32 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

  defp blank?(value), do: is_nil(value) or value == ""

  # The unix seconds of each start: the identity of an instant whatever zone
  # the DateTime is expressed in.
  defp key(%DateTime{} = start), do: DateTime.to_unix(start)

  defp visible_set(starts, meeting_type) do
    share = meeting_type.availability_mask_percent / 100
    scored = Enum.map(starts, &{key(&1), score(key(&1), meeting_type)})
    {visible, hidden} = Enum.split_with(scored, fn {_key, score} -> score >= share end)

    missing = max(floor_of(meeting_type) - length(visible), 0)

    restored =
      hidden
      |> Enum.sort_by(fn {key, score} -> {-score, key} end)
      |> Enum.take(missing)

    MapSet.new(visible ++ restored, fn {key, _score} -> key end)
  end

  defp floor_of(%{availability_mask_floor: floor}) when is_integer(floor) and floor >= 1,
    do: floor

  defp floor_of(_meeting_type), do: 1

  defp score(unix, meeting_type) do
    <<number::unsigned-integer-size(64), _rest::binary>> =
      :crypto.mac(:hmac, :sha256, secret(meeting_type), "#{meeting_type.id}|#{unix}")

    number / @score_modulus
  end

  # A type saved without a seed (a row written around the changeset) still
  # masks the same way every time, from a key of its own.
  defp secret(%{availability_mask_seed: seed}) when is_binary(seed) and seed != "", do: seed
  defp secret(meeting_type), do: "tymeslot-availability-mask-#{meeting_type.id}"
end
