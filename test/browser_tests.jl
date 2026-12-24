# Headless-Chromium end-to-end tests (opt-in: SCIML_INSPECTOR_TEST_GROUP=browser or
# SCIML_INSPECTOR_BROWSER=1). Requires `node` on PATH, `npm install` in test/browser
# (playwright-core), and a Chrome/Chromium binary (CHROME_PATH, default
# /usr/bin/google-chrome). WebGL comes from SwiftShader, so no GPU is needed.

using Test
using Sockets: Sockets

const BROWSER_DIR = joinpath(@__DIR__, "browser")
include(joinpath(BROWSER_DIR, "serve_fixtures.jl"))

function _free_port()
    srv = Sockets.listen(Sockets.IPv4("127.0.0.1"), 0)
    port = Int(Sockets.getsockname(srv)[2])
    close(srv)
    return port
end

function _parse_results(path)
    # results are a flat JSON array of {name, ok, detail}; avoid a JSON dependency
    txt = read(path, String)
    out = NamedTuple{(:name, :ok, :detail), Tuple{String, Bool, String}}[]
    unq(s) = replace(s, "\\\"" => "\"", "\\n" => "\n", "\\\\" => "\\")
    for m in eachmatch(r"\{\s*\"name\":\s*\"((?:[^\"\\]|\\.)*)\",\s*\"ok\":\s*(true|false),\s*\"detail\":\s*\"((?:[^\"\\]|\\.)*)\"\s*\}", txt)
        push!(out, (; name = unq(m[1]), ok = m[2] == "true", detail = unq(m[3])))
    end
    return out
end

@testset "browser (headless Chromium + WebGL)" begin
    node = Sys.which("node")
    chrome = get(ENV, "CHROME_PATH", "/usr/bin/google-chrome")
    have_pw = isdir(joinpath(BROWSER_DIR, "node_modules", "playwright-core"))
    if node === nothing || !isfile(chrome) || !have_pw
        @warn "Skipping browser tests" node chrome playwright_core_installed = have_pw
        @test_skip false
    else
        port = _free_port()
        server, views = serve_fixtures(port)
        port = server.port  # Bonito may fall back to another free port
        results_file = tempname() * ".json"
        try
            cmd = Cmd(
                `$node inspector.spec.mjs http://127.0.0.1:$port $results_file`;
                dir = BROWSER_DIR, env = merge(ENV, Dict("CHROME_PATH" => chrome)), ignorestatus = true
            )
            proc = run(pipeline(cmd; stdout = stdout, stderr = stderr))
            @test isfile(results_file)
            results = isfile(results_file) ? _parse_results(results_file) : []
            @test length(results) >= (haskey(ENV, "SCIML_INSPECTOR_BROWSER_ONLY") ? 1 : 30)
            for r in results
                r.ok || @error "browser check failed" r.name r.detail
                @test r.ok
            end
            @test proc.exitcode == 0
            # /bound-domain: only values the notebook control can take were written back
            if occursin("host", get(ENV, "SCIML_INSPECTOR_BROWSER_ONLY", "host"))
                @test !any(w -> w[2] == 4.725, DOMAIN_WRITES)
                @test (:a, 1.25) in DOMAIN_WRITES
            end
        finally
            close(server)
            for v in values(views)
                close(v)
            end
            rm(results_file; force = true)
        end
    end
end
