defmodule Image.Plug.SourceResolverTest do
  use ExUnit.Case, async: true

  alias Image.Plug.{Error, Source, SourceResolver}

  doctest Image.Plug.SourceResolver

  @fixtures Path.expand("../../fixtures/images", __DIR__)

  # Implements only load/2, and reports each call.
  defmodule LoadOnly do
    @behaviour Image.Plug.SourceResolver

    @impl true
    def load(source, options) do
      send(self(), :loaded)
      Image.Plug.SourceResolver.File.load(source, options)
    end
  end

  # Implements both, and reports which one ran.
  defmodule WithSeed do
    @behaviour Image.Plug.SourceResolver

    @impl true
    def load(_source, _options) do
      send(self(), :loaded)
      {:error, Image.Plug.Error.new(:source_not_found, "not loaded")}
    end

    @impl true
    def etag_seed(_source, _options) do
      {:ok, "seed"}
    end
  end

  describe "etag_seed/3" do
    test "calls etag_seed/2 when the resolver implements it, without loading" do
      {:ok, source} = Source.path("/sample.jpg")

      assert SourceResolver.etag_seed(WithSeed, source, []) == {:ok, "seed"}
      refute_received :loaded
    end

    test "takes the seed from load/2 when the resolver has no etag_seed/2" do
      {:ok, source} = Source.path("/sample.jpg")
      {:ok, _image, meta} = SourceResolver.File.load(source, root: @fixtures)

      assert SourceResolver.etag_seed(LoadOnly, source, root: @fixtures) ==
               {:ok, meta.etag_seed}

      assert_received :loaded
    end

    test "returns load/2's error when the resolver has no etag_seed/2" do
      {:ok, source} = Source.path("/nope.jpg")

      assert {:error, %Error{tag: :source_not_found}} =
               SourceResolver.etag_seed(LoadOnly, source, root: @fixtures)
    end
  end
end
