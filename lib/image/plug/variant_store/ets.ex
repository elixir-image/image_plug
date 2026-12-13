defmodule Image.Plug.VariantStore.ETS do
  @moduledoc """
  In-memory ETS-backed implementation of `Image.Plug.VariantStore`.

  A singleton owner process holds a `:protected` ETS table. Reads
  go straight to ETS; writes go through the owner process to
  serialise inserts and to populate the `:inserted_at` /
  `:updated_at` timestamps.

  ### Configuration

  Started by the `:image_plug` application with a default table
  name of `:image_plug_variants`. Variants are seeded from the
  application environment:

      # config/config.exs
      config :image_plug,
        variants: [
          {"thumbnail", "width=200,height=200,fit=cover,format=webp"},
          {"hero",      "width=1600,format=auto,quality=82"}
        ]

  Each entry value can be:

  * a Cloudflare-style options string (parsed by
    `Image.Plug.Provider.Cloudflare.Options`), or

  * a `{provider, options_string, variant_options}` triple, or

  * a pre-built `Image.Plug.Pipeline`, or

  * a complete `Image.Plug.Variant` struct.

  Variants can be kept across restarts with a persistence backend,
  configured the same way:

      # config/runtime.exs
      config :image_plug, :variant_persistence,
        {Image.Plug.VariantStore.Persistence.File,
         path: "/var/lib/image_plug/variants.json"}

  The implicit `"public"` variant is always seeded and represents
  Cloudflare's default "no transforms" behaviour. It can be overridden
  by adding an explicit `"public"` entry to the seeds. When the plug
  requires signed URLs, it needs a signature as any variant does.

  ### Per-call options

  `get/2` and `list/1` read the table named by a `:table` keyword, and
  `put/2` and `delete/2` write through the owner process named by a
  `:server` keyword, so tests and hosts can run several isolated
  stores.

  ### Supervision

  The table's owner process is started by the `:image_plug`
  application. A host that sets the dependency to `runtime: false`
  starts it in its own supervision tree with `child_spec/1`:

      children = [
        {Image.Plug.VariantStore.ETS,
         persistence:
           {Image.Plug.VariantStore.Persistence.File,
            path: "/var/lib/image_plug/variants.json"}},
        {Image.Plug.Renderer, max_concurrency: 8},
        MyAppWeb.Endpoint
      ]

  """

  @behaviour Image.Plug.VariantStore

  alias Image.Plug.{Variant, VariantStore}

  @doc """
  Returns a child specification for the process that owns a variant
  table, so a host can start it in its own supervision tree.

  ### Arguments

  * `options` is a keyword list.

  ### Options

  * `:name` — the owner process's name. Defaults to the name the
    callbacks use when no `:server` option is given.

  * `:table` — the ETS table name. Defaults to `:image_plug_variants`.

  * `:seed` — the variants to load at start, in the shape described
    above. Defaults to `config :image_plug, :variants`.

  * `:persistence` — `{module, options}` for an
    `Image.Plug.VariantStore.Persistence` backend that loads the
    variants at start and saves each change. Defaults to
    `config :image_plug, :variant_persistence`, or none.

  ### Returns

  * A `t:Supervisor.child_spec/0`.

  ### Example

      iex> spec = Image.Plug.VariantStore.ETS.child_spec(name: :my_variants, table: :my_variants)
      iex> spec.id
      :my_variants

  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(options \\ []) do
    options
    |> Keyword.put_new_lazy(:seed, fn -> Application.get_env(:image_plug, :variants, []) end)
    |> Keyword.put_new_lazy(:persistence, fn ->
      Application.get_env(:image_plug, :variant_persistence)
    end)
    |> Image.Plug.VariantStore.ETS.Server.child_spec()
  end

  @impl VariantStore
  def get(name, options \\ []) when is_binary(name) do
    table = Keyword.get(options, :table, default_table())

    case :ets.lookup(table, name) do
      [{^name, %Variant{} = variant}] -> {:ok, variant}
      [] -> {:error, :not_found}
    end
  end

  @impl VariantStore
  def put(%Variant{} = variant, options \\ []) do
    server = Keyword.get(options, :server, default_server())
    GenServer.call(server, {:put, variant})
  end

  @impl VariantStore
  def delete(name, options \\ []) when is_binary(name) do
    server = Keyword.get(options, :server, default_server())
    GenServer.call(server, {:delete, name})
  end

  @impl VariantStore
  def list(options \\ []) do
    table = Keyword.get(options, :table, default_table())

    variants =
      table
      |> :ets.tab2list()
      |> Enum.map(fn {_name, variant} -> variant end)
      |> Enum.sort_by(& &1.name)

    {:ok, variants}
  end

  @doc false
  def default_table do
    Image.Plug.VariantStore.ETS.Server.default_table()
  end

  @doc false
  def default_server do
    Image.Plug.VariantStore.ETS.Server
  end
end
