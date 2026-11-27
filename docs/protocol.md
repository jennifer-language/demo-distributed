# Protocol

Two parts: discovery over UDP, everything else over TCP. Protocol version: **3**
(`release.PROTOCOL`); a peer speaking another version is refused.

## Discovery (UDP, port 7401)

A worker or client that was not given `--master` sends one datagram to the limited
broadcast address `255.255.255.255:7401` and one to `127.0.0.1:7401`, then collects
answers for 700 ms. Loopback is asked too because a broadcast can be refused (a
container, a firewall) and does not always reach a listener on the same machine.

```json
{"distributed": "query", "protocol": 3, "nonce": "<32 hex digits>"}
{"distributed": "offer", "protocol": 3, "port": 7400, "proof": "<64 hex digits or empty>"}
```

The master answers each query with an offer. The master's address is the address
the offer **came from**, with the port from the message: an answer cannot point
anyone at a machine other than its own. Anything else arriving on the port is
ignored, a query without a well-formed nonce (as in the opening, below) included.

The query's `nonce` is fresh for each query. With a shared secret the offer's
`proof` is the hex HMAC-SHA256, keyed with the secret, of
`"offer|" + nonce + "|" + port` (port in decimal); without one it is `""`. A peer
with a secret checks it in constant time and ignores an offer that fails, listening
on for the rest of its window, so a host without the secret cannot answer first. A
peer without a secret does not check it. An offer proves knowledge of the secret,
not that the sender is the master: the opening's mutual proof still decides.

## Frames (TCP, port 7400)

Every message is one frame: a 4-byte big-endian length, then that many bytes of
UTF-8 JSON. The length is at least 1 and at most 4 MiB (64 MiB on client
connections, which may carry uploads); a reader refuses a larger one before reading
it. A peer that closes mid-frame is a broken connection, never a partial message.

A message's JSON is one variant of the `Msg` enum (`src/proto.j`) as Jennifer
encodes it: an object with one member named after the variant, or the bare name for
a variant without fields.

```json
{"Lease": {"queues": ["pi", "sleep"]}}
"Heartbeat"
```

Decoding is strict: an unknown variant, a missing field, a field of the wrong type,
an integer past int64, a malformed nonce or a wait out of range ends the connection.
Fields the reader does not know are ignored.

## Opening

The master speaks first. Every connection starts with

```
master -> Challenge{protocol, nonce}
```

and the peer's answer decides what the connection is:

| Opening | Sent by | Answer |
|---|---|---|
| `Hello{protocol, node, kinds, slots, nonce, proof}` | a worker's control connection | `Welcome{nodeId, queues, heartbeatMs, proof}` or `Refused{reason}` |
| `Attach{protocol, nodeId, slot, nonce, proof}` | one slot of a registered worker | `Welcome` or `Refused` |
| `Client{protocol, nonce, proof}` | `submit` | `Welcome` (empty fields but `proof`) or `Refused` |

`kinds` lists the worker's kinds as `name@version`; `Welcome.queues` names those the
master runs in exactly that version, which is what the worker serves. A worker whose
`queues` come back empty stops; one naming a kind the worker did not offer is an
unusable answer (the worker connects again).

**Authentication** is mutual and bound to the role. Each nonce is 16 random bytes as
32 lowercase hex digits: `Challenge.nonce` the master's, the opening's `nonce` the
peer's own. With a shared secret (`--token`, `DISTRIBUTED_TOKEN`):

| Proof | Hex HMAC-SHA256, keyed with the secret, of |
|---|---|
| the opening's `proof` | `role + "\|" + masterNonce + "\|" + peerNonce` |
| `Welcome.proof` | `"master\|" + role + "\|" + masterNonce + "\|" + peerNonce` |

`role` is `hello`, `attach` or `client`. The master checks the peer's proof in
constant time and answers `Refused` to a wrong one. The peer checks `Welcome.proof`
in constant time before it sends anything else; a wrong or empty one ends the
connection. A worker that found the master by discovery then tries the next answer,
or discovers again after a pause that doubles up to 30 s; one given `--master`, and
`submit`, stop with an error. Without a secret both proofs are `""` and nothing is
checked. The secret never crosses the network; the traffic is not encrypted.

## Timing

| | |
|---|---|
| opening | the master waits 10 s for it; a peer waits 10 s for `Challenge` |
| answers | the master answers a request within 30 s or closes; a peer waits 40 s, then counts the connection lost |
| control connection | closed by the master after 5 heartbeats plus a second of silence |
| slot, client connection | closed by the master after 120 s without a byte, except a slot while it runs a task |
| `Idle.retryMs`, `Welcome.heartbeatMs` | at most 60000; `retryMs` at least 1, a worker's `heartbeatMs` at least 1 |
| writes | the master closes a connection whose peer does not take a message within 30 s |
| connections | at most 4096 open at the master; a further one is closed at once |
| openings | at most 256 connections before their opening checked out, 64 per address; past that the oldest is closed |

## Control connection

```
worker -> Heartbeat                    master -> Ack{accepted: true}
                                                 | Control{action}   (a command for the worker)
                                                 | Refused{reason}   (the node is gone)
worker -> Control{action}              master -> Ack | Problem
```

A worker sends a heartbeat every `heartbeatMs` (2000). The master answers with a
pending command if it has one (`pause`, `resume`, `drain`, `leave`, from its screen),
so it never writes to a worker unasked. The worker sends `Control` for its own
decisions: `drain` and `leave` on signals, `pause`/`resume` on SIGUSR2.

A closed control connection means the node has left, and its leases return to the
queues.

## Slot connection

```
slot -> Lease{queues}                  master -> Task{taskId, jobId, kind, index, payload}
                                                 | Idle{retryMs}     (nothing now: ask again later)
                                                 | Refused{reason}   (the node is gone: stop)
slot -> Result{taskId, result, units, computeMs}
                                       master -> Ack{accepted}       (false: a late or second copy)
slot -> Failed{taskId, errorKind, message}
                                       master -> Ack
```

`units` and `computeMs` feed the master's task sizing (see
[architecture.md](architecture.md)). A closed slot connection returns that slot's
lease to the queue. A slot that attaches again supersedes its former connection:
that one's lease returns to the queue, and its later messages are answered with
`Refused` (`Lease`) or `Ack{accepted: false}`.

A worker answers a `Task` of a kind it does not serve (not in its `Welcome.queues`)
with `Failed{errorKind: "kind"}`, and a result too large for a frame with
`Failed{errorKind: "limit"}`.

## Client connection

```
client -> Submit{kind, priority, spec, files}
                                       master -> Accepted{jobId} | Problem{errorKind, message}
client -> Query{jobId}                 master -> Report{jobId, kind, status, planned, done,
                                                        progress, error, result}
                                                 | Problem
```

`spec` is an object of the job's options. `files` is an object of input files,
option name to UTF-8 text: the master stores each in the job's input directory and
sets the option of that name to the stored file's path. `Report.status` is one of
`Queued`, `Running`, `Finished`, `Failed`, `Cancelled`; `result` is null until the job
has finished.

## Any connection

`Problem{errorKind, message}` answers a request the master cannot serve, or a
message that does not belong on that connection (which then closes).
