defmodule PhoenixKit.Modules.Publishing.PublishingContent do
  @moduledoc """
  Schema for publishing content — one row per language per version.

  Stores one content entry per language per version. Each content
  row has its own title, content body, status, and optional URL slug.

  ## Data JSONB Keys

  - `description` - SEO meta description
  - `previous_url_slugs` - List of previous URL slugs for 301 redirects
  - `featured_image_uuid` - Legacy (V1) per-language featured image: read as a
    fallback and promoted to the version on the next save
  - `featured_image_override_uuid` - This language's own featured image, in
    place of the version's shared one (blank or absent: the shared one)
  - `seo_title` - Custom SEO title (if different from title)
  - `excerpt` - Custom excerpt (if different from auto-generated)
  - `custom_css` - Per-language custom CSS
  - `updated_by_uuid` - UUID of last editor for this language
  - `og` - Per-language OpenGraph overrides (`%{"title" => ..., "description" => ...,
    "image_uuid" => ...}`). Any subset of keys; an absent/blank field falls back to the
    derived default. Stored as one namespaced map so a future OG module can read/migrate
    it wholesale.
  """

  use Ecto.Schema
  use PhoenixKit.SchemaPrefix
  import Ecto.Changeset

  alias PhoenixKit.Modules.Publishing

  @primary_key {:uuid, UUIDv7, autogenerate: true}
  @foreign_key_type UUIDv7

  # `phoenix_kit_publishing_contents` `character varying` column widths,
  # interpolated into `PhoenixKitPublishing.Migrations`' V1 DDL — the single
  # source of truth so the migration chain and core's `ExpectedSchema`
  # manifest can never independently disagree on a number.
  @column_widths %{language: 10, title: 500, status: 20, url_slug: 500}

  @type t :: %__MODULE__{
          uuid: UUIDv7.t() | nil,
          version_uuid: UUIDv7.t() | nil,
          language: String.t() | nil,
          title: String.t() | nil,
          content: String.t() | nil,
          status: String.t(),
          url_slug: String.t() | nil,
          data: map(),
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "phoenix_kit_publishing_contents" do
    field :language, :string
    field :title, :string
    field :content, :string
    field :status, :string, default: "draft"
    field :url_slug, :string
    field :data, :map, default: %{}

    belongs_to :version, PhoenixKit.Modules.Publishing.PublishingVersion,
      foreign_key: :version_uuid,
      references: :uuid,
      type: UUIDv7

    timestamps(type: :utc_datetime)
  end

  @doc """
  Changeset for creating or updating publishing content.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(content, attrs) do
    content
    |> cast(attrs, [:version_uuid, :language, :title, :content, :status, :url_slug, :data],
      empty_values: []
    )
    |> validate_required([:version_uuid, :language, :status])
    |> default_if_nil(:title, "")
    |> default_if_nil(:content, "")
    |> normalize_empty_to_nil(:url_slug)
    |> validate_inclusion(:status, Publishing.Constants.content_statuses())
    |> validate_length(:language, max: Publishing.Constants.max_language_code_length())
    |> validate_length(:title, max: Publishing.Constants.max_title_length())
    |> validate_length(:url_slug, max: Publishing.Constants.max_slug_length())
    |> unique_constraint([:version_uuid, :language],
      name: :idx_publishing_contents_version_language
    )
    |> foreign_key_constraint(:version_uuid, name: :fk_publishing_contents_version)
  end

  @doc """
  `character varying` column widths for `phoenix_kit_publishing_contents`,
  keyed by field name.

  The single source of truth `PhoenixKitPublishing.Migrations`' V1 DDL
  interpolates, so the migration chain and core's `ExpectedSchema` manifest
  can never independently disagree on a number.
  """
  @spec column_widths() :: %{atom() => pos_integer()}
  def column_widths, do: @column_widths

  defp default_if_nil(changeset, field, default) do
    if get_field(changeset, field) == nil do
      put_change(changeset, field, default)
    else
      changeset
    end
  end

  defp normalize_empty_to_nil(changeset, field) do
    if get_field(changeset, field) == "" do
      put_change(changeset, field, nil)
    else
      changeset
    end
  end

  # Data JSONB accessors

  @doc "Returns the SEO description."
  @spec get_description(t()) :: String.t() | nil
  def get_description(%__MODULE__{data: data}), do: Map.get(data, "description")

  @doc "Returns previous URL slugs for 301 redirects."
  @spec get_previous_url_slugs(t()) :: [String.t()]
  def get_previous_url_slugs(%__MODULE__{data: data}),
    do: Map.get(data, "previous_url_slugs", [])

  @doc "Returns the per-language featured image UUID."
  @spec get_featured_image_uuid(t()) :: String.t() | nil
  def get_featured_image_uuid(%__MODULE__{data: data}), do: Map.get(data, "featured_image_uuid")

  @doc "Returns the custom SEO title."
  @spec get_seo_title(t()) :: String.t() | nil
  def get_seo_title(%__MODULE__{data: data}), do: Map.get(data, "seo_title")

  @doc "Returns the custom excerpt."
  @spec get_excerpt(t()) :: String.t() | nil
  def get_excerpt(%__MODULE__{data: data}), do: Map.get(data, "excerpt")

  @doc "Returns the UUID of the last editor for this language."
  @spec get_updated_by_uuid(t()) :: String.t() | nil
  def get_updated_by_uuid(%__MODULE__{data: data}), do: Map.get(data, "updated_by_uuid")

  @doc """
  This language's own featured image, which replaces the version's shared
  one on every surface; nil when the language uses the shared image.
  """
  @spec get_featured_image_override(t() | nil) :: String.t() | nil
  def get_featured_image_override(%__MODULE__{data: data}) when is_map(data) do
    case Map.get(data, "featured_image_override_uuid") do
      uuid when is_binary(uuid) -> if String.trim(uuid) == "", do: nil, else: String.trim(uuid)
      _ -> nil
    end
  end

  def get_featured_image_override(_content), do: nil

  @doc """
  Returns the per-language OpenGraph override map, or `nil` when none is set.

  Shape: `%{"title" => ..., "description" => ..., "image_uuid" => ...}` — any
  subset of keys may be present. Callers fall back to derived defaults per field.
  """
  @spec get_og(t()) :: map() | nil
  def get_og(%__MODULE__{data: data}) do
    case Map.get(data, "og") do
      og when is_map(og) and map_size(og) > 0 -> og
      _ -> nil
    end
  end
end
