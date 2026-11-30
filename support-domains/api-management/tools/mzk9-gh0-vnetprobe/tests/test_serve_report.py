import http.client
import json
import subprocess
import threading
import unittest
from unittest.mock import patch

import serve_report as launcher


APIM = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/sample/providers/Microsoft.ApiManagement/service/example"
PREFLIGHT = {"operation": "preflight", "resourceId": "", "includeNamedValues": False}
TARGET = {"operation": "target", "resourceId": APIM, "includeNamedValues": True}


class ProbeArgumentsTests(unittest.TestCase):
    def test_fixed_target_and_named_value_switch(self):
        self.assertEqual(launcher.probe_arguments(TARGET), ["-ResourceId", APIM, "-IncludeNamedValues"])
        self.assertEqual(launcher.probe_arguments({**TARGET, "includeNamedValues": False}), ["-ResourceId", APIM])
        self.assertEqual(launcher.probe_arguments(PREFLIGHT), ["-Preflight"])

    def test_no_arbitrary_arguments_or_implicit_discovery(self):
        for request in (
            {**TARGET, "resourceId": APIM + "\n-Discover"},
            {**TARGET, "resourceId": APIM + "/namedValues"},
            {**TARGET, "resourceId": ""},
            {**PREFLIGHT, "operation": "discover", "resourceId": APIM},
            {**PREFLIGHT, "includeNamedValues": True},
            {**PREFLIGHT, "arguments": ["-Command"]},
            {**PREFLIGHT, "includeNamedValues": "false"},
        ):
            with self.subTest(request=request), self.assertRaises(ValueError):
                launcher.probe_arguments(request)

    @patch.object(launcher, "read_new_report", return_value={"privateDetails": []})
    @patch.object(launcher.subprocess, "run")
    def test_findings_exit_codes_are_successful_runs(self, process, read_report):
        run_id = "RUN-" + "A" * 32
        process.return_value = subprocess.CompletedProcess(
            [], 2, json.dumps({"Status": "AssessmentCompleted", "RunId": run_id}), ""
        )
        result = launcher.run_probe("pwsh", launcher.probe_arguments(TARGET))
        read_report.assert_called_once_with(run_id)
        self.assertIn("report", result)
        self.assertEqual(process.call_args.args[0][-3:], ["-ResourceId", APIM, "-IncludeNamedValues"])
        self.assertFalse(process.call_args.kwargs.get("shell", False))
        self.assertEqual(process.call_args.kwargs["timeout"], 300)

    @patch.object(launcher, "read_new_report")
    @patch.object(launcher.subprocess, "run")
    def test_process_cannot_select_an_arbitrary_report_path(self, process, read_report):
        process.return_value = subprocess.CompletedProcess(
            [], 3, json.dumps({"Status": "AssessmentCompleted", "RunId": r"..\confidential.json"}), ""
        )
        with self.assertRaisesRegex(ValueError, "completed run"):
            launcher.run_probe("pwsh", ["-Discover"])
        read_report.assert_not_called()


class LauncherHttpTests(unittest.TestCase):
    def setUp(self):
        self.server = launcher.ProbeServer("unused-pwsh")
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.02})
        self.thread.start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.thread.join, 2)
        self.addCleanup(self.server.shutdown)

    def request(self, method, path, body=None, headers=None):
        connection = http.client.HTTPConnection(*self.server.server_address, timeout=5)
        try:
            connection.request(method, path, body=body, headers=headers or {})
            response = connection.getresponse()
            return response.status, response.read()
        finally:
            connection.close()

    def test_get_never_exposes_launch_capability_or_private_files(self):
        status, page = self.request("GET", "/")
        self.assertEqual(status, 200)
        self.assertIn(b'name="mzk9-local-launcher" content="true"', page)
        self.assertNotIn(self.server.token.encode(), page)
        self.assertEqual(self.request("GET", "/operator-report.json")[0], 404)

    @patch.object(launcher, "run_probe", return_value={"message": "Read-only reader context verified."})
    def test_post_requires_host_origin_token_and_fixed_operation(self, run_probe):
        headers = {
            "Content-Type": "application/json",
            "Host": self.server.host,
            "Origin": self.server.origin,
            "X-Probe-Token": self.server.token,
        }
        for key, value in (("Host", "other.invalid"), ("Origin", "http://other.invalid"), ("X-Probe-Token", "")):
            self.assertEqual(self.request("POST", "/api/run", json.dumps(PREFLIGHT), {**headers, key: value})[0], 403)
        invalid = {**TARGET, "resourceId": APIM + "; -Discover"}
        self.assertEqual(self.request("POST", "/api/run", json.dumps(invalid), headers)[0], 400)
        run_probe.assert_not_called()
        status, body = self.request("POST", "/api/run", json.dumps(PREFLIGHT), headers)
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)["message"], "Read-only reader context verified.")
        run_probe.assert_called_once_with("unused-pwsh", ["-Preflight"])

    @patch.object(launcher, "run_probe")
    def test_busy_launcher_rejects_another_run(self, run_probe):
        headers = {"Content-Type": "application/json", "Origin": self.server.origin, "X-Probe-Token": self.server.token}
        with self.server.busy:
            status, _ = self.request("POST", "/api/run", json.dumps(TARGET), headers)
        self.assertEqual(status, 409)
        run_probe.assert_not_called()
