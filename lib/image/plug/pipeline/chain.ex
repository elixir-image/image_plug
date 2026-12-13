defmodule Image.Plug.Pipeline.Chain do
  @moduledoc """
  Keeps the chain of libvips operations behind an image short.

  libvips computes nothing until the pixels are read: an image is the last
  operation of a chain that holds every operation before it. libvips
  computes and frees the chain by recursion, one operation calling the one
  before it, on threads whose stacks are small. A chain that is too long
  overflows the stack, which ends the whole Erlang VM, and nothing can
  rescue that. Ten resizes of an image with an alpha band are enough.

  The operations of a pipeline are as many as its URL asks for, so `reduce/4`
  applies them within a budget. Each has a cost, the share of the longest
  chain that it adds. When the next one would take the chain over the
  budget, the image is first computed into memory, which starts a new
  chain. A pipeline of a few operations stays within the budget, and is computed
  only as it is encoded. So does one with a few more on an image that is too
  large to hold in memory: its chain may grow further before it is refused.

  """

  alias Image.Plug.{Error, Pipeline}
  alias Image.Plug.Pipeline.Operations
  alias Vix.Vips.Image, as: Vimage

  # The share of the longest chain that the operations of one chain may add up to.
  # The rest is for what opens and encodes the image, and for threads with
  # smaller stacks than those the costs were measured on.
  @budget 0.5

  # How far the chain of an image over `:max_pixels` may grow, which is not
  # computed into memory.
  @limit 0.8

  # The cost of an operation is one over the number of times it can be applied to
  # its own result before the VM ends, rounded up. It was measured on macOS
  # and, for the costly ones, on Linux, with OTP 29 and the default stack of
  # a dirty scheduler, 320 KB. The cost of some depends on more than the operation:
  # see `cost/2`.
  @costs %{
    Operations.Background => 0.03,
    Operations.Border => 0.15,
    Operations.Colorspace => 0.06,
    Operations.Crop => 0.03,
    Operations.Draw => 0.07,
    Operations.DropShadow => 0.06,
    Operations.Equalize => 0.08,
    Operations.Fade => 0.08,
    Operations.Flip => 0.03,
    Operations.IccTransform => 0.03,
    Operations.Opacity => 0.06,
    Operations.Pixelate => 0.13,
    Operations.PixelateFaces => 0.06,
    Operations.Posterize => 0.06,
    Operations.Cartoonify => 0.04,
    Operations.ReplaceColor => 0.13,
    Operations.Resize => 0.13,
    Operations.Rotate => 0.13,
    Operations.Rounded => 0.06,
    Operations.Segment => 0.0,
    Operations.Sepia => 0.06,
    Operations.Stage => 0.0,
    Operations.Tint => 0.06,
    Operations.Trim => 0.03,
    Operations.Vignette => 0.06
  }

  # An operation that is in neither list.
  @unmeasured 0.5

  @doc """
  Applies operations to an image one after the other, and computes the image into
  memory wherever the chain would otherwise grow over the budget.

  ### Arguments

  * `operations` is a list of operation structs, such as
    `Image.Plug.Pipeline.Operations.Resize`.

  * `image` is a `t:Vix.Vips.Image.t/0`.

  * `fun` takes an operation and the image so far, and returns `{:ok, image}` or
    `{:error, reason}`.

  * `options` is a keyword list.

  ### Options

  * `:max_pixels` is the largest image, in pixels, that is computed into
    memory. The default is no limit.

  ### Returns

  * `{:ok, image}`, or

  * `{:error, reason}` from the first operation that fails, or

  * `{:error, %Image.Plug.Error{tag: :output_too_large}}` when an image
    over `:max_pixels` has a chain that cannot go on without it.

  ### Example

      iex> alias Image.Plug.Pipeline.{Chain, Operations}
      iex> flips = List.duplicate(%Operations.Flip{direction: :horizontal}, 101)
      iex> image = Image.new!(10, 10, color: :red)
      iex> {:ok, flipped} =
      ...>   Chain.reduce(flips, image, fn _flip, image -> Image.flip(image, :horizontal) end)
      iex> Image.shape(flipped)
      {10, 10, 3}

  """
  @spec reduce(
          [Pipeline.operation()],
          Vimage.t(),
          (Pipeline.operation(), Vimage.t() -> {:ok, Vimage.t()} | {:error, term()}),
          keyword()
        ) :: {:ok, Vimage.t()} | {:error, term()}
  def reduce(operations, %Vimage{} = image, fun, options \\ []) when is_function(fun, 2) do
    reduce(operations, image, nil, &with_acc(fun, &1, &2, &3), options)
  end

  @doc """
  Applies each operation to the image in turn, as `reduce/4` does, and
  threads an accumulator through them.

  ### Arguments

  * `operations` is a list of pipeline operations.

  * `image` is a `t:Vix.Vips.Image.t/0`.

  * `acc` is the accumulator the first operation is given.

  * `fun` takes an operation, the image so far and the accumulator, and
    returns `{:ok, image, acc}` or `{:error, reason}`.

  * `options` is a keyword list, as for `reduce/4`.

  ### Options

  * `:max_pixels` is the largest image, in pixels, that is computed into
    memory. The default is no limit.

  ### Returns

  * `{:ok, image}`, or

  * `{:error, reason}`, as for `reduce/4`.

  ### Example

      iex> alias Image.Plug.Pipeline.{Chain, Operations}
      iex> flips = List.duplicate(%Operations.Flip{direction: :horizontal}, 3)
      iex> image = Image.new!(10, 10, color: :red)
      iex> {:ok, flipped} =
      ...>   Chain.reduce(flips, image, 0, fn _flip, image, count ->
      ...>     {:ok, Image.flip!(image, :horizontal), count + 1}
      ...>   end, [])
      iex> Image.shape(flipped)
      {10, 10, 3}

  """
  @spec reduce(
          [Pipeline.operation()],
          Vimage.t(),
          acc,
          (Pipeline.operation(), Vimage.t(), acc -> {:ok, Vimage.t(), acc} | {:error, term()}),
          keyword()
        ) :: {:ok, Vimage.t()} | {:error, term()}
        when acc: term()
  def reduce(operations, %Vimage{} = image, acc, fun, options) when is_function(fun, 3) do
    chain(operations, image, acc, 0.0, fun, options)
  end

  defp with_acc(fun, operation, image, acc) do
    case fun.(operation, image) do
      {:ok, result} -> {:ok, result, acc}
      {:error, _reason} = error -> error
    end
  end

  defp chain([], image, _acc, _length, _fun, _options) do
    {:ok, image}
  end

  defp chain([operation | rest], image, acc, length, fun, options) do
    cost = cost(operation, image)

    with {:ok, image, length} <- make_room(image, length, cost, options),
         {:ok, result, acc} <- fun.(operation, image, acc) do
      chain(rest, result, acc, length + cost, fun, options)
    end
  end

  # An operation that costs more than the budget gets a chain of its own.
  defp make_room(image, length, cost, options) when length > 0 and length + cost > @budget do
    if length + cost <= @limit and too_large?(image, options) do
      {:ok, image, length}
    else
      start_again(image, options)
    end
  end

  defp make_room(image, length, _cost, _options) do
    {:ok, image, length}
  end

  defp start_again(image, options) do
    with {:ok, computed} <- restart(image, options) do
      # The pixels computed before these are held until they are collected,
      # and a process that does little else may never collect them.
      :erlang.garbage_collect()
      {:ok, computed, 0.0}
    end
  end

  # The colour of an image with an alpha band is weighted by it, which makes
  # an average of its pixels, as in a blur, a much longer chain.
  defp cost(%Operations.Sharpen{method: :unsharp_mask}, image) do
    alpha_cost(image, 0.25, 0.13)
  end

  defp cost(%Operations.Sharpen{}, image) do
    alpha_cost(image, 0.5, 0.13)
  end

  defp cost(%Operations.Enhance{}, image) do
    alpha_cost(image, 0.7, 0.34)
  end

  defp cost(%Operations.Blur{}, image) do
    alpha_cost(image, 0.2, 0.1)
  end

  defp cost(%Operations.Adjust{method: :encoded, saturation: saturation}, _image)
       when saturation > 1 do
    0.5
  end

  defp cost(%Operations.Adjust{method: method}, _image) when method in [:encoded, :hsl, :luma] do
    0.17
  end

  # imgix's tones are one operation, and each of them adds a pass through its light.
  defp cost(%Operations.Adjust{method: :display_p3} = adjust, _image) do
    strengths = [adjust.brightness, adjust.contrast, adjust.gamma, adjust.saturation]
    parts = [Enum.any?(strengths, &(&1 != 1.0)), adjust.tint, adjust.sepia]

    if Enum.count(parts, & &1) > 1 do
      0.5
    else
      0.25
    end
  end

  defp cost(%module{method: :display_p3}, _image)
       when module in [Operations.Sepia, Operations.Tint] do
    0.25
  end

  defp cost(%Operations.Sepia{method: :threshold}, _image) do
    0.08
  end

  defp cost(%Operations.Adjust{}, _image) do
    0.25
  end

  defp cost(%Operations.ReplaceColor{method: :shift}, _image) do
    0.25
  end

  defp cost(%module{}, _image) do
    Map.get(@costs, module, @unmeasured)
  end

  defp alpha_cost(image, with_alpha, opaque) do
    if Image.has_alpha?(image) do
      with_alpha
    else
      opaque
    end
  end

  @doc """
  Computes an image into memory, which leaves it with no chain behind it.

  ### Arguments

  * `image` is a `t:Vix.Vips.Image.t/0`.

  * `options` is a keyword list.

  ### Options

  * `:max_pixels` is the largest image, in pixels, that is computed into
    memory. The default is no limit.

  ### Returns

  * `{:ok, image}` with the same pixels and metadata, or

  * `{:error, %Image.Plug.Error{}}` when the image is over `:max_pixels`
    (`:output_too_large`) or cannot be computed (`:pipeline_failed`).

  ### Example

      iex> image = Image.new!(10, 10, color: :red)
      iex> {:ok, computed} = Image.Plug.Pipeline.Chain.restart(image)
      iex> Image.shape(computed)
      {10, 10, 3}

  """
  @spec restart(Vimage.t(), keyword()) :: {:ok, Vimage.t()} | {:error, Error.t()}
  def restart(%Vimage{} = image, options \\ []) do
    if too_large?(image, options) do
      {:error, too_large(image, Keyword.get(options, :max_pixels))}
    else
      compute(image)
    end
  end

  defp too_large?(image, options) do
    max_pixels = Keyword.get(options, :max_pixels)
    is_integer(max_pixels) and Image.width(image) * Image.height(image) > max_pixels
  end

  defp compute(image) do
    case Vimage.copy_memory(image) do
      {:ok, _computed} = success ->
        success

      {:error, reason} ->
        {:error,
         Error.new(:pipeline_failed, "the image could not be computed",
           details: %{reason: inspect(reason)}
         )}
    end
  end

  defp too_large(image, max_pixels) do
    width = Image.width(image)
    height = Image.height(image)

    Error.new(
      :output_too_large,
      "the transformation has too many steps for an image of #{width}x#{height} pixels, " <>
        "which is over the limit of #{max_pixels} pixels",
      details: %{width: width, height: height, max_pixels: max_pixels}
    )
  end
end
