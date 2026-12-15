defmodule Image.Plug.CapabilitiesTest do
  use ExUnit.Case, async: true
  doctest Image.Plug.Capabilities

  alias Image.Plug.Capabilities

  describe "probe/0" do
    test "stored every probe when the renderer started" do
      assert %{
               avif_write?: avif?,
               jxl_write?: jxl?,
               tiff_write?: tiff?,
               jp2_write?: jp2?,
               gif_write?: gif?
             } = :persistent_term.get({Capabilities, :capabilities})

      assert Enum.all?([avif?, jxl?, tiff?, jp2?, gif?], &is_boolean/1)
    end

    test "is idempotent and does not replace what is stored" do
      stored = :persistent_term.get({Capabilities, :capabilities})

      assert :ok = Capabilities.probe()
      assert :ok = Capabilities.probe()

      assert :persistent_term.get({Capabilities, :capabilities}) == stored
    end
  end

  describe "detect/0" do
    test "probes every capability" do
      assert %{avif_write?: _, jxl_write?: _, tiff_write?: _, jp2_write?: _, gif_write?: _} =
               Capabilities.detect()
    end
  end

  describe "the accessors" do
    test "return the stored results, which match a fresh probe" do
      detected = Capabilities.detect()

      assert Capabilities.avif_write?() == detected.avif_write?
      assert Capabilities.jxl_write?() == detected.jxl_write?
      assert Capabilities.tiff_write?() == detected.tiff_write?
      assert Capabilities.jp2_write?() == detected.jp2_write?
      assert Capabilities.gif_write?() == detected.gif_write?
    end

    test "JPEG XL write is what Image reports" do
      assert Capabilities.jxl_write?() == Image.encodes?(:jxl)
    end

    test "TIFF and GIF write are available on the test build" do
      assert Capabilities.tiff_write?()
      assert Capabilities.gif_write?()
    end
  end
end
