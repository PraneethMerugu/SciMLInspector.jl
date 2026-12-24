# Prints the support table from the results of `test_support.jl` (written with SCIML_INSPECTOR_SUPPORT_TABLE):
#     julia test/support/table.jl results.tsv...
const COLUMNS = [
    "shown" => ["saved", "saved_drawn", "live_drawn"], "live" => ["live", "moments_restart", "restart"],
    "edit" => ["edit"], "fork" => ["fork", "fork_param", "fork_state", "moments_fork", "moments_fork_param"],
    "rewind" => ["rewind", "moments_rewind"], "own integrator" => ["given_integrator"],
    "solve again" => ["again", "again_default", "again_guess"], "scripts" => ["*_script"],
]
rows = [split(l, '\t') for f in ARGS for l in eachline(f)]
names = unique(first.(rows))
picks(ops, op) = op in ops || (ops == ["*_script"] && endswith(op, "_script"))
function mark(found)
    any(in(("wrong",)), found) && return "WRONG"
    "error" in found && return "error"
    kept = filter(!in(("na",)), found)
    isempty(kept) && return ""
    "ok" in kept && return "labeled" in kept ? "yes, labeled" : "yes"
    return "labeled" in kept ? "labeled" : "refused"
end
println("| Run | ", join(first.(COLUMNS), " | "), " |\n|---", "|---"^length(COLUMNS), "|")
for n in names
    cells = map(COLUMNS) do (_, ops)
        # another run than the one asked about may be refused: options that the user did not give
        mark([r[3] for r in rows if r[1] == n && picks(ops, r[2]) && !(r[2] == "again_guess" && r[3] == "refused") && !(r[2] == "saved_script" && r[3] == "labeled")])
    end
    println("| ", n, " | ", join(cells, " | "), " |")
end
