# Changes

The format follows [Keep a Changelog](https://keepachangelog.com), and version numbers follow [SemVer](https://semver.org).

## Unreleased

First public version.

- Views of finished runs, live runs, ensembles and scalar results, in a web page, KaimonSlate, BonitoBook and other Bonito apps.
- Live runs can be stepped, edited, rewound, restarted and forked, with breakpoints and click tools.
- Finished runs are solved again when a parameter or an initial value is changed.
- Every run, and every arrangement of plots, can be exported as a script that says how exactly it repeats the run.
- Runs in which the solver found the same event again are reported, and a live run pauses there.
- Makie recipes for phase portraits, time series, step sizes and fields.
- About 100 combinations of problem, solver, state and callback are tested against plain solves.
