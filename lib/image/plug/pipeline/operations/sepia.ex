defmodule Image.Plug.Pipeline.Operations.Sepia do
  @moduledoc """
  Sepia tone operation.

  * `:strength` is how much of the tone there is. `0.0` is the image as it
    is and `1.0` the full tone, except for the method `:threshold`.

  * `:method` is how it is made. `:matrix` is `Image.sepia/2`, for a
    strength of `0.0` to `1.0`. The others are those of a CDN:
    `:display_p3` is imgix's `sepia`, whose strength may be over `1.0` (see
    `Image.Plug.Pipeline.DisplayP3Adjust`), and `:threshold` is Cloudinary's
    `e_sepia` (see `Image.Plug.Pipeline.SepiaTone`). Its strength is not a
    blend: it is brown only near `0.8`, and no strength leaves the image as
    it is.

  """

  @type t :: %__MODULE__{
          strength: number(),
          method: :matrix | :display_p3 | :threshold
        }

  defstruct strength: 1.0,
            method: :matrix
end
