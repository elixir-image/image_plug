# TODO

Post-v0.1.0 feature gaps. Each adapter ships with a documented gap matrix (`✅` / `⚠️` / `❌`) in `guides/<provider>_conformance.md`; the items below would close the remaining `⚠️` and `❌` entries.

## Open

* [ ] **ICC profile aliases** — `Image.to_colorspace/3` works through a directly constructed `Ops.IccTransform{profile, intent}`, but URL tokens like `cs_adobergb1998` still return `:unsupported_option` because custom ICC paths are deliberately never synthesised from URL strings. An application-level `:icc_aliases` option could map known tokens to local profile paths.

* [ ] **AI-driven background removal** — a new `Ops.RemoveBackground{}` IR op whose interpreter clause delegates to `Image.Background.remove/2` from `:image_vision` only when `Code.ensure_loaded?(Image.Background)`, following the `Image.Plug.FaceAware` pattern. Maps to ImageKit `e-bgremove` / `e-removedotbg`.

* [ ] **Animated-image frame trim** — ImageKit `tr=t-<from>-<to>`. Needs `Image.extract_frames/3` or a pages-by-time-range helper in `:image`.

* [ ] **Content-aware auto-contrast** — ImageKit `e-contrast` is approximated as `Adjust{contrast: 1.1}`; one of the `enhance/1` family would be sharper.

## Deferred

* [ ] **Auto-quality model** — a content-aware quality picker for Cloudinary `q_auto`. Out of scope for `Image`; would need a calibrated heuristic.

* [ ] **Other AI-driven calls** — super-resolution and generative edits. A permanent `:image` gap; they live in `:image_vision`, and only the face-aware wire-up pattern would transplant cleanly.
