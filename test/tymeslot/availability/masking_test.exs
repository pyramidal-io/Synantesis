defmodule Tymeslot.Availability.MaskingTest do
  @moduledoc """
  `Tymeslot.Availability.Masking`: which of a day's times stay visible.
  """

  use ExUnit.Case, async: true

  alias Ecto.Changeset
  alias Tymeslot.Availability.Masking
  alias Tymeslot.MeetingTypes.MeetingTypeSchema

  @moduletag :availability
  @moduletag :unit

  defp meeting_type(attrs \\ []) do
    struct!(
      MeetingTypeSchema,
      Keyword.merge(
        [
          id: 7,
          availability_mask_percent: 40,
          availability_mask_floor: 1,
          availability_mask_seed: "seed-one",
          max_participants: 1
        ],
        attrs
      )
    )
  end

  # `count` half-hourly starts on 2030-01-07 from 00:00 UTC.
  defp starts(count, day \\ ~D[2030-01-07]) do
    base = DateTime.new!(day, ~T[00:00:00], "Etc/UTC")
    for n <- 0..(count - 1)//1, do: DateTime.add(base, n * 30, :minute)
  end

  describe "enabled?/1" do
    test "is off by default and for a share of zero" do
      refute Masking.enabled?(meeting_type(availability_mask_percent: 0))
      refute Masking.enabled?(%MeetingTypeSchema{})
    end

    test "is on for a positive share" do
      assert Masking.enabled?(meeting_type())
    end

    test "is off for a group type, a fixed-dates type, for nil and for a map without the setting" do
      refute Masking.enabled?(meeting_type(max_participants: 5))
      refute Masking.enabled?(meeting_type(fixed_dates: true))
      refute Masking.enabled?(nil)
      refute Masking.enabled?(%{id: 1})
    end
  end

  describe "mask/2" do
    test "returns the starts untouched when masking is off" do
      day = starts(20)

      assert Masking.mask(day, meeting_type(availability_mask_percent: 0)) == day
      assert Masking.mask(day, nil) == day
    end

    test "is deterministic for a meeting type and day" do
      day = starts(40)
      type = meeting_type()

      assert Masking.mask(day, type) == Masking.mask(day, type)
      assert Masking.mask(day, type) == Enum.reverse(Masking.mask(Enum.reverse(day), type))
    end

    test "keeps the order of the starts and only removes" do
      day = starts(40)
      masked = Masking.mask(day, meeting_type())

      assert masked == Enum.filter(day, &(&1 in masked))
      assert length(masked) < length(day)
    end

    test "gives the same result whatever zone the starts are expressed in" do
      day = starts(40)
      zoned = Enum.map(day, &DateTime.shift_zone!(&1, "Asia/Tokyo"))

      assert Enum.map(Masking.mask(zoned, meeting_type()), &DateTime.to_unix/1) ==
               Enum.map(Masking.mask(day, meeting_type()), &DateTime.to_unix/1)
    end

    test "a time's visibility does not change when another time is removed" do
      day = starts(40)
      type = meeting_type()
      masked = Masking.mask(day, type)

      for booked <- day do
        remaining = List.delete(day, booked)
        after_booking = Masking.mask(remaining, type)

        # Everything that was visible stays visible; only the floor may bring
        # a hidden time back, and a floor of 1 is never short here.
        assert after_booking == List.delete(masked, booked)
      end
    end

    test "the secret and the meeting type change which times are hidden" do
      day = starts(48)

      refute Masking.mask(day, meeting_type()) ==
               Masking.mask(day, meeting_type(availability_mask_seed: "seed-two"))

      refute Masking.mask(day, meeting_type()) == Masking.mask(day, meeting_type(id: 8))
    end

    test "a type without a seed still masks the same way every time" do
      day = starts(48)
      type = meeting_type(availability_mask_seed: nil)

      assert Masking.mask(day, type) == Masking.mask(day, type)
      assert length(Masking.mask(day, type)) < length(day)
    end

    test "hides roughly the share asked for over many times" do
      day = starts(1000, ~D[2030-03-01])

      for percent <- [10, 40, 70] do
        masked = Masking.mask(day, meeting_type(availability_mask_percent: percent))
        hidden = (length(day) - length(masked)) / length(day) * 100

        assert_in_delta hidden, percent, 5
      end
    end

    test "the floor brings hidden times back until it is met" do
      day = starts(6)
      type = meeting_type(availability_mask_percent: 70, availability_mask_floor: 5)

      masked = Masking.mask(day, type)

      assert length(masked) >= 5
      assert Enum.all?(masked, &(&1 in day))
    end

    test "restores the hidden times nearest the share first" do
      day = starts(12)
      loose = meeting_type(availability_mask_percent: 70, availability_mask_floor: 1)
      tight = %{loose | availability_mask_floor: 6}

      # A higher floor only adds times to what a lower floor shows.
      assert Masking.mask(day, loose) -- Masking.mask(day, tight) == []
      assert length(Masking.mask(day, tight)) >= 6
    end

    test "a floor above the number of times shows them all" do
      day = starts(3)
      type = meeting_type(availability_mask_percent: 70, availability_mask_floor: 24)

      assert Masking.mask(day, type) == day
    end

    test "never hides the only time of a day" do
      for n <- 1..60 do
        single = starts(1, Date.add(~D[2030-01-07], n))

        assert Masking.mask(single, meeting_type(availability_mask_percent: 70)) == single
      end
    end

    test "never empties a day that has times" do
      for n <- 1..40, count <- [1, 2, 3, 5] do
        day = starts(count, Date.add(~D[2030-02-01], n))

        assert Masking.mask(day, meeting_type(availability_mask_percent: 70)) != []
      end
    end

    test "an empty day stays empty" do
      assert Masking.mask([], meeting_type()) == []
    end
  end

  describe "hidden?/3" do
    test "agrees with mask/2 for every time of the day" do
      day = starts(40)
      type = meeting_type(availability_mask_floor: 3)
      visible = Masking.mask(day, type)

      for start <- day do
        assert Masking.hidden?(day, start, type) == start not in visible
      end

      assert Enum.any?(day, &Masking.hidden?(day, &1, type))
    end

    test "is false when masking is off" do
      day = starts(40)

      refute Enum.any?(day, &Masking.hidden?(day, &1, meeting_type(availability_mask_percent: 0)))
    end

    test "is false for a time that is not among the day's times" do
      day = starts(40)
      other = DateTime.new!(~D[2030-01-08], ~T[03:00:00], "Etc/UTC")

      refute Masking.hidden?(day, other, meeting_type())
    end
  end

  describe "validate_changeset/1" do
    defp changeset(attrs, base \\ %MeetingTypeSchema{}) do
      base
      |> Changeset.cast(attrs, [:availability_mask_percent, :availability_mask_floor])
      |> Masking.validate_changeset()
    end

    test "accepts masking off, with no seed generated" do
      cs = changeset(%{availability_mask_percent: 0})

      assert cs.valid?
      assert Changeset.get_field(cs, :availability_mask_seed) == nil
    end

    test "generates a seed when masking is first turned on" do
      cs = changeset(%{availability_mask_percent: 30})

      assert cs.valid?
      assert seed = Changeset.get_change(cs, :availability_mask_seed)
      assert byte_size(seed) == 64
    end

    test "keeps an existing seed" do
      cs =
        changeset(%{availability_mask_percent: 30}, %MeetingTypeSchema{
          availability_mask_seed: "kept"
        })

      refute Changeset.get_change(cs, :availability_mask_seed)
      assert Changeset.get_field(cs, :availability_mask_seed) == "kept"
    end

    test "a seed cannot be supplied from input" do
      cs =
        %MeetingTypeSchema{}
        |> Changeset.cast(%{availability_mask_seed: "mine"}, [:availability_mask_percent])
        |> Masking.validate_changeset()

      refute Changeset.get_change(cs, :availability_mask_seed)
    end

    test "bounds the share to 0..70" do
      assert changeset(%{availability_mask_percent: 70}).valid?
      refute changeset(%{availability_mask_percent: 71}).valid?
      refute changeset(%{availability_mask_percent: -1}).valid?
    end

    test "bounds the floor to 1..24" do
      assert changeset(%{availability_mask_floor: 1}).valid?
      assert changeset(%{availability_mask_floor: 24}).valid?
      refute changeset(%{availability_mask_floor: 0}).valid?
      refute changeset(%{availability_mask_floor: 25}).valid?
    end

    test "refuses a blank share or floor" do
      refute changeset(%{availability_mask_percent: nil}).valid?
      refute changeset(%{availability_mask_floor: nil}).valid?
    end
  end
end
