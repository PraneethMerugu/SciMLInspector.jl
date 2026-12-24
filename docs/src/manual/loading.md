# Loading time

Installing or updating SciMLInspector compiles the views ahead of time, so that the first one opens within seconds. This takes about 45 seconds more and about 70 MB on disk. It opens a port on `127.0.0.1` for a moment; where that is not allowed, less is compiled ahead and the installation still succeeds.

If you work on SciMLInspector itself, every edit would repeat this. Turn it off for one environment with a file `LocalPreferences.toml` next to its `Project.toml`:

```toml
[SciMLInspector]
precompile_workload = false
```

The first view of a session then takes about half a minute. SciMLInspector must be listed in that `Project.toml`. Delete the entry to turn it on again; each change precompiles the package once.
