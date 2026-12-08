defmodule GlamScribe.ExportStoreTest do
  @moduledoc "Choosing where bulk downloads are kept, and the local-disk store."
  # app env (the store, the exports dir): not async
  use ExUnit.Case, async: false

  alias GlamScribe.{ExportStore, TestEnv}
  alias GlamScribe.ExportStore.{Local, S3}

  doctest GlamScribe.ExportStore

  @all %{
    "BUCKET_NAME" => "downloads",
    "AWS_ACCESS_KEY_ID" => "AKIDEXAMPLE",
    "AWS_SECRET_ACCESS_KEY" => "secret",
    "AWS_ENDPOINT_URL_S3" => "https://storage.example/",
    "AWS_REGION" => "auto"
  }

  describe "configure/1 and setup!/0" do
    test "all five variables: the bucket" do
      assert {:ok, {S3, config}} = ExportStore.configure(@all)

      assert config == [
               bucket: "downloads",
               endpoint: "https://storage.example",
               region: "auto",
               access_key_id: "AKIDEXAMPLE",
               secret_access_key: "secret"
             ]
    end

    test "none (or only blanks): local disk" do
      assert ExportStore.configure(%{}) == {:ok, nil}
      assert ExportStore.configure(Map.new(ExportStore.vars(), &{&1, ""})) == {:ok, nil}
      assert ExportStore.configure(Map.new(ExportStore.vars(), &{&1, nil})) == {:ok, nil}
    end

    test "some but not all: an error naming what's missing" do
      for missing <- ExportStore.vars() do
        assert {:error, message} = ExportStore.configure(Map.delete(@all, missing))
        assert message =~ "#{missing} missing"
      end
    end

    test "setup! puts the bucket in place, leaves local alone, and refuses a partial config" do
      TestEnv.put_env(:export_store, nil)

      TestEnv.put_env(:export_s3_env, %{})
      assert ExportStore.setup!() == :ok
      assert ExportStore.impl() == {Local, []}

      TestEnv.put_env(:export_s3_env, @all)
      ExportStore.setup!()
      assert {S3, [{:bucket, "downloads"} | _]} = ExportStore.impl()

      TestEnv.put_env(:export_s3_env, Map.delete(@all, "AWS_REGION"))

      assert_raise ArgumentError, ~r/partly configured: AWS_REGION missing/, fn ->
        ExportStore.setup!()
      end
    end

    test "with no env recorded (dev, test) the store is local" do
      TestEnv.put_env(:export_store, nil)
      TestEnv.delete_env(:export_s3_env)
      ExportStore.setup!()
      assert ExportStore.impl() == {Local, []}
    end
  end

  describe "the local store" do
    setup do
      dir = Path.join(System.tmp_dir!(), "export_store_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      TestEnv.put_env(:collection_exports_dir, dir)
      TestEnv.put_env(:export_store, nil)
      on_exit(fn -> File.rm_rf(dir) end)
      %{dir: dir}
    end

    test "put moves the file in; stream, location, delete", %{dir: dir} do
      tmp = Path.join(dir, "k.jsonl.gz.tmp")
      File.write!(tmp, "gz bytes")

      refute ExportStore.available?("k.jsonl.gz")
      assert ExportStore.put("k.jsonl.gz", tmp) == :ok
      refute File.exists?(tmp)
      assert ExportStore.available?("k.jsonl.gz")
      assert ExportStore.location("k.jsonl.gz") == {:file, Path.join(dir, "k.jsonl.gz")}

      assert {:ok, chunks} = ExportStore.stream("k.jsonl.gz")
      assert Enum.join(chunks) == "gz bytes"

      assert ExportStore.delete("k.jsonl.gz") == :ok
      refute File.exists?(Path.join(dir, "k.jsonl.gz"))
      # gone already: fine
      assert ExportStore.delete("k.jsonl.gz") == :ok
      assert ExportStore.stream("k.jsonl.gz") == {:error, :enoent}
    end

    test "a key never leaves the directory", %{dir: dir} do
      File.write!(Path.join(dir, "x.gz"), "")
      assert ExportStore.location("../../x.gz") == {:file, Path.join(dir, "x.gz")}
    end

    test "a failed delete is reported", %{dir: dir} do
      # a directory where the file would be
      File.mkdir_p!(Path.join([dir, "d.gz", "inside"]))
      assert {:error, _} = Local.delete([], "d.gz")
    end
  end
end
