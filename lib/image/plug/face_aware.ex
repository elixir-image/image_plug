defmodule Image.Plug.FaceAware do
  @moduledoc """
  Face-aware crop, zoom, and pixelation, gated on the optional
  [`:image_vision`](https://hex.pm/packages/image_vision)
  dependency.

  This is the single seam between `image_plug` and
  `Image.FaceDetection`. The interpreter calls
  `available?/0` to decide whether to do face-aware work or
  to use the `Resize`'s `:face_fallback` gravity, the one its
  CDN uses when it finds no face. `Image.FaceDetection` needs
  `:image_vision` (an optional dependency, `~> 0.6`) and
  `:ortex` in the consumer's deps. Without them, `available?/0`
  returns `false`, every other function returns
  `{:error, :unavailable}`, and the interpreter routes around it
  transparently.

  ## Used by

  * `Resize{gravity: :face, face_zoom: ...}` — pre-crops the
    image to the most prominent face plus padding before the
    regular thumbnail resize pass.

  * `PixelateFaces` — detects faces and pixelates only those
    regions, preserving the rest of the image.

  Maps to Cloudflare `face-zoom`, ImageKit `z-`, Cloudinary
  `gravity=face` / `e_pixelate_faces`, and imgix `crop=faces`.

  """

  alias Image.Plug.Pipeline.Operations.Pixelate
  alias Vix.Vips.Image, as: Vimage

  # `Image.FaceDetection` lives in the optional `:image_vision`
  # dependency, which compiles it only when `:ortex` is
  # configured, so it can be missing at build time. The calls
  # below are guarded at runtime by `Code.ensure_loaded?/1`;
  # tell the compiler to treat them as known.
  @compile {:no_warn_undefined, Image.FaceDetection}

  @doc """
  Returns `true` if `Image.FaceDetection` is loaded — i.e. if
  the consumer added `:image_vision` and `:ortex` to their deps.

  Cheap to call; checked on every Resize that asks for
  `gravity: :face`.

  ### Returns

  * `true` when `Image.FaceDetection` is loaded, or

  * `false` when it is not.

  ### Example

      iex> Image.Plug.FaceAware.available?() == Code.ensure_loaded?(Image.FaceDetection)
      true

  """
  @spec available?() :: boolean()
  def available? do
    Code.ensure_loaded?(Image.FaceDetection)
  end

  @doc """
  Crops the image to the largest detected face, expanded by
  padding derived from `face_zoom`.

  ### Arguments

  * `image` is any `t:Vix.Vips.Image.t/0`.

  * `face_zoom` is a float in `[0.0, 1.0]`:

    * `0.0` → loose crop with lots of context around the face
      (`padding = 1.0`).

    * `1.0` → tight crop hugging the face bounding box
      (`padding = 0.0`).

    * `0.6` (Cloudflare's default) → moderate zoom
      (`padding = 0.4`).

  ### Returns

  * `{:ok, cropped_image}` on success.

  * `{:error, :no_face}` if no face was detected at the
    default confidence threshold, or detection failed.

  * `{:error, :unavailable}` if `Image.FaceDetection` isn't
    loaded, or

  * `{:error, :invalid_face_zoom}` if `face_zoom` is not a number
    in `[0.0, 1.0]`.

  ### Example

      iex> image = Image.new!(10, 10)
      iex> Image.Plug.FaceAware.face_crop(image, 1.5)
      {:error, :invalid_face_zoom}

  """
  @spec face_crop(Vimage.t(), float()) ::
          {:ok, Vimage.t()} | {:error, :no_face | :unavailable | :invalid_face_zoom}
  def face_crop(%Vimage{} = image, face_zoom)
      when is_number(face_zoom) and face_zoom >= 0.0 and face_zoom <= 1.0 do
    if available?() do
      padding = max(1.0 - face_zoom, 0.0)

      case Image.FaceDetection.crop_largest(image, padding: padding) do
        {:ok, cropped} -> {:ok, cropped}
        {:error, _error} -> {:error, :no_face}
      end
    else
      {:error, :unavailable}
    end
  end

  def face_crop(_image, _face_zoom) do
    {:error, :invalid_face_zoom}
  end

  @doc """
  Returns the box of the largest detected face.

  Used to place a box cut out of the image, such as a Cloudinary
  `c_crop,g_face` region, on the face.

  ### Arguments

  * `image` is any `t:Vix.Vips.Image.t/0`.

  ### Returns

  * `{:ok, {x, y, width, height}}`, the box of the largest face in
    pixels, or

  * `{:error, :no_face}` if no face was detected, or detection
    failed, or

  * `{:error, :unavailable}` if `Image.FaceDetection` isn't loaded.

  ### Example

      iex> image = Image.new!(10, 10)
      iex> Image.Plug.FaceAware.largest_face(image) in [{:error, :no_face}, {:error, :unavailable}]
      true

  """
  @spec largest_face(Vimage.t()) ::
          {:ok, {non_neg_integer(), non_neg_integer(), pos_integer(), pos_integer()}}
          | {:error, :no_face | :unavailable}
  def largest_face(%Vimage{} = image) do
    if available?() do
      image
      |> Image.FaceDetection.boxes()
      |> largest_box()
    else
      {:error, :unavailable}
    end
  end

  defp largest_box({:ok, [_ | _] = boxes}) do
    {:ok, Enum.max_by(boxes, fn {_x, _y, width, height} -> width * height end)}
  end

  defp largest_box(_other) do
    {:error, :no_face}
  end

  @doc """
  Pixelates the regions of an image occupied by detected
  faces, leaving the rest of the image untouched.

  Used by Cloudinary's `e_pixelate_faces`.

  ### Arguments

  * `image` is any `t:Vix.Vips.Image.t/0`.

  * `scale` is a `t:Image.Plug.Pipeline.Operations.Pixelate.scale/0`: the
    scale factor of `Image.pixelate/2` (smaller = chunkier blocks), or
    `{:auto, ratio}` to size the blocks of each face from its own box.

  ### Returns

  * `{:ok, image_with_pixelated_faces}` on success — the
    returned image has the same dimensions and bands as the input.

  * `{:ok, image}` (unchanged) when no faces are detected —
    nothing to pixelate.

  * `{:error, :unavailable}` if `Image.FaceDetection` isn't
    loaded.

  * `{:error, %Image.Error{}}` if face detection fails.

  * `{:error, reason}` if `Image.crop/5`, `Image.pixelate/2`, or
    `Image.Draw.image/5` fails when reconstructing the result, or

  * `{:error, :invalid_scale}` if `scale`, or its `ratio`, is not a
    positive number.

  ### Example

      iex> image = Image.new!(10, 10)
      iex> Image.Plug.FaceAware.pixelate_faces(image, 0)
      {:error, :invalid_scale}

  """
  @spec pixelate_faces(Vimage.t(), Pixelate.scale()) ::
          {:ok, Vimage.t()} | {:error, :unavailable | :invalid_scale | term()}
  def pixelate_faces(%Vimage{} = image, {:auto, ratio} = scale)
      when is_number(ratio) and ratio > 0 do
    detect_and_pixelate(image, scale)
  end

  def pixelate_faces(%Vimage{} = image, scale)
      when is_number(scale) and scale > 0.0 do
    detect_and_pixelate(image, scale)
  end

  def pixelate_faces(_image, _scale) do
    {:error, :invalid_scale}
  end

  defp detect_and_pixelate(image, scale) do
    if available?() do
      with {:ok, faces} <- Image.FaceDetection.detect(image) do
        pixelate_regions(image, faces, scale)
      end
    else
      {:error, :unavailable}
    end
  end

  @doc false
  # Pixelates each face's box in place. Public so the tests can reach it:
  # face detection does not run in image_plug's own suite.
  @spec pixelate_regions(
          Vimage.t(),
          [%{box: {integer, integer, integer, integer}}],
          Pixelate.scale()
        ) ::
          {:ok, Vimage.t()} | {:error, term()}
  def pixelate_regions(image, [], _scale) do
    {:ok, image}
  end

  def pixelate_regions(image, faces, scale) do
    # Each region is cropped from the original image and drawn onto the
    # result, so overlapping faces don't compound the effect.
    Enum.reduce_while(faces, {:ok, image}, fn %{box: box}, {:ok, acc} ->
      case pixelate_region(image, acc, box, scale) do
        {:ok, _} = success -> {:cont, success}
        other -> {:halt, other}
      end
    end)
  end

  # `Image.Draw.image/5` replaces the region and keeps the target's
  # bands, where `Image.compose/3` would add an alpha band to an opaque
  # image. Its third and fourth arguments are x then y.
  defp pixelate_region(source, target, {x, y, width, height}, scale) do
    with {:ok, region} <- Image.crop(source, x, y, width, height),
         {:ok, pixelated} <-
           Image.pixelate(region, Pixelate.scale_for(scale, width, height)) do
      Image.Draw.image(target, pixelated, x, y)
    end
  end
end
