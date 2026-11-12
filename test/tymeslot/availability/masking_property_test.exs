defmodule Tymeslot.Availability.MaskingPropertyTest do
  @moduledoc """
  Properties of `Tymeslot.Availability.Masking` over random days, shares,
  floors, seeds and meeting type ids: the mask is deterministic, only removes,
  keeps the floor, is the identity at zero percent, leaves the other times
  alone when one time goes, and `hidden?/3` agrees with `mask/2`.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Tymeslot.Availability.Masking
  alias Tymeslot.MeetingTypes.MeetingTypeSchema

  @moduletag :availability
  @moduletag :unit

  @day_start ~U[2030-01-07 00:00:00Z]

  # A day's starts: 0..60 distinct minutes of one UTC day, in any order.
  defp starts_gen do
    gen all(minutes <- uniq_list_of(integer(0..1439), max_length: 60)) do
      Enum.map(minutes, &DateTime.add(@day_start, &1, :minute))
    end
  end

  defp meeting_type_gen(percent_gen \\ integer(0..70)) do
    gen all(
          percent <- percent_gen,
          floor <- integer(1..24),
          seed <- string(:alphanumeric, min_length: 1, max_length: 32),
          id <- integer(1..1_000_000)
        ) do
      %MeetingTypeSchema{
        id: id,
        availability_mask_percent: percent,
        availability_mask_floor: floor,
        availability_mask_seed: seed
      }
    end
  end

  defp masking_gen, do: meeting_type_gen(integer(1..70))

  property "is deterministic" do
    check all(starts <- starts_gen(), type <- meeting_type_gen()) do
      assert Masking.mask(starts, type) == Masking.mask(starts, type)
    end
  end

  property "only removes: the result is a subsequence of the input, in order" do
    check all(starts <- starts_gen(), type <- meeting_type_gen()) do
      result = Masking.mask(starts, type)

      assert result == Enum.filter(starts, &(&1 in result))
      assert length(result) <= length(starts)
    end
  end

  property "keeps at least the floor, or the whole day when it has fewer times" do
    check all(starts <- starts_gen(), type <- meeting_type_gen()) do
      result = Masking.mask(starts, type)

      assert length(result) >= min(type.availability_mask_floor, length(starts))
    end
  end

  property "a share of zero changes nothing" do
    check all(starts <- starts_gen(), type <- meeting_type_gen(constant(0))) do
      assert Masking.mask(starts, type) == starts
    end
  end

  property "removing a visible time keeps every other visible time visible" do
    check all(
            starts <- filter(starts_gen(), &(&1 != [])),
            type <- masking_gen(),
            index <- integer(0..59)
          ) do
      visible = Masking.mask(starts, type)
      removed = Enum.at(visible, rem(index, length(visible)))
      after_removal = Masking.mask(starts -- [removed], type)
      expected = visible -- [removed]

      # Nothing that was visible disappears, and at most one time comes back,
      # which only the floor can ask for.
      assert expected -- after_removal == []
      extra = after_removal -- expected
      assert length(extra) <= 1

      if extra != [] do
        assert length(after_removal) == min(type.availability_mask_floor, length(starts) - 1)
      end

      # Still at or above the floor without any restoring: the set is exact.
      if length(expected) >= type.availability_mask_floor do
        assert after_removal == expected
      end
    end
  end

  property "removing a hidden time changes nothing for the visible ones" do
    check all(starts <- starts_gen(), type <- masking_gen(), index <- integer(0..59)) do
      visible = Masking.mask(starts, type)

      case starts -- visible do
        [] ->
          :ok

        hidden ->
          removed = Enum.at(hidden, rem(index, length(hidden)))

          assert Masking.mask(starts -- [removed], type) == visible
      end
    end
  end

  property "hidden?/3 agrees with mask/2 for every start of the day" do
    check all(starts <- starts_gen(), type <- meeting_type_gen()) do
      visible = Masking.mask(starts, type)

      for start <- starts do
        assert Masking.hidden?(starts, start, type) == start not in visible
      end
    end
  end

  property "hidden?/3 never hides a time the day does not list" do
    check all(
            starts <- starts_gen(),
            type <- masking_gen(),
            minute <- integer(0..1439)
          ) do
      outsider = DateTime.add(@day_start, minute, :minute)

      if outsider not in starts do
        refute Masking.hidden?(starts, outsider, type)
      end
    end
  end
end
