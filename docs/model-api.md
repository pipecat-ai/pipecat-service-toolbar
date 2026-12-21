# Local model discovery

While the toolbar runs, local apps can send HTTP/1.1 requests with one valid Host header over
`~/.pipecat-service-toolbar/api/v1.sock`.
The toolbar creates the top-level directory and its `api/` subdirectory with mode 0700.
The toolbar refuses either directory if it has an extended ACL and checks the peer UID on each connection.
The socket uses mode 0600. Its sibling `.lock` file is created with mode 0600. Tests can supply a temporary
home to `ModelAPISocket.defaultPath(home:)`. Darwin limits this socket path to 103
UTF-8 bytes. Setup errors, including an oversized path, appear in the app log.
A missing socket or refused connection means the toolbar is unavailable.
Permission denied indicates an access problem.

To list installed models or discover ready STT endpoints from a terminal, run:

```bash
curl --unix-socket "$HOME/.pipecat-service-toolbar/api/v1.sock" http://localhost/v1/models
curl --unix-socket "$HOME/.pipecat-service-toolbar/api/v1.sock" \
  'http://localhost/v1/models?kind=stt&state=ready'
```

| GET route | JSON response |
| --- | --- |
| `/v1/models` | Object with a `models` array of installed variants, excluding external listeners |
| `/v1/models/{id}` | One model object |
| `/v1/models/{id}/config` | Variant `id`, catalog `defaults`, and `runtime` from the owned ready service, or null |

Model objects contain `id` (catalog variant), `kind` (tts/stt), `installed`,
`state`, `endpoint`, `connectionCount` and `observedAt`. Only an owned
ready service with fresh loopback listener ownership proof has a WebSocket endpoint. States include `ready`, `stopped`,
`starting`, `stopping`, `needs_model`, `installing`, `removing`, `failed`,
`port_conflict` and `unavailable`. Combine `kind`, `state`, and
`connected=true` query parameters on the list route.

The count includes established idle connections and Try It. Stopped services
have zero. An unknown count is null and does not match the connected filter.
The UTC observation time marks the start of the observation, including any queue wait. Opening the menu or requesting
discovery refreshes observations aged two seconds or more. The open menu
also refreshes every two seconds. Samples expire after five seconds. Listener probes run on two
bounded background workers. A queued observation waiting more than two seconds
returns unknown. Brief
connections between samples can go unseen. If the listener is missing, belongs to another PID, or cannot be verified by the shared probe, readiness is unavailable and the endpoint and connection count are null.

Config defaults describe the catalog model ID (nullable), speech protocol version,
streaming capability, configured port and PCM audio format. Runtime fields give
the observed model ID (nullable), port and sample rate.

An empty inventory returns HTTP 200 with an empty array. Errors have a string
`error` field. HTTP 503 distinguishes `bootstrap_pending`, `bootstrap_failed`,
`resetting` and `shutting_down`. Unknown models and routes return 404.
Unsupported methods on known paths return 405 with an `Allow` header (`POST` for exact control
paths and `GET` for discovery paths), before checking credentials or app readiness.
An unmatched POST checks control authorization and app readiness before returning 404.
Other unsupported methods on unmatched paths return 405 with `Allow: GET`.
HEAD responses include the applicable status and headers without JSON content.
Invalid GET requests and filters return 400 once the inventory is ready.

## Python example

This client finds a ready STT model, reads its config and opens its speech
WebSocket. The final step uses the Python `websockets` package.

```python
import http.client
import json
from pathlib import Path
import socket
from websockets.sync.client import connect

path = Path.home() / ".pipecat-service-toolbar/api/v1.sock"

class Toolbar(http.client.HTTPConnection):
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(5)
        self.sock.connect(str(path))

def get(route):
    client = Toolbar("localhost")
    try:
        client.request("GET", route)
        response = client.getresponse()
        body = json.load(response)
        if response.status != 200:
            raise RuntimeError(response.status, body["error"])
        return body
    finally:
        client.close()

models = get("/v1/models?kind=stt&state=ready")["models"]
if models:
    model = models[0]
    print(get(f"/v1/models/{model['id']}/config"))
    with connect(model["endpoint"]) as speech:
        print(speech.recv())  # server.hello
```

## Client control

Enable **Model API Control** in the toolbar gear menu and issue a token for
each client. Send it in the `Authorization: Bearer <token>` header on an
empty POST to `/v1/models/{id}/start` or `/v1/models/{id}/stop`. Disabling
control returns 403. An absent, invalid or revoked credential returns 401 with
`WWW-Authenticate: Bearer`.

The toolbar trusts your macOS user account. It stores the control switch and
each client's token verifier in your toolbar preferences. Another app running
under your account with write access to those preferences can change which
clients are authorized. Each start or stop request still requires a valid token.

Discovery reports `apiStartAvailable` and a nullable `apiStartDenialReason`
for each installation. Currently only a Tone installation matching the pinned
offline qualification can launch through the API. The toolbar writes the
qualification receipt when it builds a fresh Tone environment from the
qualified bundled wheel and constraints with Python 3.12.14. Existing Tone
environments can lack this receipt even when their packages are current.
If provisioning the qualified interpreter fails, Get retries with the ordinary
Python 3.12 selector and completes the installation without an API-start receipt.
If the receipt is missing, use **Delete Model…** and **Get** in the toolbar
to rebuild the Tone environment with the qualified bundle. API starts never
install packages or download weights. Control leaves the user's restore selections
and last-used choices intact. Qualification runs off the main actor. Start
rechecks the client authorization, app generation, and service state before launch.
Concurrent starts share the qualification check. Each client is authorized
again before any launch. A stop during the pending start returns 409.
A repeated start of a running service verifies the listener with a fresh ownership
observation. If the supervised child has exited, closed its listening socket,
or reported a different process ID or port, start returns a retryable HTTP 503.
An API launch that loses the port bind race reports `port_conflict` in discovery.
Discovery returns HTTP 503 with `generation_changed` if installation candidates
or their lifecycle state change during qualification. Retry to read the latest inventory.

Repeating an intent whose requested state already holds returns HTTP 200 with
`{"status":"already_satisfied"}`. An unqualified offline launch returns HTTP 409
with `{"error":"start_unqualified","reason":"…"}`, where `reason` explains the denial.
Apple Speech stops synchronously and returns HTTP 200 with `{"status":"completed"}`. Transitions still in progress, including subprocess
shutdown, return 202 with `{"status":"accepted"}`. Poll the model
detail to observe completion. After rechecking authorization, app generation and
the same owner, a concurrent Stop acknowledges a service already stopping with 202
or an explicit Stop completed for that owner with 200, even if its earlier usage
sample is busy, unknown or expired. Joined callers also receive 200 if shutdown
completes before they resume. Opposing transitions return 409. Stop checks
the loopback listening socket's ownership and its established connections, including Try It, independently
of discovery. Positive usage or replaced ownership returns 409. Unknown usage or a probe begun more
than five seconds ago returns 503 and can be retried. Elapsed time includes system sleep. A client can still connect between the check
and termination. Python services refresh their installation state after a stop
completes, including any change to the cached model weights.
