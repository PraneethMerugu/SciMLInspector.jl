# ModelingToolkit models

Support for symbolic models is loaded with `ModelingToolkitBase` or `ModelingToolkit`.

- The parameter catalog lists the system's declared parameters only (no internal `Initial(...)` parameters).
- `tunable = false` parameters are shown read-only and cannot be steered.
- `description` and unit metadata appear as tooltips and in the static parameter list.
- A "Model" section lists differential, algebraic, and observed equations (`dx/dt ~ …`).
- Subsystem namespaces (`sub₊k`) group the parameter sliders.
- Exported scripts use symbolic maps (`remake(prob; p = [sys.sub.k => 0.8])`), so they need the system bound to `sys` and stay valid if parameter order changes.
