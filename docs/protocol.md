# Protocol

Two parts: discovery over UDP, everything else over TCP. Protocol version: **1**
(`release.PROTOCOL`); a peer speaking another version is refused.

## Discovery (UDP, port 7401)

A worker or client that was not given `--master` sends one datagram to the limited
broadcast address `255.255.255.255:7401` and one to `127.0.0.1:7401`, then collects
answers for 700 ms. Loopback is asked too because a broadcast can be refused (a
container, a firewall) and does not always reach a listener on the same machine.

```json
{"distributed": "query", "protocol": 1}
{"distributed": "offer", "protocol": 1, "port": 7400}
```

The master answers each query with an offer. The master's address is the address
the offer **came from**, with the port from the message: an answer cannot point
anyone at a machine other than its own. Anything else arriving on the port is
ignored.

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

Decoding is strict: an unknown variant, a missing field or a field of the wrong type
ends the connection. Fields the reader does not know are ignored.

## Opening

The master speaks first. Every connection starts with

```
master -> Challenge{protocol, nonce}
```

and the peer's answer decides what the connection is:

| Opening | Sent by | Answer |
|---|---|---|
| `Hello{protocol, node, kinds, slots, proof}` | a worker's control connection | `Welcome{nodeId, queues, heartbeatMs}` or `Refused{reason}` |
| `Attach{protocol, nodeId, slot, proof}` | one slot of a registered worker | `Welcome` or `Refused` |
| `Client{protocol, proof}` | `submit` | `Welcome` (empty fields) or `Refused` |

`kinds` lists the worker's kinds as `name@version`; `Welcome.queues` names those the
master runs in exactly that version, which is what the worker serves. A worker whose
`queues` come back empty stops.

**Proof.** With a shared secret (`--token`, `DISTRIBUTED_TOKEN`), `proof` is the hex
HMAC-SHA256 of the challenge's nonce, keyed with the secret; the master compares it
in constant time. Without a secret it is `""` and anything is accepted. The secret
itself never crosses the network; the traffic is not encrypted.

The opening must arrive within 10 s.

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

A control connection silent for 5 heartbeats plus a second is closed; a closed
control connection means the node has left, and its leases return to the queues.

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
lease to the queue.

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
