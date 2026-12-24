# What is supported

Results of `test/test_support.jl` on 2026-12-24 with Julia 1.13.4. Every one of the 102 rows is one kind of run. The reference is a plain
`solve` outside this package.

- *yes*: the numbers agree. *labeled*: the script cannot give the same numbers, and the page and the script say so. For random runs that
  is the label *Same distribution*.
- *refused*: the page says why it cannot do this.
- An empty cell does not apply.

For edited, forked and rewound random runs the numbers are not compared. Where the mean and the variance at the end are known, they are
checked over 300 runs. Ensembles, nonlinear problems and memoized runs have their own tests and are not in this table.

What the table does not show:

- Solving a finished run again needs the options that were given to `solve` whenever they matter. The page checks this and asks for them.
- DAEs need OrdinaryDiffEqNonlinearSolve loaded to go on after an edit that violates their algebraic equations.
- Callbacks that use global variables or draw random numbers are not covered: a rewind or a fork does not take those back.
- Boundary value problems, and models that hold a reference to a module, are not supported.

| Run | shown | live | edit | fork | rewind | own integrator | solve again | scripts |
|---|---|---|---|---|---|---|---|---|
| Tsit5 | yes | yes | yes | yes | yes | yes | yes | yes |
| Tsit5, default tolerances | yes | yes | yes | yes | yes | yes | yes | yes |
| Vern7 | yes | yes | yes | yes | yes | yes | yes | yes |
| Vern9, lazy interpolant | yes | yes | yes | yes | yes | yes | yes | yes |
| BS3 | yes | yes | yes | yes | yes | yes | yes | yes |
| DP5 | yes | yes | yes | yes | yes | yes | yes | yes |
| Euler, fixed step | yes | yes | yes | yes | yes | yes | yes | yes |
| RK4, fixed step | yes | yes | yes | yes | yes | yes | yes | yes |
| Tsit5, fixed step | yes | yes | yes | yes | yes | yes | yes | yes |
| Rodas5P, stiff | yes | yes | yes | yes | yes | yes | yes | yes |
| Rosenbrock23, stiff | yes | yes | yes | yes | yes | yes | yes | yes |
| KenCarp4, stiff | yes | yes | yes | yes | yes | yes | yes | yes |
| TRBDF2, stiff | yes | yes | yes | yes | yes | yes | yes | yes |
| FBDF, stiff | yes | yes | yes | yes | yes | yes | yes | yes |
| QNDF, stiff | yes | yes | yes | yes | yes | yes | yes | yes |
| RadauIIA5, stiff | yes | yes | yes | yes | yes | yes | yes | yes |
| default algorithm, stiff | yes | yes | yes | yes | yes | yes | yes | yes |
| AutoTsit5(Rosenbrock23), stiff | yes | yes | yes | yes | yes | yes | yes | yes |
| ImplicitEuler, fixed step | yes | yes | yes | yes | yes | yes | yes | yes |
| CVODE_BDF (Sundials) | yes | yes | yes | yes | yes | yes | yes | yes |
| Robertson, Rodas5P | yes | yes | yes | yes | yes | yes | yes | yes |
| second order, Tsit5 | yes | yes | yes | yes | yes | yes | yes | yes |
| second order, KahanLi8 | yes | yes | yes | yes | yes | yes | yes | yes |
| second order, VelocityVerlet | yes | yes | yes | yes | yes | yes | yes | yes |
| dynamical, KahanLi8 | yes | yes | yes | yes | yes | yes | yes | yes |
| split, KenCarp4 | yes | yes | yes | yes | yes | yes | yes | yes |
| discrete map | yes | yes | yes | yes | yes | yes | yes | yes |
| discrete map, whole numbers | yes | yes | yes | yes | yes | yes | yes | yes |
| mass-matrix DAE, Rodas5P | yes | yes | yes | yes | yes | yes | yes | yes |
| mass-matrix DAE, FBDF | yes | yes | yes | yes | yes | yes | yes | yes |
| DAE whose algebraic equation has the parameter | yes | yes | yes | yes | yes | yes | yes | yes |
| DAE whose algebraic equation has the parameter, FBDF | yes | yes | yes | yes | yes | yes | yes | yes |
| backward in time | yes | yes | yes | yes | yes | yes | yes | yes |
| explicit time dependence | yes | yes | yes | yes | yes | yes | yes | yes |
| no parameters | yes | yes |  | yes | yes | yes |  | yes |
| fully implicit DAE | yes | yes | yes | yes | yes | yes | yes | yes |
| fully implicit DAE, IDA (Sundials) | yes | yes | yes | yes | yes | yes | yes | yes |
| constant delay, Tsit5 | yes | yes | yes | yes | yes | yes | yes | yes |
| constant delay, BS3 | yes | yes | yes | yes | yes | yes | yes | yes |
| constant delay, Rodas5P | yes | yes | yes | yes | yes | yes | yes | yes |
| state-dependent delay | yes | yes | yes | yes | yes | yes | yes | yes |
| delay with a dose | yes | yes | yes | yes | yes | yes | yes | yes |
| stochastic delay | yes | yes | yes | refused | refused | refused | yes | yes, labeled |
| EM, fixed step | yes | yes | yes | yes | yes | yes | yes | yes, labeled |
| SOSRI | yes | yes | yes | yes | yes | yes | yes | yes, labeled |
| SRIW1 | yes | yes | yes | yes | yes | yes | yes | yes, labeled |
| ImplicitEM | yes | yes | yes | yes | yes | yes | yes | yes, labeled |
| noise that is not diagonal, EM | yes | yes | yes | yes | yes | yes | yes | yes, labeled |
| scalar out-of-place noise | yes | yes | yes | yes | yes | yes | yes | yes, labeled |
| random ODE | yes | yes | yes | yes | yes | yes | yes | yes, labeled |
| constant rate, Direct | yes | yes | yes | yes | yes | yes | yes | yes, labeled |
| constant rate, RSSA | yes | yes | yes | yes | yes | yes | yes | yes, labeled |
| mass action | yes | yes | yes | yes | yes | yes | yes | yes, labeled |
| jumps on an ODE, variable rate | yes | yes | yes | yes | yes | yes | yes | yes, labeled |
| jumps on an ODE, constant rate | yes | yes | yes | yes | yes | yes | yes | yes, labeled |
| jumps on an SDE | yes | yes | yes | yes | yes | yes | yes | yes, labeled |
| tau leaping | yes | yes | yes | yes | yes | refused | yes | yes, labeled |
| static vectors | yes | yes | yes | yes | yes | yes | yes | yes |
| static vectors, Rodas5P | yes | yes | yes | yes | yes | yes | yes | yes |
| a number | yes | yes | yes | yes | yes | yes | yes | yes |
| Float32 | yes | yes | yes | yes | yes | yes | yes | yes |
| BigFloat | yes | yes | yes | yes | yes | yes | yes | yes |
| complex | yes | yes | yes | yes | yes | yes | yes | yes |
| matrix | yes | yes | yes | yes | yes | yes | yes | yes |
| ArrayPartition | yes | yes | yes | yes | yes | yes | yes | yes |
| ComponentArray | yes | yes | yes | yes | yes | yes | yes | yes |
| named states and parameters | yes | yes | yes | yes | yes | yes | yes | yes |
| parameters in a named tuple | yes | yes | yes | yes | yes | yes | yes | yes |
| parameters in a tuple | yes | yes | yes | yes | yes | yes | yes | yes |
| saveat | yes | yes | yes | yes | yes | yes | yes | yes |
| save_idxs | yes | yes | yes | yes | yes | yes | yes | yes |
| save_everystep = false | yes | yes | yes | yes | yes | yes | yes | yes |
| save_start = false | yes | yes | yes | yes | yes | yes | yes | yes |
| dense = false | yes | yes | yes | yes | yes | yes | yes | yes |
| tstops, dtmax | yes | yes | yes | yes | yes | yes | yes | yes |
| d_discontinuities | yes | yes | yes | yes | yes | yes | yes | yes |
| isoutofdomain | yes | yes | yes | yes | yes | yes | yes | yes |
| abstol for each state | yes | yes | yes | yes | yes | yes | yes | yes |
| continuous: bouncing ball | yes | yes | yes | yes | yes | yes | yes | yes |
| continuous: bouncing ball, FBDF | yes | yes | yes | yes | yes | yes | yes | yes |
| continuous: ends the run | yes | yes | yes | yes | yes | yes | yes | yes |
| vector: two walls | yes | yes | yes | yes | yes | yes | yes | yes |
| discrete: dose at a stop | yes | yes | yes | yes | yes | yes | yes | yes |
| discrete: changes a parameter | yes | yes | yes | yes | yes | yes | yes | yes |
| discrete: changes the edited parameter | yes | yes | yes | yes | yes | yes | yes | yes |
| callback given as an option | yes | yes | yes | yes | yes | yes | yes | yes |
| preset times | yes | yes | yes | yes | yes | yes | yes | yes |
| periodic | yes | yes | yes | yes | yes | yes | yes | yes |
| periodic, FBDF | yes | yes | yes | yes | yes | yes | yes | yes |
| saving values | yes | yes | yes | yes | yes | yes | yes | yes |
| counter in a closure | yes | yes | yes | yes | yes | yes | yes | yes |
| projection on a manifold | yes | yes | yes | yes | yes | yes | yes | yes |
| step limiter | yes | yes | yes | yes | yes | yes | yes | yes |
| ends at a steady state | yes | yes | yes | yes | yes | yes | yes | yes |
| two callbacks | yes | yes | yes | yes | yes | yes | yes | yes |
| changes the number of states | yes | yes | yes | yes | yes | yes | yes | yes |
| model with observed quantities | yes | yes | yes | yes | yes | yes | yes | yes |
| nested model | yes | yes | yes | yes | yes | yes | yes | yes |
| model of a DAE | yes | yes | yes | yes | yes | yes | yes | yes |
| model of a DAE, algebraic parameter | yes | yes | yes | yes | yes | yes | yes | yes |
| initial value from a parameter | yes | yes | yes | yes | yes | yes | yes | yes |
| model with an event | yes | yes | yes | yes | yes | yes | yes | yes |

To make this table again, run `test/test_support.jl` with `SCIML_INSPECTOR_SUPPORT_TABLE=results.tsv` and then
`julia test/support/table.jl results.tsv`.
