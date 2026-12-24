# `data-si-role` contract for the browser tests

The browser spec (`inspector.spec.mjs`) finds elements only by `data-si-role`, so these names are the contract
between the interface and its tests.

## Current roles (Phase 5)

| Area | Roles |
|---|---|
| Expression | `expr`, `expr-eval`, `expr-clear`, `expr-status`, `expr-error` |
| Live | `play`, `step`, `stride`, `stride-error`, `watch`, `watch-set`, `watch-status`, `watch-error`, `checkpoint`, `checkpoint-text`, `rewind`, `live-message`, `live-error`; on narrow pages also `bar` with `bar-play`, `bar-step` (saved runs: `bar-prev`, `bar-next`) and `bar-time` |
| Clock | `frame` (slider: frames of a saved run, or the time over all visible items of a live view), `prev`, `next`, `frame-label` (saved runs), `follow-live`, `follow-state` (attribute `data-on`) |
| Selection | `selection` (attribute `data-status`: `none`, `present`, `absent`, `moved`), `selection-state`, `selection-clear` |
| Plots | `plots` (attribute `data-layout`), `plot-$(k)` (attributes `data-kind`, `data-selected`, `data-encoding`), `plot-head-$(k)` (a click shows the settings of the plot), `plot-type-$(k)`, `plot-legend-$(k)`, `plot-link-cursor-$(k)`, `plot-link-selection-$(k)` (attribute `aria-pressed`), `plot-remove-$(k)`, `plot-add`, `plot-add-$(kind)` (attribute `aria-disabled`), `plot-layout`, `plot-reset`, `plot-busy`, `plot-message` |
| Plot settings | `plot-settings-$(k)` (hidden unless plot `k` is selected), `plot-encoding-$(k)`, `plot-own-$(k)`, `plot-error-$(k)`, `tool-$(k)`, `tool-note-$(k)` (why the chosen tool does not apply); phase: `plot-axes-$(k)`; field: `plot-range-$(k)`, `plot-colors-$(k)`, `plot-slice-axis-$(k)`, `plot-slice-$(k)`; time series: `plot-series-$(k)`, `plot-link-series-$(k)`, `legend-$(k)`; ensembles: `plot-x-$(k)`, `plot-y-$(k)`, `plot-metric-$(k)`, `plot-reduce-$(k)`, `plot-with-$(k)`, `plot-headline-$(k)` |
| Items | `items`, `item-$(id)` (row; attributes `data-active`, `data-visible`), `item-steer-$(id)`, `item-eye-$(id)`, `item-source-$(id)`, `item-badge-$(id)`, `item-plot-$(id)-$(k)` (drawn in plot `k`), `item-rename-$(id)`, `item-name-$(id)` (the field while a run is renamed), `item-remove-$(id)` (runs: the second click removes; pinned members), `item-select-$(id)` (pinned members), `items-error` |
| Ensemble items | `items-filter` (more than 12 members), `condition-$(k)`, `condition-expand-$(k)`, `condition-mode-$(k)`, `condition-eye-$(k)` (conditions with one member, instead of expand and mode), `member-$(i)`, `member-pin-$(i)` |
| Fork dialog | `fork-open`, `fork-panel` (attribute `data-open`), `fork-title`, `fork-state`, `fork-param-$(name)`, `fork-history` (delay problems), `fork-init` (DAEs), `fork-preview`, `fork-badge`, `fork-error`, `fork-confirm`, `fork-cancel` |
| Parameters | `parameters`, `params`, `params-fixed`, `param-$(name)`, `param-input-$(name)`, `param-reset-$(name)`, `param-bind-note-$(name)` |
| Notebook cell | `cell-view` (the iframe in the notebook page), `cell-view-note` (shown when its page does not answer) |
| Export | `export`, `export-workspace`, `export-code`, `export-patch`, `export-stale`, `copy` |

Sections are found by `data-si-section`; those that fold are `details` elements, which the spec opens on every page.

`$(id)` is the item id (`A`, `B`, `ens`, `pin-9`); `$(k)` is the 1-based plot slot
(for conditions, the condition number), `$(i)` a member number and `$(kind)` a plot id such as `phase` or `map`.
