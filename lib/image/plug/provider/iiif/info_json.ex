defmodule Image.Plug.Provider.IIIF.InfoJson do
  @moduledoc """
  Builds the IIIF Image API 3.0 [Image Information document](https://iiif.io/api/image/3.0/#5-image-information)
  (`info.json`) for a given source.

  The info document describes what the server can do with this
  particular image: its full pixel dimensions, the qualities and
  formats it can deliver, the spec features it supports, and the
  compliance level. Clients fetch info.json before issuing any
  image request to learn what URLs they're allowed to construct.

  This module is invoked by `Image.Plug` when an IIIF provider
  recognises an `info.json` request: the plug reads the source's
  dimensions and calls `build/3` instead of the pipeline interpreter.

  ### Compliance

  Targets [IIIF Image API 3.0 Compliance Level 2](https://iiif.io/api/image/3.0/compliance/).
  `extraFeatures`, `extraQualities` and `extraFormats` list only what
  goes beyond Level 2, as the spec defines them: `mirroring`,
  `profileLinkHeader`, `rotationArbitrary` and `sizeUpscaling`; the
  `color`, `gray` and `bitonal` qualities; and the formats of
  `formats/0` other than JPEG and PNG, which
  `Image.Plug.Provider.IIIF.Options` also accepts.

  """

  alias Image.Plug.Capabilities

  @context "http://iiif.io/api/image/3/context.json"
  @protocol "http://iiif.io/api/image"
  @profile "level2"
  @type_value "ImageService3"

  # The qualities beyond `default`. Level 2 requires `color` and `gray`;
  # `bitonal` is extra.
  @extra_qualities ["color", "gray", "bitonal"]

  # Level 2 requires JPEG and PNG. The other formats are listed under
  # `extraFormats` when the local libvips can write them.
  @level_2_formats ["jpg", "png"]

  # The features beyond those Level 2 requires (regions by pixels, by
  # percent and `square`, every size form but `^`, rotation by 90°,
  # `baseUriRedirect`, `cors` and `jsonldMediaType`), as named in
  # https://iiif.io/api/image/3.0/#57-extra-functionality.
  @extra_features [
    "mirroring",
    "profileLinkHeader",
    "rotationArbitrary",
    "sizeUpscaling"
  ]

  @doc """
  Builds an info.json map for the given source dimensions.

  ### Arguments

  * `id` is the image's base URI: the URL the info.json document is
    served from *without* the trailing `/info.json` segment and without
    a query string.

  * `dimensions` is `{width, height}` of the source image, in
    pixels.

  * `options` is a keyword list of options.

  ### Options

  * `:max_area` is the largest image, in pixels, the server will
    produce, given as `maxArea`. The IIIF Image API requires it, or a
    `maxWidth`, of a server that supports `sizeUpscaling`; `Image.Plug`
    passes its `:max_pixels`. When it is `nil`, the default, it is
    left out.

  ### Returns

  * A plain Elixir map ready to be serialised with `:json.encode/1`.

  ### Example

      iex> info = Image.Plug.Provider.IIIF.InfoJson.build(
      ...>   "https://iiif.example.org/iiif/3/cat.jpg",
      ...>   {1024, 768},
      ...>   max_area: 25_000_000
      ...> )
      iex> info["@context"]
      "http://iiif.io/api/image/3/context.json"
      iex> {info["width"], info["height"], info["maxArea"]}
      {1024, 768, 25000000}
      iex> info["protocol"]
      "http://iiif.io/api/image"

  """
  @spec build(String.t(), {pos_integer(), pos_integer()}, keyword()) :: map()
  def build(id, {width, height}, options \\ [])
      when is_binary(id) and width > 0 and height > 0 and is_list(options) do
    %{
      "@context" => @context,
      "id" => id,
      "type" => @type_value,
      "protocol" => @protocol,
      "profile" => @profile,
      "width" => width,
      "height" => height,
      "extraQualities" => @extra_qualities,
      "extraFormats" => formats() -- @level_2_formats,
      "extraFeatures" => @extra_features
    }
    |> put_max_area(Keyword.get(options, :max_area))
  end

  @doc """
  Returns the formats this server delivers, as their IIIF names.

  JPEG and PNG always, as Level 2 requires, then those of GIF, WebP,
  TIFF, JPEG 2000 and AVIF that `Image.Plug.Capabilities` finds the
  local libvips can write. A request for any other format is refused
  with a 400, as the IIIF Image API requires.

  ### Returns

  * A list of format names, such as `"jpg"`.

  ### Example

      iex> formats = Image.Plug.Provider.IIIF.InfoJson.formats()
      iex> Enum.take(formats, 2)
      ["jpg", "png"]

  """
  @spec formats() :: [String.t()]
  def formats do
    @level_2_formats
    |> maybe_append("gif", Capabilities.gif_write?())
    |> maybe_append("webp", true)
    |> maybe_append("tif", Capabilities.tiff_write?())
    |> maybe_append("jp2", Capabilities.jp2_write?())
    |> maybe_append("avif", Capabilities.avif_write?())
  end

  defp put_max_area(info, nil) do
    info
  end

  defp put_max_area(info, max_area) do
    Map.put(info, "maxArea", max_area)
  end

  defp maybe_append(list, value, true) do
    list ++ [value]
  end

  defp maybe_append(list, _value, false) do
    list
  end
end
