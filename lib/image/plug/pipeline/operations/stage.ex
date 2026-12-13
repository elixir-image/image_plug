defmodule Image.Plug.Pipeline.Operations.Stage do
  @moduledoc """
  The boundary between two stages of a chained transformation.

  A Cloudinary URL chains transformations with `/`
  (`c_crop,w_400,h_400/c_scale,w_200`): each stage is applied to the
  result of the one before it. A pipeline holds the stages in order,
  separated by `%Stage{}`. `Image.Plug.Pipeline.Normaliser` puts the
  operations of each stage in canonical order on their own and never moves an
  operation across a boundary, and the interpreter passes over a boundary
  without changing the image. A chain may have any number of stages: see
  `Image.Plug.Pipeline.Chain`.

  A pipeline with one stage has no boundary, so the pipelines of
  providers without chained transformations are unchanged by it.

  A provider may also apply the operations of one stage of its URL in
  groups, each to the result of the one before. The boundaries between
  those groups have `group?: true`. The image a stage starts from, which
  `Image.Plug.Pipeline.Operations.Background`'s `:opaque_fill` looks at,
  changes only at a boundary that is not a group's.

  """

  @type t :: %__MODULE__{group?: boolean()}

  defstruct group?: false
end
