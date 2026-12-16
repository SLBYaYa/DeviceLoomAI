"""Exercise native AppKit touch against a real web page on a dedicated Duo."""
import json
import os
from pathlib import Path
import subprocess
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from tempfile import TemporaryDirectory
from threading import Thread
from urllib.parse import urlsplit

PAGE = b"""<meta name="viewport" content="width=device-width,initial-scale=1">
<style>body,button{margin:0;width:100vw;height:82vh;background:#33aa55;font:42px sans-serif;touch-action:none}</style>
<button>Touch target</button><script>
for (const type of ['pointerdown', 'pointermove'])
  addEventListener(type,e=>{if(e.buttons)fetch('/mark?x='+e.clientX+'&y='+e.clientY)})
</script>"""


def main(udid, executable):
    catalog = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "booted", "-j"]))
    matches = [d for group in catalog["devices"].values() for d in group
               if d.get("udid") == udid and d.get("deviceTypeIdentifier", "").endswith(".iPhone-Duo")
               and d.get("name", "").startswith("SimGrid Fold QA ")]
    if len(matches) != 1:
        raise SystemExit("Select a dedicated booted SimGrid Fold QA iPhone Duo")
    with TemporaryDirectory() as temp:
        events = Path(temp) / "pointer.log"
        events.touch()

        class Fixture(BaseHTTPRequestHandler):
            def do_GET(self):
                if urlsplit(self.path).path == "/mark":
                    with events.open("a") as file:
                        file.write(self.path + "\n")
                    self.send_response(204)
                    self.end_headers()
                else:
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html")
                    self.end_headers()
                    self.wfile.write(PAGE)

        with ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as service:
            Thread(target=service.serve_forever, daemon=True).start()
            try:
                url = f"http://127.0.0.1:{service.server_port}/"
                subprocess.run([executable, udid, str(Path(__file__).resolve().parents[1])], check=True,
                               env={**os.environ, "SIMGRID_FOLD_EVENT_LOG": str(events), "SIMGRID_FOLD_FIXTURE_URL": url})
            finally:
                service.shutdown()


if __name__ == "__main__":
    main(*sys.argv[1:])
