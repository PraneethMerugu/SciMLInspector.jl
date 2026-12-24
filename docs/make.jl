# Builds the documentation: julia --project=docs docs/make.jl
using Documenter, SciMLInspector
using CairoMakie: CairoMakie      # draws the pictures

cp(joinpath(@__DIR__, "..", "assets", "screenshot.png"), joinpath(mkpath(joinpath(@__DIR__, "src", "assets")), "screenshot.png"); force = true)

makedocs(;
    sitename = "SciMLInspector.jl",
    modules = [SciMLInspector],
    checkdocs = :public,
    repo = Remotes.GitHub("PraneethMerugu", "SciMLInspector.jl"),
    format = Documenter.HTML(;
        prettyurls = get(ENV, "CI", "false") == "true",
        canonical = "https://praneethmerugu.github.io/SciMLInspector.jl",
        size_threshold = 400_000,
        example_size_threshold = 0,         # pictures go into files
    ),
    pages = [
        "Home" => "index.md",
        "Examples" => [
            "A finished run" => "examples/saved.md",
            "Steering and forking" => "examples/steering.md",
            "Repeated doses" => "examples/doses.md",
            "A field" => "examples/field.md",
            "A parameter sweep" => "examples/sweep.md",
            "A symbolic model" => "examples/symbolic.md",
        ],
        "Manual" => [
            "manual/views.md", "manual/steering.md", "manual/resolve.md", "manual/scripts.md", "manual/ensembles.md",
            "manual/modelingtoolkit.md", "manual/notebooks.md", "manual/loading.md",
        ],
        "What is supported" => "support.md",
        "Supporting a new model type" => "extending.md",
        "Reference" => "reference.md",
    ],
)

deploydocs(; repo = "github.com/PraneethMerugu/SciMLInspector.jl", devbranch = "main")
