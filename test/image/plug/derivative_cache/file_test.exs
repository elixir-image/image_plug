defmodule Image.Plug.DerivativeCache.FileTest do
  use ExUnit.Case, async: true
  doctest Image.Plug.DerivativeCache.File
  doctest Image.Plug.DerivativeCache.File.Janitor

  alias Image.Plug.DerivativeCache.File, as: Cache
  alias Image.Plug.DerivativeCache.File.Janitor
  alias Image.Plug.Error

  @entry %{content_type: "image/webp", headers: [{"x-image-plug-format-fallback", "avif->webp"}]}

  @moduletag :tmp_dir

  defp key(n) do
    "key#{n}-#{String.duplicate("a", 20)}"
  end

  # Ages an entry's `.meta` file, which is what eviction orders by.
  defp age(dir, key, seconds_ago) do
    File.touch!(Cache.meta_path(dir, key), System.os_time(:second) - seconds_ago)
  end

  describe "put/4 and get/2" do
    test "stores a body and its response headers", %{tmp_dir: dir} do
      assert :ok = Cache.put(key(1), ["RIFF", "body"], @entry, dir: dir)

      assert {:ok, {:file, path}, @entry} = Cache.get(key(1), dir: dir)
      assert File.read!(path) == "RIFFbody"
    end

    test "misses an unknown key", %{tmp_dir: dir} do
      assert {:error, :not_found} = Cache.get(key(2), dir: dir)
    end

    test "misses an entry whose body is gone", %{tmp_dir: dir} do
      :ok = Cache.put(key(3), "body", @entry, dir: dir)
      File.rm!(Cache.body_path(dir, key(3)))

      assert {:error, :not_found} = Cache.get(key(3), dir: dir)
    end

    test "mark_used/1 does not create a file that has been deleted", %{tmp_dir: dir} do
      path = Path.join(dir, "deleted.meta")
      assert {:error, :enoent} = Cache.mark_used(path)
      refute File.exists?(path)

      File.write!(path, "image/png")
      File.touch!(path, 1_000)
      assert :ok = Cache.mark_used(path)
      assert_in_delta File.stat!(path, time: :posix).mtime, System.os_time(:second), 2
      assert File.read!(path) == "image/png"
    end

    test "leaves no temporary files behind", %{tmp_dir: dir} do
      :ok = Cache.put(key(4), "body", @entry, dir: dir)

      files = File.ls!(Cache.shard_dir(dir, key(4)))
      assert Enum.sort(files) == [key(4), key(4) <> ".meta"]
    end

    test "refuses keys that are not ETags", %{tmp_dir: dir} do
      for bad <- ["../escape", "a/b", "", "x", "has space", nil] do
        assert {:error, :invalid_key} = Cache.get(bad, dir: dir)
        assert {:error, :invalid_key} = Cache.put(bad, "body", @entry, dir: dir)
      end
    end

    test "needs an absolute :dir" do
      assert {:error, %Error{tag: :invalid_option}} = Cache.get(key(5), dir: "relative/dir")
      assert {:error, %Error{tag: :invalid_option}} = Cache.get(key(5), [])
    end
  end

  describe "Janitor" do
    defp start_janitor(dir, max_bytes) do
      name = :"janitor_#{System.unique_integer([:positive])}"

      start_supervised!(
        Cache.child_spec(dir: dir, max_bytes: max_bytes, interval: 60_000, name: name)
      )
    end

    test "evicts the least recently used entries down to 90% of the limit", %{tmp_dir: dir} do
      for n <- 1..5 do
        :ok =
          Cache.put(key(n), String.duplicate("x", 290), %{content_type: "image/png", headers: []},
            dir: dir
          )

        age(dir, key(n), 100 - n)
      end

      # Each entry is 290 bytes of body plus a 9-byte `.meta`: 1495 in all.
      janitor = start_janitor(dir, 1_000)

      # 1495 -> 1196 -> 897, which is within 90% of the limit.
      assert %{evicted: 2, bytes: 897} = Janitor.sweep(janitor)

      assert {:error, :not_found} = Cache.get(key(1), dir: dir)
      assert {:error, :not_found} = Cache.get(key(2), dir: dir)
      assert {:ok, _, _} = Cache.get(key(3), dir: dir)
      assert {:ok, _, _} = Cache.get(key(4), dir: dir)
      assert {:ok, _, _} = Cache.get(key(5), dir: dir)
    end

    test "keeps an entry that was read recently", %{tmp_dir: dir} do
      for n <- 1..3 do
        :ok =
          Cache.put(key(n), String.duplicate("x", 290), %{content_type: "image/png", headers: []},
            dir: dir
          )

        age(dir, key(n), 100 - n)
      end

      # Reading the oldest entry makes it the most recently used.
      {:ok, _, _} = Cache.get(key(1), dir: dir)

      janitor = start_janitor(dir, 700)
      assert %{evicted: 1} = Janitor.sweep(janitor)

      assert {:ok, _, _} = Cache.get(key(1), dir: dir)
      assert {:error, :not_found} = Cache.get(key(2), dir: dir)
    end

    # A web server opens the file after it has sent the headers, so the
    # body must outlast the entry, whichever janitor sweeps next.
    test "keeps the body of an evicted entry for the responses still reading it", context do
      dir = context.tmp_dir
      :ok = Cache.put(key(1), "body", @entry, dir: dir)
      File.touch!(Cache.body_path(dir, key(1)), System.os_time(:second) - 3_600)
      {:ok, {:file, path}, _entry} = Cache.get(key(1), dir: dir)

      janitor = start_janitor(dir, 1)
      assert %{evicted: 1, bytes: 0} = Janitor.sweep(janitor)
      assert {:error, :not_found} = Cache.get(key(1), dir: dir)
      assert File.read!(path) == "body"

      assert %{evicted: 0, bytes: 0} = Janitor.sweep(janitor)
      assert File.read!(path) == "body"

      File.touch!(path, System.os_time(:second) - 50)
      Janitor.sweep(janitor)
      assert File.exists?(path)

      File.touch!(path, System.os_time(:second) - 70)
      Janitor.sweep(janitor)
      refute File.exists?(path)
    end

    test "keeps bodies and temporary files for a minute when it sweeps more often", context do
      shard = Path.join(context.tmp_dir, "ab")
      File.mkdir_p!(shard)
      names = ["abbody", "abwriting.1.tmp"]

      for name <- names do
        path = Path.join(shard, name)
        File.write!(path, "left")
        File.touch!(path, System.os_time(:second) - 30)
      end

      name = :"janitor_#{System.unique_integer([:positive])}"
      options = [dir: context.tmp_dir, max_bytes: 1, interval: 1_000, name: name]
      janitor = start_supervised!(Cache.child_spec(options))
      Janitor.sweep(janitor)

      assert Enum.sort(File.ls!(shard)) == names
    end

    test "stores an evicted entry again", %{tmp_dir: dir} do
      :ok = Cache.put(key(1), "old", @entry, dir: dir)
      janitor = start_janitor(dir, 1)
      Janitor.sweep(janitor)

      assert :ok = Cache.put(key(1), "new", @entry, dir: dir)
      assert {:ok, {:file, path}, @entry} = Cache.get(key(1), dir: dir)
      assert File.read!(path) == "new"
    end

    # 4 times the entries took 15 times the work when each entry's body was
    # looked up in the list of every file.
    # Writing the entries takes over a minute on a very busy machine.
    @tag timeout: 600_000
    test "does work in proportion to the number of entries", %{tmp_dir: dir} do
      [small, large] =
        for count <- [100, 400] do
          counted_dir = Path.join(dir, "#{count}")

          for n <- 1..count do
            :ok = Cache.put(key(n), "body", @entry, dir: counted_dir)
          end

          janitor = start_janitor(counted_dir, 1_000_000)
          {:reductions, before} = Process.info(janitor, :reductions)
          Janitor.sweep(janitor)
          {:reductions, later} = Process.info(janitor, :reductions)
          later - before
        end

      assert large / small < 8
    end

    test "does nothing under the limit", %{tmp_dir: dir} do
      :ok = Cache.put(key(1), "small", @entry, dir: dir)
      janitor = start_janitor(dir, 1_000_000)

      assert %{evicted: 0} = Janitor.sweep(janitor)
      assert {:ok, _, _} = Cache.get(key(1), dir: dir)
    end

    test "removes stale temporary files and orphaned bodies, not fresh ones", %{tmp_dir: dir} do
      shard = Path.join(dir, "ab")
      File.mkdir_p!(shard)
      old = System.os_time(:second) - 3_600

      for name <- ["abstale.1.tmp", "aborphan"] do
        path = Path.join(shard, name)
        File.write!(path, "left")
        File.touch!(path, old)
      end

      File.write!(Path.join(shard, "abfresh.2.tmp"), "writing")

      janitor = start_janitor(dir, 1_000_000)
      Janitor.sweep(janitor)

      assert File.ls!(shard) == ["abfresh.2.tmp"]
    end

    test "refuses to start without a :dir" do
      assert {:error, _} =
               start_supervised(Cache.child_spec(dir: nil, name: :janitor_without_dir))
    end
  end
end
