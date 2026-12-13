defmodule Image.Plug.Pipeline.ColorProfile do
  @moduledoc """
  Decides what becomes of a source with an ICC colour profile of its own.

  A photo from a recent phone is usually in Display P3 and one from a camera
  may be in Adobe RGB. The CDNs differ in how they serve one, and
  `:color_profile` of `Image.Plug.Pipeline.Operations.Format` says which way a
  pipeline takes:

  * **`:srgb`** — the image is converted to sRGB, so the response needs no
    profile, and has none unless `:metadata` is `:keep`. This is the default.
    An overlay is converted too, before its own operations and background.

  * **`:keep`** — an RGB image stays in its own colours. `Image` writes its
    profile with it whatever the metadata setting is, as the image would be
    shown in the wrong colours without it. A colour in a URL is written as it
    is, in the values of the image.

  An image in CMYK, or in grey with a profile of its own, is converted in
  either case. See `Image.ICCProfile` for the profiles themselves.

  """

  alias Image.ICCProfile
  alias Vix.Vips.Operation

  @doc """
  Brings an image to the colours that a pipeline works in.

  ### Arguments

  * `image` is a `t:Vix.Vips.Image.t/0`.

  * `mode` is `:srgb` to convert every image to sRGB, or `:keep` to leave an
    RGB image in the colours of its profile.

  ### Returns

  * `{:ok, image}`. The image is in sRGB, unless its profile was kept, or

  * `{:error, reason}`.

  ### Example

      iex> image = Image.new!(1, 1, color: [200, 50, 20])
      iex> {:ok, wide} = Image.to_colorspace(image, :p3, [])
      iex> {:ok, prepared} = Image.Plug.Pipeline.ColorProfile.prepare(wide, :srgb)
      iex> {Image.ICCProfile.required?(wide), Image.ICCProfile.required?(prepared)}
      {true, false}

  """
  @spec prepare(Vix.Vips.Image.t(), :srgb | :keep) ::
          {:ok, Vix.Vips.Image.t()} | {:error, Image.error()}
  def prepare(%Vix.Vips.Image{} = image, mode) when mode in [:srgb, :keep] do
    colorspace = Image.colorspace(image)

    cond do
      colorspace == :cmyk ->
        Image.to_colorspace(image, :srgb)

      # To remove a profile that says nothing would decode the whole image.
      not ICCProfile.required?(image) ->
        {:ok, image}

      mode == :keep and colorspace not in [:bw, :grey16] ->
        {:ok, image}

      true ->
        Image.to_colorspace(image, colorspace)
    end
  end

  @doc """
  Takes the values of an image as sRGB, whatever its profile is.

  No pixel changes. An image without a profile is in sRGB already.

  ### Arguments

  * `image` is a `t:Vix.Vips.Image.t/0`.

  ### Returns

  * `{:ok, image}`, with the sRGB profile in place of one the colours depend
    on, or

  * `{:error, reason}`.

  ### Example

      iex> image = Image.new!(1, 1, color: [200, 50, 20])
      iex> {:ok, wide} = Image.to_colorspace(image, :p3, [])
      iex> {:ok, assumed} = Image.Plug.Pipeline.ColorProfile.assume_srgb(wide)
      iex> {Image.get_pixel!(assumed, 0, 0) == Image.get_pixel!(wide, 0, 0),
      ...>  Image.ICCProfile.required?(assumed)}
      {true, false}

  """
  @spec assume_srgb(Vix.Vips.Image.t()) :: {:ok, Vix.Vips.Image.t()} | {:error, term()}
  def assume_srgb(%Vix.Vips.Image{} = image) do
    if ICCProfile.required?(image) do
      with {:ok, profile} <- Operation.profile_load("srgb") do
        ICCProfile.put(image, profile)
      end
    else
      {:ok, image}
    end
  end
end
