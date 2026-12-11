defmodule PhoenixKit.Modules.Publishing.Constants do
  @moduledoc """
  Centralized constants for the Publishing module.

  Provides canonical lists for statuses, modes, and types used across
  schemas, business logic, and templates. Import or alias this module
  instead of hardcoding these values inline.

  For guard clauses and pattern matches, use the module attributes:

      @timestamp_modes Publishing.Constants.timestamp_modes()
      @slug_modes Publishing.Constants.slug_modes()

      def my_func(mode) when mode in @timestamp_modes do ...
  """

  # ---------------------------------------------------------------------------
  # Modes (post and group)
  # ---------------------------------------------------------------------------

  @timestamp_modes [:timestamp, "timestamp"]
  @slug_modes [:slug, "slug"]
  @valid_modes ["timestamp", "slug"]

  @doc "Atom and string variants for timestamp mode — use in guards/pattern matches."
  @spec timestamp_modes() :: [atom() | String.t()]
  def timestamp_modes, do: @timestamp_modes

  @doc "Atom and string variants for slug mode — use in guards/pattern matches."
  @spec slug_modes() :: [atom() | String.t()]
  def slug_modes, do: @slug_modes

  @doc "Valid mode strings for schema validation."
  @spec valid_modes() :: [String.t()]
  def valid_modes, do: @valid_modes

  @doc "Returns true if mode is a timestamp mode (atom or string)."
  @spec timestamp_mode?(term()) :: boolean()
  def timestamp_mode?(mode), do: mode in @timestamp_modes

  @doc "Returns true if mode is a slug mode (atom or string)."
  @spec slug_mode?(term()) :: boolean()
  def slug_mode?(mode), do: mode in @slug_modes

  @doc """
  True when a timestamp-mode post is scheduled for later and must not be
  public yet.

  A timestamp post is identified by a date AND a time, and the schedule was
  read as a date alone — so anything set for later today went public at
  midnight. Nine in the morning is a normal time to line up an announcement
  for six in the evening, and the listing carried its title, excerpt and
  image from the moment the day started.

  Three copies of the date-only test had drifted into the listing, the post
  page and the fallback resolver. One predicate, so a scheduled post becomes
  public at one moment on every path that asks.

  `post_date`/`post_time` are the SITE's wall clock (stamped and edited in the
  configured `time_zone`, shown as-is), so they are first read back as the
  instant they name — `from_site_wall/3`, resolved for that date — and that
  instant is compared with true UTC now. Comparing wall clock to wall clock
  looked equivalent and was not: a wall clock is not monotonic across a
  fall-back hour, so a post scheduled inside the hour that repeats went live
  on the first pass and reverted to "scheduled" on the second, for most of
  an hour, once a year. Comparing with `utc_now/0` DIRECTLY was the earlier
  bug (an embargoed post released `offset` hours early west of UTC).

  Pass `now` and `tz` when testing many posts in one pass — the zone is a
  settings read, and `filter_published/1` runs this over the whole listing
  cache.
  """
  @spec scheduled_ahead?(map()) :: boolean()
  def scheduled_ahead?(post), do: scheduled_ahead?(post, DateTime.utc_now(), site_tz())

  @spec scheduled_ahead?(map(), DateTime.t(), String.t()) :: boolean()
  def scheduled_ahead?(post, %DateTime{} = now, tz) do
    timestamp_mode?(post[:mode]) and post[:date] != nil and
      ahead_of?(post[:date], post[:time], now, tz)
  end

  # A wall clock runs at most 14 hours ahead of UTC and 12 behind it, so the
  # instant a stamped date names always falls inside the day either side of
  # that date. A post two whole days clear of today's UTC date is therefore
  # decided without resolving the zone at all — which is the point: this runs
  # per post over the listing cache (up to 5,000 entries) on every public
  # request, and resolving the zone costs ~60x the date comparison.
  defp ahead_of?(date, time, now, tz) do
    case Date.diff(date, DateTime.to_date(now)) do
      diff when diff <= -2 -> false
      diff when diff >= 2 -> true
      _ -> DateTime.compare(from_site_wall(date, time, tz), now) == :gt
    end
  end

  @doc """
  The site's `time_zone` setting — an IANA id such as `Europe/Tallinn`, or a
  legacy fixed offset such as `"2"` on a site that never touched the picker.
  `"0"` when settings are unreachable (no DB yet, a sandbox without an
  owner — `Settings.get_setting_cached/2` answers the default itself): UTC
  is the documented default and a scheduling check must not crash a page.
  Cached, as core reads the zone for its own date formatters: a public page
  asks for it several times per request.

  The one place that reading lives, so post stamping, schedule release and
  feed dates cannot drift apart. It used to be parsed to whole hours with
  `Integer.parse/1`, which read an IANA id (and a "5.5") as 0 — every
  timestamp post stamped, released and syndicated on UTC while the editor
  saw the site's clock.
  """
  @spec site_tz() :: String.t()
  def site_tz, do: PhoenixKit.Settings.get_setting_cached("time_zone", "0")

  @doc """
  Today's date on the site's clock — the day a view is counted on, the day
  a "until <date>" rule runs out at the end of. `Date.utc_today/0` is a
  different day for part of every day east or west of UTC.
  """
  @spec site_today(String.t()) :: Date.t()
  def site_today(tz \\ site_tz()),
    do: DateTime.utc_now() |> to_site_wall(tz) |> DateTime.to_date()

  @doc """
  An instant as the `"YYYY-MM-DDTHH:MM"` stamp of the site's wall clock —
  what a `datetime-local` input labelled with the site's zone shows, and
  what `parse_wall_stamp/2` reads back.
  """
  @spec wall_stamp(DateTime.t(), String.t()) :: String.t()
  def wall_stamp(%DateTime{} = instant, tz \\ site_tz()) do
    instant
    |> to_site_wall(tz)
    |> DateTime.to_naive()
    |> NaiveDateTime.to_iso8601()
    |> binary_part(0, 16)
  end

  @doc """
  A publication date as a writer or a caller gives it, as the instant it
  names: a wall-clock stamp without an offset (`"2026-12-11T19:00"`, with or
  without seconds — the site's clock, as the editor's inputs and the API's
  `publish_at` are labelled) is read in the site's zone; an ISO 8601 stamp
  with an offset (`Z` included) is that instant. `nil` for anything else.
  """
  @spec parse_wall_stamp(term(), String.t()) :: DateTime.t() | nil
  def parse_wall_stamp(value, tz \\ site_tz())

  def parse_wall_stamp(value, tz) when is_binary(value) do
    value = String.trim(value)

    case DateTime.from_iso8601(pad_offset_seconds(value)) do
      {:ok, instant, _offset} ->
        instant

      _ ->
        case NaiveDateTime.from_iso8601(pad_seconds(value)) do
          {:ok, naive} ->
            from_site_wall(NaiveDateTime.to_date(naive), NaiveDateTime.to_time(naive), tz)

          _ ->
            nil
        end
    end
  end

  def parse_wall_stamp(_value, _tz), do: nil

  defp pad_seconds(value) when byte_size(value) == 16, do: value <> ":00"
  defp pad_seconds(value), do: value

  # `DateTime.from_iso8601/1` wants seconds; "…T19:00Z" names an instant too.
  defp pad_offset_seconds(value),
    do: String.replace(value, ~r/(T\d{2}:\d{2})(Z|[+-]\d{2}:?\d{2})\z/, "\\1:00\\2")

  @doc """
  A UTC instant as the site's wall clock, tagged UTC as a carrier — the
  stamp a timestamp-mode post gets at creation. Resolved for the instant
  itself, so a named zone follows daylight saving on that date.
  """
  @spec to_site_wall(DateTime.t(), String.t()) :: DateTime.t()
  def to_site_wall(%DateTime{} = utc, tz \\ site_tz()) do
    utc
    |> PhoenixKit.Utils.Date.shift_to_offset(tz)
    |> DateTime.to_naive()
    |> DateTime.from_naive!("Etc/UTC")
  end

  @doc """
  A site wall-clock date and time back to the true UTC instant — the feed's
  `pubDate`. The inverse of `to_site_wall/2`, resolved for the date given.
  A wall clock that never happened (spring-forward gap) resolves to the
  instant the clocks jump to; one that happened twice (fall-back overlap) to
  its first occurrence — core's `parse_datetime_local/2` rules.
  """
  @spec from_site_wall(Date.t(), Time.t() | nil, String.t()) :: DateTime.t()
  def from_site_wall(%Date{} = date, time, tz \\ site_tz()) do
    time = time || ~T[00:00:00]
    wall = "#{Date.to_iso8601(date)}T#{Calendar.strftime(time, "%H:%M:%S")}"

    {micro, precision} = time.microsecond

    case PhoenixKit.Utils.Date.parse_datetime_local(wall, tz) do
      {:ok, utc} -> %{DateTime.add(utc, micro, :microsecond) | microsecond: {micro, precision}}
      _ -> DateTime.new!(date, time, "Etc/UTC")
    end
  end

  # ---------------------------------------------------------------------------
  # Statuses
  # ---------------------------------------------------------------------------

  @status_draft "draft"
  @status_published "published"
  @status_archived "archived"
  @status_trashed "trashed"

  @post_statuses [@status_draft, @status_published, @status_archived, @status_trashed]
  @content_statuses [@status_draft, @status_published, @status_archived]
  @group_statuses ["active", @status_trashed]

  @doc ~S|The `"draft"` status.|
  @spec status_draft() :: String.t()
  def status_draft, do: @status_draft

  @doc ~S|The `"published"` status.|
  @spec status_published() :: String.t()
  def status_published, do: @status_published

  @doc ~S|The `"archived"` status.|
  @spec status_archived() :: String.t()
  def status_archived, do: @status_archived

  @doc ~S|The `"trashed"` status.|
  @spec status_trashed() :: String.t()
  def status_trashed, do: @status_trashed

  @doc """
  True for the published status.

  Note this is the *publishing* vocabulary. The comments module has its own
  `"published"` status on a different table, and the two are unrelated — a
  comment being published says nothing about the post it hangs off. Don't
  reach for this when checking a comment.
  """
  @spec published?(String.t() | nil) :: boolean()
  def published?(status), do: status == @status_published

  @doc "Valid post statuses: draft, published, archived, trashed."
  @spec post_statuses() :: [String.t()]
  def post_statuses, do: @post_statuses

  @doc "Valid version and content statuses: draft, published, archived."
  @spec content_statuses() :: [String.t()]
  def content_statuses, do: @content_statuses

  @doc "Valid group statuses: active, trashed."
  @spec group_statuses() :: [String.t()]
  def group_statuses, do: @group_statuses

  # ---------------------------------------------------------------------------
  # Group types
  # ---------------------------------------------------------------------------

  @preset_types ["blog", "faq", "legal"]
  @valid_types ["blog", "faq", "legal", "custom"]

  @doc "Preset group types (shown as radio buttons in UI)."
  @spec preset_types() :: [String.t()]
  def preset_types, do: @preset_types

  @doc "All valid group types including custom."
  @spec valid_types() :: [String.t()]
  def valid_types, do: @valid_types

  # ---------------------------------------------------------------------------
  # Featured posts (per-group public-listing config)
  # ---------------------------------------------------------------------------

  @featured_layouts ["hero", "card"]
  @default_featured_layout "hero"

  @doc ~S|Valid featured-post layouts: "hero" (band above the grid) or "card" (larger card in the grid).|
  @spec featured_layouts() :: [String.t()]
  def featured_layouts, do: @featured_layouts

  @doc ~S|Default featured-post layout ("hero").|
  @spec default_featured_layout() :: String.t()
  def default_featured_layout, do: @default_featured_layout

  # ---------------------------------------------------------------------------
  # Latest post (per-group public-listing config)
  # ---------------------------------------------------------------------------

  @newest_layouts ["hero", "card"]
  @default_newest_layout "hero"

  @doc ~S|Valid latest-post layouts: "hero" (band above the grid) or "card" (larger card in the grid).|
  @spec newest_layouts() :: [String.t()]
  def newest_layouts, do: @newest_layouts

  @doc ~S|Default latest-post layout ("hero").|
  @spec default_newest_layout() :: String.t()
  def default_newest_layout, do: @default_newest_layout

  # ---------------------------------------------------------------------------
  # Band styles (shared vocabulary for the Featured and Latest bands)
  # ---------------------------------------------------------------------------

  @band_styles ["classic", "cover", "cover_panel", "minimal", "top"]
  @default_band_style "classic"

  @doc ~S"""
  Valid band styles for the Featured/Latest bands — the PAINT of a band card,
  orthogonal to its layout (which stays size/placement: hero band vs card in
  grid): "classic" (image beside/above the text — the original variants),
  "cover" (the featured image is the card's background, text overlaid on a
  gradient scrim), "cover_panel" (background image with an opaque text panel),
  "minimal" (text-only editorial band, image ignored), "top" (16:9 image
  banner stacked above the text).
  """
  @spec band_styles() :: [String.t()]
  def band_styles, do: @band_styles

  @doc ~S|Default band style ("classic" — the pre-styles rendering, unchanged).|
  @spec default_band_style() :: String.t()
  def default_band_style, do: @default_band_style

  # ---------------------------------------------------------------------------
  # Scroll navigation (per-group public-side config)
  # ---------------------------------------------------------------------------

  @scrollbar_styles ["default", "branded", "thin"]
  @default_scrollbar_style "default"

  @doc ~S|Valid scrollbar styles: "default" (native, unstyled), "branded" (theme-colored), "thin" (theme-colored + thin).|
  @spec scrollbar_styles() :: [String.t()]
  def scrollbar_styles, do: @scrollbar_styles

  @doc ~S|Default scrollbar style ("default" — the browser's native bar, untouched).|
  @spec default_scrollbar_style() :: String.t()
  def default_scrollbar_style, do: @default_scrollbar_style

  @timeline_granularities ["auto", "year", "month", "day"]
  @default_timeline_granularity "auto"

  @doc ~S|Valid date-timeline granularities: "auto" (fit to the posts' date span), "year", "month", or "day".|
  @spec timeline_granularities() :: [String.t()]
  def timeline_granularities, do: @timeline_granularities

  @doc ~S|Default date-timeline granularity ("auto").|
  @spec default_timeline_granularity() :: String.t()
  def default_timeline_granularity, do: @default_timeline_granularity

  # ---------------------------------------------------------------------------
  # Listing sort order (per-group public-listing config)
  # ---------------------------------------------------------------------------

  @listing_sorts ["newest", "oldest"]
  @default_listing_sort "newest"

  @doc ~S|Valid public-listing sort orders: "newest" or "oldest", by effective publish date.|
  @spec listing_sorts() :: [String.t()]
  def listing_sorts, do: @listing_sorts

  @doc ~S|Default public-listing sort order ("newest" first).|
  @spec default_listing_sort() :: String.t()
  def default_listing_sort, do: @default_listing_sort

  @category_chips_positions ["top", "date", "bottom"]
  @default_category_chips_position "bottom"

  @doc ~S|Where the post page shows its category chips: "top" (above the title), "date" (beside the date line) or "bottom" (after the content).|
  @spec category_chips_positions() :: [String.t()]
  def category_chips_positions, do: @category_chips_positions

  @doc ~S|Default category-chip position ("bottom", where they always were).|
  @spec default_category_chips_position() :: String.t()
  def default_category_chips_position, do: @default_category_chips_position

  @related_posts ["off", "3", "6"]
  @default_related_posts "off"

  @doc ~S|How many "more from this category" posts the post page lists: "off", "3" or "6".|
  @spec related_posts_options() :: [String.t()]
  def related_posts_options, do: @related_posts

  @doc ~S|Default for related posts ("off").|
  @spec default_related_posts() :: String.t()
  def default_related_posts, do: @default_related_posts

  @public_listings ["publishing", "host", "host_with_archives"]
  @default_public_listing "publishing"

  @doc ~S|Who serves a group's public listing pages: "publishing" (this module), "host" (the bare listing path goes to the host's router) or "host_with_archives" (the category and tag archives too). Posts and feeds are always this module's.|
  @spec public_listings() :: [String.t()]
  def public_listings, do: @public_listings

  @doc ~S|Default public-listing owner ("publishing").|
  @spec default_public_listing() :: String.t()
  def default_public_listing, do: @default_public_listing

  @listing_layouts ["grid", "list", "minimal"]
  @default_listing_layout "grid"

  @doc ~S|Valid public-listing layouts: "grid" (card grid), "list" (thumbnail rows), or "minimal" (date — title lines, no images).|
  @spec listing_layouts() :: [String.t()]
  def listing_layouts, do: @listing_layouts

  @doc ~S|Default public-listing layout ("grid").|
  @spec default_listing_layout() :: String.t()
  def default_listing_layout, do: @default_listing_layout

  @notes_styles ["footnotes", "panel"]
  @default_notes_style "footnotes"

  @doc ~S|Valid author-note display styles: "footnotes" (numbered refs + a collected bottom section + hover popovers) or "panel" (clicking the phrase slides a right-side panel out with the note and its comments).|
  @spec notes_styles() :: [String.t()]
  def notes_styles, do: @notes_styles

  @doc ~S|Default author-note display style ("footnotes" — the original layout).|
  @spec default_notes_style() :: String.t()
  def default_notes_style, do: @default_notes_style

  @post_date_positions ["above", "below", "hidden"]
  @default_post_date_position "below"

  @doc ~S|Valid post-date positions relative to the title: "above", "below", or "hidden".|
  @spec post_date_positions() :: [String.t()]
  def post_date_positions, do: @post_date_positions

  @doc ~S|Default post-date position ("below" the title).|
  @spec default_post_date_position() :: String.t()
  def default_post_date_position, do: @default_post_date_position

  @post_widths ["narrow", "normal", "wide"]
  @default_post_width "normal"

  @doc ~S|Valid post-page content widths: "narrow", "normal", or "wide".|
  @spec post_widths() :: [String.t()]
  def post_widths, do: @post_widths

  @doc ~S|Default post-page content width ("normal").|
  @spec default_post_width() :: String.t()
  def default_post_width, do: @default_post_width

  # ---------------------------------------------------------------------------
  # Defaults
  # ---------------------------------------------------------------------------

  @default_mode "timestamp"
  @default_type "blog"
  @default_title "Untitled"

  @doc "Default group mode."
  @spec default_mode() :: String.t()
  def default_mode, do: @default_mode

  @doc "Default group type."
  @spec default_type() :: String.t()
  def default_type, do: @default_type

  @doc "Default title for posts without a title."
  @spec default_title() :: String.t()
  def default_title, do: @default_title

  # ---------------------------------------------------------------------------
  # Schema limits
  # ---------------------------------------------------------------------------

  @max_slug_length 500
  @max_title_length 500
  @max_language_code_length 10
  @max_group_name_length 255
  @max_group_slug_length 255

  @doc "Max length for post/content slugs."
  @spec max_slug_length() :: pos_integer()
  def max_slug_length, do: @max_slug_length

  @doc "Max length for content titles."
  @spec max_title_length() :: pos_integer()
  def max_title_length, do: @max_title_length

  @doc "Max length for language codes."
  @spec max_language_code_length() :: pos_integer()
  def max_language_code_length, do: @max_language_code_length

  @doc "Max length for group names."
  @spec max_group_name_length() :: pos_integer()
  def max_group_name_length, do: @max_group_name_length

  @doc "Max length for group slugs."
  @spec max_group_slug_length() :: pos_integer()
  def max_group_slug_length, do: @max_group_slug_length
end
