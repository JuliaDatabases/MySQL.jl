using Test, MySQL, DBInterface, Tables, Dates, Harbor
using DataStrings: DataString, DataBytes
const DecimalResult = MySQL.DataDecimals.DecimalValue{MySQL.DataDecimals.Int256}

const MYSQL_IMAGE_REF = get(ENV, "MYSQL_IMAGE", "mysql:8")
const MYSQL_TEST_USER = "root"
const MYSQL_TEST_PASSWORD = ""

struct MySQLTestConfig
    host::String
    port::Int
    user::String
    password::String
end

const TEST_CONFIG = Ref{Union{Nothing, MySQLTestConfig}}(nothing)
const TEST_OPTION_FILE = Ref{Union{Nothing, String}}(nothing)

function parse_image_ref(ref::String)
    slash = findlast('/', ref)
    colon = findlast(':', ref)
    if colon !== nothing && (slash === nothing || colon > slash)
        return String(ref[begin:prevind(ref, colon)]), String(ref[nextind(ref, colon):end])
    end
    return ref, "latest"
end

function docker_available()
    # The live lanes, §8.9 gates, and server integration tests all need Linux server
    # images. Windows CI runners ship the Docker CLI but only Windows-container mode, so a
    # `docker pull mysql:8.4` fails ("no matching manifest for windows/amd64"); skip Docker
    # there. macOS runners have no Docker CLI and are skipped by the check below.
    Sys.iswindows() && return false
    Sys.which("docker") === nothing && return false
    try
        run(pipeline(`docker info`, stdout=devnull, stderr=devnull))
        return true
    catch
        return false
    end
end

function performance_gate_plan(env=ENV; docker::Bool=docker_available())
    docker || return (correctness=false, timing=false)
    # The §8.9 gates (1M-row scans, 64 MiB blob, 100k executemany) are
    # heavy; under CI's coverage instrumentation they blow the test-job time budget, and the
    # behavior manifest already asserts values in the PR live lanes. So under
    # CI they are opt-in via MYSQL_PERF_GATES=1 (the dedicated `perf` job sets it); local runs
    # run them by default. MYSQL_PERF_GATES enables the correctness gates and the timing report
    # together, so a single flag controls the whole §8.9 block.
    gates_default = haskey(env, "CI") ? "0" : "1"
    enabled = get(env, "MYSQL_PERF_GATES", gates_default) != "0"
    return (correctness=enabled, timing=enabled)
end

function pick_port()
    listener = MySQL.Protocol.Reseau.TCP.listen(MySQL.Protocol.Reseau.TCP.loopback_addr(0))
    port = Int(MySQL.Protocol.Reseau.TCP.addr(listener).port)
    close(listener)
    return port
end

test_config() = something(TEST_CONFIG[])
test_host() = test_config().host
test_port() = test_config().port
test_user() = test_config().user
test_password() = test_config().password
test_option_file() = something(TEST_OPTION_FILE[])

connect_mysql(; kw...) = DBInterface.connect(MySQL.Connection, test_host(), test_user(), test_password(); port=test_port(), kw...)

function wait_for_connection(cfg::MySQLTestConfig; timeout::Float64=90.0)
    start_time = time()
    last_err = nothing
    while time() - start_time < timeout
        try
            return DBInterface.connect(MySQL.Connection, cfg.host, cfg.user, cfg.password; port=cfg.port, connect_timeout=2)
        catch err
            last_err = err
            sleep(0.5)
        end
    end
    last_err === nothing && error("MySQL did not become ready")
    error("MySQL did not become ready: $(sprint(showerror, last_err))")
end

function write_option_file(dir::AbstractString, cfg::MySQLTestConfig)
    path = joinpath(dir, "my.ini")
    open(path, "w") do io
        print(io, """
[client]
host=$(cfg.host)
user=$(cfg.user)
port=$(cfg.port)
connect_timeout=30
report-data-truncation=true
password = $(repr(cfg.password))
""")
    end
    return path
end

function with_mysql(f::Function)
    image, tag = parse_image_ref(MYSQL_IMAGE_REF)
    host_port = pick_port()
    env = Dict("MYSQL_ALLOW_EMPTY_PASSWORD" => "yes")
    return Harbor.with_container(
        image;
        tag=tag,
        ports=Dict(3306 => host_port),
        environment=env,
        wait_strategy=(pattern="ready for connections",),
        wait_timeout=120.0,
    ) do _
        cfg = MySQLTestConfig("127.0.0.1", host_port, MYSQL_TEST_USER, MYSQL_TEST_PASSWORD)
        conn = wait_for_connection(cfg)
        DBInterface.close!(conn)
        return f(cfg)
    end
end

@testset "MySQL" begin

@testset "performance gate selection" begin
    @test performance_gate_plan(Dict("CI" => "true"); docker=true) == (correctness=false, timing=false)
    @test performance_gate_plan(Dict("CI" => "true", "MYSQL_PERF_GATES" => "1"); docker=true) == (correctness=true, timing=true)
    @test performance_gate_plan(Dict("CI" => "true", "MYSQL_PERF_GATES" => "0"); docker=true) == (correctness=false, timing=false)
    @test performance_gate_plan(Dict{String, String}(); docker=true) == (correctness=true, timing=true)
    @test performance_gate_plan(Dict{String, String}(); docker=false) == (correctness=false, timing=false)
end

# The Docker integration (live lanes, the GC-thrash leak soak, and the server
# integration tests) is heavy and, on shared CI runners, the soak can hang the Julia 1.12+
# runtime. The cross-platform test matrix therefore runs serverless-only (MYSQL_INTEGRATION=0)
# and a dedicated Linux job on Julia 1.10 runs the integration. Locally it is on by default.
run_integration = docker_available() && get(ENV, "MYSQL_INTEGRATION", "1") != "0"

# Native wire-protocol tests (no database server needed)
include("protocol/runtests.jl")

# JuliaC --trim=safe compilation of the main entrypoints (test/mysql_trim_workload.jl);
# needs no server (scripted loopback peer). Julia 1.12+ only; skip with MYSQL_RUN_TRIM_TESTS=0.
include("trim_compile_tests.jl")

# Native backend against real servers (Harbor containers; skipped without Docker/integration)
if run_integration
    include("protocol/live_tests.jl")
else
    @info "skipping native live lanes (serverless-only run: MYSQL_INTEGRATION=0 or no Docker)"
end

# §8.9 performance/allocation gates on a dedicated server. The timing report is off by
# default on CI (shared-runner wall clock is noisy and slow). MYSQL_PERF_GATES=1 enables
# both timing and correctness/limit/allocation gates when Docker is available. Local runs
# enable both by default; MYSQL_PERF_GATES=0 disables both.
perf_plan = performance_gate_plan()
if perf_plan.correctness
    include("perf/perf_gates.jl")
    PerfGates.with_perf_servers() do plain_port, tls_port
        @testset "performance/allocation gates (§8.9)" begin
            PerfGates.run_correctness_gates(plain_port, tls_port)
            if perf_plan.timing
                if Base.JLOptions().check_bounds == 1
                    # Pkg.test forces --check-bounds=yes, which slows the byte-heavy scan
                    # paths 2-3x. Run only timings in a production-bounds child that drops
                    # inherited coverage instrumentation.
                    script = joinpath(@__DIR__, "perf", "run_perf_gates.jl")
                    project = Base.active_project()
                    cmd = `$(Base.julia_cmd()) --startup-file=no --check-bounds=auto --code-coverage=none --threads=$(Threads.nthreads()) --project=$project $script $plain_port $tls_port`
                    @testset "timing report (production-bounds child)" begin
                        @test success(pipeline(cmd; stdout=stdout, stderr=stderr))
                    end
                else
                    PerfGates.run_timing_gates(plain_port, tls_port)
                end
            else
                @info "skipping §8.9 timing report (MYSQL_PERF_GATES=0); correctness/limit/allocation gates passed"
            end
        end
    end
else
    @info "skipping §8.9 Docker gates (Docker unavailable or MYSQL_PERF_GATES=0)"
end

if !run_integration
    @info "skipping MySQL integration tests (serverless-only run or no Docker)."
    @test true
else
    with_mysql() do cfg
        TEST_CONFIG[] = cfg
        mktempdir() do dir
            TEST_OPTION_FILE[] = write_option_file(dir, cfg)

conn = connect_mysql()
DBInterface.close!(conn)

# https://github.com/JuliaDatabases/MySQL.jl/issues/170
conn = DBInterface.connect(MySQL.Connection, string("mysql://", test_host()), test_user(); port=test_port())
DBInterface.close!(conn)

# AbstractString as a connection parameter or an option
conn = DBInterface.connect(MySQL.Connection, SubString(test_host()), SubString(test_user()), SubString(test_password()); port=test_port(), charset_name=SubString("utf8mb4"))
DBInterface.close!(conn)

# load host/user + options from file
conn = DBInterface.connect(MySQL.Connection, "", ""; option_file=test_option_file())
@test isopen(conn)

DBInterface.execute(conn, "DROP DATABASE if exists mysqltest")
DBInterface.execute(conn, "CREATE DATABASE mysqltest")
DBInterface.execute(conn, "use mysqltest")
DBInterface.execute(conn, """CREATE TABLE Employee
                 (
                     ID INT NOT NULL AUTO_INCREMENT,
                     OfficeNo TINYINT,
                     DeptNo SMALLINT,
                     EmpNo BIGINT UNSIGNED,
                     Wage FLOAT(7,2),
                     Salary DOUBLE,
                     Rate DECIMAL(5, 3),
                     LunchTime TIME,
                     JoinDate DATE,
                     LastLogin DATETIME,
                     LastLogin2 TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                     Initial CHAR(1),
                     Name VARCHAR(255),
                     Photo BLOB,
                     JobType ENUM('HR', 'Management', 'Accounts'),
                     Senior BIT(1),
                     PRIMARY KEY (ID)
                 );""")

DBInterface.execute(conn, """INSERT INTO Employee (OfficeNo, DeptNo, EmpNo, Wage, Salary, Rate, LunchTime, JoinDate, LastLogin, LastLogin2, Initial, Name, Photo, JobType, Senior)
                 VALUES
                 (1, 2, 1301, 3.14, 10000.50, 1.001, '12:00:00', '2015-8-3', '2015-9-5 12:31:30', '2015-9-5 12:31:30', 'A', 'John', 'abc', 'HR', b'1'),
                 (1, 2, 1422, 3.14, 20000.25, 2.002, '13:00:00', '2015-8-4', '2015-10-12 13:12:14', '2015-10-12 13:12:14', 'B', 'Tom', 'def', 'HR', b'1'),
                 (1, 2, 1567, 3.14, 30000.00, 3.003, '12:30:00', '2015-6-2', '2015-9-5 10:05:10', '2015-9-5 10:05:10', 'C', 'Jim', 'ghi', 'Management', b'0'),
                 (1, 2, 3200, 3.14, 15000.50, 2.5, '12:30:00', '2015-7-25', '2015-10-10 12:12:25', '2015-10-10 12:12:25', 'D', 'Tim', 'jkl', 'Accounts', b'1');
              """)

expected = (
  ID         = Int32[1, 2, 3, 4],
  OfficeNo   = Union{Missing, Int8}[1, 1, 1, 1],
  DeptNo     = Union{Missing, Int16}[2, 2, 2, 2],
  EmpNo      = Union{Missing, UInt64}[1301, 1422, 1567, 3200],
  Wage       = Union{Missing, Float32}[3.14, 3.14, 3.14, 3.14],
  Salary     = Union{Missing, Float64}[10000.5, 20000.25, 30000.0, 15000.5],
  Rate       = Union{Missing, DecimalResult}[DecimalResult(1001,3), DecimalResult(2002,3), DecimalResult(3003,3), DecimalResult(2500,3)],
  LunchTime  = Union{Missing, Dates.Time}[Dates.Time(12,00,00), Dates.Time(13,00,00), Dates.Time(12,30,00), Dates.Time(12,30,00)],
  JoinDate   = Union{Missing, Dates.Date}[Date("2015-08-03"), Date("2015-08-04"), Date("2015-06-02"), Date("2015-07-25")],
  LastLogin  = Union{Missing, Timestamp{Second}}[Timestamp{Second}(2015, 9, 5, 12, 31, 30), Timestamp{Second}(2015, 10, 12, 13, 12, 14), Timestamp{Second}(2015, 9, 5, 10, 5, 10), Timestamp{Second}(2015, 10, 10, 12, 12, 25)],
  LastLogin2 = Timestamp{Second}[Timestamp{Second}(2015, 9, 5, 12, 31, 30), Timestamp{Second}(2015, 10, 12, 13, 12, 14), Timestamp{Second}(2015, 9, 5, 10, 5, 10), Timestamp{Second}(2015, 10, 10, 12, 12, 25)],
  Initial    = Union{Missing, DataString}["A", "B", "C", "D"],
  Name       = Union{Missing, DataString}["John", "Tom", "Jim", "Tim"],
  Photo      = Union{Missing, DataBytes}[DataBytes(b"abc"), DataBytes(b"def"), DataBytes(b"ghi"), DataBytes(b"jkl")],
  JobType    = Union{Missing, DataString}["HR", "HR", "Management", "Accounts"],
  Senior     = Union{Missing, MySQL.Bit}[MySQL.Bit(1), MySQL.Bit(1), MySQL.Bit(0), MySQL.Bit(1)],
)

cursor = DBInterface.execute(conn, "select * from Employee")
# 2.0: lastrowid is a snapshot from the cursor's own OK/terminator, so a SELECT cursor
# reports 0 (1.x reported the connection's sticky last insert id)
@test DBInterface.lastrowid(cursor) == 0
@test eltype(cursor) == MySQL.TextRow
@test Tables.istable(cursor)
@test Tables.rowaccess(cursor)
@test Tables.rows(cursor) === cursor
@test Tables.schema(cursor) == Tables.Schema(propertynames(expected), eltype.(collect(expected)))
@test Base.IteratorSize(typeof(cursor)) == Base.HasLength()
@test length(cursor) == 4

row = first(cursor)
@test Base.IndexStyle(typeof(row)) == Base.IndexLinear()
@test length(row) == length(expected)
@test propertynames(row) == collect(propertynames(expected))
for (i, prop) in enumerate(propertynames(row))
    @test getproperty(row, prop) == row[prop] == row[i] == expected[prop][1]
end

res = DBInterface.execute(conn, "select * from Employee") |> columntable
@test length(res) == 16
@test length(res[1]) == 4
@test res == expected

# as a prepared statement
stmt = DBInterface.prepare(conn, "select * from Employee")
cursor = DBInterface.execute(stmt)
@test DBInterface.lastrowid(cursor) == 0
@test eltype(cursor) == MySQL.BinaryRow
@test Tables.istable(cursor)
@test Tables.rowaccess(cursor)
@test Tables.rows(cursor) === cursor
@test Tables.schema(cursor) == Tables.Schema(propertynames(expected), eltype.(collect(expected)))
@test Base.IteratorSize(typeof(cursor)) == Base.HasLength()
@test length(cursor) == 4

row = first(cursor)
@test Base.IndexStyle(typeof(row)) == Base.IndexLinear()
@test length(row) == length(expected)
@test propertynames(row) == collect(propertynames(expected))
for (i, prop) in enumerate(propertynames(row))
    @test getproperty(row, prop) == row[prop] == row[i] == expected[prop][1]
end

res = DBInterface.execute(stmt) |> columntable
@test length(res) == 16
@test length(res[1]) == 4
@test res == expected

@test DBInterface.close!(stmt) === nothing

# insert null row
DBInterface.execute(conn, "INSERT INTO Employee () VALUES ();")
for i = 1:length(expected)
    if i == 1
        push!(expected[i], 5)
    elseif i == 11
    else
        push!(expected[i], missing)
    end
end

res = DBInterface.execute(conn, "select * from Employee") |> columntable
@test length(res) == 16
@test length(res[1]) == 5
for i = 1:length(expected)
    if i != 11
        @test isequal(res[i], expected[i])
    end
end

stmt = DBInterface.prepare(conn, "select * from Employee")
res = DBInterface.execute(stmt) |> columntable
DBInterface.close!(stmt)
@test length(res) == 16
@test length(res[1]) == 5
for i = 1:length(expected)
    if i != 11
        @test isequal(res[i], expected[i])
    end
end

# MySQL.load
MySQL.load(Base.structdiff(expected, NamedTuple{(:LastLogin2, :Senior,)}), conn, "Employee_copy"; limit=4, coltypes=Dict(:Rate=>"DECIMAL(5,3)"), columnsuffix=Dict(:Name=>"CHARACTER SET utf8mb4"), debug=true)
res = DBInterface.execute(conn, "select * from Employee_copy") |> columntable
@test length(res) == 14
@test length(res[1]) == 4
for nm in keys(res)
    @test isequal(res[nm], expected[nm][1:4])
end

#https://github.com/JuliaDatabases/MySQL.jl/issues/226
ct0 = (x = UInt8[1, 22, 23],)
MySQL.load(ct0,conn, debug=true)
#there is no @test invocation here; but the above call failed due to Random not being imported

# https://github.com/JuliaDatabases/MySQL.jl/issues/225
# Test that coltypes parameter allows overriding default SQL types (e.g., BLOB -> LONGBLOB)
ct225 = (
    id = Int32[1, 2],
    data = [UInt8[1, 2, 3], UInt8[4, 5, 6]],
)
MySQL.load(ct225, conn, "test225"; coltypes=Dict(:data => "LONGBLOB"), debug=true)
col_info = DBInterface.execute(conn, "SHOW COLUMNS FROM test225 WHERE Field = 'data'") |> columntable
# the Type column is a text (DataString) or binary (DataBytes) value depending on the server
col_type = col_info.Type[1]
col_type_str = String(col_type)
@test lowercase(col_type_str) == "longblob"
# Also verify data roundtrips correctly
ct225_roundtrip = DBInterface.execute(conn, "SELECT * FROM test225") |> columntable
@test ct225_roundtrip.data == ct225.data

# now test insert/parameter binding
DBInterface.execute(conn, "DELETE FROM Employee")
for i = 1:length(expected)
    if i != 11
        pop!(expected[i])
    end
end

stmt = DBInterface.prepare(conn,
    "INSERT INTO Employee (OfficeNo, DeptNo, EmpNo, Wage, Salary, Rate, LunchTime, JoinDate, LastLogin, LastLogin2, Initial, Name, Photo, JobType, Senior)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)")

DBInterface.executemany(stmt, Base.structdiff(expected, NamedTuple{(:ID,)}))

stmt2 = DBInterface.prepare(conn, "select * from Employee")
res = DBInterface.execute(stmt2) |> columntable
DBInterface.close!(stmt2)
@test length(res) == 16
@test length(res[1]) == 4
for i = 1:length(expected)
    if i != 11 && i != 1
        @test isequal(res[i], expected[i])
    end
end

DBInterface.execute(stmt, [missing, missing, missing, missing, missing, missing, missing, missing, missing, DateTime("2015-09-05T12:31:30"), missing, missing, missing, missing, missing])
DBInterface.close!(stmt)

DBInterface.execute(conn, "CREATE TABLE NullBindingTest (value INT NULL)")
stmt = DBInterface.prepare(conn, "INSERT INTO NullBindingTest (value) VALUES (?)")
DBInterface.execute(stmt, (nothing,))
DBInterface.execute(stmt, (1,))
DBInterface.execute(stmt, (missing,))
DBInterface.close!(stmt)
res = DBInterface.execute(conn, "SELECT value FROM NullBindingTest") |> columntable
@test isequal(res.value, [missing, 1, missing])

@testset "signed and unsigned integer columns decode to fixed-width types" begin
    DBInterface.execute(conn, "CREATE TABLE IntWidths (a TINYINT NOT NULL, b TINYINT UNSIGNED NOT NULL, c SMALLINT NOT NULL, d SMALLINT UNSIGNED NOT NULL, e INT NOT NULL, f INT UNSIGNED NOT NULL, g BIGINT NOT NULL, h BIGINT UNSIGNED NOT NULL, y YEAR NOT NULL)")
    DBInterface.execute(conn, "INSERT INTO IntWidths VALUES (-5, 251, -300, 65000, -70000, 4000000000, -5000000000, 18446744073709551615, 2024)")
    expected = (a = Int8[-5], b = UInt8[251], c = Int16[-300], d = UInt16[65000], e = Int32[-70000], f = UInt32[4000000000], g = Int64[-5000000000], h = UInt64[18446744073709551615], y = UInt64[2024])
    @test columntable(DBInterface.execute(conn, "SELECT * FROM IntWidths")) == expected
    stmt = DBInterface.prepare(conn, "SELECT * FROM IntWidths")
    @test columntable(DBInterface.execute(stmt)) == expected
    DBInterface.close!(stmt)
end

@testset "connection-level parameter binding (#238)" begin
    DBInterface.execute(conn, "CREATE TABLE DirectExecuteTest (id INT AUTO_INCREMENT PRIMARY KEY, name VARCHAR(32), value INT NULL)")
    cursor = DBInterface.execute(conn, "INSERT INTO DirectExecuteTest (name, value) VALUES (?, ?)", ("first", nothing))
    @test cursor isa MySQL.Cursor
    @test DBInterface.lastrowid(cursor) == 1
    @test DBInterface.close!(cursor) === nothing

    DBInterface.execute(conn, "INSERT INTO DirectExecuteTest (name, value) VALUES (?, ?)", ("second", 2))
    cursor = DBInterface.execute(conn, "SELECT name, value FROM DirectExecuteTest WHERE id >= ? ORDER BY id", (1,))
    GC.gc()
    result = Tables.columntable(cursor)
    @test result.name == ["first", "second"]
    @test isequal(result.value, [missing, 2])

    cursor = DBInterface.execute(conn, "SELECT name FROM DirectExecuteTest WHERE id >= ? ORDER BY id", (1,); mysql_store_result=false)
    @test first(cursor).name == "first"
    @test DBInterface.close!(cursor) === nothing
    @test Tables.columntable(DBInterface.execute(conn, "SELECT COUNT(*) AS count FROM DirectExecuteTest")).count == [2]
end

stmt = DBInterface.prepare(conn, "select * from Employee")
res = DBInterface.execute(stmt) |> columntable
DBInterface.close!(stmt)
for i = 1:length(expected)
    if i != 11 && i != 1
        @test res[i][end] === missing
    end
end

# mysql_use_result
res = DBInterface.execute(conn, "select DeptNo, OfficeNo from Employee"; mysql_store_result=false) |> columntable
@test length(res) == 2
@test length(res[1]) == 5
@test isequal(res.OfficeNo, [1, 1, 1, 1, missing])

stmt = DBInterface.prepare(conn, "select DeptNo, OfficeNo from Employee")
res = DBInterface.execute(stmt; mysql_store_result=false) |> columntable
DBInterface.close!(stmt)
@test length(res) == 2
@test length(res[1]) == 5
@test isequal(res.OfficeNo, [1, 1, 1, 1, missing])

stmt = DBInterface.prepare(conn, "select DeptNo, OfficeNo from Employee where OfficeNo = ?")
res = DBInterface.execute(stmt, 1; mysql_store_result=false) |> columntable
DBInterface.close!(stmt)
@test length(res) == 2
@test length(res[1]) == 4
@test isequal(res.OfficeNo, [1, 1, 1, 1])

DBInterface.execute(conn, "DROP TABLE if exists negative_int")
DBInterface.execute(conn, "CREATE TABLE negative_int (id int(11) default null)")
stmt = DBInterface.prepare(conn, "INSERT INTO negative_int (id) VALUES (?);")
DBInterface.execute(stmt, -1)
res = DBInterface.execute(conn, "select id from negative_int") |> columntable
@test length(res) == 1
@test res[1][1] === Int32(-1)


DBInterface.execute(conn, "DROP TABLE if exists text_field")
DBInterface.execute(conn, "CREATE TABLE text_field (id int(11), t text)")
stmt = DBInterface.prepare(conn, "INSERT INTO text_field (id, t) VALUES (?, ?);")
DBInterface.execute(stmt, [-1, "hey there sailor"])
res = DBInterface.execute(conn, "select id, t from text_field") |> columntable
@test length(res) == 2
@test res[2][1] == "hey there sailor"   # a DataString, equal to (not identical with) the literal


DBInterface.execute(conn, "DROP TABLE if exists blob_field")
DBInterface.execute(conn, "CREATE TABLE blob_field (id int(11), t blob)")
stmt = DBInterface.prepare(conn, "INSERT INTO blob_field (id, t) VALUES (?, ?);")
DBInterface.execute(stmt, [-1, "hey there sailor"])
res = DBInterface.execute(conn, "select id, t from blob_field") |> columntable
@test length(res) == 2
@test res[2][1] == [0x68, 0x65, 0x79, 0x20, 0x74, 0x68, 0x65, 0x72, 0x65, 0x20, 0x73, 0x61, 0x69, 0x6c, 0x6f, 0x72]

# https://github.com/JuliaDatabases/MySQL.jl/issues/175
DBInterface.execute(conn, "DROP TABLE if exists datetime_field")
DBInterface.execute(conn, "CREATE TABLE datetime_field (id int(11), t DATETIME)")
stmt = DBInterface.prepare(conn, "INSERT INTO datetime_field (id, t) VALUES (?, ?);")
DBInterface.execute(stmt, [1, DateTime(1970, 1, 1, 3)])
resstmt = DBInterface.prepare(conn, "select id, t from datetime_field")
res = DBInterface.execute(resstmt) |> columntable
@test length(res) == 2
@test res[2][1] == DateTime(1970, 1, 1, 3)

# https://github.com/JuliaDatabases/MySQL.jl/issues/165
DBInterface.execute(conn, "DROP TABLE if exists datetime6_field")
DBInterface.execute(conn, "CREATE TABLE datetime6_field (id int(11), t DATETIME(6))")
stmt = DBInterface.prepare(conn, "INSERT INTO datetime6_field (id, t) VALUES (?, ?);")
DBInterface.execute(stmt, [1, Timestamp{Microsecond}(2021, 1, 2, 1, 2, 3, 456, 789)])
resstmt = DBInterface.prepare(conn, "select id, t from datetime6_field")
res = DBInterface.execute(resstmt) |> columntable
@test length(res) == 2
@test res[2][1] === Timestamp{Microsecond}(2021, 1, 2, 1, 2, 3, 456, 789)
res = DBInterface.execute(conn, "select id, t from datetime6_field") |> columntable
@test length(res) == 2
@test res[2][1] === Timestamp{Microsecond}(2021, 1, 2, 1, 2, 3, 456, 789)
res = DBInterface.execute(conn, "select id, t from datetime6_field where id = ?", (1,)) |> columntable
@test res[2][1] === Timestamp{Microsecond}(2021, 1, 2, 1, 2, 3, 456, 789)
# a Timestamp{Nanosecond} parameter binds when it is a whole number of microseconds
DBInterface.execute(conn, "INSERT INTO datetime6_field (id, t) VALUES (?, ?)", (2, Timestamp{Nanosecond}(2021, 1, 2, 1, 2, 3, 456, 789)))
@test_throws InexactError DBInterface.execute(conn, "INSERT INTO datetime6_field (id, t) VALUES (?, ?)", (3, Timestamp{Nanosecond}(2021, 1, 2, 1, 2, 3, 456, 789, 1)))

DBInterface.execute(conn, """
CREATE PROCEDURE get_employee()
BEGIN
   select * from Employee;
END
""")
res = DBInterface.execute(conn, "call get_employee()") |> columntable
@test length(res) > 0
@test length(res[1]) == 5
res = DBInterface.execute(conn, "call get_employee()") |> columntable
@test length(res) > 0
@test length(res[1]) == 5
# test that we can call multiple stored procedures in a row w/o collecting results (they get cleaned up properly internally)
res = DBInterface.execute(conn, "call get_employee()")
res = DBInterface.execute(conn, "call get_employee()")

# and for prepared statements
stmt = DBInterface.prepare(conn, "call get_employee()")
res = DBInterface.execute(stmt) |> columntable
@test length(res) > 0
@test length(res[1]) == 5
res = DBInterface.execute(stmt) |> columntable
@test length(res) > 0
@test length(res[1]) == 5
res = DBInterface.execute(stmt)
res = DBInterface.execute(stmt)

multi_conn = connect_mysql(db="mysqltest", multi_statements=true)
results = DBInterface.executemultiple(multi_conn, "select * from Employee; select DeptNo, OfficeNo from Employee where OfficeNo IS NOT NULL")
state = iterate(results)
@test state !== nothing
res, st = state
@test !st
@test length(res) == 5
ret = columntable(res)
@test length(ret[1]) == 5
state = iterate(results, st)
@test state !== nothing 
res, st = state
@test !st
@test length(res) == 4
ret = columntable(res)
@test length(ret[1]) == 4
DBInterface.close!(multi_conn)

# multiple-queries not supported by mysql w/ prepared statements
@test_throws MySQL.StmtError DBInterface.prepare(conn, "select * from Employee; select DeptNo, OfficeNo from Employee where OfficeNo IS NOT NULL")

# GitHub issue [#173](https://github.com/JuliaDatabases/MySQL.jl/issues/173)
DBInterface.execute(conn, "DROP TABLE if exists unsigned_float")
DBInterface.execute(conn, "CREATE TABLE unsigned_float(x FLOAT unsigned)")
DBInterface.execute(conn, "INSERT INTO unsigned_float VALUES (1.1), (1.2)")
res = DBInterface.execute(conn, "select x from unsigned_float") |> columntable
@test res.x == Vector{Float32}([1.1, 1.2])
# end issue #173

# execute fails when the sql is an AbstractString, but not a String (#189)
DBInterface.execute(conn, SubString("select * from Employee"))
stmt = DBInterface.prepare(conn, SubString("select * from Employee"))
DBInterface.execute(stmt)

# AbstractString as an input parameter
DBInterface.execute(conn, "DROP TABLE if exists abstract_string")
DBInterface.execute(conn, "CREATE TABLE abstract_string(str VARCHAR(255))")
stmt = DBInterface.prepare(conn, "INSERT INTO abstract_string (str) VALUES (?)")
DBInterface.execute(stmt, [SubString("foo")])

# escaping AbstractString
@test MySQL.escape(conn, SubString("'); DROP TABLE Employee; --")) == "\\'); DROP TABLE Employee; --"

# https://github.com/JuliaDatabases/MySQL.jl/issues/194
ct = (x = UInt8[1, 2, 3],)
MySQL.load(ct, conn, "test194")
ct2 = columntable(DBInterface.execute(conn, "select * from test194"))

# https://github.com/JuliaDatabases/MySQL.jl/issues/186
DBInterface.execute(conn, "SET SESSION SQL_MODE=''")
dt = DBInterface.execute(conn, "SELECT CAST('0000-00-00' as DATETIME) as dt ") |> Tables.columntable
@test dt.dt[1] === Timestamp{Second}(0, 1, 1)

# 156
res = DBInterface.execute(conn, "select * from Employee")
DBInterface.close!(conn)
ret = columntable(res)

# load on closed connection should throw
@test_throws ArgumentError MySQL.load(ct, conn, "test194")

@testset "transactions" begin
    conn = connect_mysql()
    try
        DBInterface.execute(conn, "DROP DATABASE if exists mysqltest")
        DBInterface.execute(conn, "CREATE DATABASE mysqltest")
        DBInterface.execute(conn, "use mysqltest")
        DBInterface.execute(conn, "DROP TABLE IF EXISTS TransactionTest")
        DBInterface.execute(conn, "CREATE TABLE TransactionTest (a int)")

        conn2 = connect_mysql()
        DBInterface.execute(conn2, "use mysqltest")

        try
            # happy path
            result = DBInterface.transaction(conn) do
                DBInterface.execute(conn, "INSERT INTO TransactionTest (a) VALUES (1)")

                # we can see the result inside our transaction
                result = DBInterface.execute(conn, "SELECT * FROM TransactionTest") |> Tables.columntable
                @test result.a == [1]

                # and can't see it outside our transaction
                result = DBInterface.execute(conn2, "SELECT * FROM TransactionTest") |> Tables.columntable
                @test isempty(result.a)
                return 42
            end
            @test result == 42
            result = DBInterface.execute(conn, "SELECT * FROM TransactionTest") |> Tables.columntable
            @test result.a == [1]
            result = DBInterface.execute(conn2, "SELECT * FROM TransactionTest") |> Tables.columntable
            @test result.a == [1]

            # roll back due to exception
            @test_throws ErrorException DBInterface.transaction(conn) do
                DBInterface.execute(conn, "INSERT INTO TransactionTest (a) VALUES (2)")
                error("force rollback")
            end
            result = DBInterface.execute(conn, "SELECT * FROM TransactionTest") |> Tables.columntable
            @test result.a == [1] # the table did not change
        finally
            DBInterface.close!(conn2)
        end
    finally
        DBInterface.close!(conn)
    end
end

# https://github.com/JuliaDatabases/MySQL.jl/issues/220
# Statement/result finalizers must not talk to the server; abandoned handles are
# parked on the connection and reaped inside the next user-initiated operation.
# (a function boundary, so the abandoned wrappers aren't kept alive by stack slots)
abandon_stmts(conn, n) = (for _ = 1:n; DBInterface.execute(DBInterface.prepare(conn, "SELECT a FROM FinalizerReap")); end; nothing)
@testset "no I/O in finalizers (#220)" begin
    conn = connect_mysql()
    try
        DBInterface.execute(conn, "CREATE DATABASE IF NOT EXISTS mysqltest")
        DBInterface.execute(conn, "use mysqltest")
        DBInterface.execute(conn, "DROP TABLE IF EXISTS FinalizerReap")
        DBInterface.execute(conn, "CREATE TABLE FinalizerReap (a INT)")
        DBInterface.execute(conn, "INSERT INTO FinalizerReap VALUES (1)")
        # abandon a batch of prepared statements to the GC
        abandon_stmts(conn, 10)
        GC.gc(); GC.gc()
        # finalizers may only have parked the handles, never closed them directly
        # (with the connection still open, closing would mean socket I/O from GC)
        # and the next operation reaps them
        result = DBInterface.execute(conn, "SELECT a FROM FinalizerReap") |> Tables.columntable
        @test result.a == [1]
        @test conn.stmts_to_close === nothing
        if Threads.nthreads() > 1
            # concurrent smoke test: GC-driven statement finalizers must not
            # corrupt a lock-serialized workload (pre-fix this aborts/errors
            # within a few seconds when the connection uses TLS)
            lk = ReentrantLock()
            done = Threads.Atomic{Bool}(false)
            err = Ref{Any}(nothing)
            @sync begin
                for _ = 1:4
                    Threads.@spawn try
                        while !done[]
                            lock(lk) do
                                DBInterface.execute(DBInterface.prepare(conn, "SELECT a FROM FinalizerReap"))
                            end
                        end
                    catch e
                        err[] = e
                        done[] = true
                    end
                end
                Threads.@spawn while !done[]
                    GC.gc(false)
                end
                Threads.@spawn (sleep(5); done[] = true)
            end
            @test err[] === nothing
        end
    finally
        DBInterface.close!(conn)
    end
    # closing the connection with parked handles still pending must be safe
    conn = connect_mysql()
    DBInterface.execute(conn, "use mysqltest")
    DBInterface.execute(conn, "CREATE TABLE IF NOT EXISTS FinalizerReap (a INT)")
    abandon_stmts(conn, 3)
    GC.gc(); GC.gc()
    DBInterface.close!(conn)
    @test !isopen(conn)
end

# https://github.com/JuliaDatabases/MySQL.jl/issues/240
@testset "ssl_mode mapping (#240)" begin
    # ssl_mode=:required forces TLS
    conn = connect_mysql(; ssl_mode=:required)
    try
        cipher = DBInterface.execute(conn, "SHOW STATUS LIKE 'Ssl_cipher'") |> Tables.columntable
        @test !isempty(cipher.Value[1])   # TLS actually negotiated
    finally
        DBInterface.close!(conn)
    end
end
        end
    end
end
end
