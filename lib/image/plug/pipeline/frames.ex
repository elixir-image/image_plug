defmodule Image.Plug.Pipeline.Frames do
  @moduledoc false

  # The frames of an animation opened with `pages: :all`: libvips stacks
  # them into one tall image whose `page-height` header is the height of a
  # frame. An image opened at its first frame keeps the `n-pages` of the
  # file, so `Image.pages/1` alone is no test of whether the frames are
  # there, and `Image.map_join_pages/2` runs its function once on an image
  # whose `n-pages` is 1, so `page-height` alone is no test either.

  alias Vix.Vips.Image, as: Vimage
  alias Vix.Vips.Operation

  # The output types libvips writes as an animation. AVIF is written as a
  # collection of still images, which a browser shows as its first frame.
  @animated_types [:gif, :webp]

  @doc false
  @spec animated?(Vimage.t()) :: boolean()
  def animated?(%Vimage{} = image) do
    frame_height(image) < Image.height(image)
  end

  @doc false
  @spec animates?(atom()) :: boolean()
  def animates?(type) do
    type in @animated_types
  end

  # The height of one frame: the whole height unless the image holds the
  # frames of an animation.
  @doc false
  @spec frame_height(Vimage.t()) :: pos_integer()
  def frame_height(%Vimage{} = image) do
    height = Image.height(image)

    case Vimage.header_value(image, "page-height") do
      {:ok, page_height} when is_integer(page_height) and page_height > 0 ->
        frame_height(height, page_height, Image.pages(image))

      _none ->
        height
    end
  end

  # The first frame of an animation, and any other image as it is.
  @doc false
  @spec first(Vimage.t()) :: {:ok, Vimage.t()} | {:error, Image.Plug.Error.t()}
  def first(%Vimage{} = image) do
    select(image, 1)
  end

  # The frame a Cloudinary `pg_` number names: `1` is the first, `0` the last
  # and `-1` the one before it. A number past either end keeps the
  # animation; a still image has only frame `1`.
  @doc false
  @spec select(Vimage.t(), integer()) :: {:ok, Vimage.t()} | {:error, Image.Plug.Error.t()}
  def select(%Vimage{} = image, number) when is_integer(number) do
    frame_height = frame_height(image)
    count = div(Image.height(image), frame_height)

    case frame_index(number, count) do
      {:ok, index} -> cut_frame(image, index, frame_height)
      :all -> {:ok, image}
      :none -> {:error, no_such_frame(number, count)}
    end
  end

  defp frame_index(number, count) when count == 1 do
    if number == 1 do
      :all
    else
      :none
    end
  end

  defp frame_index(number, count) when number in 1..count//1 do
    {:ok, number - 1}
  end

  defp frame_index(number, count) when number <= 0 and number > -count do
    {:ok, count - 1 + number}
  end

  defp frame_index(_number, _count) do
    :all
  end

  # Cut with `extract_area`, because `Image.crop/5` crops every frame.
  defp cut_frame(image, index, frame_height) do
    case Operation.extract_area(image, 0, index * frame_height, Image.width(image), frame_height) do
      {:ok, _frame} = success ->
        success

      {:error, reason} ->
        {:error,
         Image.Plug.Error.new(:internal, "could not cut out a frame", details: %{reason: reason})}
    end
  end

  defp no_such_frame(number, count) do
    Image.Plug.Error.new(
      :invalid_option,
      "the image has #{count} frame and frame #{number} was asked for",
      details: %{frame: number, frames: count}
    )
  end

  defp frame_height(height, page_height, pages)
       when pages > 1 and page_height < height and rem(height, page_height) == 0 do
    page_height
  end

  defp frame_height(height, _page_height, _pages) do
    height
  end
end
