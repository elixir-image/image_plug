defmodule Image.Plug.Pipeline.Operations.Orientation do
  @moduledoc """
  EXIF orientation override. The interpreter turns every image
  upright from its EXIF orientation before running any operation; this operation
  replaces the orientation it uses. `:value` is an integer in `1..8`
  per the EXIF orientation enumeration, and `1` keeps the pixels as
  they are stored. Maps to imgix's `orient=N` (or `or=N`) and to
  Cloudinary's `a_ignore` (`1`).

  """

  @type t :: %__MODULE__{value: 1..8}
  defstruct value: 1
end
