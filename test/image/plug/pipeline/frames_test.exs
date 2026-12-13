defmodule Image.Plug.Pipeline.FramesTest do
  use ExUnit.Case, async: true

  alias Image.Plug.Error
  alias Image.Plug.Pipeline.Frames

  @animated Path.expand("../../../fixtures/images/animated.webp", __DIR__)

  # Twelve frames of 400x400.
  defp animation do
    Image.open!(@animated, pages: :all)
  end

  describe "animated?/1" do
    test "is true for every frame of an animation" do
      assert Frames.animated?(animation())
    end

    test "is false for the first frame of an animation and for a still image" do
      refute Frames.animated?(Image.open!(@animated))
      refute Frames.animated?(Image.new!(10, 10))
    end
  end

  describe "frame_height/1" do
    test "is the height of one frame" do
      assert Frames.frame_height(animation()) == 400
      assert Frames.frame_height(Image.new!(10, 30)) == 30
    end
  end

  describe "select/2" do
    test "counts from 1, and back from the last frame at 0" do
      image = animation()

      for {number, index} <- [{1, 0}, {2, 1}, {12, 11}, {0, 11}, {-1, 10}, {-11, 0}] do
        assert {:ok, frame} = Frames.select(image, number)
        assert Image.shape(frame) == {400, 400, 4}

        {:ok, expected} = Image.crop(Image.open!(@animated, page: index), 0, 0, 400, 400)
        assert {:ok, +0.0, _difference} = Image.compare(frame, expected), "frame #{number}"
      end
    end

    test "keeps the animation for a number past either end" do
      image = animation()

      for number <- [13, 200, -12, -200] do
        assert {:ok, ^image} = Frames.select(image, number)
      end
    end

    test "a still image has only frame 1" do
      image = Image.new!(10, 10)
      assert {:ok, ^image} = Frames.select(image, 1)

      for number <- [0, 2, -1] do
        assert {:error, %Error{tag: :invalid_option}} = Frames.select(image, number)
      end
    end
  end

  describe "animates?/1" do
    test "is true for GIF and WebP only" do
      assert Frames.animates?(:gif)
      assert Frames.animates?(:webp)

      for type <- [:avif, :png, :jpeg, :json] do
        refute Frames.animates?(type)
      end
    end
  end
end
