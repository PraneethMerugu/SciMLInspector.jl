# Scripts, and how far to trust them

Export writes a runnable `remake`/`solve` script (`export_item`) and parameter patch (`export_parameter_patch`). A live item is exported from its provenance: its parents are solved up to each fork, and edits made while steering are replayed by a `DiscreteCallback` at the times they were made. Each script starts with its faithfulness:

- *Exact*: the script recomputes the run, up to solver tolerance and rounding (not bitwise).
- *Assumed options*: the script recomputes the run that is shown, but an edited run was solved with options that were only assumed, so your own options might have given another one.
- *Unverified*: the script solves the same problem, but a saved solution does not store its tolerances or callbacks, so the run may have used others. The defaults are assumed. It becomes *Exact* once solving the unchanged problem has reproduced the run.
- *Same distribution*: a stochastic run with other noise. Used for edited, rewound and forked stochastic runs, because replaying their noise is not verified in general.
- *From t = …*: only the run after that time.
- *Not reproducible*: the page and the script give the reason.

Options that cannot be written as code, such as a callback given to `solve`, are taken from a variable `options` that you define, for example `options = (; callback = cb)`. The script and the page say which ones it needs.

Scripts for saved solutions reproduce the saving grid (`saveat`) and, for stochastic runs, the seed the solve used; solver tolerances are not stored in a solution, so defaults are assumed. Patches list tunable parameters only.
