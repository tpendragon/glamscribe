defmodule GlamScribe.IIIF.ItemManifest do
  @moduledoc """
  An item's source IIIF manifest as fetched (`item_manifests`): the gzipped
  response body, its SHA-256 and size, and the response's validators. See
  `GlamScribe.IIIF.ManifestStore`.
  """
  use Ecto.Schema

  @primary_key {:item_id, :string, autogenerate: false}
  schema "item_manifests" do
    field :source_url, :string
    field :body_gz, :binary
    field :sha256, :string
    field :byte_size, :integer
    field :etag, :string
    field :last_modified, :string
    field :fetched_at, :utc_datetime
    timestamps()
  end
end
