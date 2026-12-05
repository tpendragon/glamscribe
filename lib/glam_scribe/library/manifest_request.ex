defmodule GlamScribe.Library.ManifestRequest do
  @moduledoc """
  Someone's request that a manifest be queued (`GlamScribe.ManifestRequests`).

  `status`: `"pending"` (waiting for its institution's approval, or for the
  ingest job), `"queued"` (the item exists; `item_id`), `"collection"` (the
  link was a IIIF Collection, titled `label`: each of its members is
  requested on its own, a child request with this one as `parent`, and
  their items gathered in its `collection`),
  `"rejected"` (by an admin) or `"failed"` (the manifest couldn't be read;
  `error`).

  `public_id` is the requester's handle on it (`/request/:public_id`);
  `email` and `note` are only shown to admins; `ip_hash` is an HMAC of the
  requester's address, never the address itself.
  """
  use Ecto.Schema
  import Ecto.Changeset

  schema "manifest_requests" do
    field :public_id, :string
    field :url, :string
    field :status, :string, default: "pending"
    field :error, :string
    field :note, :string
    field :email, :string
    field :ip_hash, :string
    field :decided_by, :string
    field :label, :string

    belongs_to :institution, GlamScribe.Library.Institution
    belongs_to :item, GlamScribe.Library.Item, type: :string
    belongs_to :parent, __MODULE__
    # a collection request's collection in the library (GlamScribe.Collections)
    belongs_to :collection, GlamScribe.Library.Collection
    has_many :children, __MODULE__, foreign_key: :parent_id
    timestamps()
  end

  @doc """
  What the requester types: the URL, an optional note and email. Everything
  else (institution, status, ip hash, public id) is set by the caller.
  """
  def changeset(request, attrs) do
    request
    |> cast(attrs, [:url, :note, :email])
    # (blank values are cast to nil, which is no change on a new request)
    |> update_change(:url, &String.trim/1)
    |> update_change(:note, &String.trim/1)
    |> update_change(:email, &String.trim/1)
    |> validate_required([:url], message: "Enter the link to the item.")
    |> validate_length(:url, max: 2000)
    |> validate_length(:note, max: 1000)
    |> validate_length(:email, max: 254)
    |> validate_format(:email, ~r/^[^\s@]+@[^\s@]+\.[^\s@]+$/,
      message: "This doesn't look like an email address."
    )
  end
end
