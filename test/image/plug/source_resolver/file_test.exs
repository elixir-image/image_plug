defmodule Image.Plug.SourceResolver.FileTest do
  use ExUnit.Case, async: true

  alias Image.Plug.{Error, Source, SourceFormat}
  alias Image.Plug.SourceResolver.File, as: FileResolver

  @fixtures Path.expand("../../../fixtures/images", __DIR__)

  describe "load/2" do
    test "opens an existing file under the configured root" do
      {:ok, source} = Source.path("/sample.jpg")

      assert {:ok, image, meta} = FileResolver.load(source, root: @fixtures)
      assert match?(%Vix.Vips.Image{}, image)
      assert meta.content_type == "image/jpeg"
      assert is_binary(meta.etag_seed) and byte_size(meta.etag_seed) > 0
      assert meta.byte_size > 0
      assert %DateTime{} = meta.last_modified
    end

    test "opens a JPEG shrunk by the factor :shrink gives" do
      {:ok, source} = Source.path("/landscape.jpg")
      shrink = fn header -> Image.width(header) / 100 end

      assert {:ok, image, _meta} = FileResolver.load(source, root: @fixtures, shrink: shrink)
      assert {Image.width(image), Image.height(image)} == {250, 166}
    end

    @tag :tmp_dir
    test "opens a file that is cut short only as far as :fail_on allows", %{tmp_dir: tmp_dir} do
      bytes = File.read!(Path.join(@fixtures, "landscape.jpg"))
      half = binary_part(bytes, 0, div(byte_size(bytes), 2))
      File.write!(Path.join(tmp_dir, "cut.jpg"), half)
      {:ok, source} = Source.path("/cut.jpg")

      for options <- [[], [fail_on: :truncated], [fail_on: :error]] do
        {:ok, image, _meta} = FileResolver.load(source, [root: tmp_dir] ++ options)

        assert {:error, %Error{tag: :unsupported_source_format}} =
                 SourceFormat.ensure_readable(image)
      end

      {:ok, image, _meta} = FileResolver.load(source, root: tmp_dir, fail_on: :none)
      assert SourceFormat.ensure_readable(image) == :ok
    end

    test "rejects an unknown :fail_on" do
      {:ok, source} = Source.path("/sample.jpg")

      for fail_on <- [nil, "none", :never] do
        assert {:error, %Error{tag: :invalid_option}} =
                 FileResolver.load(source, root: @fixtures, fail_on: fail_on)
      end
    end

    test "rejects a non-existent file with :source_not_found" do
      {:ok, source} = Source.path("/nope.jpg")

      assert {:error, %Error{tag: :source_not_found}} =
               FileResolver.load(source, root: @fixtures)
    end

    test "rejects path traversal attempts that escape the root" do
      # Source.path/1 itself blocks `..` segments; bypass it to test the
      # second-line-of-defence in the resolver.
      escape = %Source{kind: :path, ref: "/../etc/passwd"}

      assert {:error, %Error{tag: :invalid_option, message: message}} =
               FileResolver.load(escape, root: @fixtures)

      assert message =~ "escapes the configured root" or message =~ "absolute"
    end

    test "rejects a :url source" do
      {:ok, url} = Source.url("https://example.com/a.jpg")

      assert {:error, %Error{tag: :invalid_option}} = FileResolver.load(url, root: @fixtures)
    end

    test "reads a :hosted image id as a path under the root" do
      hosted = Source.hosted("acct", "sample.jpg")

      assert {:ok, _image, %{content_type: "image/jpeg"}} =
               FileResolver.load(hosted, root: @fixtures)
    end

    test "applies the traversal check to a :hosted image id" do
      hosted = Source.hosted("acct", "../etc/passwd")

      assert {:error, %Error{tag: :invalid_option}} = FileResolver.load(hosted, root: @fixtures)
    end

    test "rejects a missing :root option" do
      {:ok, source} = Source.path("/sample.jpg")

      assert {:error, %Error{tag: :invalid_option}} = FileResolver.load(source, [])
    end

    test "rejects a relative :root option" do
      {:ok, source} = Source.path("/sample.jpg")

      assert {:error, %Error{tag: :invalid_option}} =
               FileResolver.load(source, root: "test/fixtures/images")
    end
  end

  # Builds a root holding `site/media/a.jpg`, `site/media/2026/b.jpg`
  # and `site/forms/cv.jpg`, plus a directory outside the root.
  defp build_tree(tmp_dir) do
    root = Path.join(tmp_dir, "root")
    outside = Path.join(tmp_dir, "outside")

    for dir <- ["site/media/2026", "site/forms"] do
      File.mkdir_p!(Path.join(root, dir))
    end

    File.mkdir_p!(outside)

    for file <- ["site/media/a.jpg", "site/media/2026/b.jpg", "site/forms/cv.jpg"] do
      File.cp!(Path.join(@fixtures, "sample.jpg"), Path.join(root, file))
    end

    File.cp!(Path.join(@fixtures, "sample.jpg"), Path.join(outside, "secret.jpg"))

    %{root: root, outside: outside}
  end

  defp load(path, options) do
    {:ok, source} = Source.path(path)
    FileResolver.load(source, options)
  end

  describe "etag_seed/2" do
    test "returns the seed load/2 puts in its meta" do
      {:ok, source} = Source.path("/sample.jpg")
      {:ok, _image, meta} = FileResolver.load(source, root: @fixtures)

      assert FileResolver.etag_seed(source, root: @fixtures) == {:ok, meta.etag_seed}
    end

    test "returns the same seed for a :hosted image id as for its path" do
      {:ok, path} = Source.path("/sample.jpg")
      hosted = Source.hosted("acct", "sample.jpg")

      assert FileResolver.etag_seed(hosted, root: @fixtures) ==
               FileResolver.etag_seed(path, root: @fixtures)
    end

    @tag :tmp_dir
    test "changes when the file changes", %{tmp_dir: tmp_dir} do
      file = Path.join(tmp_dir, "a.png")
      File.cp!(Path.join(@fixtures, "watermark.png"), file)
      {:ok, source} = Source.path("/a.png")
      {:ok, before} = FileResolver.etag_seed(source, root: tmp_dir)

      File.cp!(Path.join(@fixtures, "alpha.png"), file)
      File.touch!(file, System.os_time(:second) + 60)

      assert {:ok, later} = FileResolver.etag_seed(source, root: tmp_dir)
      refute later == before
    end

    test "rejects a non-existent file with :source_not_found" do
      {:ok, source} = Source.path("/nope.jpg")

      assert {:error, %Error{tag: :source_not_found}} =
               FileResolver.etag_seed(source, root: @fixtures)
    end

    test "rejects path traversal attempts that escape the root" do
      escape = %Source{kind: :path, ref: "/../etc/passwd"}

      assert {:error, %Error{tag: :invalid_option}} =
               FileResolver.etag_seed(escape, root: @fixtures)
    end

    test "refuses a path :allowed_paths does not match, as load/2 does" do
      {:ok, source} = Source.path("/sample.jpg")
      options = [root: @fixtures, allowed_paths: ["/other/*"]]

      {:error, %Error{tag: tag}} = FileResolver.load(source, options)
      assert {:error, %Error{tag: ^tag}} = FileResolver.etag_seed(source, options)
    end

    @tag :tmp_dir
    test "refuses a format :allowed_formats excludes, as load/2 does", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "a.svg"), ~s(<svg xmlns="http://www.w3.org/2000/svg"/>))
      {:ok, source} = Source.path("/a.svg")

      {:error, %Error{tag: tag}} = FileResolver.load(source, root: tmp_dir)
      assert {:error, %Error{tag: ^tag}} = FileResolver.etag_seed(source, root: tmp_dir)
    end

    test "rejects a :url source" do
      {:ok, url} = Source.url("https://example.com/a.jpg")

      assert {:error, %Error{tag: :invalid_option}} =
               FileResolver.etag_seed(url, root: @fixtures)
    end

    test "rejects a missing :root option" do
      {:ok, source} = Source.path("/sample.jpg")

      assert {:error, %Error{tag: :invalid_option}} = FileResolver.etag_seed(source, [])
    end
  end

  describe ":allowed_formats" do
    @describetag :tmp_dir

    test "refuses an SVG under the default allow-list, whatever it is called",
         %{tmp_dir: tmp_dir} do
      svg = ~s(<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"></svg>)

      for name <- ["vector.svg", "disguised.jpg"] do
        File.write!(Path.join(tmp_dir, name), svg)

        assert {:error, %Error{tag: :unsupported_source_format, details: %{format: :svg}}} =
                 load("/" <> name, root: tmp_dir)
      end
    end

    test "refuses a PDF under the default allow-list", %{tmp_dir: tmp_dir} do
      File.write!(
        Path.join(tmp_dir, "doc.pdf"),
        "%PDF-1.4\n%\xE2\xE3\xCF\xD3\n1 0 obj\n<<>>\nendobj\n"
      )

      assert {:error, %Error{tag: :unsupported_source_format}} =
               load("/doc.pdf", root: tmp_dir)
    end

    test "serves an SVG when the host allows it", %{tmp_dir: tmp_dir} do
      svg = ~s(<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"></svg>)
      File.write!(Path.join(tmp_dir, "vector.svg"), svg)

      assert {:ok, _image, %{content_type: "image/svg+xml"}} =
               load("/vector.svg", root: tmp_dir, allowed_formats: [:svg])
    end

    test "refuses TIFF by default and serves it when allowed", %{tmp_dir: tmp_dir} do
      {:ok, _} =
        Image.write(Image.open!(Path.join(@fixtures, "sample.jpg")), Path.join(tmp_dir, "a.tif"))

      assert {:error, %Error{tag: :unsupported_source_format}} = load("/a.tif", root: tmp_dir)
      assert {:ok, _image, _meta} = load("/a.tif", root: tmp_dir, allowed_formats: [:tiff])
    end

    test "takes the content type from the bytes, not the extension", %{tmp_dir: tmp_dir} do
      File.cp!(Path.join(@fixtures, "sample.png"), Path.join(tmp_dir, "actually_png.jpg"))

      assert {:ok, _image, %{content_type: "image/png"}} =
               load("/actually_png.jpg", root: tmp_dir)
    end

    test "rejects a malformed allow-list" do
      assert {:error, %Error{tag: :invalid_option}} =
               load("/sample.jpg", root: @fixtures, allowed_formats: [:bmp])
    end
  end

  describe ":allowed_paths" do
    @describetag :tmp_dir

    test "serves paths that match a glob", %{tmp_dir: tmp_dir} do
      %{root: root} = build_tree(tmp_dir)

      for path <- ["/site/media/a.jpg", "/site/media/2026/b.jpg"] do
        assert {:ok, _image, _meta} = load(path, root: root, allowed_paths: ["*/media/**"])
      end
    end

    test "refuses paths that match no pattern with a 403 tag", %{tmp_dir: tmp_dir} do
      %{root: root} = build_tree(tmp_dir)

      assert {:error, %Error{tag: :source_not_allowed}} =
               load("/site/forms/cv.jpg", root: root, allowed_paths: ["*/media/**"])

      assert Error.status(:source_not_allowed) == 403
    end

    test "refuses a disallowed path before checking that it exists", %{tmp_dir: tmp_dir} do
      %{root: root} = build_tree(tmp_dir)

      assert {:error, %Error{tag: :source_not_allowed}} =
               load("/site/forms/missing.jpg", root: root, allowed_paths: ["*/media/**"])
    end

    test "matches `*` within one segment only", %{tmp_dir: tmp_dir} do
      %{root: root} = build_tree(tmp_dir)

      assert {:ok, _image, _meta} =
               load("/site/media/a.jpg", root: root, allowed_paths: ["site/media/*.jpg"])

      assert {:error, %Error{tag: :source_not_allowed}} =
               load("/site/media/2026/b.jpg", root: root, allowed_paths: ["site/media/*.jpg"])
    end

    test "accepts a regex", %{tmp_dir: tmp_dir} do
      %{root: root} = build_tree(tmp_dir)
      options = [root: root, allowed_paths: [~r{\A[^/]+/media/}]]

      assert {:ok, _image, _meta} = load("/site/media/a.jpg", options)
      assert {:error, %Error{tag: :source_not_allowed}} = load("/site/forms/cv.jpg", options)
    end

    test "rejects a malformed allow-list", %{tmp_dir: tmp_dir} do
      %{root: root} = build_tree(tmp_dir)

      assert {:error, %Error{tag: :invalid_option}} =
               load("/site/media/a.jpg", root: root, allowed_paths: "*/media/**")
    end
  end

  describe "symlinks" do
    @describetag :tmp_dir

    test "refuses a file symlink that points outside the root", %{tmp_dir: tmp_dir} do
      %{root: root, outside: outside} = build_tree(tmp_dir)
      File.ln_s!(Path.join(outside, "secret.jpg"), Path.join(root, "link.jpg"))

      assert {:error, %Error{tag: :source_not_allowed}} = load("/link.jpg", root: root)
    end

    test "refuses a directory symlink that points outside the root", %{tmp_dir: tmp_dir} do
      %{root: root, outside: outside} = build_tree(tmp_dir)
      File.ln_s!(outside, Path.join(root, "dirlink"))

      assert {:error, %Error{tag: :source_not_allowed}} =
               load("/dirlink/secret.jpg", root: root)
    end

    test "refuses a relative symlink that climbs out of the root", %{tmp_dir: tmp_dir} do
      %{root: root} = build_tree(tmp_dir)
      File.ln_s!("../../outside/secret.jpg", Path.join(root, "site/climb.jpg"))

      assert {:error, %Error{tag: :source_not_allowed}} = load("/site/climb.jpg", root: root)
    end

    test "serves a symlink whose target is inside the root", %{tmp_dir: tmp_dir} do
      %{root: root} = build_tree(tmp_dir)
      File.ln_s!("media/a.jpg", Path.join(root, "site/alias.jpg"))

      assert {:ok, _image, _meta} = load("/site/alias.jpg", root: root)
    end

    test "matches :allowed_paths against where a symlink leads", %{tmp_dir: tmp_dir} do
      %{root: root} = build_tree(tmp_dir)
      File.ln_s!("../forms/cv.jpg", Path.join(root, "site/media/cv.jpg"))

      assert {:error, %Error{tag: :source_not_allowed}} =
               load("/site/media/cv.jpg", root: root, allowed_paths: ["*/media/**"])
    end

    test "accepts a root that is itself a symlink", %{tmp_dir: tmp_dir} do
      %{root: root} = build_tree(tmp_dir)
      root_link = Path.join(tmp_dir, "root_link")
      File.ln_s!(root, root_link)

      assert {:ok, _image, _meta} =
               load("/site/media/a.jpg", root: root_link, allowed_paths: ["*/media/**"])
    end

    test "refuses a symlink loop", %{tmp_dir: tmp_dir} do
      %{root: root} = build_tree(tmp_dir)
      File.ln_s!("loop_b.jpg", Path.join(root, "loop_a.jpg"))
      File.ln_s!("loop_a.jpg", Path.join(root, "loop_b.jpg"))

      assert {:error, %Error{tag: :source_not_allowed}} = load("/loop_a.jpg", root: root)
    end
  end
end
