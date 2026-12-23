defmodule PhoenixKit.Modules.Publishing.Web.HTML do
  @moduledoc """
  HTML rendering functions for Publishing.Web.Controller.
  """
  use PhoenixKitWeb, :html
  use Gettext, backend: PhoenixKitPublishing.Gettext

  require Logger

  alias PhoenixKit.Config
  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Constants
  alias PhoenixKit.Modules.Publishing.LanguageHelpers
  alias PhoenixKit.Modules.Publishing.PostAccess
  alias PhoenixKit.Modules.Publishing.PublishingCategory
  alias PhoenixKit.Modules.Publishing.Renderer
  alias PhoenixKit.Modules.Publishing.Shared
  alias PhoenixKit.Modules.Publishing.SiteSettings
  alias PhoenixKit.Modules.Publishing.Web.CSP
  alias PhoenixKit.Modules.Storage
  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Date, as: UtilsDate

  @timestamp_modes Constants.timestamp_modes()

  @og_render_key "publishing_render_og_tags"
  @admin_edit_button_key "publishing_show_admin_edit_button"

  import PhoenixKitWeb.Components.LanguageSwitcher

  @doc """
  Renders the OpenGraph + Twitter Card meta tags for a public page from the
  `:og` map the controller builds.

  These are emitted in-page (inside the rendered body) so a social preview
  works out of the box even when the host's root layout doesn't render the
  forwarded `:og` assign in `<head>` — most host apps ship their own root
  layout. The same `:og` map is ALSO forwarded via `module_assigns`, so a host
  that does render it in `<head>` gets the strictly-correct placement; such a
  host disables the in-page copy via `publishing_render_og_tags` to avoid
  duplicate tags. Renders nothing when `:og` is absent (e.g. the groups index).

  Some scrapers read only `<head>`, so a host that owns its root layout
  should call this component there and turn the setting off:

      <head>
        <PhoenixKit.Modules.Publishing.Web.HTML.og_meta_tags og={assigns[:og]} />
      </head>
  """
  attr :og, :map, default: nil

  def og_meta_tags(assigns) do
    ~H"""
    <%= if @og && (@og[:title] || @og[:url]) do %>
      <meta property="og:type" content={@og[:type] || "article"} />
      <%= if @og[:title] do %>
        <meta property="og:title" content={@og[:title]} />
        <meta name="twitter:title" content={@og[:title]} />
      <% end %>
      <%= if @og[:description] do %>
        <meta name="description" content={@og[:description]} />
        <meta property="og:description" content={@og[:description]} />
        <meta name="twitter:description" content={@og[:description]} />
      <% end %>
      <%= if @og[:image] do %>
        <meta property="og:image" content={@og[:image]} />
        <meta name="twitter:image" content={@og[:image]} />
        <meta :if={@og[:image_type]} property="og:image:type" content={@og[:image_type]} />
        <meta :if={@og[:image_width]} property="og:image:width" content={@og[:image_width]} />
        <meta :if={@og[:image_height]} property="og:image:height" content={@og[:image_height]} />
      <% end %>
      <meta :if={@og[:url]} property="og:url" content={@og[:url]} />
      <meta :if={@og[:locale]} property="og:locale" content={@og[:locale]} />
      <meta property="og:site_name" content={SiteSettings.project_title()} />
      <meta
        name="twitter:card"
        content={if @og[:image], do: "summary_large_image", else: "summary"}
      />
    <% end %>
    """
  end

  # Whether to emit the in-page OG/Twitter tags. On by default; a host that
  # renders the forwarded `:og` assign in its own `<head>` flips this off from
  # /admin/settings/publishing so the tags aren't duplicated.
  defp og_tags_enabled? do
    Settings.get_boolean_setting(@og_render_key, true)
  rescue
    _ -> true
  end

  # Whether the in-page Edit button renders. Off by default: the Edit target is
  # handed to the host layout through `app_layout` regardless, so a layout that
  # renders it (e.g. in its account menu) already shows the entry; a host whose
  # layout does not turns the button on from /admin/settings/publishing. The
  # target itself is assigned (and permission-gated) by the controller; this
  # only decides the button.
  defp admin_edit_button?(assigns) do
    assigns[:admin_edit_url] != nil and
      Settings.get_boolean_setting(@admin_edit_button_key, false)
  end

  @doc """
  Whether group RSS feeds are served (`publishing_feeds_enabled`, default on).
  Read by the controller's feed branch and by the listing's autodiscovery link.
  """
  @spec feeds_enabled?() :: boolean()
  def feeds_enabled? do
    Settings.get_boolean_setting("publishing_feeds_enabled", true)
  rescue
    _ -> true
  end

  # Whether the post page emits the JSON-LD Article script (default on).
  # Invisible to readers; a host that builds its own structured data can
  # disable it site-wide.
  defp jsonld_enabled? do
    Settings.get_boolean_setting("publishing_render_jsonld", true)
  rescue
    _ -> true
  end

  @doc """
  Renders the JSON-LD `Article` structured-data script for a post page, built
  from the same `:og` map the meta tags use (title/description/image/url are
  already override- and plugin-refined there) plus the post's publish date and
  its author: a `Person` named by the post's `author` custom field, else the
  site as an `Organization`.
  Rendered in-page for the same reason as the OG tags: search engines read
  body placement, and the host owns `<head>`.
  """
  attr :og, :map, default: nil
  attr :post, :map, required: true
  attr :language, :string, required: true

  def jsonld_script(assigns) do
    data = article_jsonld(assigns.og, assigns.post, assigns.language)
    assigns = assign(assigns, :json, data && script_safe_json(data))

    ~H"""
    <script :if={@json} type="application/ld+json">
      <%= Phoenix.HTML.raw(@json) %>
    </script>
    """
  end

  # `<`, `>` and `&` as unicode escapes (they occur only inside the strings of
  # encoded JSON), so no value can smuggle a closing script tag and break out of
  # the element; U+2028 and U+2029 likewise, and `/` as `\/`.
  defp script_safe_json(data) do
    data
    |> JSON.encode!()
    |> String.replace(["<", ">", "&", "/", "\u2028", "\u2029"], fn
      "/" -> "\\/"
      <<char::utf8>> -> "\\u" <> (char |> Integer.to_string(16) |> String.pad_leading(4, "0"))
    end)
  end

  defp article_jsonld(og, post, language) do
    if og && og[:title] do
      %{
        "@context" => "https://schema.org",
        "@type" => "Article",
        "headline" => og[:title],
        "inLanguage" => language
      }
      |> maybe_put_jsonld("description", og[:description])
      |> maybe_put_jsonld("image", og[:image])
      |> maybe_put_jsonld("mainEntityOfPage", og[:url])
      |> maybe_put_jsonld("datePublished", jsonld_date_published(post))
      |> maybe_put_jsonld("author", jsonld_author(post))
      |> maybe_put_jsonld("publisher", %{
        "@type" => "Organization",
        "name" => SiteSettings.project_title()
      })
    end
  end

  # The post's own "author" custom field names a person; without one the
  # site is the author, as it is the publisher. Never the account that wrote
  # the post: that is an admin's identity, not a byline.
  defp jsonld_author(post) do
    case get_in(post, [:metadata, :custom_fields, "author"]) do
      name when is_binary(name) and name != "" -> %{"@type" => "Person", "name" => name}
      _ -> %{"@type" => "Organization", "name" => SiteSettings.project_title()}
    end
  end

  # The effective publish date, matching the feed/listing notion: post_date for
  # timestamp-mode posts, the version's published_at otherwise. Safe access —
  # a post map may lack either field.
  defp jsonld_date_published(post) do
    case post[:date] do
      %Date{} = date -> Date.to_iso8601(date)
      _ -> get_in(post, [:metadata, :published_at])
    end
  end

  defp maybe_put_jsonld(map, _key, nil), do: map
  defp maybe_put_jsonld(map, _key, ""), do: map
  defp maybe_put_jsonld(map, key, value), do: Map.put(map, key, value)

  # ===========================================================================
  # Scroll navigation (per-group). Additive visuals only — never replaces native
  # scroll, so keyboard/touch/screen-reader behaviour stays intact. See
  # dev_docs/research/2026-07-16-custom-scrollbars-accessibility.md.
  # ===========================================================================

  @doc """
  Emits a `<style>` that recolors the page's native scrollbar to the daisyUI
  theme when the group opts into "branded"/"thin". "default" renders nothing
  (the browser's native bar is untouched). Only recolors/resizes the real
  scrollbar — scrolling stays native.
  """
  attr :style, :string, default: "default"

  def scrollbar_style_tag(assigns) do
    ~H"""
    {Phoenix.HTML.raw(scrollbar_style_html(@style))}
    """
  end

  defp scrollbar_style_html(style) when style in ["branded", "thin"] do
    width = if style == "thin", do: "9px", else: "14px"
    thin = if style == "thin", do: "scrollbar-width: thin;", else: ""

    """
    <style#{CSP.attr(:style)}>
    :root {
      scrollbar-color: var(--color-primary, #6b7280) var(--color-base-300, #d1d5db);
      #{thin}
    }
    ::-webkit-scrollbar { width: #{width}; height: #{width}; }
    ::-webkit-scrollbar-track { background: var(--color-base-200, #e5e7eb); }
    ::-webkit-scrollbar-thumb {
      background: var(--color-primary, #6b7280);
      border-radius: 9999px;
      border: 3px solid var(--color-base-200, #e5e7eb);
    }
    </style>
    """
  end

  defp scrollbar_style_html(_style), do: ""

  @doc """
  Renders a thin reading-progress bar fixed to the top of the viewport that
  fills as the reader scrolls the article. Decorative (`aria-hidden`), pointer
  transparent, and honors `prefers-reduced-motion`.
  """
  attr :enabled, :boolean, default: false

  def reading_progress(assigns) do
    ~H"""
    <%= if @enabled do %>
      <div class="pk-reading-progress" aria-hidden="true">
        <div class="pk-reading-progress__bar" id="pk-progress-bar"></div>
      </div>
      <style nonce={CSP.nonce(:style)}>
        <%= Phoenix.HTML.raw(reading_progress_css()) %>
      </style>
      <script nonce={CSP.nonce(:script)}>
        <%= Phoenix.HTML.raw(reading_progress_js()) %>
      </script>
    <% end %>
    """
  end

  defp reading_progress_css do
    """
    .pk-reading-progress { position: fixed; top: 0; left: 0; right: 0; height: 3px; z-index: 60; pointer-events: none; background: transparent; }
    .pk-reading-progress__bar { height: 100%; width: 0; background: var(--color-primary, #6b7280); transition: width .1s linear; }
    @media (prefers-reduced-motion: reduce) { .pk-reading-progress__bar { transition: none; } }
    """
  end

  defp reading_progress_js do
    """
    (function () {
      if (window.__pkReadingProgress) return;
      window.__pkReadingProgress = true;
      function update() {
        var bar = document.getElementById('pk-progress-bar');
        if (!bar) return;
        var doc = document.documentElement;
        var max = doc.scrollHeight - doc.clientHeight;
        var pct = max > 0 ? (doc.scrollTop / max) * 100 : 0;
        bar.style.width = pct + '%';
      }
      window.addEventListener('scroll', update, { passive: true });
      window.addEventListener('resize', update, { passive: true });
      if (document.readyState !== 'loading') update();
      else document.addEventListener('DOMContentLoaded', update);
    })();
    """
  end

  @doc """
  The post page's spoilers (`||text||`, `Renderer.render_spoilers/1`) as
  buttons: each is made focusable, and a click, a tap, Enter or Space opens
  or closes it (`aria-expanded`, which its classes read). Without the script
  a spoiler still opens on hover.
  """
  def spoiler_toggle(assigns) do
    ~H"""
    <script nonce={CSP.nonce(:script)}>
      <%= Phoenix.HTML.raw(spoiler_toggle_js()) %>
    </script>
    """
  end

  defp spoiler_toggle_js do
    """
    (function () {
      if (window.__pkSpoilers) return;
      window.__pkSpoilers = true;
      function arm() {
        var all = document.querySelectorAll('.pk-spoiler');
        for (var i = 0; i < all.length; i++) {
          if (!all[i].hasAttribute('tabindex')) all[i].setAttribute('tabindex', '0');
        }
      }
      function toggle(el) {
        el.setAttribute('aria-expanded', el.getAttribute('aria-expanded') === 'true' ? 'false' : 'true');
      }
      document.addEventListener('click', function (e) {
        var el = e.target.closest && e.target.closest('.pk-spoiler');
        if (el) toggle(el);
      });
      document.addEventListener('keydown', function (e) {
        var el = e.target.closest && e.target.closest('.pk-spoiler');
        if (el && (e.key === 'Enter' || e.key === ' ')) { e.preventDefault(); toggle(el); }
      });
      if (document.readyState !== 'loading') arm();
      else document.addEventListener('DOMContentLoaded', arm);
    })();
    """
  end

  @doc """
  Renders a slim heading-anchor rail on post pages: a fixed side rail with a
  tick per `<h2>/<h3>/<h4>` in the article; hover reveals the heading text,
  click smooth-scrolls to it, and the current section is highlighted as you
  scroll. Built client-side (assigns heading ids in the browser, so the cached
  render pipeline is untouched) as a real `<nav>` of links — keyboard and
  screen-reader accessible. Hidden on narrow screens; honors reduced-motion.
  """
  attr :enabled, :boolean, default: false

  def reading_headings(assigns) do
    ~H"""
    <%= if @enabled do %>
      <div id="pk-headings-config" data-label={gettext("On this page")} hidden></div>
      <style nonce={CSP.nonce(:style)}>
        <%= Phoenix.HTML.raw(reading_headings_css()) %>
      </style>
      <script nonce={CSP.nonce(:script)}>
        <%= Phoenix.HTML.raw(reading_headings_js()) %>
      </script>
    <% end %>
    """
  end

  @doc """
  Drives `<Gallery motion="scroll">` where the browser has no scroll-driven
  animations.

  The gallery expresses scroll-linking in pure CSS (`animation-timeline`), and
  that is the real implementation — this does nothing at all where it works.
  But support is only around 84% of browsers: Firefox has it from 156, Safari
  from 26. Everywhere else the `@supports` gate falls through to the drift
  animation, which is a perfectly good gallery but silently not the feature
  that was asked for.

  So this is enhancement in the strict sense: no JS still gives you a turning
  helix, a modern browser gives you the CSS one, and only the gap in between
  is filled here.

  It works by pausing the drift animations and setting their `currentTime`
  from scroll position rather than re-implementing the geometry. Every card's
  phase already lives in its own negative delay, so a single virtual clock
  driven by scroll reproduces the exact arrangement CSS would have produced —
  there is no second copy of the maths to drift out of step with the first.
  """
  def helix_scroll_fallback(assigns) do
    ~H"""
    <script nonce={CSP.nonce(:script)}>
      <%= Phoenix.HTML.raw(helix_scroll_fallback_script()) %>
    </script>
    """
  end

  defp helix_scroll_fallback_script do
    ~S"""
    (function () {
      if (window.__pkHelixScroll) return;
      window.__pkHelixScroll = true;

      function init() {
        // Where the CSS works, leave it entirely alone.
        if (window.CSS && CSS.supports && CSS.supports('animation-timeline: view()')) return;

        var figures = document.querySelectorAll('.pk-helix--scroll');
        if (!figures.length) return;
        if (window.matchMedia('(prefers-reduced-motion: reduce)').matches) return;

        var scenes = [];
        figures.forEach(function (fig) {
          var anims = [];
          fig.querySelectorAll('.pk-helix__card').forEach(function (card) {
            var list = card.getAnimations ? card.getAnimations({ subtree: true }) : [];
            list.forEach(function (a) {
              try { a.pause(); } catch (e) { return; }
              anims.push(a);
            });
          });
          if (!anims.length) return;

          // One virtual clock for the whole gallery: the cards' own delays
          // supply their phase, exactly as they do when it runs on time.
          var span = 0;
          anims.forEach(function (a) {
            var t = a.effect && a.effect.getTiming ? a.effect.getTiming().duration : 0;
            if (typeof t === 'number' && t > span) span = t;
          });
          if (!span) return;
          scenes.push({ el: fig, anims: anims, span: span });
        });
        if (!scenes.length) return;

        var ticking = false;
        function apply() {
          ticking = false;
          var vh = window.innerHeight || document.documentElement.clientHeight;
          scenes.forEach(function (s) {
            var r = s.el.getBoundingClientRect();
            // 0 as the figure's top edge reaches the bottom of the viewport,
            // 1 as its bottom edge leaves the top — the same span the CSS
            // `cover` range describes.
            var total = r.height + vh;
            var p = total > 0 ? (vh - r.top) / total : 0;
            p = p < 0 ? 0 : p > 1 ? 1 : p;
            var t = p * s.span;
            s.anims.forEach(function (a) {
              try { a.currentTime = t; } catch (e) {}
            });
          });
        }
        function onScroll() {
          if (ticking) return;
          ticking = true;
          window.requestAnimationFrame(apply);
        }

        window.addEventListener('scroll', onScroll, { passive: true });
        window.addEventListener('resize', onScroll, { passive: true });
        apply();
      }

      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', init);
      } else {
        init();
      }
    })();
    """
  end

  defp reading_headings_css do
    ~S"""
    .pk-heading-rail { position: fixed; top: 6vh; right: .5rem; height: 88vh; z-index: 40; }
    @media (max-width: 1024px) { .pk-heading-rail { display: none; } }
    .pk-heading-rail__item { position: absolute; right: 0; transform: translateY(-50%); display: flex; align-items: center; justify-content: flex-end; gap: .5rem; text-decoration: none; padding: .35rem .5rem; border-radius: 9999px; transition: background-color .15s ease; }
    .pk-heading-rail__tick { display: block; width: .5rem; height: .5rem; border-radius: 9999px; background: var(--color-base-content, #9ca3af); opacity: .45; transition: transform .15s ease, background-color .15s ease, opacity .15s ease; }
    .pk-heading-rail__item--h3 .pk-heading-rail__tick { width: .4rem; height: .4rem; }
    .pk-heading-rail__item--h4 .pk-heading-rail__tick { width: .3rem; height: .3rem; }
    .pk-heading-rail__label { font-size: .72rem; line-height: 1.2; color: var(--color-base-content, #1f2937); background: var(--color-base-100, #fff); padding: .2rem .45rem; border-radius: .3rem; box-shadow: 0 1px 4px rgba(0,0,0,.18); white-space: nowrap; max-width: 16rem; overflow: hidden; text-overflow: ellipsis; opacity: 0; transform: translateX(.25rem); transition: opacity .15s ease, transform .15s ease; pointer-events: none; }
    .pk-heading-rail__item:hover { background-color: var(--color-base-200, #e5e7eb); z-index: 2; }
    .pk-heading-rail__item.is-current { z-index: 1; }
    .pk-heading-rail__item:hover .pk-heading-rail__tick, .pk-heading-rail__item.is-current .pk-heading-rail__tick { opacity: 1; background: var(--color-primary, #4f46e5); transform: scale(1.6); }
    .pk-heading-rail__item:hover .pk-heading-rail__label, .pk-heading-rail__item.is-current .pk-heading-rail__label, .pk-heading-rail__item:focus-visible .pk-heading-rail__label { opacity: 1; transform: translateX(0); }
    .pk-heading-rail__item:focus-visible { outline: 2px solid var(--color-primary, #4f46e5); outline-offset: 1px; }
    @keyframes pk-heading-flash { 0% { box-shadow: 0 0 0 0 var(--color-primary, #4f46e5); } 30% { box-shadow: 0 0 0 6px var(--color-primary, #4f46e5); } 100% { box-shadow: 0 0 0 0 rgba(0,0,0,0); } }
    .pk-heading-flash { animation: pk-heading-flash 1.2s ease-out 1; border-radius: .25rem; }
    @media (prefers-reduced-motion: reduce) { .pk-heading-flash { animation: none; outline: 2px solid var(--color-primary, #4f46e5); } }
    """
  end

  defp reading_headings_js do
    ~S"""
    (function () {
      if (window.__pkHeadingRail) return;
      window.__pkHeadingRail = true;
      function slugify(t) { return (t || '').toLowerCase().trim().replace(/[^\w\s-]/g, '').replace(/\s+/g, '-').slice(0, 60) || 'section'; }
      function init() {
        var container = document.querySelector('.post-container');
        if (!container) return;
        var heads = Array.prototype.slice.call(container.querySelectorAll('h2, h3, h4'));
        if (heads.length < 2) return;
        var reduce = window.matchMedia('(prefers-reduced-motion: reduce)').matches;
        var cfg = document.getElementById('pk-headings-config');
        var nav = document.createElement('nav');
        nav.className = 'pk-heading-rail';
        nav.setAttribute('aria-label', (cfg && cfg.getAttribute('data-label')) || 'On this page');
        var items = {}, ids = [];
        heads.forEach(function (h) {
          if (!h.id) { var base = slugify(h.textContent), s = base, i = 1; while (document.getElementById(s)) { s = base + '-' + (i++); } h.id = s; }
          var a = document.createElement('a');
          a.href = '#' + h.id;
          a.className = 'pk-heading-rail__item pk-heading-rail__item--' + h.tagName.toLowerCase();
          a.setAttribute('data-target', h.id);
          var label = document.createElement('span'); label.className = 'pk-heading-rail__label'; label.textContent = (h.textContent || '').trim();
          var tick = document.createElement('span'); tick.className = 'pk-heading-rail__tick';
          a.appendChild(label); a.appendChild(tick);
          nav.appendChild(a); items[h.id] = a; ids.push(h.id);
        });
        document.body.appendChild(nav);

        // Position each dot at the vertical fraction where its heading sits in the
        // document — same as the timeline rail — so the marks track the content
        // instead of floating in a centered stack.
        function position() {
          var docH = document.documentElement.scrollHeight || 1;
          var railH = nav.clientHeight || Math.round(window.innerHeight * 0.88);
          var arr = heads.map(function (h) {
            var mid = h.getBoundingClientRect().top + window.scrollY + h.offsetHeight / 2;
            return { id: h.id, pos: Math.max(0, Math.min(1, mid / docH)) * railH };
          });
          var minGap = 14;
          for (var i = 1; i < arr.length; i++) {
            if (arr[i].pos < arr[i - 1].pos + minGap) arr[i].pos = arr[i - 1].pos + minGap;
          }
          var over = arr.length ? arr[arr.length - 1].pos - railH : 0;
          if (over > 0) arr.forEach(function (p) { p.pos = Math.max(0, p.pos - over); });
          arr.forEach(function (p) { items[p.id].style.top = p.pos + 'px'; });
        }

        nav.addEventListener('click', function (e) {
          var a = e.target.closest('.pk-heading-rail__item'); if (!a) return;
          e.preventDefault();
          var id = a.getAttribute('data-target');
          var el = document.getElementById(id);
          if (el) {
            el.scrollIntoView({ behavior: reduce ? 'auto' : 'smooth', block: 'start' });
            try { history.replaceState(null, '', '#' + id); } catch (err) {}
            setTimeout(function () {
              el.classList.remove('pk-heading-flash'); void el.offsetWidth; el.classList.add('pk-heading-flash');
              setTimeout(function () { el.classList.remove('pk-heading-flash'); }, 1300);
            }, reduce ? 0 : 400);
          }
        });

        // Current heading tracks scroll position, matching the listing timeline rail:
        // a reference line runs from the top of the viewport (scrolled to top) to the
        // bottom (scrolled to bottom), and the heading whose midpoint sits nearest that
        // line is emphasized. This ties the highlight to % scrolled rather than to
        // whichever heading last crossed a fixed top line — so the last heading lights
        // up when you reach the very bottom, even if it never passes the top of the page.
        function refresh() {
          var maxScroll = document.documentElement.scrollHeight - window.innerHeight;
          var pct = maxScroll > 0 ? Math.min(1, Math.max(0, window.scrollY / maxScroll)) : 0;
          var refY = pct * window.innerHeight;
          var current = null, best = Infinity;
          heads.forEach(function (h) {
            var r = h.getBoundingClientRect();
            var dist = Math.abs(r.top + r.height / 2 - refY);
            if (dist < best) { best = dist; current = h.id; }
          });
          ids.forEach(function (id) { items[id].classList.toggle('is-current', id === current); });
        }

        // Hide the whole rail when the page is short enough that there's no
        // scrollbar — a jump-to-heading rail is pointless with nothing to scroll.
        // Re-checked on load/resize since late images can make a short page scroll.
        function updateVisibility() {
          var d = document.documentElement;
          nav.style.display = d.scrollHeight > d.clientHeight + 4 ? '' : 'none';
        }

        position(); refresh(); updateVisibility();
        var pkTick = false;
        window.addEventListener('scroll', function () {
          if (pkTick) return;
          pkTick = true;
          requestAnimationFrame(function () { refresh(); pkTick = false; });
        }, { passive: true });
        window.addEventListener('resize', function () { position(); refresh(); updateVisibility(); }, { passive: true });
        window.addEventListener('load', function () { position(); refresh(); updateVisibility(); });
        setTimeout(function () { position(); refresh(); updateVisibility(); }, 600);
      }
      if (document.readyState !== 'loading') init();
      else document.addEventListener('DOMContentLoaded', init);
    })();
    """
  end

  @doc """
  Renders a date-timeline rail on the group listing: a fixed side rail with a
  marker per distinct year found across the rendered post cards (which carry a
  `data-post-date`); click a year to smooth-scroll to its first post, and the
  current year highlights as you scroll. Only appears when 2+ years are present.
  Built client-side as an accessible `<nav>` of links; hidden on narrow screens.
  """
  attr :enabled, :boolean, default: false
  attr :granularity, :string, default: "auto"

  def scroll_timeline(assigns) do
    # The rail is built client-side, so its month labels + aria-label ride the
    # config element — otherwise they'd be hardcoded English inside the static
    # JS string on otherwise fully-localized public pages.
    assigns =
      assign(assigns, :months_json, JSON.encode!(translated_abbreviated_month_names()))

    ~H"""
    <%= if @enabled do %>
      <div
        id="pk-timeline-config"
        data-granularity={@granularity}
        data-months={@months_json}
        data-label={gettext("Jump to date")}
        hidden
      >
      </div>
      <style nonce={CSP.nonce(:style)}>
        <%= Phoenix.HTML.raw(scroll_timeline_css()) %>
      </style>
      <script nonce={CSP.nonce(:script)}>
        <%= Phoenix.HTML.raw(scroll_timeline_js()) %>
      </script>
    <% end %>
    """
  end

  defp scroll_timeline_css do
    ~S"""
    .pk-timeline-rail { position: fixed; top: 6vh; right: .5rem; height: 88vh; z-index: 40; }
    @media (max-width: 1024px) { .pk-timeline-rail { display: none; } }
    .pk-timeline-rail__item { position: absolute; right: 0; transform: translateY(-50%); display: flex; align-items: center; justify-content: flex-end; gap: .5rem; text-decoration: none; font-size: .7rem; line-height: 1; color: var(--color-base-content, #6b7280); opacity: .5; padding: .35rem .6rem; border-radius: 9999px; transition: color .15s ease, opacity .15s ease, background-color .15s ease; }
    .pk-timeline-rail__label { font-variant-numeric: tabular-nums; white-space: nowrap; transition: all .15s ease; }
    .pk-timeline-rail__tick { display: block; width: .5rem; height: .5rem; border-radius: 9999px; background: var(--color-base-content, #9ca3af); opacity: .5; transition: transform .15s ease, background-color .15s ease, opacity .15s ease; }
    .pk-timeline-rail__item.is-active { opacity: 1; color: var(--color-base-content, #111827); font-weight: 600; }
    .pk-timeline-rail__item.is-active .pk-timeline-rail__tick { background: var(--color-primary, #4f46e5); opacity: 1; transform: scale(1.4); }
    .pk-timeline-rail__item:hover { opacity: 1; background-color: var(--color-base-200, #e5e7eb); z-index: 2; }
    .pk-timeline-rail__item:hover .pk-timeline-rail__label { font-weight: 700; font-size: .84rem; }
    .pk-timeline-rail__item:hover .pk-timeline-rail__tick { background: var(--color-primary, #4f46e5); opacity: 1; transform: scale(2); }
    .pk-timeline-rail__item:focus-visible { outline: 2px solid var(--color-primary, #4f46e5); outline-offset: 1px; }
    .pk-timeline-rail--dense .pk-timeline-rail__item { padding: .2rem .5rem; }
    .pk-timeline-rail--dense .pk-timeline-rail__label { max-width: 0; opacity: 0; overflow: hidden; }
    .pk-timeline-rail--dense .pk-timeline-rail__item:hover .pk-timeline-rail__label { max-width: 12rem; opacity: 1; }
    .pk-timeline-rail__item.is-current { opacity: 1; color: var(--color-base-content, #111827); font-weight: 600; z-index: 1; }
    .pk-timeline-rail--dense .pk-timeline-rail__item.is-current { background-color: var(--color-base-200, #e5e7eb); }
    .pk-timeline-rail--dense .pk-timeline-rail__item.is-current .pk-timeline-rail__label { max-width: 12rem; opacity: 1; }
    @keyframes pk-timeline-flash { 0% { box-shadow: 0 0 0 0 var(--color-primary, #4f46e5); } 30% { box-shadow: 0 0 0 4px var(--color-primary, #4f46e5); } 100% { box-shadow: 0 0 0 0 rgba(0,0,0,0); } }
    .pk-timeline-flash { animation: pk-timeline-flash 1.2s ease-out 1; }
    @media (prefers-reduced-motion: reduce) { .pk-timeline-flash { animation: none; outline: 2px solid var(--color-primary, #4f46e5); } }
    """
  end

  defp scroll_timeline_js do
    ~S"""
    (function () {
      if (window.__pkTimelineRail) return;
      window.__pkTimelineRail = true;
      var MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
      function parts(el) {
        var d = el.getAttribute('data-post-date') || '';
        var m = d.match(/(\d{4})-(\d{2})-(\d{2})/) || d.match(/(\d{4})-(\d{2})/) || d.match(/(\d{4})/);
        return m ? { y: m[1], mo: m[2] || null, d: m[3] || null } : null;
      }
      function keyOf(el, gran) {
        var p = parts(el); if (!p) return null;
        if (gran === 'day' && p.d) return p.y + '-' + p.mo + '-' + p.d;
        if ((gran === 'month' || gran === 'day') && p.mo) return p.y + '-' + p.mo;
        return p.y;
      }
      function labelOf(key, gran) {
        var s = key.split('-');
        if (gran === 'day' && s.length === 3) return parseInt(s[2], 10) + ' ' + MONTHS[parseInt(s[1], 10) - 1] + " '" + s[0].slice(2);
        if (s.length >= 2) return MONTHS[parseInt(s[1], 10) - 1] + ' ' + s[0];
        return s[0];
      }
      // "auto": pick the resolution that fits the posts' date span — a wide range
      // reads best by year, a few months by month, a short burst by day.
      function autoGran(cards) {
        var times = [];
        cards.forEach(function (c) {
          var p = parts(c); if (!p) return;
          times.push(new Date(p.y + '-' + (p.mo || '01') + '-' + (p.d || '01') + 'T00:00:00').getTime());
        });
        if (times.length < 2) return 'year';
        var days = (Math.max.apply(null, times) - Math.min.apply(null, times)) / 86400000;
        if (days > 730) return 'year';
        if (days > 90) return 'month';
        return 'day';
      }
      function init() {
        var cfg = document.getElementById('pk-timeline-config');
        var gran = (cfg && cfg.getAttribute('data-granularity')) || 'year';
        try {
          var m = cfg && JSON.parse(cfg.getAttribute('data-months') || 'null');
          if (m && m.length === 12) MONTHS = m;
        } catch (err) {}
        var container = document.querySelector('.group-index-container');
        if (!container) return;
        var cards = Array.prototype.slice.call(container.querySelectorAll('[data-post-date]'));
        if (!cards.length) return;
        if (gran === 'auto') gran = autoGran(cards);
        var keys = [], firstOf = {};
        cards.forEach(function (c) { var k = keyOf(c, gran); if (!k) return; if (!(k in firstOf)) { firstOf[k] = c; keys.push(k); } });
        if (keys.length < 2) return;
        keys.sort(function (a, b) { return a < b ? 1 : (a > b ? -1 : 0); });
        var reduce = window.matchMedia('(prefers-reduced-motion: reduce)').matches;
        var nav = document.createElement('nav');
        nav.className = 'pk-timeline-rail' + (keys.length > 24 ? ' pk-timeline-rail--dense' : '');
        nav.setAttribute('aria-label', (cfg && cfg.getAttribute('data-label')) || 'Jump to date');
        var items = {};
        keys.forEach(function (k) {
          var c = firstOf[k]; if (!c.id) c.id = 'pk-t-' + k.replace(/[^0-9]/g, '');
          var a = document.createElement('a');
          a.href = '#' + c.id; a.className = 'pk-timeline-rail__item'; a.setAttribute('data-key', k);
          var label = document.createElement('span'); label.className = 'pk-timeline-rail__label'; label.textContent = labelOf(k, gran);
          var tick = document.createElement('span'); tick.className = 'pk-timeline-rail__tick';
          a.appendChild(label); a.appendChild(tick);
          nav.appendChild(a); items[k] = a;
        });
        document.body.appendChild(nav);

        // Position each marker at the vertical fraction where that year's first
        // post actually sits in the document, so the rail tracks the content:
        // empty above the featured band, pressed toward wherever the dated grid
        // is, and shifting up if a footer/comments push the grid higher. A min-gap
        // keeps years that share a grid row from overlapping.
        function position() {
          var docH = document.documentElement.scrollHeight || 1;
          var railH = nav.clientHeight || Math.round(window.innerHeight * 0.88);
          var arr = keys.map(function (k) {
            var c = firstOf[k];
            var mid = c.getBoundingClientRect().top + window.scrollY + c.offsetHeight / 2;
            return { k: k, pos: Math.max(0, Math.min(1, mid / docH)) * railH };
          });
          // Order markers by where their post actually sits on the page, not by
          // the (newest-first) key sort — otherwise an "oldest first" listing,
          // which renders oldest-at-top, feeds descending positions into the
          // min-gap and clamp passes below and stacks every marker together.
          arr.sort(function (a, b) { return a.pos - b.pos; });
          var minGap = nav.classList.contains('pk-timeline-rail--dense') ? 14 : 24;
          for (var i = 1; i < arr.length; i++) {
            if (arr[i].pos < arr[i - 1].pos + minGap) arr[i].pos = arr[i - 1].pos + minGap;
          }
          var over = arr.length ? arr[arr.length - 1].pos - railH : 0;
          if (over > 0) arr.forEach(function (p) { p.pos = Math.max(0, p.pos - over); });
          arr.forEach(function (p) { items[p.k].style.top = p.pos + 'px'; });
        }

        nav.addEventListener('click', function (e) {
          var a = e.target.closest('.pk-timeline-rail__item'); if (!a) return;
          e.preventDefault();
          var k = a.getAttribute('data-key');
          var el = document.getElementById(a.getAttribute('href').slice(1));
          if (el) el.scrollIntoView({ behavior: reduce ? 'auto' : 'smooth', block: 'start' });
          setTimeout(function () {
            cards.forEach(function (c) {
              if (keyOf(c, gran) === k) {
                c.classList.remove('pk-timeline-flash'); void c.offsetWidth; c.classList.add('pk-timeline-flash');
                setTimeout(function () { c.classList.remove('pk-timeline-flash'); }, 1300);
              }
            });
          }, reduce ? 0 : 400);
        });
        // Highlight the whole range of years whose posts are currently on screen,
        // not just one — so scrolling lights up every visible year at once.
        var visible = {};
        function refresh() {
          var active = {};
          cards.forEach(function (c) { if (visible[c.__pkId]) { var k = keyOf(c, gran); if (k) active[k] = true; } });
          // Current period tracks scroll position: a reference line runs from the
          // top of the viewport (scrolled to top) to the bottom (scrolled to bottom),
          // and the period whose post sits nearest that line is emphasized — so the
          // last date lights up when you reach the very bottom.
          var maxScroll = document.documentElement.scrollHeight - window.innerHeight;
          var pct = maxScroll > 0 ? Math.min(1, Math.max(0, window.scrollY / maxScroll)) : 0;
          var refY = pct * window.innerHeight;
          var current = null, best = Infinity;
          keys.forEach(function (k) {
            var r = firstOf[k].getBoundingClientRect();
            var dist = Math.abs(r.top + r.height / 2 - refY);
            if (dist < best) { best = dist; current = k; }
          });
          keys.forEach(function (k) {
            items[k].classList.toggle('is-active', !!active[k]);
            items[k].classList.toggle('is-current', k === current);
          });
        }
        if ('IntersectionObserver' in window) {
          cards.forEach(function (c, i) { c.__pkId = 'c' + i; });
          var obs = new IntersectionObserver(function (entries) {
            entries.forEach(function (en) { visible[en.target.__pkId] = en.isIntersecting; });
            refresh();
          }, { threshold: 0 });
          cards.forEach(function (c) { obs.observe(c); });
        }

        refresh();
        var pkTick = false;
        window.addEventListener('scroll', function () {
          if (pkTick) return;
          pkTick = true;
          requestAnimationFrame(function () { refresh(); pkTick = false; });
        }, { passive: true });

        position();
        window.addEventListener('resize', function () { position(); refresh(); }, { passive: true });
        window.addEventListener('load', function () { position(); refresh(); });
        setTimeout(function () { position(); refresh(); }, 600);
      }
      if (document.readyState !== 'loading') init();
      else document.addEventListener('DOMContentLoaded', init);
    })();
    """
  end

  def index(assigns) do
    ~H"""
    <PhoenixKitWeb.Components.LayoutWrapper.app_layout
      flash={@flash}
      page_title={@page_title}
      current_path={@conn.request_path}
      phoenix_kit_current_scope={assigns[:phoenix_kit_current_scope]}
      admin_edit_url={assigns[:admin_edit_url]}
      admin_edit_label={assigns[:admin_edit_label]}
      module_assigns={
        %{
          phoenix_kit_publishing_translations: assigns[:phoenix_kit_publishing_translations],
          og: assigns[:og]
        }
      }
    >
      <.og_meta_tags :if={og_tags_enabled?()} og={assigns[:og]} />
      <%!-- Feed autodiscovery — body placement for the same reason as the OG
        tags (the host owns <head>); feed readers scan the whole document. --%>
      <%!-- On a category/tag archive the advertised feed is the ARCHIVE's
        feed, not the group's — a reader subscribing from /blog/category/x
        expects that category's items. --%>
      <link
        :if={feeds_enabled?() && assigns[:group]}
        rel="alternate"
        type="application/rss+xml"
        title={Publishing.translated_group_name(@group, @current_language)}
        href={
          feed_path(
            @current_language,
            @group["slug"],
            assigns[:term_filter] && {@term_filter.type, @term_filter.value}
          )
        }
      />
      <.scrollbar_style_tag style={(assigns[:group] && @group["scrollbar_style"]) || "default"} />
      <.scroll_timeline
        enabled={(assigns[:group] && @group["scroll_timeline_enabled"]) || false}
        granularity={(assigns[:group] && @group["scroll_timeline_granularity"]) || "auto"}
      />
      <%!-- `wrap-anywhere`: names, titles, excerpts and the echoed search are
        user text; a single very long word must break instead of widening
        the page (inherited by everything below). --%>
      <div class="group-index-container max-w-6xl mx-auto px-6 py-8 wrap-anywhere">
        <%!-- Breadcrumb Navigation (gated on the group's show_breadcrumbs setting) --%>
        <%= if (assigns[:group] && @group["show_breadcrumbs"]) do %>
          <div class="breadcrumbs text-sm mb-6">
            <ul>
              <%= for breadcrumb <- @breadcrumbs do %>
                <li class="min-w-0">
                  <%= if breadcrumb.url do %>
                    <.link
                      navigate={breadcrumb.url}
                      class="block max-w-48 truncate sm:max-w-xs"
                      title={breadcrumb.label}
                    >
                      {breadcrumb.label}
                    </.link>
                  <% else %>
                    <span class="block max-w-48 truncate sm:max-w-xs" title={breadcrumb.label}>
                      {breadcrumb.label}
                    </span>
                  <% end %>
                </li>
              <% end %>
            </ul>
          </div>
        <% end %>
        <%!-- Group Header --%>
        <header class="mb-8">
          <div class="flex flex-wrap items-start justify-between gap-4">
            <div class="min-w-0">
              <h1 class="text-2xl sm:text-4xl font-bold mb-2 wrap-anywhere" data-group-name>
                {Publishing.translated_group_name(@group, @current_language)}
              </h1>
              <p
                :if={assigns[:group] && @group["show_post_count"]}
                class="text-base sm:text-lg text-base-content/70"
              >
                {ngettext("%{count} post", "%{count} posts", @total_count)}
              </p>
            </div>
            <%!-- Admin Edit Button --%>
            <%= if admin_edit_button?(assigns) do %>
              <a href={@admin_edit_url} class="btn btn-sm btn-outline gap-2">
                <.icon name="hero-pencil-square" class="w-4 h-4" />
                {@admin_edit_label || gettext("Edit")}
              </a>
            <% end %>
          </div>
          <%!-- Language Switcher (gated on `publishing_show_language_switcher` —
            disable when the host renders its own switcher in the layout). --%>
          <%= if assigns[:show_language_switcher] != false and length(@translations) > 1 do %>
            <div class="mt-4">
              <.language_switcher
                languages={build_public_translations(@translations, @current_language)}
                current_language={public_current_language(@translations, @current_language)}
                show_status={false}
                size={:sm}
              />
            </div>
          <% end %>
          <%!-- Search (gated on the group's search_enabled setting). Plain GET
            form — dead views, works without JS; the controller reads ?q=. --%>
          <form
            :if={assigns[:group] && @group["search_enabled"]}
            method="get"
            action={group_listing_path(@current_language, @group["slug"])}
            class="mt-4 flex max-w-md items-center gap-2"
          >
            <label class="input input-sm flex flex-1 items-center gap-2">
              <.icon name="hero-magnifying-glass" class="w-4 h-4 opacity-50" />
              <input
                type="search"
                name="q"
                value={assigns[:search_query]}
                placeholder={gettext("Search posts…")}
                class="grow"
                maxlength="100"
              />
            </label>
            <button type="submit" class="btn btn-sm btn-primary">{gettext("Search")}</button>
          </form>
        </header>
        <%!-- Search-results heading — the bands are suppressed in search mode,
          matches render in the group's regular listing layout below. --%>
        <div :if={assigns[:search_query]} class="mb-6 flex flex-wrap items-center gap-3">
          <h2 class="min-w-0 text-lg font-semibold wrap-anywhere" data-search-heading>
            {ngettext(
              "%{count} result for “%{query}”",
              "%{count} results for “%{query}”",
              @total_count,
              query: @search_query
            )}
          </h2>
          <.link
            navigate={group_listing_path(@current_language, @group["slug"])}
            class="link text-sm text-base-content/60"
          >
            {gettext("Clear search")}
          </.link>
        </div>
        <%!-- Category filter (the group's listing_category_filter): links that
          add or remove a category from `?category=`; several at once show
          posts in any of them, subcategories included. A dead view, so plain
          links; the selected ones carry aria-current. --%>
        <nav
          :if={(assigns[:filter_categories] || []) != [] and !assigns[:search_query]}
          class="mb-6 flex flex-wrap items-center gap-2"
          aria-label={gettext("Filter by category")}
          data-category-filter
        >
          <a
            href={group_listing_path(@current_language, @group["slug"])}
            class={[
              "btn btn-xs rounded-full",
              if((assigns[:category_filter] || []) == [], do: "btn-primary", else: "btn-ghost")
            ]}
            aria-current={(assigns[:category_filter] || []) == [] && "true"}
          >
            {gettext("All")}
          </a>
          <a
            :for={choice <- @filter_categories}
            href={category_filter_href(assigns, choice.category.slug)}
            class={[
              "btn btn-xs rounded-full gap-1 max-w-full",
              if(choice.selected?, do: "btn-primary", else: "btn-ghost"),
              choice.depth > 0 && "font-normal"
            ]}
            aria-current={choice.selected? && "true"}
            data-category={choice.category.slug}
          >
            <.icon
              :if={PublishingCategory.icon(choice.category)}
              name={PublishingCategory.icon(choice.category)}
              class="size-3"
            />
            <span
              :if={PublishingCategory.color_css(choice.category) && !choice.selected?}
              class="size-2 rounded-full bg-[var(--pk-cat)]"
              style={"--pk-cat: #{PublishingCategory.color_css(choice.category)}"}
              aria-hidden="true"
            />
            <span
              class="min-w-0 truncate"
              title={PublishingCategory.translated_name(choice.category, @current_language)}
            >
              {PublishingCategory.translated_name(choice.category, @current_language)}
            </span>
            <span class="opacity-60 shrink-0">{choice.count}</span>
          </a>
        </nav>
        <%!-- Category/tag archive heading — same shape as the search heading. --%>
        <div :if={assigns[:term_filter]} class="mb-6 flex flex-wrap items-center gap-3">
          <h2 class="min-w-0 text-lg font-semibold wrap-anywhere" data-term-heading>
            <%= if @term_filter.type == :category do %>
              {gettext("Category: %{name}", name: @term_filter.label)}
            <% else %>
              {gettext("Tag: %{name}", name: @term_filter.label)}
            <% end %>
            <span class="ml-1 text-sm font-normal text-base-content/60">
              {ngettext("%{count} post", "%{count} posts", @term_filter.count)}
            </span>
          </h2>
          <.link
            navigate={group_listing_path(@current_language, @group["slug"])}
            class="link text-sm text-base-content/60"
          >
            {gettext("All posts")}
          </.link>
        </div>
        <% featured_posts = assigns[:featured_posts] || [] %>
        <% featured_layout = assigns[:featured_layout] || "hero" %>
        <% featured_style = assigns[:featured_style] || "classic" %>
        <% newest_posts = assigns[:newest_posts] || [] %>
        <% newest_layout = assigns[:newest_layout] || "hero" %>
        <% newest_style = assigns[:newest_style] || "classic" %>
        <% image_links = (assigns[:group] && @group["listing_image_links"]) != false %>
        <% animations = (assigns[:group] && @group["listing_animations"]) != false %>
        <%!-- Prefer the controller's group-wide counts (all pages + pinned
          bands); the visible-set fallback covers direct template renders. --%>
        <% date_counts =
          assigns[:date_counts] || build_date_counts(featured_posts ++ newest_posts ++ @posts) %>
        <%!-- Featured posts — pinned above the grid on page 1, excluded from it. --%>
        <%= if featured_posts != [] do %>
          <section class="mb-10">
            <h2 class="text-xs font-semibold uppercase tracking-wider text-base-content/50 mb-4">
              {gettext("Featured")}
            </h2>
            <div class={
              if featured_layout == "card",
                do: "grid gap-6 md:grid-cols-2",
                else: "flex flex-col gap-6"
            }>
              <.listing_band_card
                :for={post <- featured_posts}
                post={post}
                categories={post_card_categories(post, assigns[:category_index])}
                group_slug={@group["slug"]}
                current_language={@current_language}
                date_counts={date_counts}
                band={:featured}
                layout={featured_layout}
                style={featured_style}
                image_links={image_links}
                animations={animations}
              />
            </div>
          </section>
        <% end %>

        <%!-- Latest post — pinned under the featured band on page 1, excluded
          from the grid (a featured newest post stays in the Featured band). --%>
        <%= if newest_posts != [] do %>
          <section class="mb-10">
            <h2 class="text-xs font-semibold uppercase tracking-wider text-base-content/50 mb-4">
              {gettext("Latest")}
            </h2>
            <div class={
              if newest_layout == "card",
                do: "grid gap-6 md:grid-cols-2",
                else: "flex flex-col gap-6"
            }>
              <.listing_band_card
                :for={post <- newest_posts}
                post={post}
                categories={post_card_categories(post, assigns[:category_index])}
                group_slug={@group["slug"]}
                current_language={@current_language}
                date_counts={date_counts}
                band={:newest}
                layout={newest_layout}
                style={newest_style}
                image_links={image_links}
                animations={animations}
              />
            </div>
          </section>
        <% end %>

        <%!-- Posts — layout per the group's listing_layout setting. The
          Featured/Latest bands above are deliberately unaffected: they carry
          their own layout/style settings. --%>
        <% listing_layout = (assigns[:group] && @group["listing_layout"]) || "grid" %>
        <%= if @posts != [] do %>
          <%= case listing_layout do %>
            <% "minimal" -> %>
              <ul class="divide-y divide-base-200">
                <.listing_post_line
                  :for={post <- @posts}
                  post={post}
                  categories={post_card_categories(post, assigns[:category_index])}
                  group_slug={@group["slug"]}
                  current_language={@current_language}
                  date_counts={date_counts}
                  animations={animations}
                />
              </ul>
            <% "list" -> %>
              <div class="flex flex-col gap-4">
                <.listing_post_row
                  :for={post <- @posts}
                  post={post}
                  categories={post_card_categories(post, assigns[:category_index])}
                  group_slug={@group["slug"]}
                  current_language={@current_language}
                  date_counts={date_counts}
                  image_links={image_links}
                  animations={animations}
                />
              </div>
            <% _ -> %>
              <div class="grid gap-6 md:grid-cols-2 lg:grid-cols-3">
                <.listing_post_card
                  :for={post <- @posts}
                  post={post}
                  categories={post_card_categories(post, assigns[:category_index])}
                  group_slug={@group["slug"]}
                  current_language={@current_language}
                  date_counts={date_counts}
                  variant={:grid}
                  image_links={image_links}
                  animations={animations}
                />
              </div>
          <% end %>
          <%!-- Pagination: the style is the site's `publishing_pagination_style`
            (see `pager/1`). Plain links and a GET form — this is a dead view. --%>
          <.pager
            :if={@total_pages > 1}
            page={@page}
            total_pages={@total_pages}
            style={assigns[:pagination_style] || "numbered"}
            path={&group_listing_path(@current_language, @group["slug"], listing_params(assigns, &1))}
            form_action={group_listing_path(@current_language, @group["slug"])}
            extra_params={listing_params(assigns, nil)}
            order={listing_order(@group)}
          />
        <% end %>

        <%= if @total_count == 0 do %>
          <div class="alert alert-info">
            <.icon name="hero-information-circle" class="shrink-0 w-6 h-6" />
            <span>
              <%= if assigns[:search_query] do %>
                {gettext("No posts match your search.")}
              <% else %>
                {gettext("No published posts yet.")}
              <% end %>
            </span>
          </div>
        <% end %>
      </div>
    </PhoenixKitWeb.Components.LayoutWrapper.app_layout>
    """
  end

  @doc "Renders a post's publication date (calendar icon + formatted date)."
  attr :post, :map, required: true
  attr :group_slug, :string, required: true
  attr :class, :any, default: nil

  def post_date(assigns) do
    ~H"""
    <div class={["flex items-center gap-2 text-sm text-base-content/70", @class]}>
      <.icon name="hero-calendar" class="w-4 h-4" />
      <time datetime={@post.metadata.published_at || ""}>
        {format_post_date(@post, @group_slug)}
      </time>
    </div>
    """
  end

  # One card for every public-listing variant — the featured band (hero),
  # featured-in-grid (card), their Latest-band twins, and the regular grid
  # share the same article shell; only sizing, badge, accent color, and
  # heading level differ. All variants carry `data-post-date` so the timeline
  # rail sees highlighted posts too.
  attr :post, :map, required: true
  attr :group_slug, :string, required: true
  attr :current_language, :string, required: true
  attr :date_counts, :map, required: true

  attr :variant, :atom,
    required: true,
    values: [:featured_hero, :featured_card, :newest_hero, :newest_card, :grid]

  attr :image_links, :boolean, default: true
  attr :animations, :boolean, default: true

  attr :categories, :list, default: [], doc: "PublishingCategory structs to show as chips"

  defp listing_post_card(assigns) do
    highlight? = assigns.variant != :grid
    newest? = assigns.variant in [:newest_hero, :newest_card]

    assigns =
      assigns
      |> assign(:highlight?, highlight?)
      |> assign(:newest?, newest?)
      |> assign(
        :img,
        featured_image_url(assigns.post, if(highlight?, do: "large", else: "medium"))
      )
      |> assign(:excerpt, post_card_excerpt(assigns.post))
      |> assign(
        :post_url,
        build_post_url(
          assigns.group_slug,
          assigns.post,
          assigns.current_language,
          assigns.date_counts
        )
      )

    ~H"""
    <article
      class={[
        "card min-w-0 bg-base-200",
        @animations && "transition motion-safe:hover:-translate-y-1",
        @highlight? && "shadow-lg ring-1 overflow-hidden",
        @animations && @highlight? && "hover:shadow-xl",
        @highlight? && ((@newest? && "ring-secondary/20") || "ring-primary/20"),
        !@highlight? && "shadow-md",
        @animations && !@highlight? && "hover:shadow-lg",
        @variant in [:featured_hero, :newest_hero] && "lg:card-side"
      ]}
      data-post-date={effective_post_date(@post)}
    >
      <%= if @img do %>
        <figure class={card_figure_class(@variant)}>
          <%= if @image_links do %>
            <%!-- aria-hidden + tabindex=-1: the title link right below is the
              accessible route to the same destination — screen readers and the
              tab order shouldn't hit it twice. --%>
            <.link navigate={@post_url} class="block h-full w-full" tabindex="-1" aria-hidden="true">
              <img
                src={@img}
                alt={@post.metadata.title || gettext("Featured image")}
                class={[
                  "h-full w-full object-cover",
                  @animations && "transition-opacity hover:opacity-90"
                ]}
                loading="lazy"
              />
            </.link>
          <% else %>
            <img
              src={@img}
              alt={@post.metadata.title || gettext("Featured image")}
              class="h-full w-full object-cover"
              loading="lazy"
            />
          <% end %>
        </figure>
      <% end %>
      <div class="card-body min-w-0">
        <span :if={@highlight? and not @newest?} class="badge badge-primary badge-sm w-fit gap-1">
          ★ {gettext("Featured")}
        </span>
        <span :if={@newest?} class="badge badge-secondary badge-sm w-fit gap-1">
          ✦ {gettext("Latest")}
        </span>
        <.category_chips categories={@categories} language={@current_language} group_slug={@group_slug} />
        <h3 :if={@highlight?} class="card-title text-2xl wrap-anywhere">
          <.link navigate={@post_url} class="hover:text-primary">{@post.metadata.title}</.link>
        </h3>
        <h2 :if={!@highlight?} class="card-title text-xl wrap-anywhere">
          <.link navigate={@post_url} class="hover:text-primary">{@post.metadata.title}</.link>
        </h2>

        <%= if @excerpt && @excerpt != "" do %>
          <%!-- `grow-0`: daisyUI's `.card-body` gives every `<p>`
               `flex-grow: 1`, so in a row of equal-height cards a clamped
               excerpt was stretched taller than its three lines and the text
               after the "…" showed underneath, cut off by the card. --%>
          <p class={[
            "text-base-content/70 line-clamp-3 grow-0 wrap-anywhere",
            (@highlight? && "text-base") || "text-sm"
          ]}>
            {@excerpt}
          </p>
        <% end %>

        <%!-- mt-auto (not a content-following margin) pins the date + button
          row to the card bottom, so cards whose content differs in height
          still line their buttons up across a grid row. --%>
        <div class="card-actions justify-between items-center mt-auto pt-4">
          <%= if has_publication_date?(@post) do %>
            <time class="text-xs text-base-content/60" datetime={@post.metadata.published_at || ""}>
              {format_post_date(@post, @group_slug, @date_counts)}
            </time>
          <% else %>
            <span class="text-xs text-base-content/60"></span>
          <% end %>

          <.link navigate={@post_url} class="btn btn-sm btn-primary">
            {gettext("Read More →")}
          </.link>
        </div>
      </div>
    </article>
    """
  end

  defp card_figure_class(:grid), do: "h-40 w-full overflow-hidden rounded-t-2xl bg-base-300"

  defp card_figure_class(variant) when variant in [:featured_card, :newest_card],
    do: "h-52 w-full overflow-hidden bg-base-300"

  defp card_figure_class(variant) when variant in [:featured_hero, :newest_hero],
    do: "lg:w-2/5 h-56 lg:h-auto overflow-hidden bg-base-300"

  # ---------------------------------------------------------------------------
  # Minimal listing line — the "minimal" listing_layout: one date — title row
  # per post, no image, no excerpt, no button. The whole row links to the post.
  # The fixed-width date cell keeps titles left-aligned down the list; it
  # renders (empty) even for date-less posts for the same reason.
  # ---------------------------------------------------------------------------
  attr :post, :map, required: true
  attr :group_slug, :string, required: true
  attr :current_language, :string, required: true
  attr :date_counts, :map, required: true
  attr :animations, :boolean, default: true

  attr :categories, :list, default: [], doc: "PublishingCategory structs to show as chips"

  defp listing_post_line(assigns) do
    assigns =
      assign(
        assigns,
        :post_url,
        build_post_url(
          assigns.group_slug,
          assigns.post,
          assigns.current_language,
          assigns.date_counts
        )
      )

    ~H"""
    <li data-post-date={effective_post_date(@post)}>
      <.link
        navigate={@post_url}
        class={[
          "group -mx-2 flex flex-wrap items-baseline gap-x-4 gap-y-0.5 rounded-lg px-2 py-3 sm:flex-nowrap",
          @animations && "transition-colors hover:bg-base-200/60"
        ]}
      >
        <%!-- w-44 fits the full "%B %d, %Y" dates format_post_date/3 emits
          ("September 15, 2024"); the ellipsis guards the rare same-day
          "… at HH:MM" suffix instead of letting it overlap the title. --%>
        <time
          class="w-44 shrink-0 overflow-hidden text-ellipsis whitespace-nowrap text-sm tabular-nums text-base-content/60"
          datetime={@post.metadata.published_at || ""}
        >
          {if has_publication_date?(@post), do: format_post_date(@post, @group_slug, @date_counts)}
        </time>
        <h2 class="min-w-0 text-base font-medium wrap-anywhere group-hover:text-primary">
          {@post.metadata.title}
        </h2>
        <.category_chips categories={@categories} language={@current_language} group_slug={@group_slug} link={false} />
      </.link>
    </li>
    """
  end

  # ---------------------------------------------------------------------------
  # List row — the "list" listing_layout: a horizontal card per post with a
  # left thumbnail (when the post has one), title + excerpt, and the shared
  # bottom-pinned date/Read-More footer.
  # ---------------------------------------------------------------------------
  attr :post, :map, required: true
  attr :group_slug, :string, required: true
  attr :current_language, :string, required: true
  attr :date_counts, :map, required: true
  attr :image_links, :boolean, default: true
  attr :animations, :boolean, default: true

  attr :categories, :list, default: [], doc: "PublishingCategory structs to show as chips"

  defp listing_post_row(assigns) do
    assigns =
      assigns
      |> assign(:img, featured_image_url(assigns.post, "medium"))
      |> assign(:excerpt, post_card_excerpt(assigns.post))
      |> assign(
        :post_url,
        build_post_url(
          assigns.group_slug,
          assigns.post,
          assigns.current_language,
          assigns.date_counts
        )
      )

    ~H"""
    <article
      class={[
        "card sm:card-side min-w-0 bg-base-200 shadow-md",
        @animations && "transition hover:shadow-lg motion-safe:hover:-translate-y-0.5"
      ]}
      data-post-date={effective_post_date(@post)}
    >
      <%= if @img do %>
        <figure class="h-40 w-full shrink-0 overflow-hidden bg-base-300 sm:h-auto sm:w-48">
          <%= if @image_links do %>
            <.link navigate={@post_url} class="block h-full w-full" tabindex="-1" aria-hidden="true">
              <img
                src={@img}
                alt={@post.metadata.title || gettext("Featured image")}
                class={[
                  "h-full w-full object-cover",
                  @animations && "transition-opacity hover:opacity-90"
                ]}
                loading="lazy"
              />
            </.link>
          <% else %>
            <img
              src={@img}
              alt={@post.metadata.title || gettext("Featured image")}
              class="h-full w-full object-cover"
              loading="lazy"
            />
          <% end %>
        </figure>
      <% end %>
      <div class="card-body min-w-0 p-5">
        <.category_chips categories={@categories} language={@current_language} group_slug={@group_slug} />
        <h2 class="card-title text-lg wrap-anywhere">
          <.link navigate={@post_url} class="hover:text-primary">{@post.metadata.title}</.link>
        </h2>
        <p :if={@excerpt && @excerpt != ""} class="line-clamp-2 grow-0 text-sm text-base-content/70 wrap-anywhere">
          {@excerpt}
        </p>
        <div class="card-actions mt-auto items-center justify-between pt-2">
          <%= if has_publication_date?(@post) do %>
            <time class="text-xs text-base-content/60" datetime={@post.metadata.published_at || ""}>
              {format_post_date(@post, @group_slug, @date_counts)}
            </time>
          <% else %>
            <span class="text-xs text-base-content/60"></span>
          <% end %>
          <.link navigate={@post_url} class="btn btn-sm btn-primary">
            {gettext("Read More →")}
          </.link>
        </div>
      </div>
    </article>
    """
  end

  # ---------------------------------------------------------------------------
  # Band cards — the Featured/Latest bands' style-aware wrapper.
  #
  # `layout` stays size/placement (hero band vs card in a 2-col grid); `style`
  # owns the paint. "classic" (and any unknown value — defensive, the write
  # path whitelists) delegates to the original listing_post_card variants so
  # pre-styles groups render pixel-identical.
  # ---------------------------------------------------------------------------
  attr :post, :map, required: true
  attr :group_slug, :string, required: true
  attr :current_language, :string, required: true
  attr :date_counts, :map, required: true
  attr :band, :atom, required: true, values: [:featured, :newest]
  attr :layout, :string, required: true
  attr :style, :string, required: true
  attr :image_links, :boolean, default: true
  attr :animations, :boolean, default: true
  attr :categories, :list, default: [], doc: "PublishingCategory structs to show as chips"

  defp listing_band_card(%{style: style} = assigns)
       when style in ["cover", "cover_panel", "minimal", "top"] do
    assigns =
      assigns
      |> assign(:img, featured_image_url(assigns.post, "large"))
      |> assign(:excerpt, post_card_excerpt(assigns.post))
      |> assign(
        :post_url,
        build_post_url(
          assigns.group_slug,
          assigns.post,
          assigns.current_language,
          assigns.date_counts
        )
      )

    case assigns.style do
      "cover" -> band_cover(assigns)
      "cover_panel" -> band_cover_panel(assigns)
      "minimal" -> band_minimal(assigns)
      "top" -> band_top(assigns)
    end
  end

  defp listing_band_card(assigns) do
    assigns =
      assign(
        assigns,
        :variant,
        case {assigns.band, assigns.layout} do
          {:featured, "card"} -> :featured_card
          {:featured, _} -> :featured_hero
          {:newest, "card"} -> :newest_card
          {:newest, _} -> :newest_hero
        end
      )

    ~H"""
    <.listing_post_card
      post={@post}
      group_slug={@group_slug}
      current_language={@current_language}
      date_counts={@date_counts}
      categories={@categories}
      variant={@variant}
      image_links={@image_links}
      animations={@animations}
    />
    """
  end

  # The full-bleed decorative image layer, the (optional) contrast scrim, and
  # the stretched click-through link shared by band_cover and
  # band_cover_panel. Rendered as ONE block so the stacking order can't drift:
  # img UNDER scrim UNDER link (positioned siblings stack by DOM order — the
  # link must sit above the scrim to receive background clicks, and the z-10
  # text strip above them all still wins on its own links).
  # aria-hidden/tabindex=-1 on the link: the title link is the accessible route.
  attr :img, :string, default: nil
  attr :post_url, :string, required: true
  attr :image_links, :boolean, required: true
  attr :scrim, :boolean, required: true

  defp band_cover_media(assigns) do
    ~H"""
    <img
      :if={@img}
      src={@img}
      alt=""
      aria-hidden="true"
      loading="lazy"
      class="absolute inset-0 h-full w-full object-cover"
    />
    <div
      :if={@scrim}
      aria-hidden="true"
      class="absolute inset-0 bg-gradient-to-t from-black/80 via-black/40 to-black/10"
    >
    </div>
    <.link
      :if={@image_links}
      navigate={@post_url}
      class="pk-band-cover-link absolute inset-0"
      tabindex="-1"
      aria-hidden="true"
    >
    </.link>
    """
  end

  # Per-band accent ring + per-layout band height — shared by the image-backed
  # band styles so the stanzas can't drift apart.
  defp band_ring_class(:featured), do: "ring-primary/20"
  defp band_ring_class(:newest), do: "ring-secondary/20"

  defp band_minh_class("card"), do: "min-h-64"
  defp band_minh_class(_hero), do: "min-h-80 lg:min-h-96"

  # Cover — the featured image fills the card; text overlaid in the dark zone
  # of a hardcoded bottom-heavy scrim (the accessibility guarantee — never an
  # option). No image degrades to a branded gradient banner, scrim on top, so
  # the fixed light text keeps contrast either way. A real <img> (not a CSS
  # background) so the browser can lazy-load it.
  attr :categories, :list, default: [], doc: "PublishingCategory structs to show as chips"

  defp band_cover(assigns) do
    ~H"""
    <article
      class={[
        "relative flex min-w-0 items-end overflow-hidden rounded-2xl shadow-lg ring-1",
        @animations && "transition hover:shadow-xl motion-safe:hover:-translate-y-1",
        band_ring_class(@band),
        band_minh_class(@layout)
      ]}
      data-post-date={effective_post_date(@post)}
    >
      <div
        :if={!@img}
        aria-hidden="true"
        class={[
          "absolute inset-0",
          (@band == :featured && "bg-gradient-to-br from-primary to-secondary") ||
            "bg-gradient-to-br from-secondary to-primary"
        ]}
      >
      </div>
      <.band_cover_media img={@img} post_url={@post_url} image_links={@image_links} scrim={true} />
      <%!-- pointer-events-none + auto on the links: empty space in the text
        strip falls through to the stretched link, so the WHOLE band is
        clickable, while the title/Read More links still win on their own
        pixels. --%>
      <div class={[
        "relative z-10 flex w-full min-w-0 flex-col gap-2 p-6 lg:p-8 text-white",
        @image_links && "pointer-events-none"
      ]}>
        <.band_badge band={@band} />
        <.category_chips categories={@categories} language={@current_language} group_slug={@group_slug} class="pointer-events-auto relative z-20 mb-2" />
        <h3 class={["font-bold wrap-anywhere", (@layout == "card" && "text-2xl") || "text-2xl lg:text-3xl"]}>
          <.link
            navigate={@post_url}
            class="pointer-events-auto text-white hover:text-white/80 focus-visible:outline-white"
          >
            {@post.metadata.title}
          </.link>
        </h3>
        <p :if={@excerpt && @excerpt != ""} class="line-clamp-2 max-w-3xl text-white/80 wrap-anywhere">
          {@excerpt}
        </p>
        <div class="mt-2 flex items-center justify-between gap-4">
          <%= if has_publication_date?(@post) do %>
            <time class="text-xs text-white/70" datetime={@post.metadata.published_at || ""}>
              {format_post_date(@post, @group_slug, @date_counts)}
            </time>
          <% else %>
            <span></span>
          <% end %>
          <.link navigate={@post_url} class="pointer-events-auto btn btn-sm btn-primary">
            {gettext("Read More →")}
          </.link>
        </div>
      </div>
    </article>
    """
  end

  # Cover panel — full-bleed image with an opaque theme panel for the text:
  # the a11y-safe cover (contrast comes from the panel, not a scrim, so any
  # uploaded photo works). No image reads as a normal panel on bg-base-200.
  attr :categories, :list, default: [], doc: "PublishingCategory structs to show as chips"

  defp band_cover_panel(assigns) do
    ~H"""
    <article
      class={[
        "relative flex min-w-0 items-end overflow-hidden rounded-2xl bg-base-200 shadow-lg ring-1",
        @animations && "transition hover:shadow-xl motion-safe:hover:-translate-y-1",
        band_ring_class(@band),
        band_minh_class(@layout)
      ]}
      data-post-date={effective_post_date(@post)}
    >
      <%!-- No scrim — this style's contrast comes from the opaque panel. --%>
      <.band_cover_media img={@img} post_url={@post_url} image_links={@image_links} scrim={false} />
      <%!-- Wrapper falls through to the stretched link; the opaque panel
        itself keeps normal pointer behavior. --%>
      <div class={["relative z-10 w-full min-w-0 p-5 lg:p-8", @image_links && "pointer-events-none"]}>
        <div class="pointer-events-auto flex min-w-0 max-w-xl flex-col gap-2 rounded-2xl bg-base-100/95 p-6 shadow-xl">
          <.band_badge band={@band} />
          <.category_chips categories={@categories} language={@current_language} group_slug={@group_slug} class="relative z-20 mb-2" />
          <h3 class="text-2xl font-bold wrap-anywhere">
            <.link navigate={@post_url} class="hover:text-primary">{@post.metadata.title}</.link>
          </h3>
          <p :if={@excerpt && @excerpt != ""} class="line-clamp-2 text-base-content/70 wrap-anywhere">
            {@excerpt}
          </p>
          <.band_card_footer post={@post} group_slug={@group_slug} date_counts={@date_counts} post_url={@post_url} />
        </div>
      </div>
    </article>
    """
  end

  # Minimal — typography-first editorial band; the image is deliberately
  # ignored, so it doubles as the canonical no-image look.
  attr :categories, :list, default: [], doc: "PublishingCategory structs to show as chips"

  defp band_minimal(assigns) do
    ~H"""
    <article
      class={[
        "min-w-0 rounded-e-2xl border-s-4 bg-base-100 shadow-sm",
        @animations && "transition hover:shadow-md motion-safe:hover:-translate-y-1",
        (@band == :featured && "border-primary") || "border-secondary",
        (@layout == "card" && "px-5 py-6") || "px-6 py-8 lg:px-10"
      ]}
      data-post-date={effective_post_date(@post)}
    >
      <%!-- h-full so the footer's mt-auto can pin to the bottom when this
        card is grid-stretched next to a taller sibling. --%>
      <div class="flex h-full flex-col gap-2">
        <.band_badge band={@band} />
        <.category_chips categories={@categories} language={@current_language} group_slug={@group_slug} class="relative z-20 mb-2" />
        <h3 class="text-2xl font-bold tracking-tight wrap-anywhere lg:text-3xl">
          <.link navigate={@post_url} class="hover:text-primary">{@post.metadata.title}</.link>
        </h3>
        <p :if={@excerpt && @excerpt != ""} class="line-clamp-3 max-w-2xl text-base-content/70 wrap-anywhere">
          {@excerpt}
        </p>
        <.band_card_footer post={@post} group_slug={@group_slug} date_counts={@date_counts} post_url={@post_url} />
      </div>
    </article>
    """
  end

  # Top — a wide 16:9 image banner stacked above the text, even at hero
  # width. The one style that gets native lazy-loading for free; no image
  # simply drops the banner.
  attr :categories, :list, default: [], doc: "PublishingCategory structs to show as chips"

  defp band_top(assigns) do
    ~H"""
    <article
      class={[
        "card min-w-0 overflow-hidden bg-base-200 shadow-lg ring-1",
        @animations && "transition hover:shadow-xl motion-safe:hover:-translate-y-1",
        band_ring_class(@band)
      ]}
      data-post-date={effective_post_date(@post)}
    >
      <figure :if={@img} class="aspect-video w-full overflow-hidden bg-base-300">
        <%= if @image_links do %>
          <.link navigate={@post_url} class="block h-full w-full" tabindex="-1" aria-hidden="true">
            <img
              src={@img}
              alt={@post.metadata.title || gettext("Featured image")}
              class={[
                "h-full w-full object-cover",
                @animations && "transition-opacity hover:opacity-90"
              ]}
              loading="lazy"
            />
          </.link>
        <% else %>
          <img
            src={@img}
            alt={@post.metadata.title || gettext("Featured image")}
            class="h-full w-full object-cover"
            loading="lazy"
          />
        <% end %>
      </figure>
      <div class="card-body">
        <.band_badge band={@band} />
        <.category_chips categories={@categories} language={@current_language} group_slug={@group_slug} class="relative z-20 mb-2" />
        <h3 class="card-title text-2xl wrap-anywhere">
          <.link navigate={@post_url} class="hover:text-primary">{@post.metadata.title}</.link>
        </h3>
        <p :if={@excerpt && @excerpt != ""} class="text-base line-clamp-3 grow-0 text-base-content/70 wrap-anywhere">
          {@excerpt}
        </p>
        <.band_card_footer post={@post} group_slug={@group_slug} date_counts={@date_counts} post_url={@post_url} />
      </div>
    </article>
    """
  end

  attr :band, :atom, required: true, values: [:featured, :newest]

  defp band_badge(assigns) do
    ~H"""
    <span :if={@band == :featured} class="badge badge-primary badge-sm w-fit gap-1">
      ★ {gettext("Featured")}
    </span>
    <span :if={@band == :newest} class="badge badge-secondary badge-sm w-fit gap-1">
      ✦ {gettext("Latest")}
    </span>
    """
  end

  # Date + Read More row shared by the theme-surface band styles (cover has
  # its own light-text variant inline).
  attr :post, :map, required: true
  attr :group_slug, :string, required: true
  attr :date_counts, :map, required: true
  attr :post_url, :string, required: true

  defp band_card_footer(assigns) do
    ~H"""
    <div class="mt-auto flex items-center justify-between gap-4 pt-2">
      <%= if has_publication_date?(@post) do %>
        <time class="text-xs text-base-content/60" datetime={@post.metadata.published_at || ""}>
          {format_post_date(@post, @group_slug, @date_counts)}
        </time>
      <% else %>
        <span class="text-xs text-base-content/60"></span>
      <% end %>
      <.link navigate={@post_url} class="btn btn-sm btn-primary">
        {gettext("Read More →")}
      </.link>
    </div>
    """
  end

  # Comment author display: full name, else the email's local part.
  defp comment_author_name(%{user: %{} = user}) do
    name =
      [Map.get(user, :first_name), Map.get(user, :last_name)]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join(" ")

    cond do
      name != "" -> name
      is_binary(Map.get(user, :email)) -> user.email |> String.split("@") |> List.first()
      true -> gettext("Reader")
    end
  end

  defp comment_author_name(_), do: gettext("Reader")

  defp can_comment?(assigns) do
    match?(%{user: %{}}, assigns[:phoenix_kit_current_scope])
  end

  # Progressive enhancement for every comment form on the page (main
  # thread, replies, note panels): with JS, the POST goes over fetch and
  # the #comments / #pk-note-panels sections are re-fetched and swapped in
  # place — no page reload, scroll and the open panel (:target) survive.
  # Without JS (or on any fetch failure) the plain form POST still works.
  # Same inline-script pattern as reading_progress/1 on these dead views.
  defp comment_fetch_js do
    """
    (function () {
      if (window.__pkCommentFetch) return;
      window.__pkCommentFetch = true;
      function showMessage(form, message, pending) {
        var note = form.querySelector('[data-pk-comment-message]');
        if (!note) {
          note = document.createElement('p');
          note.setAttribute('data-pk-comment-message', '');
          form.insertBefore(note, form.querySelector('textarea'));
        }
        note.setAttribute('role', pending ? 'status' : 'alert');
        note.className = pending ? 'text-sm' : 'text-error text-xs';
        note.textContent = message || 'Something went wrong — please try again.';
      }
      // Success path AFTER the server stored the comment: re-fetch the page
      // and swap the thread sections. MUST NOT fall back to form.submit()
      // from here — the POST already succeeded, a resubmit would duplicate
      // the comment. Any failure downgrades to a plain reload (a GET).
      function refreshSections() {
        return fetch(window.location.pathname + window.location.search, {
          credentials: 'same-origin'
        })
          .then(function (resp) {
            if (!resp.ok) throw new Error('refetch failed');
            return resp.text();
          })
          .then(function (html) {
            var doc = new DOMParser().parseFromString(html, 'text/html');
            var stale = false;
            ['comments', 'pk-note-panels'].forEach(function (id) {
              var cur = document.getElementById(id);
              var next = doc.getElementById(id);
              if (cur && next) cur.replaceWith(next);
              else if (cur && !next) stale = true;
            });
            if (stale) throw new Error('sections vanished');
            // Swapping the :target node drops the :target CSS match in
            // browsers — re-open the hash's panel by class.
            var hash = window.location.hash.slice(1);
            var target = hash && document.getElementById(hash);
            if (target && target.classList.contains('pk-note-panel')) {
              target.classList.add('pk-open');
            }
          })
          .catch(function () { window.location.reload(); });
      }
      // Real fragment navigation (opening another panel, the ✕/backdrop
      // close links) hands control back to :target — clear the class.
      window.addEventListener('hashchange', function () {
        document.querySelectorAll('.pk-note-panel.pk-open').forEach(function (el) {
          el.classList.remove('pk-open');
        });
      });
      document.addEventListener('submit', function (e) {
        var form = e.target;
        if (!form.matches || !form.matches('form[data-pk-comment-form]')) return;
        if (!window.fetch || !window.DOMParser || form.dataset.pkNative) return;
        e.preventDefault();
        var btn = form.querySelector('button[type=submit], input[type=submit]');
        var field = form.querySelector('textarea');
        var submitted = field.value;
        if (btn) btn.disabled = true;
        fetch(form.action, {
          method: 'POST',
          body: new FormData(form),
          headers: { 'x-pk-comment-fetch': '1' },
          credentials: 'same-origin'
        })
          .then(function (resp) { return resp.json(); })
          .then(function (data) { return data; }, function () { return null; })
          .then(function (data) {
            if (data === null) {
              // The POST failed, or its response wasn't JSON (proxy error,
              // auth redirect, dropped connection). We CANNOT tell whether
              // the server stored the comment, so we must not resubmit —
              // a lost success response would post it twice. Reload instead:
              // the reader sees the real state and can retype if needed.
              window.location.reload();
              return;
            }
            // A held comment won't appear in the thread yet. Keep the form
            // open and tell the writer, including inside replies and notes.
            if (!data.ok || data.pending) {
              if (data.pending && field.value === submitted) field.value = '';
              showMessage(form, data.message, data.pending);
              if (btn) btn.disabled = false;
              return;
            }
            return refreshSections();
          });
      });
    })();
    """
  end

  # One comment in the thread, recursively rendering its replies. The reply
  # form hides behind <details> — open/close works with no JS, several can
  # be open at once, and nothing scroll-jumps.
  defp comment_node(assigns) do
    assigns = Map.put_new(assigns, :note_id, nil)

    ~H"""
    <li id={"comment-#{@comment.uuid}"}>
      <div class="flex flex-wrap items-baseline gap-x-2 text-sm">
        <span class="min-w-0 font-semibold wrap-anywhere">{comment_author_name(@comment)}</span>
        <time class="text-xs text-base-content/50" datetime={DateTime.to_iso8601(@comment.inserted_at)}>
          {format_date_with_time(@comment.inserted_at)}
        </time>
      </div>
      <div class="mt-1 text-sm wrap-anywhere">
        {Publishing.Comments.render_content(@comment.content)}
      </div>
      <details :if={@can_comment} class="mt-1">
        <summary class="cursor-pointer select-none text-xs text-base-content/50 hover:text-primary">
          {gettext("Reply")}
        </summary>
        <div class="mt-2">
          <%!-- note_id rides along for ANCHORING only: on a validation error
                the controller redirects back, and without it the fragment
                points at a comment inside a closed panel, bouncing a no-JS
                reader out of the panel they were typing in. Threading still
                comes from the parent alone (the seam ignores a client
                note_id on replies). --%>
          <.comment_form
            action={@form_action}
            post_uuid={@post_uuid}
            token={@form_token}
            parent_uuid={@comment.uuid}
            note_id={@note_id}
            compact={true}
            placeholder={gettext("Write a reply…")}
            submit_label={gettext("Post reply")}
          />
        </div>
      </details>
      <ol
        :if={@comment.children != []}
        class="mt-4 space-y-4 border-l-2 border-base-200 pl-4 sm:pl-5"
      >
        <.comment_node
          :for={child <- @comment.children}
          comment={child}
          form_action={@form_action}
          post_uuid={@post_uuid}
          form_token={@form_token}
          can_comment={@can_comment}
          note_id={@note_id}
        />
      </ol>
    </li>
    """
  end

  # The POST comment form — shared by the top-level thread, per-comment
  # reply <details>, and the note panels. Same protections everywhere:
  # CSRF, honeypot, signed time-trap token; parent_uuid/note_id thread it.
  defp comment_form(assigns) do
    assigns =
      assigns
      |> Map.put_new(:parent_uuid, nil)
      |> Map.put_new(:note_id, nil)
      |> Map.put_new(:compact, false)
      |> Map.put_new(:placeholder, gettext("Write a comment… (Markdown supported)"))
      |> Map.put_new(:submit_label, gettext("Post comment"))

    ~H"""
    <form method="post" action={@action} data-pk-comment-form class="space-y-2">
      <input type="hidden" name="_csrf_token" value={Phoenix.Controller.get_csrf_token()} />
      <input type="hidden" name="post_uuid" value={@post_uuid} />
      <input type="hidden" name="ft" value={@token} />
      <input :if={@parent_uuid} type="hidden" name="parent_uuid" value={@parent_uuid} />
      <input :if={@note_id} type="hidden" name="note_id" value={@note_id} />
      <%!-- Honeypot — visually hidden; anything typed here is a bot. --%>
      <div class="hidden" aria-hidden="true">
        <label>
          Website <input type="text" name="website" tabindex="-1" autocomplete="off" />
        </label>
      </div>
      <textarea
        name="content"
        rows={if @compact, do: "2", else: "4"}
        required
        maxlength="10000"
        placeholder={@placeholder}
        aria-label={@placeholder}
        class="textarea w-full"
      ></textarea>
      <button type="submit" class={["btn btn-primary", if(@compact, do: "btn-xs", else: "btn-sm")]}>
        {@submit_label}
      </button>
    </form>
    """
  end

  @doc """
  The right-side slide-out panels for "panel" notes style. CSS-only:
  hidden off-canvas until the panel is the URL :target (the note ref in
  the body links to it); the backdrop and ✕ link back to the ref, which
  both closes the panel and returns the reader to the annotated phrase.
  Public so the editor preview can render the same panels (with
  commenting off) — preview must match production.
  """
  def note_panels(assigns) do
    ~H"""
    <section id="pk-note-panels" aria-label={gettext("Author notes")}>
      <%!-- Closing a note used to point back at its reference marker in the
        prose, on the reasoning that it returns you to what you were reading.
        But opening a panel scrolls nothing — the panel is fixed — so you were
        never taken away, and the "return" was a 440px jump to wherever the
        browser chose to align that marker.

        Closing instead targets this: fixed, one pixel, always inside the
        viewport. `:target` moves off the panel so it shuts, and there is
        nothing to scroll into view because it is already there. --%>
      <span id="pk-note-dismiss" class="pk-note-dismiss" aria-hidden="true"></span>
      <div :for={note <- @post_notes} id={"pk-note-panel-#{note.id}"} class="pk-note-panel">
        <a href="#pk-note-dismiss" class="pk-note-panel-backdrop" aria-label={gettext("Close note")}>
        </a>
        <aside
          role="dialog"
          aria-label={gettext("Note %{number}", number: note.number)}
          tabindex="-1"
          class="bg-base-100 shadow-2xl border-l border-base-200"
        >
          <header class="flex items-center justify-between gap-2 border-b border-base-200 px-4 py-3">
            <span class="text-sm font-semibold">
              <span class="badge badge-primary badge-sm align-middle">{note.number}</span>
              {gettext("Note")}
            </span>
            <a
              href="#pk-note-dismiss"
              class="btn btn-ghost btn-xs btn-circle"
              aria-label={gettext("Close note")}
            >
              ✕
            </a>
          </header>
          <div class="px-4 py-3 text-sm leading-relaxed wrap-anywhere">{note.body}</div>
          <div :if={@comments_enabled} class="border-t border-base-200 px-4 py-3">
            <h3 class="mb-3 text-xs font-semibold uppercase tracking-wider text-base-content/50">
              {ngettext(
                "%{count} comment on this note",
                "%{count} comments on this note",
                Publishing.Comments.tree_size(Map.get(@note_comments, note.id, []))
              )}
            </h3>
            <ol class="mb-4 space-y-4">
              <.comment_node
                :for={comment <- Map.get(@note_comments, note.id, [])}
                comment={comment}
                form_action={@form_action <> "#pk-note-panel-#{note.id}"}
                post_uuid={@post_uuid}
                form_token={@form_token}
                can_comment={@can_comment}
                note_id={note.id}
              />
            </ol>
            <%= if @can_comment do %>
              <.comment_form
                action={@form_action <> "#pk-note-panel-#{note.id}"}
                post_uuid={@post_uuid}
                token={@form_token}
                note_id={note.id}
                compact={true}
                placeholder={gettext("Comment on this note…")}
              />
            <% else %>
              <div class="text-xs text-base-content/60">
                <.link navigate={PhoenixKit.Utils.Routes.path("/users/log-in")} class="link">
                  {gettext("Log in")}
                </.link>
                {gettext("to comment on this note.")}
              </div>
            <% end %>
          </div>
        </aside>
      </div>
    </section>
    <style nonce={CSP.nonce(:style)}>
      /* .pk-open mirrors :target — replacing a :target node in the DOM
         (the fetch enhancement's section swap) makes browsers drop the
         :target match, so the script re-opens the hash's panel by class. */
      .pk-note-dismiss{position:fixed;top:0;left:0;width:1px;height:1px;pointer-events:none}
    .pk-note-panel{position:fixed;inset:0;z-index:60;visibility:hidden;pointer-events:none}
      .pk-note-panel:target,.pk-note-panel.pk-open{visibility:visible;pointer-events:auto}
      .pk-note-panel-backdrop{position:absolute;inset:0;background:rgb(0 0 0/.25);opacity:0;transition:opacity .2s ease}
      .pk-note-panel:target .pk-note-panel-backdrop,.pk-note-panel.pk-open .pk-note-panel-backdrop{opacity:1}
      .pk-note-panel aside{position:absolute;top:0;right:0;bottom:0;width:min(26rem,92vw);overflow-y:auto;transform:translateX(100%);transition:transform .25s ease}
      .pk-note-panel:target aside,.pk-note-panel.pk-open aside{transform:none}
      @media (prefers-reduced-motion: reduce){
        .pk-note-panel-backdrop,.pk-note-panel aside{transition:none}
      }
    </style>
    """
  end

  # The preview always derives from the per-language content that
  # Controller.Listing's resolve step put in :content (content.data excerpt/
  # description where a legacy row still carries one; for the site's primary
  # language the version's stored excerpt, which the machine API writes;
  # else the first paragraph or the part before <!-- more -->; see the
  # mapper's extract_excerpt/2). The version-level data["description"]
  # is deliberately NOT consulted: it has no editor UI and carries no language
  # (legacy V1 promotion / API writes fill it), so on multi-language groups it
  # showed one language's text under every language's title. Its remaining
  # job is the LAST-RESORT og:description default on post pages
  # (build_og_data/4 — per-language override and derived excerpt both outrank
  # it there too).
  defp post_card_excerpt(post) do
    extract_excerpt(post.content)
  end

  # The date the timeline rail bins a card under — MUST match the effective
  # publish date the listing sorts by (Listing.listing_sort_key/1): the
  # post_date for timestamp-mode posts (metadata.published_at is the version's
  # publish timestamp and can differ from the URL date), the version's
  # published_at for slug-mode posts. Nil (attribute omitted) when the post has
  # neither, so the rail skips the card.
  defp effective_post_date(post) do
    cond do
      match?(%Date{}, post[:date]) ->
        Date.to_iso8601(post.date)

      is_binary(get_in(post, [:metadata, :published_at])) and post.metadata.published_at != "" ->
        post.metadata.published_at

      true ->
        nil
    end
  end

  def show(assigns) do
    ~H"""
    <PhoenixKitWeb.Components.LayoutWrapper.app_layout
      flash={@flash}
      page_title={@page_title}
      current_path={@conn.request_path}
      phoenix_kit_current_scope={assigns[:phoenix_kit_current_scope]}
      admin_edit_url={assigns[:admin_edit_url]}
      admin_edit_label={assigns[:admin_edit_label]}
      module_assigns={
        %{
          phoenix_kit_publishing_translations: assigns[:phoenix_kit_publishing_translations],
          og: assigns[:og]
        }
      }
    >
      <.og_meta_tags :if={og_tags_enabled?()} og={assigns[:og]} /><meta
        :if={assigns[:publishing_protected]}
        name="robots"
        content="noindex, nofollow"
      />
      <.jsonld_script
        :if={jsonld_enabled?()}
        og={assigns[:og]}
        post={@post}
        language={@current_language}
      />
      <.scrollbar_style_tag style={assigns[:scrollbar_style] || "default"} />
      <.reading_progress enabled={assigns[:scroll_progress_enabled] || false} />
      <.reading_headings enabled={assigns[:scroll_headings_enabled] || false} />
      <.helix_scroll_fallback /><.spoiler_toggle :if={String.contains?(@html_content || "", "pk-spoiler")} />
      <article class={[
        "post-container mx-auto px-6 py-8 [overflow-wrap:anywhere]",
        post_width_class(assigns[:post_width])
      ]}>
        <%!-- Top back link (gated on the group's show_top_back_link setting,
          default on) — a compact muted twin of the footer link, hugging the
          title so it doesn't cost the page a band of empty space. --%>
        <nav :if={assigns[:show_top_back_link] != false} class="mb-1">
          <%!-- Visible text is just the group name (boss call) — the arrow
            carries the "back" meaning visually; aria-label keeps it explicit
            for screen readers. --%>
          <.link
            navigate={group_listing_path(@current_language, @group_slug)}
            class="inline-flex items-center gap-1 text-xs text-base-content/50 hover:text-primary transition-colors"
            aria-label={gettext("Back to %{group}", group: @group_name)}
          >
            <.icon name="hero-arrow-left" class="w-3 h-3" /> {@group_name}
          </.link>
        </nav>
        <%!-- Breadcrumb Navigation (gated on the group's show_breadcrumbs setting) --%>
        <%= if assigns[:show_breadcrumbs] do %>
          <div class="breadcrumbs text-sm mb-6">
            <ul>
              <%= for breadcrumb <- @breadcrumbs do %>
                <li class="min-w-0">
                  <%= if breadcrumb.url do %>
                    <.link
                      navigate={breadcrumb.url}
                      class="block max-w-48 truncate sm:max-w-xs"
                      title={breadcrumb.label}
                    >
                      {breadcrumb.label}
                    </.link>
                  <% else %>
                    <span class="block max-w-48 truncate sm:max-w-xs" title={breadcrumb.label}>
                      {breadcrumb.label}
                    </span>
                  <% end %>
                </li>
              <% end %>
            </ul>
          </div>
        <% end %>

        <%!-- Featured image (gated on the group's show_featured_image setting) --%>
        <%= if assigns[:show_featured_image] do %>
          <% hero_url = featured_image_url(@post, "large") %>
          <figure :if={hero_url} class="mb-8 overflow-hidden rounded-xl bg-base-200">
            <img
              src={hero_url}
              alt={@post.metadata.title || ""}
              class="w-full h-auto max-h-[28rem] object-cover"
              loading="lazy"
            />
          </figure>
        <% end %>

        <%!-- Post Header --%>
        <%!-- Category chips go where the group's category_chips_position
          says: above the title, in one row with the date (or right under the
          title when the date is hidden), or after the content. --%>
        <% post_categories = assigns[:post_categories] || [] %>
        <% chips_position = assigns[:category_chips_position] || "bottom" %>
        <% date_position =
          if has_publication_date?(@post), do: assigns[:post_date_position] || "below", else: "hidden" %>
        <% date_chips = if chips_position == "date", do: post_categories, else: [] %>
        <header class="mb-8 border-b pb-6">
          <.category_chips
            :if={chips_position == "top"}
            categories={post_categories}
            language={@current_language}
            group_slug={@group_slug}
            class="mb-3"
          />
          <div :if={date_position == "above"} class="mb-3 flex flex-wrap items-center gap-x-3 gap-y-2">
            <.post_date post={@post} group_slug={@group_slug} />
            <.category_chips categories={date_chips} language={@current_language} group_slug={@group_slug} />
          </div>
          <h1 class="text-3xl font-bold wrap-anywhere" data-post-title>
            {@post.metadata.title || PhoenixKit.Modules.Publishing.Constants.default_title()}
          </h1>
          <div :if={date_position == "below"} class="mt-3 flex flex-wrap items-center gap-x-3 gap-y-2">
            <.post_date post={@post} group_slug={@group_slug} />
            <.category_chips categories={date_chips} language={@current_language} group_slug={@group_slug} />
          </div>
          <.category_chips
            :if={date_position == "hidden"}
            categories={date_chips}
            language={@current_language}
            group_slug={@group_slug}
            class="mt-3"
          />
          <div :if={assigns[:show_reading_time]} class="text-sm text-base-content/60 mt-2">
            {reading_time_label(@html_content)}
          </div>
          <div :if={(assigns[:view_count] || 0) > 0} class="text-sm text-base-content/60 mt-2">
            {ngettext("%{count} view", "%{count} views", @view_count)}
          </div>
          <%!-- Toolbar row renders only when at least one tool does — an empty
            flex row still costs its mt-4, leaving an awkward gap under the
            title on single-language public views with no admin session. --%>
          <% show_switcher? = assigns[:show_language_switcher] != false and length(@translations) > 1 %>
          <% show_edit_button? = admin_edit_button?(assigns) %>
          <div
            :if={show_switcher? || show_edit_button? || @version_dropdown}
            class="flex flex-wrap items-center gap-4 mt-4"
          >
            <%!-- Language Switcher (gated on `publishing_show_language_switcher` —
              disable when the host renders its own switcher in the layout). --%>
            <%= if show_switcher? do %>
              <.language_switcher
                languages={build_public_translations(@translations, @current_language)}
                current_language={public_current_language(@translations, @current_language)}
                show_status={false}
                size={:sm}
              />
            <% end %>
            <%!-- Admin Edit Button --%>
            <%= if show_edit_button? do %>
              <a href={@admin_edit_url} class="btn btn-sm btn-outline gap-2">
                <.icon name="hero-pencil-square" class="w-4 h-4" />
                {@admin_edit_label || gettext("Edit")}
              </a>
            <% end %>
            <%!-- Version History Dropdown --%>
            <%= if @version_dropdown do %>
              <div class="dropdown dropdown-end">
                <div tabindex="0" role="button" class="btn btn-ghost btn-sm gap-1 max-w-64">
                  <.icon name="hero-clock" class="w-4 h-4 shrink-0" />
                  <span class="truncate">
                    v{@version_dropdown.current_version}<span :if={@version_dropdown[:current_label]}> · {@version_dropdown.current_label}</span>
                  </span>
                  <.icon name="hero-chevron-down" class="w-3 h-3 shrink-0" />
                </div>
                <ul
                  tabindex="0"
                  class="dropdown-content z-[1] menu p-2 shadow bg-base-100 rounded-box w-56 max-w-[calc(100vw-2rem)] border border-base-200"
                  data-version-menu
                >
                  <%= for v <- @version_dropdown.versions do %>
                    <li>
                      <.link
                        navigate={v.url}
                        class={"flex items-center justify-between gap-2 #{if v.is_current, do: "active"}"}
                      >
                        <span class="min-w-0">
                          v{v.version}<span
                            :if={v[:label]}
                            class="block text-xs opacity-70 whitespace-normal break-words"
                          >{v.label}</span>
                        </span>
                        <%= if v.is_live do %>
                          <span class="badge badge-success badge-xs h-auto">{gettext("live")}</span>
                        <% end %>
                      </.link>
                    </li>
                  <% end %>
                </ul>
              </div>
            <% end %>
          </div>
        </header>
        <%!-- Audio version — present whenever the live version carries one. --%>
        <% audio_uuid = Map.get(@post.metadata, :audio_uuid) %>
        <figure :if={audio_uuid} class="mb-8">
          <audio
            controls
            preload="none"
            class="w-full"
            src={PhoenixKit.Modules.Storage.URLSigner.signed_url(audio_uuid, "original")}
          >
            {gettext("Your browser does not support the audio element.")}
          </audio>
          <figcaption class="mt-1 text-xs text-base-content/60">
            {gettext("Listen to this post")}
          </figcaption>
        </figure>
        <%!-- Post Content --%>
        <div class="markdown-content max-w-none">
          {raw(@html_content)}
        </div>
        <%!-- Categories (gated on show_categories) — chips link to their
          archives. They sit BELOW the content: they're filing metadata, not
          something a reader needs before the first paragraph. Tags aren't
          listed at all any more — they live inline in the prose as #hashtags,
          already rendered as links to the same archives, so a chip row just
          repeated them. --%>
        <% bottom_chips = if chips_position == "bottom", do: post_categories, else: [] %>
        <%!-- Everything else on this page announces a change of register with
              a rule: the header closes with one, comments and the footer open
              with one. These two sat between the prose and the comments on
              margin alone, so the article appeared to trail off into its own
              filing metadata.

              The rule goes on whichever of the two comes first, not on both —
              two rules for one boundary reads as a table. Which one that is
              depends on the group's settings, hence the flag rather than a
              fixed class.

              Bare `border-t`, deliberately: the header, comments and footer
              rules all use the default border colour, which resolves to a
              near-black oklch(0.21 …). Naming `border-base-200` here drew it
              at oklch(0.96 …) — all but invisible, and visibly weaker than
              the rules a few lines above and below it. --%>
        <% trailing_rule = "mt-6 border-t pt-4" %>
        <.category_chips
          categories={bottom_chips}
          language={@current_language}
          group_slug={@group_slug}
          class={trailing_rule}
        />
        <%!-- More from this category (the group's related_posts setting). --%>
        <section
          :if={(assigns[:related_post_links] || []) != []}
          class={["mb-2", bottom_chips == [] && trailing_rule, bottom_chips != [] && "mt-6"]}
          aria-labelledby="pk-related-posts"
          data-related-posts
        >
          <h2 id="pk-related-posts" class="mb-3 text-sm font-semibold uppercase tracking-wider text-base-content/60">
            <%= if assigns[:related_category] do %>
              {gettext("More from %{category}",
                category: PublishingCategory.translated_name(@related_category, @current_language)
              )}
            <% else %>
              {gettext("Related posts")}
            <% end %>
          </h2>
          <ul class="grid gap-2 sm:grid-cols-2 lg:grid-cols-3">
            <%!-- h-full: the grid stretches each cell to the row's height,
              the link has to fill its cell for the cards to match --%>
            <li :for={related <- @related_post_links}>
              <.link
                navigate={related.url}
                class="block h-full rounded-box border border-base-300 p-3 hover:border-primary"
              >
                <span class="block font-medium">{related.title}</span>
              </.link>
            </li>
          </ul>
        </section>
        <%!-- Chronological neighbors (gated on the group's show_prev_next
          setting; either side absent at the chronology's edge). Newer on the
          left mirrors the newest-first listing order. --%>
        <nav
          :if={assigns[:newer_post] || assigns[:older_post]}
          class={[
            "grid gap-4 sm:grid-cols-2",
            # Following the categories, this is the second half of one
            # trailing block rather than a new section, so it sits close. The
            # old `mt-8` was sized for a boundary it used to mark itself and
            # left a gap nearly as tall as the chips row above it.
            if(bottom_chips == [], do: trailing_rule, else: "mt-4")
          ]}
          aria-label={gettext("More posts")}
        >
          <.link
            :if={assigns[:newer_post]}
            navigate={@newer_post.url}
            class="group flex flex-col gap-1 rounded-lg border border-base-200 p-4 transition-colors hover:border-primary/40"
          >
            <span class="inline-flex items-center gap-1 text-xs text-base-content/50">
              <.icon name="hero-arrow-left" class="w-3 h-3" /> {gettext("Newer")}
            </span>
            <span class="font-medium group-hover:text-primary">{@newer_post.title}</span>
          </.link>
          <.link
            :if={assigns[:older_post]}
            navigate={@older_post.url}
            class="group flex flex-col gap-1 rounded-lg border border-base-200 p-4 text-right transition-colors hover:border-primary/40 sm:col-start-2"
          >
            <span class="inline-flex items-center justify-end gap-1 text-xs text-base-content/50">
              {gettext("Older")} <.icon name="hero-arrow-right" class="w-3 h-3" />
            </span>
            <span class="font-medium group-hover:text-primary">{@older_post.title}</span>
          </.link>
        </nav>
        <%!-- Comments (gated on comments_enabled + the optional comments
          module). Dead-view thread + plain POST form — works with no JS;
          the controller handles honeypot/time-trap/auth and redirects back
          here with a flash. --%>
        <%!-- The enhancement script lives OUTSIDE #comments: that section
          gets swapped by the script itself, and a document-level listener
          shouldn't ride a subtree it replaces. --%>
        <%!-- Built once: a timestamp post's URL costs a count query, and every
          top-level comment carries the form action. --%>
        <% comments_url = build_post_url(@group_slug, @post, @current_language) %>
        <div :if={assigns[:comments_enabled]} class="hidden" aria-hidden="true">
          <script nonce={CSP.nonce(:script)}>
            <%= Phoenix.HTML.raw(comment_fetch_js()) %>
          </script>
        </div>
        <section :if={assigns[:comments_enabled]} id="comments" class="mt-10 border-t pt-6">
          {Publishing.Comments.content_styles()}
          <h2 class="mb-4 text-lg font-semibold">
            {ngettext("%{count} comment", "%{count} comments", @post_comment_count)}
          </h2>
          <div :if={@post_comments == []} class="mb-6 text-sm text-base-content/60">
            {gettext("No comments yet — be the first.")}
          </div>
          <ol class="mb-8 space-y-5">
            <.comment_node
              :for={comment <- @post_comments}
              comment={comment}
              form_action={comments_url <> "#comments"}
              post_uuid={@post.uuid}
              form_token={assigns[:comment_form_token]}
              can_comment={can_comment?(assigns)}
            />
          </ol>
          <%= if can_comment?(assigns) do %>
            <.comment_form
              action={comments_url <> "#comments"}
              post_uuid={@post.uuid}
              token={assigns[:comment_form_token]}
            />
          <% else %>
            <div class="rounded-lg border border-dashed border-base-300 p-4 text-sm text-base-content/60">
              <.link navigate={PhoenixKit.Utils.Routes.path("/users/log-in")} class="link">
                {gettext("Log in")}
              </.link>
              {gettext("to join the conversation.")}
            </div>
          <% end %>
        </section>
        <%!-- Author-note slide-out panels ("panel" notes style). Pure CSS:
          a note ref in the body targets its panel; :target slides it in
          from the right — no JS. Each panel carries the note text and,
          when commenting is on, that note's own comment thread. --%>
        <.note_panels
          :if={assigns[:post_notes] != nil and assigns.post_notes != []}
          post_notes={@post_notes}
          note_comments={assigns[:note_comments] || %{}}
          comments_enabled={assigns[:comments_enabled]}
          form_action={comments_url}
          post_uuid={@post.uuid}
          form_token={assigns[:comment_form_token]}
          can_comment={can_comment?(assigns)}
        />
        <%!-- Post Footer — same compact muted link as the top, no button chrome. --%>
        <footer class="mt-6 border-t pt-2">
          <.link
            navigate={group_listing_path(@current_language, @group_slug)}
            class="inline-flex items-center gap-1 text-xs text-base-content/50 hover:text-primary transition-colors"
            aria-label={gettext("Back to %{group}", group: @group_name)}
          >
            <.icon name="hero-arrow-left" class="w-3 h-3" /> {@group_name}
          </.link>
        </footer>
      </article>
    </PhoenixKitWeb.Components.LayoutWrapper.app_layout>
    """
  end

  @doc """
  The password form of a protected post (`AccessGate`). Generic on purpose:
  no title, description, image or meta tags of the post — only that the page
  needs a password. Posts back to the page's own URL, where the comment route
  hands `pk_access=unlock` to `AccessGate.unlock/2`.
  """
  def access_password(assigns) do
    ~H"""
    <PhoenixKitWeb.Components.LayoutWrapper.app_layout
      flash={@flash}
      page_title={@page_title}
      current_path={@conn.request_path}
      phoenix_kit_current_scope={assigns[:phoenix_kit_current_scope]}
    >
      <meta name="robots" content="noindex, nofollow" />
      <div class="mx-auto max-w-md px-6 py-16" id="pk-access-password">
        <div class="card bg-base-100 shadow">
          <div class="card-body gap-4">
            <h1 class="card-title text-xl">
              <.icon name="hero-lock-closed" class="w-5 h-5" />
              {gettext("This page is protected")}
            </h1>
            <p class="text-base-content/70">
              {gettext("Enter the password you were given to open it.")}
            </p>
            <div :if={@access_error} class="alert alert-error text-sm" role="alert">
              {@access_error}
            </div>
            <form method="post" action={@access_action} class="space-y-3">
              <input type="hidden" name="_csrf_token" value={Phoenix.Controller.get_csrf_token()} />
              <input type="hidden" name="pk_access" value="unlock" />
              <input type="hidden" name="post_uuid" value={@access_post_uuid} />
              <label class="form-control w-full">
                <span class="label-text mb-1">{gettext("Password")}</span>
                <input
                  type="password"
                  name="password"
                  required
                  autocomplete="current-password"
                  autofocus
                  class="input input-bordered w-full"
                />
              </label>
              <button type="submit" class="btn btn-primary w-full">{gettext("Open")}</button>
            </form>
            <p :if={is_nil(assigns[:phoenix_kit_current_scope])} class="text-sm text-base-content/60">
              <.link href={@access_login_url} class="link">
                {gettext("Have an account? Sign in instead")}
              </.link>
            </p>
          </div>
        </div>
      </div>
    </PhoenixKitWeb.Components.LayoutWrapper.app_layout>
    """
  end

  @doc """
  The 403 page a signed-in reader without the right sees when the site
  shows it (`publishing_access_forbidden_status` = `"403"`); by default such
  a reader gets the missing-post answer instead.
  """
  def access_forbidden(assigns) do
    ~H"""
    <PhoenixKitWeb.Components.LayoutWrapper.app_layout
      flash={@flash}
      page_title={@page_title}
      current_path={@conn.request_path}
      phoenix_kit_current_scope={assigns[:phoenix_kit_current_scope]}
    >
      <meta name="robots" content="noindex, nofollow" />
      <div class="mx-auto max-w-md px-6 py-16 text-center" id="pk-access-forbidden">
        <h1 class="text-xl font-semibold">{gettext("You don't have access to this page")}</h1>
        <p class="mt-2 text-base-content/70">
          {gettext("Ask whoever shared it with you to give your account access.")}
        </p>
      </div>
    </PhoenixKitWeb.Components.LayoutWrapper.app_layout>
    """
  end

  @doc """
  The origin (`scheme://host[:port]`, no trailing slash) absolute public URLs
  are built on — og:url, JSON-LD, feed links, the admin's public-URL copy.
  The same source of truth as core's `PhoenixKit.Utils.Routes.base_url/0`:
  the `site_url` setting, else the host endpoint's configured URL. `nil` when
  neither is set, so a caller falls back to the request it holds.

  Never the request's scheme first: behind a TLS-terminating proxy
  `conn.scheme` (and a LiveView's connect URI) say `http://` on every page.
  """
  @spec public_origin() :: String.t() | nil
  def public_origin do
    case Settings.get_setting_cached("site_url", "") do
      url when is_binary(url) and url != "" -> String.trim_trailing(url, "/")
      _ -> configured_endpoint_origin()
    end
  end

  @doc "`public_origin/0`, falling back to the origin the request arrived on."
  @spec public_origin(Plug.Conn.t()) :: String.t()
  def public_origin(%Plug.Conn{} = conn), do: public_origin() || request_origin(conn)

  @doc """
  The origin the request arrived on — the last resort, see `public_origin/0`.

  The scheme is the proxy's when it says so (`x-forwarded-proto`): behind a
  TLS-terminating proxy `conn.scheme` is the hop's, not the visitor's.
  """
  @spec request_origin(Plug.Conn.t()) :: String.t()
  def request_origin(%Plug.Conn{scheme: scheme, host: host, port: port} = conn) do
    scheme =
      case Plug.Conn.get_req_header(conn, "x-forwarded-proto") do
        [forwarded | _] when forwarded in ["http", "https"] -> forwarded
        _ -> scheme
      end

    "#{scheme}://#{host}#{if port in [80, 443], do: "", else: ":#{port}"}"
  end

  # The endpoint's `url:` config — but an endpoint that never got one answers
  # `http://localhost:4000`, and that placeholder must not beat the request
  # the visitor actually made (a dev box served the listing's public URL as
  # localhost for exactly this reason).
  @placeholder_hosts ~w(localhost 127.0.0.1 0.0.0.0 [::1] ::1)

  defp configured_endpoint_origin do
    with {:ok, url} when is_binary(url) and url != "" <- Config.get_parent_endpoint_url(),
         %URI{host: host} when is_binary(host) and host not in @placeholder_hosts <-
           URI.parse(url) do
      String.trim_trailing(url, "/")
    else
      _ -> nil
    end
  end

  @doc """
  Builds the public URL for a group listing page.
  Omits the locale prefix when the site is effectively single-language.
  Can also omit the default-language prefix when that setting is enabled.
  """
  @spec group_listing_path(String.t() | nil, String.t(), keyword() | map()) :: String.t()
  def group_listing_path(language, group_slug, params \\ []) do
    # Segment ≠ identity: a non-owner sibling dialect renders as its full
    # lowercase code ("en-gb"); everything else keeps the base code. The
    # prefix decision uses the ORIGINAL language (only the primary itself
    # may go prefixless).
    segment = LanguageHelpers.public_url_segment(language)

    segments =
      if LanguageHelpers.use_language_prefix?(language),
        do: [segment, group_slug],
        else: [group_slug]

    base_path = build_public_path(segments)

    # Match both `[]` and `%{}` as "no query string" — `Listing.render_group_listing/4`
    # passes `Map.take(params, ["page"])` here, which is a Map. Encoding an empty
    # Map produces `""`, but `base_path <> "?" <> ""` is `"foo?"` — a different
    # URL than `foo` per HTTP. The canonical-URL comparison would then disagree
    # with the request URL forever and the 301 redirect loops to itself.
    case URI.encode_query(params) do
      "" -> base_path
      encoded -> base_path <> "?" <> encoded
    end
  end

  @doc """
  Builds the public URL for a group's RSS feed (`…/<group>/feed.xml`) or a
  term archive's (`…/<group>/category/<slug>/feed.xml`, `…/tag/<tag>/feed.xml`),
  with the same locale-prefix rules as `group_listing_path/3`.
  """
  @spec feed_path(
          String.t() | nil,
          String.t(),
          nil | {:category, String.t()} | {:tag, String.t()}
        ) ::
          String.t()
  def feed_path(language, group_slug, scope \\ nil) do
    segment = LanguageHelpers.public_url_segment(language)

    tail =
      case scope do
        {:category, slug} -> ["category", slug, "feed.xml"]
        {:tag, tag} -> ["tag", tag, "feed.xml"]
        nil -> ["feed.xml"]
      end

    segments =
      if LanguageHelpers.use_language_prefix?(language),
        do: [segment, group_slug | tail],
        else: [group_slug | tail]

    build_public_path(segments)
  end

  @doc """
  Public URL for a category archive (`…/<group>/category/<slug>`) or tag
  archive (`…/<group>/tag/<tag>`).
  """
  @spec term_archive_path(String.t() | nil, String.t(), {atom(), String.t()}) :: String.t()
  def term_archive_path(language, group_slug, {type, value}) do
    segment = LanguageHelpers.public_url_segment(language)

    tail = [to_string(type), value]

    segments =
      if LanguageHelpers.use_language_prefix?(language),
        do: [segment, group_slug | tail],
        else: [group_slug | tail]

    build_public_path(segments)
  end

  @doc """
  Builds a post URL based on mode.
  Omits the locale prefix when the site is effectively single-language.
  Can also omit the default-language prefix when that setting is enabled.

  For slug mode posts, uses the language-specific URL slug (from post.url_slug
  or post.language_slugs[language]) for SEO-friendly localized URLs.

  For timestamp mode posts:
  - If only one post exists on the date, uses date-only URL (e.g., /group/2025-12-09)
  - If multiple posts exist on the date, includes time (e.g., /group/2025-12-09/16:26)
  """
  @spec build_post_url(String.t(), map(), String.t() | url_context() | nil, map() | nil) ::
          String.t()
  def build_post_url(group_slug, post, language_or_context, date_counts \\ nil)

  def build_post_url(group_slug, post, %{__url_context__: true} = ctx, date_counts) do
    case post.mode do
      mode when mode in @timestamp_modes ->
        date = get_timestamp_date(post)
        post_count = timestamp_date_count(post, date_counts, group_slug, date)
        tail = if post_count > 1, do: [date, get_timestamp_time(post)], else: [date]
        build_public_path(context_segments(ctx, [group_slug | tail]))

      # slug mode, and the fallback for anything else: the language's own
      # URL slug for SEO-friendly localized URLs
      _ ->
        url_slug = get_url_slug_for_language(post, ctx.language)
        build_public_path(context_segments(ctx, [group_slug, url_slug]))
    end
  end

  def build_post_url(group_slug, post, language, date_counts),
    do: build_post_url(group_slug, post, url_context(language), date_counts)

  @typedoc "What `url_context/1` returns."
  @type url_context :: %{
          __url_context__: true,
          language: String.t(),
          segment: String.t(),
          prefix?: boolean()
        }

  @doc """
  Everything `build_post_url/4` reads from the settings for `language` (nil:
  the primary language), read once. Building many URLs, pass it in place of
  the language: each URL is then string work only (with `date_counts` for a
  timestamp group, see `build_date_counts/1`, there is no query either). The
  ORIGINAL language keeps its identity for the per-language slug lookup and
  the prefix decision; only the path segment goes through
  `LanguageHelpers.public_url_segment/1`.
  """
  @spec url_context(String.t() | nil) :: url_context()
  def url_context(language) do
    language = language || LanguageHelpers.get_primary_language()

    %{
      __url_context__: true,
      language: language,
      segment: LanguageHelpers.public_url_segment(language),
      prefix?: LanguageHelpers.use_language_prefix?(language)
    }
  end

  defp context_segments(%{prefix?: true, segment: segment}, segments), do: [segment | segments]
  defp context_segments(_ctx, segments), do: segments

  # Gets the URL slug for a specific language
  # Priority:
  # 1. language_slugs map (from cache/mapper — the per-language slugs) when
  #    the requested language resolves to one of its keys
  # 2. Direct url_slug field on post (set by controller for specific language)
  # 3. metadata.url_slug (from content record, current language only)
  # 4. post.slug (post slug fallback)
  #
  # The per-language map MUST outrank the top-level :url_slug: listing maps
  # (Mapper.to_listing_map/5) always fill :url_slug with the PRIMARY
  # language's slug, so checking it first made a custom slug set in any other
  # language unreachable from listing links — cards on /de/... linked the
  # primary slug. When the language does NOT resolve (post has no content in
  # it), the old chain applies unchanged.
  @doc """
  The URL slug a post's public address uses in `language`: the stored
  per-language slug, else `:url_slug`, else `metadata.url_slug`, else the
  post's `:slug`. Never derived from the title. `PublicUrl` hands it to the
  host's `:public_url` hook as the post's `:url_slug`.
  """
  @spec post_url_slug(map(), String.t() | nil) :: String.t() | nil
  def post_url_slug(post, nil), do: post_url_slug_fallback(post)
  def post_url_slug(post, language), do: get_url_slug_for_language(post, language)

  defp post_url_slug_fallback(post) do
    Enum.find_value(
      [
        Map.get(post, :url_slug),
        is_map(Map.get(post, :metadata)) && Map.get(post.metadata, :url_slug),
        Map.get(post, :slug)
      ],
      &(&1 not in [nil, "", false] && &1)
    )
  end

  defp get_url_slug_for_language(post, language) do
    language_slugs = Map.get(post, :language_slugs) || %{}

    resolved_key =
      if map_size(language_slugs) > 0 do
        LanguageHelpers.resolve_language_key(language, Map.keys(language_slugs))
      end

    cond do
      # Per-language slug for the requested (resolved) language
      resolved_key != nil and Map.get(language_slugs, resolved_key) not in [nil, ""] ->
        Map.get(language_slugs, resolved_key)

      # Direct url_slug on post (set by controller)
      Map.get(post, :url_slug) not in [nil, ""] ->
        post.url_slug

      # metadata.url_slug
      is_map(Map.get(post, :metadata)) and Map.get(post.metadata, :url_slug) not in [nil, ""] ->
        post.metadata.url_slug

      # Default to post slug
      true ->
        post.slug
    end
  end

  @doc """
  Builds a public path with explicit date and time (always includes time).
  Used when redirecting from date-only URLs to full timestamp URLs.
  """
  @spec build_public_path_with_time(
          String.t() | nil,
          String.t(),
          String.t() | Date.t(),
          String.t() | Time.t()
        ) :: String.t()
  def build_public_path_with_time(language, group_slug, date, time) do
    segment = LanguageHelpers.public_url_segment(language)

    segments =
      if LanguageHelpers.use_language_prefix?(language),
        do: [segment, group_slug, date, time],
        else: [group_slug, date, time]

    build_public_path(segments)
  end

  @doc """
  A publication date as a reader sees it: the date on the site's clock (an
  instant — a `DateTime` or an ISO 8601 stamp — is moved into the site's
  `time_zone`), written in the site's `date_format` (Settings → General; a
  viewer's country format wins, as everywhere in core). The long format
  (`F j, Y`) keeps this module's translated month names and the language's
  own word order ("11. Dezember 2026"). Text that is no date is returned as
  it is.
  """
  @spec format_date(term()) :: String.t()
  def format_date(%Date{} = date), do: display_date(date)

  def format_date(%DateTime{} = datetime),
    do: datetime |> Constants.to_site_wall() |> DateTime.to_date() |> display_date()

  def format_date(datetime_string) when is_binary(datetime_string) do
    case DateTime.from_iso8601(datetime_string) do
      {:ok, datetime, _} -> format_date(datetime)
      _ -> datetime_string
    end
  end

  def format_date(_), do: ""

  @doc """
  An instant's date and time on the site's clock, in the site's date and
  time formats ("11.12.2026 at 19:00"). Used when several posts share a date.
  """
  @spec format_date_with_time(term()) :: String.t()
  def format_date_with_time(%DateTime{} = datetime) do
    wall = Constants.to_site_wall(datetime)

    gettext("%{date} at %{time}",
      date: display_date(DateTime.to_date(wall)),
      time: display_time(DateTime.to_time(wall))
    )
  end

  def format_date_with_time(datetime_string) when is_binary(datetime_string) do
    case DateTime.from_iso8601(datetime_string) do
      {:ok, datetime, _} -> format_date_with_time(datetime)
      _ -> datetime_string
    end
  end

  def format_date_with_time(_), do: ""

  # A calendar date in the site's (or the viewer's country's) date format.
  # Cached settings: a listing formats one date per card.
  defp display_date(%Date{} = date) do
    settings = SiteSettings.date_time_settings()

    case UtilsDate.viewer_date_format(Map.get(settings, "date_format", "Y-m-d")) do
      "F j, Y" -> locale_strftime(date, gettext("%B %-d, %Y"))
      format -> UtilsDate.format_date(date, format)
    end
  end

  # A wall-clock time in the site's time format (`H:i` or `h:i A`).
  defp display_time(%Time{} = time),
    do:
      UtilsDate.format_time(
        time,
        Map.get(SiteSettings.date_time_settings(), "time_format", "H:i")
      )

  @doc """
  Checks if a post has a publication date to display.
  For timestamp mode, the date comes from the DB fields.
  For slug mode, it comes from metadata.published_at.
  """
  @spec has_publication_date?(map()) :: boolean()
  def has_publication_date?(post) do
    case post.mode do
      mode when mode in @timestamp_modes ->
        # Timestamp mode always has a date (from DB fields)
        post[:date] != nil

      _ ->
        # Slug mode uses metadata.published_at
        published_at = get_in(post, [:metadata, :published_at])
        published_at != nil and published_at != ""
    end
  end

  @doc """
  Formats a post's publication date, including time only when multiple posts exist on the same date.
  """
  @spec format_post_date(map(), String.t(), map() | nil) :: String.t()
  def format_post_date(post, group_slug, date_counts \\ nil) do
    case post.mode do
      mode when mode in @timestamp_modes ->
        # For timestamp mode, use date/time from DB fields
        date = get_timestamp_date(post)
        post_count = timestamp_date_count(post, date_counts, group_slug, date)

        if post_count > 1 do
          format_timestamp_date_with_time(post)
        else
          format_timestamp_date(post)
        end

      _ ->
        format_date(post.metadata.published_at)
    end
  end

  @doc """
  Formats a date for URL.
  """
  @spec format_date_for_url(term()) :: String.t()
  def format_date_for_url(datetime) when is_struct(datetime, DateTime) do
    datetime
    |> Constants.to_site_wall()
    |> DateTime.to_date()
    |> Date.to_iso8601()
  end

  def format_date_for_url(datetime_string) when is_binary(datetime_string) do
    case DateTime.from_iso8601(datetime_string) do
      {:ok, datetime, _} ->
        format_date_for_url(datetime)

      _ ->
        "2025-01-01"
    end
  end

  def format_date_for_url(_), do: "2025-01-01"

  @doc """
  Formats time for URL (HH:MM).
  """
  @spec format_time_for_url(term()) :: String.t()
  def format_time_for_url(datetime) when is_struct(datetime, DateTime) do
    datetime
    |> Constants.to_site_wall()
    |> DateTime.to_time()
    |> Time.truncate(:second)
    |> Time.to_string()
    |> String.slice(0..4)
  end

  def format_time_for_url(datetime_string) when is_binary(datetime_string) do
    case DateTime.from_iso8601(datetime_string) do
      {:ok, datetime, _} ->
        format_time_for_url(datetime)

      _ ->
        "00:00"
    end
  end

  def format_time_for_url(_), do: "00:00"

  @doc """
  Pluralizes a word based on count.
  """
  @spec pluralize(integer(), String.t(), String.t()) :: String.t()
  def pluralize(1, singular, _plural), do: "1 #{singular}"
  def pluralize(count, _singular, plural), do: "#{count} #{plural}"

  @doc """
  Extracts and renders an excerpt from post content.
  Returns content before <!-- more --> tag, or first paragraph if no tag.
  Renders markdown and strips HTML tags for plain text display.
  """
  @spec extract_excerpt(term()) :: String.t()
  def extract_excerpt(content) when is_binary(content) do
    {excerpt_markdown, cut?} =
      case String.split(content, "<!-- more -->", parts: 2) do
        [before, _rest] ->
          # A marker inside a line leaves the paragraph open, so a spoiler
          # may run past it (the page drops the comment and joins the two
          # halves); on a line of its own it ends the paragraph.
          {String.trim(before), not Regex.match?(~r/(?:\A|\n) {0,3}\z/, before)}

        [_] ->
          # The first paragraph with words in it: a gap left at the top of
          # the body (an `&nbsp;` paragraph) is not the excerpt.
          paragraph =
            content
            |> String.split(~r/\n\s*\n/)
            |> Enum.find("", &(not blank_paragraph?(&1)))
            |> String.trim()

          {paragraph, false}
      end

    # PHK components must not reach the preview: rendering a <Note> here
    # would bake its body text AND the notes-section CSS into the excerpt,
    # and a truncated component tag survives tag-stripping as escaped junk.
    # Publication links reduce to their visible text — an excerpt is
    # plain-text-ish, and per-row target resolution would be a read per link.
    # Spoilers are hidden on the page, so they leave the rendered HTML here,
    # found exactly as the page finds them (`Renderer.drop_spoilers/2`).
    html =
      excerpt_markdown
      |> close_open_fence()
      |> Shared.strip_components()
      |> Renderer.post_links_to_text()
      |> Renderer.render_markdown()
      |> Renderer.drop_spoilers(cut: cut?)

    # Strip HTML tags to get plain text
    html
    |> Phoenix.HTML.raw()
    |> Phoenix.HTML.safe_to_string()
    |> strip_html_tags()
    |> decode_basic_entities()
    |> String.trim()
  end

  def extract_excerpt(_), do: ""

  # Whitespace and non-breaking spaces only — what an empty line of the
  # editor is stored as (`&nbsp;` on a line of its own).
  defp blank_paragraph?(paragraph),
    do:
      paragraph |> String.replace(~r/&nbsp;|&#160;|&#xa0;|\x{00A0}/iu, "") |> String.trim() == ""

  # A fence holding a blank line is cut open by the paragraph split above;
  # closed again, its text stays code (as the page shows it) instead of a
  # component the strip and the renderer would remove.
  # A fence is up to three spaces of indent then three or more backticks or
  # tildes (four spaces is indented code, not a fence); the closer repeats
  # the opener's marker.
  defp close_open_fence(markdown) do
    markers = Regex.scan(~r/^ {0,3}(`{3,}|~{3,})/m, markdown, capture: :all_but_first)

    if rem(length(markers), 2) == 1,
      do: markdown <> "\n" <> (markers |> List.last() |> hd()),
      else: markdown
  end

  @description_limit 160
  @sentence_end_re ~r/[.!?…]["'”’»)\]]*(?=\s|$)|[。！？]/u

  @doc """
  Shortens a derived description to at most `limit` graphemes (default 160,
  the length search results and link cards show) for `og:description` and
  `<meta name="description">`.

  Text that fits is returned as is. Otherwise it is cut after the last
  sentence end inside the limit, when that keeps at least a third of it;
  failing that, at the last word boundary, with `…` appended (counted in the
  limit). Lengths are graphemes, never bytes, so an accented letter or an
  emoji is never split. Only for text the module derives: a description the
  author wrote is used whole.
  """
  @spec trim_description(String.t(), pos_integer()) :: String.t()
  def trim_description(text, limit \\ @description_limit)
      when is_binary(text) and is_integer(limit) and limit > 1 do
    text = String.trim(text)

    if String.length(text) <= limit do
      text
    else
      sentence_cut(text, limit) || word_cut(text, limit)
    end
  end

  # The longest prefix within `limit` that ends a sentence. One grapheme past
  # the limit is read too, so a full stop on the limit counts only when
  # whitespace follows it ("3.14" is not a sentence end).
  defp sentence_cut(text, limit) do
    window = String.slice(text, 0, limit + 1)
    max_bytes = byte_size(String.slice(text, 0, limit))

    @sentence_end_re
    |> Regex.scan(window, return: :index)
    |> Enum.map(fn [{start, len}] -> start + len end)
    |> Enum.filter(&(&1 <= max_bytes))
    |> List.last()
    |> case do
      nil ->
        nil

      cut ->
        prefix = window |> binary_part(0, cut) |> String.trim_trailing()
        if String.length(prefix) >= div(limit, 3), do: prefix
    end
  end

  # Cut at the last whitespace inside `limit - 1` graphemes (room for the
  # ellipsis), dropping a trailing comma or dash; one long word is cut hard.
  defp word_cut(text, limit) do
    head = String.slice(text, 0, limit - 1)
    next = String.slice(text, limit - 1, 1)

    head =
      cond do
        String.trim(next) == "" -> head
        String.match?(head, ~r/\s/u) -> Regex.replace(~r/\s+\S*\z/u, head, "")
        true -> head
      end

    String.replace(head, ~r/[\s,;:–—-]+\z/u, "") <> "…"
  end

  # The renderer HTML-escapes text; after tag-stripping the excerpt is plain
  # text that HEEx will escape AGAIN, so "Fish & chips" read "Fish &amp;
  # chips" on every card. Decode the standard named entities back — `&amp;`
  # LAST, or a double-encoded `&amp;lt;` would decode twice.
  defp decode_basic_entities(text) do
    text
    |> String.replace("&nbsp;", " ")
    |> String.replace("&quot;", "\"")
    |> String.replace("&#39;", "'")
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&amp;", "&")
  end

  defp strip_html_tags(html) when is_binary(html) do
    html
    # style/script CONTENT is not prose — removing only the tags used to
    # leave a wall of CSS text in excerpts and inflate reading-time counts.
    |> String.replace(~r/<(style|script)\b[^>]*>.*?<\/\1>/is, " ")
    |> String.replace(~r/<[^>]*>/, " ")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  # Maps the group's post_width setting to a max-width class for the article.
  defp post_width_class("narrow"), do: "max-w-2xl"
  defp post_width_class("wide"), do: "max-w-6xl"
  defp post_width_class(_), do: "max-w-4xl"

  # Estimates reading time from the rendered HTML (min 1 min).
  #
  # The rate is a setting because 200 wpm is an English prose figure, and the
  # label is shown to whoever the site is written for: dense technical writing
  # is read slower, a language with longer words counts fewer of them for the
  # same reading, and a site can simply disagree. Hardcoding it made the one
  # number on the page that is a claim about the READER unarguable.
  defp reading_time_label(html) when is_binary(html) do
    words =
      html
      |> strip_html_tags()
      |> String.split(~r/\s+/, trim: true)
      |> length()

    minutes = max(1, ceil(words / reading_words_per_minute()))
    ngettext("%{count} min read", "%{count} min read", minutes)
  end

  defp reading_time_label(_), do: ""

  @default_reading_wpm 200

  defp reading_words_per_minute do
    case Settings.get_setting_cached("publishing_reading_wpm") do
      nil ->
        @default_reading_wpm

      value when is_integer(value) and value > 0 ->
        value

      value when is_binary(value) ->
        case Integer.parse(value) do
          {n, _} when n > 0 -> n
          _ -> @default_reading_wpm
        end

      _ ->
        @default_reading_wpm
    end
  end

  # Formats a timestamp post's date for display (e.g., "December 31, 2025")
  defp format_timestamp_date(post) do
    cond do
      is_struct(post[:date], Date) ->
        display_date(post.date)

      is_binary(post[:date]) ->
        case Date.from_iso8601(post.date) do
          {:ok, date} -> display_date(date)
          _ -> post.date
        end

      true ->
        format_date(post.metadata.published_at)
    end
  end

  # Formats a timestamp post's date with time for display (e.g., "December 31, 2025 at 03:42")
  defp format_timestamp_date_with_time(post) do
    date_str = format_timestamp_date(post)

    # The post's time is the site's wall clock already (its address).
    time_str =
      case Time.from_iso8601(pad_clock(get_timestamp_time(post))) do
        {:ok, time} -> display_time(time)
        _ -> get_timestamp_time(post)
      end

    gettext("%{date} at %{time}", date: date_str, time: time_str)
  end

  # Gets the date for a timestamp-mode post from post.date field (DB fields)
  # Falls back to metadata.published_at if post.date not available
  defp get_timestamp_date(post) do
    cond do
      # Use post.date from DB fields (e.g., Date struct or "2025-12-31")
      is_struct(post[:date], Date) ->
        Date.to_iso8601(post.date)

      is_binary(post[:date]) ->
        post.date

      # Fallback to metadata.published_at if no post.date
      true ->
        format_date_for_url(post.metadata.published_at)
    end
  end

  # Gets the time for a timestamp-mode post from post.time field (DB fields)
  # Falls back to metadata.published_at if post.time not available
  defp get_timestamp_time(post) do
    cond do
      # Use post.time from DB fields (e.g., "03:42" or ~T[03:42:00])
      is_struct(post[:time], Time) ->
        post.time |> Time.to_string() |> String.slice(0..4)

      is_binary(post[:time]) ->
        # Ensure format is HH:MM (5 chars)
        String.slice(post.time, 0..4)

      # Fallback to metadata.published_at if no post.time
      true ->
        format_time_for_url(post.metadata.published_at)
    end
  end

  defp pad_clock(<<_::binary-size(5)>> = clock), do: clock <> ":00"
  defp pad_clock(clock), do: clock

  defp build_public_path(segments) do
    parts =
      url_prefix_segments() ++
        (segments
         |> Enum.reject(&(&1 in [nil, ""]))
         |> Enum.map(&to_string/1))

    case parts do
      [] -> "/"
      _ -> "/" <> Enum.join(parts, "/")
    end
  end

  defp url_prefix_segments do
    public_url_prefix()
    |> case do
      "/" -> []
      prefix -> prefix |> String.trim("/") |> String.split("/", trim: true)
    end
  end

  @prefix_shape ~r{\A/(?:[A-Za-z0-9_.~-]+(?:/[A-Za-z0-9_.~-]+)*)?\z}

  @doc """
  The path every public Publishing URL starts with: the host's
  `config :phoenix_kit_publishing, public_url_prefix: "/"` when set, else
  PhoenixKit's own `url_prefix`. Setting it lets a host keep the admin under
  `/phoenix_kit` and serve `/blog` at the site root. A value that is not a
  plain path (`/`, `/a`, `/a/b`) is ignored with a warning.
  """
  @spec public_url_prefix() :: String.t()
  def public_url_prefix do
    case Application.get_env(:phoenix_kit_publishing, :public_url_prefix) do
      nil ->
        Config.get_url_prefix()

      prefix when is_binary(prefix) ->
        prefix = if prefix == "/", do: "/", else: String.trim_trailing(prefix, "/")

        if Regex.match?(@prefix_shape, prefix) do
          prefix
        else
          invalid_public_prefix(prefix)
        end

      other ->
        invalid_public_prefix(other)
    end
  end

  # Warned once per value: this runs for every URL built and every request
  # the dispatch sees, so a typo in the config would otherwise fill the log.
  defp invalid_public_prefix(value) do
    key = {__MODULE__, :invalid_public_prefix_warned}

    if :persistent_term.get(key, nil) != value do
      :persistent_term.put(key, value)

      Logger.warning(
        "[Publishing] :public_url_prefix #{inspect(value)} is not a plain path; using PhoenixKit's url_prefix"
      )
    end

    Config.get_url_prefix()
  end

  attr :categories, :list, required: true, doc: "`PublishingCategory` structs, in display order"
  attr :language, :string, required: true
  attr :group_slug, :string, required: true
  attr :class, :any, default: nil
  attr :link, :boolean, default: true, doc: "false renders labels, for use inside a link"

  @doc """
  A row of category chips, each a link to the category's archive page, in the
  category's own colour (`PublishingCategory.color_css/1`, tinted with
  `color-mix`) and icon when it has them; a plain outlined chip otherwise.
  Renders nothing for an empty list.
  """
  def category_chips(assigns) do
    ~H"""
    <div :if={@categories != []} class={["flex min-w-0 max-w-full flex-wrap items-center gap-1.5", @class]}>
      <%= for category <- @categories do %>
        <a
          :if={@link}
          href={term_archive_path(@language, @group_slug, {:category, category.slug})}
          class={chip_class(category)}
          style={chip_style(category)}
          data-category={category.slug}
          title={PublishingCategory.translated_name(category, @language)}
        >
          <.chip_body category={category} language={@language} />
        </a>
        <span
          :if={!@link}
          class={chip_class(category)}
          style={chip_style(category)}
          data-category={category.slug}
          title={PublishingCategory.translated_name(category, @language)}
        >
          <.chip_body category={category} language={@language} />
        </span>
      <% end %>
    </div>
    """
  end

  attr :category, :any, required: true
  attr :language, :string, required: true

  defp chip_body(assigns) do
    ~H"""
    <.icon
      :if={PublishingCategory.icon(@category)}
      name={PublishingCategory.icon(@category)}
      class="size-3 shrink-0"
    />
    <span class="min-w-0 truncate">{PublishingCategory.translated_name(@category, @language)}</span>
    """
  end

  # The chip's colour comes in as the `--pk-cat` custom property, so the
  # tinted classes below are literal (Tailwind sees them) whatever the colour.
  defp chip_class(category) do
    [
      # max-w-full + the name's `truncate` (chip_body/1): a long name ends in
      # "…" inside the chip (full name in its title) instead of spilling out
      # of the card.
      "badge badge-sm gap-1 whitespace-nowrap max-w-full min-w-0",
      if(PublishingCategory.color_css(category),
        do:
          "border-[color-mix(in_oklab,var(--pk-cat)_35%,transparent)] " <>
            "bg-[color-mix(in_oklab,var(--pk-cat)_14%,transparent)] " <>
            "text-[color-mix(in_oklab,var(--pk-cat)_75%,var(--color-base-content))] " <>
            "hover:bg-[color-mix(in_oklab,var(--pk-cat)_24%,transparent)]",
        else: "badge-outline hover:badge-primary"
      )
    ]
  end

  defp chip_style(category) do
    case PublishingCategory.color_css(category) do
      nil -> nil
      css -> "--pk-cat: #{css}"
    end
  end

  @doc """
  The categories of a listing post, in the order of `index` (a map of
  category uuid to `PublishingCategory`, built once per page by the
  controller); uuids that name no category are skipped.
  """
  @spec post_card_categories(map(), map() | nil) :: [PublishingCategory.t()]
  def post_card_categories(_post, nil), do: []

  def post_card_categories(post, index) when is_map(index) do
    uuids = post[:category_uuids] || get_in(post, [:metadata, :category_uuids]) || []

    uuids
    |> Enum.flat_map(&List.wrap(Map.get(index, &1)))
    |> Enum.sort_by(&{&1.position, &1.name})
  end

  @doc false
  # A timestamp group's listing is chronological, so its pager can say
  # Newer/Older; a slug group's order is not about time.
  def listing_order(%{"mode" => "timestamp"} = group) do
    if Map.get(group, "listing_sort", "newest") == "oldest",
      do: :oldest_first,
      else: :newest_first
  end

  def listing_order(_group), do: nil

  @doc false
  # The listing's query params for a page (nil: none), carrying the active
  # category filter, in the order the canonical URL has them.
  def listing_params(assigns, page) do
    filter =
      case assigns[:category_filter] || [] do
        [] -> []
        slugs -> [{"category", Enum.join(slugs, ",")}]
      end

    if page, do: [{"page", page} | filter], else: filter
  end

  @doc false
  # The filter link for one category: it toggles that slug in `?category=`,
  # and always lands on page 1.
  def category_filter_href(assigns, slug) do
    current = assigns[:category_filter] || []
    # the request keeps at most 20 slugs: adding one past that drops the
    # oldest, never the one just picked
    next =
      if slug in current, do: List.delete(current, slug), else: Enum.take(current ++ [slug], -20)

    params = if next == [], do: [], else: [{"category", Enum.join(next, ",")}]
    group_listing_path(assigns.current_language, assigns.group["slug"], params)
  end

  @pagination_styles ~w(numbered compact simple)

  @doc "The pager styles `publishing_pagination_style` may name."
  @spec pagination_styles() :: [String.t()]
  def pagination_styles, do: @pagination_styles

  @doc """
  The site's pager style: `publishing_pagination_style`, `"numbered"` when it
  is unset or names no style.
  """
  @spec pagination_style(String.t() | nil) :: String.t()
  def pagination_style(value) when value in @pagination_styles, do: value
  def pagination_style(_value), do: "numbered"

  @doc """
  The page numbers a pager shows: the first and last page, the current one
  and `radius` either side (2 by default), with `:gap` where pages are left
  out.
  """
  @spec pagination_window(pos_integer(), pos_integer(), non_neg_integer()) ::
          [pos_integer() | :gap]
  def pagination_window(page, total_pages, radius \\ 2) do
    shown =
      [1, total_pages | Enum.to_list(max(page - radius, 1)..min(page + radius, total_pages))]
      |> Enum.uniq()
      |> Enum.sort()

    shown
    |> Enum.zip([nil | shown])
    |> Enum.flat_map(fn
      {n, prev} when is_integer(prev) and n - prev > 1 -> [:gap, n]
      {n, _prev} -> [n]
    end)
  end

  attr :page, :integer, required: true
  attr :total_pages, :integer, required: true
  attr :style, :string, default: "numbered", doc: "`numbered`, `compact` or `simple`"
  attr :path, :any, required: true, doc: "a function from a page number to its URL"
  attr :form_action, :string, required: true, doc: "the listing URL without a page"

  attr :order, :atom,
    default: nil,
    values: [nil, :newest_first, :oldest_first],
    doc: "a chronological listing's order: Previous/Next then read as Newer/Older"

  attr :extra_params, :list,
    default: [],
    doc: "query params the page box keeps (`[{\"category\", \"a,b\"}]`)"

  @doc """
  The pager under a listing, in one of `pagination_styles/0`:

  - `numbered` — first and last page, the current one and two either side
    (one on a phone, where eleven buttons do not fit), Previous and Next.
  - `compact` — Previous, "Page 7 of 62" and Next, with a box to jump to a
    page (a GET form, no JavaScript).
  - `simple` — Previous and Next only.

  Every style wraps rather than widening the page.
  """
  def pager(assigns) do
    assigns =
      assigns
      |> assign(:style, pagination_style(assigns.style))
      |> assign(:page, assigns.page |> max(1) |> min(assigns.total_pages))

    ~H"""
    <nav
      class="mt-8 flex flex-wrap items-center justify-center gap-1 sm:gap-2"
      aria-label={gettext("Pagination")}
      data-pager={@style}
    >
      <.pager_step :if={@page > 1} href={@path.(@page - 1)} rel="prev" style={@style} order={@order} />
      <%= if @style == "numbered" do %>
        <%!-- Two windows, one per screen width: hiding single buttons of one
          window on a phone would leave "1 3 4" without a gap mark. --%>
        <.pager_numbers
          items={pagination_window(@page, @total_pages, 1)}
          page={@page}
          path={@path}
          window="narrow"
          class="join flex-wrap justify-center sm:hidden"
        />
        <.pager_numbers
          items={pagination_window(@page, @total_pages, 2)}
          page={@page}
          path={@path}
          window="wide"
          class="join hidden flex-wrap justify-center sm:inline-flex"
        />
      <% end %>
      <span :if={@style == "compact"} class="px-2 text-sm text-base-content/70" aria-current="page">
        {gettext("Page %{page} of %{total}", page: @page, total: @total_pages)}
      </span>
      <.pager_step
        :if={@page < @total_pages}
        href={@path.(@page + 1)}
        rel="next"
        style={@style}
        order={@order}
      />
      <form
        :if={@style == "compact"}
        method="get"
        action={@form_action}
        class="flex items-center gap-2"
      >
        <label class="flex items-center gap-2 text-sm">
          <span>{gettext("Go to page")}</span>
          <input
            type="number"
            name="page"
            min="1"
            max={@total_pages}
            value={@page}
            required
            inputmode="numeric"
            class="input input-sm w-20"
          />
        </label>
        <input :for={{name, value} <- @extra_params} type="hidden" name={name} value={value} />
        <button type="submit" class="btn btn-sm">{gettext("Go")}</button>
      </form>
    </nav>
    """
  end

  attr :href, :string, required: true
  attr :rel, :string, required: true
  attr :style, :string, required: true
  attr :order, :atom, default: nil

  # Previous / Next: arrows beside the numbers, words where they stand alone
  # (in the compact pager only from `sm` up, so a phone keeps one row).
  defp pager_step(assigns) do
    ~H"""
    <a
      href={@href}
      rel={@rel}
      class={["btn btn-sm sm:btn-md", @style == "numbered" && "px-2 sm:px-4"]}
      aria-label={step_label(@rel, @order)}
    >
      <%= cond do %>
        <% @style == "numbered" and @rel == "prev" -> %>
          «
        <% @style == "numbered" -> %>
          »
        <% @rel == "prev" -> %>
          « <span class={@style == "compact" && "hidden sm:inline"}>{step_label(@rel, @order)}</span>
        <% true -> %>
          <span class={@style == "compact" && "hidden sm:inline"}>{step_label(@rel, @order)}</span> »
      <% end %>
    </a>
    """
  end

  # On a chronological listing the steps say which way in time they go.
  defp step_label("prev", :newest_first), do: gettext("Newer posts")
  defp step_label("next", :newest_first), do: gettext("Older posts")
  defp step_label("prev", :oldest_first), do: gettext("Older posts")
  defp step_label("next", :oldest_first), do: gettext("Newer posts")
  defp step_label("prev", _order), do: gettext("Previous page")
  defp step_label(_rel, _order), do: gettext("Next page")

  attr :items, :list, required: true
  attr :page, :integer, required: true
  attr :path, :any, required: true
  attr :class, :string, required: true
  attr :window, :string, required: true

  defp pager_numbers(assigns) do
    ~H"""
    <span class={@class} data-window={@window}>
      <%= for item <- @items do %>
        <%= cond do %>
          <% item == :gap -> %>
            <span class="join-item btn btn-sm sm:btn-md btn-disabled px-2 sm:px-4" aria-hidden="true">…</span>
          <% item == @page -> %>
            <span class="join-item btn btn-sm sm:btn-md btn-primary px-2 sm:px-4" aria-current="page">
              {item}
            </span>
          <% true -> %>
            <a href={@path.(item)} class="join-item btn btn-sm sm:btn-md px-2 sm:px-4">{item}</a>
        <% end %>
      <% end %>
    </span>
    """
  end

  @doc """
  Pre-computes date counts for timestamp-mode posts to avoid per-post DB queries.

  Returns a map of `%{date_string => count}` for use with `build_post_url/4`
  and `format_post_date/3`.
  """
  @spec build_date_counts([map()]) :: %{optional(String.t()) => pos_integer()}
  def build_date_counts(posts) do
    # Public posts only (`Posts.count_posts_on_date/2` and the date-only
    # route count the same set): a protected post sharing the date must not
    # give a public post's URL its time segment, and a protected post's own
    # URL always has one (`timestamp_date_count/4`).
    posts
    |> Enum.filter(&(&1.mode in @timestamp_modes and Map.get(&1, :access_protected) != true))
    |> Enum.map(&get_timestamp_date/1)
    |> Enum.frequencies()
  end

  # A protected post's URL always carries its time: the date-only form
  # resolves among the PUBLIC posts of the date, so it would name a public
  # sibling. Listing-cache entries carry the `:access_protected` flag; a
  # map without it (a post page, the fallback) is checked by uuid when no
  # counts were passed, the path that queries the database anyway.
  defp timestamp_date_count(post, date_counts, group_slug, date) do
    if protected_post_map?(post, date_counts),
      do: 2,
      else: lookup_date_count(date_counts, group_slug, date)
  end

  defp protected_post_map?(%{access_protected: true}, _date_counts), do: true

  defp protected_post_map?(%{uuid: uuid}, nil) when is_binary(uuid),
    do: PostAccess.protected?(uuid)

  defp protected_post_map?(_post, _date_counts), do: false

  # Looks up date count from pre-computed map, falling back to DB query
  defp lookup_date_count(nil, group_slug, date) do
    Publishing.count_posts_on_date(group_slug, date)
  end

  defp lookup_date_count(date_counts, _group_slug, date) when is_map(date_counts) do
    Map.get(date_counts, date, 0)
  end

  @doc """
  Resolves a featured image URL for a post, falling back to the original variant.
  """
  @spec featured_image_url(map(), String.t()) :: String.t() | nil
  def featured_image_url(post, variant \\ "medium") do
    uuid = Map.get(post.metadata, :featured_image_uuid)

    # A protected post's image goes through the kit's file route (the one
    # core's file access guard watches), never a public bucket's own URL.
    if Map.get(post, :access_protected) == true,
      do: signed_featured_image_url(uuid, variant),
      else: resolve_featured_image_url(uuid, variant)
  end

  defp signed_featured_image_url(uuid, variant) when is_binary(uuid) and uuid != "" do
    case Storage.get_file(uuid) do
      nil ->
        nil

      _file ->
        variant =
          if Storage.get_file_instance_by_name(uuid, variant), do: variant, else: "original"

        Storage.URLSigner.signed_url(uuid, variant)
    end
  rescue
    _ -> nil
  end

  defp signed_featured_image_url(_uuid, _variant), do: nil

  defp resolve_featured_image_url(nil, _variant), do: nil
  defp resolve_featured_image_url("", _variant), do: nil

  defp resolve_featured_image_url(file_uuid, variant) when is_binary(file_uuid) do
    Storage.get_public_url_by_uuid(file_uuid, variant) ||
      Storage.get_public_url_by_uuid(file_uuid)
  rescue
    _ -> nil
  end

  @doc """
  Builds language data for the publishing_language_switcher component on public pages.
  Converts the @translations assign to the format expected by the component.
  """
  @spec build_public_translations([map()], term()) :: [map()]
  def build_public_translations(translations, _current_language) do
    translations
    # A disabled/legacy language is not publicly routable — RouterDispatch
    # only rewrites ENABLED locales, so these entries' URLs 404 at the host.
    # The post-page translation list deliberately includes them (admin
    # context); the public switcher must not render dead links. The current
    # entry survives regardless so the switcher never loses its anchor;
    # entries without the flag (listing translations) are enabled-only by
    # construction.
    |> Enum.reject(fn t -> Map.get(t, :enabled) == false and not (t.current || false) end)
    |> Enum.map(fn translation ->
      %{
        code: translation.code,
        display_code: translation.display_code || translation.code,
        name: translation.name,
        flag: translation.flag || "",
        url: translation.url,
        current: translation.current || false,
        status: Constants.status_published(),
        exists: true
      }
    end)
  end

  @doc """
  Resolves the exact language-switcher code to highlight on public pages.
  """
  @spec public_current_language([map()], String.t() | nil) :: String.t() | nil
  def public_current_language(translations, fallback) do
    Enum.find_value(translations, fallback, fn translation ->
      if translation.current do
        translation.code
      end
    end)
  end

  # Locale-aware Calendar.strftime that translates month names via gettext.
  # The format string itself can also be translated (e.g., "%-d %B %Y" for day-first locales).
  # The full names appear only inside a day-month-year date, so a language that
  # inflects the month there (Russian "5 января") translates them in that form;
  # the abbreviations are also the timeline rail's standalone labels.
  defp locale_strftime(date_or_datetime, format) do
    Calendar.strftime(date_or_datetime, format,
      month_names: fn month ->
        Enum.at(translated_month_names(), month - 1)
      end,
      abbreviated_month_names: fn month ->
        Enum.at(translated_abbreviated_month_names(), month - 1)
      end
    )
  end

  defp translated_month_names do
    [
      gettext("January"),
      gettext("February"),
      gettext("March"),
      gettext("April"),
      gettext("May"),
      gettext("June"),
      gettext("July"),
      gettext("August"),
      gettext("September"),
      gettext("October"),
      gettext("November"),
      gettext("December")
    ]
  end

  defp translated_abbreviated_month_names do
    [
      gettext("Jan"),
      gettext("Feb"),
      gettext("Mar"),
      gettext("Apr"),
      # Its own context: English writes the full name and the abbreviation the
      # same, and one shared msgid gave Italian full dates the abbreviation
      # ("05 Mag 2026").
      pgettext("month abbreviation", "May"),
      gettext("Jun"),
      gettext("Jul"),
      gettext("Aug"),
      gettext("Sep"),
      gettext("Oct"),
      gettext("Nov"),
      gettext("Dec")
    ]
  end
end
