defmodule Image.Plug.SourceResolver.CompositeTest do
  use ExUnit.Case, async: true

  alias Image.Plug.{Error, Source}
  alias Image.Plug.SourceResolver.Composite

  @fixtures Path.expand("../../../fixtures/images", __DIR__)

  defmodule StubHosted do
    @behaviour Image.Plug.SourceResolver

    @impl true
    def load(%Source{kind: :hosted, ref: ref}, options) do
      send(self(), {:hosted_called, ref, options})

      {:error,
       Image.Plug.Error.new(:source_not_found, "stub", details: %{ref: ref, options: options})}
    end
  end

  test "dispatches :path sources to SourceResolver.File" do
    {:ok, source} = Source.path("/sample.jpg")

    assert {:ok, _image, %{content_type: "image/jpeg"}} =
             Composite.load(source, file: [root: @fixtures])
  end

  test "passes :pages and :shrink on to the resolver of the kind" do
    source = Source.hosted("acct", "img")
    shrink = fn _header -> 4 end
    Composite.load(source, hosted: {StubHosted, table: :foo}, pages: 1, shrink: shrink)

    assert_received {:hosted_called, {"acct", "img"}, options}
    assert options[:pages] == 1
    assert options[:shrink] == shrink
  end

  test "dispatches :hosted sources to the configured module" do
    source = Source.hosted("acct", "img")

    assert {:error, %Error{tag: :source_not_found, details: details}} =
             Composite.load(source, hosted: {StubHosted, table: :foo})

    assert details.options == [table: :foo]
    assert_received {:hosted_called, {"acct", "img"}, [table: :foo]}
  end

  test "rejects :url with no :http config" do
    {:ok, source} = Source.url("https://example.com/a.jpg")

    assert {:error, %Error{tag: :invalid_option, details: %{kind: :url}}} =
             Composite.load(source, file: [root: @fixtures])
  end

  test "sends :hosted sources to the :file resolver when no :hosted resolver is given" do
    source = Source.hosted("acct", "sample.jpg")

    assert {:ok, _image, _meta} = Composite.load(source, file: [root: @fixtures])
  end

  describe "etag_seed/2" do
    test "dispatches :path sources to SourceResolver.File" do
      {:ok, source} = Source.path("/sample.jpg")

      assert Composite.etag_seed(source, file: [root: @fixtures]) ==
               Image.Plug.SourceResolver.File.etag_seed(source, root: @fixtures)
    end

    test "dispatches :url sources to SourceResolver.HTTP" do
      {:ok, source} = Source.url("https://example.com/a.jpg")

      assert Composite.etag_seed(source, http: [allowed_hosts: :any]) ==
               {:ok, :crypto.hash(:sha256, "https://example.com/a.jpg")}
    end

    test "loads through a :hosted module that has no etag_seed/2" do
      source = Source.hosted("acct", "img")

      assert {:error, %Error{tag: :source_not_found}} =
               Composite.etag_seed(source, hosted: {StubHosted, table: :foo})

      assert_received {:hosted_called, {"acct", "img"}, [table: :foo]}
    end

    test "rejects a kind with no config" do
      {:ok, source} = Source.url("https://example.com/a.jpg")

      assert {:error, %Error{tag: :invalid_option, details: %{kind: :url}}} =
               Composite.etag_seed(source, file: [root: @fixtures])
    end
  end

  test "rejects :hosted with neither a :hosted nor a :file config" do
    source = Source.hosted("acct", "img")

    assert {:error, %Error{tag: :invalid_option, details: %{kind: :hosted}}} =
             Composite.load(source, http: [allowed_hosts: :any])
  end
end
