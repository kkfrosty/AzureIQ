"""Serve a local viewer for the fixed, read-only MZK9-GH0 probe."""

import json
import re
import secrets
import shutil
import subprocess
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Lock


TOOL_DIR = Path(__file__).resolve().parent
WORKSPACE = TOOL_DIR.parents[3]
PROBE = TOOL_DIR / "MZK9-GH0-VnetProbe.ps1"
LOOPBACK = "127.0.0.1"
MAX_REPORT_BYTES = 8 * 1024 * 1024
ARM_ID = re.compile(
    r"/subscriptions/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}"
    r"/resourceGroups/[a-z0-9_.()-]{1,90}/providers/Microsoft\.ApiManagement"
    r"/service/[a-z0-9-]{1,50}", re.IGNORECASE | re.ASCII
)
RUN_ID = re.compile(r"RUN-[A-F0-9]{32}")


def probe_arguments(payload: object) -> list[str]:
    if not isinstance(payload, dict) or set(payload) != {"operation", "resourceId", "includeNamedValues"}:
        raise ValueError("Invalid probe request.")
    operation = payload["operation"]
    target = payload["resourceId"]
    include = payload["includeNamedValues"]
    if not isinstance(target, str) or not isinstance(include, bool):
        raise ValueError("Invalid probe request.")
    if operation == "target" and ARM_ID.fullmatch(target):
        arguments = ["-ResourceId", target]
    elif operation == "discover" and not target:
        arguments = ["-Discover"]
    elif operation == "preflight" and not target and not include:
        return ["-Preflight"]
    else:
        raise ValueError("Choose preflight, discovery, or an exact APIM ARM ID.")
    if include:
        arguments.append("-IncludeNamedValues")
    return arguments


def read_new_report(run_id: str) -> dict:
    report_file = (
        WORKSPACE / ".azureiq" / "private-reports" / "api-management"
        / "mzk9-gh0-vnetprobe" / run_id / "operator-report.json"
    )
    if report_file.resolve(strict=True) != report_file or not report_file.is_file():
        raise ValueError("The probe report is not at its expected local path.")
    with report_file.open("rb") as stream:
        content = stream.read(MAX_REPORT_BYTES + 1)
    if len(content) > MAX_REPORT_BYTES:
        raise ValueError("The private report is larger than 8 MiB. Open it from the terminal output.")
    report = json.loads(content)
    if not isinstance(report, dict) or not isinstance(report.get("assessment"), dict):
        raise ValueError("The probe did not produce a valid operator report.")
    if (report["assessment"].get("tool") != "apim.mzk9-gh0-vnetprobe"
            or report["assessment"].get("assessmentMode") != "LiveReadOnly"
            or not isinstance(report.get("privateDetails"), list)):
        raise ValueError("The probe did not produce a live operator report.")
    return report


def run_probe(executable: str, arguments: list[str]) -> dict:
    preflight = arguments == ["-Preflight"]
    print("Checking the configured Azure reader..." if preflight else "Running the scoped read-only probe...", flush=True)
    result = subprocess.run(
        [executable, "-NoLogo", "-NoProfile", "-NonInteractive", "-File", str(PROBE), *arguments],
        cwd=WORKSPACE, capture_output=True, encoding="utf-8-sig", errors="replace",
        timeout=30 if preflight else 300, check=False,
    )
    if result.returncode not in ({0} if preflight else {2, 3}):
        category = re.search(r'"errorCategory"\s*:\s*"([A-Z_]{1,64})"', result.stderr)
        suffix = f" ({category[1]})" if category else ""
        raise ValueError(f"Probe stopped{suffix}. Check the locally configured reader and scope.")
    output = json.loads(result.stdout)
    if not isinstance(output, dict):
        raise ValueError("The probe returned unexpected output.")
    if preflight:
        if output.get("status") != "Ready":
            raise ValueError("The reader preflight did not report Ready.")
        return {"message": "Read-only reader context verified."}
    run_id = output.get("RunId")
    if output.get("Status") != "AssessmentCompleted" or not isinstance(run_id, str) or not RUN_ID.fullmatch(run_id):
        raise ValueError("The probe did not report a completed run.")
    report = read_new_report(run_id)
    print(f"Completed {run_id} (result code {result.returncode}).", flush=True)
    return {"message": f"Completed {run_id}. The private report is loaded below.", "report": report}


class ProbeServer(ThreadingHTTPServer):
    def __init__(self, executable: str):
        self.executable = executable
        self.token = secrets.token_hex(32)
        self.busy = Lock()
        template = (TOOL_DIR / "report.html").read_bytes()
        marker = b'<meta name="mzk9-local-launcher" content="false">'
        if template.count(marker) != 1:
            raise ValueError("The local viewer does not contain its launch marker.")
        self.page = template.replace(marker, marker.replace(b'"false"', b'"true"'))
        super().__init__((LOOPBACK, 0), ProbeHandler)
        self.host = f"{LOOPBACK}:{self.server_port}"
        self.origin = f"http://{self.host}"


class ProbeHandler(BaseHTTPRequestHandler):
    timeout = 15
    server: ProbeServer

    def respond(self, status: HTTPStatus, body: bytes, content_type: str = "application/json") -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.end_headers()
        self.wfile.write(body)

    def json_response(self, status: HTTPStatus, payload: dict) -> None:
        self.respond(status, json.dumps(payload).encode("utf-8"))

    def local_host(self) -> bool:
        return self.headers.get_all("Host") == [self.server.host]

    def do_GET(self) -> None:
        if not self.local_host() or self.path != "/":
            self.json_response(HTTPStatus.NOT_FOUND, {"message": "Not found."})
            return
        self.respond(HTTPStatus.OK, self.server.page, "text/html; charset=utf-8")

    def do_POST(self) -> None:
        token = self.headers.get("X-Probe-Token", "")
        if (not self.local_host() or self.path != "/api/run"
                or self.headers.get_all("Origin") != [self.server.origin]
                or not secrets.compare_digest(token.encode(), self.server.token.encode())):
            self.json_response(HTTPStatus.FORBIDDEN, {"message": "Open the launcher URL printed in your terminal."})
            return
        lengths = self.headers.get_all("Content-Length") or []
        if (self.headers.get("Transfer-Encoding") or len(lengths) != 1 or not lengths[0].isascii()
                or not lengths[0].isdigit() or len(lengths[0]) > 4 or not 1 <= int(lengths[0]) <= 2048
                or self.headers.get_content_type() != "application/json"):
            self.json_response(HTTPStatus.BAD_REQUEST, {"message": "Expected a small JSON probe request."})
            return
        try:
            arguments = probe_arguments(json.loads(self.rfile.read(int(lengths[0]))))
        except (json.JSONDecodeError, UnicodeDecodeError, RecursionError):
            self.json_response(HTTPStatus.BAD_REQUEST, {"message": "Invalid JSON probe request."})
            return
        except ValueError as exc:
            self.json_response(HTTPStatus.BAD_REQUEST, {"message": str(exc)})
            return
        if not self.server.busy.acquire(blocking=False):
            self.json_response(HTTPStatus.CONFLICT, {"message": "A probe is already running."})
            return
        try:
            payload = run_probe(self.server.executable, arguments)
        except subprocess.TimeoutExpired:
            self.json_response(HTTPStatus.GATEWAY_TIMEOUT, {"message": "Probe timed out. Try targeting one APIM."})
        except (OSError, json.JSONDecodeError, UnicodeDecodeError, RecursionError):
            self.json_response(HTTPStatus.BAD_GATEWAY, {"message": "Probe failed. Verify reader scope with the PowerShell preflight."})
        except ValueError as exc:
            self.json_response(HTTPStatus.BAD_GATEWAY, {"message": str(exc)})
        else:
            self.json_response(HTTPStatus.OK, payload)
        finally:
            self.server.busy.release()


def main() -> None:
    executable = shutil.which("pwsh")
    if not executable:
        raise SystemExit("Install PowerShell 7.4 or newer and make pwsh available on PATH.")
    with ProbeServer(executable) as server:
        print(f"Open this private URL in your browser: {server.origin}/#{server.token}", flush=True)
        print("Press Ctrl+C to stop the local launcher. Do not share the launch URL.", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
