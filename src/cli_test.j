# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0
#
# White-box tests for cli.j: defaults, validation, address normalisation, the token
# precedence and the exit statuses of `main`. Run with:
#
#     jennifer test src/cli_test.j

use testing;
use strings;
use fs;

# --- helpers: a command line as one string, split on spaces --------------------

func parseLine(line as string) {
    def argv as list of string init ["distributed"];
    for (def word in strings.split($line, " ")) {
        if ($word != "") {
            $argv[] = $word;
        }
    }
    return args.parse(parser(), $argv);
}

func masterFrom(line as string) {
    return masterConfig(parseLine("master " + $line), "");
}

func workerFrom(line as string) {
    return workerConfig(parseLine("worker " + $line), "");
}

func submitFrom(line as string) {
    return submitConfig(parseLine("submit " + $line), "");
}

# --- master ---------------------------------------------------------------------

func testMasterDefaults() {
    def c as config.MasterConfig init masterFrom("");
    testing.assertEqual($c.dataDir, config.DEFAULT_DATA_DIR);
    testing.assertEqual($c.port, config.DEFAULT_PORT);
    testing.assertEqual($c.discoveryPort, config.DEFAULT_DISCOVERY_PORT);
    testing.assertFalse($c.headless);
    testing.assertFalse($c.exitWhenDone);
    testing.assertEqual($c.persistMs, config.DEFAULT_PERSIST_MS);
    testing.assertEqual($c.taskMs, config.DEFAULT_TASK_MS);
    testing.assertEqual($c.token, "");
}

func testMasterFlags() {
    def c as config.MasterConfig init masterFrom("-d /tmp/d -p 0 --discovery-port 0 --headless " +
        "--exit-when-done --persist-ms 50 --task-ms 900");
    testing.assertEqual($c.dataDir, "/tmp/d");
    testing.assertEqual($c.port, 0);
    testing.assertEqual($c.discoveryPort, 0);
    testing.assertTrue($c.headless);
    testing.assertTrue($c.exitWhenDone);
    testing.assertEqual($c.persistMs, 50);
    testing.assertEqual($c.taskMs, 900);
}

func testMasterRejectsOutOfRange() {
    testing.assertThrowsArgs("masterFrom", ["--port 65536"], "cli");
    testing.assertThrowsArgs("masterFrom", ["--port -1"], "cli");
    testing.assertThrowsArgs("masterFrom", ["--persist-ms 5"], "cli");
    testing.assertThrowsArgs("masterFrom", ["--task-ms 0"], "cli");
}

func testMasterRejectsBadNumber() {
    testing.assertThrowsArgs("masterFrom", ["--port eighty"], "args");
}

# --- worker ---------------------------------------------------------------------

func testWorkerDefaults() {
    def c as config.WorkerConfig init workerFrom("");
    testing.assertEqual($c.master, "");
    testing.assertEqual($c.slots, 0);
    testing.assertEqual(len($c.queues), 0);
    testing.assertEqual($c.name, "");
    testing.assertEqual($c.discoveryPort, config.DEFAULT_DISCOVERY_PORT);
}

func testWorkerFlags() {
    def c as config.WorkerConfig init workerFrom("-m node1 -s 8 -q pi,wordcount -n w1");
    testing.assertEqual($c.master, "node1:7400");
    testing.assertEqual($c.slots, 8);
    testing.assertEqual($c.queues, ["pi", "wordcount"]);
    testing.assertEqual($c.name, "w1");
}

func testWorkerQueueListIsTrimmed() {
    testing.assertEqual(queueList(" pi , primes2 "), ["pi", "primes2"]);
    testing.assertEqual(len(queueList("  ")), 0);
}

func testWorkerRejectsBadQueues() {
    testing.assertThrowsArgs("workerFrom", ["-q pi,pi"], "cli");
    testing.assertThrowsArgs("workerFrom", ["-q pi,,wordcount"], "cli");
    testing.assertThrowsArgs("workerFrom", ["-q Pi"], "cli");
    testing.assertThrowsArgs("workerFrom", ["-q 2pi"], "cli");
}

func testWorkerRejectsSlotsOutOfRange() {
    testing.assertThrowsArgs("workerFrom", ["-s -1"], "cli");
    testing.assertThrowsArgs("workerFrom", ["-s 1025"], "cli");
}

func testWorkerDiscoveryPortMustBeReal() {
    testing.assertThrowsArgs("workerFrom", ["--discovery-port 0"], "cli");
}

# --- submit ---------------------------------------------------------------------

func testSubmitKindAndDefaults() {
    def c as config.SubmitConfig init submitFrom("wordcount");
    testing.assertEqual($c.kind, "wordcount");
    testing.assertEqual($c.priority, 0);
    testing.assertEqual(len($c.options), 0);
    testing.assertEqual($c.master, "");
}

func testSubmitOptions() {
    def c as config.SubmitConfig init submitFrom("pi -P -3 -o digits=1000 -o start=0 -o note=a=b");
    testing.assertEqual($c.priority, -3);
    testing.assertEqual($c.options, {"digits": "1000", "start": "0", "note": "a=b"});
}

func testSubmitEmptyOptionValueIsKept() {
    testing.assertEqual(optionMap(["label="]), {"label": ""});
}

func testSubmitRejectsBadInput() {
    testing.assertThrowsArgs("submitFrom", ["Pi"], "cli");
    testing.assertThrowsArgs("submitFrom", ["pi -P 101"], "cli");
    testing.assertThrowsArgs("submitFrom", ["pi -o digits"], "cli");
    testing.assertThrowsArgs("submitFrom", ["pi -o =5"], "cli");
    testing.assertThrowsArgs("submitFrom", ["pi -o a=1 -o a=2"], "cli");
}

func testSubmitNeedsKind() {
    testing.assertThrowsArgs("submitFrom", [""], "args");
}

# --- master address -------------------------------------------------------------

func testAddressAddsDefaultPort() {
    testing.assertEqual(masterAddress("10.0.0.5"), "10.0.0.5:7400");
    testing.assertEqual(masterAddress("host.lan"), "host.lan:7400");
    testing.assertEqual(masterAddress("[::1]"), "[::1]:7400");
}

func testAddressKeepsGivenPort() {
    testing.assertEqual(masterAddress("10.0.0.5:9000"), "10.0.0.5:9000");
    testing.assertEqual(masterAddress("[fe80::1]:1"), "[fe80::1]:1");
}

func testAddressEmptyMeansDiscover() {
    testing.assertEqual(masterAddress(""), "");
}

func testAddressRejectsMalformed() {
    testing.assertThrowsArgs("masterAddress", ["::1"], "cli");
    testing.assertThrowsArgs("masterAddress", ["[::1"], "cli");
    testing.assertThrowsArgs("masterAddress", ["[::1]9000"], "cli");
    testing.assertThrowsArgs("masterAddress", ["[]:9000"], "cli");
    testing.assertThrowsArgs("masterAddress", [":9000"], "cli");
    testing.assertThrowsArgs("masterAddress", ["host:"], "cli");
    testing.assertThrowsArgs("masterAddress", ["host:0"], "cli");
    testing.assertThrowsArgs("masterAddress", ["host:65536"], "cli");
    testing.assertThrowsArgs("masterAddress", ["host:12x"], "cli");
    testing.assertThrowsArgs("masterAddress", ["host:-1"], "cli");
}

# --- token ----------------------------------------------------------------------

func testTokenFlagBeatsEnvironment() {
    def c as config.WorkerConfig init workerConfig(parseLine("worker --token flag"), "env");
    testing.assertEqual($c.token, "flag");
}

func testTokenFallsBackToEnvironment() {
    def c as config.MasterConfig init masterConfig(parseLine("master"), "env");
    testing.assertEqual($c.token, "env");
}

func testEmptyTokenFlagDisablesEnvironment() {
    def c as config.SubmitConfig init submitConfig(parseLine("submit pi --token="), "env");
    testing.assertEqual($c.token, "");
}

# --- main -----------------------------------------------------------------------

func testMainHelpAndVersionExitZero() {
    testing.assertEqual(main(["distributed", "--version"]), 0);
    testing.assertEqual(main(["distributed", "worker", "--help"]), 0);
}

func testMainUsageErrors() {
    testing.assertEqual(main(["distributed"]), EXIT_USAGE);
    testing.assertEqual(main(["distributed", "bogus"]), EXIT_USAGE);
    testing.assertEqual(main(["distributed", "master", "--port", "x"]), EXIT_USAGE);
    testing.assertEqual(main(["distributed", "submit", "Bad"]), EXIT_USAGE);
}

func testSubmitToNoMasterFails() {
    # Port 1 on loopback: nothing listens, the connection is refused at once.
    testing.assertEqual(main(["distributed", "submit", "pi", "-m", "127.0.0.1:1"]), 1);
}

func testSubmitFiles() {
    def c as config.SubmitConfig init submitFrom("wordcount -f input=book.txt.gz -w");
    testing.assertEqual($c.files, {"input": "book.txt.gz"});
    testing.assertTrue($c.wait);
    testing.assertThrowsArgs("submitFrom", ["wordcount -f input=a -o input=b"], "cli");
    testing.assertThrowsArgs("submitFrom", ["wordcount -f in/put=a"], "cli");
    testing.assertThrowsArgs("submitFrom", ["wordcount -f input="], "cli");
}

# --- local ----------------------------------------------------------------------

func localFrom(line as string) {
    return localConfig(parseLine("local " + $line));
}

func testLocalConfig() {
    def c as config.LocalConfig init localFrom("pi -o digits=12 -u 6 --max-tasks 2 -O /tmp/x");
    testing.assertEqual($c.kind, "pi");
    testing.assertEqual($c.options, {"digits": "12"});
    testing.assertEqual($c.units, 6);
    testing.assertEqual($c.maxTasks, 2);
    testing.assertEqual($c.output, "/tmp/x");
}

func testLocalConfigRejectsBadInput() {
    testing.assertThrowsArgs("localFrom", ["nope"], "cli");
    testing.assertThrowsArgs("localFrom", ["pi -u -1"], "cli");
    testing.assertThrowsArgs("localFrom", ["pi --max-tasks -2"], "cli");
}

func testLocalRunWritesOutputFile() {
    def out as string init fs.makeTempFile("", "pi-", ".txt");
    defer fs.remove($out);
    testing.assertEqual(main(["distributed", "local", "pi", "-o", "digits=12", "-O", $out]), 0);
    testing.assertEqual(fs.readString($out), "243F6A8885A3");
}

func testLocalRunReportsAFailedJob() {
    testing.assertEqual(main(["distributed", "local", "wordcount"]), 1);
    testing.assertEqual(main(["distributed", "local", "pi", "-o", "digits=x"]), 1);
}

func testWorkerVerbosity() {
    testing.assertEqual(workerFrom("").verbose, 0);
    testing.assertEqual(workerFrom("-v").verbose, 1);
    testing.assertEqual(workerFrom("-vvv").verbose, 3);
    testing.assertEqual(workerFrom("-v --verbose").verbose, 2);
}

func testMasterAging() {
    testing.assertEqual(masterFrom("").agingS, config.DEFAULT_AGING_S);
    testing.assertEqual(masterFrom("--aging 0").agingS, 0);
    testing.assertThrowsArgs("masterFrom", ["--aging -1"], "cli");
}

func testWorkerExecDir() {
    testing.assertEqual(workerFrom("").execDir, "");
    testing.assertEqual(workerFrom("--exec-dir /srv/jobs").execDir, "/srv/jobs");
}
