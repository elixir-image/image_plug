defmodule Image.Plug.FaceAwareTest do
  @moduledoc """
  Tests for the `Image.Plug.FaceAware` seam.

  These tests run regardless of whether `:image_vision` is
  installed — when absent, the module returns
  `{:error, :unavailable}` and the assertions verify that
  contract. End-to-end face-aware crop behaviour is tested
  in the `image_vision` test suite where
  `Image.FaceDetection` is loaded.
  """
  use ExUnit.Case, async: true

  alias Image.Plug.FaceAware

  @fixture Path.expand("../../fixtures/images/sample.jpg", __DIR__)

  describe "available?/0" do
    test "is a boolean" do
      assert FaceAware.available?() in [true, false]
    end

    test "matches Code.ensure_loaded?(Image.FaceDetection)" do
      assert FaceAware.available?() == Code.ensure_loaded?(Image.FaceDetection)
    end
  end

  describe "face_crop/2 — without :image_vision" do
    if Code.ensure_loaded?(Image.FaceDetection) do
      @describetag skip: "Image.FaceDetection is loaded"
    end

    test "returns {:error, :unavailable} when Image.FaceDetection isn't loaded" do
      {:ok, image} = Image.open(@fixture)
      assert {:error, :unavailable} = FaceAware.face_crop(image, 0.5)
    end
  end

  describe "pixelate_faces/2 — without :image_vision" do
    if Code.ensure_loaded?(Image.FaceDetection) do
      @describetag skip: "Image.FaceDetection is loaded"
    end

    test "returns {:error, :unavailable} when Image.FaceDetection isn't loaded" do
      {:ok, image} = Image.open(@fixture)
      assert {:error, :unavailable} = FaceAware.pixelate_faces(image, 0.05)
    end
  end

  describe "pixelate_regions/3" do
    # A detailed photograph, so that pixelation visibly changes pixels.
    @detailed_fixture Path.expand("../../fixtures/images/landscape.jpg", __DIR__)
    @alpha_fixture Path.expand("../../fixtures/images/alpha.png", __DIR__)

    test "keeps an opaque image opaque" do
      {:ok, image} = Image.open(@detailed_fixture, access: :random)

      assert {:ok, pixelated} =
               FaceAware.pixelate_regions(image, [%{box: {30, 20, 60, 40}}], 0.05)

      assert Image.shape(pixelated) == Image.shape(image)
      refute Image.has_alpha?(pixelated)
    end

    test "keeps an image's alpha band" do
      {:ok, image} = Image.open(@alpha_fixture, access: :random)

      assert {:ok, pixelated} =
               FaceAware.pixelate_regions(image, [%{box: {30, 20, 60, 40}}], 0.05)

      assert Image.shape(pixelated) == Image.shape(image)
    end

    test "changes only the pixels inside each box" do
      {:ok, image} = Image.open(@detailed_fixture, access: :random)
      {:ok, expected_region} = Image.crop(image, 30, 20, 60, 40)
      {:ok, expected_region} = Image.pixelate(expected_region, 0.05)

      {:ok, pixelated} = FaceAware.pixelate_regions(image, [%{box: {30, 20, 60, 40}}], 0.05)

      refute Image.get_pixel!(pixelated, 31, 21) == Image.get_pixel!(image, 31, 21)
      assert Image.get_pixel!(pixelated, 31, 21) == Image.get_pixel!(expected_region, 1, 1)
      assert Image.get_pixel!(pixelated, 5, 5) == Image.get_pixel!(image, 5, 5)
      assert Image.get_pixel!(pixelated, 200, 200) == Image.get_pixel!(image, 200, 200)
    end

    test "pixelates overlapping boxes from the original image" do
      {:ok, image} = Image.open(@detailed_fixture, access: :random)
      boxes = [%{box: {30, 20, 60, 40}}, %{box: {43, 27, 60, 40}}]
      {:ok, expected_region} = Image.crop(image, 43, 27, 60, 40)
      {:ok, expected_region} = Image.pixelate(expected_region, 0.05)

      {:ok, pixelated} = FaceAware.pixelate_regions(image, boxes, 0.05)
      {:ok, second_region} = Image.crop(pixelated, 43, 27, 60, 40)

      assert Vix.Vips.Image.write_to_binary(second_region) ==
               Vix.Vips.Image.write_to_binary(expected_region)
    end

    test "returns the image unchanged when there are no faces" do
      {:ok, image} = Image.open(@fixture)
      assert {:ok, ^image} = FaceAware.pixelate_regions(image, [], 0.05)
    end
  end
end
