defmodule Image.Plug.Capabilities do
  @moduledoc """
  Probes the local libvips build for optional encoder capabilities.

  `probe/0` runs every probe once, when `Image.Plug.Renderer` starts
  (whether the `:image_plug` application or the host starts it), and
  stores the results in `:persistent_term` so per-request reads are
  free. Nothing is written after that.

  Until a renderer has started, the accessors run their probe on each
  call and store nothing, so code that calls them without the
  application (a test, a script) still gets a correct answer.

  Currently probes AVIF, JPEG XL, JP2, TIFF and GIF write support. Adding a probe
  for another capability is one new entry in `@probes` and one new
  accessor.

  """

  require Logger

  @probe_key {__MODULE__, :capabilities}

  # Each capability and the file suffix whose encoder it probes.
  @probes [
    avif_write?: ".avif",
    jxl_write?: ".jxl",
    tiff_write?: ".tif",
    jp2_write?: ".jp2",
    gif_write?: ".gif"
  ]

  @doc """
  Performs every capability probe and stores the results.

  Called from `Image.Plug.Renderer` when it starts. Writes only when
  nothing is stored yet, so calling `probe/0` again (or restarting a
  renderer) neither probes nor writes.

  ### Returns

  * `:ok`.

  ### Example

      iex> Image.Plug.Capabilities.probe()
      :ok

  """
  @spec probe() :: :ok
  def probe do
    if is_nil(:persistent_term.get(@probe_key, nil)) do
      capabilities = detect()
      :persistent_term.put(@probe_key, capabilities)
      warn_unless_avif(capabilities)
    end

    :ok
  end

  @doc """
  Returns whether the local libvips can encode AVIF.

  ### Returns

  * `true` if libvips can write AVIF.

  * `false` otherwise.

  ### Example

      iex> is_boolean(Image.Plug.Capabilities.avif_write?())
      true

  """
  @spec avif_write?() :: boolean()
  def avif_write? do
    capability(:avif_write?)
  end

  @doc """
  Returns whether the local libvips can encode JPEG XL.

  Available only when libvips was built with `libjxl`, which the
  libvips that `vix` ships precompiled is not. A request for JPEG XL is
  served as WebP when it cannot.

  ### Returns

  * `true` if libvips can write JPEG XL.

  * `false` otherwise.

  ### Example

      iex> is_boolean(Image.Plug.Capabilities.jxl_write?())
      true

  """
  @spec jxl_write?() :: boolean()
  def jxl_write? do
    capability(:jxl_write?)
  end

  @doc """
  Returns whether the local libvips can encode TIFF.

  Required by IIIF Image API 3.0 Compliance Level 2 deployments
  that promise TIFF support.

  ### Returns

  * `true` if libvips can write TIFF.

  * `false` otherwise.

  ### Example

      iex> is_boolean(Image.Plug.Capabilities.tiff_write?())
      true

  """
  @spec tiff_write?() :: boolean()
  def tiff_write? do
    capability(:tiff_write?)
  end

  @doc """
  Returns whether the local libvips can encode JPEG 2000 (JP2).

  Required by IIIF Image API 3.0 Compliance Level 2 deployments
  that promise JP2 support. Available only when libvips was built
  with `libopenjp2`.

  ### Returns

  * `true` if libvips can write JP2.

  * `false` otherwise.

  ### Example

      iex> is_boolean(Image.Plug.Capabilities.jp2_write?())
      true

  """
  @spec jp2_write?() :: boolean()
  def jp2_write? do
    capability(:jp2_write?)
  end

  @doc """
  Returns whether the local libvips can encode GIF.

  A GIF source whose own format is kept is encoded as PNG when it
  cannot. Available when libvips was built with `cgif`.

  ### Returns

  * `true` if libvips can write GIF.

  * `false` otherwise.

  ### Example

      iex> is_boolean(Image.Plug.Capabilities.gif_write?())
      true

  """
  @spec gif_write?() :: boolean()
  def gif_write? do
    capability(:gif_write?)
  end

  @doc false
  # Runs every probe and returns the results, storing nothing.
  @spec detect() :: %{atom() => boolean()}
  def detect do
    Map.new(@probes, fn {capability, suffix} ->
      {capability, probe_format_write(suffix)}
    end)
  end

  defp capability(capability) do
    case :persistent_term.get(@probe_key, nil) do
      %{^capability => result} -> result
      nil -> probe_format_write(Keyword.fetch!(@probes, capability))
    end
  end

  defp warn_unless_avif(%{avif_write?: true}) do
    :ok
  end

  defp warn_unless_avif(%{avif_write?: false}) do
    Logger.warning(
      "image_plug: libvips lacks AVIF write support — `format=avif` " <>
        "requests will be served as WebP and tagged with " <>
        "`x-image-plug-format-fallback: avif->webp`."
    )
  end

  defp probe_format_write(suffix) do
    case Image.new(1, 1, color: [0, 0, 0]) do
      {:ok, image} ->
        # No other option: an encoder without it, as GIF has no quality,
        # would fail for that and not for want of the encoder.
        case Image.write(image, :memory, suffix: suffix) do
          {:ok, _bytes} -> true
          {:error, _reason} -> false
        end

      {:error, _reason} ->
        false
    end
  rescue
    # `Image.write/3` can raise (e.g. via `stream!/2`) for some
    # invalid suffix configurations on builds without the encoder.
    _ -> false
  end
end
